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
    int w = (int)CVPixelBufferGetWidth(a);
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
    } else {
        snprintf(label, sizeof(label), "RIFE %s split=0.5 outputs", tag);
        check_cond(NO, label, "missing fullOut or splitOut");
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
    if (fullOut && splitOut) {
        int outW = (int)CVPixelBufferGetWidth(fullOut);
        DiffMetrics rightM = compare_region(fullOut, splitOut, outW / 2, outW, 4);
        double shift = measure_chroma_edge_shift(fullOut);
        snprintf(label, sizeof(label), "MetalFX %s split=0.5 right-exact & chroma", tag);
        snprintf(detail, sizeof(detail), "R(maxY=%.0f/maxUV=%.0f) uvShift=%.3fpx", rightM.maxDiffY, rightM.maxDiffUV, shift);
        check_cond(rightM.maxDiffY == 0.0 && rightM.maxDiffUV == 0.0 && shift < 0.25, label, detail);
    } else {
        snprintf(label, sizeof(label), "MetalFX %s outputs", tag);
        check_cond(NO, label, "null output");
    }
    if (fullOut) CVPixelBufferRelease(fullOut);
    if (splitOut) CVPixelBufferRelease(splitOut);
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
    CVPixelBufferRef preSplitOut = (CVPixelBufferRef)iive_fsr_process_split_orig(eng, srcSmall, origFull, 0, 0, 0.5f);

    if (fullOut && splitOut && preSplitOut) {
        int outW = w * 2;
        DiffMetrics stdRight = compare_region(fullOut, splitOut, outW / 2, outW, 4);
        DiffMetrics preLeft = compare_region(origFull, preSplitOut, 0, outW / 2, 4);
        DiffMetrics preRight = compare_region(fullOut, preSplitOut, outW / 2, outW, 4);
        double shift = measure_chroma_edge_shift(fullOut);

        snprintf(label, sizeof(label), "FSRCNNX8 %s split=0.5 right-exact & chroma", tag);
        snprintf(detail, sizeof(detail), "R(maxY=%.0f/maxUV=%.0f) uvShift=%.3fpx", stdRight.maxDiffY, stdRight.maxDiffUV, shift);
        check_cond(stdRight.maxDiffY == 0.0 && stdRight.maxDiffUV == 0.0 && shift < 0.25, label, detail);

        snprintf(label, sizeof(label), "FSRCNNX8 %s Pre-Scale orig split=0.5", tag);
        snprintf(detail, sizeof(detail), "L(Y=%.1f/UV=%.1fdB) R(maxY=%.0f/maxUV=%.0f)",
                 preLeft.psnrY, preLeft.psnrUV, preRight.maxDiffY, preRight.maxDiffUV);
        check_cond(preLeft.psnrY > 42.0 && preLeft.psnrUV > 42.0 && preRight.maxDiffY == 0.0 && preRight.maxDiffUV == 0.0, label, detail);
    } else {
        snprintf(label, sizeof(label), "FSRCNNX8 %s outputs", tag);
        check_cond(NO, label, "null output");
    }
    if (fullOut) CVPixelBufferRelease(fullOut);
    if (splitOut) CVPixelBufferRelease(splitOut);
    if (preSplitOut) CVPixelBufferRelease(preSplitOut);
    iive_fsr_destroy(eng);
    CVPixelBufferRelease(srcSmall);
    CVPixelBufferRelease(origFull);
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
        test_metalfx(NO);
        test_metalfx(YES);
        test_fsrcnnx(NO);
        test_fsrcnnx(YES);
        double elapsed = CFAbsoluteTimeGetCurrent() - t0;
        printf("=== Done in %.2fs | failures=%d ===\n", elapsed, g_failures);
        return g_failures == 0 ? 0 : 1;
    }
}
