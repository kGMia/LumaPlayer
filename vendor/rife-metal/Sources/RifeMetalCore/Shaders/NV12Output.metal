#include <metal_stdlib>
using namespace metal;

// Fused mask interpolation, blend, crop and BT.709 video-range NV12 packing.
// FullDim is the padded tensor grid, never the cropped output dimensions.
static float3 blendedRGB(uint2 p, device const half *a, device const half *b,
                         device const half *mask, uint2 fullDim, uint2 maskDim) {
    float2 uv=(float2(p)+0.5f)*float2(maskDim)/float2(fullDim)-0.5f;
    int2 base=int2(floor(uv)); float2 f=fract(uv);
    int2 hi=int2(maskDim)-1;
    int2 p00=clamp(base,int2(0),hi),p11=clamp(base+1,int2(0),hi);
    float m=mix(mix(float(mask[p00.y*maskDim.x+p00.x]),float(mask[p00.y*maskDim.x+p11.x]),f.x),
                mix(float(mask[p11.y*maskDim.x+p00.x]),float(mask[p11.y*maskDim.x+p11.x]),f.x),f.y);
    half factor=1.0h/(1.0h+exp(-half(m)));
    uint i=(p.y*fullDim.x+p.x)*3;
    half3 x=half3(a[i],a[i+1],a[i+2]),y=half3(b[i],b[i+1],b[i+2]);
    return clamp(float3(x*factor+y*(1.0h-factor)),0.0f,1.0f);
}
kernel void rifeBlendToNV12(device const half *a [[buffer(0)]], device const half *b [[buffer(1)]],
                            device const half *mask [[buffer(2)]],
                            constant uint2 &fullDim [[buffer(3)]],constant uint2 &maskDim [[buffer(4)]],
                            texture2d<float,access::write> yPlane [[texture(0)]],
                            texture2d<float,access::write> uvPlane [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if(gid.x>=uvPlane.get_width() || gid.y>=uvPlane.get_height()) return;
    float3 average=0;
    for(uint y=0;y<2;y++)for(uint x=0;x<2;x++) {
        uint2 p=gid*2+uint2(x,y);
        float3 rgb=blendedRGB(p,a,b,mask,fullDim,maskDim);
        float luma=dot(rgb,float3(0.2126f,0.7152f,0.0722f));
        yPlane.write(float4((16.0f+219.0f*luma)/255.0f,0,0,1),p);
        average+=rgb*0.25f;
    }
    float luma=dot(average,float3(0.2126f,0.7152f,0.0722f));
    float2 chroma=float2((average.b-luma)/1.8556f,(average.r-luma)/1.5748f);
    uvPlane.write(float4((float2(128.0f)+224.0f*chroma)/255.0f,0,1),gid);
}

// Fused mask interpolation, blend, crop and BT.2020 10-bit P010 limited-range packing.
kernel void rifeBlendToP010(device const half *a [[buffer(0)]], device const half *b [[buffer(1)]],
                            device const half *mask [[buffer(2)]],
                            constant uint2 &fullDim [[buffer(3)]],constant uint2 &maskDim [[buffer(4)]],
                            texture2d<float,access::write> yPlane [[texture(0)]],
                            texture2d<float,access::write> uvPlane [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if(gid.x>=uvPlane.get_width() || gid.y>=uvPlane.get_height()) return;
    float3 average=0;
    for(uint y=0;y<2;y++)for(uint x=0;x<2;x++) {
        uint2 p=gid*2+uint2(x,y);
        float3 rgb=blendedRGB(p,a,b,mask,fullDim,maskDim);
        float luma=dot(rgb,float3(0.2627f,0.6780f,0.0593f));
        yPlane.write(float4(clamp((4096.0f+56064.0f*luma)/65535.0f, 4096.0f/65535.0f, 60160.0f/65535.0f),0,0,1),p);
        average+=rgb*0.25f;
    }
    float luma=dot(average,float3(0.2627f,0.6780f,0.0593f));
    float2 chroma=float2((average.b-luma)/1.8814f,(average.r-luma)/1.4746f);
    float2 uvOut=clamp((float2(32768.0f)+57344.0f*chroma)/65535.0f, float2(4096.0f/65535.0f), float2(61440.0f/65535.0f));
    uvPlane.write(float4(uvOut,0,1),gid);
}

// Bilinearly sample scaled bidirectional flow (d0.xy, d1.zw) at an arbitrary full-res pixel coordinate.
static inline float4 sampleFlowScaled(float2 pos,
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

// Fused final full-res flow upsample + dual backward warp + mask upsample + blend (+ optional Anime DRBA).
// Eliminates finalFlowTex0/1 and finalWarped0/1Buf (~166 MB VRAM & ~200 MB/frame bandwidth at 4K).
static float3 finalWarpedBlendedRGB(uint2 p,
                                    texture2d<half, access::sample> src0,
                                    texture2d<half, access::sample> src1,
                                    device const half *flow,
                                    device const half *mask,
                                    uint2 fullDim,
                                    uint2 intDim,
                                    float valueScale,
                                    float2 drbaParams) {
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    float2 d0, d1;
    float m;
    if (intDim.x == fullDim.x && intDim.y == fullDim.y) {
        uint pix = p.y * fullDim.x + p.x;
        uint fBase = pix * 4u;
        d0 = float2(float(flow[fBase + 0]), float(flow[fBase + 1]));
        d1 = float2(float(flow[fBase + 2]), float(flow[fBase + 3]));
        m = float(mask[pix]);
    } else {
        float2 uv = (float2(p) + 0.5f) * float2(intDim) / float2(fullDim) - 0.5f;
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
    float2 center = float2(p) + float2(0.5f, 0.5f);
    half3 w0 = src0.sample(s, center + d0).rgb;
    half3 w1 = src1.sample(s, center + d1).rgb;

    // Subtitle / credits band anti-ghosting guard (matches BGRA path; zero effect on identical frames).
    float normY = float(p.y) / max(1.0f, float(fullDim.y));
    if (normY >= 0.78f || normY <= 0.14f) {
        float diff = abs(float(w0.r) - float(w1.r)) + abs(float(w0.g) - float(w1.g)) + abs(float(w0.b) - float(w1.b));
        float hiLuma = max(float(w0.g), float(w1.g));
        if (diff > 0.75f && hiLuma > 0.65f) {
            m = clamp(m * 3.0f, -8.0f, 8.0f);
        }
    }

    half factor = 1.0h / (1.0h + exp(-half(m)));
    float3 blended = clamp(float3(w0 * factor + w1 * (1.0h - factor)), 0.0f, 1.0f);

    // Phase 4 + 6: Forward-backward flow consistency + motion-boundary + occlusion-aware Anime DRBA.
    // Combines four control signals:
    //   1. CadenceConfidence x SceneConfidence (encoded in drbaParams.y from iive_temporal.h)
    //   2. FlowConfidence (forward-backward velocity consistency across warped endpoints q0, q1)
    //   3. OcclusionConfidence (RIFE sigmoid mask commitment + agreement with asymmetric FB occlusion)
    //   4. Motion boundary & photometric residual (protects cel line-art edges without breaking pans)
    if (drbaParams.y > 0.001f) {
        float t = drbaParams.x;
        float cadenceSceneScale = drbaParams.y;
        float flowMag = length(d0) + length(d1);
        float flowErr = length(d0 * (1.0f - t) + d1 * t) / (flowMag + 0.75f);
        float photoErr = length(float3(w0) - float3(w1));

        // Sample bidirectional flow at both warped endpoints to measure spatial FB consistency.
        // For uniform translation / camera pan, vP == v0 == v1 so eFB0 == eFB1 == 0 identically.
        float2 vP = d1 - d0;
        float vMag = length(vP);
        float4 fl0 = sampleFlowScaled(float2(p) + d0, flow, fullDim, intDim, valueScale);
        float4 fl1 = sampleFlowScaled(float2(p) + d1, flow, fullDim, intDim, valueScale);
        float2 v0 = fl0.zw - fl0.xy;
        float2 v1 = fl1.zw - fl1.xy;
        float eFB0 = length(vP - v0);
        float eFB1 = length(vP - v1);

        float fbMinNorm = min(eFB0, eFB1) / (vMag + 1.0f);
        float fbMaxNorm = max(eFB0, eFB1) / (vMag + 1.0f);
        float flowConf = 1.0f - smoothstep(0.18f, 0.55f, fbMinNorm);
        float flowRisk = 1.0f - flowConf;
        float boundaryRisk = smoothstep(0.24f, 0.68f, fbMaxNorm);

        // Occlusion confidence: high when RIFE's mask commits to one side AND does not contradict
        // asymmetric FB visibility; drops sharply on ambiguous 50/50 blends or mask/FB disagreement.
        float fFactor = float(factor);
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
            // At midpoint timesteps (t ~= 0.5), prefer the unoccluded side with lower FB error
            // when asymmetric occlusion is clear; otherwise snap to the temporally closer source.
            bool useSrc0 = (t < 0.42f) ||
                           (abs(t - 0.5f) <= 0.08f && (eFB0 + 0.35f < eFB1 || (abs(eFB0 - eFB1) <= 0.35f && t < 0.5f)));
            half3 nearest = useSrc0 ? src0.sample(nearestSampler, center).rgb
                                    : src1.sample(nearestSampler, center).rgb;
            blended = mix(blended, clamp(float3(nearest), 0.0f, 1.0f), snapWeight);
        }
    }
    return blended;
}

kernel void rifeFinalWarpBlendToNV12(texture2d<half, access::sample> src0 [[texture(0)]],
                                     texture2d<half, access::sample> src1 [[texture(1)]],
                                     texture2d<float, access::write> yPlane [[texture(2)]],
                                     texture2d<float, access::write> uvPlane [[texture(3)]],
                                     device const half *flow [[buffer(0)]],
                                     device const half *mask [[buffer(1)]],
                                     constant uint2 &fullDim [[buffer(2)]],
                                     constant uint2 &intDim [[buffer(3)]],
                                     constant float &valueScale [[buffer(4)]],
                                     constant uint &splitX [[buffer(5)]],
                                     constant float2 &drbaParams [[buffer(6)]],
                                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= uvPlane.get_width() || gid.y >= uvPlane.get_height()) return;
    constexpr sampler nearestSampler(coord::pixel, address::clamp_to_edge, filter::nearest);
    float3 average = 0;
    for (uint y = 0; y < 2; y++) for (uint x = 0; x < 2; x++) {
        uint2 p = gid * 2 + uint2(x, y);
        float3 rgb = (splitX > 0u && p.x < splitX)
            ? clamp(float3(src0.sample(nearestSampler, float2(p) + 0.5f).rgb), 0.0f, 1.0f)
            : finalWarpedBlendedRGB(p, src0, src1, flow, mask, fullDim, intDim, valueScale, drbaParams);
        float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
        yPlane.write(float4((16.0f + 219.0f * luma) / 255.0f, 0, 0, 1), p);
        average += rgb * 0.25f;
    }
    float luma = dot(average, float3(0.2126f, 0.7152f, 0.0722f));
    float2 chroma = float2((average.b - luma) / 1.8556f, (average.r - luma) / 1.5748f);
    uvPlane.write(float4((float2(128.0f) + 224.0f * chroma) / 255.0f, 0, 1), gid);
}

kernel void rifeFinalWarpBlendToP010(texture2d<half, access::sample> src0 [[texture(0)]],
                                     texture2d<half, access::sample> src1 [[texture(1)]],
                                     texture2d<float, access::write> yPlane [[texture(2)]],
                                     texture2d<float, access::write> uvPlane [[texture(3)]],
                                     device const half *flow [[buffer(0)]],
                                     device const half *mask [[buffer(1)]],
                                     constant uint2 &fullDim [[buffer(2)]],
                                     constant uint2 &intDim [[buffer(3)]],
                                     constant float &valueScale [[buffer(4)]],
                                     constant uint &splitX [[buffer(5)]],
                                     constant float2 &drbaParams [[buffer(6)]],
                                     constant uint &useBT709 [[buffer(7)]],
                                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= uvPlane.get_width() || gid.y >= uvPlane.get_height()) return;
    constexpr sampler nearestSampler(coord::pixel, address::clamp_to_edge, filter::nearest);
    float3 yCoeff = (useBT709 != 0u) ? float3(0.2126f, 0.7152f, 0.0722f) : float3(0.2627f, 0.6780f, 0.0593f);
    float cbDiv = (useBT709 != 0u) ? 1.8556f : 1.8814f;
    float crDiv = (useBT709 != 0u) ? 1.5748f : 1.4746f;
    float3 average = 0;
    for (uint y = 0; y < 2; y++) for (uint x = 0; x < 2; x++) {
        uint2 p = gid * 2 + uint2(x, y);
        float3 rgb = (splitX > 0u && p.x < splitX)
            ? clamp(float3(src0.sample(nearestSampler, float2(p) + 0.5f).rgb), 0.0f, 1.0f)
            : finalWarpedBlendedRGB(p, src0, src1, flow, mask, fullDim, intDim, valueScale, drbaParams);
        float luma = dot(rgb, yCoeff);
        yPlane.write(float4(clamp((4096.0f + 56064.0f * luma) / 65535.0f, 4096.0f / 65535.0f, 60160.0f / 65535.0f), 0, 0, 1), p);
        average += rgb * 0.25f;
    }
    float luma = dot(average, yCoeff);
    float2 chroma = float2((average.b - luma) / cbDiv, (average.r - luma) / crDiv);
    float2 uvOut = clamp((float2(32768.0f) + 57344.0f * chroma) / 65535.0f, float2(4096.0f / 65535.0f), float2(61440.0f / 65535.0f));
    uvPlane.write(float4(uvOut, 0, 1), gid);
}
