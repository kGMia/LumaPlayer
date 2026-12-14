// SPDX-License-Identifier: GPL-3.0-or-later
#include <metal_stdlib>
using namespace metal;

// Normalizes bit depth (8-bit NV12 or MSB-aligned 10-bit P010), range (full or limited),
// chroma siting (left or center), and optionally YCbCr matrix (BT.601 -> BT.709) into
// 8-bit limited-range centered BT.709-matrix NV12. Color primaries and transfer are unchanged.
// A left chroma sample is half a luma pixel left of a centered sample: centered output
// therefore samples source UV one quarter UV texel right.
static inline float decodeY(float raw, bool fullRange, bool tenBit) {
    if (tenBit) {
        float code10 = raw * (65535.0f / 64.0f);
        return fullRange ? (code10 / 1023.0f) : ((code10 - 64.0f) / 876.0f);
    }
    return fullRange ? raw : ((raw * 255.0f - 16.0f) / 219.0f);
}

static inline float2 decodeUV(float2 raw, bool fullRange, bool tenBit) {
    if (tenBit) {
        float2 code10 = raw * (65535.0f / 64.0f);
        return fullRange ? ((code10 - 512.0f) / 1023.0f) : ((code10 - 512.0f) / 896.0f);
    }
    return fullRange ? ((raw * 255.0f - 128.0f) / 255.0f) : ((raw * 255.0f - 128.0f) / 224.0f);
}

kernel void normalizeNV12(texture2d<float, access::read> y [[texture(0)]],
                          texture2d<float, access::sample> uv [[texture(1)]],
                          texture2d<float, access::write> outY [[texture(2)]],
                          texture2d<float, access::write> outUV [[texture(3)]],
                          constant uint4 &options [[buffer(0)]],
                          uint2 p [[thread_position_in_grid]]) {
    if (p.x >= outY.get_width() || p.y >= outY.get_height()) return;
    bool fullRange = options.x != 0;
    bool leftChroma = options.y != 0;
    bool tenBit = options.z != 0;
    bool bt601 = options.w != 0;
    constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);

    float luma = y.read(p).r;
    if (bt601) {
        float2 uvAt = (float2(p) + 0.5f) / float2(outY.get_width(), outY.get_height());
        if (leftChroma) uvAt.x += 0.25f / float(uv.get_width());
        float yNorm = decodeY(luma, fullRange, tenBit);
        float2 cbcr = decodeUV(uv.sample(linearClamp, uvAt).rg, fullRange, tenBit);
        float y709 = clamp(yNorm - 0.11818787f * cbcr.x - 0.21268507f * cbcr.y, 0.0f, 1.0f);
        luma = (16.0f + y709 * 219.0f) / 255.0f;
    } else if (tenBit) {
        if (fullRange) {
            float code10 = luma * (65535.0f / 64.0f);
            luma = (16.0f + (code10 / 1023.0f) * 219.0f) / 255.0f;
        } else {
            // 10-bit video range [64..940] << 6 in R16Unorm maps to [16..235]/255 via 257/256.
            luma = luma * (257.0f / 256.0f);
        }
    } else if (fullRange) {
        luma = (16.0f + luma * 219.0f) / 255.0f;
    }
    outY.write(float4(clamp(luma, 0.0f, 1.0f), 0, 0, 1), p);

    if (p.x < outUV.get_width() && p.y < outUV.get_height()) {
        float2 offset = float2(leftChroma ? 0.25f : 0.0f, 0);
        float2 at = (float2(p) + 0.5f + offset) / float2(uv.get_width(), uv.get_height());
        float2 chroma = uv.sample(linearClamp, at).rg;
        if (bt601) {
            float2 cbcr = decodeUV(chroma, fullRange, tenBit);
            float cb709 = clamp(1.01863972f * cbcr.x + 0.11461795f * cbcr.y, -0.5f, 0.5f);
            float cr709 = clamp(0.07504945f * cbcr.x + 1.02532707f * cbcr.y, -0.5f, 0.5f);
            chroma = (128.0f + float2(cb709, cr709) * 224.0f) / 255.0f;
        } else if (tenBit) {
            if (fullRange) {
                float2 code10 = chroma * (65535.0f / 64.0f);
                chroma = (128.0f + (code10 - 512.0f) * (224.0f / 1023.0f)) / 255.0f;
            } else {
                chroma = chroma * (257.0f / 256.0f);
            }
        } else if (fullRange) {
            chroma = (128.0f + (chroma * 255.0f - 128.0f) * (224.0f / 255.0f)) / 255.0f;
        }
        outUV.write(float4(clamp(chroma, 0.0f, 1.0f), 0, 1), p);
    }
}

// Extracts a 512-byte interior block-grid signature directly from IOSurface-backed Metal textures
// (NV12 R8Unorm+RG8Unorm, P010 R16Unorm+RG16Unorm, or BGRA8Unorm) without CPU lock:
//   [0..383]   : 6x4 blocks x 4x4 sub-cells of 2x2 locally pooled luma (anti-aliased against grain)
//   [384..407] : 24-block mean Cb (0..255, neutral 128)
//   [408..431] : 24-block mean Cr (0..255, neutral 128)
//   [432]      : 1 (chroma-valid marker)
//   [433..511] : 0 (reserved)
kernel void extractLumaSignature(texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::read> srcUV [[texture(1)]],
                                 device uchar *outSig [[buffer(0)]],
                                 constant uint &isBGRA [[buffer(1)]],
                                 uint tid [[thread_position_in_grid]]) {
    if (tid >= 512u) return;
    if (tid == 432u) { outSig[432] = 1; return; }
    if (tid > 432u) { outSig[tid] = 0; return; }
    uint w = src.get_width();
    uint h = src.get_height();
    if (w == 0u || h == 0u) { outSig[tid] = (tid >= 384u) ? 128 : 0; return; }
    uint x0 = w / 8u, x1 = w - x0;
    uint y0 = h / 7u, y1 = h - y0;
    if (x1 < x0 + 24u || y1 < y0 + 16u) { x0 = 0u; x1 = w; y0 = 0u; y1 = h; }
    uint cellW = max(4u, (x1 - x0) / 6u);
    uint cellH = max(4u, (y1 - y0) / 4u);

    if (tid < 384u) {
        uint blk = tid >> 4u;
        uint sub = tid & 15u;
        uint gy = blk / 6u;
        uint gx = blk % 6u;
        uint sy = sub >> 2u;
        uint sx = sub & 3u;
        uint subX0 = x0 + gx * cellW + (sx * cellW) / 4u;
        uint subY0 = y0 + gy * cellH + (sy * cellH) / 4u;
        uint stepX = max(1u, cellW / 8u);
        uint stepY = max(1u, cellH / 8u);
        float sum = 0.0f;
        for (uint iy = 0u; iy < 2u; iy++) {
            uint y = min(h - 1u, subY0 + iy * stepY);
            for (uint ix = 0u; ix < 2u; ix++) {
                uint x = min(w - 1u, subX0 + ix * stepX);
                float4 px = src.read(uint2(x, y));
                if (isBGRA != 0u) {
                    float r = clamp(px.r, 0.0f, 1.0f) * 255.0f;
                    float g = clamp(px.g, 0.0f, 1.0f) * 255.0f;
                    float b = clamp(px.b, 0.0f, 1.0f) * 255.0f;
                    sum += (77.0f * r + 150.0f * g + 29.0f * b) * (1.0f / 256.0f);
                } else {
                    sum += clamp(px.r, 0.0f, 1.0f) * 255.0f;
                }
            }
        }
        outSig[tid] = uchar(clamp(sum * 0.25f + 0.5f, 0.0f, 255.0f));
        return;
    }

    // tid in [384..431]: 24-block Cb ([384..407]) and Cr ([408..431]) mean over 4x4 block samples.
    bool isCr = (tid >= 408u);
    uint blk = isCr ? (tid - 408u) : (tid - 384u);
    uint gy = blk / 6u;
    uint gx = blk % 6u;
    uint bx0 = x0 + gx * cellW;
    uint by0 = y0 + gy * cellH;
    uint uw = srcUV.get_width();
    uint uh = srcUV.get_height();
    float csum = 0.0f;
    for (uint sy = 0u; sy < 4u; sy++) {
        uint y = min(h - 1u, by0 + (sy * cellH) / 4u);
        for (uint sx = 0u; sx < 4u; sx++) {
            uint x = min(w - 1u, bx0 + (sx * cellW) / 4u);
            if (isBGRA != 0u) {
                float4 px = src.read(uint2(x, y));
                float r = clamp(px.r, 0.0f, 1.0f);
                float g = clamp(px.g, 0.0f, 1.0f);
                float b = clamp(px.b, 0.0f, 1.0f);
                float c = isCr
                    ? (128.0f + ( 0.500000f * r - 0.454153f * g - 0.045847f * b) * 224.0f)
                    : (128.0f + (-0.114572f * r - 0.385428f * g + 0.500000f * b) * 224.0f);
                csum += clamp(c, 0.0f, 255.0f);
            } else if (uw > 0u && uh > 0u) {
                uint ux = min(uw - 1u, x >> 1u);
                uint uy = min(uh - 1u, y >> 1u);
                float2 uv = srcUV.read(uint2(ux, uy)).rg;
                csum += clamp((isCr ? uv.y : uv.x) * 255.0f, 0.0f, 255.0f);
            } else {
                csum += 128.0f;
            }
        }
    }
    outSig[tid] = uchar(clamp(csum * (1.0f / 16.0f) + 0.5f, 0.0f, 255.0f));
}

