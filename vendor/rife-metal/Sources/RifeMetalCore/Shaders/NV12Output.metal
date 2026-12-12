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
    half factor = 1.0h / (1.0h + exp(-half(m)));
    float3 blended = clamp(float3(w0 * factor + w1 * (1.0h - factor)), 0.0f, 1.0f);

    // Occlusion-aware Anime DRBA: preserve linear camera pans/zooms and high-confidence
    // single-sided disocclusions (where RIFE's mask already commits strongly to w0 or w1),
    // while snapping ambiguous dual-blend ghosting & non-linear cel jumps to the nearest source.
    if (drbaParams.y > 0.001f) {
        float t = drbaParams.x;
        float strength = drbaParams.y;
        float flowMag = length(d0) + length(d1);
        float flowErr = length(d0 * (1.0f - t) + d1 * t) / (flowMag + 0.75f);
        float photoErr = length(float3(w0) - float3(w1));

        // Zero-extra-inference occlusion confidence from RIFE's own sigmoid mask:
        // maskConf -> 1.0 means confident single-sided occlusion; maskConf -> 0.0 means
        // ambiguous 50/50 blend where cel ghosting / jelly artifacts concentrate.
        float maskConf = abs(float(factor) - 0.5f) * 2.0f;
        float occlAmbiguity = 1.0f - smoothstep(0.58f, 0.94f, maskConf);

        float nonLinear = clamp(smoothstep(0.16f, 0.50f, flowErr) * 0.65f +
                                smoothstep(0.13f, 0.40f, photoErr) * 0.78f, 0.0f, 1.0f);
        float motionGate = max(smoothstep(0.35f, 1.50f, flowMag), smoothstep(0.16f, 0.38f, photoErr));
        // Confident single-sided disocclusions keep >=30% guard against extreme flow breaks,
        // while ambiguous dual-blend boundaries receive full DRBA snap protection.
        float occlScale = mix(0.30f, 1.0f, occlAmbiguity);
        float snapWeight = clamp(nonLinear * strength * motionGate * occlScale, 0.0f, 1.0f);
        if (snapWeight > 0.001f) {
            constexpr sampler nearestSampler(coord::pixel, address::clamp_to_edge, filter::nearest);
            half3 nearest = (t < 0.5f) ? src0.sample(nearestSampler, center).rgb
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
                                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= uvPlane.get_width() || gid.y >= uvPlane.get_height()) return;
    constexpr sampler nearestSampler(coord::pixel, address::clamp_to_edge, filter::nearest);
    float3 average = 0;
    for (uint y = 0; y < 2; y++) for (uint x = 0; x < 2; x++) {
        uint2 p = gid * 2 + uint2(x, y);
        float3 rgb = (splitX > 0u && p.x < splitX)
            ? clamp(float3(src0.sample(nearestSampler, float2(p) + 0.5f).rgb), 0.0f, 1.0f)
            : finalWarpedBlendedRGB(p, src0, src1, flow, mask, fullDim, intDim, valueScale, drbaParams);
        float luma = dot(rgb, float3(0.2627f, 0.6780f, 0.0593f));
        yPlane.write(float4(clamp((4096.0f + 56064.0f * luma) / 65535.0f, 4096.0f / 65535.0f, 60160.0f / 65535.0f), 0, 0, 1), p);
        average += rgb * 0.25f;
    }
    float luma = dot(average, float3(0.2627f, 0.6780f, 0.0593f));
    float2 chroma = float2((average.b - luma) / 1.8814f, (average.r - luma) / 1.4746f);
    float2 uvOut = clamp((float2(32768.0f) + 57344.0f * chroma) / 65535.0f, float2(4096.0f / 65535.0f), float2(61440.0f / 65535.0f));
    uvPlane.write(float4(uvOut, 0, 1), gid);
}
