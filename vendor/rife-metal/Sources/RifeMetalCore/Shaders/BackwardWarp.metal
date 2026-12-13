#include <metal_stdlib>
using namespace metal;

// 复现 half 加法的中点远离零舍入，避免跨后端的中点舍入差异。
inline half rifeAddHalf(half a, half b, uint tiesAway) {
    float sum = float(a) + float(b);
    if (tiesAway == 0) return half(sum);
    uint bits = as_type<uint>(sum);
    ushort sign = ushort((bits >> 16) & 0x8000u);
    uint mantissa = bits & 0x7fffffu;
    int exponent = int((bits >> 23) & 0xffu) - 127 + 15;
    ushort result;
    if (exponent >= 31) {
        result = ushort(sign | 0x7c00u | (((bits & 0x7f800000u) == 0x7f800000u && mantissa != 0) ? 0x200u : 0u));
    } else if (exponent <= 0) {
        if (exponent < -10) result = sign;
        else {
            uint shift = uint(14 - exponent);
            result = ushort(sign | ushort(((mantissa | 0x800000u) + (1u << (shift - 1))) >> shift));
        }
    } else {
        result = ushort(sign | ushort((uint(exponent) << 10) + ((mantissa + 0x1000u) >> 13)));
    }
    return as_type<half>(result);
}

kernel void rifeAccumulateFlowMaskRNA(
    device const half4* previousFlow [[buffer(0)]],
    device const half4* deltaFlow [[buffer(1)]],
    device half4* outputFlow [[buffer(2)]],
    device const half* previousMask [[buffer(3)]],
    device const half* deltaMask [[buffer(4)]],
    device half* outputMask [[buffer(5)]],
    constant uint2& dimensions [[buffer(6)]],
    constant uint2& rounding [[buffer(7)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dimensions.x || gid.y >= dimensions.y) return;
    uint index = gid.y * dimensions.x + gid.x;
    half4 a = previousFlow[index], b = deltaFlow[index];
    outputFlow[index] = half4(rifeAddHalf(a.x,b.x,rounding.x), rifeAddHalf(a.y,b.y,rounding.x),
                             rifeAddHalf(a.z,b.z,rounding.x), rifeAddHalf(a.w,b.w,rounding.x));
    // mode 2: official v4.26 / v4.25-lite replace stage masks; only flow accumulates.
    outputMask[index] = rounding.y == 2 ? deltaMask[index]
        : rifeAddHalf(previousMask[index], deltaMask[index], rounding.y);
}

/// Backward warp: output[x, y] = source(x + flow.x, y + flow.y) with bilinear filtering.
/// Flow is in pixel units. Boundary is clamp-to-edge (matches PyTorch grid_sample padding_mode='border').
///
/// Source and output are RGBA half-precision textures; flow is RG half-precision (only .rg used).
/// All four output lanes pass through unchanged, so this kernel handles two cases interchangeably:
///   - 3-channel image warps: caller passes RGBA texture with alpha as junk; alpha lane is ignored downstream.
///   - 4-channel feature warps (v4.26 encoder features): caller passes RGBA texture with all 4 lanes meaningful.
/// No kernel-side change is needed to switch between cases — only the texture's data semantics differ at runtime.
kernel void rifeBackwardWarp(
    texture2d<half, access::sample> source [[texture(0)]],
    texture2d<half, access::sample> flow   [[texture(1)]],
    texture2d<half, access::write>  output [[texture(2)]],
    uint2 gid                              [[thread_position_in_grid]]
) {
    const uint W = output.get_width();
    const uint H = output.get_height();
    if (gid.x >= W || gid.y >= H) return;

    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);

    // flow.read returns half4; we only use rg.
    half4 fRead = flow.read(gid);
    float2 d = float2(fRead.rg);

    // Pixel-center convention: integer pixel (x, y) is sampled at coordinate (x + 0.5, y + 0.5).
    float2 srcCoord = float2(gid) + float2(0.5, 0.5) + d;

    half4 c = source.sample(s, srcCoord);
    output.write(c, gid);
}

/// Same as rifeBackwardWarp but writes to a packed RGB MTLBuffer (NHWC, drops alpha)
/// instead of an RGBA texture. Used for the FINAL full-res warps so we can feed
/// rifeBlendAndPack directly without an intermediate RGBA→RGB pack kernel.
///
/// Saves one full-res RGBA read + RGB write (~32 MB bandwidth at 4K) per warp call.
kernel void rifeBackwardWarpToBuffer(
    texture2d<half, access::sample> source [[texture(0)]],
    texture2d<half, access::sample> flow   [[texture(1)]],
    device half *output                    [[buffer(0)]],
    constant uint2 &outDim                 [[buffer(1)]],
    uint2 gid                              [[thread_position_in_grid]]
) {
    if (gid.x >= outDim.x || gid.y >= outDim.y) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    half4 fRead = flow.read(gid);
    float2 d = float2(fRead.rg);
    float2 srcCoord = float2(gid) + float2(0.5, 0.5) + d;
    half4 c = source.sample(s, srcCoord);
    uint base = (gid.y * outDim.x + gid.x) * 3;
    output[base + 0] = c.r;
    output[base + 1] = c.g;
    output[base + 2] = c.b;
}

/// BGRA8 texture → packed fp16 RGB buffer (NHWC, drops alpha, divides by 255).
kernel void rifeBGRAToRGB(
    texture2d<half, access::read> input  [[texture(0)]],
    device half *output                  [[buffer(0)]],
    uint2 gid                            [[thread_position_in_grid]]
) {
    uint W = input.get_width(), H = input.get_height();
    if (gid.x >= W || gid.y >= H) return;
    half4 c = input.read(gid);
    uint outIdx = (gid.y * W + gid.x) * 3;
    output[outIdx + 0] = c.r;
    output[outIdx + 1] = c.g;
    output[outIdx + 2] = c.b;
}

/// Fused BGRA8 texture → packed fp16 RGB buffer at internal (downsampled) resolution.
///
/// Replaces the two-pass (bgraToRGB → MPSGraph bilinear downsample) path used by the
/// balanced tier so 4K input traverses memory once instead of twice. The hardware linear
/// sampler matches MPSGraph's bilinear resize (centerResult: true, alignCorners: false)
/// up to fp16 rounding — empirically PSNR drift is < 0.1 dB.
///
/// gid spans the *output* (downsampled) grid. invScale = 1.0 / internalScale (e.g. 2.0
/// for balanced). Output buffer layout: [1, outH, outW, 3] NHWC fp16.
kernel void rifeBGRADownsampleToRGB(
    texture2d<half, access::sample> input  [[texture(0)]],
    device half *output                    [[buffer(0)]],
    constant float &invScale               [[buffer(1)]],
    constant uint2 &outDim                 [[buffer(2)]],
    uint2 gid                              [[thread_position_in_grid]]
) {
    if (gid.x >= outDim.x || gid.y >= outDim.y) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    // Sample at the centre of the corresponding source region. For invScale=2, output
    // pixel (gx, gy) maps to source coord (gx*2 + 1, gy*2 + 1) — the boundary between
    // the two source pixels — and the linear filter averages them.
    float2 srcCoord = (float2(gid) + float2(0.5)) * invScale;
    half4 c = input.sample(s, srcCoord);
    uint outIdx = (gid.y * outDim.x + gid.x) * 3;
    output[outIdx + 0] = c.r;
    output[outIdx + 1] = c.g;
    output[outIdx + 2] = c.b;
}

/// Packed fp16 RGB buffer (NHWC) → BGRA8 texture (alpha=1).
kernel void rifeRGBToBGRA(
    device const half *input              [[buffer(0)]],
    texture2d<half, access::write> output [[texture(0)]],
    uint2 gid                             [[thread_position_in_grid]]
) {
    uint W = output.get_width(), H = output.get_height();
    if (gid.x >= W || gid.y >= H) return;
    uint inIdx = (gid.y * W + gid.x) * 3;
    half4 c;
    c.r = input[inIdx + 0];
    c.g = input[inIdx + 1];
    c.b = input[inIdx + 2];
    c.a = 1.0h;
    output.write(c, gid);
}

/// Fused final blend + RGB→BGRA pack.
///
/// out = w0 * sigmoid(mask) + w1 * (1 - sigmoid(mask))   then write as BGRA8 (alpha=1).
///
/// Replaces the legacy (MPSGraph blend executable + rifeRGBToBGRA) pair with a single
/// full-res pass. Math is identical (sigmoid + linear blend). At 4K this saves one full-res
/// RGB read/write (~24 MB bandwidth) and one MPSGraph encode.
kernel void rifeBlendAndPack(
    device const half *warped0  [[buffer(0)]],
    device const half *warped1  [[buffer(1)]],
    device const half *mask     [[buffer(2)]],   // pre-sigmoid logits
    texture2d<half, access::write> output [[texture(0)]],
    uint2 gid                   [[thread_position_in_grid]]
) {
    uint W = output.get_width(), H = output.get_height();
    if (gid.x >= W || gid.y >= H) return;

    uint flatIdx = gid.y * W + gid.x;
    uint rgbBase = flatIdx * 3;

    half3 w0 = half3(warped0[rgbBase + 0], warped0[rgbBase + 1], warped0[rgbBase + 2]);
    half3 w1 = half3(warped1[rgbBase + 0], warped1[rgbBase + 1], warped1[rgbBase + 2]);

    half m = mask[flatIdx];
    // Subtitle/logo band anti-ghosting: sharpen occlusion mask when warped frames
    // diverge strongly on high-contrast strokes in bottom 22% / top 14% margins.
    float normY = float(gid.y) / max(1.0f, float(H));
    if (normY >= 0.78f || normY <= 0.14f) {
        float diff = abs(float(w0.r) - float(w1.r)) + abs(float(w0.g) - float(w1.g)) + abs(float(w0.b) - float(w1.b));
        float hiLuma = max(max(float(w0.g), float(w1.g)), 0.0f);
        if (diff > 0.75f && hiLuma > 0.65f) {
            m = clamp(m * 3.0h, -8.0h, 8.0h);
        }
    }
    // sigmoid(x) = 1 / (1 + exp(-x))
    half mSig = 1.0h / (1.0h + exp(-m));

    half3 blended = w0 * mSig + w1 * (1.0h - mSig);

    output.write(half4(blended.r, blended.g, blended.b, 1.0h), gid);
}

/// Same as rifeBlendAndPack but bilinear-samples the mask from an internal-res buffer
/// instead of reading at the output (full-res) grid. Used for balanced tier so we can
/// skip the upsampleMaskExecutable MPSGraph encode entirely. The bilinear math matches
/// MPSGraph.resize(centerResult: true, alignCorners: false).
kernel void rifeBlendUpsampleMaskAndPack(
    device const half *warped0       [[buffer(0)]],
    device const half *warped1       [[buffer(1)]],
    device const half *maskInternal  [[buffer(2)]],   // pre-sigmoid logits, [1, iH, iW, 1]
    constant uint2 &internalDim      [[buffer(3)]],   // (iW, iH)
    texture2d<half, access::write> output [[texture(0)]],
    uint2 gid                        [[thread_position_in_grid]]
) {
    uint W = output.get_width(), H = output.get_height();
    if (gid.x >= W || gid.y >= H) return;

    uint flatIdx = gid.y * W + gid.x;
    uint rgbBase = flatIdx * 3;

    half3 w0 = half3(warped0[rgbBase + 0], warped0[rgbBase + 1], warped0[rgbBase + 2]);
    half3 w1 = half3(warped1[rgbBase + 0], warped1[rgbBase + 1], warped1[rgbBase + 2]);

    int iW = int(internalDim.x);
    int iH = int(internalDim.y);
    float u = (float(gid.x) + 0.5) * float(iW) / float(W) - 0.5;
    float v = (float(gid.y) + 0.5) * float(iH) / float(H) - 0.5;
    int u0 = int(floor(u));
    int v0 = int(floor(v));
    float du = u - float(u0);
    float dv = v - float(v0);
    int u1 = min(u0 + 1, iW - 1);
    int v1 = min(v0 + 1, iH - 1);
    u0 = max(u0, 0);
    v0 = max(v0, 0);

    float m00 = float(maskInternal[v0 * iW + u0]);
    float m01 = float(maskInternal[v0 * iW + u1]);
    float m10 = float(maskInternal[v1 * iW + u0]);
    float m11 = float(maskInternal[v1 * iW + u1]);
    float m = mix(mix(m00, m01, du), mix(m10, m11, du), dv);

    float normY = float(gid.y) / max(1.0f, float(H));
    if (normY >= 0.78f || normY <= 0.14f) {
        float diff = abs(float(w0.r) - float(w1.r)) + abs(float(w0.g) - float(w1.g)) + abs(float(w0.b) - float(w1.b));
        float hiLuma = max(max(float(w0.g), float(w1.g)), 0.0f);
        if (diff > 0.75f && hiLuma > 0.65f) {
            m = clamp(m * 3.0f, -8.0f, 8.0f);
        }
    }
    half mh = half(m);
    half mSig = 1.0h / (1.0h + exp(-mh));

    half3 blended = w0 * mSig + w1 * (1.0h - mSig);
    output.write(half4(blended.r, blended.g, blended.b, 1.0h), gid);
}

// 裁剪只限制输出区域，张量索引和 mask 重采样仍使用 padded 网格。
kernel void rifeBlendUpsampleMaskAndPackCropped(
    device const half *warped0       [[buffer(0)]],
    device const half *warped1       [[buffer(1)]],
    device const half *maskInternal  [[buffer(2)]],   // pre-sigmoid logits, [1, iH, iW, 1]
    constant uint2 &internalDim      [[buffer(3)]],   // (iW, iH)
    constant uint2 &sourceDim [[buffer(4)]],
    texture2d<half, access::write> output [[texture(0)]],
    uint2 gid                        [[thread_position_in_grid]]
) {
    uint W = sourceDim.x, H = sourceDim.y;
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;

    uint flatIdx = gid.y * W + gid.x;
    uint rgbBase = flatIdx * 3;

    half3 w0 = half3(warped0[rgbBase + 0], warped0[rgbBase + 1], warped0[rgbBase + 2]);
    half3 w1 = half3(warped1[rgbBase + 0], warped1[rgbBase + 1], warped1[rgbBase + 2]);

    int iW = int(internalDim.x);
    int iH = int(internalDim.y);
    float u = (float(gid.x) + 0.5) * float(iW) / float(W) - 0.5;
    float v = (float(gid.y) + 0.5) * float(iH) / float(H) - 0.5;
    int u0 = int(floor(u));
    int v0 = int(floor(v));
    float du = u - float(u0);
    float dv = v - float(v0);
    int u1 = min(u0 + 1, iW - 1);
    int v1 = min(v0 + 1, iH - 1);
    u0 = max(u0, 0);
    v0 = max(v0, 0);

    float m00 = float(maskInternal[v0 * iW + u0]);
    float m01 = float(maskInternal[v0 * iW + u1]);
    float m10 = float(maskInternal[v1 * iW + u0]);
    float m11 = float(maskInternal[v1 * iW + u1]);
    float m = mix(mix(m00, m01, du), mix(m10, m11, du), dv);

    float normY = float(gid.y) / max(1.0f, float(output.get_height()));
    if (normY >= 0.78f || normY <= 0.14f) {
        float diff = abs(float(w0.r) - float(w1.r)) + abs(float(w0.g) - float(w1.g)) + abs(float(w0.b) - float(w1.b));
        float hiLuma = max(max(float(w0.g), float(w1.g)), 0.0f);
        if (diff > 0.75f && hiLuma > 0.65f) {
            m = clamp(m * 3.0f, -8.0f, 8.0f);
        }
    }
    half mh = half(m);
    half mSig = 1.0h / (1.0h + exp(-mh));

    half3 blended = w0 * mSig + w1 * (1.0h - mSig);
    output.write(half4(blended.r, blended.g, blended.b, 1.0h), gid);
}

/// Splits a 4-channel fp16 NHWC flow buffer into two RG fp16 textures.
/// Input: device const half *flow (W*H*4 elements, NHWC interleaved).
/// Outputs: rg16Float textures, [0:2] for flow0, [2:4] for flow1.
kernel void rifeFlowSplit(
    device const half *flow                  [[buffer(0)]],
    texture2d<half, access::write> flow0     [[texture(0)]],
    texture2d<half, access::write> flow1     [[texture(1)]],
    uint2 gid                                [[thread_position_in_grid]]
) {
    uint W = flow0.get_width(), H = flow0.get_height();
    if (gid.x >= W || gid.y >= H) return;
    uint base = (gid.y * W + gid.x) * 4;
    flow0.write(half4(flow[base + 0], flow[base + 1], 0, 0), gid);
    flow1.write(half4(flow[base + 2], flow[base + 3], 0, 0), gid);
}

/// Fused bilinear upsample + flow split for the FINAL flow tensor (balanced tier only).
///
/// Reads the internal-resolution flow buffer [1, iH, iW, 4], bilinear-resamples it onto
/// the full-resolution grid, multiplies displacement values by `valueScale` (1/internalScale
/// so flow tracks the new resolution), and writes channels [0:2] / [2:4] to two RG fp16
/// textures. This replaces the (upsampleFlowExecutable + rifeFlowSplit) pair — saves one
/// MPSGraph encoder switch and one full-res buffer round-trip.
///
/// Bilinear math matches MPSGraph.resize(centerResult: true, alignCorners: false): output
/// pixel (gx, gy) maps to source coord (gx + 0.5)*iW/W - 0.5 etc. Boundary handling clamps
/// to [0, dim-1] (matches MPSGraph default). Drift vs the MPSGraph executable is fp16
/// rounding only — empirically PSNR delta is < 0.05 dB.
kernel void rifeFlowUpsampleSplit(
    device const half *flowInternal               [[buffer(0)]],
    constant uint2 &internalDim                   [[buffer(1)]],
    constant float &valueScale                    [[buffer(2)]],
    texture2d<half, access::write> flow0Full      [[texture(0)]],
    texture2d<half, access::write> flow1Full      [[texture(1)]],
    uint2 gid                                     [[thread_position_in_grid]]
) {
    uint W = flow0Full.get_width(), H = flow0Full.get_height();
    if (gid.x >= W || gid.y >= H) return;

    int iW = int(internalDim.x);
    int iH = int(internalDim.y);

    // Map output pixel center to source space, then subtract 0.5 to get source pixel index.
    // (Matches MPSGraph centerResult:true, alignCorners:false.)
    float u = (float(gid.x) + 0.5) * float(iW) / float(W) - 0.5;
    float v = (float(gid.y) + 0.5) * float(iH) / float(H) - 0.5;

    int u0 = int(floor(u));
    int v0 = int(floor(v));
    float du = u - float(u0);
    float dv = v - float(v0);
    int u1 = min(u0 + 1, iW - 1);
    int v1 = min(v0 + 1, iH - 1);
    u0 = max(u0, 0);
    v0 = max(v0, 0);

    uint base00 = uint(v0 * iW + u0) * 4u;
    uint base01 = uint(v0 * iW + u1) * 4u;
    uint base10 = uint(v1 * iW + u0) * 4u;
    uint base11 = uint(v1 * iW + u1) * 4u;
    float4 v00 = float4(float(flowInternal[base00 + 0]), float(flowInternal[base00 + 1]),
                        float(flowInternal[base00 + 2]), float(flowInternal[base00 + 3]));
    float4 v01 = float4(float(flowInternal[base01 + 0]), float(flowInternal[base01 + 1]),
                        float(flowInternal[base01 + 2]), float(flowInternal[base01 + 3]));
    float4 v10 = float4(float(flowInternal[base10 + 0]), float(flowInternal[base10 + 1]),
                        float(flowInternal[base10 + 2]), float(flowInternal[base10 + 3]));
    float4 v11 = float4(float(flowInternal[base11 + 0]), float(flowInternal[base11 + 1]),
                        float(flowInternal[base11 + 2]), float(flowInternal[base11 + 3]));
    float4 t = mix(mix(v00, v01, du), mix(v10, v11, du), dv);
    t *= valueScale;

    half4 th = half4(t);
    flow0Full.write(half4(th.x, th.y, 0, 0), gid);
    flow1Full.write(half4(th.z, th.w, 0, 0), gid);
}

/// Expands a packed fp16 RGB buffer (NHWC) → RGBA16Float texture (alpha=1).
/// Used to make warp-source textures from MPSGraph-side RGB tensors without a CPU round-trip.
kernel void rifeRGBBufToRGBATex(
    device const half *input              [[buffer(0)]],
    texture2d<half, access::write> output [[texture(0)]],
    uint2 gid                             [[thread_position_in_grid]]
) {
    uint W = output.get_width(), H = output.get_height();
    if (gid.x >= W || gid.y >= H) return;
    uint inIdx = (gid.y * W + gid.x) * 3;
    half4 c;
    c.r = input[inIdx + 0];
    c.g = input[inIdx + 1];
    c.b = input[inIdx + 2];
    c.a = 1.0h;
    output.write(c, gid);
}

/// Expands a packed fp16 4-channel buffer (NHWC) → RGBA16Float texture.
/// Used to make warp-source textures from v4.26 encoder feature buffers without a CPU round-trip.
/// Unlike rifeRGBBufToRGBATex, all four channels are meaningful — alpha is not forced to 1.
kernel void rife4ChBufToRGBATex(
    device const half *input              [[buffer(0)]],
    texture2d<half, access::write> output [[texture(0)]],
    uint2 gid                             [[thread_position_in_grid]]
) {
    uint W = output.get_width(), H = output.get_height();
    if (gid.x >= W || gid.y >= H) return;
    uint inIdx = (gid.y * W + gid.x) * 4;
    output.write(half4(input[inIdx], input[inIdx+1], input[inIdx+2], input[inIdx+3]), gid);
}

/// Packs an RGBA16Float texture into a fp16 4-channel MTLBuffer (NHWC), preserving all 4 channels.
/// Used to feed v4.26 warped feature textures back to MPSGraph as 4-ch tensors without a CPU round-trip.
kernel void rifeRGBATexTo4ChBuf(
    texture2d<half, access::read> input [[texture(0)]],
    device half *output                  [[buffer(0)]],
    uint2 gid                            [[thread_position_in_grid]]
) {
    uint W = input.get_width(), H = input.get_height();
    if (gid.x >= W || gid.y >= H) return;
    half4 c = input.read(gid);
    uint outIdx = (gid.y * W + gid.x) * 4;
    output[outIdx + 0] = c.r;
    output[outIdx + 1] = c.g;
    output[outIdx + 2] = c.b;
    output[outIdx + 3] = c.a;
}

/// Drops alpha from an RGBA16Float texture and packs into an fp16 RGB MTLBuffer (NHWC).
/// Used to feed warp results back to MPSGraph as RGB tensors without a CPU round-trip.
kernel void rifeRGBATexToRGBBuf(
    texture2d<half, access::read> input [[texture(0)]],
    device half *output                  [[buffer(0)]],
    uint2 gid                            [[thread_position_in_grid]]
) {
    uint W = input.get_width(), H = input.get_height();
    if (gid.x >= W || gid.y >= H) return;
    half4 c = input.read(gid);
    uint outIdx = (gid.y * W + gid.x) * 3;
    output[outIdx + 0] = c.r;
    output[outIdx + 1] = c.g;
    output[outIdx + 2] = c.b;
}

/// Fused intermediate-stage warp: reads [1, H, W, 4] fp16 accumulated flow buffer directly,
/// bilinearly warps src0/src1 (RGB) and f0/f1 (4-ch features), and writes directly into
/// packed fp16 output buffers (3-ch RGB for warped0/warped1, 4-ch for wf0/wf1).
/// Replaces 9 compute dispatches (flowSplit + 4× backwardWarp + 2× rgbaTexToRGBBuf + 2× rgbaTexTo4ChBuf)
/// and eliminates 6 intermediate texture round-trips per non-final IFNet stage.
kernel void rifeBackwardWarpStageDirect(
    texture2d<half, access::sample> src0 [[texture(0)]],
    texture2d<half, access::sample> src1 [[texture(1)]],
    texture2d<half, access::sample> f0   [[texture(2)]],
    texture2d<half, access::sample> f1   [[texture(3)]],
    device const half *accFlow           [[buffer(0)]],
    device half *warped0                 [[buffer(1)]],
    device half *warped1                 [[buffer(2)]],
    device half *wf0                     [[buffer(3)]],
    device half *wf1                     [[buffer(4)]],
    constant uint2 &dim                  [[buffer(5)]],
    uint2 gid                            [[thread_position_in_grid]]
) {
    if (gid.x >= dim.x || gid.y >= dim.y) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    uint pix = gid.y * dim.x + gid.x;
    uint fBase = pix * 4;
    float2 d0 = float2(float(accFlow[fBase + 0]), float(accFlow[fBase + 1]));
    float2 d1 = float2(float(accFlow[fBase + 2]), float(accFlow[fBase + 3]));
    float2 center = float2(gid) + float2(0.5, 0.5);
    float2 c0 = center + d0;
    float2 c1 = center + d1;

    half4 w0 = src0.sample(s, c0);
    half4 w1 = src1.sample(s, c1);
    uint rgbBase = pix * 3;
    warped0[rgbBase + 0] = w0.r;
    warped0[rgbBase + 1] = w0.g;
    warped0[rgbBase + 2] = w0.b;
    warped1[rgbBase + 0] = w1.r;
    warped1[rgbBase + 1] = w1.g;
    warped1[rgbBase + 2] = w1.b;

    half4 feat0 = f0.sample(s, c0);
    half4 feat1 = f1.sample(s, c1);
    wf0[fBase + 0] = feat0.r;
    wf0[fBase + 1] = feat0.g;
    wf0[fBase + 2] = feat0.b;
    wf0[fBase + 3] = feat0.a;
    wf1[fBase + 0] = feat1.r;
    wf1[fBase + 1] = feat1.g;
    wf1[fBase + 2] = feat1.b;
    wf1[fBase + 3] = feat1.a;
}

static inline float4 sampleFlowScaledBGRA(float2 pos,
                                          device const half *flow,
                                          uint2 fullDim,
                                          uint2 intDim,
                                          float valueScale) {
    float2 uv = (pos + 0.5f) * float2(intDim) / float2(fullDim) - 0.5f;
    int2 base = int2(floor(uv));
    float2 f = uv - float2(base);
    int2 hi = int2(intDim) - 1;
    int2 p00 = clamp(base, int2(0), hi);
    int2 p11 = clamp(base + 1, int2(0), hi);
    uint b00 = uint(p00.y * int(intDim.x) + p00.x) * 4u;
    uint b01 = uint(p00.y * int(intDim.x) + p11.x) * 4u;
    uint b10 = uint(p11.y * int(intDim.x) + p00.x) * 4u;
    uint b11 = uint(p11.y * int(intDim.x) + p11.x) * 4u;
    float4 v00 = float4(float(flow[b00]), float(flow[b00 + 1]), float(flow[b00 + 2]), float(flow[b00 + 3]));
    float4 v01 = float4(float(flow[b01]), float(flow[b01 + 1]), float(flow[b01 + 2]), float(flow[b01 + 3]));
    float4 v10 = float4(float(flow[b10]), float(flow[b10 + 1]), float(flow[b10 + 2]), float(flow[b10 + 3]));
    float4 v11 = float4(float(flow[b11]), float(flow[b11 + 1]), float(flow[b11 + 2]), float(flow[b11 + 3]));
    return mix(mix(v00, v01, f.x), mix(v10, v11, f.x), f.y) * valueScale;
}

/// Fused final full-res flow upsample + dual backward warp + mask upsample + BGRA8 pack.
/// Supports both full-res (intDim == fullDim) and internal-scale tiers, as well as cropped outputs.
kernel void rifeFinalWarpBlendToBGRA(
    texture2d<half, access::sample> src0  [[texture(0)]],
    texture2d<half, access::sample> src1  [[texture(1)]],
    texture2d<half, access::write> output [[texture(2)]],
    device const half *flow               [[buffer(0)]],
    device const half *mask               [[buffer(1)]],
    constant uint2 &fullDim               [[buffer(2)]],
    constant uint2 &intDim                [[buffer(3)]],
    constant float &valueScale            [[buffer(4)]],
    constant uint &splitX                 [[buffer(5)]],
    constant float2 &drbaParams           [[buffer(6)]],
    uint2 gid                             [[thread_position_in_grid]]
) {
    uint outW = output.get_width(), outH = output.get_height();
    if (gid.x >= outW || gid.y >= outH) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    if (splitX > 0u && gid.x < splitX) {
        constexpr sampler nearestSampler(coord::pixel, address::clamp_to_edge, filter::nearest);
        half3 orig = src0.sample(nearestSampler, float2(gid) + 0.5f).rgb;
        output.write(half4(orig.r, orig.g, orig.b, 1.0h), gid);
        return;
    }
    float2 d0, d1;
    float m;
    if (intDim.x == fullDim.x && intDim.y == fullDim.y) {
        uint pix = gid.y * fullDim.x + gid.x;
        uint fBase = pix * 4u;
        d0 = float2(float(flow[fBase + 0]), float(flow[fBase + 1]));
        d1 = float2(float(flow[fBase + 2]), float(flow[fBase + 3]));
        m = float(mask[pix]);
    } else {
        float2 uv = (float2(gid) + 0.5f) * float2(intDim) / float2(fullDim) - 0.5f;
        int2 base = int2(floor(uv));
        float2 f = uv - float2(base);
        int2 hi = int2(intDim) - 1;
        int2 p00 = clamp(base, int2(0), hi);
        int2 p11 = clamp(base + 1, int2(0), hi);
        uint i00 = uint(p00.y * int(intDim.x) + p00.x);
        uint i01 = uint(p00.y * int(intDim.x) + p11.x);
        uint i10 = uint(p11.y * int(intDim.x) + p00.x);
        uint i11 = uint(p11.y * int(intDim.x) + p11.x);
        uint b00 = i00 * 4u, b01 = i01 * 4u, b10 = i10 * 4u, b11 = i11 * 4u;
        float4 v00 = float4(float(flow[b00]), float(flow[b00 + 1]), float(flow[b00 + 2]), float(flow[b00 + 3]));
        float4 v01 = float4(float(flow[b01]), float(flow[b01 + 1]), float(flow[b01 + 2]), float(flow[b01 + 3]));
        float4 v10 = float4(float(flow[b10]), float(flow[b10 + 1]), float(flow[b10 + 2]), float(flow[b10 + 3]));
        float4 v11 = float4(float(flow[b11]), float(flow[b11 + 1]), float(flow[b11 + 2]), float(flow[b11 + 3]));
        float4 fl = mix(mix(v00, v01, f.x), mix(v10, v11, f.x), f.y) * valueScale;
        d0 = fl.xy;
        d1 = fl.zw;
        m = mix(mix(float(mask[i00]), float(mask[i01]), f.x),
                mix(float(mask[i10]), float(mask[i11]), f.x), f.y);
    }
    float2 center = float2(gid) + float2(0.5f, 0.5f);
    half3 w0 = src0.sample(s, center + d0).rgb;
    half3 w1 = src1.sample(s, center + d1).rgb;

    float normY = float(gid.y) / max(1.0f, float(outH));
    if (normY >= 0.78f || normY <= 0.14f) {
        float diff = abs(float(w0.r) - float(w1.r)) + abs(float(w0.g) - float(w1.g)) + abs(float(w0.b) - float(w1.b));
        float hiLuma = max(max(float(w0.g), float(w1.g)), 0.0f);
        if (diff > 0.75f && hiLuma > 0.65f) {
            m = clamp(m * 3.0f, -8.0f, 8.0f);
        }
    }
    half mSig = 1.0h / (1.0h + exp(-half(m)));
    float3 blended = clamp(float3(w0 * mSig + w1 * (1.0h - mSig)), 0.0f, 1.0f);
    if (drbaParams.y > 0.001f) {
        float t = drbaParams.x;
        float cadenceSceneScale = drbaParams.y;
        float flowMag = length(d0) + length(d1);
        float flowErr = length(d0 * (1.0f - t) + d1 * t) / (flowMag + 0.75f);
        float photoErr = length(float3(w0) - float3(w1));

        float2 vP = d1 - d0;
        float vMag = length(vP);
        float4 fl0 = sampleFlowScaledBGRA(float2(gid) + d0, flow, fullDim, intDim, valueScale);
        float4 fl1 = sampleFlowScaledBGRA(float2(gid) + d1, flow, fullDim, intDim, valueScale);
        float2 v0 = fl0.zw - fl0.xy;
        float2 v1 = fl1.zw - fl1.xy;
        float eFB0 = length(vP - v0);
        float eFB1 = length(vP - v1);

        float fbMinNorm = min(eFB0, eFB1) / (vMag + 1.0f);
        float fbMaxNorm = max(eFB0, eFB1) / (vMag + 1.0f);
        float flowConf = 1.0f - smoothstep(0.18f, 0.55f, fbMinNorm);
        float flowRisk = 1.0f - flowConf;
        float boundaryRisk = smoothstep(0.24f, 0.68f, fbMaxNorm);

        float fFactor = float(mSig);
        float maskConf = abs(fFactor - 0.5f) * 2.0f;
        bool fbDisagrees = ((eFB1 > eFB0 * 1.6f + 0.75f) && fFactor < 0.40f) ||
                           ((eFB0 > eFB1 * 1.6f + 0.75f) && fFactor > 0.60f);
        float occlConf = fbDisagrees ? (maskConf * 0.25f) : smoothstep(0.55f, 0.92f, maskConf);
        float occlRisk = 1.0f - occlConf;

        float nonLinear = clamp(smoothstep(0.15f, 0.48f, flowErr) * 0.55f +
                                smoothstep(0.13f, 0.40f, photoErr) * 0.65f +
                                flowRisk * 0.55f +
                                boundaryRisk * 0.28f, 0.0f, 1.0f);
        float motionGate = max(smoothstep(0.35f, 1.50f, flowMag), smoothstep(0.16f, 0.38f, photoErr));
        float occlScale = mix(0.28f, 1.0f, occlRisk);
        float snapWeight = clamp(nonLinear * cadenceSceneScale * motionGate * occlScale, 0.0f, 1.0f);
        if (snapWeight > 0.001f) {
            constexpr sampler nearestSampler(coord::pixel, address::clamp_to_edge, filter::nearest);
            bool useSrc0 = (t < 0.42f) ||
                           (abs(t - 0.5f) <= 0.08f && (eFB0 + 0.35f < eFB1 || (abs(eFB0 - eFB1) <= 0.35f && t < 0.5f)));
            half3 nearest = useSrc0 ? src0.sample(nearestSampler, center).rgb
                                    : src1.sample(nearestSampler, center).rgb;
            blended = mix(blended, clamp(float3(nearest), 0.0f, 1.0f), snapWeight);
        }
    }
    output.write(half4(half(blended.r), half(blended.g), half(blended.b), 1.0h), gid);
}

/// Phase 7: Reproject midpoint (tMid) bidirectional flow & occlusion mask to an arbitrary
/// target timestep tTarget for fast multi-timestep (4x / Anime Decimate) interpolation.
/// Exact for static regions and uniform translation; preserves strong occlusion commitments.
kernel void rifeReprojectFlowMask(
    device const half *midFlow    [[buffer(0)]],
    device const half *midMask    [[buffer(1)]],
    device half       *outFlow    [[buffer(2)]],
    device half       *outMask    [[buffer(3)]],
    constant uint2    &dim        [[buffer(4)]],
    constant float2   &tParams    [[buffer(5)]], // (tMid, tTarget)
    uint2 gid                     [[thread_position_in_grid]]
) {
    if (gid.x >= dim.x || gid.y >= dim.y) return;
    float tMid = clamp(tParams.x, 0.15f, 0.85f);
    float tTarget = clamp(tParams.y, 0.01f, 0.99f);

    uint pix = gid.y * dim.x + gid.x;
    uint fBase = pix * 4u;
    float2 d0Local = float2(float(midFlow[fBase + 0]), float(midFlow[fBase + 1]));
    float2 d1Local = float2(float(midFlow[fBase + 2]), float(midFlow[fBase + 3]));
    float2 vLocal = d1Local - d0Local;

    // One-step fixed-point lookup into midpoint coordinates.
    float2 pMid = float2(gid) + (tMid - tTarget) * vLocal;
    float4 flMid = sampleFlowScaledBGRA(pMid, midFlow, dim, dim, 1.0f);

    // Bilinear mask sample at pMid.
    int2 base = int2(floor(pMid));
    float2 frac = pMid - float2(base);
    int2 hi = int2(dim) - 1;
    int2 p00 = clamp(base, int2(0), hi);
    int2 p11 = clamp(base + 1, int2(0), hi);
    float m00 = float(midMask[uint(p00.y * int(dim.x) + p00.x)]);
    float m01 = float(midMask[uint(p00.y * int(dim.x) + p11.x)]);
    float m10 = float(midMask[uint(p11.y * int(dim.x) + p00.x)]);
    float m11 = float(midMask[uint(p11.y * int(dim.x) + p11.x)]);
    float mMid = mix(mix(m00, m01, frac.x), mix(m10, m11, frac.x), frac.y);

    float scale0 = tTarget / tMid;
    float scale1 = (1.0f - tTarget) / (1.0f - tMid);
    float2 d0Out = flMid.xy * scale0;
    float2 d1Out = flMid.zw * scale1;

    // Gentle temporal proximity bias on uncertain mask regions; preserve strong occlusions.
    float distBias = clamp(log((1.0f - tTarget) / tTarget) * 0.35f, -0.6f, 0.6f);
    float occlFade = clamp(1.0f - abs(mMid) / 3.0f, 0.0f, 1.0f);
    float mOut = mMid + distBias * occlFade;

    outFlow[fBase + 0] = half(d0Out.x);
    outFlow[fBase + 1] = half(d0Out.y);
    outFlow[fBase + 2] = half(d1Out.x);
    outFlow[fBase + 3] = half(d1Out.y);
    outMask[pix] = half(mOut);
}
