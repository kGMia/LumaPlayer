// SPDX-License-Identifier: GPL-3.0-or-later
#import "IIVEApple.h"
#import <CoreML/CoreML.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach_time.h>
#import <math.h>
#import <stdatomic.h>
#import <stdio.h>
#import <string.h>

static const int kBilateralInW = 256;
static const int kBilateralInH = 144;
static const int kGridW = 16;
static const int kGridH = 9;
static const int kGridD = 8;
static const int kAnimeGridCount = kGridD * 12 * kGridH * kGridW; // 13824
static const int kHdrGridCount = kGridD * 4 * kGridH * kGridW;    // 4608

static NSString *const kBilateralMetalSource = @R"MSL(
#include <metal_stdlib>
using namespace metal;

struct BilateralDownParams {
    uint srcW;
    uint srcH;
    uint matrixCode;   // 0=BT.601, 1=BT.709, 2=BT.2020
    uint leftChroma;
    uint is10bit;
};

struct BilateralSliceParams {
    uint width;
    uint height;
    uint srcMatrixCode; // 0=BT.601, 1=BT.709, 2=BT.2020
    uint srcLeftChroma;
    uint srcIs10bit;
    uint dstIs10bit;
    uint colorMode;     // 1=anime SDR, 2=hdr PQ, 3=both
    uint splitX;        // 0 = full processed; >0 = left orig, right processed
    float strength;
    float baseNits;
    float peakNits;
};

constant float kP010Scale = 257.0f / 256.0f;
constant float kP010InvScale = 256.0f / 257.0f;

static inline float3 yuvLimitedToRGB(float yNorm, float2 uvNorm, uint matrixCode) {
    float y = clamp((yNorm - 16.0f / 255.0f) * (255.0f / 219.0f), 0.0f, 1.0f);
    float cb = (uvNorm.x - 128.0f / 255.0f) * (255.0f / 224.0f);
    float cr = (uvNorm.y - 128.0f / 255.0f) * (255.0f / 224.0f);
    float r, g, b;
    if (matrixCode == 0u) {
        r = y + 1.40200f * cr;
        g = y - 0.344136f * cb - 0.714136f * cr;
        b = y + 1.77200f * cb;
    } else if (matrixCode == 2u) {
        r = y + 1.47460f * cr;
        g = y - 0.164553f * cb - 0.571353f * cr;
        b = y + 1.88140f * cb;
    } else {
        r = y + 1.57480f * cr;
        g = y - 0.187324f * cb - 0.468124f * cr;
        b = y + 1.85560f * cb;
    }
    return clamp(float3(r, g, b), 0.0f, 1.0f);
}

static inline float3 rgbToYuvLimited(float3 rgb, uint matrixCode) {
    float kr, kb;
    if (matrixCode == 0u) {
        kr = 0.2990f; kb = 0.1140f;
    } else if (matrixCode == 2u) {
        kr = 0.2627f; kb = 0.0593f;
    } else {
        kr = 0.2126f; kb = 0.0722f;
    }
    float kg = 1.0f - kr - kb;
    float y = kr * rgb.r + kg * rgb.g + kb * rgb.b;
    float cb = (rgb.b - y) / (2.0f * (1.0f - kb));
    float cr = (rgb.r - y) / (2.0f * (1.0f - kr));
    float yLim = (16.0f + 219.0f * clamp(y, 0.0f, 1.0f)) / 255.0f;
    float cbLim = (128.0f + 224.0f * clamp(cb, -0.5f, 0.5f)) / 255.0f;
    float crLim = (128.0f + 224.0f * clamp(cr, -0.5f, 0.5f)) / 255.0f;
    return float3(yLim, cbLim, crLim);
}

static inline float quantizeP010(float v255) {
    float code10 = clamp(rint(v255 * 1020.0f), 0.0f, 1023.0f);
    return (code10 * 64.0f) / 65535.0f;
}

static inline float3 linear709To2020(float3 c) {
    return float3(
        0.6274039f * c.r + 0.3292830f * c.g + 0.0433131f * c.b,
        0.0690973f * c.r + 0.9195404f * c.g + 0.0113623f * c.b,
        0.0163914f * c.r + 0.0880133f * c.g + 0.8955953f * c.b
    );
}

static inline float3 linearNitsToPQ(float3 nits) {
    float3 y = clamp(nits / 10000.0f, 0.0f, 1.0f);
    const float m1 = 0.1593017578125f;
    const float m2 = 78.84375f;
    const float c1 = 0.8359375f;
    const float c2 = 18.8515625f;
    const float c3 = 18.6875f;
    float3 ym1 = pow(max(y, float3(0.0f)), float3(m1));
    float3 num = c1 + c2 * ym1;
    float3 den = 1.0f + c3 * ym1;
    return clamp(pow(max(num / den, float3(0.0f)), float3(m2)), 0.0f, 1.0f);
}

// Pass 1: Downsample full-res NV12/P010 to 256x144 planar FP16 RGB (3x144 tall)
kernel void bilateral_yuv_to_rgb256(
    texture2d<float, access::sample> srcY [[texture(0)]],
    texture2d<float, access::sample> srcUV [[texture(1)]],
    texture2d<half, access::write> dstPlanar [[texture(2)]],
    constant BilateralDownParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= 256u || gid.y >= 144u) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(256.0f, 144.0f);
    float2 uvChroma = uv;
    if (p.leftChroma != 0u) {
        uvChroma.x = clamp(uv.x + 0.5f / float(max(p.srcW, 2u)), 0.0f, 1.0f);
    }
    float scale = (p.is10bit != 0u) ? kP010Scale : 1.0f;
    float yVal = srcY.sample(s, uv).r * scale;
    float2 uvVal = srcUV.sample(s, uvChroma).rg * scale;
    float3 rgb = yuvLimitedToRGB(yVal, uvVal, p.matrixCode);
    dstPlanar.write(half4(half(rgb.r), 0, 0, 0), uint2(gid.x, gid.y));
    dstPlanar.write(half4(half(rgb.g), 0, 0, 0), uint2(gid.x, gid.y + 144u));
    dstPlanar.write(half4(half(rgb.b), 0, 0, 0), uint2(gid.x, gid.y + 288u));
}

// Trilinear sample from (D=8, C, H=9, W=16) layout stored in float buffer
static inline float sampleGrid(device const float *grid, int C, int ch,
                               float gx, float gy, float gz)
{
    float fx = clamp(gx, 0.0f, 15.0f);
    float fy = clamp(gy, 0.0f, 8.0f);
    float fz = clamp(gz, 0.0f, 7.0f);

    int x0 = int(floor(fx)); int x1 = min(x0 + 1, 15); float wx = fx - float(x0);
    int y0 = int(floor(fy)); int y1 = min(y0 + 1, 8);  float wy = fy - float(y0);
    int z0 = int(floor(fz)); int z1 = min(z0 + 1, 7);  float wz = fz - float(z0);

    const int strideC = 9 * 16;
    const int strideD = C * strideC;

    int base0 = z0 * strideD + ch * strideC;
    int base1 = z1 * strideD + ch * strideC;

    float c000 = grid[base0 + y0 * 16 + x0];
    float c100 = grid[base0 + y0 * 16 + x1];
    float c010 = grid[base0 + y1 * 16 + x0];
    float c110 = grid[base0 + y1 * 16 + x1];
    float c001 = grid[base1 + y0 * 16 + x0];
    float c101 = grid[base1 + y0 * 16 + x1];
    float c011 = grid[base1 + y1 * 16 + x0];
    float c111 = grid[base1 + y1 * 16 + x1];

    float c00 = mix(c000, c100, wx);
    float c10 = mix(c010, c110, wx);
    float c01 = mix(c001, c101, wx);
    float c11 = mix(c011, c111, wx);

    return mix(mix(c00, c10, wy), mix(c01, c11, wy), wz);
}

static inline float3 applyAnimeGrid(float3 rgb, float gx, float gy, float strength,
                                    device const float *animeGrid)
{
    float luma = clamp(dot(rgb, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f, 1.0f);
    float gz = luma * 7.0f;
    float c[12];
    for (int i = 0; i < 12; ++i) {
        c[i] = sampleGrid(animeGrid, 12, i, gx, gy, gz);
    }
    float3 delta;
    delta.r = c[0] * rgb.r + c[1] * rgb.g + c[2] * rgb.b + c[3];
    delta.g = c[4] * rgb.r + c[5] * rgb.g + c[6] * rgb.b + c[7];
    delta.b = c[8] * rgb.r + c[9] * rgb.g + c[10] * rgb.b + c[11];
    return clamp(rgb + delta * strength, 0.0f, 1.0f);
}

static inline float readLimitedYNorm(texture2d<float, access::read> srcY, int sx, int sy,
                                     int maxX, int maxY, float srcScale)
{
    float raw = srcY.read(uint2(uint(clamp(sx, 0, maxX)), uint(clamp(sy, 0, maxY)))).r * srcScale;
    return clamp((raw - 16.0f / 255.0f) * (255.0f / 219.0f), 0.0f, 1.0f);
}

static inline float3 applyHDRGridToPQ(float3 rgb, float gx, float gy, float localAvgY,
                                      float strength, float baseNits, float peakNits,
                                      bool applyBoost, device const float *hdrGrid)
{
    // Gamma 2.2 + live-adjustable PQ reference white (default 150 nits) anchors diffuse SDR [0..0.76]
    // to native desktop brightness while reserving XDR headroom exclusively for local specular highlights.
    float3 lin709 = pow(max(rgb, float3(0.0f)), float3(2.2f));
    float3 nits709 = lin709 * baseNits;

    if (applyBoost && strength > 0.001f) {
        float luma = clamp(dot(rgb, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f, 1.0f);
        float maxC = max(rgb.r, max(rgb.g, rgb.b));
        float minC = min(rgb.r, min(rgb.g, rgb.b));
        float sat = (maxC - minC) / max(maxC, 1e-4f);
        float emissive = mix(luma, maxC, mix(0.25f, 0.62f, smoothstep(0.32f, 0.82f, sat)));

        // Strict diffuse anchor: everything <= 0.76 stays 100% locked at 1.0x native SDR white.
        float hEnv = smoothstep(0.76f, 0.98f, emissive);
        if (hEnv > 1e-4f) {
            float gz = luma * 7.0f;
            float specBoost = sampleGrid(hdrGrid, 4, 0, gx, gy, gz);
            float chromaBoost = sampleGrid(hdrGrid, 4, 1, gx, gy, gz);
            float highlightGate = sampleGrid(hdrGrid, 4, 3, gx, gy, gz);

            // Pixel-exact local specular prominence: separates true light sources & specular glints
            // from flat bright diffuse surfaces (white walls, daylight skies, shirts, subtitles).
            float localDelta = max(emissive - localAvgY, 0.0f);
            float localProminence = smoothstep(0.08f, 0.34f, localDelta);
            float flatGlare = smoothstep(0.68f, 0.88f, localAvgY) * (1.0f - smoothstep(0.08f, 0.24f, sat));

            // Warm skin-tone protection
            float skinMask = 0.0f;
            if (rgb.r > rgb.g && rgb.g > rgb.b) {
                float rg = rgb.r - rgb.g;
                float rb = rgb.r - rgb.b;
                skinMask = smoothstep(0.06f, 0.14f, rb) * (1.0f - smoothstep(0.28f, 0.42f, rg));
            }
            float skinGuard = 1.0f - 0.90f * skinMask;

            // Hybrid gate: ANE semantic scene gate x pixel-exact local contrast x super-linear highlight curve
            float neuralGate = clamp(max(specBoost * 1.65f, 0.35f * highlightGate), 0.0f, 1.0f);
            float curve = hEnv * hEnv;
            float effSpec = clamp(localProminence * (1.0f - 0.88f * flatGlare) * neuralGate * skinGuard * curve, 0.0f, 1.0f);

            float maxRatio = max(1.0f, peakNits / max(baseNits, 100.0f));
            float gain = 1.0f + strength * effSpec * (maxRatio - 1.0f);
            nits709 = nits709 * gain;

            // Preserve highlight chromatic richness (prevent neon/fire washout)
            if (effSpec > 0.02f && chromaBoost > 0.02f) {
                float lumNits = dot(nits709, float3(0.2126f, 0.7152f, 0.0722f));
                float satGain = 1.0f + 0.20f * chromaBoost * effSpec * min(strength, 1.2f);
                nits709 = max(float3(0.0f), float3(lumNits) + (nits709 - float3(lumNits)) * satGain);
            }

            // Smooth Reinhard-like shoulder into peakNits
            float knee = peakNits * 0.88f;
            float maxN = max(nits709.r, max(nits709.g, nits709.b));
            if (maxN > knee) {
                float excess = maxN - knee;
                float head = max(peakNits - knee, 1.0f);
                float compressed = knee + head * (excess / (excess + head));
                nits709 *= (compressed / maxN);
            }
            nits709 = clamp(nits709, 0.0f, peakNits);
        }
    }

    float3 nits2020 = max(float3(0.0f), linear709To2020(nits709));
    return linearNitsToPQ(nits2020);
}

// Pass 3: Full-res 2x2 quad bilateral grid slice -> NV12 or BT.2020 PQ P010
kernel void bilateral_slice_yuv(
    texture2d<float, access::read> srcY [[texture(0)]],
    texture2d<float, access::sample> srcUV [[texture(1)]],
    texture2d<float, access::write> dstY [[texture(2)]],
    texture2d<float, access::write> dstUV [[texture(3)]],
    device const float *animeGrid [[buffer(0)]],
    device const float *hdrGrid [[buffer(1)]],
    constant BilateralSliceParams &p [[buffer(2)]],
    uint2 qid [[thread_position_in_grid]])
{
    uint x0 = qid.x * 2u;
    uint y0 = qid.y * 2u;
    if (x0 >= p.width || y0 >= p.height) return;

    constexpr sampler sUV(coord::normalized, address::clamp_to_edge, filter::linear);
    float srcScale = (p.srcIs10bit != 0u) ? kP010Scale : 1.0f;
    float invW = 1.0f / float(max(p.width, 1u));
    float invH = 1.0f / float(max(p.height, 1u));
    float invGridW = 15.0f / float(max(p.width - 1u, 1u));
    float invGridH = 8.0f / float(max(p.height - 1u, 1u));

    bool isHDR = (p.colorMode == 2u || p.colorMode == 3u);
    bool doAnime = (p.colorMode == 1u || p.colorMode == 3u);
    uint outMatrix = isHDR ? 2u : p.srcMatrixCode;

    // Fast bit-exact copy path for SDR anime split-left
    if (!isHDR && p.splitX > 0u && (x0 + 1u) < p.splitX) {
        for (uint dy = 0u; dy < 2u; ++dy) {
            uint py = min(y0 + dy, p.height - 1u);
            for (uint dx = 0u; dx < 2u; ++dx) {
                uint px = min(x0 + dx, p.width - 1u);
                float yRaw = srcY.read(uint2(px, py)).r;
                if (p.dstIs10bit != 0u) {
                    yRaw = quantizeP010(yRaw * srcScale);
                }
                dstY.write(float4(yRaw, 0, 0, 0), uint2(px, py));
            }
        }
        float2 uvRaw = srcUV.read(qid).rg;
        if (p.dstIs10bit != 0u) {
            uvRaw = float2(quantizeP010(uvRaw.x * srcScale), quantizeP010(uvRaw.y * srcScale));
        }
        dstUV.write(float4(uvRaw.x, uvRaw.y, 0, 0), qid);
        return;
    }

    // Two-ring local neighborhood luma (once per 2x2 quad) for pixel-exact specular isolation
    float localAvgY = 0.0f;
    if (isHDR) {
        int cx = int(x0), cy = int(y0);
        int maxX = int(p.width) - 1, maxY = int(p.height) - 1;
        int r1 = max(12, int(p.width) / 64);
        int r2 = max(36, int(p.width) / 24);
        float ring1 = 0.25f * (readLimitedYNorm(srcY, cx - r1, cy - r1, maxX, maxY, srcScale) +
                               readLimitedYNorm(srcY, cx + r1, cy - r1, maxX, maxY, srcScale) +
                               readLimitedYNorm(srcY, cx - r1, cy + r1, maxX, maxY, srcScale) +
                               readLimitedYNorm(srcY, cx + r1, cy + r1, maxX, maxY, srcScale));
        float ring2 = 0.25f * (readLimitedYNorm(srcY, cx - r2, cy, maxX, maxY, srcScale) +
                               readLimitedYNorm(srcY, cx + r2, cy, maxX, maxY, srcScale) +
                               readLimitedYNorm(srcY, cx, cy - r2, maxX, maxY, srcScale) +
                               readLimitedYNorm(srcY, cx, cy + r2, maxX, maxY, srcScale));
        localAvgY = 0.5f * (ring1 + ring2);
    }

    float2 uvAccum = float2(0.0f);
    float uvWeight = 0.0f;

    for (uint dy = 0u; dy < 2u; ++dy) {
        uint py = min(y0 + dy, p.height - 1u);
        for (uint dx = 0u; dx < 2u; ++dx) {
            uint px = min(x0 + dx, p.width - 1u);
            float yRaw = srcY.read(uint2(px, py)).r;
            float2 uvCoord;
            if (p.srcLeftChroma != 0u) {
                uvCoord = float2((float(px) + 1.0f) * invW, (float(py) + 0.5f) * invH);
            } else {
                uvCoord = float2((float(px) + 0.5f) * invW, (float(py) + 0.5f) * invH);
            }
            float2 uvVal = srcUV.sample(sUV, uvCoord).rg * srcScale;
            float3 rgb = yuvLimitedToRGB(yRaw * srcScale, uvVal, p.srcMatrixCode);

            bool leftSide = (p.splitX > 0u && px < p.splitX);
            float gx = float(px) * invGridW;
            float gy = float(py) * invGridH;

            float3 outRGB;
            if (isHDR) {
                float3 baseRGB = (doAnime && !leftSide)
                    ? applyAnimeGrid(rgb, gx, gy, p.strength, animeGrid)
                    : rgb;
                outRGB = applyHDRGridToPQ(baseRGB, gx, gy, localAvgY, p.strength, p.baseNits, p.peakNits,
                                          !leftSide, hdrGrid);
            } else {
                outRGB = leftSide ? rgb : applyAnimeGrid(rgb, gx, gy, p.strength, animeGrid);
            }

            float3 yuvOut = rgbToYuvLimited(outRGB, outMatrix);
            float yOut = (p.dstIs10bit != 0u) ? quantizeP010(yuvOut.x) : yuvOut.x;
            dstY.write(float4(yOut, 0, 0, 0), uint2(px, py));

            // Left-sited chroma weights left column (dx==0) heavily, center averages all 4
            float w = (p.srcLeftChroma != 0u) ? ((dx == 0u) ? 1.0f : 0.0f) : 1.0f;
            uvAccum += yuvOut.yz * w;
            uvWeight += w;
        }
    }

    float2 uvOut = uvAccum / max(uvWeight, 1.0f);
    if (p.dstIs10bit != 0u) {
        uvOut = float2(quantizeP010(uvOut.x), quantizeP010(uvOut.y));
    }
    dstUV.write(float4(uvOut.x, uvOut.y, 0, 0), qid);
}
)MSL";

static double machTimeToMs(uint64_t dt) {
    static mach_timebase_info_data_t info = {0, 0};
    if (info.denom == 0) mach_timebase_info(&info);
    return (double)dt * (double)info.numer / (double)info.denom / 1e6;
}

static uint32_t detectBilateralMatrixCode(CVPixelBufferRef buf, bool is10bit) {
    CFTypeRef mat = CVBufferCopyAttachment(buf, kCVImageBufferYCbCrMatrixKey, NULL);
    uint32_t code = 1; // Default BT.709 for SDR & untagged VideoToolbox P010
    if (mat) {
        if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_601_4)) code = 0;
        else if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_709_2)) code = 1;
        else if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_2020)) code = 2;
        CFRelease(mat);
    } else {
        (void)is10bit;
        code = 1;
    }
    return code;
}

static bool detectBilateralLeftChroma(CVPixelBufferRef buf, bool is10bit) {
    CFTypeRef loc = CVBufferCopyAttachment(buf, kCVImageBufferChromaLocationTopFieldKey, NULL);
    bool left = is10bit; // Default Left for untagged 10-bit P010 (HEVC/H.264/AV1), Center for untagged NV12
    if (loc) {
        left = CFEqual(loc, kCVImageBufferChromaLocation_Left) ||
               CFEqual(loc, kCVImageBufferChromaLocation_TopLeft);
        CFRelease(loc);
    }
    return left;
}

static NSURL *resolveCompiledBilateralModelURL(const char *model_path) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (model_path && model_path[0] != '\0') {
        [candidates addObject:[NSString stringWithUTF8String:model_path]];
    }
    NSString *resPath = [[NSBundle mainBundle] resourcePath];
    if (resPath.length > 0) {
        [candidates addObject:[resPath stringByAppendingPathComponent:@"Models/bilateral-color-ane.mlmodelc"]];
        [candidates addObject:[resPath stringByAppendingPathComponent:@"Models/bilateral-color-ane.mlpackage"]];
    }
    [candidates addObject:@"build/models/bilateral-color-ane.mlmodelc"];
    [candidates addObject:@"build/models/bilateral-color-ane.mlpackage"];

    NSString *foundPath = nil;
    for (NSString *cand in candidates) {
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:cand isDirectory:&isDir] && isDir) {
            foundPath = cand;
            break;
        }
    }
    if (!foundPath) {
        fprintf(stderr, "[iive-bilateral] model not found in bundle or build/models\n");
        return nil;
    }
    if ([foundPath hasSuffix:@".mlmodelc"]) {
        return [NSURL fileURLWithPath:foundPath];
    }

    // Compile .mlpackage into persistent cache under ~/Library/Caches/LumaPlayer/CoreML/
    NSString *cacheDir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                          stringByAppendingPathComponent:@"LumaPlayer/CoreML"];
    [fm createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *cachedCompiled = [cacheDir stringByAppendingPathComponent:@"bilateral-color-ane.mlmodelc"];

    NSDictionary *srcAttrs = [fm attributesOfItemAtPath:foundPath error:nil];
    NSDictionary *dstAttrs = [fm attributesOfItemAtPath:cachedCompiled error:nil];
    NSDate *srcDate = srcAttrs[NSFileModificationDate];
    NSDate *dstDate = dstAttrs[NSFileModificationDate];
    if (dstDate && srcDate && [dstDate compare:srcDate] != NSOrderedAscending) {
        return [NSURL fileURLWithPath:cachedCompiled];
    }

    NSError *err = nil;
    NSURL *tmpCompiled = [MLModel compileModelAtURL:[NSURL fileURLWithPath:foundPath] error:&err];
    if (!tmpCompiled) {
        fprintf(stderr, "[iive-bilateral] CoreML compile failed: %s\n", err.localizedDescription.UTF8String);
        return nil;
    }
    [fm removeItemAtPath:cachedCompiled error:nil];
    if ([fm copyItemAtURL:tmpCompiled toURL:[NSURL fileURLWithPath:cachedCompiled] error:nil]) {
        [fm removeItemAtURL:tmpCompiled error:nil];
        return [NSURL fileURLWithPath:cachedCompiled];
    }
    return tmpCompiled;
}

typedef struct BilateralContext {
    int width;
    int height;
    int is_10bit;
    int color_mode; // 1=anime SDR, 2=hdr PQ, 3=both
    _Atomic float strength;
    _Atomic float base_nits;
    _Atomic float peak_nits;

    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> downPipe;
    id<MTLComputePipelineState> slicePipe;
    CVMetalTextureCacheRef texCache;
    CVPixelBufferPoolRef inputPool;
    CVPixelBufferPoolRef outputPool;

    MLModel *model;
    CVPixelBufferRef ioInBuf;
    MLMultiArray *ioInArray;

    // Temporal EMA smoothed grids (float32) + GPU shared buffers
    float *emaAnime;
    float *emaHdr;
    bool hasTemporal;
    id<MTLBuffer> animeBuf;
    id<MTLBuffer> hdrBuf;

    double last_gpu_ms;
    double last_wait_ms;
    uint64_t processed_frames;
} BilateralContext;

// Shared compiled MLModel singleton to avoid redundant ANE load on reconfig
static MLModel *gSharedBilateralModel = nil;
static dispatch_queue_t gBilateralWarmQueue = nil;
static int gBilateralWarmState = 0; // 0=idle/warming, 1=ready, -1=failed
static bool gBilateralWarmInFlight = false;

static dispatch_queue_t bilateralWarmQueue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gBilateralWarmQueue = dispatch_queue_create("com.luma.bilateral.warm", DISPATCH_QUEUE_SERIAL);
    });
    return gBilateralWarmQueue;
}

static MLModel *loadSharedBilateralModel(const char *model_path) {
    @synchronized([MLModel class]) {
        if (gSharedBilateralModel) return gSharedBilateralModel;
    }
    NSURL *url = resolveCompiledBilateralModelURL(model_path);
    if (!url) return nil;
    MLModelConfiguration *cfg = [[MLModelConfiguration alloc] init];
    cfg.computeUnits = MLComputeUnitsAll;
    NSError *err = nil;
    MLModel *m = [MLModel modelWithContentsOfURL:url configuration:cfg error:&err];
    if (!m) {
        fprintf(stderr, "[iive-bilateral] MLModel load failed: %s\n", err.localizedDescription.UTF8String);
        return nil;
    }
    @synchronized([MLModel class]) {
        if (!gSharedBilateralModel) gSharedBilateralModel = m;
        return gSharedBilateralModel;
    }
}

static CVPixelBufferPoolRef createBilateralPool(int w, int h, OSType fmt) {
    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(fmt),
        (id)kCVPixelBufferWidthKey : @(w),
        (id)kCVPixelBufferHeightKey : @(h),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
        (id)kCVPixelBufferMetalCompatibilityKey : @YES,
    };
    NSDictionary *poolAttrs = @{
        (id)kCVPixelBufferPoolMinimumBufferCountKey : @0,
        (id)kCVPixelBufferPoolMaximumBufferAgeKey : @0.25,
    };
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttrs,
                            (__bridge CFDictionaryRef)attrs, &pool);
    return pool;
}

static id<MTLTexture> makePlaneTexture(CVMetalTextureCacheRef cache, CVPixelBufferRef buf,
                                       size_t plane, MTLPixelFormat fmt, CVMetalTextureRef *outRef) {
    size_t w = CVPixelBufferGetWidthOfPlane(buf, plane);
    size_t h = CVPixelBufferGetHeightOfPlane(buf, plane);
    CVMetalTextureRef texRef = NULL;
    CVReturn rc = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, cache, buf, NULL, fmt, w, h, plane, &texRef);
    if (rc != kCVReturnSuccess || !texRef) return nil;
    *outRef = texRef;
    return CVMetalTextureGetTexture(texRef);
}

static void extractMultiArrayToFloat(MLMultiArray *arr, float *dst, int count) {
    if (!arr || !dst) return;
    if (arr.dataType == MLMultiArrayDataTypeFloat16) {
        const __fp16 *src = (const __fp16 *)arr.dataPointer;
        for (int i = 0; i < count; ++i) dst[i] = (float)src[i];
    } else if (arr.dataType == MLMultiArrayDataTypeFloat32) {
        memcpy(dst, arr.dataPointer, (size_t)count * sizeof(float));
    }
}

void *iive_bilateral_create(int width, int height, int is_10bit, int color_mode,
                            float strength, float base_nits, float peak_nits,
                            const char *model_path) {
    @autoreleasepool {
        if (width < 16 || height < 16) return NULL;
        if (color_mode < 1 || color_mode > 3) color_mode = 2;

        MLModel *model = loadSharedBilateralModel(model_path);
        if (!model) return NULL;

        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) return NULL;
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!queue) return NULL;

        NSError *err = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:kBilateralMetalSource options:nil error:&err];
        if (!lib) {
            fprintf(stderr, "[iive-bilateral] Metal compile error: %s\n", err.localizedDescription.UTF8String);
            return NULL;
        }
        id<MTLFunction> fDown = [lib newFunctionWithName:@"bilateral_yuv_to_rgb256"];
        id<MTLFunction> fSlice = [lib newFunctionWithName:@"bilateral_slice_yuv"];
        id<MTLComputePipelineState> downPipe = [device newComputePipelineStateWithFunction:fDown error:&err];
        id<MTLComputePipelineState> slicePipe = [device newComputePipelineStateWithFunction:fSlice error:&err];
        if (!downPipe || !slicePipe) {
            fprintf(stderr, "[iive-bilateral] Pipeline error: %s\n", err.localizedDescription.UTF8String);
            return NULL;
        }

        CVMetalTextureCacheRef texCache = NULL;
        if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, device, NULL, &texCache) != kCVReturnSuccess) {
            return NULL;
        }

        // Zero-copy IOSurface CVPixelBuffer for (1, 3, 144, 256) FP16 input
        NSDictionary *ioAttrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_OneComponent16Half),
            (id)kCVPixelBufferWidthKey : @(kBilateralInW),
            (id)kCVPixelBufferHeightKey : @(3 * kBilateralInH),
            (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
            (id)kCVPixelBufferMetalCompatibilityKey : @YES,
        };
        CVPixelBufferRef ioInBuf = NULL;
        if (CVPixelBufferCreate(kCFAllocatorDefault, kBilateralInW, 3 * kBilateralInH,
                                kCVPixelFormatType_OneComponent16Half,
                                (__bridge CFDictionaryRef)ioAttrs, &ioInBuf) != kCVReturnSuccess) {
            CFRelease(texCache);
            return NULL;
        }

        MLMultiArray *ioInArray = [[MLMultiArray alloc] initWithPixelBuffer:ioInBuf
                                                                      shape:@[@1, @3, @(kBilateralInH), @(kBilateralInW)]];
        if (!ioInArray) {
            CVPixelBufferRelease(ioInBuf);
            CFRelease(texCache);
            return NULL;
        }

        bool dstIs10bit = (color_mode == 2 || color_mode == 3) ? true : (is_10bit != 0);
        OSType inFmt = is_10bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        OSType outFmt = dstIs10bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                   : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;

        BilateralContext *ctx = (BilateralContext *)calloc(1, sizeof(BilateralContext));
        ctx->width = width;
        ctx->height = height;
        ctx->is_10bit = is_10bit ? 1 : 0;
        ctx->color_mode = color_mode;
        atomic_store(&ctx->strength, strength);
        atomic_store(&ctx->base_nits, base_nits > 50.0f ? base_nits : 150.0f);
        atomic_store(&ctx->peak_nits, peak_nits > 200.0f ? peak_nits : 1000.0f);

        ctx->device = device;
        ctx->queue = queue;
        ctx->downPipe = downPipe;
        ctx->slicePipe = slicePipe;
        ctx->texCache = texCache;
        ctx->inputPool = createBilateralPool(width, height, inFmt);
        ctx->outputPool = createBilateralPool(width, height, outFmt);
        ctx->model = model;
        ctx->ioInBuf = ioInBuf;
        ctx->ioInArray = ioInArray;
        ctx->emaAnime = (float *)calloc(kAnimeGridCount, sizeof(float));
        ctx->emaHdr = (float *)calloc(kHdrGridCount, sizeof(float));
        ctx->hasTemporal = false;
        ctx->animeBuf = [device newBufferWithLength:(size_t)kAnimeGridCount * sizeof(float)
                                            options:MTLResourceStorageModeShared];
        ctx->hdrBuf = [device newBufferWithLength:(size_t)kHdrGridCount * sizeof(float)
                                          options:MTLResourceStorageModeShared];

        // Single warmup inference to prime ANE graph
        MLDictionaryFeatureProvider *warmIn = [[MLDictionaryFeatureProvider alloc]
            initWithDictionary:@{@"input_rgb" : [MLFeatureValue featureValueWithMultiArray:ioInArray]}
                         error:nil];
        if (warmIn) {
            [model predictionFromFeatures:warmIn error:nil];
        }
        return ctx;
    }
}

void *iive_bilateral_try_acquire(int width, int height, int is_10bit, int color_mode,
                                 float strength, float base_nits, float peak_nits,
                                 const char *model_path, int *out_state) {
    if (out_state) *out_state = 0;
    bool ready = false;
    bool failed = false;
    bool shouldLaunch = false;
    @synchronized([MLModel class]) {
        ready = (gSharedBilateralModel != nil);
        failed = (gBilateralWarmState == -1);
        if (!ready && !failed && !gBilateralWarmInFlight) {
            gBilateralWarmInFlight = true;
            shouldLaunch = true;
        }
    }
    if (failed) {
        if (out_state) *out_state = -1;
        return NULL;
    }
    if (ready) {
        void *ctx = iive_bilateral_create(width, height, is_10bit, color_mode,
                                          strength, base_nits, peak_nits, model_path);
        if (out_state) *out_state = ctx ? 1 : -1;
        return ctx;
    }
    if (shouldLaunch) {
        NSString *pathCopy = (model_path && model_path[0]) ? [NSString stringWithUTF8String:model_path] : nil;
        dispatch_async(bilateralWarmQueue(), ^{
            @autoreleasepool {
                MLModel *m = loadSharedBilateralModel(pathCopy ? pathCopy.UTF8String : NULL);
                @synchronized([MLModel class]) {
                    gBilateralWarmState = m ? 1 : -1;
                    gBilateralWarmInFlight = false;
                }
            }
        });
    }
    if (out_state) *out_state = 0;
    return NULL;
}

bool iive_bilateral_accepts_left_chroma(void *handle) {
    (void)handle;
    return true;
}

void iive_bilateral_set_params(void *handle, float strength, float base_nits, float peak_nits) {
    if (!handle) return;
    BilateralContext *ctx = (BilateralContext *)handle;
    if (strength >= 0.0f && strength <= 2.0f) atomic_store(&ctx->strength, strength);
    if (base_nits >= 60.0f && base_nits <= 400.0f) atomic_store(&ctx->base_nits, base_nits);
    if (peak_nits >= 200.0f && peak_nits <= 4000.0f) atomic_store(&ctx->peak_nits, peak_nits);
}

void iive_bilateral_reset_temporal(void *handle) {
    if (!handle) return;
    BilateralContext *ctx = (BilateralContext *)handle;
    ctx->hasTemporal = false;
}

CVPixelBufferRef iive_bilateral_input(void *handle) {
    if (!handle) return NULL;
    BilateralContext *ctx = (BilateralContext *)handle;
    CVPixelBufferRef buf = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, ctx->inputPool, &buf) != kCVReturnSuccess) {
        return NULL;
    }
    return buf;
}

CVPixelBufferRef iive_bilateral_process_split(void *handle, CVPixelBufferRef current, float split) {
    @autoreleasepool {
        if (!handle || !current) return NULL;
        BilateralContext *ctx = (BilateralContext *)handle;
        uint64_t tStart = mach_absolute_time();

        OSType srcFmt = CVPixelBufferGetPixelFormatType(current);
        bool srcIs10bit = (srcFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                           srcFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
        bool dstIs10bit = (ctx->color_mode == 2 || ctx->color_mode == 3) ? true : (ctx->is_10bit != 0);
        uint32_t matrixCode = detectBilateralMatrixCode(current, srcIs10bit);
        bool leftChroma = detectBilateralLeftChroma(current, srcIs10bit);

        CVPixelBufferRef outBuf = NULL;
        if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, ctx->outputPool, &outBuf) != kCVReturnSuccess || !outBuf) {
            return NULL;
        }

        // Propagate source color metadata first so sRGB/Display P3/BT.601 tags survive SDR mode,
        // then stamp explicit output matrix/chroma layout (or BT.2020 PQ in HDR modes).
        CVBufferPropagateAttachments(current, outBuf);
        if (ctx->color_mode == 2 || ctx->color_mode == 3) {
            CVBufferSetAttachment(outBuf, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(outBuf, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(outBuf, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, kCVAttachmentMode_ShouldPropagate);
        } else {
            CFStringRef matKey = (matrixCode == 0) ? kCVImageBufferYCbCrMatrix_ITU_R_601_4
                               : (matrixCode == 2) ? kCVImageBufferYCbCrMatrix_ITU_R_2020
                                                   : kCVImageBufferYCbCrMatrix_ITU_R_709_2;
            CVBufferSetAttachment(outBuf, kCVImageBufferYCbCrMatrixKey, matKey, kCVAttachmentMode_ShouldPropagate);
            if (!CVBufferHasAttachment(outBuf, kCVImageBufferColorPrimariesKey)) {
                CFStringRef primKey = (matrixCode == 2) ? kCVImageBufferColorPrimaries_ITU_R_2020
                                                        : kCVImageBufferColorPrimaries_ITU_R_709_2;
                CVBufferSetAttachment(outBuf, kCVImageBufferColorPrimariesKey, primKey, kCVAttachmentMode_ShouldPropagate);
            }
            if (!CVBufferHasAttachment(outBuf, kCVImageBufferTransferFunctionKey)) {
                CVBufferSetAttachment(outBuf, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
            }
        }
        CFStringRef chromaKey = leftChroma ? kCVImageBufferChromaLocation_Left : kCVImageBufferChromaLocation_Center;
        CVBufferSetAttachment(outBuf, kCVImageBufferChromaLocationTopFieldKey, chromaKey, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(outBuf, kCVImageBufferChromaLocationBottomFieldKey, chromaKey, kCVAttachmentMode_ShouldPropagate);

        CVMetalTextureRef srcYRef = NULL, srcUVRef = NULL, ioInRef = NULL;
        CVMetalTextureRef dstYRef = NULL, dstUVRef = NULL;

        MTLPixelFormat srcYFmt = srcIs10bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
        MTLPixelFormat srcUVFmt = srcIs10bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
        MTLPixelFormat dstYFmt = dstIs10bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
        MTLPixelFormat dstUVFmt = dstIs10bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;

        id<MTLTexture> srcYTex = makePlaneTexture(ctx->texCache, current, 0, srcYFmt, &srcYRef);
        id<MTLTexture> srcUVTex = makePlaneTexture(ctx->texCache, current, 1, srcUVFmt, &srcUVRef);
        id<MTLTexture> dstYTex = makePlaneTexture(ctx->texCache, outBuf, 0, dstYFmt, &dstYRef);
        id<MTLTexture> dstUVTex = makePlaneTexture(ctx->texCache, outBuf, 1, dstUVFmt, &dstUVRef);

        CVReturn rcIn = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, ctx->texCache, ctx->ioInBuf, NULL,
            MTLPixelFormatR16Float, kBilateralInW, 3 * kBilateralInH, 0, &ioInRef);
        id<MTLTexture> ioInTex = (rcIn == kCVReturnSuccess && ioInRef) ? CVMetalTextureGetTexture(ioInRef) : nil;

        if (!srcYTex || !srcUVTex || !dstYTex || !dstUVTex || !ioInTex) {
            if (srcYRef) CFRelease(srcYRef);
            if (srcUVRef) CFRelease(srcUVRef);
            if (dstYRef) CFRelease(dstYRef);
            if (dstUVRef) CFRelease(dstUVRef);
            if (ioInRef) CFRelease(ioInRef);
            CVPixelBufferRelease(outBuf);
            return NULL;
        }

        // Pass 1: GPU Downsample to 256x144 planar FP16 RGB
        struct {
            uint32_t srcW, srcH, matrixCode, leftChroma, is10bit;
        } downP = {
            (uint32_t)ctx->width, (uint32_t)ctx->height, matrixCode, leftChroma ? 1u : 0u, srcIs10bit ? 1u : 0u
        };

        id<MTLCommandBuffer> cb1 = [ctx->queue commandBuffer];
        id<MTLComputeCommandEncoder> enc1 = [cb1 computeCommandEncoder];
        [enc1 setComputePipelineState:ctx->downPipe];
        [enc1 setTexture:srcYTex atIndex:0];
        [enc1 setTexture:srcUVTex atIndex:1];
        [enc1 setTexture:ioInTex atIndex:2];
        [enc1 setBytes:&downP length:sizeof(downP) atIndex:0];
        [enc1 dispatchThreads:MTLSizeMake(kBilateralInW, kBilateralInH, 1)
        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc1 endEncoding];
        [cb1 commit];
        [cb1 waitUntilCompleted];

        // Pass 2: ANE Core ML Bilateral Grid Inference (< 1.2ms)
        uint64_t tAneStart = mach_absolute_time();
        NSError *predErr = nil;
        MLDictionaryFeatureProvider *featIn = [[MLDictionaryFeatureProvider alloc]
            initWithDictionary:@{@"input_rgb" : [MLFeatureValue featureValueWithMultiArray:ctx->ioInArray]}
                         error:&predErr];
        id<MLFeatureProvider> predOut = featIn ? [ctx->model predictionFromFeatures:featIn error:&predErr] : nil;
        uint64_t tAneEnd = mach_absolute_time();

        if (!predOut) {
            if (srcYRef) CFRelease(srcYRef);
            if (srcUVRef) CFRelease(srcUVRef);
            if (dstYRef) CFRelease(dstYRef);
            if (dstUVRef) CFRelease(dstUVRef);
            if (ioInRef) CFRelease(ioInRef);
            CVPixelBufferRelease(outBuf);
            return NULL;
        }

        MLMultiArray *animeArr = [predOut featureValueForName:@"anime_grid"].multiArrayValue;
        MLMultiArray *hdrArr = [predOut featureValueForName:@"hdr_grid"].multiArrayValue;

        float *gpuAnime = (float *)ctx->animeBuf.contents;
        float *gpuHdr = (float *)ctx->hdrBuf.contents;
        extractMultiArrayToFloat(animeArr, gpuAnime, kAnimeGridCount);
        extractMultiArrayToFloat(hdrArr, gpuHdr, kHdrGridCount);

        // Temporal EMA smoothing (alpha=0.25) with scene-cut L1 snap
        if (!ctx->hasTemporal) {
            memcpy(ctx->emaAnime, gpuAnime, (size_t)kAnimeGridCount * sizeof(float));
            memcpy(ctx->emaHdr, gpuHdr, (size_t)kHdrGridCount * sizeof(float));
            ctx->hasTemporal = true;
        } else {
            double diffHdr = 0.0;
            for (int i = 0; i < kHdrGridCount; ++i) diffHdr += fabs((double)gpuHdr[i] - (double)ctx->emaHdr[i]);
            diffHdr /= (double)kHdrGridCount;

            double diffAnime = 0.0;
            for (int i = 0; i < kAnimeGridCount; i += 4) diffAnime += fabs((double)gpuAnime[i] - (double)ctx->emaAnime[i]);
            diffAnime /= (double)(kAnimeGridCount / 4);

            const float alpha = (diffHdr > 0.14 || diffAnime > 0.05) ? 1.0f : 0.25f;
            const float oneMinus = 1.0f - alpha;
            for (int i = 0; i < kAnimeGridCount; ++i) {
                ctx->emaAnime[i] = oneMinus * ctx->emaAnime[i] + alpha * gpuAnime[i];
                gpuAnime[i] = ctx->emaAnime[i];
            }
            for (int i = 0; i < kHdrGridCount; ++i) {
                ctx->emaHdr[i] = oneMinus * ctx->emaHdr[i] + alpha * gpuHdr[i];
                gpuHdr[i] = ctx->emaHdr[i];
            }
        }

        // Pass 3: Full-res trilinear bilateral grid slice + BT.2020 PQ / SDR write
        uint32_t splitX = 0;
        if (split > 0.001f && split < 0.999f) {
            int sx = (int)llroundf(split * (float)ctx->width) & ~1;
            if (sx < 2) sx = 2;
            if (sx > ctx->width - 2) sx = (ctx->width - 2) & ~1;
            splitX = (uint32_t)sx;
        }

        struct {
            uint32_t width, height, srcMatrixCode, srcLeftChroma, srcIs10bit, dstIs10bit, colorMode, splitX;
            float strength, baseNits, peakNits;
        } sliceP = {
            (uint32_t)ctx->width, (uint32_t)ctx->height,
            matrixCode, leftChroma ? 1u : 0u,
            srcIs10bit ? 1u : 0u, dstIs10bit ? 1u : 0u,
            (uint32_t)ctx->color_mode, splitX,
            atomic_load(&ctx->strength),
            atomic_load(&ctx->base_nits),
            atomic_load(&ctx->peak_nits)
        };

        id<MTLCommandBuffer> cb2 = [ctx->queue commandBuffer];
        id<MTLComputeCommandEncoder> enc2 = [cb2 computeCommandEncoder];
        [enc2 setComputePipelineState:ctx->slicePipe];
        [enc2 setTexture:srcYTex atIndex:0];
        [enc2 setTexture:srcUVTex atIndex:1];
        [enc2 setTexture:dstYTex atIndex:2];
        [enc2 setTexture:dstUVTex atIndex:3];
        [enc2 setBuffer:ctx->animeBuf offset:0 atIndex:0];
        [enc2 setBuffer:ctx->hdrBuf offset:0 atIndex:1];
        [enc2 setBytes:&sliceP length:sizeof(sliceP) atIndex:2];
        [enc2 dispatchThreads:MTLSizeMake((ctx->width + 1) / 2, (ctx->height + 1) / 2, 1)
        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc2 endEncoding];
        [cb2 commit];
        [cb2 waitUntilCompleted];

        uint64_t tEnd = mach_absolute_time();
        ctx->last_gpu_ms = machTimeToMs(tAneEnd - tAneStart);
        ctx->last_wait_ms = machTimeToMs(tEnd - tStart);
        ctx->processed_frames++;
        if ((ctx->processed_frames & 31) == 0 && ctx->texCache) {
            CVMetalTextureCacheFlush(ctx->texCache, 0);
        }

        CFRelease(srcYRef);
        CFRelease(srcUVRef);
        CFRelease(dstYRef);
        CFRelease(dstUVRef);
        CFRelease(ioInRef);
        return outBuf;
    }
}

int iive_bilateral_timing(void *handle, double *gpu_ms, double *wait_ms) {
    if (!handle) return 0;
    BilateralContext *ctx = (BilateralContext *)handle;
    if (gpu_ms) *gpu_ms = ctx->last_gpu_ms;
    if (wait_ms) *wait_ms = ctx->last_wait_ms;
    return 1;
}

void iive_bilateral_trim(void *handle) {
    if (!handle) return;
    BilateralContext *ctx = (BilateralContext *)handle;
    if (ctx->texCache) CVMetalTextureCacheFlush(ctx->texCache, 0);
    if (ctx->inputPool) CVPixelBufferPoolFlush(ctx->inputPool, kCVPixelBufferPoolFlushExcessBuffers);
    if (ctx->outputPool) CVPixelBufferPoolFlush(ctx->outputPool, kCVPixelBufferPoolFlushExcessBuffers);
}

void iive_bilateral_destroy(void *handle) {
    if (!handle) return;
    BilateralContext *ctx = (BilateralContext *)handle;
    if (ctx->texCache) CFRelease(ctx->texCache);
    if (ctx->inputPool) CVPixelBufferPoolRelease(ctx->inputPool);
    if (ctx->outputPool) CVPixelBufferPoolRelease(ctx->outputPool);
    if (ctx->ioInBuf) CVPixelBufferRelease(ctx->ioInBuf);
    free(ctx->emaAnime);
    free(ctx->emaHdr);
    ctx->ioInArray = nil;
    ctx->model = nil;
    ctx->animeBuf = nil;
    ctx->hdrBuf = nil;
    ctx->downPipe = nil;
    ctx->slicePipe = nil;
    ctx->queue = nil;
    ctx->device = nil;
    free(ctx);
}
