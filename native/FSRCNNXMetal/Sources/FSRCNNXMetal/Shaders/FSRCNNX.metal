// SPDX-License-Identifier: GPL-3.0-or-later
#include <metal_stdlib>
using namespace metal;
kernel void fsrReadLuma(texture2d<half,access::read> y [[texture(0)]],
                        device half *out [[buffer(0)]],
                        constant float &lumaScale [[buffer(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if(gid.x>=y.get_width() || gid.y>=y.get_height()) return;
    float sampleY = clamp(float(y.read(gid).r) * lumaScale, 0.0f, 1.0f);
    out[gid.y*y.get_width()+gid.x]=half(sampleY);
}
// Fused 2x2-block output kernel: 1 thread per input pixel writes 4 luma + 1 chroma.
// chromaParams: .x = input UV shift, .y = input scale (1.0 for 8-bit, 257/256 for P010),
// .z = splitRatio in [0, 1], .w = origUV shift.
static inline float fsrEncodeOut(float v, bool is10Bit) {
    if (is10Bit) {
        return clamp(rint(v * 1020.0f), 0.0f, 1023.0f) * (64.0f / 65535.0f);
    }
    return clamp(v, 0.0f, 1.0f);
}
kernel void fsrWriteNV12(device const half4 *subpixel [[buffer(0)]],
                         texture2d<half,access::sample> sourceUV [[texture(0)]],
                         texture2d<float,access::write> y [[texture(1)]],
                         texture2d<float,access::write> uv [[texture(2)]],
                         texture2d<half,access::sample> origY [[texture(3)]],
                         texture2d<half,access::sample> origUV [[texture(4)]],
                         texture2d<half,access::sample> sourceY [[texture(5)]],
                         constant float4 &chromaParams [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    uint uvW = uv.get_width();
    uint uvH = uv.get_height();
    if (gid.x >= uvW || gid.y >= uvH) return;
    constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::linear);
    uint2 base = gid << 1;
    float invW = 1.0f / float(y.get_width());
    float invH = 1.0f / float(y.get_height());
    float2 invSrcY = float2(1.0f / float(sourceY.get_width()), 1.0f / float(sourceY.get_height()));
    float2 blockCenter = (float2(gid) + 0.5f) / float2(uvW, uvH);

    // Phase 9/12: Soft local anti-ringing clamp against the FSR input luma neighborhood (sourceY).
    // Always reads sourceY (not origY) so Pre-Scale split-screen right-half remains bit-exact.
    float yC = clamp(float(sourceY.sample(s, blockCenter).r) * chromaParams.y, 0.0f, 1.0f);
    float yL = clamp(float(sourceY.sample(s, blockCenter + float2(-invSrcY.x, 0.0f)).r) * chromaParams.y, 0.0f, 1.0f);
    float yR = clamp(float(sourceY.sample(s, blockCenter + float2( invSrcY.x, 0.0f)).r) * chromaParams.y, 0.0f, 1.0f);
    float yT = clamp(float(sourceY.sample(s, blockCenter + float2(0.0f, -invSrcY.y)).r) * chromaParams.y, 0.0f, 1.0f);
    float yB = clamp(float(sourceY.sample(s, blockCenter + float2(0.0f,  invSrcY.y)).r) * chromaParams.y, 0.0f, 1.0f);
    float minY = min(yC, min(min(yL, yR), min(yT, yB)));
    float maxY = max(yC, max(max(yL, yR), max(yT, yB)));
    float arMargin = 0.018f;
    float loY = max(0.0f, minY - arMargin);
    float hiY = min(1.0f, maxY + arMargin);

    half4 sp = subpixel[gid.y * uvW + gid.x];
    float splitRatio = chromaParams.z;
    float fy00 = clamp(float(sp[0]), 0.0f, 1.0f);
    float fy01 = clamp(float(sp[1]), 0.0f, 1.0f);
    float fy10 = clamp(float(sp[2]), 0.0f, 1.0f);
    float fy11 = clamp(float(sp[3]), 0.0f, 1.0f);
    // Soft blend toward anti-ringing bounds (75% clamp weight avoids flat-clipping artifacts).
    half y00 = half(mix(fy00, clamp(fy00, loY, hiY), 0.75f));
    half y01 = half(mix(fy01, clamp(fy01, loY, hiY), 0.75f));
    half y10 = half(mix(fy10, clamp(fy10, loY, hiY), 0.75f));
    half y11 = half(mix(fy11, clamp(fy11, loY, hiY), 0.75f));
    if (splitRatio > 0.0f) {
        float u0 = (float(base.x) + 0.5f) * invW;
        float u1 = (float(base.x + 1) + 0.5f) * invW;
        float v0 = (float(base.y) + 0.5f) * invH;
        float v1 = (float(base.y + 1) + 0.5f) * invH;
        if (u0 < splitRatio) {
            y00 = half(clamp(float(origY.sample(s, float2(u0, v0)).r) * chromaParams.y, 0.0f, 1.0f));
            y01 = half(clamp(float(origY.sample(s, float2(u0, v1)).r) * chromaParams.y, 0.0f, 1.0f));
        }
        if (u1 < splitRatio) {
            y10 = half(clamp(float(origY.sample(s, float2(u1, v0)).r) * chromaParams.y, 0.0f, 1.0f));
            y11 = half(clamp(float(origY.sample(s, float2(u1, v1)).r) * chromaParams.y, 0.0f, 1.0f));
        }
    }
    bool is10Bit = (chromaParams.y > 1.001f);
    y.write(float4(fsrEncodeOut(float(y00), is10Bit), 0.0f, 0.0f, 1.0f), uint2(base.x,     base.y));
    y.write(float4(fsrEncodeOut(float(y01), is10Bit), 0.0f, 0.0f, 1.0f), uint2(base.x,     base.y + 1));
    y.write(float4(fsrEncodeOut(float(y10), is10Bit), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y));
    y.write(float4(fsrEncodeOut(float(y11), is10Bit), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y + 1));
    float2 pos = blockCenter;
    bool useOrigUV = (splitRatio > 0.0f && pos.x < splitRatio);
    float2 chroma;
    if (useOrigUV) {
        float2 opos = pos;
        opos.x += chromaParams.w / float(origUV.get_width());
        chroma = clamp(float2(origUV.sample(s, opos).rg) * chromaParams.y, 0.0f, 1.0f);
    } else {
        float2 invSrcUV = float2(1.0f / float(sourceUV.get_width()), 1.0f / float(sourceUV.get_height()));
        float2 uvPos = pos;
        uvPos.x += chromaParams.x * invSrcUV.x;
        float2 cC = clamp(float2(sourceUV.sample(s, uvPos).rg) * chromaParams.y, 0.0f, 1.0f);

        // Phase 9/12: Fused CfL (Chroma-from-Luma) linear regression guided by the super-resolved luma block.
        // Sharpens 4:2:0 chroma transitions along luma edges with zero extra VRAM or dispatch passes.
        float2 cL = clamp(float2(sourceUV.sample(s, uvPos + float2(-invSrcUV.x, 0.0f)).rg) * chromaParams.y, 0.0f, 1.0f);
        float2 cR = clamp(float2(sourceUV.sample(s, uvPos + float2( invSrcUV.x, 0.0f)).rg) * chromaParams.y, 0.0f, 1.0f);
        float2 cT = clamp(float2(sourceUV.sample(s, uvPos + float2(0.0f, -invSrcUV.y)).rg) * chromaParams.y, 0.0f, 1.0f);
        float2 cB = clamp(float2(sourceUV.sample(s, uvPos + float2(0.0f,  invSrcUV.y)).rg) * chromaParams.y, 0.0f, 1.0f);

        float yCL = clamp(float(sourceY.sample(s, pos + float2(-invSrcUV.x, 0.0f)).r) * chromaParams.y, 0.0f, 1.0f);
        float yCR = clamp(float(sourceY.sample(s, pos + float2( invSrcUV.x, 0.0f)).r) * chromaParams.y, 0.0f, 1.0f);
        float yCT = clamp(float(sourceY.sample(s, pos + float2(0.0f, -invSrcUV.y)).r) * chromaParams.y, 0.0f, 1.0f);
        float yCB = clamp(float(sourceY.sample(s, pos + float2(0.0f,  invSrcUV.y)).r) * chromaParams.y, 0.0f, 1.0f);

        float meanY = 0.2f * (yC + yCL + yCR + yCT + yCB);
        float2 meanC = 0.2f * (cC + cL + cR + cT + cB);
        float dYC = yC - meanY, dYL = yCL - meanY, dYR = yCR - meanY, dYT = yCT - meanY, dYB = yCB - meanY;
        float varY = dYC * dYC + dYL * dYL + dYR * dYR + dYT * dYT + dYB * dYB;
        float2 covYC = dYC * (cC - meanC) + dYL * (cL - meanC) + dYR * (cR - meanC) + dYT * (cT - meanC) + dYB * (cB - meanC);

        float2 beta = (varY > 1e-4f) ? clamp(covYC / (varY + 2e-3f), float2(-1.15f), float2(1.15f)) : float2(0.0f);
        float yHR = 0.25f * (float(y00) + float(y01) + float(y10) + float(y11));
        float2 cPred = cC + beta * (yHR - yC);
        float2 minC = min(cC, min(min(cL, cR), min(cT, cB)));
        float2 maxC = max(cC, max(max(cL, cR), max(cT, cB)));
        chroma = clamp(cPred, minC, maxC);
    }
    uv.write(float4(fsrEncodeOut(chroma.x, is10Bit), fsrEncodeOut(chroma.y, is10Bit), 0.0f, 1.0f), gid);
}
