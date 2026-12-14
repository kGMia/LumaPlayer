// SPDX-License-Identifier: GPL-3.0-or-later
// Native enhancement pipeline pixel-level GPU regression smoke test (<5s).
// Validates:
//   1. 8-bit BT.709 NV12 (420v) & 10-bit BT.2020 PQ P010 (x420) PSNR > 42 dB
//   2. Zero chroma half-pixel shift (< 0.25 UV texel centroid error)
//   3. GPU zero-lock split=0.5 left/right pixel consistency across:
//      - RIFE FI (NV12 & P010)
//      - Apple FI (NV12 low-latency & P010 FRC)
//      - MetalFX Spatial SR (NV12 & P010)
//      - FSRCNNX8 SR + Pre-Scale origSource (NV12 & P010)
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import "IIVERIFE.h"
#import "IIVEApple.h"
#import "IIVEFSR.h"

static int g_failures = 0;

static void check_cond(BOOL ok, const char *name, const char *detail) {
    if (ok) {
        printf("  [PASS] %-44s %s\n", name, detail);
    } else {
        printf("  [FAIL] %-44s %s\n", name, detail);
        g_failures++;
    }
}

static CVPixelBufferRef make_pattern_buffer(int w, int h, BOOL is10Bit, int shiftX) {
    OSType fmt = is10Bit
        ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    NSDictionary *attrs = @{
        (NSString *)kCVPixelBufferWidthKey: @(w),
        (NSString *)kCVPixelBufferHeightKey: @(h),
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(fmt),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess || !pb) {
        return NULL;
    }
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey,
                          is10Bit ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey,
                          is10Bit ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                          is10Bit ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey,
                          kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey,
                          kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);

    CVPixelBufferLockBaseAddress(pb, 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    int uvW = w / 2, uvH = h / 2;

    // Synthesize strictly in-gamut RGB [0.16, 0.86] with a sharp vertical color & luma step
    // at w/4 and 3w/4, then encode to exact centered 4:2:0 BT.709 (NV12) or BT.2020 (P010).
    const double kr = is10Bit ? 0.262700 : 0.212600;
    const double kg = is10Bit ? 0.678000 : 0.715200;
    const double kb = is10Bit ? 0.059300 : 0.072200;
    const double cbScale = 0.5 / (1.0 - kb);
    const double crScale = 0.5 / (1.0 - kr);

    uint8_t *yBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    uint8_t *uvBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);

    for (int by = 0; by < uvH; by++) {
        for (int bx = 0; bx < uvW; bx++) {
            double cbAcc = 0.0, crAcc = 0.0;
            for (int dy = 0; dy < 2; dy++) {
                int y = by * 2 + dy;
                double gy = (double)y / (double)(h - 1);
                for (int dx = 0; dx < 2; dx++) {
                    int x = bx * 2 + dx;
                    int sx = (x + shiftX + w) % w;
                    double gx = (double)sx / (double)(w - 1);
                    BOOL inside = (sx >= w / 4 && sx < (3 * w) / 4);
                    BOOL midBand = (by >= uvH / 4 && by < (3 * uvH) / 4);
                    double r = (inside ? 0.22 : 0.30) + 0.24 * gx + (midBand ? 0.04 : 0.0);
                    double g = (inside ? 0.46 : 0.22) + 0.22 * gx + 0.14 * gy;
                    double b = (inside ? 0.62 : 0.16) + 0.20 * gx;
                    double yLin = kr * r + kg * g + kb * b;
                    double cbLin = (b - yLin) * cbScale;
                    double crLin = (r - yLin) * crScale;
                    cbAcc += cbLin;
                    crAcc += crLin;
                    if (!is10Bit) {
                        int qY = (int)llround(16.0 + fmin(1.0, fmax(0.0, yLin)) * 219.0);
                        yBase[y * yStride + x] = (uint8_t)qY;
                    } else {
                        int cY = (int)llround(64.0 + fmin(1.0, fmax(0.0, yLin)) * 876.0);
                        ((uint16_t *)(yBase + y * yStride))[x] = (uint16_t)(cY << 6);
                    }
                }
            }
            double cbAvg = fmin(0.5, fmax(-0.5, 0.25 * cbAcc));
            double crAvg = fmin(0.5, fmax(-0.5, 0.25 * crAcc));
            if (!is10Bit) {
                uint8_t *uvRow = uvBase + by * uvStride;
                uvRow[bx * 2]     = (uint8_t)llround(128.0 + cbAvg * 224.0);
                uvRow[bx * 2 + 1] = (uint8_t)llround(128.0 + crAvg * 224.0);
            } else {
                uint16_t *uvRow = (uint16_t *)(uvBase + by * uvStride);
                int cCb = (int)llround(512.0 + cbAvg * 896.0);
                int cCr = (int)llround(512.0 + crAvg * 896.0);
                uvRow[bx * 2]     = (uint16_t)(cCb << 6);
                uvRow[bx * 2 + 1] = (uint16_t)(cCr << 6);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}

typedef struct {
    double psnrY;
    double psnrUV;
    double maxDiffY;
    double maxDiffUV;
} DiffMetrics;

static DiffMetrics compare_region(CVPixelBufferRef a, CVPixelBufferRef b, int x0, int x1, int margin) {
    DiffMetrics m = { 99.0, 99.0, 0.0, 0.0 };
    OSType fmt = CVPixelBufferGetPixelFormatType(a);
    BOOL is10Bit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    int h = (int)CVPixelBufferGetHeight(a);
    int rx0 = x0 + margin;
    int rx1 = x1 - margin;
    int ry0 = margin;
    int ry1 = h - margin;
    if (rx0 >= rx1 || ry0 >= ry1) return m;

    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    size_t ayS = CVPixelBufferGetBytesPerRowOfPlane(a, 0);
    size_t byS = CVPixelBufferGetBytesPerRowOfPlane(b, 0);
    size_t auvS = CVPixelBufferGetBytesPerRowOfPlane(a, 1);
    size_t buvS = CVPixelBufferGetBytesPerRowOfPlane(b, 1);
    const uint8_t *ayB = CVPixelBufferGetBaseAddressOfPlane(a, 0);
    const uint8_t *byB = CVPixelBufferGetBaseAddressOfPlane(b, 0);
    const uint8_t *auvB = CVPixelBufferGetBaseAddressOfPlane(a, 1);
    const uint8_t *buvB = CVPixelBufferGetBaseAddressOfPlane(b, 1);

    double maxVal = is10Bit ? 1023.0 : 255.0;
    double mseY = 0.0, mseUV = 0.0;
    int64_t cntY = 0, cntUV = 0;

    for (int y = ry0; y < ry1; y++) {
        for (int x = rx0; x < rx1; x++) {
            double va, vb;
            if (!is10Bit) {
                va = ayB[y * ayS + x];
                vb = byB[y * byS + x];
            } else {
                va = ((const uint16_t *)(ayB + y * ayS))[x] >> 6;
                vb = ((const uint16_t *)(byB + y * byS))[x] >> 6;
            }
            double d = fabs(va - vb);
            if (d > m.maxDiffY) m.maxDiffY = d;
            mseY += d * d;
            cntY++;
        }
    }

    int uvx0 = (rx0 + 1) / 2, uvx1 = rx1 / 2;
    int uvy0 = (ry0 + 1) / 2, uvy1 = ry1 / 2;
    for (int y = uvy0; y < uvy1; y++) {
        for (int x = uvx0; x < uvx1; x++) {
            for (int c = 0; c < 2; c++) {
                double va, vb;
                if (!is10Bit) {
                    va = auvB[y * auvS + x * 2 + c];
                    vb = buvB[y * buvS + x * 2 + c];
                } else {
                    va = ((const uint16_t *)(auvB + y * auvS))[x * 2 + c] >> 6;
                    vb = ((const uint16_t *)(buvB + y * buvS))[x * 2 + c] >> 6;
                }
                double d = fabs(va - vb);
                if (d > m.maxDiffUV) m.maxDiffUV = d;
                mseUV += d * d;
                cntUV++;
            }
        }
    }

    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);

    mseY /= fmax(1.0, (double)cntY);
    mseUV /= fmax(1.0, (double)cntUV);
    m.psnrY = (mseY < 1e-9) ? 99.0 : (10.0 * log10((maxVal * maxVal) / mseY));
    m.psnrUV = (mseUV < 1e-9) ? 99.0 : (10.0 * log10((maxVal * maxVal) / mseUV));
    return m;
}

// Measure horizontal Cb step edge centroid around expected UV column (uvW / 4).
static double measure_chroma_edge_shift(CVPixelBufferRef pb) {
    OSType fmt = CVPixelBufferGetPixelFormatType(pb);
    BOOL is10Bit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    int uvW = (int)CVPixelBufferGetWidthOfPlane(pb, 1);
    int uvH = (int)CVPixelBufferGetHeightOfPlane(pb, 1);
    int expectedEdge = uvW / 4; // transition between column (expectedEdge - 1) and expectedEdge
    double expectedPos = (double)expectedEdge - 0.5;
    int y = uvH / 2;

    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    size_t uvS = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    const uint8_t *uvB = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    double num = 0.0, den = 0.0;
    for (int x = expectedEdge - 4; x <= expectedEdge + 4; x++) {
        if (x < 0 || x + 1 >= uvW) continue;
        double v0, v1;
        if (!is10Bit) {
            v0 = uvB[y * uvS + x * 2];
            v1 = uvB[y * uvS + (x + 1) * 2];
        } else {
            v0 = ((const uint16_t *)(uvB + y * uvS))[x * 2] >> 6;
            v1 = ((const uint16_t *)(uvB + y * uvS))[(x + 1) * 2] >> 6;
        }
        double grad = fabs(v1 - v0);
        num += grad * ((double)x + 0.5);
        den += grad;
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    if (den < 1.0) return 99.0;
    return fabs((num / den) - expectedPos);
}

// Resample a centered 4:2:0 pattern onto true MPEG-2/H.264/HEVC left-sited chroma positions
// (x = 2*bx via [0.25, 0.75] from adjacent centered bins) so the physical chroma edge stays at x = w/4 - 0.5.
static void convert_buffer_to_left_sited(CVPixelBufferRef pb, BOOL is10Bit) {
    if (!pb) return;
    CVPixelBufferLockBaseAddress(pb, 0);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    uint8_t *uvBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    int uvW = (int)CVPixelBufferGetWidthOfPlane(pb, 1);
    int uvH = (int)CVPixelBufferGetHeightOfPlane(pb, 1);
    for (int by = 0; by < uvH; by++) {
        for (int bx = uvW - 1; bx >= 1; bx--) {
            if (!is10Bit) {
                uint8_t *row = uvBase + by * uvStride;
                row[bx * 2]     = (uint8_t)((3 * (int)row[bx * 2]     + (int)row[(bx - 1) * 2]     + 2) / 4);
                row[bx * 2 + 1] = (uint8_t)((3 * (int)row[bx * 2 + 1] + (int)row[(bx - 1) * 2 + 1] + 2) / 4);
            } else {
                uint16_t *row = (uint16_t *)(uvBase + by * uvStride);
                int cb = (3 * (int)(row[bx * 2] >> 6)     + (int)(row[(bx - 1) * 2] >> 6)     + 2) / 4;
                int cr = (3 * (int)(row[bx * 2 + 1] >> 6) + (int)(row[(bx - 1) * 2 + 1] >> 6) + 2) / 4;
                row[bx * 2]     = (uint16_t)(cb << 6);
                row[bx * 2 + 1] = (uint16_t)(cr << 6);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey,
                          kCVImageBufferChromaLocation_Left, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey,
                          kCVImageBufferChromaLocation_Left, kCVAttachmentMode_ShouldPropagate);
}

static CVPixelBufferRef make_left_sited_pattern_buffer(int w, int h, BOOL is10Bit, int shiftX) {
    CVPixelBufferRef pb = make_pattern_buffer(w, h, is10Bit, shiftX);
    convert_buffer_to_left_sited(pb, is10Bit);
    return pb;
}

static CVPixelBufferRef make_localized_motion_copy(CVPixelBufferRef base) {
    int w = (int)CVPixelBufferGetWidth(base);
    int h = (int)CVPixelBufferGetHeight(base);
    OSType fmt = CVPixelBufferGetPixelFormatType(base);
    BOOL is10Bit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    CVPixelBufferRef pb = make_pattern_buffer(w, h, is10Bit, 0);
    if (!pb) return NULL;
    // Perturb a localized right-side interior patch [3w/4, 7w/8) so FrameProcessor's
    // duplicate-hold bypass does not short-circuit GPU inference, while keeping [0, 3w/4)
    // (including the w/4 chroma step edge) completely stationary for PSNR & chroma shift checks.
    CVPixelBufferLockBaseAddress(pb, 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    uint8_t *yBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    int xStart = (w * 3) / 4;
    int xEnd = (w * 7) / 8;
    int yStart = h / 4;
    int yEnd = (h * 3) / 4;
    for (int y = yStart; y < yEnd; y++) {
        if (!is10Bit) {
            uint8_t *row = yBase + y * yStride;
            for (int x = xStart; x < xEnd; x++) {
                int v = (int)row[x] + (((y / 4) & 1) ? 28 : -28);
                row[x] = (uint8_t)(v < 16 ? 16 : (v > 235 ? 235 : v));
            }
        } else {
            uint16_t *row = (uint16_t *)(yBase + y * yStride);
            for (int x = xStart; x < xEnd; x++) {
                int code10 = (int)(row[x] >> 6) + (((y / 4) & 1) ? 112 : -112);
                code10 = code10 < 64 ? 64 : (code10 > 940 ? 940 : code10);
                row[x] = (uint16_t)(code10 << 6);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}

static void test_rife(BOOL is10Bit) {
    const char *tag = is10Bit ? "P010" : "NV12";
    int w = 320, h = 180;
    CVPixelBufferRef frameA = make_pattern_buffer(w, h, is10Bit, 0);
    CVPixelBufferRef frameA2 = make_localized_motion_copy(frameA);
    CVPixelBufferRef frameB = make_pattern_buffer(w, h, is10Bit, 8);
    int32_t err = 0;
    void *stream = iive_stream_create_cancellable_ex(w, h, 48, 2, 0 /* fast */, 0, NULL, NULL, &err);
    char label[96], detail[160];
    snprintf(label, sizeof(label), "RIFE %s stream create", tag);
    snprintf(detail, sizeof(detail), "err=%d", err);
    check_cond(stream != NULL, label, detail);
    if (!stream) {
        CVPixelBufferRelease(frameA);
        if (frameA2) CVPixelBufferRelease(frameA2);
        CVPixelBufferRelease(frameB);
        return;
    }

    // 1. Stationary region accuracy & chroma centering under active GPU inference (A -> A2)
    iive_stream_push_preroll_sig_split(stream, frameA, 0.0, 0, NULL, 0, 0.0f);
    double pts = 0; int32_t synth = 0;
    void *p = NULL;
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) iive_rife_release_frame(p);

    iive_stream_push_preroll_sig_split(stream, frameA2, 1.0 / 24.0, 0, NULL, 0, 0.0f);
    CVPixelBufferRef idOut = NULL;
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) {
        if (synth && !idOut) idOut = (CVPixelBufferRef)p;
        else iive_rife_release_frame(p);
    }
    if (idOut) {
        DiffMetrics m = compare_region(frameA, idOut, 0, (w * 3) / 4 - 16, 4);
        double shift = measure_chroma_edge_shift(idOut);
        snprintf(label, sizeof(label), "RIFE %s identity PSNR & chroma", tag);
        snprintf(detail, sizeof(detail), "Y=%.2fdB UV=%.2fdB uvShift=%.3fpx", m.psnrY, m.psnrUV, shift);
        check_cond(m.psnrY > 42.0 && m.psnrUV > 42.0 && shift < 0.25, label, detail);
        iive_rife_release_frame(idOut);
    } else {
        snprintf(label, sizeof(label), "RIFE %s identity output", tag);
        check_cond(NO, label, "no synthesized frame");
    }
    if (frameA2) CVPixelBufferRelease(frameA2);

    // 2. Motion pair A -> B: split=0.0 vs split=0.5
    iive_stream_reset(stream);
    iive_stream_push_preroll_sig_split(stream, frameA, 0.0, 0, NULL, 0, 0.0f);
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) iive_rife_release_frame(p);
    iive_stream_push_preroll_sig_split(stream, frameB, 1.0 / 24.0, 0, NULL, 0, 0.0f);
    CVPixelBufferRef fullOut = NULL;
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) {
        if (synth && !fullOut) fullOut = (CVPixelBufferRef)p;
        else iive_rife_release_frame(p);
    }

    iive_stream_reset(stream);
    iive_stream_push_preroll_sig_split(stream, frameA, 0.0, 0, NULL, 0, 0.5f);
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) iive_rife_release_frame(p);
    iive_stream_push_preroll_sig_split(stream, frameB, 1.0 / 24.0, 0, NULL, 0, 0.5f);
    CVPixelBufferRef splitOut = NULL;
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) {
        if (synth && !splitOut) splitOut = (CVPixelBufferRef)p;
        else iive_rife_release_frame(p);
    }

    if (fullOut && splitOut) {
        DiffMetrics leftM = compare_region(frameA, splitOut, 0, w / 2, 4);
        DiffMetrics rightM = compare_region(fullOut, splitOut, w / 2, w, 4);
        snprintf(label, sizeof(label), "RIFE %s split=0.5 left=prev right=interp", tag);
        snprintf(detail, sizeof(detail), "L(Y=%.1f/UV=%.1fdB) R(maxY=%.0f/maxUV=%.0f)",
                 leftM.psnrY, leftM.psnrUV, rightM.maxDiffY, rightM.maxDiffUV);
        check_cond(leftM.psnrY > 42.0 && leftM.psnrUV > 42.0 && rightM.maxDiffY == 0.0 && rightM.maxDiffUV == 0.0, label, detail);

        iive_stream_reset(stream);
        iive_stream_push_preroll_sig_split(stream, frameA, 0.0, 0, NULL, 0, 0.333f);
        while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) iive_rife_release_frame(p);
        iive_stream_push_preroll_sig_split(stream, frameB, 1.0 / 24.0, 0, NULL, 0, 0.333f);
        CVPixelBufferRef oddSplitOut = NULL;
        while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) {
            if (synth && !oddSplitOut) oddSplitOut = (CVPixelBufferRef)p;
            else iive_rife_release_frame(p);
        }
        if (oddSplitOut) {
            int evenSplitX = ((int)lroundf((float)w * 0.333f)) & ~1;
            DiffMetrics oddRight = compare_region(fullOut, oddSplitOut, evenSplitX, w, 0);
            snprintf(label, sizeof(label), "RIFE %s split=0.333 even-seam exact", tag);
            snprintf(detail, sizeof(detail), "splitX=%d R(maxY=%.0f/maxUV=%.0f)", evenSplitX, oddRight.maxDiffY, oddRight.maxDiffUV);
            check_cond(oddRight.maxDiffY == 0.0 && oddRight.maxDiffUV == 0.0, label, detail);
            iive_rife_release_frame(oddSplitOut);
        } else {
            snprintf(label, sizeof(label), "RIFE %s split=0.333 output", tag);
            check_cond(NO, label, "missing oddSplitOut");
        }
    } else {
        snprintf(label, sizeof(label), "RIFE %s split=0.5 outputs", tag);
        check_cond(NO, label, "missing fullOut or splitOut");
    }

    // 2b. Phase 16: verify 10-bit HLG transfer function & centered chroma attachment preservation.
    if (is10Bit) {
        iive_stream_reset(stream);
        CVPixelBufferRef hlgA = make_pattern_buffer(w, h, YES, 0);
        CVPixelBufferRef hlgB = make_pattern_buffer(w, h, YES, 8);
        if (hlgA && hlgB) {
            CVBufferSetAttachment(hlgA, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(hlgB, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, kCVAttachmentMode_ShouldPropagate);
            iive_stream_push_preroll_sig_split(stream, hlgA, 0.0, 0, NULL, 0, 0.0f);
            while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) iive_rife_release_frame(p);
            iive_stream_push_preroll_sig_split(stream, hlgB, 1.0 / 24.0, 0, NULL, 0, 0.0f);
            CVPixelBufferRef hlgOut = NULL;
            while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) {
                if (synth && !hlgOut) hlgOut = (CVPixelBufferRef)p;
                else iive_rife_release_frame(p);
            }
            if (hlgOut) {
                CFTypeRef trc = CVBufferCopyAttachment(hlgOut, kCVImageBufferTransferFunctionKey, NULL);
                CFTypeRef loc = CVBufferCopyAttachment(hlgOut, kCVImageBufferChromaLocationTopFieldKey, NULL);
                BOOL isHLG = (trc != NULL && CFEqual(trc, kCVImageBufferTransferFunction_ITU_R_2100_HLG));
                BOOL isCenter = (loc != NULL && CFEqual(loc, kCVImageBufferChromaLocation_Center));
                if (trc) CFRelease(trc);
                if (loc) CFRelease(loc);
                snprintf(label, sizeof(label), "RIFE %s HLG transfer & chroma tags", tag);
                snprintf(detail, sizeof(detail), "HLG=%d center=%d", isHLG ? 1 : 0, isCenter ? 1 : 0);
                check_cond(isHLG && isCenter, label, detail);
                iive_rife_release_frame(hlgOut);
            } else {
                snprintf(label, sizeof(label), "RIFE %s HLG transfer output", tag);
                check_cond(NO, label, "no synthesized frame");
            }
        }
        if (hlgA) CVPixelBufferRelease(hlgA);
        if (hlgB) CVPixelBufferRelease(hlgB);
    }

    // 3. Phase 4 Anime DRBA (0.70): verify zero degradation on stationary identity & clean uniform-pan split.
    iive_stream_reset(stream);
    iive_stream_set_drba(stream, 0.70f);
    CVPixelBufferRef frameA2Drba = make_localized_motion_copy(frameA);
    iive_stream_push_preroll_sig_split(stream, frameA, 0.0, 0, NULL, 0, 0.0f);
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) iive_rife_release_frame(p);
    iive_stream_push_preroll_sig_split(stream, frameA2Drba, 1.0 / 24.0, 0, NULL, 0, 0.0f);
    CVPixelBufferRef drbaIdOut = NULL;
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) {
        if (synth && !drbaIdOut) drbaIdOut = (CVPixelBufferRef)p;
        else iive_rife_release_frame(p);
    }
    if (drbaIdOut) {
        DiffMetrics m = compare_region(frameA, drbaIdOut, 0, (w * 3) / 4 - 16, 4);
        double shift = measure_chroma_edge_shift(drbaIdOut);
        snprintf(label, sizeof(label), "RIFE %s DRBA=0.70 identity PSNR & chroma", tag);
        snprintf(detail, sizeof(detail), "Y=%.2fdB UV=%.2fdB uvShift=%.3fpx", m.psnrY, m.psnrUV, shift);
        check_cond(m.psnrY > 42.0 && m.psnrUV > 42.0 && shift < 0.25, label, detail);
        iive_rife_release_frame(drbaIdOut);
    } else {
        snprintf(label, sizeof(label), "RIFE %s DRBA=0.70 identity output", tag);
        check_cond(NO, label, "no synthesized frame");
    }
    if (frameA2Drba) CVPixelBufferRelease(frameA2Drba);

    iive_stream_reset(stream);
    iive_stream_push_preroll_sig_split(stream, frameA, 0.0, 0, NULL, 0, 0.5f);
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) iive_rife_release_frame(p);
    iive_stream_push_preroll_sig_split(stream, frameB, 1.0 / 24.0, 0, NULL, 0, 0.5f);
    CVPixelBufferRef drbaSplitOut = NULL;
    while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) {
        if (synth && !drbaSplitOut) drbaSplitOut = (CVPixelBufferRef)p;
        else iive_rife_release_frame(p);
    }
    if (drbaSplitOut && fullOut) {
        DiffMetrics leftM = compare_region(frameA, drbaSplitOut, 0, w / 2, 4);
        DiffMetrics panM = compare_region(fullOut, drbaSplitOut, w / 2, w, 4);
        snprintf(label, sizeof(label), "RIFE %s DRBA=0.70 pan split=0.5 consistency", tag);
        snprintf(detail, sizeof(detail), "L(Y=%.1f/UV=%.1fdB) PanRight(Y=%.1f/UV=%.1fdB)",
                 leftM.psnrY, leftM.psnrUV, panM.psnrY, panM.psnrUV);
        check_cond(leftM.psnrY > 42.0 && leftM.psnrUV > 42.0 && panM.psnrY > 28.0 && panM.psnrUV > 32.0, label, detail);
    } else {
        snprintf(label, sizeof(label), "RIFE %s DRBA=0.70 pan split output", tag);
        check_cond(NO, label, "missing drbaSplitOut");
    }
    if (drbaSplitOut) iive_rife_release_frame(drbaSplitOut);
    iive_stream_set_drba(stream, 0.0f);

    // 3b. Phase 12: verify left-sited 4:2:0 chroma phase alignment through RIFE (NV12 & P010).
    iive_stream_reset(stream);
    CVPixelBufferRef leftA = make_left_sited_pattern_buffer(w, h, is10Bit, 0);
    CVPixelBufferRef leftA2 = make_localized_motion_copy(frameA);
    convert_buffer_to_left_sited(leftA2, is10Bit);
    if (leftA && leftA2) {
        iive_stream_push_preroll_sig_split(stream, leftA, 0.0, 0, NULL, 0, 0.0f);
        while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) iive_rife_release_frame(p);
        iive_stream_push_preroll_sig_split(stream, leftA2, 1.0 / 24.0, 0, NULL, 0, 0.0f);
        CVPixelBufferRef leftOut = NULL;
        while ((p = iive_stream_pop(stream, &pts, &synth)) != NULL) {
            if (synth && !leftOut) leftOut = (CVPixelBufferRef)p;
            else iive_rife_release_frame(p);
        }
        if (leftOut) {
            DiffMetrics lm = compare_region(frameA, leftOut, 0, (w * 3) / 4 - 16, 4);
            double leftShift = measure_chroma_edge_shift(leftOut);
            snprintf(label, sizeof(label), "RIFE %s left-sited chroma phase", tag);
            snprintf(detail, sizeof(detail), "Y=%.2fdB UV=%.2fdB uvShift=%.3fpx", lm.psnrY, lm.psnrUV, leftShift);
            check_cond(lm.psnrY > 42.0 && lm.psnrUV > 40.0 && leftShift < 0.25, label, detail);
            iive_rife_release_frame(leftOut);
        } else {
            snprintf(label, sizeof(label), "RIFE %s left-sited output", tag);
            check_cond(NO, label, "no synthesized frame");
        }
    }
    if (leftA) CVPixelBufferRelease(leftA);
    if (leftA2) CVPixelBufferRelease(leftA2);

    if (fullOut) iive_rife_release_frame(fullOut);
    if (splitOut) iive_rife_release_frame(splitOut);
    iive_stream_destroy(stream);

    // 4. Phase 6: 4x multi-timestep (t=0.25, 0.50, 0.75) + DRBA=0.70 regression check.
    int32_t err4 = 0;
    void *stream4 = iive_stream_create_cancellable_ex(w, h, 96, 4, 0 /* fast */, 0, NULL, NULL, &err4);
    snprintf(label, sizeof(label), "RIFE %s 4x+DRBA stream create", tag);
    snprintf(detail, sizeof(detail), "err=%d", err4);
    check_cond(stream4 != NULL, label, detail);
    if (stream4) {
        iive_stream_set_drba(stream4, 0.70f);
        CVPixelBufferRef frameA2_4x = make_localized_motion_copy(frameA);
        iive_stream_push_preroll_sig_split(stream4, frameA, 0.0, 0, NULL, 0, 0.0f);
        while ((p = iive_stream_pop(stream4, &pts, &synth)) != NULL) iive_rife_release_frame(p);
        int32_t pushed4 = iive_stream_push_preroll_sig_split(stream4, frameA2_4x, 1.0 / 24.0, 0, NULL, 0, 0.0f);
        int synthCount = 0;
        double minY = 999.0, minUV = 999.0, maxShift = 0.0;
        while ((p = iive_stream_pop(stream4, &pts, &synth)) != NULL) {
            if (synth) {
                synthCount++;
                DiffMetrics m = compare_region(frameA, (CVPixelBufferRef)p, 0, (w * 3) / 4 - 16, 4);
                double sh = measure_chroma_edge_shift((CVPixelBufferRef)p);
                if (m.psnrY < minY) minY = m.psnrY;
                if (m.psnrUV < minUV) minUV = m.psnrUV;
                if (sh > maxShift) maxShift = sh;
            }
            iive_rife_release_frame(p);
        }
        snprintf(label, sizeof(label), "RIFE %s 4x+DRBA=0.70 3 timesteps PSNR", tag);
        snprintf(detail, sizeof(detail), "pushed=%d synth=%d minY=%.2fdB minUV=%.2fdB maxShift=%.3fpx",
                 pushed4, synthCount, minY, minUV, maxShift);
        check_cond(pushed4 > 0 && synthCount == 3 && minY > 42.0 && minUV > 42.0 && maxShift < 0.25, label, detail);
        if (frameA2_4x) CVPixelBufferRelease(frameA2_4x);
        iive_stream_destroy(stream4);
    }

    CVPixelBufferRelease(frameA);
    CVPixelBufferRelease(frameB);
}

static void test_apple_fi(BOOL is10Bit, int quality) {
    const char *tag = is10Bit ? "P010-FRC" : (quality > 0 ? "NV12-FRC" : "NV12-LL");
    int w = 320, h = 180;
    CVPixelBufferRef frameA = make_pattern_buffer(w, h, is10Bit, 0);
    CVPixelBufferRef frameB = make_pattern_buffer(w, h, is10Bit, 8);
    void *eng = iive_apple_create_fi_hdr(w, h, 2, quality, is10Bit ? 1 : 0);
    char label[96], detail[160];
    snprintf(label, sizeof(label), "AppleFI %s create", tag);
    check_cond(eng != NULL, label, eng ? "ok" : "null");
    if (!eng) { CVPixelBufferRelease(frameA); CVPixelBufferRelease(frameB); return; }

    // VTLowLatencyFrameInterpolation (quality == 0) runs Apple's closed-source ANE NV12 DAG,
    // which exhibits a fixed ~0.5 UV-texel internal downsampler siting offset; our RGBA16F
    // single-CB FRC shaders (quality >= 1) must stay strictly centered (< 0.20 UV texel).
    double maxAllowedShift = (quality == 0 && !is10Bit) ? 0.55 : 0.20;
    CVPixelBufferRef idOut = NULL;
    int gotId = iive_apple_process_fi_split(eng, frameA, frameA, 1.0 / 24.0, 0.0, true, 0.0f, &idOut, 1);
    if (gotId == 1 && idOut) {
        DiffMetrics m = compare_region(frameA, idOut, 0, w, 4);
        double shift = measure_chroma_edge_shift(idOut);
        snprintf(label, sizeof(label), "AppleFI %s identity PSNR & chroma", tag);
        snprintf(detail, sizeof(detail), "Y=%.2fdB UV=%.2fdB uvShift=%.3fpx", m.psnrY, m.psnrUV, shift);
        check_cond(m.psnrY > 42.0 && m.psnrUV > 42.0 && shift < maxAllowedShift, label, detail);
        CVPixelBufferRelease(idOut);
    } else {
        snprintf(label, sizeof(label), "AppleFI %s identity", tag);
        check_cond(NO, label, "got != 1");
    }

    CVPixelBufferRef fullOut = NULL, splitOut = NULL;
    int g0 = iive_apple_process_fi_split(eng, frameB, frameA, 1.0 / 24.0, 0.0, true, 0.0f, &fullOut, 1);
    int g1 = iive_apple_process_fi_split(eng, frameB, frameA, 1.0 / 24.0, 0.0, true, 0.5f, &splitOut, 1);
    if (g0 == 1 && g1 == 1 && fullOut && splitOut) {
        DiffMetrics leftM = compare_region(frameA, splitOut, 0, w / 2, 4);
        DiffMetrics rightM = compare_region(fullOut, splitOut, w / 2, w, 4);
        snprintf(label, sizeof(label), "AppleFI %s split=0.5 left=prev right=interp", tag);
        snprintf(detail, sizeof(detail), "L(Y=%.1f/UV=%.1fdB) R(maxY=%.0f/maxUV=%.0f)",
                 leftM.psnrY, leftM.psnrUV, rightM.maxDiffY, rightM.maxDiffUV);
        check_cond(leftM.psnrY > 42.0 && leftM.psnrUV > 42.0 && rightM.maxDiffY <= 1.0 && rightM.maxDiffUV <= 1.0, label, detail);
    } else {
        snprintf(label, sizeof(label), "AppleFI %s split=0.5", tag);
        check_cond(NO, label, "process failed");
    }
    if (fullOut) CVPixelBufferRelease(fullOut);
    if (splitOut) CVPixelBufferRelease(splitOut);

    // Phase 13: verify left-sited 4:2:0 chroma phase alignment on Apple FRC (NV12 & P010).
    if (quality > 0) {
        CVPixelBufferRef leftA = make_left_sited_pattern_buffer(w, h, is10Bit, 0);
        if (leftA) {
            CVPixelBufferRef leftOut = NULL;
            int gL = iive_apple_process_fi_split(eng, leftA, leftA, 1.0 / 24.0, 0.0, true, 0.0f, &leftOut, 1);
            if (gL == 1 && leftOut) {
                DiffMetrics lm = compare_region(frameA, leftOut, 0, w, 4);
                double leftShift = measure_chroma_edge_shift(leftOut);
                snprintf(label, sizeof(label), "AppleFI %s left-sited chroma phase", tag);
                snprintf(detail, sizeof(detail), "Y=%.2fdB UV=%.2fdB uvShift=%.3fpx", lm.psnrY, lm.psnrUV, leftShift);
                check_cond(lm.psnrY > 42.0 && lm.psnrUV > 40.0 && leftShift < 0.25, label, detail);
                CVPixelBufferRelease(leftOut);
            } else {
                snprintf(label, sizeof(label), "AppleFI %s left-sited output", tag);
                check_cond(NO, label, "got != 1");
            }
            CVPixelBufferRelease(leftA);
        }
    }

    iive_apple_destroy(eng);
    CVPixelBufferRelease(frameA);
    CVPixelBufferRelease(frameB);
}

static void test_metalfx(BOOL is10Bit) {
    const char *tag = is10Bit ? "P010" : "NV12";
    int w = 160, h = 90;
    CVPixelBufferRef src = make_pattern_buffer(w, h, is10Bit, 0);
    void *eng = iive_apple_create_metalfx(w, h, 2.0f, is10Bit ? 1 : 0);
    char label[96], detail[160];
    snprintf(label, sizeof(label), "MetalFX %s create", tag);
    check_cond(eng != NULL, label, eng ? "ok" : "null");
    if (!eng) { CVPixelBufferRelease(src); return; }

    CVPixelBufferRef fullOut = iive_apple_process_split(eng, src, 0.0f);
    CVPixelBufferRef splitOut = iive_apple_process_split(eng, src, 0.5f);
    CVPixelBufferRef oddSplitOut = iive_apple_process_split(eng, src, 0.333f);
    if (fullOut && splitOut && oddSplitOut) {
        int outW = (int)CVPixelBufferGetWidth(fullOut);
        DiffMetrics rightM = compare_region(fullOut, splitOut, outW / 2, outW, 4);
        double shift = measure_chroma_edge_shift(fullOut);
        snprintf(label, sizeof(label), "MetalFX %s split=0.5 right-exact & chroma", tag);
        snprintf(detail, sizeof(detail), "R(maxY=%.0f/maxUV=%.0f) uvShift=%.3fpx", rightM.maxDiffY, rightM.maxDiffUV, shift);
        check_cond(rightM.maxDiffY == 0.0 && rightM.maxDiffUV == 0.0 && shift < 0.25, label, detail);

        int evenSplitX = ((int)lroundf((float)outW * 0.333f)) & ~1;
        DiffMetrics oddRight = compare_region(fullOut, oddSplitOut, evenSplitX, outW, 0);
        snprintf(label, sizeof(label), "MetalFX %s split=0.333 even-seam exact", tag);
        snprintf(detail, sizeof(detail), "splitX=%d R(maxY=%.0f/maxUV=%.0f)", evenSplitX, oddRight.maxDiffY, oddRight.maxDiffUV);
        check_cond(oddRight.maxDiffY == 0.0 && oddRight.maxDiffUV == 0.0, label, detail);
    } else {
        snprintf(label, sizeof(label), "MetalFX %s outputs", tag);
        check_cond(NO, label, "null output");
    }
    if (fullOut) CVPixelBufferRelease(fullOut);
    if (splitOut) CVPixelBufferRelease(splitOut);
    if (oddSplitOut) CVPixelBufferRelease(oddSplitOut);

    // Phase 11: verify MPEG-2/H.264/HEVC left-sited 4:2:0 chroma phase alignment through MetalFX.
    CVPixelBufferRef leftSrc = make_left_sited_pattern_buffer(w, h, is10Bit, 0);
    if (leftSrc) {
        CVPixelBufferRef leftOut = iive_apple_process_split(eng, leftSrc, 0.0f);
        if (leftOut) {
            double leftShift = measure_chroma_edge_shift(leftOut);
            snprintf(label, sizeof(label), "MetalFX %s left-sited chroma phase", tag);
            snprintf(detail, sizeof(detail), "uvShift=%.3fpx", leftShift);
            check_cond(leftShift < 0.25, label, detail);
            CVPixelBufferRelease(leftOut);
        } else {
            snprintf(label, sizeof(label), "MetalFX %s left-sited output", tag);
            check_cond(NO, label, "null output");
        }
        CVPixelBufferRelease(leftSrc);
    }

    iive_apple_destroy(eng);
    CVPixelBufferRelease(src);
}

static void test_fsrcnnx(BOOL is10Bit) {
    const char *tag = is10Bit ? "P010" : "NV12";
    int w = 160, h = 90;
    CVPixelBufferRef srcSmall = make_pattern_buffer(w, h, is10Bit, 0);
    CVPixelBufferRef origFull = make_pattern_buffer(w * 2, h * 2, is10Bit, 0);
    void *eng = iive_fsr_create(w, h, 8);
    char label[96], detail[160];
    snprintf(label, sizeof(label), "FSRCNNX8 %s create", tag);
    check_cond(eng != NULL, label, eng ? "ok" : "null");
    if (!eng) { CVPixelBufferRelease(srcSmall); CVPixelBufferRelease(origFull); return; }

    CVPixelBufferRef fullOut = (CVPixelBufferRef)iive_fsr_process_split(eng, srcSmall, 0, 0.0f);
    CVPixelBufferRef splitOut = (CVPixelBufferRef)iive_fsr_process_split(eng, srcSmall, 0, 0.5f);
    CVPixelBufferRef oddSplitOut = (CVPixelBufferRef)iive_fsr_process_split(eng, srcSmall, 0, 0.333f);
    CVPixelBufferRef preSplitOut = (CVPixelBufferRef)iive_fsr_process_split_orig(eng, srcSmall, origFull, 0, 0, 0.5f);

    if (fullOut && splitOut && oddSplitOut && preSplitOut) {
        int outW = w * 2;
        DiffMetrics stdRight = compare_region(fullOut, splitOut, outW / 2, outW, 4);
        DiffMetrics preLeft = compare_region(origFull, preSplitOut, 0, outW / 2, 4);
        DiffMetrics preRight = compare_region(fullOut, preSplitOut, outW / 2, outW, 4);
        double shift = measure_chroma_edge_shift(fullOut);

        snprintf(label, sizeof(label), "FSRCNNX8 %s split=0.5 right-exact & chroma", tag);
        snprintf(detail, sizeof(detail), "R(maxY=%.0f/maxUV=%.0f) uvShift=%.3fpx", stdRight.maxDiffY, stdRight.maxDiffUV, shift);
        check_cond(stdRight.maxDiffY == 0.0 && stdRight.maxDiffUV == 0.0 && shift < 0.25, label, detail);

        int evenSplitX = ((int)lroundf((float)outW * 0.333f)) & ~1;
        DiffMetrics oddRight = compare_region(fullOut, oddSplitOut, evenSplitX, outW, 0);
        snprintf(label, sizeof(label), "FSRCNNX8 %s split=0.333 even-seam exact", tag);
        snprintf(detail, sizeof(detail), "splitX=%d R(maxY=%.0f/maxUV=%.0f)", evenSplitX, oddRight.maxDiffY, oddRight.maxDiffUV);
        check_cond(oddRight.maxDiffY == 0.0 && oddRight.maxDiffUV == 0.0, label, detail);

        snprintf(label, sizeof(label), "FSRCNNX8 %s Pre-Scale orig split=0.5", tag);
        snprintf(detail, sizeof(detail), "L(Y=%.1f/UV=%.1fdB) R(maxY=%.0f/maxUV=%.0f)",
                 preLeft.psnrY, preLeft.psnrUV, preRight.maxDiffY, preRight.maxDiffUV);
        check_cond(preLeft.psnrY > 42.0 && preLeft.psnrUV > 42.0 && preRight.maxDiffY == 0.0 && preRight.maxDiffUV == 0.0, label, detail);
    } else {
        snprintf(label, sizeof(label), "FSRCNNX8 %s outputs", tag);
        check_cond(NO, label, "null output");
    }
    if (oddSplitOut) CVPixelBufferRelease(oddSplitOut);
    // Phase 12: verify left-sited 4:2:0 chroma phase alignment + fused CfL through FSRCNNX8.
    CVPixelBufferRef leftSmall = make_left_sited_pattern_buffer(w, h, is10Bit, 0);
    if (leftSmall) {
        // Pass chromaLeft=0 to verify automatic CVBuffer Left-attachment detection as well.
        CVPixelBufferRef leftOut = (CVPixelBufferRef)iive_fsr_process_split(eng, leftSmall, 0, 0.0f);
        if (leftOut) {
            double leftShift = measure_chroma_edge_shift(leftOut);
            snprintf(label, sizeof(label), "FSRCNNX8 %s left-sited chroma phase", tag);
            snprintf(detail, sizeof(detail), "uvShift=%.3fpx", leftShift);
            check_cond(leftShift < 0.25, label, detail);
            CVPixelBufferRelease(leftOut);
        } else {
            snprintf(label, sizeof(label), "FSRCNNX8 %s left-sited output", tag);
            check_cond(NO, label, "null output");
        }
        CVPixelBufferRelease(leftSmall);
    }

    if (fullOut) CVPixelBufferRelease(fullOut);
    if (splitOut) CVPixelBufferRelease(splitOut);
    if (preSplitOut) CVPixelBufferRelease(preSplitOut);
    iive_fsr_destroy(eng);
    CVPixelBufferRelease(srcSmall);
    CVPixelBufferRelease(origFull);
}

static void test_fused_fi_metalfx(BOOL is10Bit) {
    const char *tag = is10Bit ? "P010" : "NV12";
    int w = 160, h = 90;
    CVPixelBufferRef frameA = make_pattern_buffer(w, h, is10Bit, 0);
    CVPixelBufferRef frameB = make_pattern_buffer(w, h, is10Bit, 8);
    void *fiEng = iive_apple_create_fi_hdr(w, h, 2, 1, is10Bit ? 1 : 0);
    void *mfxEng = iive_apple_create_metalfx(w, h, 2.0f, is10Bit ? 1 : 0);
    char label[96], detail[160];
    snprintf(label, sizeof(label), "Fused FI+MetalFX %s create", tag);
    check_cond(fiEng != NULL && mfxEng != NULL, label, (fiEng && mfxEng) ? "ok" : "null");
    if (!fiEng || !mfxEng) {
        if (fiEng) iive_apple_destroy(fiEng);
        if (mfxEng) iive_apple_destroy(mfxEng);
        CVPixelBufferRelease(frameA);
        CVPixelBufferRelease(frameB);
        return;
    }

    CVPixelBufferRef idInterp = NULL, idCurr = NULL;
    int gId = iive_apple_process_fi_metalfx(fiEng, mfxEng, frameA, frameA, 1.0 / 24.0, 0.0, true, true, 0.0f, &idCurr, &idInterp, 1);
    double uvShift = (gId == 1 && idInterp) ? measure_chroma_edge_shift(idInterp) : 99.0;
    if (idInterp) CVPixelBufferRelease(idInterp);
    if (idCurr) CVPixelBufferRelease(idCurr);

    CVPixelBufferRef fullInterp = NULL, fullCurr = NULL;
    CVPixelBufferRef splitInterp = NULL, splitCurr = NULL;
    int g0 = iive_apple_process_fi_metalfx(fiEng, mfxEng, frameB, frameA, 1.0 / 24.0, 0.0, true, true, 0.0f, &fullCurr, &fullInterp, 1);
    int g1 = iive_apple_process_fi_metalfx(fiEng, mfxEng, frameB, frameA, 1.0 / 24.0, 0.0, true, true, 0.5f, &splitCurr, &splitInterp, 1);
    if (g0 == 1 && g1 == 1 && fullInterp && splitInterp) {
        int outW = (int)CVPixelBufferGetWidth(fullInterp);
        DiffMetrics leftVsInterp = compare_region(fullInterp, splitInterp, 0, outW / 2, 4);
        DiffMetrics rightM = compare_region(fullInterp, splitInterp, outW / 2, outW, 4);
        snprintf(label, sizeof(label), "Fused FI+MetalFX %s split=0.5 & chroma", tag);
        snprintf(detail, sizeof(detail), "LvsInterp(Y=%.1fdB) R(maxY=%.0f/maxUV=%.0f) uvShift=%.3fpx",
                 leftVsInterp.psnrY, rightM.maxDiffY, rightM.maxDiffUV, uvShift);
        check_cond(leftVsInterp.psnrY < 38.0 && rightM.maxDiffY <= 1.0 && rightM.maxDiffUV <= 1.0 && uvShift < 0.25, label, detail);
    } else {
        snprintf(label, sizeof(label), "Fused FI+MetalFX %s split=0.5", tag);
        check_cond(NO, label, "process failed");
    }
    if (fullInterp) CVPixelBufferRelease(fullInterp);
    if (fullCurr) CVPixelBufferRelease(fullCurr);
    if (splitInterp) CVPixelBufferRelease(splitInterp);
    if (splitCurr) CVPixelBufferRelease(splitCurr);
    iive_apple_destroy(fiEng);
    iive_apple_destroy(mfxEng);
    CVPixelBufferRelease(frameA);
    CVPixelBufferRelease(frameB);
}

static void test_fused_fi_fsrcnnx(BOOL is10Bit) {
    const char *tag = is10Bit ? "P010" : "NV12";
    int w = 160, h = 90;
    CVPixelBufferRef frameA = make_pattern_buffer(w, h, is10Bit, 0);
    CVPixelBufferRef frameB = make_pattern_buffer(w, h, is10Bit, 8);
    void *fiEng = iive_apple_create_fi_hdr(w, h, 2, 1, is10Bit ? 1 : 0);
    void *fsrEng = iive_fsr_create(w, h, 8);
    char label[96], detail[160];
    snprintf(label, sizeof(label), "Fused FI+FSRCNNX8 %s create", tag);
    check_cond(fiEng != NULL && fsrEng != NULL, label, (fiEng && fsrEng) ? "ok" : "null");
    if (!fiEng || !fsrEng) {
        if (fiEng) iive_apple_destroy(fiEng);
        if (fsrEng) iive_fsr_destroy(fsrEng);
        CVPixelBufferRelease(frameA);
        CVPixelBufferRelease(frameB);
        return;
    }

    // 1. Stationary pair chroma centering check through Apple FRC -> FSRCNNX8 batch.
    CVPixelBufferRef idFi = NULL;
    double uvShift = 99.0;
    if (iive_apple_process_fi_split(fiEng, frameA, frameA, 1.0 / 24.0, 0.0, true, 0.0f, &idFi, 1) == 1 && idFi) {
        CVPixelBufferRef batchIn[2] = { idFi, frameA };
        CVPixelBufferRef batchOut[2] = { NULL, NULL };
        int srGot = iive_fsr_process_batch_orig(fsrEng, batchIn, NULL, 2, 0, 0, 0.0f, batchOut);
        if (srGot == 2 && batchOut[0]) {
            uvShift = measure_chroma_edge_shift(batchOut[0]);
        }
        for (int k = 0; k < srGot; k++) if (batchOut[k]) CVPixelBufferRelease(batchOut[k]);
        CVPixelBufferRelease(idFi);
    }

    // 2. Motion pair A -> B: split=0.5 left side of interpolated frame must sample un-interpolated frameA,
    // while right side matches split=0.0 bit-for-bit (and current frame right side matches bit-for-bit).
    CVPixelBufferRef fiInterp = NULL;
    int fiGot = iive_apple_process_fi_split(fiEng, frameB, frameA, 1.0 / 24.0, 0.0, true, 0.0f, &fiInterp, 1);
    if (fiGot == 1 && fiInterp) {
        CVPixelBufferRef batchIn[2] = { fiInterp, frameB };
        CVPixelBufferRef batchOrig[2] = { frameA, NULL };
        CVPixelBufferRef fullOuts[2] = { NULL, NULL };
        CVPixelBufferRef splitOuts[2] = { NULL, NULL };
        int g0 = iive_fsr_process_batch_orig(fsrEng, batchIn, NULL, 2, 0, 0, 0.0f, fullOuts);
        int g1 = iive_fsr_process_batch_orig(fsrEng, batchIn, batchOrig, 2, 0, 0, 0.5f, splitOuts);
        if (g0 == 2 && g1 == 2 && fullOuts[0] && splitOuts[0] && fullOuts[1] && splitOuts[1]) {
            int outW = (int)CVPixelBufferGetWidth(fullOuts[0]);
            DiffMetrics leftVsInterp = compare_region(fullOuts[0], splitOuts[0], 0, outW / 2, 4);
            DiffMetrics interpRight = compare_region(fullOuts[0], splitOuts[0], outW / 2, outW, 4);
            DiffMetrics currRight = compare_region(fullOuts[1], splitOuts[1], outW / 2, outW, 4);
            snprintf(label, sizeof(label), "Fused FI+FSRCNNX8 %s split=0.5 & chroma", tag);
            snprintf(detail, sizeof(detail), "LvsInterp(Y=%.1fdB) R(maxY=%.0f/%.0f) uvShift=%.3fpx",
                     leftVsInterp.psnrY, interpRight.maxDiffY, currRight.maxDiffY, uvShift);
            check_cond(leftVsInterp.psnrY < 38.0 &&
                       interpRight.maxDiffY == 0.0 && interpRight.maxDiffUV == 0.0 &&
                       currRight.maxDiffY == 0.0 && currRight.maxDiffUV == 0.0 &&
                       uvShift < 0.25, label, detail);
        } else {
            snprintf(label, sizeof(label), "Fused FI+FSRCNNX8 %s split=0.5", tag);
            check_cond(NO, label, "batch SR failed");
        }
        for (int k = 0; k < 2; k++) {
            if (fullOuts[k]) CVPixelBufferRelease(fullOuts[k]);
            if (splitOuts[k]) CVPixelBufferRelease(splitOuts[k]);
        }
        CVPixelBufferRelease(fiInterp);
    } else {
        snprintf(label, sizeof(label), "Fused FI+FSRCNNX8 %s FI output", tag);
        check_cond(NO, label, "FI failed");
    }

    iive_apple_destroy(fiEng);
    iive_fsr_destroy(fsrEng);
    CVPixelBufferRelease(frameA);
    CVPixelBufferRelease(frameB);
}

// Phase 17: verify 10-bit SDR BT.709 P010 (10-bit anime) end-to-end accuracy, chroma centering,
// and BT.709 matrix/transfer preservation across Apple FRC, MetalFX, and FSRCNNX8.
static void test_sdr_p010_bt709(void) {
    int w = 160, h = 90;
    CVPixelBufferRef sdr10 = make_pattern_buffer(w, h, YES, 0);
    if (!sdr10) {
        check_cond(NO, "SDR-P010-BT709 alloc", "null buffer");
        return;
    }
    CVBufferSetAttachment(sdr10, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(sdr10, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(sdr10, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);

    char detail[160];
    // 1. Apple FRC 10-bit SDR BT.709
    void *fiEng = iive_apple_create_fi_hdr(w, h, 2, 1, 1);
    if (fiEng) {
        CVPixelBufferRef out = NULL;
        int got = iive_apple_process_fi_split(fiEng, sdr10, sdr10, 1.0 / 24.0, 0.0, true, 0.0f, &out, 1);
        if (got == 1 && out) {
            DiffMetrics m = compare_region(sdr10, out, 0, w, 4);
            double shift = measure_chroma_edge_shift(out);
            CFTypeRef mat = CVBufferCopyAttachment(out, kCVImageBufferYCbCrMatrixKey, NULL);
            CFTypeRef trc = CVBufferCopyAttachment(out, kCVImageBufferTransferFunctionKey, NULL);
            BOOL tagsOK = (mat && CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_709_2) &&
                           trc && CFEqual(trc, kCVImageBufferTransferFunction_ITU_R_709_2));
            if (mat) CFRelease(mat);
            if (trc) CFRelease(trc);
            snprintf(detail, sizeof(detail), "Y=%.2fdB UV=%.2fdB uvShift=%.3fpx bt709=%d", m.psnrY, m.psnrUV, shift, tagsOK ? 1 : 0);
            check_cond(m.psnrY > 42.0 && m.psnrUV > 42.0 && shift < 0.20 && tagsOK, "AppleFI P010-FRC BT.709 SDR identity", detail);
            CVPixelBufferRelease(out);
        } else {
            check_cond(NO, "AppleFI P010-FRC BT.709 SDR identity", "got != 1");
        }
        iive_apple_destroy(fiEng);
    } else {
        check_cond(NO, "AppleFI P010-FRC BT.709 SDR create", "null");
    }

    // 2. MetalFX 10-bit SDR BT.709
    void *mfxEng = iive_apple_create_metalfx(w, h, 2.0f, 1);
    if (mfxEng) {
        CVPixelBufferRef fullOut = iive_apple_process_split(mfxEng, sdr10, 0.0f);
        CVPixelBufferRef splitOut = iive_apple_process_split(mfxEng, sdr10, 0.5f);
        if (fullOut && splitOut) {
            int outW = (int)CVPixelBufferGetWidth(fullOut);
            DiffMetrics rightM = compare_region(fullOut, splitOut, outW / 2, outW, 4);
            double shift = measure_chroma_edge_shift(fullOut);
            CFTypeRef mat = CVBufferCopyAttachment(fullOut, kCVImageBufferYCbCrMatrixKey, NULL);
            CFTypeRef trc = CVBufferCopyAttachment(fullOut, kCVImageBufferTransferFunctionKey, NULL);
            BOOL tagsOK = (mat && CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_709_2) &&
                           trc && CFEqual(trc, kCVImageBufferTransferFunction_ITU_R_709_2));
            if (mat) CFRelease(mat);
            if (trc) CFRelease(trc);
            snprintf(detail, sizeof(detail), "R(maxY=%.0f/maxUV=%.0f) uvShift=%.3fpx bt709=%d",
                     rightM.maxDiffY, rightM.maxDiffUV, shift, tagsOK ? 1 : 0);
            check_cond(rightM.maxDiffY == 0.0 && rightM.maxDiffUV == 0.0 && shift < 0.25 && tagsOK,
                       "MetalFX P010 BT.709 SDR split & tags", detail);
        } else {
            check_cond(NO, "MetalFX P010 BT.709 SDR outputs", "null");
        }
        if (fullOut) CVPixelBufferRelease(fullOut);
        if (splitOut) CVPixelBufferRelease(splitOut);
        iive_apple_destroy(mfxEng);
    } else {
        check_cond(NO, "MetalFX P010 BT.709 SDR create", "null");
    }

    // 3. FSRCNNX8 10-bit SDR BT.709
    void *fsrEng = iive_fsr_create(w, h, 8);
    if (fsrEng) {
        CVPixelBufferRef fullOut = (CVPixelBufferRef)iive_fsr_process_split(fsrEng, sdr10, 0, 0.0f);
        CVPixelBufferRef splitOut = (CVPixelBufferRef)iive_fsr_process_split(fsrEng, sdr10, 0, 0.5f);
        if (fullOut && splitOut) {
            int outW = (int)CVPixelBufferGetWidth(fullOut);
            DiffMetrics rightM = compare_region(fullOut, splitOut, outW / 2, outW, 4);
            double shift = measure_chroma_edge_shift(fullOut);
            CFTypeRef mat = CVBufferCopyAttachment(fullOut, kCVImageBufferYCbCrMatrixKey, NULL);
            CFTypeRef trc = CVBufferCopyAttachment(fullOut, kCVImageBufferTransferFunctionKey, NULL);
            BOOL tagsOK = (mat && CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_709_2) &&
                           trc && CFEqual(trc, kCVImageBufferTransferFunction_ITU_R_709_2));
            if (mat) CFRelease(mat);
            if (trc) CFRelease(trc);
            snprintf(detail, sizeof(detail), "R(maxY=%.0f/maxUV=%.0f) uvShift=%.3fpx bt709=%d",
                     rightM.maxDiffY, rightM.maxDiffUV, shift, tagsOK ? 1 : 0);
            check_cond(rightM.maxDiffY == 0.0 && rightM.maxDiffUV == 0.0 && shift < 0.25 && tagsOK,
                       "FSRCNNX8 P010 BT.709 SDR split & tags", detail);
        } else {
            check_cond(NO, "FSRCNNX8 P010 BT.709 SDR outputs", "null");
        }
        if (fullOut) CVPixelBufferRelease(fullOut);
        if (splitOut) CVPixelBufferRelease(splitOut);
        iive_fsr_destroy(fsrEng);
    } else {
        check_cond(NO, "FSRCNNX8 P010 BT.709 SDR create", "null");
    }

    // 4. Phase 18: RIFE 10-bit SDR BT.709 P010 (identity PSNR, chroma centering, BT.709 tags)
    {
        int rw = 320, rh = 180;
        CVPixelBufferRef rA = make_pattern_buffer(rw, rh, YES, 0);
        CVPixelBufferRef rA2 = rA ? make_localized_motion_copy(rA) : NULL;
        if (rA && rA2) {
            CVBufferSetAttachment(rA, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(rA, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(rA, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(rA2, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(rA2, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(rA2, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
            int32_t rErr = 0;
            void *rStream = iive_stream_create_cancellable_ex(rw, rh, 48, 2, 0 /* fast */, 0, NULL, NULL, &rErr);
            if (rStream) {
                double rPts = 0; int32_t rSynth = 0; void *rp = NULL;
                iive_stream_push_preroll_sig_split(rStream, rA, 0.0, 0, NULL, 0, 0.0f);
                while ((rp = iive_stream_pop(rStream, &rPts, &rSynth)) != NULL) iive_rife_release_frame(rp);
                iive_stream_push_preroll_sig_split(rStream, rA2, 1.0 / 24.0, 0, NULL, 0, 0.0f);
                CVPixelBufferRef rOut = NULL;
                while ((rp = iive_stream_pop(rStream, &rPts, &rSynth)) != NULL) {
                    if (rSynth && !rOut) rOut = (CVPixelBufferRef)rp;
                    else iive_rife_release_frame(rp);
                }
                if (rOut) {
                    DiffMetrics rm = compare_region(rA, rOut, 0, (rw * 3) / 4 - 16, 4);
                    double rShift = measure_chroma_edge_shift(rOut);
                    CFTypeRef mat = CVBufferCopyAttachment(rOut, kCVImageBufferYCbCrMatrixKey, NULL);
                    CFTypeRef trc = CVBufferCopyAttachment(rOut, kCVImageBufferTransferFunctionKey, NULL);
                    BOOL tagsOK = (mat && CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_709_2) &&
                                   trc && CFEqual(trc, kCVImageBufferTransferFunction_ITU_R_709_2));
                    if (mat) CFRelease(mat);
                    if (trc) CFRelease(trc);
                    snprintf(detail, sizeof(detail), "Y=%.2fdB UV=%.2fdB uvShift=%.3fpx bt709=%d",
                             rm.psnrY, rm.psnrUV, rShift, tagsOK ? 1 : 0);
                    check_cond(rm.psnrY > 42.0 && rm.psnrUV > 42.0 && rShift < 0.25 && tagsOK,
                               "RIFE P010 BT.709 SDR identity & tags", detail);
                    iive_rife_release_frame(rOut);
                } else {
                    check_cond(NO, "RIFE P010 BT.709 SDR identity & tags", "no synthesized frame");
                }
                iive_stream_destroy(rStream);
            } else {
                snprintf(detail, sizeof(detail), "err=%d", rErr);
                check_cond(NO, "RIFE P010 BT.709 SDR create", detail);
            }
        }
        if (rA) CVPixelBufferRelease(rA);
        if (rA2) CVPixelBufferRelease(rA2);
    }

    CVPixelBufferRelease(sdr10);
}

// Phase 19: verify Apple FRC subtitle / static-UI anti-ghosting guard on both NV12 & P010.
static void overlay_subtitle_bar(CVPixelBufferRef pb, BOOL is10Bit, int x0, int x1, int y0, int y1) {
    if (!pb) return;
    int w = (int)CVPixelBufferGetWidth(pb);
    int h = (int)CVPixelBufferGetHeight(pb);
    CVPixelBufferLockBaseAddress(pb, 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    uint8_t *yBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    uint8_t *uvBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    int ox0 = x0 - 2 < 0 ? 0 : x0 - 2;
    int ox1 = x1 + 2 > w ? w : x1 + 2;
    int oy0 = y0 - 2 < 0 ? 0 : y0 - 2;
    int oy1 = y1 + 2 > h ? h : y1 + 2;
    for (int y = oy0; y < oy1; y++) {
        for (int x = ox0; x < ox1; x++) {
            BOOL inside = (x >= x0 && x < x1 && y >= y0 && y < y1);
            if (!is10Bit) {
                yBase[y * yStride + x] = inside ? 230 : 16;
            } else {
                ((uint16_t *)(yBase + y * yStride))[x] = (uint16_t)((inside ? 920 : 64) << 6);
            }
        }
    }
    int uvx0 = ox0 / 2, uvx1 = (ox1 + 1) / 2;
    int uvy0 = oy0 / 2, uvy1 = (oy1 + 1) / 2;
    for (int by = uvy0; by < uvy1; by++) {
        for (int bx = uvx0; bx < uvx1; bx++) {
            if (!is10Bit) {
                uint8_t *uvRow = uvBase + by * uvStride;
                uvRow[bx * 2] = 128;
                uvRow[bx * 2 + 1] = 128;
            } else {
                uint16_t *uvRow = (uint16_t *)(uvBase + by * uvStride);
                uvRow[bx * 2] = (uint16_t)(512 << 6);
                uvRow[bx * 2 + 1] = (uint16_t)(512 << 6);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
}

static double compare_rect_y_psnr(CVPixelBufferRef a, CVPixelBufferRef b, int x0, int x1, int y0, int y1) {
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(a) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    size_t ayS = CVPixelBufferGetBytesPerRowOfPlane(a, 0);
    size_t byS = CVPixelBufferGetBytesPerRowOfPlane(b, 0);
    const uint8_t *ayB = CVPixelBufferGetBaseAddressOfPlane(a, 0);
    const uint8_t *byB = CVPixelBufferGetBaseAddressOfPlane(b, 0);
    double maxVal = is10Bit ? 1023.0 : 255.0;
    double mse = 0.0;
    int64_t cnt = 0;
    for (int y = y0; y < y1; y++) {
        for (int x = x0; x < x1; x++) {
            double va = is10Bit ? (double)(((const uint16_t *)(ayB + y * ayS))[x] >> 6) : (double)ayB[y * ayS + x];
            double vb = is10Bit ? (double)(((const uint16_t *)(byB + y * byS))[x] >> 6) : (double)byB[y * byS + x];
            double d = va - vb;
            mse += d * d;
            cnt++;
        }
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    mse /= fmax(1.0, (double)cnt);
    return (mse < 1e-9) ? 99.0 : (10.0 * log10((maxVal * maxVal) / mse));
}

static void test_apple_frc_subtitle_guard(BOOL is10Bit) {
    const char *tag = is10Bit ? "P010-FRC" : "NV12-FRC";
    int w = 320, h = 180;
    CVPixelBufferRef frameA = make_pattern_buffer(w, h, is10Bit, 0);
    CVPixelBufferRef frameB = make_pattern_buffer(w, h, is10Bit, 16);
    if (!frameA || !frameB) {
        if (frameA) CVPixelBufferRelease(frameA);
        if (frameB) CVPixelBufferRelease(frameB);
        check_cond(NO, "AppleFI SubtitleGuard alloc", "null buffer");
        return;
    }
    // Static bright subtitle bar with 2px black outline in bottom band (normY 0.82..0.89).
    overlay_subtitle_bar(frameA, is10Bit, 96, 224, 148, 160);
    overlay_subtitle_bar(frameB, is10Bit, 96, 224, 148, 160);

    void *eng = iive_apple_create_fi_hdr(w, h, 2, 1, is10Bit ? 1 : 0);
    char label[96], detail[160];
    if (!eng) {
        snprintf(label, sizeof(label), "AppleFI %s subtitle guard create", tag);
        check_cond(NO, label, "null");
        CVPixelBufferRelease(frameA);
        CVPixelBufferRelease(frameB);
        return;
    }
    CVPixelBufferRef out = NULL;
    int got = iive_apple_process_fi_split(eng, frameB, frameA, 1.0 / 24.0, 0.0, true, 0.0f, &out, 1);
    if (got == 1 && out) {
        double subCoreY = compare_rect_y_psnr(frameA, out, 100, 220, 150, 158);
        double midPanY = compare_rect_y_psnr(frameA, out, 40, 280, 40, 110);
        snprintf(label, sizeof(label), "AppleFI %s subtitle guard static text", tag);
        snprintf(detail, sizeof(detail), "subCoreY=%.2fdB midPanY=%.2fdB", subCoreY, midPanY);
        check_cond(subCoreY > 30.0 && midPanY < 38.0, label, detail);
        CVPixelBufferRelease(out);
    } else {
        snprintf(label, sizeof(label), "AppleFI %s subtitle guard static text", tag);
        check_cond(NO, label, "got != 1");
    }

    iive_apple_destroy(eng);
    CVPixelBufferRelease(frameA);
    CVPixelBufferRelease(frameB);
}

static double measure_mean_luma_norm(CVPixelBufferRef pb) {
    if (!pb) return 0.0;
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    int w = (int)CVPixelBufferGetWidth(pb);
    int h = (int)CVPixelBufferGetHeight(pb);
    int margin = 4;
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    size_t yS = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    const uint8_t *yB = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    double sum = 0.0;
    int64_t cnt = 0;
    for (int y = margin; y < h - margin; y++) {
        for (int x = margin; x < w - margin; x++) {
            double v = is10Bit
                ? (((double)(((const uint16_t *)(yB + y * yS))[x] >> 6) - 64.0) / 876.0)
                : (((double)yB[y * yS + x] - 16.0) / 219.0);
            sum += fmin(1.0, fmax(0.0, v));
            cnt++;
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return cnt > 0 ? (sum / (double)cnt) : 0.0;
}

static void test_animesr_coreml(BOOL is10Bit) {
    const char *tag = is10Bit ? "P010" : "NV12";
    int w = 320, h = 180;
    CVPixelBufferRef src = make_pattern_buffer(w, h, is10Bit, 0);
    void *eng = iive_animesr_create(w, h, is10Bit ? 1 : 0, NULL);
    char label[96], detail[180];
    snprintf(label, sizeof(label), "AnimeSR-ANE %s create", tag);
    check_cond(eng != NULL, label, eng ? "ok" : "null");
    if (!eng) { CVPixelBufferRelease(src); return; }

    CVPixelBufferRef fullOut = iive_animesr_process_split(eng, src, 0.0f);
    double gpuMs = -1.0, waitMs = -1.0;
    iive_animesr_timing(eng, &gpuMs, &waitMs);
    CVPixelBufferRef splitOut = iive_animesr_process_split(eng, src, 0.5f);
    CVPixelBufferRef oddSplitOut = iive_animesr_process_split(eng, src, 0.333f);
    if (fullOut && splitOut && oddSplitOut) {
        int outW = (int)CVPixelBufferGetWidth(fullOut);
        int outH = (int)CVPixelBufferGetHeight(fullOut);
        DiffMetrics rightM = compare_region(fullOut, splitOut, outW / 2, outW, 4);
        double shift = measure_chroma_edge_shift(fullOut);
        double srcY = measure_mean_luma_norm(src);
        double outY = measure_mean_luma_norm(fullOut);
        double lumaDelta = outY - srcY;
        snprintf(label, sizeof(label), "AnimeSR-ANE %s 2x split=0.5 & chroma", tag);
        snprintf(detail, sizeof(detail), "%dx%d R(maxY=%.0f/maxUV=%.0f) uvShift=%.3fpx dY=%+.4f wall=%.2fms",
                 outW, outH, rightM.maxDiffY, rightM.maxDiffUV, shift, lumaDelta, waitMs);
        check_cond(outW == w * 2 && outH == h * 2 && rightM.maxDiffY == 0.0 && rightM.maxDiffUV == 0.0 && shift < 0.35 && fabs(lumaDelta) < 0.012, label, detail);

        int evenSplitX = ((int)lroundf((float)outW * 0.333f)) & ~1;
        DiffMetrics oddRight = compare_region(fullOut, oddSplitOut, evenSplitX, outW, 0);
        snprintf(label, sizeof(label), "AnimeSR-ANE %s split=0.333 even-seam exact", tag);
        snprintf(detail, sizeof(detail), "splitX=%d R(maxY=%.0f/maxUV=%.0f)", evenSplitX, oddRight.maxDiffY, oddRight.maxDiffUV);
        check_cond(oddRight.maxDiffY == 0.0 && oddRight.maxDiffUV == 0.0, label, detail);
    } else {
        snprintf(label, sizeof(label), "AnimeSR-ANE %s process", tag);
        check_cond(NO, label, "output null");
    }
    if (fullOut) CVPixelBufferRelease(fullOut);
    if (splitOut) CVPixelBufferRelease(splitOut);
    if (oddSplitOut) CVPixelBufferRelease(oddSplitOut);

    CVPixelBufferRef leftSrc = make_left_sited_pattern_buffer(w, h, is10Bit, 0);
    if (leftSrc) {
        CVPixelBufferRef leftOut = iive_animesr_process_split(eng, leftSrc, 0.0f);
        if (leftOut) {
            double leftShift = measure_chroma_edge_shift(leftOut);
            snprintf(label, sizeof(label), "AnimeSR-ANE %s left-sited chroma phase", tag);
            snprintf(detail, sizeof(detail), "uvShift=%.3fpx", leftShift);
            check_cond(leftShift < 0.35, label, detail);
            CVPixelBufferRelease(leftOut);
        } else {
            snprintf(label, sizeof(label), "AnimeSR-ANE %s left-sited output", tag);
            check_cond(NO, label, "output null");
        }
        CVPixelBufferRelease(leftSrc);
    }

    iive_animesr_destroy(eng);
    CVPixelBufferRelease(src);
}

static void test_animesr_720p_benchmark(void) {
    int w = 1280, h = 720;
    CVPixelBufferRef src = make_pattern_buffer(w, h, NO, 0);
    void *eng = iive_animesr_create(w, h, 0, NULL);
    char label[96], detail[180];
    snprintf(label, sizeof(label), "AnimeSR-ANE 720p NV12 create");
    check_cond(eng != NULL, label, eng ? "ok" : "null");
    if (!eng) { CVPixelBufferRelease(src); return; }

    double bestModel = 1e9, bestWall = 1e9;
    double lastShift = 99.0;
    int outW = 0, outH = 0;
    BOOL allOK = YES;
    for (int iter = 0; iter < 3; iter++) {
        CVPixelBufferRef out = iive_animesr_process_split(eng, src, 0.0f);
        if (!out) { allOK = NO; break; }
        double gpuMs = -1.0, waitMs = -1.0;
        iive_animesr_timing(eng, &gpuMs, &waitMs);
        if (gpuMs >= 0.0 && gpuMs < bestModel) bestModel = gpuMs;
        if (waitMs >= 0.0 && waitMs < bestWall) bestWall = waitMs;
        if (iter == 2) {
            outW = (int)CVPixelBufferGetWidth(out);
            outH = (int)CVPixelBufferGetHeight(out);
            lastShift = measure_chroma_edge_shift(out);
        }
        CVPixelBufferRelease(out);
    }
    if (allOK) {
        snprintf(label, sizeof(label), "AnimeSR-ANE 720p->1440p steady latency & chroma");
        snprintf(detail, sizeof(detail), "%dx%d uvShift=%.3fpx model=%.2fms wall=%.2fms",
                 outW, outH, lastShift, bestModel, bestWall);
        check_cond(outW == 2560 && outH == 1440 && lastShift < 0.35, label, detail);
    } else {
        check_cond(NO, "AnimeSR-ANE 720p process", "output null");
    }
    iive_animesr_destroy(eng);
    CVPixelBufferRelease(src);
}

// Phase 20: verify untagged VideoToolbox 10-bit SDR P010 (zero YCbCrMatrix/Primaries/Transfer/ChromaLocation
// attachments, BT.709 coefficients, left-sited chroma) across Apple FRC, MetalFX, FSRCNNX8, RIFE, and AnimeSR-ANE:
//   - Defaults matrix to BT.709 (not BT.2020) and stamps YCbCrMatrix = ITU_R_709_2
//   - Defaults chroma siting to Left and preserves centered output edge alignment
//   - Quantizes P010 writeback to exact 10-bit codes (low 6 bits strictly 0)
static CVPixelBufferRef make_bt709_p010_buffer(int w, int h, int shiftX, BOOL leftSited, BOOL stripAttachments) {
    OSType fmt = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    NSDictionary *attrs = @{
        (NSString *)kCVPixelBufferWidthKey: @(w),
        (NSString *)kCVPixelBufferHeightKey: @(h),
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(fmt),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess || !pb) {
        return NULL;
    }
    CVPixelBufferLockBaseAddress(pb, 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    int uvW = w / 2, uvH = h / 2;
    const double kr = 0.212600, kg = 0.715200, kb = 0.072200;
    const double cbScale = 0.5 / (1.0 - kb);
    const double crScale = 0.5 / (1.0 - kr);
    uint8_t *yBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    uint8_t *uvBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    for (int by = 0; by < uvH; by++) {
        for (int bx = 0; bx < uvW; bx++) {
            double cbAcc = 0.0, crAcc = 0.0;
            for (int dy = 0; dy < 2; dy++) {
                int y = by * 2 + dy;
                double gy = (double)y / (double)(h - 1);
                for (int dx = 0; dx < 2; dx++) {
                    int x = bx * 2 + dx;
                    int sx = (x + shiftX + w) % w;
                    double gx = (double)sx / (double)(w - 1);
                    BOOL inside = (sx >= w / 4 && sx < (3 * w) / 4);
                    BOOL midBand = (by >= uvH / 4 && by < (3 * uvH) / 4);
                    double r = (inside ? 0.22 : 0.30) + 0.24 * gx + (midBand ? 0.04 : 0.0);
                    double g = (inside ? 0.46 : 0.22) + 0.22 * gx + 0.14 * gy;
                    double b = (inside ? 0.62 : 0.16) + 0.20 * gx;
                    double yLin = kr * r + kg * g + kb * b;
                    cbAcc += (b - yLin) * cbScale;
                    crAcc += (r - yLin) * crScale;
                    int cY = (int)llround(64.0 + fmin(1.0, fmax(0.0, yLin)) * 876.0);
                    ((uint16_t *)(yBase + y * yStride))[x] = (uint16_t)(cY << 6);
                }
            }
            double cbAvg = fmin(0.5, fmax(-0.5, 0.25 * cbAcc));
            double crAvg = fmin(0.5, fmax(-0.5, 0.25 * crAcc));
            uint16_t *uvRow = (uint16_t *)(uvBase + by * uvStride);
            uvRow[bx * 2]     = (uint16_t)((int)llround(512.0 + cbAvg * 896.0) << 6);
            uvRow[bx * 2 + 1] = (uint16_t)((int)llround(512.0 + crAvg * 896.0) << 6);
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    if (leftSited) {
        convert_buffer_to_left_sited(pb, YES);
    }
    if (stripAttachments) {
        CVBufferRemoveAllAttachments(pb);
    } else {
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey,
                              leftSited ? kCVImageBufferChromaLocation_Left : kCVImageBufferChromaLocation_Center,
                              kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey,
                              leftSited ? kCVImageBufferChromaLocation_Left : kCVImageBufferChromaLocation_Center,
                              kCVAttachmentMode_ShouldPropagate);
    }
    return pb;
}

static BOOL check_p010_low6_zero(CVPixelBufferRef pb) {
    if (!pb || CVPixelBufferGetPixelFormatType(pb) != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) return NO;
    int w = (int)CVPixelBufferGetWidth(pb);
    int h = (int)CVPixelBufferGetHeight(pb);
    int uvW = (int)CVPixelBufferGetWidthOfPlane(pb, 1);
    int uvH = (int)CVPixelBufferGetHeightOfPlane(pb, 1);
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    size_t yS = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    size_t uvS = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    const uint8_t *yB = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    const uint8_t *uvB = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    BOOL ok = YES;
    for (int y = 0; y < h && ok; y++) {
        const uint16_t *row = (const uint16_t *)(yB + y * yS);
        for (int x = 0; x < w; x++) {
            if ((row[x] & 0x3F) != 0) { ok = NO; break; }
        }
    }
    for (int y = 0; y < uvH && ok; y++) {
        const uint16_t *row = (const uint16_t *)(uvB + y * uvS);
        for (int x = 0; x < uvW * 2; x++) {
            if ((row[x] & 0x3F) != 0) { ok = NO; break; }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return ok;
}

static BOOL has_bt709_matrix_tag(CVPixelBufferRef pb) {
    if (!pb) return NO;
    CFTypeRef mat = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, NULL);
    BOOL ok = (mat != NULL && CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_709_2));
    if (mat) CFRelease(mat);
    return ok;
}

static void test_untagged_sdr_p010(void) {
    int w = 160, h = 90;
    CVPixelBufferRef refCentered = make_bt709_p010_buffer(w, h, 0, NO, NO);
    CVPixelBufferRef untagged = make_bt709_p010_buffer(w, h, 0, YES, YES);
    if (!refCentered || !untagged) {
        if (refCentered) CVPixelBufferRelease(refCentered);
        if (untagged) CVPixelBufferRelease(untagged);
        check_cond(NO, "Untagged SDR-P010 alloc", "null buffer");
        return;
    }
    char detail[180];

    // 1. Apple FRC
    void *fiEng = iive_apple_create_fi_hdr(w, h, 2, 1, 1);
    if (fiEng) {
        CVPixelBufferRef out = NULL;
        int got = iive_apple_process_fi_split(fiEng, untagged, untagged, 1.0 / 24.0, 0.0, true, 0.0f, &out, 1);
        if (got == 1 && out) {
            DiffMetrics m = compare_region(refCentered, out, 0, w, 4);
            double shift = measure_chroma_edge_shift(out);
            BOOL mat709 = has_bt709_matrix_tag(out);
            BOOL low6 = check_p010_low6_zero(out);
            snprintf(detail, sizeof(detail), "Y=%.2fdB UV=%.2fdB uvShift=%.3fpx bt709=%d low6=%d",
                     m.psnrY, m.psnrUV, shift, mat709 ? 1 : 0, low6 ? 1 : 0);
            check_cond(m.psnrY > 42.0 && m.psnrUV > 40.0 && shift < 0.25 && mat709 && low6,
                       "Untagged P010 AppleFI FRC BT.709/low6", detail);
            CVPixelBufferRelease(out);
        } else {
            check_cond(NO, "Untagged P010 AppleFI FRC output", "got != 1");
        }
        iive_apple_destroy(fiEng);
    } else {
        check_cond(NO, "Untagged P010 AppleFI FRC create", "null");
    }

    // 2. MetalFX
    void *mfxEng = iive_apple_create_metalfx(w, h, 2.0f, 1);
    if (mfxEng) {
        CVPixelBufferRef out = iive_apple_process_split(mfxEng, untagged, 0.0f);
        if (out) {
            double shift = measure_chroma_edge_shift(out);
            BOOL mat709 = has_bt709_matrix_tag(out);
            BOOL low6 = check_p010_low6_zero(out);
            snprintf(detail, sizeof(detail), "uvShift=%.3fpx bt709=%d low6=%d",
                     shift, mat709 ? 1 : 0, low6 ? 1 : 0);
            check_cond(shift < 0.25 && mat709 && low6,
                       "Untagged P010 MetalFX BT.709/low6", detail);
            CVPixelBufferRelease(out);
        } else {
            check_cond(NO, "Untagged P010 MetalFX output", "null");
        }
        iive_apple_destroy(mfxEng);
    } else {
        check_cond(NO, "Untagged P010 MetalFX create", "null");
    }

    // 3. FSRCNNX8
    void *fsrEng = iive_fsr_create(w, h, 8);
    if (fsrEng) {
        CVPixelBufferRef out = (CVPixelBufferRef)iive_fsr_process_split(fsrEng, untagged, 0, 0.0f);
        if (out) {
            double shift = measure_chroma_edge_shift(out);
            BOOL mat709 = has_bt709_matrix_tag(out);
            BOOL low6 = check_p010_low6_zero(out);
            snprintf(detail, sizeof(detail), "uvShift=%.3fpx bt709=%d low6=%d",
                     shift, mat709 ? 1 : 0, low6 ? 1 : 0);
            check_cond(shift < 0.25 && mat709 && low6,
                       "Untagged P010 FSRCNNX8 BT.709/low6", detail);
            CVPixelBufferRelease(out);
        } else {
            check_cond(NO, "Untagged P010 FSRCNNX8 output", "null");
        }
        iive_fsr_destroy(fsrEng);
    } else {
        check_cond(NO, "Untagged P010 FSRCNNX8 create", "null");
    }

    // 4. RIFE
    {
        int rw = 320, rh = 180;
        CVPixelBufferRef rRef = make_bt709_p010_buffer(rw, rh, 0, NO, NO);
        CVPixelBufferRef rA = make_bt709_p010_buffer(rw, rh, 0, YES, YES);
        CVPixelBufferRef rA2 = make_bt709_p010_buffer(rw, rh, 0, YES, NO);
        if (rA2) {
            // Perturb localized right-side interior patch [3w/4, 7w/8) so GPU inference runs.
            CVPixelBufferLockBaseAddress(rA2, 0);
            size_t yS = CVPixelBufferGetBytesPerRowOfPlane(rA2, 0);
            uint8_t *yB = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(rA2, 0);
            for (int y = rh / 4; y < (rh * 3) / 4; y++) {
                uint16_t *row = (uint16_t *)(yB + y * yS);
                for (int x = (rw * 3) / 4; x < (rw * 7) / 8; x++) {
                    int c10 = (int)(row[x] >> 6) + (((y / 4) & 1) ? 112 : -112);
                    c10 = c10 < 64 ? 64 : (c10 > 940 ? 940 : c10);
                    row[x] = (uint16_t)(c10 << 6);
                }
            }
            CVPixelBufferUnlockBaseAddress(rA2, 0);
            CVBufferRemoveAllAttachments(rA2);
        }
        if (rRef && rA && rA2) {
            int32_t rErr = 0;
            void *rStream = iive_stream_create_cancellable_ex(rw, rh, 48, 2, 0 /* fast */, 0, NULL, NULL, &rErr);
            if (rStream) {
                double rPts = 0; int32_t rSynth = 0; void *rp = NULL;
                iive_stream_push_preroll_sig_split(rStream, rA, 0.0, 0, NULL, 0, 0.0f);
                while ((rp = iive_stream_pop(rStream, &rPts, &rSynth)) != NULL) iive_rife_release_frame(rp);
                iive_stream_push_preroll_sig_split(rStream, rA2, 1.0 / 24.0, 0, NULL, 0, 0.0f);
                CVPixelBufferRef rOut = NULL;
                while ((rp = iive_stream_pop(rStream, &rPts, &rSynth)) != NULL) {
                    if (rSynth && !rOut) rOut = (CVPixelBufferRef)rp;
                    else iive_rife_release_frame(rp);
                }
                if (rOut) {
                    DiffMetrics rm = compare_region(rRef, rOut, 0, (rw * 3) / 4 - 16, 4);
                    double rShift = measure_chroma_edge_shift(rOut);
                    BOOL mat709 = has_bt709_matrix_tag(rOut);
                    BOOL low6 = check_p010_low6_zero(rOut);
                    snprintf(detail, sizeof(detail), "Y=%.2fdB UV=%.2fdB uvShift=%.3fpx bt709=%d low6=%d",
                             rm.psnrY, rm.psnrUV, rShift, mat709 ? 1 : 0, low6 ? 1 : 0);
                    check_cond(rm.psnrY > 42.0 && rm.psnrUV > 40.0 && rShift < 0.25 && mat709 && low6,
                               "Untagged P010 RIFE BT.709/low6", detail);
                    iive_rife_release_frame(rOut);
                } else {
                    check_cond(NO, "Untagged P010 RIFE output", "no synthesized frame");
                }
                iive_stream_destroy(rStream);
            } else {
                snprintf(detail, sizeof(detail), "err=%d", rErr);
                check_cond(NO, "Untagged P010 RIFE create", detail);
            }
        }
        if (rRef) CVPixelBufferRelease(rRef);
        if (rA) CVPixelBufferRelease(rA);
        if (rA2) CVPixelBufferRelease(rA2);
    }

    // 5. AnimeSR-ANE
    {
        int aw = 320, ah = 180;
        CVPixelBufferRef aSrc = make_bt709_p010_buffer(aw, ah, 0, YES, YES);
        void *aEng = iive_animesr_create(aw, ah, 1, NULL);
        if (aSrc && aEng) {
            CVPixelBufferRef out = iive_animesr_process_split(aEng, aSrc, 0.0f);
            if (out) {
                int outW = (int)CVPixelBufferGetWidth(out);
                int outH = (int)CVPixelBufferGetHeight(out);
                double shift = measure_chroma_edge_shift(out);
                double dY = measure_mean_luma_norm(out) - measure_mean_luma_norm(aSrc);
                BOOL mat709 = has_bt709_matrix_tag(out);
                BOOL low6 = check_p010_low6_zero(out);
                snprintf(detail, sizeof(detail), "%dx%d uvShift=%.3fpx dY=%+.4f bt709=%d low6=%d",
                         outW, outH, shift, dY, mat709 ? 1 : 0, low6 ? 1 : 0);
                check_cond(outW == aw * 2 && outH == ah * 2 && shift < 0.35 && fabs(dY) < 0.012 && mat709 && low6,
                           "Untagged P010 AnimeSR-ANE BT.709/low6", detail);
                CVPixelBufferRelease(out);
            } else {
                check_cond(NO, "Untagged P010 AnimeSR-ANE output", "null");
            }
        } else {
            check_cond(NO, "Untagged P010 AnimeSR-ANE create", "null");
        }
        if (aEng) iive_animesr_destroy(aEng);
        if (aSrc) CVPixelBufferRelease(aSrc);
    }

    CVPixelBufferRelease(refCentered);
    CVPixelBufferRelease(untagged);
}

// Phase P2.2: verify 256x144 Bilateral Grid ANE Engine across:
//   1. color_mode=1 (anime) on NV12 & 10-bit SDR BT.709 P010: format/tag/low6/chroma/split=0.5
//   2. color_mode=2 (hdr) on NV12 night scene -> 10-bit BT.2020 PQ P010: midtone anchored, local specular boosted
//   3. color_mode=3 (both) on 1080p NV12 steady latency (<15ms)
static double measure_rect_luma_norm(CVPixelBufferRef pb, int x0, int x1, int y0, int y1) {
    if (!pb) return 0.0;
    BOOL is10Bit = (CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    size_t yS = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    const uint8_t *yB = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    double sum = 0.0;
    int64_t cnt = 0;
    for (int y = y0; y < y1; y++) {
        for (int x = x0; x < x1; x++) {
            double v = is10Bit
                ? (((double)(((const uint16_t *)(yB + y * yS))[x] >> 6) - 64.0) / 876.0)
                : (((double)yB[y * yS + x] - 16.0) / 219.0);
            sum += fmin(1.0, fmax(0.0, v));
            cnt++;
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return cnt > 0 ? (sum / (double)cnt) : 0.0;
}

static BOOL has_bt2020_pq_tags(CVPixelBufferRef pb) {
    if (!pb) return NO;
    CFTypeRef mat = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, NULL);
    CFTypeRef pri = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, NULL);
    CFTypeRef trc = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, NULL);
    BOOL ok = (mat && CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_2020) &&
               pri && CFEqual(pri, kCVImageBufferColorPrimaries_ITU_R_2020) &&
               trc && CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ));
    if (mat) CFRelease(mat);
    if (pri) CFRelease(pri);
    if (trc) CFRelease(trc);
    return ok;
}

static void test_bilateral_color_ane(void) {
    char label[96], detail[180];

    // 1. color_mode=1 (anime) on NV12 & 10-bit SDR BT.709 P010
    for (int p010 = 0; p010 <= 1; p010++) {
        const char *tag = p010 ? "P010" : "NV12";
        int w = 320, h = 180;
        CVPixelBufferRef src = p010
            ? make_bt709_p010_buffer(w, h, 0, NO, NO)
            : make_pattern_buffer(w, h, NO, 0);
        void *eng = iive_bilateral_create(w, h, p010, 1 /* anime */, 0.70f, 120.0f, 500.0f, NULL);
        snprintf(label, sizeof(label), "Bilateral-ANE anime %s create", tag);
        check_cond(eng != NULL, label, eng ? "ok" : "null");
        if (eng && src) {
            iive_bilateral_reset_temporal(eng);
            CVPixelBufferRef fullOut = iive_bilateral_process_split(eng, src, 0.0f);
            iive_bilateral_reset_temporal(eng);
            CVPixelBufferRef splitOut = iive_bilateral_process_split(eng, src, 0.5f);
            if (fullOut && splitOut) {
                OSType expFmt = p010
                    ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
                BOOL fmtOK = (CVPixelBufferGetPixelFormatType(fullOut) == expFmt);
                DiffMetrics rightM = compare_region(fullOut, splitOut, w / 2, w, 4);
                double shift = measure_chroma_edge_shift(fullOut);
                BOOL mat709 = has_bt709_matrix_tag(fullOut);
                BOOL low6 = p010 ? check_p010_low6_zero(fullOut) : YES;
                snprintf(label, sizeof(label), "Bilateral-ANE anime %s split=0.5 & tags", tag);
                snprintf(detail, sizeof(detail), "fmt=%d R(maxY=%.0f/maxUV=%.0f) uvShift=%.3fpx bt709=%d low6=%d",
                         fmtOK ? 1 : 0, rightM.maxDiffY, rightM.maxDiffUV, shift, mat709 ? 1 : 0, low6 ? 1 : 0);
                check_cond(fmtOK && rightM.maxDiffY == 0.0 && rightM.maxDiffUV == 0.0 &&
                           shift < 0.25 && mat709 && low6, label, detail);
            } else {
                snprintf(label, sizeof(label), "Bilateral-ANE anime %s outputs", tag);
                check_cond(NO, label, "null output");
            }
            if (fullOut) CVPixelBufferRelease(fullOut);
            if (splitOut) CVPixelBufferRelease(splitOut);
        }
        if (eng) iive_bilateral_destroy(eng);
        if (src) CVPixelBufferRelease(src);
    }

    // 2. color_mode=2 (hdr) on NV12 night scene -> 10-bit BT.2020 PQ P010
    {
        int w = 320, h = 180;
        CVPixelBufferRef night = make_pattern_buffer(w, h, NO, 0);
        if (night) {
            CVPixelBufferLockBaseAddress(night, 0);
            size_t yS = CVPixelBufferGetBytesPerRowOfPlane(night, 0);
            size_t uvS = CVPixelBufferGetBytesPerRowOfPlane(night, 1);
            uint8_t *yB = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(night, 0);
            uint8_t *uvB = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(night, 1);
            for (int y = 0; y < h; y++) {
                memset(yB + y * yS, 36, (size_t)w);
            }
            for (int by = 0; by < h / 2; by++) {
                memset(uvB + by * uvS, 128, (size_t)w);
            }
            // Neutral midtone block (left side)
            for (int y = 50; y < 130; y++) {
                for (int x = 40; x < 120; x++) {
                    yB[y * yS + x] = 126;
                }
            }
            // Bright local specular lamp (right side)
            for (int y = 60; y < 116; y++) {
                for (int x = 200; x < 256; x++) {
                    yB[y * yS + x] = 232;
                }
            }
            CVPixelBufferUnlockBaseAddress(night, 0);
        }
        void *eng = iive_bilateral_create(w, h, 0, 2 /* hdr */, 0.85f, 150.0f, 600.0f, NULL);
        check_cond(eng != NULL, "Bilateral-ANE hdr NV12->PQ create", eng ? "ok" : "null");
        if (eng && night) {
            iive_bilateral_reset_temporal(eng);
            CVPixelBufferRef fullOut = iive_bilateral_process_split(eng, night, 0.0f);
            iive_bilateral_reset_temporal(eng);
            CVPixelBufferRef splitOut = iive_bilateral_process_split(eng, night, 0.5f);
            if (fullOut && splitOut) {
                BOOL isP010 = (CVPixelBufferGetPixelFormatType(fullOut) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
                BOOL pqTags = has_bt2020_pq_tags(fullOut);
                BOOL low6 = check_p010_low6_zero(fullOut);
                DiffMetrics rightM = compare_region(fullOut, splitOut, w / 2, w, 4);
                double midPQ = measure_rect_luma_norm(fullOut, 50, 110, 60, 120);
                double spotPQ = measure_rect_luma_norm(fullOut, 210, 246, 70, 106);
                snprintf(detail, sizeof(detail), "p010=%d pq=%d low6=%d R(maxY=%.0f) midPQ=%.3f spotPQ=%.3f",
                         isP010 ? 1 : 0, pqTags ? 1 : 0, low6 ? 1 : 0, rightM.maxDiffY, midPQ, spotPQ);
                check_cond(isP010 && pqTags && low6 && rightM.maxDiffY == 0.0 && rightM.maxDiffUV == 0.0 &&
                           midPQ > 0.30 && midPQ < 0.46 && spotPQ > 0.56 && spotPQ > midPQ + 0.16,
                           "Bilateral-ANE hdr PQ tags & specular boost", detail);
            } else {
                check_cond(NO, "Bilateral-ANE hdr outputs", "null output");
            }
            if (fullOut) CVPixelBufferRelease(fullOut);
            if (splitOut) CVPixelBufferRelease(splitOut);
        }
        if (eng) iive_bilateral_destroy(eng);
        if (night) CVPixelBufferRelease(night);
    }

    // 3. color_mode=3 (both) on 1080p NV12 steady latency
    {
        int w = 1920, h = 1080;
        CVPixelBufferRef src = make_pattern_buffer(w, h, NO, 0);
        void *eng = iive_bilateral_create(w, h, 0, 3 /* both */, 0.75f, 150.0f, 550.0f, NULL);
        check_cond(eng != NULL, "Bilateral-ANE both 1080p create", eng ? "ok" : "null");
        if (eng && src) {
            double bestModel = 1e9, bestWall = 1e9;
            BOOL ok = YES;
            for (int iter = 0; iter < 4; iter++) {
                CVPixelBufferRef out = iive_bilateral_process_split(eng, src, 0.0f);
                if (!out) { ok = NO; break; }
                double gMs = -1.0, wMs = -1.0;
                iive_bilateral_timing(eng, &gMs, &wMs);
                if (gMs >= 0.0 && gMs < bestModel) bestModel = gMs;
                if (wMs >= 0.0 && wMs < bestWall) bestWall = wMs;
                if (iter == 3) {
                    ok = ok && (CVPixelBufferGetWidth(out) == (size_t)w) &&
                         (CVPixelBufferGetHeight(out) == (size_t)h) &&
                         has_bt2020_pq_tags(out);
                }
                CVPixelBufferRelease(out);
            }
            snprintf(detail, sizeof(detail), "1920x1080 PQ model=%.2fms wall=%.2fms", bestModel, bestWall);
            check_cond(ok && bestWall < 15.0, "Bilateral-ANE both 1080p steady latency", detail);
        }
        if (eng) iive_bilateral_destroy(eng);
        if (src) CVPixelBufferRelease(src);
    }
}

int main(void) {
    @autoreleasepool {
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        printf("=== Luma Player Native Pixel-Level GPU Regression Test ===\n");
        test_rife(NO);
        test_rife(YES);
        test_apple_fi(NO, 0);
        test_apple_fi(NO, 1);
        test_apple_fi(YES, 1);
        test_apple_frc_subtitle_guard(NO);
        test_apple_frc_subtitle_guard(YES);
        test_metalfx(NO);
        test_metalfx(YES);
        test_fsrcnnx(NO);
        test_fsrcnnx(YES);
        test_fused_fi_metalfx(NO);
        test_fused_fi_fsrcnnx(NO);
        test_fused_fi_metalfx(YES);
        test_fused_fi_fsrcnnx(YES);
        test_sdr_p010_bt709();
        test_untagged_sdr_p010();
        test_animesr_coreml(NO);
        test_animesr_coreml(YES);
        test_animesr_720p_benchmark();
        test_bilateral_color_ane();
        double elapsed = CFAbsoluteTimeGetCurrent() - t0;
        printf("=== Done in %.2fs | failures=%d ===\n", elapsed, g_failures);
        return g_failures == 0 ? 0 : 1;
    }
}
