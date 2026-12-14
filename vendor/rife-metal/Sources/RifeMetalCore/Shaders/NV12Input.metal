#include <metal_stdlib>
using namespace metal;

// Fused 420v BT.709 -> packed FP16 NHWC RGB. Supports centered (uvXOffset=0) and left-sited (uvXOffset=0.25) 4:2:0.
// Replicate source edges for the padded inference grid; no CPU padding surface.
kernel void rifeNV12ToRGB(texture2d<float, access::sample> yPlane [[texture(0)]],
                          texture2d<float, access::sample> uvPlane [[texture(1)]],
                          device half *out [[buffer(0)]],
                          constant float &inverseScale [[buffer(1)]],
                          constant uint2 &size [[buffer(2)]],
                          constant float &uvXOffset [[buffer(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (any(gid >= size)) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    float2 pos = clamp((float2(gid) + 0.5f) * inverseScale,
                       float2(0.5f), float2(yPlane.get_width(), yPlane.get_height()) - 0.5f);
    float y = (yPlane.sample(s, pos).r * 255.0f - 16.0f) / 219.0f;
    float2 uv = (uvPlane.sample(s, float2(pos.x * 0.5f + uvXOffset, pos.y * 0.5f)).rg * 255.0f - 128.0f) / 224.0f;
    // Preserve full unclipped YCbCr-to-RGB gamut [-1.5, 2.5] on full-res warp sources (inverseScale <= 1.01)
    // so dark out-of-gamut chroma and BTB/WTW levels round-trip without lifting luma or shifting hue;
    // keep downsampled network-input tensors clamped to [0, 1].
    float lo = (inverseScale <= 1.01f) ? -1.5f : 0.0f;
    float hi = (inverseScale <= 1.01f) ?  2.5f : 1.0f;
    float3 rgb = clamp(float3(y + 1.5748f * uv.y,
                             y - 0.187324f * uv.x - 0.468124f * uv.y,
                             y + 1.8556f * uv.x), lo, hi);
    uint i = (gid.y * size.x + gid.x) * 3;
    out[i] = half(rgb.r); out[i+1] = half(rgb.g); out[i+2] = half(rgb.b);
}

// Fused 10-bit P010 (BT.2020 or BT.709 limited-range) -> packed FP16 NHWC RGB.
// Preserves full 10-bit HDR (PQ/HLG) and 10-bit SDR (BT.709 anime) precision with centered/left-sited phase alignment.
// uvParams.x = horizontal UV texel shift (0.0 center, 0.25 left), uvParams.y = matrix selector (1.0 BT.709, 0.0 BT.2020).
kernel void rifeP010ToRGB(texture2d<float, access::sample> yPlane [[texture(0)]],
                          texture2d<float, access::sample> uvPlane [[texture(1)]],
                          device half *out [[buffer(0)]],
                          constant float &inverseScale [[buffer(1)]],
                          constant uint2 &size [[buffer(2)]],
                          constant float2 &uvParams [[buffer(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (any(gid >= size)) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    float2 pos = clamp((float2(gid) + 0.5f) * inverseScale,
                       float2(0.5f), float2(yPlane.get_width(), yPlane.get_height()) - 0.5f);
    float y = (yPlane.sample(s, pos).r * 65535.0f - 4096.0f) / 56064.0f;
    float2 uv = (uvPlane.sample(s, float2(pos.x * 0.5f + uvParams.x, pos.y * 0.5f)).rg * 65535.0f - 32768.0f) / 57344.0f;
    float lo = (inverseScale <= 1.01f) ? -1.5f : 0.0f;
    float hi = (inverseScale <= 1.01f) ?  2.5f : 1.0f;
    float3 rgb;
    if (uvParams.y > 0.5f) {
        rgb = clamp(float3(y + 1.574800f * uv.y,
                           y - 0.187324f * uv.x - 0.468124f * uv.y,
                           y + 1.855600f * uv.x), lo, hi);
    } else {
        rgb = clamp(float3(y + 1.474600f * uv.y,
                           y - 0.164553f * uv.x - 0.571353f * uv.y,
                           y + 1.881400f * uv.x), lo, hi);
    }
    uint i = (gid.y * size.x + gid.x) * 3;
    out[i] = half(rgb.r); out[i+1] = half(rgb.g); out[i+2] = half(rgb.b);
}
