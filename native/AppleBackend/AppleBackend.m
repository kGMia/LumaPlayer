// SPDX-License-Identifier: GPL-3.0-or-later
#import <VideoToolbox/VideoToolbox.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <CoreVideo/CoreVideo.h>
#import <stdatomic.h>
#import "IIVEApple.h"

static NSString *const kFRCConvertShaderSource = @"\n"
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct FRCConvertParams {\n"
"    uint matrixCode; // 0 = BT.709, 1 = BT.601, 2 = BT.2020\n"
"    uint is10Bit;    // 0 = 8-bit NV12 (R8/RG8), 1 = 10-bit P010 (R16/RG16 upper-10-bit)\n"
"    uint leftChroma; // 1 = source UV is MPEG-2/H.264 left-sited (+0.25 UV texel horizontal shift)\n"
"    uint _pad;\n"
"};\n"
"\n"
"// Fused 2x2-block NV12/P010 -> RGBA16F with hardware subpixel chroma reconstruction.\n"
"// Uses exact center-sited / MPEG-2 left-sited phase alignment per luma pixel via GPU TMU,\n"
"// eliminating 2x2 chroma blocking on MetalFX SR and Apple FRC/HDR without extra passes.\n"
"kernel void nv12ToRGBA16FFused(\n"
"    texture2d<float, access::read> yTex [[texture(0)]],\n"
"    texture2d<float, access::sample> uvTex [[texture(1)]],\n"
"    texture2d<half, access::write> outTex [[texture(2)]],\n"
"    constant FRCConvertParams &params [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint2 base = gid << 1;\n"
"    uint outW = outTex.get_width();\n"
"    uint outH = outTex.get_height();\n"
"    if (base.x >= outW || base.y >= outH) return;\n"
"    constexpr sampler uvLin(coord::pixel, address::clamp_to_edge, filter::linear);\n"
"    float yBias = params.is10Bit ? (4096.0f / 65535.0f) : (16.0f / 255.0f);\n"
"    float yInvSpan = params.is10Bit ? (65535.0f / 56064.0f) : (255.0f / 219.0f);\n"
"    float uvMid = params.is10Bit ? (32768.0f / 65535.0f) : (128.0f / 255.0f);\n"
"    float uvInvSpan = params.is10Bit ? (65535.0f / 57344.0f) : (255.0f / 224.0f);\n"
"    float uvXOffset = (params.leftChroma != 0u) ? 1.0f : 0.5f;\n"
"    float lo = params.is10Bit ? -0.25f : 0.0f;\n"
"    float hi = params.is10Bit ?  1.25f : 1.0f;\n"
"    for (uint dy = 0; dy < 2; dy++) {\n"
"        uint py = base.y + dy;\n"
"        if (py >= outH) continue;\n"
"        float uvY = (float(py) + 0.5f) * 0.5f;\n"
"        for (uint dx = 0; dx < 2; dx++) {\n"
"            uint px = base.x + dx;\n"
"            if (px >= outW) continue;\n"
"            float2 uvSample = uvTex.sample(uvLin, float2((float(px) + uvXOffset) * 0.5f, uvY)).rg;\n"
"            float cb = (uvSample.x - uvMid) * uvInvSpan;\n"
"            float cr = (uvSample.y - uvMid) * uvInvSpan;\n"
"            float dr, dg, db;\n"
"            if (params.matrixCode == 1u) {\n"
"                dr =  1.402000f * cr;\n"
"                dg = -0.344136f * cb - 0.714136f * cr;\n"
"                db =  1.772000f * cb;\n"
"            } else if (params.matrixCode == 2u) {\n"
"                dr =  1.474600f * cr;\n"
"                dg = -0.164553f * cb - 0.571353f * cr;\n"
"                db =  1.881400f * cb;\n"
"            } else {\n"
"                dr =  1.574800f * cr;\n"
"                dg = -0.187324f * cb - 0.468124f * cr;\n"
"                db =  1.855600f * cb;\n"
"            }\n"
"            float y = (yTex.read(uint2(px, py)).r - yBias) * yInvSpan;\n"
"            outTex.write(half4(half(clamp(y + dr, lo, hi)),\n"
"                               half(clamp(y + dg, lo, hi)),\n"
"                               half(clamp(y + db, lo, hi)),\n"
"                               half(1.0)), uint2(px, py));\n"
"        }\n"
"    }\n"
"}\n"
"\n"
"// Fused single-pass 2x2-block RGBA16F -> NV12/P010 (Y + UV).\n"
"// Reads each RGBA16F pixel ONCE into registers (50% less VRAM read bandwidth & 1 dispatch vs 2).\n"
"kernel void rgba16FToNV12Fused(\n"
"    texture2d<half, access::read> inTex [[texture(0)]],\n"
"    texture2d<float, access::write> yTex [[texture(1)]],\n"
"    texture2d<float, access::write> uvTex [[texture(2)]],\n"
"    constant FRCConvertParams &params [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= uvTex.get_width() || gid.y >= uvTex.get_height()) return;\n"
"    uint2 base = gid << 1;\n"
"    uint maxX = inTex.get_width() - 1;\n"
"    uint maxY = inTex.get_height() - 1;\n"
"    uint yW = yTex.get_width();\n"
"    uint yH = yTex.get_height();\n"
"    float lo = params.is10Bit ? -0.25f : 0.0f;\n"
"    float hi = params.is10Bit ?  1.25f : 1.0f;\n"
"    float3 p00 = clamp(float3(inTex.read(uint2(min(base.x, maxX),     min(base.y, maxY))).rgb),     lo, hi);\n"
"    float3 p10 = clamp(float3(inTex.read(uint2(min(base.x + 1, maxX), min(base.y, maxY))).rgb),     lo, hi);\n"
"    float3 p01 = clamp(float3(inTex.read(uint2(min(base.x, maxX),     min(base.y + 1, maxY))).rgb), lo, hi);\n"
"    float3 p11 = clamp(float3(inTex.read(uint2(min(base.x + 1, maxX), min(base.y + 1, maxY))).rgb), lo, hi);\n"
"    float3 yCoeff, cbCoeff, crCoeff;\n"
"    if (params.matrixCode == 1u) {\n"
"        yCoeff  = float3( 0.299000f,  0.587000f,  0.114000f);\n"
"        cbCoeff = float3(-0.168736f, -0.331264f,  0.500000f);\n"
"        crCoeff = float3( 0.500000f, -0.418688f, -0.081312f);\n"
"    } else if (params.matrixCode == 2u) {\n"
"        yCoeff  = float3( 0.262700f,  0.678000f,  0.059300f);\n"
"        cbCoeff = float3(-0.139630f, -0.360370f,  0.500000f);\n"
"        crCoeff = float3( 0.500000f, -0.459786f, -0.040214f);\n"
"    } else {\n"
"        yCoeff  = float3( 0.212600f,  0.715200f,  0.072200f);\n"
"        cbCoeff = float3(-0.114572f, -0.385428f,  0.500000f);\n"
"        crCoeff = float3( 0.500000f, -0.454153f, -0.045847f);\n"
"    }\n"
"    float3 avg = 0.25f * (p00 + p10 + p01 + p11);\n"
"    if (params.is10Bit != 0u) {\n"
"        if (base.x < yW && base.y < yH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p00) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y));\n"
"        if (base.x + 1 < yW && base.y < yH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p10) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y));\n"
"        if (base.x < yW && base.y + 1 < yH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p01) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y + 1));\n"
"        if (base.x + 1 < yW && base.y + 1 < yH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p11) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y + 1));\n"
"        float cbOut = clamp(rint(512.0f + dot(cbCoeff, avg) * 896.0f), 64.0f, 960.0f) * (64.0f / 65535.0f);\n"
"        float crOut = clamp(rint(512.0f + dot(crCoeff, avg) * 896.0f), 64.0f, 960.0f) * (64.0f / 65535.0f);\n"
"        uvTex.write(float4(cbOut, crOut, 0.0f, 1.0f), gid);\n"
"    } else {\n"
"        const float yScale = 219.0f / 255.0f, yBias = 16.0f / 255.0f, yMin = 16.0f / 255.0f, yMax = 235.0f / 255.0f;\n"
"        const float uvScale = 224.0f / 255.0f, uvMid = 128.0f / 255.0f, uvMin = 16.0f / 255.0f, uvMax = 240.0f / 255.0f;\n"
"        if (base.x < yW && base.y < yH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p00) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y));\n"
"        if (base.x + 1 < yW && base.y < yH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p10) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y));\n"
"        if (base.x < yW && base.y + 1 < yH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p01) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y + 1));\n"
"        if (base.x + 1 < yW && base.y + 1 < yH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p11) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y + 1));\n"
"        float cbOut = clamp(dot(cbCoeff, avg) * uvScale + uvMid, uvMin, uvMax);\n"
"        float crOut = clamp(dot(crCoeff, avg) * uvScale + uvMid, uvMin, uvMax);\n"
"        uvTex.write(float4(cbOut, crOut, 0.0f, 1.0f), gid);\n"
"    }\n"
"}\n"
"\n"
"struct FRCSplitParams {\n"
"    uint matrixCode;\n"
"    uint is10Bit;\n"
"    uint splitX;\n"
"    uint _pad;\n"
"};\n"
"\n"
"// Fused split-screen composite + RGBA16F -> NV12/P010 for MetalFX Spatial Compare.\n"
"kernel void rgba16FSplitToNV12Fused(\n"
"    texture2d<half, access::read> upTex [[texture(0)]],\n"
"    texture2d<half, access::sample> origTex [[texture(1)]],\n"
"    texture2d<float, access::write> yTex [[texture(2)]],\n"
"    texture2d<float, access::write> uvTex [[texture(3)]],\n"
"    constant FRCSplitParams &params [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= uvTex.get_width() || gid.y >= uvTex.get_height()) return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    uint2 base = gid << 1;\n"
"    uint maxX = upTex.get_width() - 1;\n"
"    uint maxY = upTex.get_height() - 1;\n"
"    uint yW = yTex.get_width();\n"
"    uint yH = yTex.get_height();\n"
"    float invW = 1.0f / float(max(1u, yW));\n"
"    float invH = 1.0f / float(max(1u, yH));\n"
"    uint x0 = min(base.x, maxX), x1 = min(base.x + 1, maxX);\n"
"    uint y0 = min(base.y, maxY), y1 = min(base.y + 1, maxY);\n"
"    float lo = params.is10Bit ? -0.25f : 0.0f;\n"
"    float hi = params.is10Bit ?  1.25f : 1.0f;\n"
"    float3 p00 = (x0 < params.splitX)\n"
"        ? clamp(float3(origTex.sample(lin, float2((float(x0) + 0.5f) * invW, (float(y0) + 0.5f) * invH)).rgb), lo, hi)\n"
"        : clamp(float3(upTex.read(uint2(x0, y0)).rgb), lo, hi);\n"
"    float3 p10 = (x1 < params.splitX)\n"
"        ? clamp(float3(origTex.sample(lin, float2((float(x1) + 0.5f) * invW, (float(y0) + 0.5f) * invH)).rgb), lo, hi)\n"
"        : clamp(float3(upTex.read(uint2(x1, y0)).rgb), lo, hi);\n"
"    float3 p01 = (x0 < params.splitX)\n"
"        ? clamp(float3(origTex.sample(lin, float2((float(x0) + 0.5f) * invW, (float(y1) + 0.5f) * invH)).rgb), lo, hi)\n"
"        : clamp(float3(upTex.read(uint2(x0, y1)).rgb), lo, hi);\n"
"    float3 p11 = (x1 < params.splitX)\n"
"        ? clamp(float3(origTex.sample(lin, float2((float(x1) + 0.5f) * invW, (float(y1) + 0.5f) * invH)).rgb), lo, hi)\n"
"        : clamp(float3(upTex.read(uint2(x1, y1)).rgb), lo, hi);\n"
"    float3 yCoeff, cbCoeff, crCoeff;\n"
"    if (params.matrixCode == 1u) {\n"
"        yCoeff  = float3( 0.299000f,  0.587000f,  0.114000f);\n"
"        cbCoeff = float3(-0.168736f, -0.331264f,  0.500000f);\n"
"        crCoeff = float3( 0.500000f, -0.418688f, -0.081312f);\n"
"    } else if (params.matrixCode == 2u) {\n"
"        yCoeff  = float3( 0.262700f,  0.678000f,  0.059300f);\n"
"        cbCoeff = float3(-0.139630f, -0.360370f,  0.500000f);\n"
"        crCoeff = float3( 0.500000f, -0.459786f, -0.040214f);\n"
"    } else {\n"
"        yCoeff  = float3( 0.212600f,  0.715200f,  0.072200f);\n"
"        cbCoeff = float3(-0.114572f, -0.385428f,  0.500000f);\n"
"        crCoeff = float3( 0.500000f, -0.454153f, -0.045847f);\n"
"    }\n"
"    float3 avg = 0.25f * (p00 + p10 + p01 + p11);\n"
"    if (params.is10Bit != 0u) {\n"
"        if (base.x < yW && base.y < yH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p00) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y));\n"
"        if (base.x + 1 < yW && base.y < yH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p10) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y));\n"
"        if (base.x < yW && base.y + 1 < yH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p01) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y + 1));\n"
"        if (base.x + 1 < yW && base.y + 1 < yH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p11) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y + 1));\n"
"        float cbOut = clamp(rint(512.0f + dot(cbCoeff, avg) * 896.0f), 64.0f, 960.0f) * (64.0f / 65535.0f);\n"
"        float crOut = clamp(rint(512.0f + dot(crCoeff, avg) * 896.0f), 64.0f, 960.0f) * (64.0f / 65535.0f);\n"
"        uvTex.write(float4(cbOut, crOut, 0.0f, 1.0f), gid);\n"
"    } else {\n"
"        const float yScale = 219.0f / 255.0f, yBias = 16.0f / 255.0f, yMin = 16.0f / 255.0f, yMax = 235.0f / 255.0f;\n"
"        const float uvScale = 224.0f / 255.0f, uvMid = 128.0f / 255.0f, uvMin = 16.0f / 255.0f, uvMax = 240.0f / 255.0f;\n"
"        if (base.x < yW && base.y < yH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p00) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y));\n"
"        if (base.x + 1 < yW && base.y < yH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p10) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y));\n"
"        if (base.x < yW && base.y + 1 < yH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p01) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y + 1));\n"
"        if (base.x + 1 < yW && base.y + 1 < yH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p11) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y + 1));\n"
"        float cbOut = clamp(dot(cbCoeff, avg) * uvScale + uvMid, uvMin, uvMax);\n"
"        float crOut = clamp(dot(crCoeff, avg) * uvScale + uvMid, uvMin, uvMax);\n"
"        uvTex.write(float4(cbOut, crOut, 0.0f, 1.0f), gid);\n"
"    }\n"
"}\n"
"\n"
"// Zero-lock GPU split copy for 8-bit/10-bit bi-planar NV12/P010 FI compare.\n"
"kernel void nv12SplitCopy(\n"
"    texture2d<float, access::read> origY [[texture(0)]],\n"
"    texture2d<float, access::read> origUV [[texture(1)]],\n"
"    texture2d<float, access::read> interpY [[texture(2)]],\n"
"    texture2d<float, access::read> interpUV [[texture(3)]],\n"
"    texture2d<float, access::write> outY [[texture(4)]],\n"
"    texture2d<float, access::write> outUV [[texture(5)]],\n"
"    constant uint &splitX [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint uvW = outUV.get_width();\n"
"    uint uvH = outUV.get_height();\n"
"    if (gid.x >= uvW || gid.y >= uvH) return;\n"
"    uint2 base = gid << 1;\n"
"    uint yW = outY.get_width();\n"
"    uint yH = outY.get_height();\n"
"    bool left0 = (base.x < splitX);\n"
"    bool left1 = (base.x + 1 < splitX);\n"
"    if (base.x < yW && base.y < yH)\n"
"        outY.write((left0 ? origY : interpY).read(uint2(base.x, base.y)), uint2(base.x, base.y));\n"
"    if (base.x + 1 < yW && base.y < yH)\n"
"        outY.write((left1 ? origY : interpY).read(uint2(base.x + 1, base.y)), uint2(base.x + 1, base.y));\n"
"    if (base.x < yW && base.y + 1 < yH)\n"
"        outY.write((left0 ? origY : interpY).read(uint2(base.x, base.y + 1)), uint2(base.x, base.y + 1));\n"
"    if (base.x + 1 < yW && base.y + 1 < yH)\n"
"        outY.write((left1 ? origY : interpY).read(uint2(base.x + 1, base.y + 1)), uint2(base.x + 1, base.y + 1));\n"
"    outUV.write((left0 ? origUV : interpUV).read(gid), gid);\n"
"}\n"
"\n"
"// Edge-clamping GPU copy into an extended-pixel NV12/P010 buffer required by\n"
"// VTLowLatencyFrameInterpolation when input surfaces lack macroblock padding.\n"
"kernel void nv12PadCopy(\n"
"    texture2d<float, access::read> srcY [[texture(0)]],\n"
"    texture2d<float, access::read> srcUV [[texture(1)]],\n"
"    texture2d<float, access::write> dstY [[texture(2)]],\n"
"    texture2d<float, access::write> dstUV [[texture(3)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint dstYW = dstY.get_width();\n"
"    uint dstYH = dstY.get_height();\n"
"    uint srcMaxX = srcY.get_width() - 1u;\n"
"    uint srcMaxY = srcY.get_height() - 1u;\n"
"    uint2 base = gid << 1;\n"
"    for (uint dy = 0; dy < 2; dy++) {\n"
"        uint py = base.y + dy;\n"
"        if (py >= dstYH) continue;\n"
"        uint sy = min(py, srcMaxY);\n"
"        for (uint dx = 0; dx < 2; dx++) {\n"
"            uint px = base.x + dx;\n"
"            if (px >= dstYW) continue;\n"
"            dstY.write(srcY.read(uint2(min(px, srcMaxX), sy)), uint2(px, py));\n"
"        }\n"
"    }\n"
"    uint dstUVW = dstUV.get_width();\n"
"    uint dstUVH = dstUV.get_height();\n"
"    if (gid.x < dstUVW && gid.y < dstUVH) {\n"
"        uint uvMaxX = srcUV.get_width() - 1u;\n"
"        uint uvMaxY = srcUV.get_height() - 1u;\n"
"        dstUV.write(srcUV.read(uint2(min(gid.x, uvMaxX), min(gid.y, uvMaxY))), gid);\n"
"    }\n"
"}\n"
"\n"
"struct FRCSubGuardParams {\n"
"    float phase;\n"
"    uint is10Bit;\n"
"    uint topBandH;\n"
"    uint botBandY;\n"
"};\n"
"\n"
"// Subtitle / credits / static-UI anti-ghosting guard for Apple FRC RGBA16F output.\n"
"// Dispatched only over the top (14%) and bottom (22%) subtitle/UI bands in-place.\n"
"// Zero-perturbation on stationary identical frames (returns early when dMin <= 0.12).\n"
"kernel void rgba16FSubtitleGuard(\n"
"    texture2d<half, access::read> prevTex [[texture(0)]],\n"
"    texture2d<half, access::read> currTex [[texture(1)]],\n"
"    texture2d<half, access::read_write> interpTex [[texture(2)]],\n"
"    constant FRCSubGuardParams &params [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = interpTex.get_width();\n"
"    uint h = interpTex.get_height();\n"
"    uint y = (gid.y < params.topBandH) ? gid.y : (params.botBandY + (gid.y - params.topBandH));\n"
"    if (gid.x >= w || y >= h) return;\n"
"    uint2 pos = uint2(gid.x, y);\n"
"    float3 prev = float3(prevTex.read(pos).rgb);\n"
"    float3 curr = float3(currTex.read(pos).rgb);\n"
"    float3 interp = float3(interpTex.read(pos).rgb);\n"
"    float3 dIPv = abs(interp - prev);\n"
"    float3 dICv = abs(interp - curr);\n"
"    float dIP = dIPv.r + dIPv.g + dIPv.b;\n"
"    float dIC = dICv.r + dICv.g + dICv.b;\n"
"    float dMin = min(dIP, dIC);\n"
"    if (dMin <= 0.12f) return;\n"
"    float3 dPCv = abs(prev - curr);\n"
"    float dPC = dPCv.r + dPCv.g + dPCv.b;\n"
"    const float3 lumaW = float3(0.2126f, 0.7152f, 0.0722f);\n"
"    float prevL = dot(prev, lumaW);\n"
"    float currL = dot(curr, lumaW);\n"
"    float hiLuma = max(prevL, currL);\n"
"    float wStatic = 0.0f;\n"
"    if (dPC < 0.12f && dMin > 0.14f) {\n"
"        bool isBrightOrOutline = (hiLuma > 0.58f);\n"
"        if (!isBrightOrOutline) {\n"
"            uint xL = (gid.x >= 2u) ? (gid.x - 2u) : 0u;\n"
"            uint xR = min(gid.x + 2u, w - 1u);\n"
"            uint yU = (y >= 2u) ? (y - 2u) : 0u;\n"
"            uint yD = min(y + 2u, h - 1u);\n"
"            float nL = max(\n"
"                max(dot(float3(prevTex.read(uint2(xL, y)).rgb), lumaW),\n"
"                    dot(float3(prevTex.read(uint2(xR, y)).rgb), lumaW)),\n"
"                max(dot(float3(prevTex.read(uint2(gid.x, yU)).rgb), lumaW),\n"
"                    dot(float3(prevTex.read(uint2(gid.x, yD)).rgb), lumaW)));\n"
"            isBrightOrOutline = (nL > 0.65f);\n"
"        }\n"
"        if (isBrightOrOutline) {\n"
"            wStatic = smoothstep(0.14f, 0.34f, dMin) * (1.0f - smoothstep(0.04f, 0.12f, dPC));\n"
"        }\n"
"    }\n"
"    float wSwitch = 0.0f;\n"
"    if (dPC > 0.65f && hiLuma > 0.65f) {\n"
"        wSwitch = smoothstep(0.12f, 0.32f, dMin) * smoothstep(0.65f, 0.90f, dPC);\n"
"    }\n"
"    if (wStatic > 0.001f) {\n"
"        float3 outRGB = mix(interp, 0.5f * (prev + curr), wStatic);\n"
"        interpTex.write(half4(half3(outRGB), half(1.0)), pos);\n"
"    } else if (wSwitch > 0.001f) {\n"
"        float3 snap = (params.phase < 0.5f) ? prev : curr;\n"
"        float3 outRGB = mix(interp, snap, wSwitch);\n"
"        interpTex.write(half4(half3(outRGB), half(1.0)), pos);\n"
"    }\n"
"}\n";

@interface AppleMetalBridge : NSObject
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, strong) id<MTLComputePipelineState> nv12ToRGBA;
@property (nonatomic, strong) id<MTLComputePipelineState> rgbaToNV12;
@property (nonatomic, strong) id<MTLComputePipelineState> rgbaSplitToNV12;
@property (nonatomic, strong) id<MTLComputePipelineState> nv12SplitCopy;
@property (nonatomic, strong) id<MTLComputePipelineState> nv12PadCopy;
@property (nonatomic, strong) id<MTLComputePipelineState> rgbaSubtitleGuard;
@end

@implementation AppleMetalBridge
+ (instancetype)shared {
    static AppleMetalBridge *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) return;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kFRCConvertShaderSource options:nil error:&err];
        if (!lib) {
            NSLog(@"IIVE Apple Metal shader compile failed: %@", err);
            return;
        }
        id<MTLFunction> f1 = [lib newFunctionWithName:@"nv12ToRGBA16FFused"];
        id<MTLFunction> f2 = [lib newFunctionWithName:@"rgba16FToNV12Fused"];
        id<MTLFunction> f3 = [lib newFunctionWithName:@"rgba16FSplitToNV12Fused"];
        id<MTLFunction> f4 = [lib newFunctionWithName:@"nv12SplitCopy"];
        id<MTLFunction> f5 = [lib newFunctionWithName:@"nv12PadCopy"];
        id<MTLFunction> f6 = [lib newFunctionWithName:@"rgba16FSubtitleGuard"];
        if (!f1 || !f2 || !f3 || !f4 || !f5 || !f6) return;
        id<MTLComputePipelineState> p1 = [dev newComputePipelineStateWithFunction:f1 error:&err];
        id<MTLComputePipelineState> p2 = [dev newComputePipelineStateWithFunction:f2 error:&err];
        id<MTLComputePipelineState> p3 = [dev newComputePipelineStateWithFunction:f3 error:&err];
        id<MTLComputePipelineState> p4 = [dev newComputePipelineStateWithFunction:f4 error:&err];
        id<MTLComputePipelineState> p5 = [dev newComputePipelineStateWithFunction:f5 error:&err];
        id<MTLComputePipelineState> p6 = [dev newComputePipelineStateWithFunction:f6 error:&err];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!p1 || !p2 || !p3 || !p4 || !p5 || !p6 || !q) {
            NSLog(@"IIVE Apple Metal pipeline creation failed: %@", err);
            return;
        }
        AppleMetalBridge *b = [AppleMetalBridge new];
        b.device = dev;
        b.queue = q;
        b.nv12ToRGBA = p1;
        b.rgbaToNV12 = p2;
        b.rgbaSplitToNV12 = p3;
        b.nv12SplitCopy = p4;
        b.nv12PadCopy = p5;
        b.rgbaSubtitleGuard = p6;
        instance = b;
    });
    return instance;
}
@end

// Pre-compile Metal conversion shaders asynchronously on library load so first-frame startup pays 0ms.
__attribute__((constructor))
static void iive_apple_prewarm_metal(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            (void)[AppleMetalBridge shared];
        }
    });
}

@interface AppleEngine : NSObject
@property VTFrameProcessor *processor;
@property (nonatomic, strong) id<MTLFXSpatialScaler> spatialScaler;
@property (nonatomic, strong) id<MTLTexture> mfxInTex;
@property (nonatomic, strong) id<MTLTexture> mfxOutTex;
@property (nonatomic, strong) id<MTLTexture> mfxOrigTex;
@property NSUInteger mfxInWidth;
@property NSUInteger mfxInHeight;
@property NSUInteger mfxOutWidth;
@property NSUInteger mfxOutHeight;
@property (nonatomic, copy) NSDictionary *inputPoolAttrs;
@property (nonatomic, copy) NSDictionary *outputPoolAttrs;
@property double outputPoolMaxAge;
@property (nonatomic, copy) NSString *cacheKey;
@property BOOL interpolation;
@property BOOL isMetalFX;
@property BOOL usesRGBA16F;
@property BOOL is10Bit;
@property int multiplier;
@property int quality; // 0 = low-latency FI, 1 = FRC normal, 2 = FRC quality
@property BOOL hasSubmitted;
@property uint64_t processedPairs;
@property CVPixelBufferPoolRef inputs;
@property CVPixelBufferPoolRef outputs;
@property CVPixelBufferPoolRef frcInputs;
@property CVPixelBufferPoolRef frcOutputs;
@property CVMetalTextureCacheRef textureCache;
@property CVPixelBufferRef cachedNV12;
@property CVPixelBufferRef cachedRGBA;
@property CVPixelBufferRef cachedPaddedNV12;
@property size_t reqExtRight;
@property size_t reqExtBottom;
@property BOOL timingValid;
@property double lastGpuMs;
@property double lastWaitMs;
@property double lastParkedAt;
@end

// Bounded warm session cache (max 2 sessions total, max 1 parked FI session) with idle eviction
// and macOS memory-pressure reclamation. Prevents multi-resolution playback from hoarding
// multiple 500-800 MB VTFrameProcessor ANE/Metal workspaces while keeping next-episode prewarm instant.
static NSMutableArray<AppleEngine *> *warm_engine_cache(void) {
    static NSMutableArray<AppleEngine *> *cache = nil;
    static dispatch_source_t pressureSource = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableArray arrayWithCapacity:3];
        pressureSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
            DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        if (pressureSource) {
            dispatch_source_set_event_handler(pressureSource, ^{
                @synchronized(cache) {
                    [cache removeAllObjects];
                }
            });
            dispatch_resume(pressureSource);
        }
    });
    return cache;
}

static BOOL has_warm_engine(NSString *key) {
    if (!key) return NO;
    NSMutableArray<AppleEngine *> *cache = warm_engine_cache();
    @synchronized(cache) {
        for (AppleEngine *e in cache) {
            if ([e.cacheKey isEqualToString:key]) return YES;
        }
    }
    return NO;
}

static AppleEngine *pop_warm_engine(NSString *key) {
    if (!key) return nil;
    NSMutableArray<AppleEngine *> *cache = warm_engine_cache();
    @synchronized(cache) {
        for (NSInteger i = (NSInteger)cache.count - 1; i >= 0; i--) {
            AppleEngine *e = cache[(NSUInteger)i];
            if ([e.cacheKey isEqualToString:key]) {
                [cache removeObjectAtIndex:(NSUInteger)i];
                e.hasSubmitted = NO;
                return e;
            }
        }
    }
    return nil;
}

static void park_warm_engine(AppleEngine *engine) {
    if (!engine || (!engine.processor && !engine.spatialScaler) || !engine.cacheKey) return;
    double parkedAt = CFAbsoluteTimeGetCurrent();
    engine.lastParkedAt = parkedAt;
    NSMutableArray<AppleEngine *> *cache = warm_engine_cache();
    @synchronized(cache) {
        for (NSInteger i = (NSInteger)cache.count - 1; i >= 0; i--) {
            AppleEngine *existing = cache[(NSUInteger)i];
            if ([existing.cacheKey isEqualToString:engine.cacheKey] ||
                (engine.interpolation && existing.interpolation)) {
                [cache removeObjectAtIndex:(NSUInteger)i];
            }
        }
        [cache addObject:engine];
        while (cache.count > 2) {
            [cache removeObjectAtIndex:0];
        }
    }
    if (engine.interpolation) {
        NSString *keyCopy = [engine.cacheKey copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSMutableArray<AppleEngine *> *c = warm_engine_cache();
            double now = CFAbsoluteTimeGetCurrent();
            @synchronized(c) {
                for (NSInteger i = (NSInteger)c.count - 1; i >= 0; i--) {
                    AppleEngine *e = c[(NSUInteger)i];
                    if (e.interpolation && [e.cacheKey isEqualToString:keyCopy] && (now - e.lastParkedAt) >= 29.5) {
                        [c removeObjectAtIndex:(NSUInteger)i];
                    }
                }
            }
        });
    }
}

@implementation AppleEngine
- (void)dealloc {
    [_processor endSession];
    if (_cachedNV12) CFRelease(_cachedNV12);
    if (_cachedRGBA) CFRelease(_cachedRGBA);
    if (_cachedPaddedNV12) CFRelease(_cachedPaddedNV12);
    if (_textureCache) CFRelease(_textureCache);
    if (_frcInputs) CFRelease(_frcInputs);
    if (_frcOutputs) CFRelease(_frcOutputs);
    if (_inputs) CFRelease(_inputs);
    if (_outputs) CFRelease(_outputs);
}
@end

typedef struct {
    uint32_t matrixCode;
    uint32_t is10Bit;
    uint32_t leftChroma;
    uint32_t _pad;
} FRCConvertParamsHost;

typedef struct {
    uint32_t matrixCode;
    uint32_t is10Bit;
    uint32_t splitX;
    uint32_t _pad;
} FRCSplitParamsHost;

typedef struct {
    float phase;
    uint32_t is10Bit;
    uint32_t topBandH;
    uint32_t botBandY;
} FRCSubGuardParamsHost;

static NSDictionary *makePoolPolicy(double maxAgeSeconds) {
    return @{
        (NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @0,
        (NSString *)kCVPixelBufferPoolMaximumBufferAgeKey: @(maxAgeSeconds),
    };
}

static NSDictionary *makeYUVAttributes(int w, int h, BOOL is10Bit) {
    OSType fmt = is10Bit
        ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    return @{
        (NSString *)kCVPixelBufferWidthKey: @(w),
        (NSString *)kCVPixelBufferHeightKey: @(h),
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(fmt),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
}

static id<MTLTexture> ensureMetalFXInTex(AppleMetalBridge *bridge, AppleEngine *mfx) {
    if (mfx.mfxInTex) return mfx.mfxInTex;
    if (!bridge || !mfx.spatialScaler || !mfx.mfxInWidth || !mfx.mfxInHeight) return nil;
    MTLTextureDescriptor *inDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:mfx.mfxInWidth height:mfx.mfxInHeight mipmapped:NO];
    inDesc.storageMode = MTLStorageModePrivate;
    inDesc.usage = mfx.spatialScaler.colorTextureUsage | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    mfx.mfxInTex = [bridge.device newTextureWithDescriptor:inDesc];
    return mfx.mfxInTex;
}

static id<MTLTexture> ensureMetalFXOutTex(AppleMetalBridge *bridge, AppleEngine *mfx) {
    if (mfx.mfxOutTex) return mfx.mfxOutTex;
    if (!bridge || !mfx.spatialScaler || !mfx.mfxOutWidth || !mfx.mfxOutHeight) return nil;
    MTLTextureDescriptor *outDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:mfx.mfxOutWidth height:mfx.mfxOutHeight mipmapped:NO];
    outDesc.storageMode = MTLStorageModePrivate;
    outDesc.usage = mfx.spatialScaler.outputTextureUsage | MTLTextureUsageShaderRead;
    mfx.mfxOutTex = [bridge.device newTextureWithDescriptor:outDesc];
    return mfx.mfxOutTex;
}

static id<MTLTexture> ensureMetalFXOrigTex(AppleMetalBridge *bridge, AppleEngine *mfx) {
    if (mfx.mfxOrigTex) return mfx.mfxOrigTex;
    if (!bridge || !mfx.spatialScaler || !mfx.mfxInWidth || !mfx.mfxInHeight) return nil;
    MTLTextureDescriptor *origDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:mfx.mfxInWidth height:mfx.mfxInHeight mipmapped:NO];
    origDesc.storageMode = MTLStorageModePrivate;
    origDesc.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    mfx.mfxOrigTex = [bridge.device newTextureWithDescriptor:origDesc];
    return mfx.mfxOrigTex;
}

static CVPixelBufferPoolRef ensureInputPool(AppleEngine *engine) {
    if (engine.inputs) return engine.inputs;
    if (!engine.inputPoolAttrs) return NULL;
    CVPixelBufferPoolRef pool = NULL;
    NSDictionary *policy = makePoolPolicy(0.25);
    if (CVPixelBufferPoolCreate(NULL, (__bridge CFDictionaryRef)policy, (__bridge CFDictionaryRef)engine.inputPoolAttrs, &pool) != kCVReturnSuccess) {
        return NULL;
    }
    engine.inputs = pool;
    return pool;
}

static CVPixelBufferPoolRef ensureOutputPool(AppleEngine *engine) {
    if (engine.outputs) return engine.outputs;
    if (!engine.outputPoolAttrs) return NULL;
    CVPixelBufferPoolRef pool = NULL;
    double age = engine.outputPoolMaxAge > 0 ? engine.outputPoolMaxAge : 0.25;
    NSDictionary *policy = makePoolPolicy(age);
    if (CVPixelBufferPoolCreate(NULL, (__bridge CFDictionaryRef)policy, (__bridge CFDictionaryRef)engine.outputPoolAttrs, &pool) != kCVReturnSuccess) {
        return NULL;
    }
    engine.outputs = pool;
    return pool;
}

static NSDictionary *withMetalCompatibility(NSDictionary *attrs) {
    NSMutableDictionary *dict = attrs ? [attrs mutableCopy] : [NSMutableDictionary dictionary];
    dict[(NSString *)kCVPixelBufferMetalCompatibilityKey] = @YES;
    if (!dict[(NSString *)kCVPixelBufferIOSurfacePropertiesKey]) {
        dict[(NSString *)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    }
    return dict;
}

static BOOL p010HasHDRHints(CVPixelBufferRef buf) {
    CFTypeRef trc = CVBufferCopyAttachment(buf, kCVImageBufferTransferFunctionKey, NULL);
    BOOL isHDRTrc = trc && (CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) ||
                            CFEqual(trc, kCVImageBufferTransferFunction_ITU_R_2100_HLG));
    if (trc) CFRelease(trc);
    if (isHDRTrc) return YES;
    CFTypeRef prim = CVBufferCopyAttachment(buf, kCVImageBufferColorPrimariesKey, NULL);
    BOOL isBT2020Prim = prim && CFEqual(prim, kCVImageBufferColorPrimaries_ITU_R_2020);
    if (prim) CFRelease(prim);
    return isBT2020Prim;
}

static uint32_t detectYCbCrMatrixCode(CVPixelBufferRef buf) {
    if (!buf) return 0;
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(buf) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    CFTypeRef mat = CVBufferCopyAttachment(buf, kCVImageBufferYCbCrMatrixKey, NULL);
    if (mat) {
        uint32_t code = 0;
        if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_709_2)) {
            code = 0;
        } else if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_601_4)) {
            code = 1;
        } else if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_2020)) {
            code = 2;
        } else if (is10Bit && p010HasHDRHints(buf)) {
            code = 2;
        }
        CFRelease(mat);
        return code;
    }
    return (is10Bit && p010HasHDRHints(buf)) ? 2u : 0u;
}

static uint32_t detectLeftChroma(CVPixelBufferRef buf) {
    if (!buf) return 0;
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(buf) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    CFTypeRef loc = CVBufferCopyAttachment(buf, kCVImageBufferChromaLocationTopFieldKey, NULL);
    if (!loc) return is10Bit ? 1u : 0u;
    uint32_t isLeft = CFEqual(loc, kCVImageBufferChromaLocation_Left) ? 1u : 0u;
    CFRelease(loc);
    return isLeft;
}

static void tagCenteredChroma(CVPixelBufferRef dst) {
    if (!dst) return;
    CVBufferSetAttachment(dst, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(dst, kCVImageBufferChromaLocationBottomFieldKey, kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
}

static void stampResolvedMatrixIfMissing(CVPixelBufferRef dst, uint32_t matrixCode) {
    if (!dst) return;
    if (!CVBufferHasAttachment(dst, kCVImageBufferYCbCrMatrixKey)) {
        CFStringRef mat = (matrixCode == 2u) ? kCVImageBufferYCbCrMatrix_ITU_R_2020
                        : (matrixCode == 1u ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2);
        CVBufferSetAttachment(dst, kCVImageBufferYCbCrMatrixKey, mat, kCVAttachmentMode_ShouldPropagate);
    }
    if (!CVBufferHasAttachment(dst, kCVImageBufferColorPrimariesKey)) {
        CFStringRef prim = (matrixCode == 2u) ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2;
        CVBufferSetAttachment(dst, kCVImageBufferColorPrimariesKey, prim, kCVAttachmentMode_ShouldPropagate);
    }
    if (!CVBufferHasAttachment(dst, kCVImageBufferTransferFunctionKey)) {
        CFStringRef trc = (matrixCode == 2u) ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2;
        CVBufferSetAttachment(dst, kCVImageBufferTransferFunctionKey, trc, kCVAttachmentMode_ShouldPropagate);
    }
}

static BOOL encodeYUVToTexture(AppleMetalBridge *bridge,
                               CVMetalTextureCacheRef cache,
                               id<MTLCommandBuffer> cmd,
                               CVPixelBufferRef srcYUV,
                               id<MTLTexture> outTex,
                               uint32_t matrixCode) {
    size_t w = outTex.width;
    size_t h = outTex.height;
    size_t uvW = CVPixelBufferGetWidthOfPlane(srcYUV, 1);
    size_t uvH = CVPixelBufferGetHeightOfPlane(srcYUV, 1);
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(srcYUV) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    MTLPixelFormat yFmt = is10Bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    MTLPixelFormat uvFmt = is10Bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
    CVMetalTextureRef yRef = NULL, uvRef = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, srcYUV, NULL, yFmt, w, h, 0, &yRef) != kCVReturnSuccess ||
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, srcYUV, NULL, uvFmt, uvW, uvH, 1, &uvRef) != kCVReturnSuccess) {
        if (yRef) CFRelease(yRef);
        if (uvRef) CFRelease(uvRef);
        return NO;
    }
    FRCConvertParamsHost params = { matrixCode, is10Bit ? 1u : 0u, detectLeftChroma(srcYUV), 0u };
    id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
    [enc setComputePipelineState:bridge.nv12ToRGBA];
    [enc setTexture:CVMetalTextureGetTexture(yRef) atIndex:0];
    [enc setTexture:CVMetalTextureGetTexture(uvRef) atIndex:1];
    [enc setTexture:outTex atIndex:2];
    [enc setBytes:&params length:sizeof(params) atIndex:0];
    [enc dispatchThreads:MTLSizeMake(uvW, uvH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [enc endEncoding];
    CFRelease(yRef);
    CFRelease(uvRef);
    return YES;
}

static BOOL encodeTextureToYUV(AppleMetalBridge *bridge,
                               CVMetalTextureCacheRef cache,
                               id<MTLCommandBuffer> cmd,
                               id<MTLTexture> inTex,
                               CVPixelBufferRef dstYUV,
                               uint32_t matrixCode) {
    size_t w = CVPixelBufferGetWidth(dstYUV);
    size_t h = CVPixelBufferGetHeight(dstYUV);
    size_t uvW = CVPixelBufferGetWidthOfPlane(dstYUV, 1);
    size_t uvH = CVPixelBufferGetHeightOfPlane(dstYUV, 1);
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(dstYUV) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    MTLPixelFormat yFmt = is10Bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    MTLPixelFormat uvFmt = is10Bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
    CVMetalTextureRef yRef = NULL, uvRef = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, dstYUV, NULL, yFmt, w, h, 0, &yRef) != kCVReturnSuccess ||
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, dstYUV, NULL, uvFmt, uvW, uvH, 1, &uvRef) != kCVReturnSuccess) {
        if (yRef) CFRelease(yRef);
        if (uvRef) CFRelease(uvRef);
        return NO;
    }
    FRCConvertParamsHost params = { matrixCode, is10Bit ? 1u : 0u, 0u, 0u };
    id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
    [enc setComputePipelineState:bridge.rgbaToNV12];
    [enc setTexture:inTex atIndex:0];
    [enc setTexture:CVMetalTextureGetTexture(yRef) atIndex:1];
    [enc setTexture:CVMetalTextureGetTexture(uvRef) atIndex:2];
    [enc setBytes:&params length:sizeof(params) atIndex:0];
    [enc dispatchThreads:MTLSizeMake(uvW, uvH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [enc endEncoding];
    CFRelease(yRef);
    CFRelease(uvRef);
    return YES;
}

static BOOL encodeSplitTextureToYUV(AppleMetalBridge *bridge,
                                    CVMetalTextureCacheRef cache,
                                    id<MTLCommandBuffer> cmd,
                                    id<MTLTexture> upTex,
                                    id<MTLTexture> origTex,
                                    CVPixelBufferRef dstYUV,
                                    uint32_t matrixCode,
                                    uint32_t splitX) {
    size_t w = CVPixelBufferGetWidth(dstYUV);
    size_t h = CVPixelBufferGetHeight(dstYUV);
    size_t uvW = CVPixelBufferGetWidthOfPlane(dstYUV, 1);
    size_t uvH = CVPixelBufferGetHeightOfPlane(dstYUV, 1);
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(dstYUV) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    MTLPixelFormat yFmt = is10Bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    MTLPixelFormat uvFmt = is10Bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
    CVMetalTextureRef yRef = NULL, uvRef = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, dstYUV, NULL, yFmt, w, h, 0, &yRef) != kCVReturnSuccess ||
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, dstYUV, NULL, uvFmt, uvW, uvH, 1, &uvRef) != kCVReturnSuccess) {
        if (yRef) CFRelease(yRef);
        if (uvRef) CFRelease(uvRef);
        return NO;
    }
    FRCSplitParamsHost params = { matrixCode, is10Bit ? 1u : 0u, splitX, 0u };
    id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
    [enc setComputePipelineState:bridge.rgbaSplitToNV12];
    [enc setTexture:upTex atIndex:0];
    [enc setTexture:origTex atIndex:1];
    [enc setTexture:CVMetalTextureGetTexture(yRef) atIndex:2];
    [enc setTexture:CVMetalTextureGetTexture(uvRef) atIndex:3];
    [enc setBytes:&params length:sizeof(params) atIndex:0];
    [enc dispatchThreads:MTLSizeMake(uvW, uvH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [enc endEncoding];
    CFRelease(yRef);
    CFRelease(uvRef);
    return YES;
}

static BOOL encodeNV12ToRGBA16F(AppleMetalBridge *bridge,
                                CVMetalTextureCacheRef cache,
                                id<MTLCommandBuffer> cmd,
                                CVPixelBufferRef srcYUV,
                                CVPixelBufferRef dstRGBA,
                                uint32_t matrixCode) {
    size_t w = CVPixelBufferGetWidth(dstRGBA);
    size_t h = CVPixelBufferGetHeight(dstRGBA);
    CVMetalTextureRef outRef = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, dstRGBA, NULL, MTLPixelFormatRGBA16Float, w, h, 0, &outRef) != kCVReturnSuccess) {
        return NO;
    }
    BOOL ok = encodeYUVToTexture(bridge, cache, cmd, srcYUV, CVMetalTextureGetTexture(outRef), matrixCode);
    CFRelease(outRef);
    return ok;
}

static BOOL encodeRGBA16FToNV12(AppleMetalBridge *bridge,
                                CVMetalTextureCacheRef cache,
                                id<MTLCommandBuffer> cmd,
                                CVPixelBufferRef srcRGBA,
                                CVPixelBufferRef dstYUV,
                                uint32_t matrixCode) {
    size_t w = CVPixelBufferGetWidth(dstYUV);
    size_t h = CVPixelBufferGetHeight(dstYUV);
    CVMetalTextureRef inRef = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, srcRGBA, NULL, MTLPixelFormatRGBA16Float, w, h, 0, &inRef) != kCVReturnSuccess) {
        return NO;
    }
    BOOL ok = encodeTextureToYUV(bridge, cache, cmd, CVMetalTextureGetTexture(inRef), dstYUV, matrixCode);
    CFRelease(inRef);
    return ok;
}

static BOOL encodeRGBA16FSplitToNV12(AppleMetalBridge *bridge,
                                     CVMetalTextureCacheRef cache,
                                     id<MTLCommandBuffer> cmd,
                                     CVPixelBufferRef interpRGBA,
                                     CVPixelBufferRef origRGBA,
                                     CVPixelBufferRef dstYUV,
                                     uint32_t matrixCode,
                                     uint32_t splitX) {
    size_t w = CVPixelBufferGetWidth(dstYUV);
    size_t h = CVPixelBufferGetHeight(dstYUV);
    CVMetalTextureRef upRef = NULL, origRef = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, interpRGBA, NULL, MTLPixelFormatRGBA16Float, w, h, 0, &upRef) != kCVReturnSuccess ||
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, origRGBA, NULL, MTLPixelFormatRGBA16Float, w, h, 0, &origRef) != kCVReturnSuccess) {
        if (upRef) CFRelease(upRef);
        if (origRef) CFRelease(origRef);
        return NO;
    }
    BOOL ok = encodeSplitTextureToYUV(bridge, cache, cmd, CVMetalTextureGetTexture(upRef), CVMetalTextureGetTexture(origRef), dstYUV, matrixCode, splitX);
    CFRelease(upRef);
    CFRelease(origRef);
    return ok;
}

static BOOL encodeNV12SplitCopy(AppleMetalBridge *bridge,
                                CVMetalTextureCacheRef cache,
                                id<MTLCommandBuffer> cmd,
                                CVPixelBufferRef origYUV,
                                CVPixelBufferRef interpYUV,
                                CVPixelBufferRef dstYUV,
                                uint32_t splitX) {
    size_t w = CVPixelBufferGetWidth(dstYUV);
    size_t h = CVPixelBufferGetHeight(dstYUV);
    size_t uvW = CVPixelBufferGetWidthOfPlane(dstYUV, 1);
    size_t uvH = CVPixelBufferGetHeightOfPlane(dstYUV, 1);
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(dstYUV) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    MTLPixelFormat yFmt = is10Bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    MTLPixelFormat uvFmt = is10Bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
    CVMetalTextureRef oY = NULL, oUV = NULL, iY = NULL, iUV = NULL, dY = NULL, dUV = NULL;
    BOOL ok = (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, origYUV, NULL, yFmt, w, h, 0, &oY) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, origYUV, NULL, uvFmt, uvW, uvH, 1, &oUV) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, interpYUV, NULL, yFmt, w, h, 0, &iY) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, interpYUV, NULL, uvFmt, uvW, uvH, 1, &iUV) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, dstYUV, NULL, yFmt, w, h, 0, &dY) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, dstYUV, NULL, uvFmt, uvW, uvH, 1, &dUV) == kCVReturnSuccess);
    if (ok) {
        id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
        [enc setComputePipelineState:bridge.nv12SplitCopy];
        [enc setTexture:CVMetalTextureGetTexture(oY) atIndex:0];
        [enc setTexture:CVMetalTextureGetTexture(oUV) atIndex:1];
        [enc setTexture:CVMetalTextureGetTexture(iY) atIndex:2];
        [enc setTexture:CVMetalTextureGetTexture(iUV) atIndex:3];
        [enc setTexture:CVMetalTextureGetTexture(dY) atIndex:4];
        [enc setTexture:CVMetalTextureGetTexture(dUV) atIndex:5];
        [enc setBytes:&splitX length:sizeof(splitX) atIndex:0];
        [enc dispatchThreads:MTLSizeMake(uvW, uvH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];
    }
    if (oY) CFRelease(oY);
    if (oUV) CFRelease(oUV);
    if (iY) CFRelease(iY);
    if (iUV) CFRelease(iUV);
    if (dY) CFRelease(dY);
    if (dUV) CFRelease(dUV);
    return ok;
}

static BOOL hasRequiredExtendedPixels(AppleEngine *engine, CVPixelBufferRef buf) {
    if (!buf) return NO;
    if (engine.reqExtRight == 0 && engine.reqExtBottom == 0) return YES;
    size_t extL = 0, extR = 0, extT = 0, extB = 0;
    CVPixelBufferGetExtendedPixels(buf, &extL, &extR, &extT, &extB);
    return (extR >= engine.reqExtRight) && (extB >= engine.reqExtBottom);
}

static CVMetalTextureCacheRef ensureEngineTextureCache(AppleEngine *engine, AppleMetalBridge *bridge) {
    if (engine.textureCache) return engine.textureCache;
    if (!bridge) return NULL;
    CVMetalTextureCacheRef cache = NULL;
    if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, bridge.device, NULL, &cache) == kCVReturnSuccess && cache) {
        engine.textureCache = cache;
    }
    return engine.textureCache;
}

static BOOL encodeNV12PadCopy(AppleMetalBridge *bridge,
                              CVMetalTextureCacheRef cache,
                              id<MTLCommandBuffer> cmd,
                              CVPixelBufferRef srcYUV,
                              CVPixelBufferRef dstYUV) {
    if (!bridge || !cache || !cmd || !srcYUV || !dstYUV) return NO;
    size_t srcW = CVPixelBufferGetWidth(srcYUV);
    size_t srcH = CVPixelBufferGetHeight(srcYUV);
    size_t srcUVW = CVPixelBufferGetWidthOfPlane(srcYUV, 1);
    size_t srcUVH = CVPixelBufferGetHeightOfPlane(srcYUV, 1);
    size_t extL = 0, extR = 0, extT = 0, extB = 0;
    CVPixelBufferGetExtendedPixels(dstYUV, &extL, &extR, &extT, &extB);
    size_t dstW = CVPixelBufferGetWidth(dstYUV) + extR;
    size_t dstH = CVPixelBufferGetHeight(dstYUV) + extB;
    size_t dstUVW = CVPixelBufferGetWidthOfPlane(dstYUV, 1) + (extR / 2);
    size_t dstUVH = CVPixelBufferGetHeightOfPlane(dstYUV, 1) + (extB / 2);
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(dstYUV) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    MTLPixelFormat yFmt = is10Bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    MTLPixelFormat uvFmt = is10Bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
    CVMetalTextureRef sY = NULL, sUV = NULL, dY = NULL, dUV = NULL;
    BOOL ok = (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, srcYUV, NULL, yFmt, srcW, srcH, 0, &sY) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, srcYUV, NULL, uvFmt, srcUVW, srcUVH, 1, &sUV) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, dstYUV, NULL, yFmt, dstW, dstH, 0, &dY) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, dstYUV, NULL, uvFmt, dstUVW, dstUVH, 1, &dUV) == kCVReturnSuccess);
    if (ok) {
        size_t gridW = MAX(dstUVW, (dstW + 1) / 2);
        size_t gridH = MAX(dstUVH, (dstH + 1) / 2);
        id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
        [enc setComputePipelineState:bridge.nv12PadCopy];
        [enc setTexture:CVMetalTextureGetTexture(sY) atIndex:0];
        [enc setTexture:CVMetalTextureGetTexture(sUV) atIndex:1];
        [enc setTexture:CVMetalTextureGetTexture(dY) atIndex:2];
        [enc setTexture:CVMetalTextureGetTexture(dUV) atIndex:3];
        [enc dispatchThreads:MTLSizeMake(gridW, gridH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];
    }
    if (sY) CFRelease(sY);
    if (sUV) CFRelease(sUV);
    if (dY) CFRelease(dY);
    if (dUV) CFRelease(dUV);
    return ok;
}

static BOOL encodeRGBA16FSubtitleGuard(AppleMetalBridge *bridge,
                                       CVMetalTextureCacheRef cache,
                                       id<MTLCommandBuffer> cmd,
                                       CVPixelBufferRef prevRGBA,
                                       CVPixelBufferRef currRGBA,
                                       CVPixelBufferRef interpRGBA,
                                       float phase,
                                       BOOL is10Bit) {
    if (!bridge || !bridge.rgbaSubtitleGuard || !cache || !cmd || !prevRGBA || !currRGBA || !interpRGBA) return NO;
    size_t w = CVPixelBufferGetWidth(interpRGBA);
    size_t h = CVPixelBufferGetHeight(interpRGBA);
    if (w < 16 || h < 16) return YES;
    uint32_t topBandH = (uint32_t)lroundf((float)h * 0.14f);
    uint32_t botBandY = (uint32_t)lroundf((float)h * 0.78f);
    if (botBandY < topBandH) botBandY = topBandH;
    if (botBandY > (uint32_t)h) botBandY = (uint32_t)h;
    uint32_t bandRows = topBandH + ((uint32_t)h - botBandY);
    if (bandRows == 0u) return YES;
    CVMetalTextureRef prevRef = NULL, currRef = NULL, interpRef = NULL;
    BOOL ok = (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, prevRGBA, NULL, MTLPixelFormatRGBA16Float, w, h, 0, &prevRef) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, currRGBA, NULL, MTLPixelFormatRGBA16Float, w, h, 0, &currRef) == kCVReturnSuccess &&
               CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, interpRGBA, NULL, MTLPixelFormatRGBA16Float, w, h, 0, &interpRef) == kCVReturnSuccess);
    if (ok) {
        FRCSubGuardParamsHost params = { phase, is10Bit ? 1u : 0u, topBandH, botBandY };
        id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
        [enc setComputePipelineState:bridge.rgbaSubtitleGuard];
        [enc setTexture:CVMetalTextureGetTexture(prevRef) atIndex:0];
        [enc setTexture:CVMetalTextureGetTexture(currRef) atIndex:1];
        [enc setTexture:CVMetalTextureGetTexture(interpRef) atIndex:2];
        [enc setBytes:&params length:sizeof(params) atIndex:0];
        [enc dispatchThreads:MTLSizeMake(w, bandRows, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];
    }
    if (prevRef) CFRelease(prevRef);
    if (currRef) CFRelease(currRef);
    if (interpRef) CFRelease(interpRef);
    return ok;
}

static void *create_apple_engine(int w, int h, int fi, float scale, int multiplier, int quality, BOOL is10Bit) { @autoreleasepool {
    id<VTFrameProcessorConfiguration> config = nil;
    int mult = (multiplier == 4) ? 4 : 2;
    int effectiveQuality = (quality >= 2) ? 2 : (quality == 1 ? 1 : 0);
    // 10-bit P010 HDR10 always routes through VTFrameRateConversionConfiguration (64RGBAHalf)
    // to preserve full 10-bit PQ/HLG precision.
    if (fi && is10Bit && effectiveQuality == 0) {
        effectiveQuality = 1;
    }
    if (fi) {
        if (effectiveQuality > 0) {
            if (@available(macOS 15.4, *)) {
                if (![VTFrameRateConversionConfiguration isSupported] || w > 8192 || h > 4320) return NULL;
                VTFrameRateConversionConfigurationQualityPrioritization prio =
                    (effectiveQuality >= 2)
                        ? VTFrameRateConversionConfigurationQualityPrioritizationQuality
                        : VTFrameRateConversionConfigurationQualityPrioritizationNormal;
                config = [[VTFrameRateConversionConfiguration alloc]
                    initWithFrameWidth:w
                           frameHeight:h
                    usePrecomputedFlow:NO
                 qualityPrioritization:prio
                              revision:[VTFrameRateConversionConfiguration defaultRevision]];
            } else {
                return NULL;
            }
        } else {
            BOOL lowLatencyOK = NO;
            if (@available(macOS 26.0, *)) {
                BOOL dimsSupported = NO;
                if (@available(macOS 27.0, *)) {
                    dimsSupported = [VTLowLatencyFrameInterpolationConfiguration isSupported] &&
                        MAX(w,h) <= [VTLowLatencyFrameInterpolationConfiguration maximumDimensionForSpatialScaleFactor:1] &&
                        (int64_t)w*h <= [VTLowLatencyFrameInterpolationConfiguration maximumPixelCountForSpatialScaleFactor:1];
                } else {
                    dimsSupported = [VTLowLatencyFrameInterpolationConfiguration isSupported] && w <= 8192 && h <= 4320;
                }
                if (dimsSupported) {
                    config = [[VTLowLatencyFrameInterpolationConfiguration alloc]
                        initWithFrameWidth:w frameHeight:h numberOfInterpolatedFrames:(mult - 1)];
                    lowLatencyOK = (config != nil);
                }
            }
            if (!lowLatencyOK) {
                if (@available(macOS 15.4, *)) {
                    if (![VTFrameRateConversionConfiguration isSupported] || w > 8192 || h > 4320) return NULL;
                    effectiveQuality = 1;
                    config = [[VTFrameRateConversionConfiguration alloc]
                        initWithFrameWidth:w
                               frameHeight:h
                        usePrecomputedFlow:NO
                     qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationNormal
                                  revision:[VTFrameRateConversionConfiguration defaultRevision]];
                } else {
                    return NULL;
                }
            }
        }
    } else {
        if (![VTLowLatencySuperResolutionScalerConfiguration isSupported] ||
            ![[VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:w frameHeight:h] containsObject:@(scale)]) return NULL;
        config=[[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:w frameHeight:h scaleFactor:scale];
    }
    if (!config) return NULL;

    BOOL supportsNV12 = [config.frameSupportedPixelFormats containsObject:@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)];
    BOOL supportsRGBA16F = [config.frameSupportedPixelFormats containsObject:@(kCVPixelFormatType_64RGBAHalf)];
    if (is10Bit) {
        if (!(fi && supportsRGBA16F)) return NULL;
    } else if (!supportsNV12 && !(fi && supportsRGBA16F)) {
        return NULL;
    }

    NSString *cacheKey = [NSString stringWithFormat:@"%dx%d|fi=%d|s=%d|m=%d|q=%d|b10=%d",
                          w, h, fi ? 1 : 0, (int)lroundf(scale * 100.0f), mult, effectiveQuality, is10Bit ? 1 : 0];
    AppleEngine *warm = pop_warm_engine(cacheKey);
    if (warm) {
        return (__bridge_retained void *)warm;
    }

    AppleEngine *engine = [AppleEngine new];
    engine.cacheKey = cacheKey;
    engine.interpolation = fi;
    engine.is10Bit = is10Bit;
    engine.usesRGBA16F = (is10Bit || (!supportsNV12 && supportsRGBA16F));
    engine.multiplier = mult;
    engine.quality = effectiveQuality;
    engine.hasSubmitted = NO;

    if (engine.usesRGBA16F) {
        AppleMetalBridge *bridge = [AppleMetalBridge shared];
        if (!bridge) return NULL;
        CVMetalTextureCacheRef cache = NULL;
        if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, bridge.device, NULL, &cache) != kCVReturnSuccess || !cache) {
            return NULL;
        }
        engine.textureCache = cache;

        NSDictionary *yuvAttrs = makeYUVAttributes(w, h, is10Bit);
        engine.inputPoolAttrs = yuvAttrs;
        engine.outputPoolAttrs = yuvAttrs;
        engine.outputPoolMaxAge = is10Bit ? 0.20 : 0.25;

        NSDictionary *frcInAttrs = withMetalCompatibility(config.sourcePixelBufferAttributes);
        NSDictionary *frcOutAttrs = withMetalCompatibility(config.destinationPixelBufferAttributes);
        NSDictionary *frcPolicy = makePoolPolicy(0.15);
        CVPixelBufferPoolRef frcIn = NULL, frcOut = NULL;
        if (CVPixelBufferPoolCreate(NULL, (__bridge CFDictionaryRef)frcPolicy, (__bridge CFDictionaryRef)frcInAttrs, &frcIn) != kCVReturnSuccess ||
            CVPixelBufferPoolCreate(NULL, (__bridge CFDictionaryRef)frcPolicy, (__bridge CFDictionaryRef)frcOutAttrs, &frcOut) != kCVReturnSuccess) {
            if (frcIn) CFRelease(frcIn);
            if (frcOut) CFRelease(frcOut);
            return NULL;
        }
        engine.frcInputs = frcIn;
        engine.frcOutputs = frcOut;
    } else {
        NSDictionary *srcAttrs = config.sourcePixelBufferAttributes;
        engine.reqExtRight = [srcAttrs[(NSString *)kCVPixelBufferExtendedPixelsRightKey] unsignedLongValue];
        engine.reqExtBottom = [srcAttrs[(NSString *)kCVPixelBufferExtendedPixelsBottomKey] unsignedLongValue];
        engine.inputPoolAttrs = withMetalCompatibility(srcAttrs);
        engine.outputPoolAttrs = withMetalCompatibility(config.destinationPixelBufferAttributes);
        engine.outputPoolMaxAge = 0.25;
        if (!ensureOutputPool(engine)) return NULL;
    }

    engine.processor = [VTFrameProcessor new];
    NSError *error = nil;
    if (![engine.processor startSessionWithConfiguration:config error:&error]) {
        NSLog(@"IIVE Apple session unavailable: %@", error);
        return NULL;
    }
    return (__bridge_retained void *)engine;
}}

void *iive_apple_create(int w, int h, int fi, float scale) {
    return create_apple_engine(w, h, fi, scale, 2, 0, NO);
}
void *iive_apple_create_metalfx(int w, int h, float scale, int is_10bit) { @autoreleasepool {
    if (w < 64 || h < 64 || (w & 1) || (h & 1)) return NULL;
    float clampedScale = fmaxf(1.25f, fminf(3.0f, scale > 0 ? scale : 2.0f));
    int outW = ((int)lroundf((float)w * clampedScale)) & ~1;
    int outH = ((int)lroundf((float)h * clampedScale)) & ~1;
    if (outW <= w || outH <= h || outW > 7680 || outH > 4320) return NULL;
    AppleMetalBridge *bridge = [AppleMetalBridge shared];
    if (!bridge || ![MTLFXSpatialScalerDescriptor supportsDevice:bridge.device]) return NULL;
    BOOL b10 = (is_10bit != 0);
    NSString *cacheKey = [NSString stringWithFormat:@"mfx|%dx%d->%dx%d|b10=%d", w, h, outW, outH, b10 ? 1 : 0];
    AppleEngine *warm = pop_warm_engine(cacheKey);
    if (warm) return (__bridge_retained void *)warm;

    MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
    desc.inputWidth = (NSUInteger)w;
    desc.inputHeight = (NSUInteger)h;
    desc.outputWidth = (NSUInteger)outW;
    desc.outputHeight = (NSUInteger)outH;
    desc.colorTextureFormat = MTLPixelFormatRGBA16Float;
    desc.outputTextureFormat = MTLPixelFormatRGBA16Float;
    // Both SDR gamma and 10-bit PQ/HLG signals are perceptually encoded in [0, 1].
    desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    id<MTLFXSpatialScaler> scaler = [desc newSpatialScalerWithDevice:bridge.device];
    if (!scaler) return NULL;

    CVMetalTextureCacheRef cache = NULL;
    if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, bridge.device, NULL, &cache) != kCVReturnSuccess || !cache) return NULL;
    NSDictionary *outAttrs = makeYUVAttributes(outW, outH, b10);
    BOOL isLargeOut = ((int64_t)outW * (int64_t)outH >= 3840LL * 2160LL) || b10;
    NSDictionary *outPolicy = makePoolPolicy(isLargeOut ? 0.15 : 0.25);
    CVPixelBufferPoolRef yuvOut = NULL;
    if (CVPixelBufferPoolCreate(NULL, (__bridge CFDictionaryRef)outPolicy, (__bridge CFDictionaryRef)outAttrs, &yuvOut) != kCVReturnSuccess) {
        CFRelease(cache);
        return NULL;
    }
    AppleEngine *engine = [AppleEngine new];
    engine.cacheKey = cacheKey;
    engine.isMetalFX = YES;
    engine.is10Bit = b10;
    engine.spatialScaler = scaler;
    engine.mfxInWidth = (NSUInteger)w;
    engine.mfxInHeight = (NSUInteger)h;
    engine.mfxOutWidth = (NSUInteger)outW;
    engine.mfxOutHeight = (NSUInteger)outH;
    engine.inputPoolAttrs = makeYUVAttributes(w, h, b10);
    engine.outputPoolAttrs = outAttrs;
    engine.outputPoolMaxAge = isLargeOut ? 0.15 : 0.25;
    engine.textureCache = cache;
    engine.outputs = yuvOut;
    return (__bridge_retained void *)engine;
}}
void *iive_apple_create_fi(int w, int h, int multiplier) {
    return create_apple_engine(w, h, 1, 1.0f, multiplier, 0, NO);
}
void *iive_apple_create_fi_ex(int w, int h, int multiplier, int quality) {
    return create_apple_engine(w, h, 1, 1.0f, multiplier, quality, NO);
}
void *iive_apple_create_fi_hdr(int w, int h, int multiplier, int quality, int is_10bit) {
    return create_apple_engine(w, h, 1, 1.0f, multiplier, quality, is_10bit != 0);
}

// Single-flight async prewarm for upcoming or first-frame FI sessions.
// Tracks failed keys so unsupported configurations immediately report failure.
static NSMutableSet<NSString *> *failed_prewarm_keys(void) {
    static NSMutableSet<NSString *> *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ set = [NSMutableSet set]; });
    return set;
}
static NSMutableSet<NSString *> *in_flight_prewarm_keys(void) {
    static NSMutableSet<NSString *> *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ set = [NSMutableSet set]; });
    return set;
}
static void schedule_fi_prewarm(int w, int h, int multiplier, int quality, int is_10bit, dispatch_qos_class_t qos) {
    if (w < 64 || h < 64 || (w & 1) || (h & 1) || w > 8192 || h > 4320) return;
    BOOL b10 = (is_10bit != 0);
    int mult = (multiplier == 4) ? 4 : 2;
    int q = (quality >= 2) ? 2 : (quality == 1 ? 1 : 0);
    if (b10 && q == 0) q = 1;
    NSString *key = [NSString stringWithFormat:@"%dx%d|fi=1|s=100|m=%d|q=%d|b10=%d", w, h, mult, q, b10 ? 1 : 0];
    if (has_warm_engine(key)) return;
    NSMutableSet<NSString *> *failed = failed_prewarm_keys();
    @synchronized(failed) {
        if ([failed containsObject:key]) return;
    }
    NSMutableSet<NSString *> *inFlight = in_flight_prewarm_keys();
    @synchronized(inFlight) {
        if ([inFlight containsObject:key] || inFlight.count >= 4) return;
        [inFlight addObject:key];
    }
    static dispatch_queue_t prewarmQueue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        prewarmQueue = dispatch_queue_create("org.iive.apple.prewarm", attr);
    });
    dispatch_block_t work = dispatch_block_create_with_qos_class(0, qos, 0, ^{
        @autoreleasepool {
            if (!has_warm_engine(key)) {
                void *handle = create_apple_engine(w, h, 1, 1.0f, mult, q, b10);
                if (handle) {
                    // Run one dummy 2-frame inference off the playback thread so VideoToolbox's
                    // lazy ANE/Metal optical-flow compilation (~400ms on first run) completes
                    // before parking the engine, eliminating first-frame catch-up drops.
                    CVPixelBufferRef dPrev = iive_apple_input(handle);
                    CVPixelBufferRef dCurr = iive_apple_input(handle);
                    if (dPrev && dCurr) {
                        CVPixelBufferRef dOuts[3] = {NULL, NULL, NULL};
                        int got = iive_apple_process_fi_ex(handle, dCurr, dPrev, 1.0 / 24.0, 0.0, true, dOuts, 1);
                        for (int k = 0; k < got; k++) {
                            if (dOuts[k]) CVPixelBufferRelease(dOuts[k]);
                        }
                    }
                    if (dPrev) CVPixelBufferRelease(dPrev);
                    if (dCurr) CVPixelBufferRelease(dCurr);
                    iive_apple_destroy(handle);
                } else {
                    @synchronized(failed) { [failed addObject:key]; }
                }
            }
            @synchronized(inFlight) { [inFlight removeObject:key]; }
        }
    });
    dispatch_async(prewarmQueue, work);
}
void iive_apple_prewarm_fi_hdr(int w, int h, int multiplier, int quality, int is_10bit) {
    schedule_fi_prewarm(w, h, multiplier, quality, is_10bit, QOS_CLASS_BACKGROUND);
}
void iive_apple_prewarm_fi(int w, int h, int multiplier, int quality) {
    schedule_fi_prewarm(w, h, multiplier, quality, 0, QOS_CLASS_BACKGROUND);
}
void *iive_apple_try_acquire_fi_hdr(int w, int h, int multiplier, int quality, int is_10bit, int *out_state) { @autoreleasepool {
    if (out_state) *out_state = -1;
    if (w < 64 || h < 64 || (w & 1) || (h & 1) || w > 8192 || h > 4320) return NULL;
    BOOL b10 = (is_10bit != 0);
    int mult = (multiplier == 4) ? 4 : 2;
    int q = (quality >= 2) ? 2 : (quality == 1 ? 1 : 0);
    if (b10 && q == 0) q = 1;
    NSString *key = [NSString stringWithFormat:@"%dx%d|fi=1|s=100|m=%d|q=%d|b10=%d", w, h, mult, q, b10 ? 1 : 0];
    AppleEngine *warm = pop_warm_engine(key);
    if (warm) {
        if (out_state) *out_state = 1;
        return (__bridge_retained void *)warm;
    }
    NSMutableSet<NSString *> *failed = failed_prewarm_keys();
    @synchronized(failed) {
        if ([failed containsObject:key]) {
            if (out_state) *out_state = -1;
            return NULL;
        }
    }
    schedule_fi_prewarm(w, h, multiplier, quality, is_10bit, QOS_CLASS_USER_INITIATED);
    if (out_state) *out_state = 0;
    return NULL;
}}

bool iive_apple_accepts_left_chroma(void *handle) {
    if (!handle) return false;
    AppleEngine *engine = (__bridge AppleEngine *)handle;
    return engine.usesRGBA16F || engine.isMetalFX;
}

CVPixelBufferRef iive_apple_input(void *handle) {
    if (!handle) return NULL;
    AppleEngine *engine = (__bridge AppleEngine *)handle;
    CVPixelBufferPoolRef pool = ensureInputPool(engine);
    if (!pool) return NULL;
    CVPixelBufferRef pixels = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pixels);
    return pixels;
}

#define IIVE_MAX_FI_OUTS 7

int iive_apple_process_fi_split(void *handle, CVPixelBufferRef current, CVPixelBufferRef previous, double pts, double prev, bool random_access, float split, CVPixelBufferRef *outputs, int max_outputs) { @autoreleasepool {
    if (!handle || !current || !previous || !outputs || max_outputs <= 0) return 0;
    AppleEngine *engine = (__bridge AppleEngine *)handle;
    if (!engine.interpolation) return 0;
    int mult = engine.multiplier == 4 ? 4 : 2;
    int fullCount = mult - 1;
    // VTFrameRateConversionParameters (quality > 0) accepts arbitrary phase counts (up to IIVE_MAX_FI_OUTS),
    // enabling dynamic 1s/2s/3s anime cadence interpolation (e.g. 8fps -> 48/60fps = 5-7 frames).
    // VTLowLatencyFrameInterpolationParameters (quality == 0) is fixed to mult - 1.
    int maxAllowed = (engine.quality > 0) ? IIVE_MAX_FI_OUTS : fullCount;
    int reqCount = max_outputs < maxAllowed ? max_outputs : maxAllowed;
    if (reqCount <= 0) return 0;
    int genCount = (engine.quality > 0) ? reqCount : fullCount;
    int phaseDenom = genCount + 1;
    float clampedSplit = fminf(1.0f, fmaxf(0.0f, split));
    BOOL wantSplit = (clampedSplit > 0.001f);

    CVPixelBufferRef procCurr = current;
    CVPixelBufferRef procPrev = previous;
    CVPixelBufferRef ownedCurrRGBA = NULL;
    CVPixelBufferRef ownedPrevRGBA = NULL;
    CVPixelBufferRef ownedCurrPad = NULL;
    CVPixelBufferRef ownedPrevPad = NULL;
    CVPixelBufferPoolRef destPool = engine.usesRGBA16F ? engine.frcOutputs : engine.outputs;
    BOOL prevCached = NO;
    BOOL prevCompliant = engine.usesRGBA16F || hasRequiredExtendedPixels(engine, previous);
    BOOL currCompliant = engine.usesRGBA16F || hasRequiredExtendedPixels(engine, current);
    AppleMetalBridge *bridge = (engine.usesRGBA16F || wantSplit || !prevCompliant || !currCompliant) ? [AppleMetalBridge shared] : nil;

    if (engine.usesRGBA16F) {
        if (!bridge || !engine.textureCache) return 0;
        prevCached = (engine.cachedNV12 == previous && engine.cachedRGBA != NULL);
        if (prevCached) {
            procPrev = engine.cachedRGBA;
        } else {
            if (CVPixelBufferPoolCreatePixelBuffer(NULL, engine.frcInputs, &ownedPrevRGBA) != kCVReturnSuccess || !ownedPrevRGBA) {
                return 0;
            }
            procPrev = ownedPrevRGBA;
        }
        if (CVPixelBufferPoolCreatePixelBuffer(NULL, engine.frcInputs, &ownedCurrRGBA) != kCVReturnSuccess || !ownedCurrRGBA) {
            if (ownedPrevRGBA) CVPixelBufferRelease(ownedPrevRGBA);
            return 0;
        }
        procCurr = ownedCurrRGBA;
        CVBufferPropagateAttachments(previous, procPrev);
        CVBufferPropagateAttachments(current, procCurr);
    } else if (!prevCompliant || !currCompliant) {
        CVPixelBufferPoolRef inPool = ensureInputPool(engine);
        CVMetalTextureCacheRef cache = ensureEngineTextureCache(engine, bridge);
        if (!bridge || !inPool || !cache) return 0;
        BOOL prevPadCached = (!prevCompliant && engine.cachedNV12 == previous && engine.cachedPaddedNV12 != NULL);
        if (!prevCompliant) {
            if (prevPadCached) {
                procPrev = engine.cachedPaddedNV12;
            } else {
                if (CVPixelBufferPoolCreatePixelBuffer(NULL, inPool, &ownedPrevPad) != kCVReturnSuccess || !ownedPrevPad) {
                    return 0;
                }
                CVBufferPropagateAttachments(previous, ownedPrevPad);
                procPrev = ownedPrevPad;
            }
        }
        if (!currCompliant) {
            if (current == previous && procPrev != previous) {
                ownedCurrPad = CVPixelBufferRetain(procPrev);
                procCurr = ownedCurrPad;
            } else {
                if (CVPixelBufferPoolCreatePixelBuffer(NULL, inPool, &ownedCurrPad) != kCVReturnSuccess || !ownedCurrPad) {
                    if (ownedPrevPad) CVPixelBufferRelease(ownedPrevPad);
                    return 0;
                }
                CVBufferPropagateAttachments(current, ownedCurrPad);
                procCurr = ownedCurrPad;
            }
        }
        BOOL needPrevCopy = (!prevCompliant && !prevPadCached);
        BOOL needCurrCopy = (!currCompliant && !(current == previous && !prevCompliant));
        if (needPrevCopy || needCurrCopy) {
            id<MTLCommandBuffer> padCmd = [bridge.queue commandBuffer];
            BOOL padOK = (padCmd != nil);
            if (padOK && needPrevCopy) padOK = encodeNV12PadCopy(bridge, cache, padCmd, previous, procPrev);
            if (padOK && needCurrCopy) padOK = encodeNV12PadCopy(bridge, cache, padCmd, current, procCurr);
            if (padOK) {
                [padCmd commit];
                [padCmd waitUntilCompleted];
                padOK = (padCmd.status == MTLCommandBufferStatusCompleted && !padCmd.error);
            }
            if (!padOK) {
                if (ownedPrevPad) CVPixelBufferRelease(ownedPrevPad);
                if (ownedCurrPad) CVPixelBufferRelease(ownedCurrPad);
                return 0;
            }
        }
    }

    CVPixelBufferRef bufs[IIVE_MAX_FI_OUTS] = {0};
    NSMutableArray<NSNumber *> *phases = [NSMutableArray arrayWithCapacity:genCount];
    NSMutableArray<VTFrameProcessorFrame *> *dests = [NSMutableArray arrayWithCapacity:genCount];
    for (int i = 0; i < genCount; i++) {
        if (CVPixelBufferPoolCreatePixelBuffer(NULL, destPool, &bufs[i]) || !bufs[i]) {
            for (int j = 0; j < i; j++) if (bufs[j]) CVPixelBufferRelease(bufs[j]);
            if (ownedPrevRGBA) CVPixelBufferRelease(ownedPrevRGBA);
            if (ownedCurrRGBA) CVPixelBufferRelease(ownedCurrRGBA);
            if (ownedPrevPad) CVPixelBufferRelease(ownedPrevPad);
            if (ownedCurrPad) CVPixelBufferRelease(ownedCurrPad);
            return 0;
        }
        double frac = (double)(i + 1) / (double)phaseDenom;
        [phases addObject:@((float)frac)];
        double framePts = prev + (pts - prev) * frac;
        VTFrameProcessorFrame *dest = [[VTFrameProcessorFrame alloc] initWithBuffer:bufs[i] presentationTimeStamp:CMTimeMakeWithSeconds(framePts, 1000000)];
        [dests addObject:dest];
    }

    VTFrameProcessorFrame *currFrame = [[VTFrameProcessorFrame alloc] initWithBuffer:procCurr presentationTimeStamp:CMTimeMakeWithSeconds(pts, 1000000)];
    VTFrameProcessorFrame *prevFrame = [[VTFrameProcessorFrame alloc] initWithBuffer:procPrev presentationTimeStamp:CMTimeMakeWithSeconds(prev, 1000000)];
    id<VTFrameProcessorParameters> parameters = nil;
    if (engine.quality > 0) {
        if (@available(macOS 15.4, *)) {
            VTFrameRateConversionParametersSubmissionMode mode =
                (random_access || !engine.hasSubmitted)
                    ? VTFrameRateConversionParametersSubmissionModeRandom
                    : VTFrameRateConversionParametersSubmissionModeSequential;
            parameters = [[VTFrameRateConversionParameters alloc]
                initWithSourceFrame:prevFrame
                          nextFrame:currFrame
                        opticalFlow:nil
                 interpolationPhase:phases
                     submissionMode:mode
                  destinationFrames:dests];
        }
    } else {
        parameters = [[VTLowLatencyFrameInterpolationParameters alloc]
            initWithSourceFrame:currFrame
                  previousFrame:prevFrame
             interpolationPhase:phases
              destinationFrames:dests];
    }
    if (!parameters) {
        for (int i = 0; i < genCount; i++) if (bufs[i]) CVPixelBufferRelease(bufs[i]);
        if (ownedPrevRGBA) CVPixelBufferRelease(ownedPrevRGBA);
        if (ownedCurrRGBA) CVPixelBufferRelease(ownedCurrRGBA);
        if (ownedPrevPad) CVPixelBufferRelease(ownedPrevPad);
        if (ownedCurrPad) CVPixelBufferRelease(ownedCurrPad);
        return 0;
    }

    int selIdx[IIVE_MAX_FI_OUTS] = {0};
    for (int i = 0; i < reqCount; i++) {
        selIdx[i] = (reqCount == genCount) ? i
            : (reqCount == 1 ? (genCount / 2) : (i * (genCount - 1) / (reqCount - 1)));
    }

    engine.timingValid = NO;
    if (engine.usesRGBA16F) {
        // True single-MTLCommandBuffer pipeline: NV12/P010 -> RGBA16F -> VTFrameProcessor -> NV12/P010
        // in one GPU submission with a single CPU wait (eliminates 2 intermediate sync stalls).
        CVPixelBufferPoolRef outPool = ensureOutputPool(engine);
        CVPixelBufferRef nv12Outs[IIVE_MAX_FI_OUTS] = {0};
        id<MTLCommandBuffer> cmd = outPool ? [bridge.queue commandBuffer] : nil;
        BOOL ok = (cmd != nil);
        uint32_t matrixCode = detectYCbCrMatrixCode(current);
        if (ok && !prevCached) {
            ok = encodeNV12ToRGBA16F(bridge, engine.textureCache, cmd, previous, procPrev, detectYCbCrMatrixCode(previous));
        }
        if (ok) {
            ok = encodeNV12ToRGBA16F(bridge, engine.textureCache, cmd, current, procCurr, matrixCode);
        }
        if (ok) {
            [engine.processor processWithCommandBuffer:cmd parameters:parameters];
        }
        uint32_t splitX = wantSplit ? (((uint32_t)lroundf((float)CVPixelBufferGetWidth(current) * clampedSplit)) & ~1u) : 0u;
        for (int i = 0; i < reqCount && ok; i++) {
            float subPhase = (float)(selIdx[i] + 1) / (float)phaseDenom;
            ok = encodeRGBA16FSubtitleGuard(bridge, engine.textureCache, cmd, procPrev, procCurr, bufs[selIdx[i]], subPhase, engine.is10Bit);
            if (!ok) break;
            if (CVPixelBufferPoolCreatePixelBuffer(NULL, outPool, &nv12Outs[i]) != kCVReturnSuccess || !nv12Outs[i]) {
                ok = NO;
                break;
            }
            if (splitX > 0u) {
                ok = encodeRGBA16FSplitToNV12(bridge, engine.textureCache, cmd, bufs[selIdx[i]], procPrev, nv12Outs[i], matrixCode, splitX);
            } else {
                ok = encodeRGBA16FToNV12(bridge, engine.textureCache, cmd, bufs[selIdx[i]], nv12Outs[i], matrixCode);
            }
        }
        double waitMs = 0.0, gpuMs = 0.0;
        if (ok) {
            [cmd commit];
            CFAbsoluteTime waitStart = CFAbsoluteTimeGetCurrent();
            [cmd waitUntilCompleted];
            waitMs = (CFAbsoluteTimeGetCurrent() - waitStart) * 1000.0;
            ok = (cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            if (ok && cmd.GPUEndTime > cmd.GPUStartTime) {
                gpuMs = (cmd.GPUEndTime - cmd.GPUStartTime) * 1000.0;
            } else if (!ok) {
                NSLog(@"IIVE Apple FI single-CB failed: %@", cmd.error);
            }
        }
        for (int i = 0; i < genCount; i++) {
            if (bufs[i]) CVPixelBufferRelease(bufs[i]);
        }
        if (!ok) {
            for (int i = 0; i < reqCount; i++) if (nv12Outs[i]) CVPixelBufferRelease(nv12Outs[i]);
            if (ownedPrevRGBA) CVPixelBufferRelease(ownedPrevRGBA);
            if (ownedCurrRGBA) CVPixelBufferRelease(ownedCurrRGBA);
            return 0;
        }
        if (engine.cachedNV12) CFRelease(engine.cachedNV12);
        if (engine.cachedRGBA) CFRelease(engine.cachedRGBA);
        engine.cachedNV12 = CVPixelBufferRetain(current);
        engine.cachedRGBA = ownedCurrRGBA;
        ownedCurrRGBA = NULL;
        if (ownedPrevRGBA) { CVPixelBufferRelease(ownedPrevRGBA); ownedPrevRGBA = NULL; }
        engine.hasSubmitted = YES;
        engine.processedPairs++;
        if ((engine.processedPairs & 31) == 0 && engine.textureCache) {
            CVMetalTextureCacheFlush(engine.textureCache, 0);
        }
        engine.lastGpuMs = gpuMs > 0 ? gpuMs : waitMs;
        engine.lastWaitMs = waitMs;
        engine.timingValid = YES;
        for (int i = 0; i < reqCount; i++) {
            CVBufferPropagateAttachments(current, nv12Outs[i]);
            stampResolvedMatrixIfMissing(nv12Outs[i], matrixCode);
            tagCenteredChroma(nv12Outs[i]);
            outputs[i] = nv12Outs[i];
        }
        return reqCount;
    }

    CFAbsoluteTime procStart = CFAbsoluteTimeGetCurrent();
    NSError *error = nil;
    if (![engine.processor processWithParameters:parameters error:&error]) {
        NSLog(@"IIVE Apple FI frame failed: %@", error);
        for (int i = 0; i < genCount; i++) if (bufs[i]) CVPixelBufferRelease(bufs[i]);
        if (ownedPrevPad) CVPixelBufferRelease(ownedPrevPad);
        if (ownedCurrPad) CVPixelBufferRelease(ownedCurrPad);
        return 0;
    }
    if (!currCompliant && ownedCurrPad) {
        if (engine.cachedNV12) CFRelease(engine.cachedNV12);
        if (engine.cachedPaddedNV12) CFRelease(engine.cachedPaddedNV12);
        engine.cachedNV12 = CVPixelBufferRetain(current);
        engine.cachedPaddedNV12 = ownedCurrPad;
        ownedCurrPad = NULL;
    }
    if (ownedPrevPad) { CVPixelBufferRelease(ownedPrevPad); ownedPrevPad = NULL; }
    if (ownedCurrPad) { CVPixelBufferRelease(ownedCurrPad); ownedCurrPad = NULL; }
    CVPixelBufferRef selected[IIVE_MAX_FI_OUTS] = {0};
    BOOL used[IIVE_MAX_FI_OUTS] = {0};
    for (int i = 0; i < reqCount; i++) {
        selected[i] = bufs[selIdx[i]];
        used[selIdx[i]] = YES;
    }
    for (int i = 0; i < genCount; i++) {
        if (!used[i] && bufs[i]) CVPixelBufferRelease(bufs[i]);
    }
    if (wantSplit && bridge) {
        uint32_t splitX = ((uint32_t)lroundf((float)CVPixelBufferGetWidth(current) * clampedSplit)) & ~1u;
        if (splitX > 0u) {
            if (!engine.textureCache) {
                CVMetalTextureCacheRef cache = NULL;
                if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, bridge.device, NULL, &cache) == kCVReturnSuccess) {
                    engine.textureCache = cache;
                }
            }
            CVPixelBufferPoolRef outPool = ensureOutputPool(engine);
            id<MTLCommandBuffer> cmd = (engine.textureCache && outPool) ? [bridge.queue commandBuffer] : nil;
            CVPixelBufferRef splitOuts[IIVE_MAX_FI_OUTS] = {0};
            BOOL ok = (cmd != nil);
            for (int i = 0; i < reqCount && ok; i++) {
                if (CVPixelBufferPoolCreatePixelBuffer(NULL, outPool, &splitOuts[i]) != kCVReturnSuccess || !splitOuts[i]) {
                    ok = NO;
                    break;
                }
                ok = encodeNV12SplitCopy(bridge, engine.textureCache, cmd, previous, selected[i], splitOuts[i], splitX);
            }
            if (ok) {
                [cmd commit];
                [cmd waitUntilCompleted];
                ok = (cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            }
            if (ok) {
                for (int i = 0; i < reqCount; i++) {
                    CVPixelBufferRelease(selected[i]);
                    selected[i] = splitOuts[i];
                }
            } else {
                for (int i = 0; i < reqCount; i++) if (splitOuts[i]) CVPixelBufferRelease(splitOuts[i]);
            }
        }
    }
    double procMs = (CFAbsoluteTimeGetCurrent() - procStart) * 1000.0;
    engine.hasSubmitted = YES;
    engine.processedPairs++;
    if ((engine.processedPairs & 31) == 0 && engine.textureCache) {
        CVMetalTextureCacheFlush(engine.textureCache, 0);
    }
    engine.lastGpuMs = procMs;
    engine.lastWaitMs = procMs;
    engine.timingValid = YES;
    for (int i = 0; i < reqCount; i++) {
        CVBufferPropagateAttachments(current, selected[i]);
        outputs[i] = selected[i];
    }
    return reqCount;
}}

int iive_apple_process_fi_ex(void *handle, CVPixelBufferRef current, CVPixelBufferRef previous, double pts, double prev, bool random_access, CVPixelBufferRef *outputs, int max_outputs) {
    return iive_apple_process_fi_split(handle, current, previous, pts, prev, random_access, 0.0f, outputs, max_outputs);
}

int iive_apple_process_fi(void *handle, CVPixelBufferRef current, CVPixelBufferRef previous, double pts, double prev, CVPixelBufferRef *outputs, int max_outputs) {
    return iive_apple_process_fi_split(handle, current, previous, pts, prev, false, 0.0f, outputs, max_outputs);
}

static BOOL encodeMetalFXFromRGBA16FBuffer(AppleMetalBridge *bridge,
                                           AppleEngine *mfx,
                                           id<MTLCommandBuffer> cmd,
                                           CVPixelBufferRef srcRGBA,
                                           CVPixelBufferRef origRGBA,
                                           CVPixelBufferRef dstYUV,
                                           uint32_t matrixCode,
                                           float split) {
    size_t inW = CVPixelBufferGetWidth(srcRGBA);
    size_t inH = CVPixelBufferGetHeight(srcRGBA);
    CVMetalTextureRef inRef = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, mfx.textureCache, srcRGBA, NULL,
                                                  MTLPixelFormatRGBA16Float, inW, inH, 0, &inRef) != kCVReturnSuccess || !inRef) {
        return NO;
    }
    id<MTLTexture> inTex = CVMetalTextureGetTexture(inRef);
    id<MTLTexture> outTex = ensureMetalFXOutTex(bridge, mfx);
    BOOL ok = (inTex != nil && outTex != nil);
    if (ok) {
        mfx.spatialScaler.colorTexture = inTex;
        mfx.spatialScaler.outputTexture = outTex;
        [mfx.spatialScaler encodeToCommandBuffer:cmd];
        uint32_t splitX = (split > 0.001f)
            ? (((uint32_t)lroundf((float)CVPixelBufferGetWidth(dstYUV) * fminf(1.0f, fmaxf(0.0f, split)))) & ~1u)
            : 0u;
        if (splitX > 0u) {
            CVMetalTextureRef origRef = NULL;
            id<MTLTexture> origTex = inTex;
            if (origRGBA && origRGBA != srcRGBA) {
                size_t origW = CVPixelBufferGetWidth(origRGBA);
                size_t origH = CVPixelBufferGetHeight(origRGBA);
                if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, mfx.textureCache, origRGBA, NULL,
                                                              MTLPixelFormatRGBA16Float, origW, origH, 0, &origRef) == kCVReturnSuccess && origRef) {
                    origTex = CVMetalTextureGetTexture(origRef);
                } else {
                    ok = NO;
                }
            }
            if (ok) {
                ok = encodeSplitTextureToYUV(bridge, mfx.textureCache, cmd, outTex, origTex, dstYUV, matrixCode, splitX);
            }
            if (origRef) CFRelease(origRef);
        } else {
            ok = encodeTextureToYUV(bridge, mfx.textureCache, cmd, outTex, dstYUV, matrixCode);
        }
    }
    CFRelease(inRef);
    return ok;
}

static BOOL encodeMetalFXFromYUVBuffer(AppleMetalBridge *bridge,
                                       AppleEngine *mfx,
                                       id<MTLCommandBuffer> cmd,
                                       CVPixelBufferRef srcYUV,
                                       CVPixelBufferRef origYUV,
                                       CVPixelBufferRef dstYUV,
                                       uint32_t matrixCode,
                                       float split) {
    id<MTLTexture> inTex = ensureMetalFXInTex(bridge, mfx);
    id<MTLTexture> outTex = ensureMetalFXOutTex(bridge, mfx);
    if (!inTex || !outTex) return NO;
    if (!encodeYUVToTexture(bridge, mfx.textureCache, cmd, srcYUV, inTex, matrixCode)) return NO;
    mfx.spatialScaler.colorTexture = inTex;
    mfx.spatialScaler.outputTexture = outTex;
    [mfx.spatialScaler encodeToCommandBuffer:cmd];
    uint32_t splitX = (split > 0.001f)
        ? (((uint32_t)lroundf((float)CVPixelBufferGetWidth(dstYUV) * fminf(1.0f, fmaxf(0.0f, split)))) & ~1u)
        : 0u;
    if (splitX > 0u) {
        id<MTLTexture> origTex = inTex;
        if (origYUV && origYUV != srcYUV) {
            origTex = ensureMetalFXOrigTex(bridge, mfx);
            if (!origTex || !encodeYUVToTexture(bridge, mfx.textureCache, cmd, origYUV, origTex, detectYCbCrMatrixCode(origYUV))) {
                return NO;
            }
        }
        return encodeSplitTextureToYUV(bridge, mfx.textureCache, cmd, outTex, origTex, dstYUV, matrixCode, splitX);
    }
    return encodeTextureToYUV(bridge, mfx.textureCache, cmd, outTex, dstYUV, matrixCode);
}

int iive_apple_process_fi_metalfx(void *fi_handle, void *mfx_handle,
                                  CVPixelBufferRef current, CVPixelBufferRef previous,
                                  double pts, double prev, bool random_access,
                                  bool include_curr, float split,
                                  CVPixelBufferRef *out_curr,
                                  CVPixelBufferRef *outputs, int max_outputs) { @autoreleasepool {
    if (out_curr) *out_curr = NULL;
    if (!fi_handle || !mfx_handle || !current || !previous || !outputs || max_outputs <= 0) return 0;
    AppleEngine *engine = (__bridge AppleEngine *)fi_handle;
    AppleEngine *mfx = (__bridge AppleEngine *)mfx_handle;
    AppleMetalBridge *bridge = [AppleMetalBridge shared];
    if (!engine.interpolation || !mfx.isMetalFX || !bridge || !mfx.spatialScaler || !mfx.textureCache) return 0;

    int mult = engine.multiplier == 4 ? 4 : 2;
    int fullCount = mult - 1;
    int maxAllowed = (engine.quality > 0) ? IIVE_MAX_FI_OUTS : fullCount;
    int reqCount = max_outputs < maxAllowed ? max_outputs : maxAllowed;
    if (reqCount <= 0) return 0;
    int genCount = (engine.quality > 0) ? reqCount : fullCount;
    int phaseDenom = genCount + 1;

    CVPixelBufferRef procCurr = current;
    CVPixelBufferRef procPrev = previous;
    CVPixelBufferRef ownedCurrRGBA = NULL;
    CVPixelBufferRef ownedPrevRGBA = NULL;
    CVPixelBufferRef ownedCurrPad = NULL;
    CVPixelBufferRef ownedPrevPad = NULL;
    CVPixelBufferPoolRef destPool = engine.usesRGBA16F ? engine.frcOutputs : engine.outputs;
    BOOL prevCached = NO;
    BOOL prevPadCached = NO;
    BOOL prevCompliant = engine.usesRGBA16F || hasRequiredExtendedPixels(engine, previous);
    BOOL currCompliant = engine.usesRGBA16F || hasRequiredExtendedPixels(engine, current);

    if (engine.usesRGBA16F) {
        if (!engine.textureCache) return 0;
        prevCached = (engine.cachedNV12 == previous && engine.cachedRGBA != NULL);
        if (prevCached) {
            procPrev = engine.cachedRGBA;
        } else {
            if (CVPixelBufferPoolCreatePixelBuffer(NULL, engine.frcInputs, &ownedPrevRGBA) != kCVReturnSuccess || !ownedPrevRGBA) {
                return 0;
            }
            procPrev = ownedPrevRGBA;
        }
        if (CVPixelBufferPoolCreatePixelBuffer(NULL, engine.frcInputs, &ownedCurrRGBA) != kCVReturnSuccess || !ownedCurrRGBA) {
            if (ownedPrevRGBA) CVPixelBufferRelease(ownedPrevRGBA);
            return 0;
        }
        procCurr = ownedCurrRGBA;
        CVBufferPropagateAttachments(previous, procPrev);
        CVBufferPropagateAttachments(current, procCurr);
    } else if (!prevCompliant || !currCompliant) {
        CVPixelBufferPoolRef inPool = ensureInputPool(engine);
        if (!inPool || !ensureEngineTextureCache(engine, bridge)) return 0;
        prevPadCached = (!prevCompliant && engine.cachedNV12 == previous && engine.cachedPaddedNV12 != NULL);
        if (!prevCompliant) {
            if (prevPadCached) {
                procPrev = engine.cachedPaddedNV12;
            } else {
                if (CVPixelBufferPoolCreatePixelBuffer(NULL, inPool, &ownedPrevPad) != kCVReturnSuccess || !ownedPrevPad) {
                    return 0;
                }
                CVBufferPropagateAttachments(previous, ownedPrevPad);
                procPrev = ownedPrevPad;
            }
        }
        if (!currCompliant) {
            if (current == previous && procPrev != previous) {
                ownedCurrPad = CVPixelBufferRetain(procPrev);
                procCurr = ownedCurrPad;
            } else {
                if (CVPixelBufferPoolCreatePixelBuffer(NULL, inPool, &ownedCurrPad) != kCVReturnSuccess || !ownedCurrPad) {
                    if (ownedPrevPad) CVPixelBufferRelease(ownedPrevPad);
                    return 0;
                }
                CVBufferPropagateAttachments(current, ownedCurrPad);
                procCurr = ownedCurrPad;
            }
        }
    }

    CVPixelBufferRef bufs[IIVE_MAX_FI_OUTS] = {0};
    NSMutableArray<NSNumber *> *phases = [NSMutableArray arrayWithCapacity:genCount];
    NSMutableArray<VTFrameProcessorFrame *> *dests = [NSMutableArray arrayWithCapacity:genCount];
    for (int i = 0; i < genCount; i++) {
        if (CVPixelBufferPoolCreatePixelBuffer(NULL, destPool, &bufs[i]) || !bufs[i]) {
            for (int j = 0; j < i; j++) if (bufs[j]) CVPixelBufferRelease(bufs[j]);
            if (ownedPrevRGBA) CVPixelBufferRelease(ownedPrevRGBA);
            if (ownedCurrRGBA) CVPixelBufferRelease(ownedCurrRGBA);
            if (ownedPrevPad) CVPixelBufferRelease(ownedPrevPad);
            if (ownedCurrPad) CVPixelBufferRelease(ownedCurrPad);
            return 0;
        }
        double frac = (double)(i + 1) / (double)phaseDenom;
        [phases addObject:@((float)frac)];
        double framePts = prev + (pts - prev) * frac;
        VTFrameProcessorFrame *dest = [[VTFrameProcessorFrame alloc] initWithBuffer:bufs[i] presentationTimeStamp:CMTimeMakeWithSeconds(framePts, 1000000)];
        [dests addObject:dest];
    }

    VTFrameProcessorFrame *currFrame = [[VTFrameProcessorFrame alloc] initWithBuffer:procCurr presentationTimeStamp:CMTimeMakeWithSeconds(pts, 1000000)];
    VTFrameProcessorFrame *prevFrame = [[VTFrameProcessorFrame alloc] initWithBuffer:procPrev presentationTimeStamp:CMTimeMakeWithSeconds(prev, 1000000)];
    id<VTFrameProcessorParameters> parameters = nil;
    if (engine.quality > 0) {
        if (@available(macOS 15.4, *)) {
            VTFrameRateConversionParametersSubmissionMode mode =
                (random_access || !engine.hasSubmitted)
                    ? VTFrameRateConversionParametersSubmissionModeRandom
                    : VTFrameRateConversionParametersSubmissionModeSequential;
            parameters = [[VTFrameRateConversionParameters alloc]
                initWithSourceFrame:prevFrame
                          nextFrame:currFrame
                        opticalFlow:nil
                 interpolationPhase:phases
                     submissionMode:mode
                  destinationFrames:dests];
        }
    } else {
        parameters = [[VTLowLatencyFrameInterpolationParameters alloc]
            initWithSourceFrame:currFrame
                  previousFrame:prevFrame
             interpolationPhase:phases
              destinationFrames:dests];
    }
    if (!parameters) {
        for (int i = 0; i < genCount; i++) if (bufs[i]) CVPixelBufferRelease(bufs[i]);
        if (ownedPrevRGBA) CVPixelBufferRelease(ownedPrevRGBA);
        if (ownedCurrRGBA) CVPixelBufferRelease(ownedCurrRGBA);
        if (ownedPrevPad) CVPixelBufferRelease(ownedPrevPad);
        if (ownedCurrPad) CVPixelBufferRelease(ownedCurrPad);
        return 0;
    }

    int selIdx[IIVE_MAX_FI_OUTS] = {0};
    for (int i = 0; i < reqCount; i++) {
        selIdx[i] = (reqCount == genCount) ? i
            : (reqCount == 1 ? (genCount / 2) : (i * (genCount - 1) / (reqCount - 1)));
    }

    // True single-MTLCommandBuffer fused compute graph:
    // [NV12/P010 -> RGBA16F] -> VTFrameProcessor FI -> MetalFX 2x SR (interpolated + curr) -> NV12/P010.
    // One GPU commit, one CPU wait, zero intermediate 4:2:0 subsampling round-trip.
    id<MTLCommandBuffer> cmd = [bridge.queue commandBuffer];
    BOOL ok = (cmd != nil);
    uint32_t matrixCode = detectYCbCrMatrixCode(current);
    CVPixelBufferRef currOut = NULL;
    CVPixelBufferRef srOuts[IIVE_MAX_FI_OUTS] = {0};

    if (ok && engine.usesRGBA16F) {
        if (!prevCached) {
            ok = encodeNV12ToRGBA16F(bridge, engine.textureCache, cmd, previous, procPrev, detectYCbCrMatrixCode(previous));
        }
        if (ok) {
            ok = encodeNV12ToRGBA16F(bridge, engine.textureCache, cmd, current, procCurr, matrixCode);
        }
    } else if (ok && (!prevCompliant || !currCompliant)) {
        if (!prevCompliant && !prevPadCached) {
            ok = encodeNV12PadCopy(bridge, engine.textureCache, cmd, previous, procPrev);
        }
        if (ok && !currCompliant && !(current == previous && !prevCompliant)) {
            ok = encodeNV12PadCopy(bridge, engine.textureCache, cmd, current, procCurr);
        }
    }
    if (ok) {
        [engine.processor processWithCommandBuffer:cmd parameters:parameters];
    }
    for (int i = 0; i < reqCount && ok; i++) {
        if (CVPixelBufferPoolCreatePixelBuffer(NULL, mfx.outputs, &srOuts[i]) != kCVReturnSuccess || !srOuts[i]) {
            ok = NO;
            break;
        }
        if (engine.usesRGBA16F) {
            float subPhase = (float)(selIdx[i] + 1) / (float)phaseDenom;
            ok = encodeRGBA16FSubtitleGuard(bridge, engine.textureCache, cmd, procPrev, procCurr, bufs[selIdx[i]], subPhase, engine.is10Bit);
            if (ok) {
                ok = encodeMetalFXFromRGBA16FBuffer(bridge, mfx, cmd, bufs[selIdx[i]], procPrev, srOuts[i], matrixCode, split);
            }
        } else {
            ok = encodeMetalFXFromYUVBuffer(bridge, mfx, cmd, bufs[selIdx[i]], previous, srOuts[i], matrixCode, split);
        }
    }
    if (ok && include_curr && out_curr) {
        if (CVPixelBufferPoolCreatePixelBuffer(NULL, mfx.outputs, &currOut) != kCVReturnSuccess || !currOut) {
            ok = NO;
        } else if (engine.usesRGBA16F) {
            ok = encodeMetalFXFromRGBA16FBuffer(bridge, mfx, cmd, procCurr, NULL, currOut, matrixCode, split);
        } else {
            ok = encodeMetalFXFromYUVBuffer(bridge, mfx, cmd, current, NULL, currOut, matrixCode, split);
        }
    }

    engine.timingValid = NO;
    double waitMs = 0.0, gpuMs = 0.0;
    if (ok) {
        [cmd commit];
        CFAbsoluteTime waitStart = CFAbsoluteTimeGetCurrent();
        [cmd waitUntilCompleted];
        waitMs = (CFAbsoluteTimeGetCurrent() - waitStart) * 1000.0;
        ok = (cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        if (ok && cmd.GPUEndTime > cmd.GPUStartTime) {
            gpuMs = (cmd.GPUEndTime - cmd.GPUStartTime) * 1000.0;
        } else if (!ok) {
            NSLog(@"IIVE Fused Apple FI+MetalFX single-CB failed: %@", cmd.error);
        }
    }

    for (int i = 0; i < genCount; i++) {
        if (bufs[i]) CVPixelBufferRelease(bufs[i]);
    }
    if (!ok) {
        if (currOut) CVPixelBufferRelease(currOut);
        for (int i = 0; i < reqCount; i++) if (srOuts[i]) CVPixelBufferRelease(srOuts[i]);
        if (ownedPrevRGBA) CVPixelBufferRelease(ownedPrevRGBA);
        if (ownedCurrRGBA) CVPixelBufferRelease(ownedCurrRGBA);
        if (ownedPrevPad) CVPixelBufferRelease(ownedPrevPad);
        if (ownedCurrPad) CVPixelBufferRelease(ownedCurrPad);
        return 0;
    }
    if (engine.usesRGBA16F) {
        if (engine.cachedNV12) CFRelease(engine.cachedNV12);
        if (engine.cachedRGBA) CFRelease(engine.cachedRGBA);
        engine.cachedNV12 = CVPixelBufferRetain(current);
        engine.cachedRGBA = ownedCurrRGBA;
        ownedCurrRGBA = NULL;
        if (ownedPrevRGBA) { CVPixelBufferRelease(ownedPrevRGBA); ownedPrevRGBA = NULL; }
    } else {
        if (!currCompliant && ownedCurrPad) {
            if (engine.cachedNV12) CFRelease(engine.cachedNV12);
            if (engine.cachedPaddedNV12) CFRelease(engine.cachedPaddedNV12);
            engine.cachedNV12 = CVPixelBufferRetain(current);
            engine.cachedPaddedNV12 = ownedCurrPad;
            ownedCurrPad = NULL;
        }
        if (ownedPrevPad) { CVPixelBufferRelease(ownedPrevPad); ownedPrevPad = NULL; }
        if (ownedCurrPad) { CVPixelBufferRelease(ownedCurrPad); ownedCurrPad = NULL; }
    }
    engine.hasSubmitted = YES;
    engine.processedPairs++;
    mfx.processedPairs++;
    if ((engine.processedPairs & 31) == 0) {
        if (engine.textureCache) CVMetalTextureCacheFlush(engine.textureCache, 0);
        if (mfx.textureCache) CVMetalTextureCacheFlush(mfx.textureCache, 0);
    }

    engine.lastGpuMs = gpuMs > 0 ? gpuMs : waitMs;
    engine.lastWaitMs = waitMs;
    engine.timingValid = YES;
    if (currOut && out_curr) {
        CVBufferPropagateAttachments(current, currOut);
        stampResolvedMatrixIfMissing(currOut, matrixCode);
        tagCenteredChroma(currOut);
        *out_curr = currOut;
    }
    for (int i = 0; i < reqCount; i++) {
        CVBufferPropagateAttachments(current, srOuts[i]);
        stampResolvedMatrixIfMissing(srOuts[i], matrixCode);
        tagCenteredChroma(srOuts[i]);
        outputs[i] = srOuts[i];
    }
    return reqCount;
}}

CVPixelBufferRef iive_apple_process_split(void *handle, CVPixelBufferRef current, float split) { @autoreleasepool {
    if (!handle || !current) return NULL;
    AppleEngine *engine = (__bridge AppleEngine *)handle;
    if (!engine.isMetalFX) {
        return iive_apple_process(handle, current, NULL, 0, 0);
    }
    AppleMetalBridge *bridge = [AppleMetalBridge shared];
    if (!bridge || !engine.spatialScaler || !engine.textureCache) return NULL;
    id<MTLTexture> inTex = ensureMetalFXInTex(bridge, engine);
    id<MTLTexture> outTex = ensureMetalFXOutTex(bridge, engine);
    if (!inTex || !outTex) return NULL;
    CVPixelBufferRef output = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, engine.outputs, &output) != kCVReturnSuccess || !output) return NULL;
    id<MTLCommandBuffer> cmd = [bridge.queue commandBuffer];
    if (!cmd) { CVPixelBufferRelease(output); return NULL; }
    uint32_t matrixCode = detectYCbCrMatrixCode(current);
    BOOL ok = encodeYUVToTexture(bridge, engine.textureCache, cmd, current, inTex, matrixCode);
    if (ok) {
        engine.spatialScaler.colorTexture = inTex;
        engine.spatialScaler.outputTexture = outTex;
        [engine.spatialScaler encodeToCommandBuffer:cmd];
        uint32_t splitX = (split > 0.001f)
            ? (((uint32_t)lroundf((float)CVPixelBufferGetWidth(output) * fminf(1.0f, fmaxf(0.0f, split)))) & ~1u)
            : 0u;
        if (splitX > 0u) {
            ok = encodeSplitTextureToYUV(bridge, engine.textureCache, cmd, outTex, inTex, output, matrixCode, splitX);
        } else {
            ok = encodeTextureToYUV(bridge, engine.textureCache, cmd, outTex, output, matrixCode);
        }
    }
    engine.timingValid = NO;
    if (ok) {
        [cmd commit];
        CFAbsoluteTime waitStart = CFAbsoluteTimeGetCurrent();
        [cmd waitUntilCompleted];
        double waitMs = (CFAbsoluteTimeGetCurrent() - waitStart) * 1000.0;
        ok = (cmd.status == MTLCommandBufferStatusCompleted);
        if (ok && cmd.GPUEndTime > cmd.GPUStartTime) {
            engine.lastGpuMs = (cmd.GPUEndTime - cmd.GPUStartTime) * 1000.0;
            engine.lastWaitMs = waitMs;
            engine.timingValid = YES;
        }
    }
    engine.processedPairs++;
    if ((engine.processedPairs & 31) == 0 && engine.textureCache) {
        CVMetalTextureCacheFlush(engine.textureCache, 0);
    }
    if (!ok) { CVPixelBufferRelease(output); return NULL; }
    CVBufferPropagateAttachments(current, output);
    stampResolvedMatrixIfMissing(output, matrixCode);
    tagCenteredChroma(output);
    return output;
}}

int iive_apple_timing(void *handle, double *gpu_ms, double *wait_ms) {
    if (!handle) return 0;
    AppleEngine *engine = (__bridge AppleEngine *)handle;
    if (!engine.timingValid) return 0;
    if (gpu_ms) *gpu_ms = engine.lastGpuMs;
    if (wait_ms) *wait_ms = engine.lastWaitMs;
    return 1;
}

CVPixelBufferRef iive_apple_process(void *handle, CVPixelBufferRef current, CVPixelBufferRef previous, double pts, double prev) { @autoreleasepool {
    if (!handle || !current) return NULL;
    AppleEngine *engine = (__bridge AppleEngine *)handle;
    if (engine.interpolation) {
        CVPixelBufferRef out = NULL;
        return iive_apple_process_fi_ex(handle, current, previous, pts, prev, false, &out, 1) == 1 ? out : NULL;
    }
    if (engine.isMetalFX) {
        return iive_apple_process_split(handle, current, 0.0f);
    }
    CVPixelBufferRef output = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, engine.outputs, &output)) return NULL;
    VTFrameProcessorFrame *source = [[VTFrameProcessorFrame alloc] initWithBuffer:current presentationTimeStamp:CMTimeMakeWithSeconds(pts, 1000000)];
    VTFrameProcessorFrame *destination = [[VTFrameProcessorFrame alloc] initWithBuffer:output presentationTimeStamp:CMTimeMakeWithSeconds(pts, 1000000)];
    VTLowLatencySuperResolutionScalerParameters *parameters = [[VTLowLatencySuperResolutionScalerParameters alloc] initWithSourceFrame:source destinationFrame:destination];
    NSError *error = nil;
    if (!parameters || ![engine.processor processWithParameters:parameters error:&error]) {
        NSLog(@"IIVE Apple SR frame failed: %@", error);
        CVPixelBufferRelease(output);
        return NULL;
    }
    CVBufferPropagateAttachments(current, output);
    return output;
}}

void iive_apple_destroy(void *handle) { @autoreleasepool {
    if (!handle) return;
    iive_apple_trim(handle);
    AppleEngine *engine = CFBridgingRelease(handle);
    park_warm_engine(engine);
}}

void iive_apple_trim(void *handle) {
    if (!handle) return;
    AppleEngine *engine = (__bridge AppleEngine *)handle;
    engine.hasSubmitted = NO;
    engine.mfxInTex = nil;
    engine.mfxOutTex = nil;
    engine.mfxOrigTex = nil;
    if (engine.cachedNV12) { CFRelease(engine.cachedNV12); engine.cachedNV12 = NULL; }
    if (engine.cachedRGBA) { CFRelease(engine.cachedRGBA); engine.cachedRGBA = NULL; }
    if (engine.cachedPaddedNV12) { CFRelease(engine.cachedPaddedNV12); engine.cachedPaddedNV12 = NULL; }
    if (engine.textureCache) CVMetalTextureCacheFlush(engine.textureCache, 0);
    if (engine.frcInputs) CVPixelBufferPoolFlush(engine.frcInputs, kCVPixelBufferPoolFlushExcessBuffers);
    if (engine.frcOutputs) CVPixelBufferPoolFlush(engine.frcOutputs, kCVPixelBufferPoolFlushExcessBuffers);
    if (engine.inputs) CVPixelBufferPoolFlush(engine.inputs, kCVPixelBufferPoolFlushExcessBuffers);
    if (engine.outputs) CVPixelBufferPoolFlush(engine.outputs, kCVPixelBufferPoolFlushExcessBuffers);
}
