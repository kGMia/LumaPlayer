// SPDX-License-Identifier: GPL-3.0-or-later
#import <CoreML/CoreML.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import "IIVEApple.h"

// Quality-first Vintage Anime 2x Neural Super-Resolution & Restoration (SPAN FP16 on Core ML / ANE).
// Uses IOSurface-backed CVPixelBuffer MLMultiArray + persistent CVMetalTexture (true zero-copy
// Metal <-> Core ML / ANE), edge-clamped bucket padding for static ANE execution plans, and fused
// 2x2 NV12/P010 output with live A/B split-screen comparison.

static NSString *const kAnimeSRMetalSource = @"\n"
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct AnimeSRInParams {\n"
"    uint srcW;\n"
"    uint srcH;\n"
"    uint dstW;\n"
"    uint dstH;\n"
"    uint matrixCode; // 0 = BT.709, 1 = BT.601, 2 = BT.2020\n"
"    uint is10Bit;\n"
"    uint leftChroma;\n"
"    uint _pad;\n"
"};\n"
"\n"
"// Reads NV12/P010 with exact center/left chroma siting and writes edge-clamped planar FP16 RGB\n"
"// directly into an IOSurface-backed R16Float texture of size (dstW, 3 * dstH) for zero-copy ANE input.\n"
"kernel void nv12ToPlanarHalfPadded(\n"
"    texture2d<float, access::read> yTex [[texture(0)]],\n"
"    texture2d<float, access::sample> uvTex [[texture(1)]],\n"
"    texture2d<float, access::write> outRGB [[texture(2)]],\n"
"    constant AnimeSRInParams &p [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= p.dstW || gid.y >= p.dstH) return;\n"
"    constexpr sampler uvLin(coord::pixel, address::clamp_to_edge, filter::linear);\n"
"    uint sx = min(gid.x, p.srcW - 1u);\n"
"    uint sy = min(gid.y, p.srcH - 1u);\n"
"    float yBias    = p.is10Bit ? (4096.0f / 65535.0f)  : (16.0f / 255.0f);\n"
"    float yInvSpan = p.is10Bit ? (65535.0f / 56064.0f) : (255.0f / 219.0f);\n"
"    float uvMid    = p.is10Bit ? (32768.0f / 65535.0f) : (128.0f / 255.0f);\n"
"    float uvInvSpan= p.is10Bit ? (65535.0f / 57344.0f) : (255.0f / 224.0f);\n"
"    float uvXOff   = (p.leftChroma != 0u) ? 1.0f : 0.5f;\n"
"    float2 uv = uvTex.sample(uvLin, float2((float(sx) + uvXOff) * 0.5f, (float(sy) + 0.5f) * 0.5f)).rg;\n"
"    float y  = (yTex.read(uint2(sx, sy)).r - yBias) * yInvSpan;\n"
"    float cb = (uv.x - uvMid) * uvInvSpan;\n"
"    float cr = (uv.y - uvMid) * uvInvSpan;\n"
"    float dr, dg, db;\n"
"    if (p.matrixCode == 1u) {\n"
"        dr =  1.402000f * cr;\n"
"        dg = -0.344136f * cb - 0.714136f * cr;\n"
"        db =  1.772000f * cb;\n"
"    } else if (p.matrixCode == 2u) {\n"
"        dr =  1.474600f * cr;\n"
"        dg = -0.164553f * cb - 0.571353f * cr;\n"
"        db =  1.881400f * cb;\n"
"    } else {\n"
"        dr =  1.574800f * cr;\n"
"        dg = -0.187324f * cb - 0.468124f * cr;\n"
"        db =  1.855600f * cb;\n"
"    }\n"
"    outRGB.write(float4(clamp(y + dr, 0.0f, 1.0f), 0.0f, 0.0f, 0.0f), uint2(gid.x, gid.y));\n"
"    outRGB.write(float4(clamp(y + dg, 0.0f, 1.0f), 0.0f, 0.0f, 0.0f), uint2(gid.x, p.dstH + gid.y));\n"
"    outRGB.write(float4(clamp(y + db, 0.0f, 1.0f), 0.0f, 0.0f, 0.0f), uint2(gid.x, 2u * p.dstH + gid.y));\n"
"}\n"
"\n"
"struct AnimeSROutParams {\n"
"    uint outW;       // cropped 2x output width (srcW * 2)\n"
"    uint outH;       // cropped 2x output height (srcH * 2)\n"
"    uint bucketOutH; // padded 2x bucket height (bucketH * 2)\n"
"    uint _pad;\n"
"    uint matrixCode;\n"
"    uint is10Bit;\n"
"    uint leftChroma;\n"
"    uint splitX;\n"
"};\n"
"\n"
"static inline float3 sampleOrigRGB(\n"
"    texture2d<float, access::sample> origY,\n"
"    texture2d<float, access::sample> origUV,\n"
"    uint px, uint py, constant AnimeSROutParams &p) {\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float u = (float(px) + 0.5f) / float(max(1u, p.outW));\n"
"    float v = (float(py) + 0.5f) / float(max(1u, p.outH));\n"
"    float uvW = float(max(1u, origUV.get_width()));\n"
"    float uvU = (p.leftChroma != 0u) ? (u + 0.25f / uvW) : u;\n"
"    float yBias     = p.is10Bit ? (4096.0f / 65535.0f)  : (16.0f / 255.0f);\n"
"    float yInvSpan  = p.is10Bit ? (65535.0f / 56064.0f) : (255.0f / 219.0f);\n"
"    float uvMid     = p.is10Bit ? (32768.0f / 65535.0f) : (128.0f / 255.0f);\n"
"    float uvInvSpan = p.is10Bit ? (65535.0f / 57344.0f) : (255.0f / 224.0f);\n"
"    float y  = (origY.sample(lin, float2(u, v)).r - yBias) * yInvSpan;\n"
"    float2 uv = origUV.sample(lin, float2(uvU, v)).rg;\n"
"    float cb = (uv.x - uvMid) * uvInvSpan;\n"
"    float cr = (uv.y - uvMid) * uvInvSpan;\n"
"    float dr, dg, db;\n"
"    if (p.matrixCode == 1u) {\n"
"        dr =  1.402000f * cr;\n"
"        dg = -0.344136f * cb - 0.714136f * cr;\n"
"        db =  1.772000f * cb;\n"
"    } else if (p.matrixCode == 2u) {\n"
"        dr =  1.474600f * cr;\n"
"        dg = -0.164553f * cb - 0.571353f * cr;\n"
"        db =  1.881400f * cb;\n"
"    } else {\n"
"        dr =  1.574800f * cr;\n"
"        dg = -0.187324f * cb - 0.468124f * cr;\n"
"        db =  1.855600f * cb;\n"
"    }\n"
"    return clamp(float3(y + dr, y + dg, y + db), 0.0f, 1.0f);\n"
"}\n"
"\n"
"static inline float3 readPlanarRGB(texture2d<float, access::sample> tex, uint px, uint py, constant AnimeSROutParams &p) {\n"
"    float r = tex.read(uint2(px, py)).r;\n"
"    float g = tex.read(uint2(px, p.bucketOutH + py)).r;\n"
"    float b = tex.read(uint2(px, 2u * p.bucketOutH + py)).r;\n"
"    return clamp(float3(r, g, b), 0.0f, 1.0f);\n"
"}\n"
"\n"
"// Hardware 2x2 bilinear average per channel (3 L1-cached taps instead of 12 scalar reads).\n"
"static inline float sampleSRBlockLuma(texture2d<float, access::sample> tex, uint sx, uint sy, float3 yCoeff, constant AnimeSROutParams &p) {\n"
"    constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);\n"
"    uint bx0 = min(sx << 1, p.outW - 2u);\n"
"    uint by0 = min(sy << 1, p.outH - 2u);\n"
"    float fx = float(bx0) + 1.0f;\n"
"    float fy = float(by0) + 1.0f;\n"
"    float bh = float(p.bucketOutH);\n"
"    float3 rgb = clamp(float3(\n"
"        tex.sample(lin, float2(fx, fy)).r,\n"
"        tex.sample(lin, float2(fx, bh + fy)).r,\n"
"        tex.sample(lin, float2(fx, 2.0f * bh + fy)).r\n"
"    ), 0.0f, 1.0f);\n"
"    return dot(yCoeff, rgb);\n"
"}\n"
"\n"
"static inline float sampleOrigNormY(texture2d<float, access::sample> origY, uint sx, uint sy, float yBias, float yInvSpan) {\n"
"    float raw = origY.read(uint2(sx, sy)).r;\n"
"    return clamp((raw - yBias) * yInvSpan, 0.0f, 1.0f);\n"
"}\n"
"\n"
"// Fused 2x2-block planar FP16 RGB (IOSurface R16Float texture) -> cropped NV12/P010 with local\n"
"// low-frequency exposure anchoring (cancels AniSD SPAN's ~+0.032 DC brightness/black-level lift\n"
"// while preserving high-frequency line art) and optional live split-screen wipe.\n"
"kernel void planarHalfToNV12CroppedSplit(\n"
"    texture2d<float, access::sample> origY [[texture(0)]],\n"
"    texture2d<float, access::sample> origUV [[texture(1)]],\n"
"    texture2d<float, access::write> yTex [[texture(2)]],\n"
"    texture2d<float, access::write> uvTex [[texture(3)]],\n"
"    texture2d<float, access::sample> inRGB [[texture(4)]],\n"
"    constant AnimeSROutParams &p [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= uvTex.get_width() || gid.y >= uvTex.get_height()) return;\n"
"    uint2 base = gid << 1;\n"
"    uint x0 = min(base.x, p.outW - 1u);\n"
"    uint x1 = min(base.x + 1u, p.outW - 1u);\n"
"    uint y0 = min(base.y, p.outH - 1u);\n"
"    uint y1 = min(base.y + 1u, p.outH - 1u);\n"
"    float3 yCoeff, cbCoeff, crCoeff;\n"
"    if (p.matrixCode == 1u) {\n"
"        yCoeff  = float3( 0.299000f,  0.587000f,  0.114000f);\n"
"        cbCoeff = float3(-0.168736f, -0.331264f,  0.500000f);\n"
"        crCoeff = float3( 0.500000f, -0.418688f, -0.081312f);\n"
"    } else if (p.matrixCode == 2u) {\n"
"        yCoeff  = float3( 0.262700f,  0.678000f,  0.059300f);\n"
"        cbCoeff = float3(-0.139630f, -0.360370f,  0.500000f);\n"
"        crCoeff = float3( 0.500000f, -0.459786f, -0.040214f);\n"
"    } else {\n"
"        yCoeff  = float3( 0.212600f,  0.715200f,  0.072200f);\n"
"        cbCoeff = float3(-0.114572f, -0.385428f,  0.500000f);\n"
"        crCoeff = float3( 0.500000f, -0.454153f, -0.045847f);\n"
"    }\n"
"    float yScale  = p.is10Bit ? (56064.0f / 65535.0f) : (219.0f / 255.0f);\n"
"    float yBias   = p.is10Bit ? (4096.0f / 65535.0f)  : (16.0f / 255.0f);\n"
"    float yInvSpan= p.is10Bit ? (65535.0f / 56064.0f) : (255.0f / 219.0f);\n"
"    float yMin    = yBias;\n"
"    float yMax    = p.is10Bit ? (60160.0f / 65535.0f) : (235.0f / 255.0f);\n"
"    float uvScale = p.is10Bit ? (57344.0f / 65535.0f) : (224.0f / 255.0f);\n"
"    float uvMid   = p.is10Bit ? (32768.0f / 65535.0f) : (128.0f / 255.0f);\n"
"    float uvMin   = p.is10Bit ? (4096.0f / 65535.0f)  : (16.0f / 255.0f);\n"
"    float uvMax   = p.is10Bit ? (61440.0f / 65535.0f) : (240.0f / 255.0f);\n"
"    float3 p00, p10, p01, p11;\n"
"    if (x0 < p.splitX) {\n"
"        p00 = sampleOrigRGB(origY, origUV, x0, y0, p);\n"
"        p10 = (x1 < p.splitX) ? sampleOrigRGB(origY, origUV, x1, y0, p) : readPlanarRGB(inRGB, x1, y0, p);\n"
"        p01 = sampleOrigRGB(origY, origUV, x0, y1, p);\n"
"        p11 = (x1 < p.splitX) ? sampleOrigRGB(origY, origUV, x1, y1, p) : readPlanarRGB(inRGB, x1, y1, p);\n"
"    } else {\n"
"        p00 = readPlanarRGB(inRGB, x0, y0, p);\n"
"        p10 = readPlanarRGB(inRGB, x1, y0, p);\n"
"        p01 = readPlanarRGB(inRGB, x0, y1, p);\n"
"        p11 = readPlanarRGB(inRGB, x1, y1, p);\n"
"        // 5-tap source-grid low-frequency luma anchor (center 0.40 + 4 cardinal neighbors at +-2px 0.15 each).\n"
"        uint srcW = max(1u, origY.get_width());\n"
"        uint srcH = max(1u, origY.get_height());\n"
"        uint sx  = min(gid.x, srcW - 1u);\n"
"        uint sy  = min(gid.y, srcH - 1u);\n"
"        uint sxL = (sx >= 2u) ? (sx - 2u) : 0u;\n"
"        uint sxR = min(sx + 2u, srcW - 1u);\n"
"        uint syU = (sy >= 2u) ? (sy - 2u) : 0u;\n"
"        uint syD = min(sy + 2u, srcH - 1u);\n"
"        float srC  = 0.25f * dot(yCoeff, p00 + p10 + p01 + p11);\n"
"        float srLow = 0.40f * srC\n"
"                    + 0.15f * sampleSRBlockLuma(inRGB, sxL, sy,  yCoeff, p)\n"
"                    + 0.15f * sampleSRBlockLuma(inRGB, sxR, sy,  yCoeff, p)\n"
"                    + 0.15f * sampleSRBlockLuma(inRGB, sx,  syU, yCoeff, p)\n"
"                    + 0.15f * sampleSRBlockLuma(inRGB, sx,  syD, yCoeff, p);\n"
"        float origLow = 0.40f * sampleOrigNormY(origY, sx,  sy,  yBias, yInvSpan)\n"
"                      + 0.15f * sampleOrigNormY(origY, sxL, sy,  yBias, yInvSpan)\n"
"                      + 0.15f * sampleOrigNormY(origY, sxR, sy,  yBias, yInvSpan)\n"
"                      + 0.15f * sampleOrigNormY(origY, sx,  syU, yBias, yInvSpan)\n"
"                      + 0.15f * sampleOrigNormY(origY, sx,  syD, yBias, yInvSpan);\n"
"        float lumaBias = clamp(srLow - origLow, -0.06f, 0.08f);\n"
"        p00 = clamp(p00 - lumaBias, 0.0f, 1.0f);\n"
"        p10 = clamp(p10 - lumaBias, 0.0f, 1.0f);\n"
"        p01 = clamp(p01 - lumaBias, 0.0f, 1.0f);\n"
"        p11 = clamp(p11 - lumaBias, 0.0f, 1.0f);\n"
"    }\n"
"    float3 avg = 0.25f * (p00 + p10 + p01 + p11);\n"
"    if (p.is10Bit != 0u) {\n"
"        if (base.x < p.outW && base.y < p.outH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p00) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y));\n"
"        if (base.x + 1u < p.outW && base.y < p.outH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p10) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x + 1u, base.y));\n"
"        if (base.x < p.outW && base.y + 1u < p.outH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p01) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y + 1u));\n"
"        if (base.x + 1u < p.outW && base.y + 1u < p.outH)\n"
"            yTex.write(float4(clamp(rint(64.0f + dot(yCoeff, p11) * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f), 0.0f, 0.0f, 1.0f), uint2(base.x + 1u, base.y + 1u));\n"
"        float cbOut = clamp(rint(512.0f + dot(cbCoeff, avg) * 896.0f), 64.0f, 960.0f) * (64.0f / 65535.0f);\n"
"        float crOut = clamp(rint(512.0f + dot(crCoeff, avg) * 896.0f), 64.0f, 960.0f) * (64.0f / 65535.0f);\n"
"        uvTex.write(float4(cbOut, crOut, 0.0f, 1.0f), gid);\n"
"    } else {\n"
"        if (base.x < p.outW && base.y < p.outH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p00) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y));\n"
"        if (base.x + 1u < p.outW && base.y < p.outH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p10) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x + 1u, base.y));\n"
"        if (base.x < p.outW && base.y + 1u < p.outH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p01) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x, base.y + 1u));\n"
"        if (base.x + 1u < p.outW && base.y + 1u < p.outH)\n"
"            yTex.write(float4(clamp(dot(yCoeff, p11) * yScale + yBias, yMin, yMax), 0.0f, 0.0f, 1.0f), uint2(base.x + 1u, base.y + 1u));\n"
"        float cbOut = clamp(dot(cbCoeff, avg) * uvScale + uvMid, uvMin, uvMax);\n"
"        float crOut = clamp(dot(crCoeff, avg) * uvScale + uvMid, uvMin, uvMax);\n"
"        uvTex.write(float4(cbOut, crOut, 0.0f, 1.0f), gid);\n"
"    }\n"
"}\n";

typedef struct {
    uint32_t srcW, srcH, dstW, dstH;
    uint32_t matrixCode, is10Bit, leftChroma, _pad;
} AnimeSRInParamsHost;

typedef struct {
    uint32_t outW, outH, bucketOutH, _pad;
    uint32_t matrixCode, is10Bit, leftChroma, splitX;
} AnimeSROutParamsHost;

typedef struct {
    int w;
    int h;
} AnimeSRBucket;

// Must match BUCKETS_HW in scripts/export-animesr-span.py exactly.
static const AnimeSRBucket kAnimeSRBuckets[] = {
    { 640,  480 },
    { 864,  480 },
    { 768,  576 },
    { 960,  544 },
    { 960,  720 },
    { 1280, 720 },
    { 1920, 1080 },
};

static BOOL pick_animesr_bucket(int w, int h, int *outBW, int *outBH) {
    if (w < 64 || h < 64 || (w & 1) || (h & 1) || w > 1920 || h > 1080) return NO;
    int bestW = 0, bestH = 0;
    int64_t bestArea = INT64_MAX;
    size_t count = sizeof(kAnimeSRBuckets) / sizeof(kAnimeSRBuckets[0]);
    for (size_t i = 0; i < count; i++) {
        int bw = kAnimeSRBuckets[i].w;
        int bh = kAnimeSRBuckets[i].h;
        if (bw >= w && bh >= h) {
            int64_t area = (int64_t)bw * (int64_t)bh;
            if (area < bestArea) {
                bestArea = area;
                bestW = bw;
                bestH = bh;
            }
        }
    }
    if (bestW <= 0 || bestH <= 0) return NO;
    *outBW = bestW;
    *outBH = bestH;
    return YES;
}

@interface AnimeSRMetalBridge : NSObject
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, strong) id<MTLComputePipelineState> nv12ToPlanar;
@property (nonatomic, strong) id<MTLComputePipelineState> planarToNV12;
@end

@implementation AnimeSRMetalBridge
+ (instancetype)shared {
    static AnimeSRMetalBridge *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) return;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kAnimeSRMetalSource options:nil error:&err];
        if (!lib) {
            NSLog(@"IIVE AnimeSR Metal shader compile failed: %@", err);
            return;
        }
        id<MTLFunction> f1 = [lib newFunctionWithName:@"nv12ToPlanarHalfPadded"];
        id<MTLFunction> f2 = [lib newFunctionWithName:@"planarHalfToNV12CroppedSplit"];
        if (!f1 || !f2) return;
        id<MTLComputePipelineState> p1 = [dev newComputePipelineStateWithFunction:f1 error:&err];
        id<MTLComputePipelineState> p2 = [dev newComputePipelineStateWithFunction:f2 error:&err];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!p1 || !p2 || !q) return;
        AnimeSRMetalBridge *b = [AnimeSRMetalBridge new];
        b.device = dev;
        b.queue = q;
        b.nv12ToPlanar = p1;
        b.planarToNV12 = p2;
        instance = b;
    });
    return instance;
}
@end

static NSURL *resolve_animesr_model_url(const char *explicitPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (explicitPath && explicitPath[0] != '\0') {
        NSString *p = [NSString stringWithUTF8String:explicitPath];
        if ([fm fileExistsAtPath:p]) return [NSURL fileURLWithPath:p];
    }
    const char *envPath = getenv("IIVE_ANIMESR_MODEL");
    if (envPath && envPath[0] != '\0') {
        NSString *p = [NSString stringWithUTF8String:envPath];
        if ([fm fileExistsAtPath:p]) return [NSURL fileURLWithPath:p];
    }
    NSBundle *mainBundle = [NSBundle mainBundle];
    NSURL *bundledCompiled = [mainBundle URLForResource:@"animesr-span-x2" withExtension:@"mlmodelc" subdirectory:@"Models"];
    if (bundledCompiled && [fm fileExistsAtPath:bundledCompiled.path]) return bundledCompiled;
    NSURL *bundledPkg = [mainBundle URLForResource:@"animesr-span-x2" withExtension:@"mlpackage" subdirectory:@"Models"];
    if (bundledPkg && [fm fileExistsAtPath:bundledPkg.path]) return bundledPkg;

    NSArray<NSString *> *devCandidates = @[
        @"/Users/august/Project/video enhancer/build/models/animesr-span-x2.mlmodelc",
        @"/Users/august/Project/video enhancer/build/models/animesr-span-x2.mlpackage",
    ];
    for (NSString *cand in devCandidates) {
        if ([fm fileExistsAtPath:cand]) return [NSURL fileURLWithPath:cand];
    }
    return nil;
}

static MLModel *shared_animesr_model(const char *explicitPath) {
    static NSMutableDictionary<NSString *, MLModel *> *modelCache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        modelCache = [NSMutableDictionary dictionary];
    });
    NSURL *srcURL = resolve_animesr_model_url(explicitPath);
    if (!srcURL) return nil;
    NSString *key = srcURL.path;
    @synchronized(modelCache) {
        MLModel *cached = modelCache[key];
        if (cached) return cached;
    }

    NSURL *compiledURL = srcURL;
    BOOL needsCleanup = NO;
    NSError *err = nil;
    if (![[srcURL pathExtension] isEqualToString:@"mlmodelc"]) {
        // Persist compiled .mlmodelc in Caches so subsequent launches load instantly without re-compiling.
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *caches = [[fm URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *cacheDir = caches ? [caches URLByAppendingPathComponent:@"LumaPlayer/CoreML" isDirectory:YES] : nil;
        NSURL *cachedCompiled = cacheDir ? [cacheDir URLByAppendingPathComponent:@"animesr-span-x2.mlmodelc" isDirectory:YES] : nil;
        if (cachedCompiled && [fm fileExistsAtPath:cachedCompiled.path]) {
            compiledURL = cachedCompiled;
        } else {
            NSURL *tmpCompiled = [MLModel compileModelAtURL:srcURL error:&err];
            if (!tmpCompiled) {
                NSLog(@"IIVE AnimeSR Core ML compile failed: %@", err);
                return nil;
            }
            if (cacheDir && cachedCompiled) {
                [fm createDirectoryAtURL:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
                [fm removeItemAtURL:cachedCompiled error:nil];
                if ([fm copyItemAtURL:tmpCompiled toURL:cachedCompiled error:nil]) {
                    [fm removeItemAtURL:tmpCompiled error:nil];
                    compiledURL = cachedCompiled;
                } else {
                    compiledURL = tmpCompiled;
                    needsCleanup = YES;
                }
            } else {
                compiledURL = tmpCompiled;
                needsCleanup = YES;
            }
        }
    }

    MLModelConfiguration *cfg = [MLModelConfiguration new];
    cfg.computeUnits = MLComputeUnitsAll; // Prefer Apple Neural Engine (ANE) + GPU
    MLModel *model = [MLModel modelWithContentsOfURL:compiledURL configuration:cfg error:&err];
    if (needsCleanup) {
        [[NSFileManager defaultManager] removeItemAtURL:compiledURL error:nil];
    }
    if (!model) {
        NSLog(@"IIVE AnimeSR Core ML load failed: %@", err);
        return nil;
    }
    @synchronized(modelCache) {
        modelCache[key] = model;
    }
    return model;
}

@interface AnimeSREngine : NSObject
@property (nonatomic, copy) NSString *cacheKey;
@property (nonatomic, strong) MLModel *model;
@property CVPixelBufferRef inTensorPB;
@property CVPixelBufferRef outTensorPB;
@property CVMetalTextureRef inTensorTexRef;
@property CVMetalTextureRef outTensorTexRef;
@property (nonatomic, strong) MLMultiArray *inArray;
@property (nonatomic, strong) MLMultiArray *outArray;
@property (nonatomic, strong) MLPredictionOptions *predOptions;
@property (nonatomic, strong) id<MLFeatureProvider> inputProvider;
@property int srcW;
@property int srcH;
@property int bucketW;
@property int bucketH;
@property BOOL is10Bit;
@property CVMetalTextureCacheRef textureCache;
@property CVPixelBufferPoolRef inputPool;
@property CVPixelBufferPoolRef outputPool;
@property (nonatomic, copy) NSDictionary *inputPoolAttrs;
@property (nonatomic, copy) NSDictionary *outputPoolAttrs;
@property uint64_t processedFrames;
@property BOOL timingValid;
@property double lastModelMs;
@property double lastWaitMs;
@property double lastParkedAt;
- (CVPixelBufferPoolRef)ensureInputPool;
- (CVPixelBufferPoolRef)ensureOutputPool;
@end

static CVPixelBufferPoolRef ensureAnimeSRPool(CVPixelBufferPoolRef *poolSlot, NSDictionary *attrs, double maxAge);

@implementation AnimeSREngine
- (CVPixelBufferPoolRef)ensureInputPool {
    return ensureAnimeSRPool(&_inputPool, self.inputPoolAttrs, 0.25);
}
- (CVPixelBufferPoolRef)ensureOutputPool {
    return ensureAnimeSRPool(&_outputPool, self.outputPoolAttrs, self.is10Bit ? 0.15 : 0.25);
}
- (void)dealloc {
    if (_inTensorTexRef) CFRelease(_inTensorTexRef);
    if (_outTensorTexRef) CFRelease(_outTensorTexRef);
    if (_inTensorPB) CVPixelBufferRelease(_inTensorPB);
    if (_outTensorPB) CVPixelBufferRelease(_outTensorPB);
    if (_textureCache) CFRelease(_textureCache);
    if (_inputPool) CFRelease(_inputPool);
    if (_outputPool) CFRelease(_outputPool);
}
@end

static NSMutableArray<AnimeSREngine *> *animesr_warm_cache(void) {
    static NSMutableArray<AnimeSREngine *> *cache = nil;
    static dispatch_source_t pressure = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableArray arrayWithCapacity:2];
        pressure = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
            DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        if (pressure) {
            dispatch_source_set_event_handler(pressure, ^{
                @synchronized(cache) { [cache removeAllObjects]; }
            });
            dispatch_resume(pressure);
        }
    });
    return cache;
}

static AnimeSREngine *pop_warm_animesr(NSString *key) {
    NSMutableArray<AnimeSREngine *> *cache = animesr_warm_cache();
    @synchronized(cache) {
        for (NSInteger i = (NSInteger)cache.count - 1; i >= 0; i--) {
            AnimeSREngine *e = cache[(NSUInteger)i];
            if ([e.cacheKey isEqualToString:key]) {
                [cache removeObjectAtIndex:(NSUInteger)i];
                return e;
            }
        }
    }
    return nil;
}

static void park_warm_animesr(AnimeSREngine *engine) {
    if (!engine || !engine.cacheKey) return;
    engine.lastParkedAt = CFAbsoluteTimeGetCurrent();
    NSMutableArray<AnimeSREngine *> *cache = animesr_warm_cache();
    @synchronized(cache) {
        for (NSInteger i = (NSInteger)cache.count - 1; i >= 0; i--) {
            if ([cache[(NSUInteger)i].cacheKey isEqualToString:engine.cacheKey]) {
                [cache removeObjectAtIndex:(NSUInteger)i];
            }
        }
        [cache addObject:engine];
        while (cache.count > 1) {
            [cache removeObjectAtIndex:0];
        }
    }
}

static NSMutableSet<NSString *> *animesr_failed_keys(void) {
    static NSMutableSet<NSString *> *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ set = [NSMutableSet set]; });
    return set;
}

static NSMutableSet<NSString *> *animesr_inflight_keys(void) {
    static NSMutableSet<NSString *> *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ set = [NSMutableSet set]; });
    return set;
}

static NSDictionary *makeAnimeSRYUVAttrs(int w, int h, BOOL is10Bit) {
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

static BOOL animeSRP010HasHDRHints(CVPixelBufferRef buf) {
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

static uint32_t detectAnimeSRMatrixCode(CVPixelBufferRef buf) {
    if (!buf) return 0;
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(buf) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    CFTypeRef mat = CVBufferCopyAttachment(buf, kCVImageBufferYCbCrMatrixKey, NULL);
    if (mat) {
        uint32_t code = 0u;
        if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_709_2)) code = 0u;
        else if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_601_4)) code = 1u;
        else if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_2020)) code = 2u;
        else if (is10Bit && animeSRP010HasHDRHints(buf)) code = 2u;
        CFRelease(mat);
        return code;
    }
    return (is10Bit && animeSRP010HasHDRHints(buf)) ? 2u : 0u;
}

static uint32_t detectAnimeSRLeftChroma(CVPixelBufferRef buf) {
    if (!buf) return 0u;
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(buf) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    CFTypeRef loc = CVBufferCopyAttachment(buf, kCVImageBufferChromaLocationTopFieldKey, NULL);
    if (!loc) return is10Bit ? 1u : 0u;
    uint32_t isLeft = CFEqual(loc, kCVImageBufferChromaLocation_Left) ? 1u : 0u;
    CFRelease(loc);
    return isLeft;
}

static CVPixelBufferPoolRef ensureAnimeSRPool(CVPixelBufferPoolRef *poolSlot, NSDictionary *attrs, double maxAge) {
    if (*poolSlot) return *poolSlot;
    if (!attrs) return NULL;
    NSDictionary *policy = @{
        (NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @0,
        (NSString *)kCVPixelBufferPoolMaximumBufferAgeKey: @(maxAge),
    };
    CVPixelBufferPoolRef pool = NULL;
    if (CVPixelBufferPoolCreate(NULL, (__bridge CFDictionaryRef)policy, (__bridge CFDictionaryRef)attrs, &pool) != kCVReturnSuccess) {
        return NULL;
    }
    *poolSlot = pool;
    return pool;
}

static CVPixelBufferRef makeAnimeSRTensorPixelBuffer(int width, int height) {
    NSDictionary *attrs = @{
        (NSString *)kCVPixelBufferWidthKey: @(width),
        (NSString *)kCVPixelBufferHeightKey: @(height),
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_OneComponent16Half),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, (size_t)width, (size_t)height,
                            kCVPixelFormatType_OneComponent16Half,
                            (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess) {
        return NULL;
    }
    return pb;
}

void *iive_animesr_create(int width, int height, int is_10bit, const char *model_path) { @autoreleasepool {
    int bw = 0, bh = 0;
    if (!pick_animesr_bucket(width, height, &bw, &bh)) return NULL;
    BOOL b10 = (is_10bit != 0);
    NSString *key = [NSString stringWithFormat:@"animesr|%dx%d|b=%dx%d|b10=%d", width, height, bw, bh, b10 ? 1 : 0];
    AnimeSREngine *warm = pop_warm_animesr(key);
    if (warm) return (__bridge_retained void *)warm;

    AnimeSRMetalBridge *bridge = [AnimeSRMetalBridge shared];
    if (!bridge) return NULL;
    MLModel *model = shared_animesr_model(model_path);
    if (!model) return NULL;

    int outW = bw * 2;
    int outH = bh * 2;
    CVPixelBufferRef inPB = makeAnimeSRTensorPixelBuffer(bw, 3 * bh);
    CVPixelBufferRef outPB = makeAnimeSRTensorPixelBuffer(outW, 3 * outH);
    if (!inPB || !outPB) {
        if (inPB) CVPixelBufferRelease(inPB);
        if (outPB) CVPixelBufferRelease(outPB);
        return NULL;
    }

    NSError *err = nil;
    NSArray<NSNumber *> *inShape = @[@1, @3, @(bh), @(bw)];
    NSArray<NSNumber *> *outShape = @[@1, @3, @(outH), @(outW)];
    MLMultiArray *inArr = [[MLMultiArray alloc] initWithPixelBuffer:inPB shape:inShape];
    MLMultiArray *outArr = [[MLMultiArray alloc] initWithPixelBuffer:outPB shape:outShape];
    if (!inArr || !outArr) {
        NSLog(@"IIVE AnimeSR IOSurface MLMultiArray wrap failed (%dx%d)", bw, bh);
        CVPixelBufferRelease(inPB);
        CVPixelBufferRelease(outPB);
        return NULL;
    }

    MLDictionaryFeatureProvider *provider = [[MLDictionaryFeatureProvider alloc]
        initWithDictionary:@{ @"input": [MLFeatureValue featureValueWithMultiArray:inArr] }
                     error:&err];
    if (!provider) {
        CVPixelBufferRelease(inPB);
        CVPixelBufferRelease(outPB);
        return NULL;
    }

    MLPredictionOptions *opts = [MLPredictionOptions new];
    opts.outputBackings = @{ @"output": outArr };

    CVMetalTextureCacheRef cache = NULL;
    if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, bridge.device, NULL, &cache) != kCVReturnSuccess || !cache) {
        CVPixelBufferRelease(inPB);
        CVPixelBufferRelease(outPB);
        return NULL;
    }

    CVMetalTextureRef inTexRef = NULL, outTexRef = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, inPB, NULL, MTLPixelFormatR16Float, (size_t)bw, (size_t)(3 * bh), 0, &inTexRef) != kCVReturnSuccess || !inTexRef ||
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, outPB, NULL, MTLPixelFormatR16Float, (size_t)outW, (size_t)(3 * outH), 0, &outTexRef) != kCVReturnSuccess || !outTexRef) {
        if (inTexRef) CFRelease(inTexRef);
        if (outTexRef) CFRelease(outTexRef);
        CFRelease(cache);
        CVPixelBufferRelease(inPB);
        CVPixelBufferRelease(outPB);
        return NULL;
    }

    // Run a 1-shot dummy prediction during engine creation (off-thread in try_acquire/prewarm)
    // so Core ML compiles the ANE plan before Frame 0, eliminating the ~1.2s first-frame stall.
    CVPixelBufferLockBaseAddress(inPB, 0);
    void *inBase = CVPixelBufferGetBaseAddress(inPB);
    size_t inBpr = CVPixelBufferGetBytesPerRow(inPB);
    if (inBase && inBpr > 0) memset(inBase, 0, inBpr * (size_t)(3 * bh));
    CVPixelBufferUnlockBaseAddress(inPB, 0);

    id<MLFeatureProvider> warmupOut = [model predictionFromFeatures:provider options:opts error:&err];
    if (!warmupOut) {
        NSLog(@"IIVE AnimeSR warmup prediction failed (%dx%d bucket %dx%d): %@", width, height, bw, bh, err);
        CFRelease(inTexRef);
        CFRelease(outTexRef);
        CFRelease(cache);
        CVPixelBufferRelease(inPB);
        CVPixelBufferRelease(outPB);
        return NULL;
    }

    AnimeSREngine *engine = [AnimeSREngine new];
    engine.cacheKey = key;
    engine.model = model;
    engine.inTensorPB = inPB;
    engine.outTensorPB = outPB;
    engine.inTensorTexRef = inTexRef;
    engine.outTensorTexRef = outTexRef;
    engine.inArray = inArr;
    engine.outArray = outArr;
    engine.predOptions = opts;
    engine.inputProvider = provider;
    engine.srcW = width;
    engine.srcH = height;
    engine.bucketW = bw;
    engine.bucketH = bh;
    engine.is10Bit = b10;
    engine.textureCache = cache;
    engine.inputPoolAttrs = makeAnimeSRYUVAttrs(width, height, b10);
    engine.outputPoolAttrs = makeAnimeSRYUVAttrs(width * 2, height * 2, b10);
    return (__bridge_retained void *)engine;
}}

void *iive_animesr_try_acquire(int width, int height, int is_10bit, const char *model_path, int *out_state) { @autoreleasepool {
    if (out_state) *out_state = -1;
    int bw = 0, bh = 0;
    if (!pick_animesr_bucket(width, height, &bw, &bh)) return NULL;
    BOOL b10 = (is_10bit != 0);
    NSString *key = [NSString stringWithFormat:@"animesr|%dx%d|b=%dx%d|b10=%d", width, height, bw, bh, b10 ? 1 : 0];
    AnimeSREngine *warm = pop_warm_animesr(key);
    if (warm) {
        if (out_state) *out_state = 1;
        return (__bridge_retained void *)warm;
    }
    NSMutableSet<NSString *> *failed = animesr_failed_keys();
    @synchronized(failed) {
        if ([failed containsObject:key]) {
            if (out_state) *out_state = -1;
            return NULL;
        }
    }
    NSMutableSet<NSString *> *inFlight = animesr_inflight_keys();
    BOOL shouldLaunch = NO;
    @synchronized(inFlight) {
        if (![inFlight containsObject:key] && inFlight.count < 2) {
            [inFlight addObject:key];
            shouldLaunch = YES;
        }
    }
    if (shouldLaunch) {
        NSString *pathCopy = (model_path && model_path[0]) ? [NSString stringWithUTF8String:model_path] : nil;
        static dispatch_queue_t warmQueue = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
            warmQueue = dispatch_queue_create("org.iive.animesr.prewarm", attr);
        });
        dispatch_async(warmQueue, ^{
            @autoreleasepool {
                // iive_animesr_create already runs the 1-shot dummy warmup prediction to compile the ANE plan.
                void *handle = iive_animesr_create(width, height, is_10bit, pathCopy ? pathCopy.UTF8String : NULL);
                if (handle) {
                    iive_animesr_destroy(handle);
                } else {
                    @synchronized(failed) { [failed addObject:key]; }
                }
                @synchronized(inFlight) { [inFlight removeObject:key]; }
            }
        });
    }
    if (out_state) *out_state = 0;
    return NULL;
}}

bool iive_animesr_accepts_left_chroma(void *handle) {
    return handle != NULL;
}

CVPixelBufferRef iive_animesr_input(void *handle) {
    if (!handle) return NULL;
    AnimeSREngine *engine = (__bridge AnimeSREngine *)handle;
    CVPixelBufferPoolRef pool = [engine ensureInputPool];
    if (!pool) return NULL;
    CVPixelBufferRef pixels = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pixels);
    return pixels;
}

CVPixelBufferRef iive_animesr_process_split(void *handle, CVPixelBufferRef current, float split) { @autoreleasepool {
    if (!handle || !current) return NULL;
    AnimeSREngine *engine = (__bridge AnimeSREngine *)handle;
    AnimeSRMetalBridge *bridge = [AnimeSRMetalBridge shared];
    if (!bridge || !engine.model || !engine.textureCache) return NULL;

    CVPixelBufferPoolRef outPool = [engine ensureOutputPool];
    if (!outPool) return NULL;
    CVPixelBufferRef output = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, outPool, &output) != kCVReturnSuccess || !output) return NULL;

    size_t srcW = CVPixelBufferGetWidth(current);
    size_t srcH = CVPixelBufferGetHeight(current);
    size_t srcUVW = CVPixelBufferGetWidthOfPlane(current, 1);
    size_t srcUVH = CVPixelBufferGetHeightOfPlane(current, 1);
    BOOL src10 = (CVPixelBufferGetPixelFormatType(current) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    MTLPixelFormat srcYFmt = src10 ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    MTLPixelFormat srcUVFmt = src10 ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;

    size_t dstW = CVPixelBufferGetWidth(output);
    size_t dstH = CVPixelBufferGetHeight(output);
    size_t dstUVW = CVPixelBufferGetWidthOfPlane(output, 1);
    size_t dstUVH = CVPixelBufferGetHeightOfPlane(output, 1);
    BOOL dst10 = (CVPixelBufferGetPixelFormatType(output) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    MTLPixelFormat dstYFmt = dst10 ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    MTLPixelFormat dstUVFmt = dst10 ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;

    CVMetalTextureRef sYRef = NULL, sUVRef = NULL, dYRef = NULL, dUVRef = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, engine.textureCache, current, NULL, srcYFmt, srcW, srcH, 0, &sYRef) != kCVReturnSuccess ||
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, engine.textureCache, current, NULL, srcUVFmt, srcUVW, srcUVH, 1, &sUVRef) != kCVReturnSuccess ||
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, engine.textureCache, output, NULL, dstYFmt, dstW, dstH, 0, &dYRef) != kCVReturnSuccess ||
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, engine.textureCache, output, NULL, dstUVFmt, dstUVW, dstUVH, 1, &dUVRef) != kCVReturnSuccess) {
        if (sYRef) CFRelease(sYRef);
        if (sUVRef) CFRelease(sUVRef);
        if (dYRef) CFRelease(dYRef);
        if (dUVRef) CFRelease(dUVRef);
        CVPixelBufferRelease(output);
        return NULL;
    }

    uint32_t matrixCode = detectAnimeSRMatrixCode(current);
    uint32_t leftChroma = detectAnimeSRLeftChroma(current);
    CFAbsoluteTime tTotal0 = CFAbsoluteTimeGetCurrent();

    // Pass 1: Metal NV12/P010 -> edge-padded planar FP16 RGB directly into ANE IOSurface texture.
    id<MTLCommandBuffer> inCmd = [bridge.queue commandBuffer];
    BOOL ok = (inCmd != nil);
    if (ok) {
        AnimeSRInParamsHost inP = {
            (uint32_t)srcW, (uint32_t)srcH,
            (uint32_t)engine.bucketW, (uint32_t)engine.bucketH,
            matrixCode, src10 ? 1u : 0u, leftChroma, 0u
        };
        id<MTLComputeCommandEncoder> enc = [inCmd computeCommandEncoder];
        [enc setComputePipelineState:bridge.nv12ToPlanar];
        [enc setTexture:CVMetalTextureGetTexture(sYRef) atIndex:0];
        [enc setTexture:CVMetalTextureGetTexture(sUVRef) atIndex:1];
        [enc setTexture:CVMetalTextureGetTexture(engine.inTensorTexRef) atIndex:2];
        [enc setBytes:&inP length:sizeof(inP) atIndex:0];
        [enc dispatchThreads:MTLSizeMake((NSUInteger)engine.bucketW, (NSUInteger)engine.bucketH, 1)
       threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];
        [inCmd commit];
        [inCmd waitUntilCompleted];
        ok = (inCmd.status == MTLCommandBufferStatusCompleted && !inCmd.error);
    }

    // Pass 2: Core ML / ANE SPAN 2x restoration directly into IOSurface-backed outTensorPB.
    double modelMs = 0.0;
    if (ok) {
        CFAbsoluteTime tModel0 = CFAbsoluteTimeGetCurrent();
        NSError *predErr = nil;
        id<MLFeatureProvider> pred = [engine.model predictionFromFeatures:engine.inputProvider options:engine.predOptions error:&predErr];
        modelMs = (CFAbsoluteTimeGetCurrent() - tModel0) * 1000.0;
        if (!pred) {
            NSLog(@"IIVE AnimeSR Core ML inference failed: %@", predErr);
            ok = NO;
        }
    }

    // Pass 3: Metal cropped planar FP16 RGB (IOSurface R16Float texture) -> NV12/P010 with optional live split-screen wipe.
    if (ok) {
        id<MTLCommandBuffer> outCmd = [bridge.queue commandBuffer];
        ok = (outCmd != nil);
        if (ok) {
            float clampedSplit = fminf(1.0f, fmaxf(0.0f, split));
            uint32_t splitX = (clampedSplit > 0.001f) ? (((uint32_t)lroundf((float)dstW * clampedSplit)) & ~1u) : 0u;
            AnimeSROutParamsHost outP = {
                (uint32_t)dstW, (uint32_t)dstH, (uint32_t)(engine.bucketH * 2), 0u,
                matrixCode, dst10 ? 1u : 0u, leftChroma, splitX
            };
            id<MTLComputeCommandEncoder> enc = [outCmd computeCommandEncoder];
            [enc setComputePipelineState:bridge.planarToNV12];
            [enc setTexture:CVMetalTextureGetTexture(sYRef) atIndex:0];
            [enc setTexture:CVMetalTextureGetTexture(sUVRef) atIndex:1];
            [enc setTexture:CVMetalTextureGetTexture(dYRef) atIndex:2];
            [enc setTexture:CVMetalTextureGetTexture(dUVRef) atIndex:3];
            [enc setTexture:CVMetalTextureGetTexture(engine.outTensorTexRef) atIndex:4];
            [enc setBytes:&outP length:sizeof(outP) atIndex:0];
            [enc dispatchThreads:MTLSizeMake(dstUVW, dstUVH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [enc endEncoding];
            [outCmd commit];
            [outCmd waitUntilCompleted];
            ok = (outCmd.status == MTLCommandBufferStatusCompleted && !outCmd.error);
        }
    }

    CFRelease(sYRef);
    CFRelease(sUVRef);
    CFRelease(dYRef);
    CFRelease(dUVRef);

    if (!ok) {
        CVPixelBufferRelease(output);
        return NULL;
    }

    double totalMs = (CFAbsoluteTimeGetCurrent() - tTotal0) * 1000.0;
    engine.lastModelMs = modelMs;
    engine.lastWaitMs = totalMs;
    engine.timingValid = YES;
    engine.processedFrames++;
    if ((engine.processedFrames & 31) == 0 && engine.textureCache) {
        CVMetalTextureCacheFlush(engine.textureCache, 0);
    }

    CVBufferPropagateAttachments(current, output);
    if (!CVBufferHasAttachment(output, kCVImageBufferYCbCrMatrixKey)) {
        CFStringRef mat = (matrixCode == 2u) ? kCVImageBufferYCbCrMatrix_ITU_R_2020
                        : (matrixCode == 1u ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2);
        CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, mat, kCVAttachmentMode_ShouldPropagate);
    }
    if (!CVBufferHasAttachment(output, kCVImageBufferColorPrimariesKey)) {
        CFStringRef prim = (matrixCode == 2u) ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2;
        CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, prim, kCVAttachmentMode_ShouldPropagate);
    }
    if (!CVBufferHasAttachment(output, kCVImageBufferTransferFunctionKey)) {
        CFStringRef trc = (matrixCode == 2u) ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2;
        CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, trc, kCVAttachmentMode_ShouldPropagate);
    }
    CVBufferSetAttachment(output, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(output, kCVImageBufferChromaLocationBottomFieldKey, kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    return output;
}}

int iive_animesr_timing(void *handle, double *gpu_ms, double *wait_ms) {
    if (!handle) return 0;
    AnimeSREngine *engine = (__bridge AnimeSREngine *)handle;
    if (!engine.timingValid) return 0;
    if (gpu_ms) *gpu_ms = engine.lastModelMs;
    if (wait_ms) *wait_ms = engine.lastWaitMs;
    return 1;
}

void iive_animesr_trim(void *handle) {
    if (!handle) return;
    AnimeSREngine *engine = (__bridge AnimeSREngine *)handle;
    if (engine.textureCache) CVMetalTextureCacheFlush(engine.textureCache, 0);
    if (engine.inputPool) CVPixelBufferPoolFlush(engine.inputPool, kCVPixelBufferPoolFlushExcessBuffers);
    if (engine.outputPool) CVPixelBufferPoolFlush(engine.outputPool, kCVPixelBufferPoolFlushExcessBuffers);
}

void iive_animesr_destroy(void *handle) { @autoreleasepool {
    if (!handle) return;
    iive_animesr_trim(handle);
    AnimeSREngine *engine = CFBridgingRelease(handle);
    park_warm_animesr(engine);
}}
