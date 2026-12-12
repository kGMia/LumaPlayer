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
kernel void fsrWriteNV12(device const half4 *subpixel [[buffer(0)]],
                         texture2d<half,access::sample> sourceUV [[texture(0)]],
                         texture2d<half,access::write> y [[texture(1)]],
                         texture2d<half,access::write> uv [[texture(2)]],
                         texture2d<half,access::sample> origY [[texture(3)]],
                         texture2d<half,access::sample> origUV [[texture(4)]],
                         constant float4 &chromaParams [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    uint uvW = uv.get_width();
    uint uvH = uv.get_height();
    if (gid.x >= uvW || gid.y >= uvH) return;
    constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::linear);
    uint2 base = gid << 1;
    float invW = 1.0f / float(y.get_width());
    float invH = 1.0f / float(y.get_height());
    half4 sp = subpixel[gid.y * uvW + gid.x];
    float splitRatio = chromaParams.z;
    half y00 = half(clamp(float(sp[0]), 0.0f, 1.0f));
    half y01 = half(clamp(float(sp[1]), 0.0f, 1.0f));
    half y10 = half(clamp(float(sp[2]), 0.0f, 1.0f));
    half y11 = half(clamp(float(sp[3]), 0.0f, 1.0f));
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
    y.write(half4(y00, 0, 0, 1), uint2(base.x,     base.y));
    y.write(half4(y01, 0, 0, 1), uint2(base.x,     base.y + 1));
    y.write(half4(y10, 0, 0, 1), uint2(base.x + 1, base.y));
    y.write(half4(y11, 0, 0, 1), uint2(base.x + 1, base.y + 1));
    float2 pos = (float2(gid) + 0.5f) / float2(uvW, uvH);
    bool useOrigUV = (splitRatio > 0.0f && pos.x < splitRatio);
    float2 chroma;
    if (useOrigUV) {
        float2 opos = pos;
        opos.x += chromaParams.w / float(origUV.get_width());
        chroma = clamp(float2(origUV.sample(s, opos).rg) * chromaParams.y, 0.0f, 1.0f);
    } else {
        pos.x += chromaParams.x / float(sourceUV.get_width());
        chroma = clamp(float2(sourceUV.sample(s, pos).rg) * chromaParams.y, 0.0f, 1.0f);
    }
    uv.write(half4(half2(chroma), 0, 1), gid);
}
