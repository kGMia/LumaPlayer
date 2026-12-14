/* SPDX-License-Identifier: GPL-3.0-or-later
 * Share IOSurfaces between our filters without guessing AVBuffer opaque layouts,
 * and directly ingest zero-copy VideoToolbox hardware-decoded CVPixelBuffers.
 * The registry does not own extra frames. Entries live exactly as long as their
 * read-only AVBuffer; the mutex covers lookup/retain and final removal.
 */
#include <stdlib.h>
#include <math.h>
#include <pthread.h>
#include <libavutil/buffer.h>
#include <libavutil/hwcontext.h>
#include <libavutil/pixfmt.h>
#include "video/mp_image.h"
#include "video/img_format.h"
#include "video/sws_utils.h"
#include "iive_surface.h"
#include "IIVEApple.h"
struct surface {
    AVBuffer *identity;
    CVPixelBufferRef pixels;
    struct surface *next;
};
struct vt_frames_entry {
    int w;
    int h;
    bool is_p010;
    AVBufferRef *ref;
};
#define IIVE_VT_FRAMES_CACHE_MAX 8
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static struct surface *surfaces;
static AVBufferRef *vt_device_ctx;
static struct vt_frames_entry vt_frames_cache[IIVE_VT_FRAMES_CACHE_MAX];
static int vt_frames_cache_next;

static AVBufferRef *acquire_vt_hwframes_ctx(int w, int h, bool is_p010) {
    pthread_mutex_lock(&mutex);
    for (int i = 0; i < IIVE_VT_FRAMES_CACHE_MAX; i++) {
        if (vt_frames_cache[i].ref &&
            vt_frames_cache[i].w == w &&
            vt_frames_cache[i].h == h &&
            vt_frames_cache[i].is_p010 == is_p010) {
            AVBufferRef *hit = av_buffer_ref(vt_frames_cache[i].ref);
            pthread_mutex_unlock(&mutex);
            return hit;
        }
    }
    if (!vt_device_ctx) {
        if (av_hwdevice_ctx_create(&vt_device_ctx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) < 0) {
            vt_device_ctx = NULL;
            pthread_mutex_unlock(&mutex);
            return NULL;
        }
    }
    AVBufferRef *fref = av_hwframe_ctx_alloc(vt_device_ctx);
    if (!fref) {
        pthread_mutex_unlock(&mutex);
        return NULL;
    }
    AVHWFramesContext *fctx = (AVHWFramesContext *)fref->data;
    fctx->format = AV_PIX_FMT_VIDEOTOOLBOX;
    fctx->sw_format = is_p010 ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12;
    fctx->width = w;
    fctx->height = h;
    if (av_hwframe_ctx_init(fref) < 0) {
        av_buffer_unref(&fref);
        pthread_mutex_unlock(&mutex);
        return NULL;
    }
    int slot = vt_frames_cache_next % IIVE_VT_FRAMES_CACHE_MAX;
    vt_frames_cache_next++;
    av_buffer_unref(&vt_frames_cache[slot].ref);
    vt_frames_cache[slot] = (struct vt_frames_entry){
        .w = w, .h = h, .is_p010 = is_p010, .ref = fref
    };
    AVBufferRef *ret = av_buffer_ref(fref);
    pthread_mutex_unlock(&mutex);
    return ret;
}

static void release_vt_surface(void *opaque, uint8_t *unused) {
    (void)unused;
    if (opaque)
        CVPixelBufferRelease((CVPixelBufferRef)opaque);
}

static void release_surface(void *opaque, uint8_t *unused) {
    (void)unused;
    struct surface *entry=opaque;
    pthread_mutex_lock(&mutex);
    struct surface **link=&surfaces;
    while (*link && *link!=entry) link=&(*link)->next;
    if (*link) *link=entry->next;
    pthread_mutex_unlock(&mutex);
    CVPixelBufferUnlockBaseAddress(entry->pixels,kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(entry->pixels);
    free(entry);
}
static enum pl_color_system iive_color_system_from_cv(CVPixelBufferRef pixels, enum pl_color_system fallback) {
    CFTypeRef mat = CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, NULL);
    enum pl_color_system sys = fallback;
    if (mat) {
        if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_709_2)) {
            sys = PL_COLOR_SYSTEM_BT_709;
        } else if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_601_4) ||
                   CFEqual(mat, kCVImageBufferYCbCrMatrix_SMPTE_240M_1995)) {
            sys = PL_COLOR_SYSTEM_BT_601;
        } else if (CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_2020)) {
            sys = PL_COLOR_SYSTEM_BT_2020_NC;
        }
        CFRelease(mat);
    }
    return sys;
}

static enum pl_color_primaries iive_color_primaries_from_cv(CVPixelBufferRef pixels, enum pl_color_primaries fallback) {
    CFTypeRef prim = CVBufferCopyAttachment(pixels, kCVImageBufferColorPrimariesKey, NULL);
    enum pl_color_primaries out = fallback;
    if (prim) {
        if (CFEqual(prim, kCVImageBufferColorPrimaries_ITU_R_2020)) {
            out = PL_COLOR_PRIM_BT_2020;
        } else if (CFEqual(prim, kCVImageBufferColorPrimaries_ITU_R_709_2)) {
            out = PL_COLOR_PRIM_BT_709;
        } else if (CFEqual(prim, kCVImageBufferColorPrimaries_P3_D65)) {
            out = PL_COLOR_PRIM_DISPLAY_P3;
        }
        CFRelease(prim);
    }
    return out;
}

static enum pl_color_transfer iive_color_transfer_from_cv(CVPixelBufferRef pixels, enum pl_color_transfer fallback) {
    CFTypeRef trc = CVBufferCopyAttachment(pixels, kCVImageBufferTransferFunctionKey, NULL);
    enum pl_color_transfer out = fallback;
    if (trc) {
        if (CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)) {
            out = PL_COLOR_TRC_PQ;
        } else if (CFEqual(trc, kCVImageBufferTransferFunction_ITU_R_2100_HLG)) {
            out = PL_COLOR_TRC_HLG;
        } else if (CFEqual(trc, kCVImageBufferTransferFunction_ITU_R_709_2)) {
            out = PL_COLOR_TRC_BT_1886;
        } else if (CFEqual(trc, kCVImageBufferTransferFunction_sRGB)) {
            out = PL_COLOR_TRC_SRGB;
        }
        CFRelease(trc);
    }
    return out;
}

struct mp_image *iive_surface_wrap(CVPixelBufferRef pixels, struct mp_image *attributes) {
    if (!pixels) return NULL;
    OSType fmt = CVPixelBufferGetPixelFormatType(pixels);
    bool is_p010 = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    bool is_nv12 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    if ((!is_nv12 && !is_p010) ||
        CVPixelBufferGetPlaneCount(pixels)!=2 || !CVPixelBufferGetIOSurface(pixels)) {
        CVPixelBufferRelease(pixels); return NULL;
    }
    int w = (int)CVPixelBufferGetWidth(pixels);
    int h = (int)CVPixelBufferGetHeight(pixels);
    enum mp_imgfmt sw_fmt = is_p010 ? IMGFMT_P010 : IMGFMT_NV12;

    // Zero-copy VideoToolbox hardware frame fast path: avoids CPU base-address lock
    // and Vulkan Staging Buffer re-upload in vo=gpu-next (libplacebo binds IOSurface directly).
    AVBufferRef *hwctx = acquire_vt_hwframes_ctx(w, h, is_p010);
    if (hwctx) {
        if (!is_p010) {
            if (!CVBufferHasAttachment(pixels, kCVImageBufferYCbCrMatrixKey)) {
                CFStringRef fallbackMat = (attributes->params.repr.sys == PL_COLOR_SYSTEM_BT_601)
                    ? kCVImageBufferYCbCrMatrix_ITU_R_601_4
                    : (attributes->params.repr.sys == PL_COLOR_SYSTEM_BT_2020_NC
                        ? kCVImageBufferYCbCrMatrix_ITU_R_2020
                        : kCVImageBufferYCbCrMatrix_ITU_R_709_2);
                CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, fallbackMat, kCVAttachmentMode_ShouldPropagate);
            }
            if (!CVBufferHasAttachment(pixels, kCVImageBufferColorPrimariesKey))
                CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
            if (!CVBufferHasAttachment(pixels, kCVImageBufferTransferFunctionKey))
                CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
            if (!CVBufferHasAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey))
                CVBufferSetAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
        }
        struct mp_image *out = mp_image_new_dummy_ref(NULL);
        if (!out) {
            av_buffer_unref(&hwctx);
            CVPixelBufferRelease(pixels);
            return NULL;
        }
        out->bufs[0] = av_buffer_create((uint8_t *)pixels, 0, release_vt_surface, pixels, AV_BUFFER_FLAG_READONLY);
        if (!out->bufs[0]) {
            av_buffer_unref(&hwctx);
            talloc_free(out);
            CVPixelBufferRelease(pixels);
            return NULL;
        }
        mp_image_sethwfmt(out, IMGFMT_VIDEOTOOLBOX, sw_fmt);
        mp_image_set_size(out, w, h);
        out->planes[3] = (uint8_t *)pixels;
        out->hwctx = hwctx;
        struct pl_bit_encoding wrapped_bits = out->params.repr.bits;
        mp_image_copy_attributes(out, attributes);
        out->params.repr.bits = wrapped_bits;
        out->params.hw_subfmt = sw_fmt;
        if (is_p010) {
            enum pl_color_system fallback = (out->params.repr.sys != PL_COLOR_SYSTEM_UNKNOWN)
                ? out->params.repr.sys : PL_COLOR_SYSTEM_BT_2020_NC;
            out->params.repr.sys = iive_color_system_from_cv(pixels, fallback);
        } else {
            enum pl_color_system fallback = (out->params.repr.sys == PL_COLOR_SYSTEM_BT_601 ||
                                             out->params.repr.sys == PL_COLOR_SYSTEM_BT_2020_NC)
                ? out->params.repr.sys : PL_COLOR_SYSTEM_BT_709;
            out->params.repr.sys = iive_color_system_from_cv(pixels, fallback);
        }
        out->params.color.primaries = iive_color_primaries_from_cv(pixels, out->params.color.primaries);
        out->params.color.transfer = iive_color_transfer_from_cv(pixels, out->params.color.transfer);
        out->params.repr.levels = PL_COLOR_LEVELS_LIMITED;
        CFTypeRef loc = CVBufferCopyAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, NULL);
        if (loc && CFEqual(loc, kCVImageBufferChromaLocation_Center)) {
            out->params.chroma_location = PL_CHROMA_CENTER;
        } else if (loc && CFEqual(loc, kCVImageBufferChromaLocation_Left)) {
            out->params.chroma_location = PL_CHROMA_LEFT;
        } else if (is_p010 && attributes->params.chroma_location != PL_CHROMA_UNKNOWN) {
            out->params.chroma_location = attributes->params.chroma_location;
        } else {
            out->params.chroma_location = PL_CHROMA_CENTER;
        }
        if (loc) CFRelease(loc);
        struct mp_rect crop = attributes->params.crop;
        out->params.crop = (struct mp_rect){
            .x0 = lrint((double)crop.x0 * out->w / attributes->w), .y0 = lrint((double)crop.y0 * out->h / attributes->h),
            .x1 = lrint((double)crop.x1 * out->w / attributes->w), .y1 = lrint((double)crop.y1 * out->h / attributes->h)};
        return out;
    }

    // Fallback software path if AVHWFramesContext allocation is unavailable.
    if (CVPixelBufferLockBaseAddress(pixels,kCVPixelBufferLock_ReadOnly)) {
        CVPixelBufferRelease(pixels); return NULL;
    }
    struct surface *entry=calloc(1,sizeof(*entry));
    if (!entry) {CVPixelBufferUnlockBaseAddress(pixels,kCVPixelBufferLock_ReadOnly);CVPixelBufferRelease(pixels);return NULL;}
    entry->pixels=pixels;
    struct mp_image view={0}; mp_image_setfmt(&view, sw_fmt);
    mp_image_set_size(&view,w,h);
    for (int i=0;i<2;i++) {view.planes[i]=CVPixelBufferGetBaseAddressOfPlane(pixels,i);view.stride[i]=CVPixelBufferGetBytesPerRowOfPlane(pixels,i);}
    struct mp_image *out=mp_image_new_dummy_ref(&view);
    out->bufs[0]=av_buffer_create(NULL,0,release_surface,entry,AV_BUFFER_FLAG_READONLY);
    if (!out->bufs[0]) {talloc_free(out);release_surface(entry,NULL);return NULL;}
    entry->identity=out->bufs[0]->buffer;
    pthread_mutex_lock(&mutex);entry->next=surfaces;surfaces=entry;pthread_mutex_unlock(&mutex);
    struct pl_bit_encoding wrapped_bits = out->params.repr.bits;
    mp_image_copy_attributes(out,attributes);
    out->params.repr.bits = wrapped_bits;
    out->params.hw_subfmt=0;
    if (is_p010) {
        enum pl_color_system fallback = (out->params.repr.sys != PL_COLOR_SYSTEM_UNKNOWN)
            ? out->params.repr.sys : PL_COLOR_SYSTEM_BT_2020_NC;
        out->params.repr.sys = iive_color_system_from_cv(pixels, fallback);
    } else {
        enum pl_color_system fallback = (out->params.repr.sys == PL_COLOR_SYSTEM_BT_601 ||
                                         out->params.repr.sys == PL_COLOR_SYSTEM_BT_2020_NC)
            ? out->params.repr.sys : PL_COLOR_SYSTEM_BT_709;
        out->params.repr.sys = iive_color_system_from_cv(pixels, fallback);
    }
    out->params.color.primaries = iive_color_primaries_from_cv(pixels, out->params.color.primaries);
    out->params.color.transfer = iive_color_transfer_from_cv(pixels, out->params.color.transfer);
    out->params.repr.levels=PL_COLOR_LEVELS_LIMITED;
    CFTypeRef sw_loc = CVBufferCopyAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, NULL);
    if (sw_loc && CFEqual(sw_loc, kCVImageBufferChromaLocation_Center)) {
        out->params.chroma_location = PL_CHROMA_CENTER;
    } else if (sw_loc && CFEqual(sw_loc, kCVImageBufferChromaLocation_Left)) {
        out->params.chroma_location = PL_CHROMA_LEFT;
    } else if (is_p010 && attributes->params.chroma_location != PL_CHROMA_UNKNOWN) {
        out->params.chroma_location = attributes->params.chroma_location;
    } else {
        out->params.chroma_location = PL_CHROMA_CENTER;
    }
    if (sw_loc) CFRelease(sw_loc);
    struct mp_rect crop=attributes->params.crop;
    out->params.crop=(struct mp_rect){
        .x0=lrint((double)crop.x0*out->w/attributes->w),.y0=lrint((double)crop.y0*out->h/attributes->h),
        .x1=lrint((double)crop.x1*out->w/attributes->w),.y1=lrint((double)crop.y1*out->h/attributes->h)};
    return out;
}
static enum mp_imgfmt vt_software_imgfmt(CVPixelBufferRef p) {
    if (!p || CVPixelBufferGetPlaneCount(p)!=2 || !CVPixelBufferGetIOSurface(p)) return 0;
    OSType fmt=CVPixelBufferGetPixelFormatType(p);
    if (fmt==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        fmt==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return IMGFMT_NV12;
    if (fmt==kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
        fmt==kCVPixelFormatType_420YpCbCr10BiPlanarFullRange) return IMGFMT_P010;
    return 0;
}
static bool iive_is_sdr_color(const struct mp_image *img) {
    if (!img) return false;
    enum pl_color_primaries prim = img->params.color.primaries;
    enum pl_color_transfer trc = img->params.color.transfer;
    bool valid_prim = prim == PL_COLOR_PRIM_BT_709 ||
        prim == PL_COLOR_PRIM_DISPLAY_P3 ||
        prim == PL_COLOR_PRIM_BT_2020 ||
        prim == PL_COLOR_PRIM_BT_601_525 ||
        prim == PL_COLOR_PRIM_BT_601_625 ||
        prim == PL_COLOR_PRIM_EBU_3213;
    bool valid_trc = trc == PL_COLOR_TRC_BT_1886 ||
        trc == PL_COLOR_TRC_SRGB ||
        trc == PL_COLOR_TRC_GAMMA22 ||
        trc == PL_COLOR_TRC_GAMMA28;
    return valid_prim && valid_trc;
}
static bool iive_is_sdr_bt709_matrix(const struct mp_image *img) {
    return iive_is_sdr_color(img) && img->params.repr.sys == PL_COLOR_SYSTEM_BT_709;
}
bool iive_surface_normalize_with_sig(struct iive_normalizer *normalizer, CVPixelBufferRef dst, const struct mp_image *img, uint8_t out_sig[512]) {
    if (!img || (img->fields & MP_IMGFIELD_INTERLACED) || img->imgfmt!=IMGFMT_VIDEOTOOLBOX || !img->planes[3] ||
        !iive_is_sdr_color(img) ||
        (img->params.repr.sys!=PL_COLOR_SYSTEM_BT_709 && img->params.repr.sys!=PL_COLOR_SYSTEM_BT_601) ||
        (img->params.chroma_location!=PL_CHROMA_CENTER && img->params.chroma_location!=PL_CHROMA_LEFT) ||
        (img->params.repr.levels!=PL_COLOR_LEVELS_LIMITED && img->params.repr.levels!=PL_COLOR_LEVELS_FULL))return false;
    CVPixelBufferRef source=(CVPixelBufferRef)img->planes[3];
    enum mp_imgfmt sw_fmt=vt_software_imgfmt(source);
    if (img->w!=(int)CVPixelBufferGetWidth(source) || img->h!=(int)CVPixelBufferGetHeight(source) ||
        (sw_fmt!=IMGFMT_NV12 && sw_fmt!=IMGFMT_P010))return false;
    if (!normalizer->attempted) {
        normalizer->attempted=true;
        normalizer->engine=iive_nv12_create();
    }
    return iive_nv12_normalize_matrix_and_sig(normalizer->engine,source,dst,
        img->params.repr.levels==PL_COLOR_LEVELS_FULL,
        img->params.chroma_location==PL_CHROMA_LEFT,
        img->params.repr.sys==PL_COLOR_SYSTEM_BT_601,
        out_sig);
}
bool iive_surface_normalize(struct iive_normalizer *normalizer, CVPixelBufferRef dst, const struct mp_image *img) {
    return iive_surface_normalize_with_sig(normalizer, dst, img, NULL);
}
void iive_surface_normalizer_destroy(struct iive_normalizer *normalizer) {
    iive_nv12_destroy(normalizer->engine);
    *normalizer=(struct iive_normalizer){0};
}
bool iive_surface_luma_sig(struct iive_normalizer *normalizer, CVPixelBufferRef buf, uint8_t sig[512]) {
    if (!buf || !sig) return false;
    if (normalizer && CVPixelBufferGetIOSurface(buf)) {
        if (!normalizer->attempted) {
            normalizer->attempted = true;
            normalizer->engine = iive_nv12_create();
        }
        if (normalizer->engine && iive_nv12_luma_sig(normalizer->engine, buf, sig)) {
            return true;
        }
    }
    if (CVPixelBufferLockBaseAddress(buf, kCVPixelBufferLock_ReadOnly)) return false;
    OSType fmt = CVPixelBufferGetPixelFormatType(buf);
    bool is_p010 = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                    fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
    bool is_bgra = (fmt == kCVPixelFormatType_32BGRA);
    const uint8_t *p = is_bgra ? CVPixelBufferGetBaseAddress(buf) : CVPixelBufferGetBaseAddressOfPlane(buf, 0);
    const uint8_t *p_uv = is_bgra ? NULL : CVPixelBufferGetBaseAddressOfPlane(buf, 1);
    int w = (int)CVPixelBufferGetWidth(buf), h = (int)CVPixelBufferGetHeight(buf);
    int uw = is_bgra ? 0 : (int)CVPixelBufferGetWidthOfPlane(buf, 1);
    int uh = is_bgra ? 0 : (int)CVPixelBufferGetHeightOfPlane(buf, 1);
    size_t stride = is_bgra ? CVPixelBufferGetBytesPerRow(buf) : CVPixelBufferGetBytesPerRowOfPlane(buf, 0);
    size_t uv_stride = is_bgra ? 0 : CVPixelBufferGetBytesPerRowOfPlane(buf, 1);
    if (!p || w <= 0 || h <= 0) { CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly); return false; }
    int x0 = w / 8, x1 = w - x0, y0 = h / 7, y1 = h - y0;
    if (x1 - x0 < 24 || y1 - y0 < 16) { x0 = 0; x1 = w; y0 = 0; y1 = h; }
    int cell_w = (x1 - x0) / 6; if (cell_w < 4) cell_w = 4;
    int cell_h = (y1 - y0) / 4; if (cell_h < 4) cell_h = 4;
    int step_x = cell_w / 8; if (step_x < 1) step_x = 1;
    int step_y = cell_h / 8; if (step_y < 1) step_y = 1;
    int idx = 0;
    for (int gy = 0; gy < 4; gy++) {
        int by0 = y0 + gy * cell_h;
        for (int gx = 0; gx < 6; gx++) {
            int bx0 = x0 + gx * cell_w;
            int blk = gy * 6 + gx;
            int cb_sum = 0, cr_sum = 0;
            for (int sy = 0; sy < 4; sy++) {
                int sub_y0 = by0 + (sy * cell_h) / 4;
                for (int sx = 0; sx < 4; sx++) {
                    int sub_x0 = bx0 + (sx * cell_w) / 4;
                    int ysum = 0;
                    for (int iy = 0; iy < 2; iy++) {
                        int y = sub_y0 + iy * step_y; if (y >= h) y = h - 1;
                        for (int ix = 0; ix < 2; ix++) {
                            int x = sub_x0 + ix * step_x; if (x >= w) x = w - 1;
                            if (is_p010) {
                                const uint16_t *r16 = (const uint16_t *)(p + (size_t)y * stride);
                                ysum += (int)(r16[x] >> 8);
                            } else if (is_bgra) {
                                const uint8_t *px = p + (size_t)y * stride + (size_t)x * 4;
                                ysum += (77 * px[2] + 150 * px[1] + 29 * px[0]) >> 8;
                            } else {
                                ysum += p[(size_t)y * stride + (size_t)x];
                            }
                        }
                    }
                    sig[idx++] = (uint8_t)((ysum + 2) >> 2);
                    int cy = sub_y0; if (cy >= h) cy = h - 1;
                    int cx = sub_x0; if (cx >= w) cx = w - 1;
                    if (is_bgra) {
                        const uint8_t *px = p + (size_t)cy * stride + (size_t)cx * 4;
                        double r = px[2] / 255.0, g = px[1] / 255.0, b = px[0] / 255.0;
                        int cb = (int)lround(128.0 + (-0.114572 * r - 0.385428 * g + 0.500000 * b) * 224.0);
                        int cr = (int)lround(128.0 + ( 0.500000 * r - 0.454153 * g - 0.045847 * b) * 224.0);
                        cb_sum += cb < 0 ? 0 : (cb > 255 ? 255 : cb);
                        cr_sum += cr < 0 ? 0 : (cr > 255 ? 255 : cr);
                    } else if (p_uv && uw > 0 && uh > 0) {
                        int ux = cx >> 1; if (ux >= uw) ux = uw - 1;
                        int uy = cy >> 1; if (uy >= uh) uy = uh - 1;
                        if (is_p010) {
                            const uint16_t *uv16 = (const uint16_t *)(p_uv + (size_t)uy * uv_stride);
                            cb_sum += (int)(uv16[ux * 2] >> 8);
                            cr_sum += (int)(uv16[ux * 2 + 1] >> 8);
                        } else {
                            const uint8_t *uv8 = p_uv + (size_t)uy * uv_stride;
                            cb_sum += uv8[ux * 2];
                            cr_sum += uv8[ux * 2 + 1];
                        }
                    } else {
                        cb_sum += 128;
                        cr_sum += 128;
                    }
                }
            }
            sig[384 + blk] = (uint8_t)((cb_sum + 8) >> 4);
            sig[408 + blk] = (uint8_t)((cr_sum + 8) >> 4);
        }
    }
    sig[432] = 1;
    memset(sig + 433, 0, 512 - 433);
    CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);
    return true;
}
bool iive_surface_supported_input(const struct mp_image *img) {
    if (!img) return false;
    // mp_image_sethwfmt() sets img->fmt to the *software* subformat descriptor.
    // Test the storage format instead, or VT NV12/P010 is sent to swscale as if
    // planes[0..1] held pixels (the CVPixelBuffer actually lives in planes[3]).
    if (!(mp_imgfmt_get_desc(img->imgfmt).flags & MP_IMGFLAG_HWACCEL))
        return mp_sws_supported_format(img->imgfmt);
    if (img->imgfmt!=IMGFMT_VIDEOTOOLBOX || !img->planes[3]) return false;
    CVPixelBufferRef p=(CVPixelBufferRef)img->planes[3];
    enum mp_imgfmt sw_fmt=vt_software_imgfmt(p);
    return sw_fmt && img->w==(int)CVPixelBufferGetWidth(p) && img->h==(int)CVPixelBufferGetHeight(p) &&
        mp_sws_supported_format(sw_fmt);
}
int iive_surface_scale_input(struct mp_sws_context *sws, struct mp_image *dst, struct mp_image *src) {
    if (!src || !dst) return -1;
    if (!(mp_imgfmt_get_desc(src->imgfmt).flags & MP_IMGFLAG_HWACCEL)) {
        if (src->params.repr.sys == PL_COLOR_SYSTEM_DOLBYVISION) {
            struct mp_image sw_view = *src;
            sw_view.params.repr.sys = (src->params.sys_orig != PL_COLOR_SYSTEM_UNKNOWN &&
                                       src->params.sys_orig != PL_COLOR_SYSTEM_DOLBYVISION)
                ? src->params.sys_orig : PL_COLOR_SYSTEM_BT_2020_NC;
            return mp_sws_scale(sws, dst, &sw_view);
        }
        return mp_sws_scale(sws,dst,src);
    }
    if (src->imgfmt!=IMGFMT_VIDEOTOOLBOX || !src->planes[3]) return -1;
    CVPixelBufferRef p=(CVPixelBufferRef)src->planes[3];
    enum mp_imgfmt sw_fmt=vt_software_imgfmt(p);
    if (!sw_fmt || CVPixelBufferLockBaseAddress(p,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess) return -1;
    struct mp_image view=*src;
    mp_image_setfmt(&view,sw_fmt);
    mp_image_set_size(&view,src->w,src->h);
    view.params.hw_subfmt=0;
    if (view.params.repr.sys == PL_COLOR_SYSTEM_DOLBYVISION) {
        view.params.repr.sys = (src->params.sys_orig != PL_COLOR_SYSTEM_UNKNOWN &&
                                src->params.sys_orig != PL_COLOR_SYSTEM_DOLBYVISION)
            ? src->params.sys_orig : PL_COLOR_SYSTEM_BT_2020_NC;
    }
    for (int i=0;i<2;i++) {
        view.planes[i]=CVPixelBufferGetBaseAddressOfPlane(p,i);
        view.stride[i]=CVPixelBufferGetBytesPerRowOfPlane(p,i);
    }
    int result=mp_sws_scale(sws,dst,&view);
    CVPixelBufferUnlockBaseAddress(p,kCVPixelBufferLock_ReadOnly);
    return result;
}
// Shared inputs must already satisfy the model's pixel contract. Attachments on
// decoder-owned buffers are read-only here: relabeling chroma is not resampling.
static bool iive_is_supported_sdr(const struct mp_image *img) {
    return img && img->params.repr.levels == PL_COLOR_LEVELS_LIMITED &&
        img->params.repr.sys == PL_COLOR_SYSTEM_BT_709 &&
        img->params.color.primaries == PL_COLOR_PRIM_BT_709 &&
        img->params.color.transfer == PL_COLOR_TRC_BT_1886 &&
        img->params.chroma_location == PL_CHROMA_CENTER;
}
static bool attachment_matches(CVPixelBufferRef pixels, CFStringRef key, CFStringRef expected) {
    CFTypeRef value = CVBufferCopyAttachment(pixels, key, NULL);
    bool matches = value && CFEqual(value, expected);
    if (value) CFRelease(value);
    return matches;
}
CVPixelBufferRef iive_surface_acquire_fsr_nv12(const struct mp_image *img, bool *out_left) {
    if(!img || (img->fields & MP_IMGFIELD_INTERLACED) || img->imgfmt!=IMGFMT_VIDEOTOOLBOX || !img->planes[3] ||
       img->params.repr.levels!=PL_COLOR_LEVELS_LIMITED || !iive_is_sdr_bt709_matrix(img) ||
       (img->params.chroma_location!=PL_CHROMA_CENTER && img->params.chroma_location!=PL_CHROMA_LEFT))return NULL;
    CVPixelBufferRef pixels=(CVPixelBufferRef)img->planes[3];
    if(CVPixelBufferGetPixelFormatType(pixels)!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
       CVPixelBufferGetPlaneCount(pixels)!=2 || !CVPixelBufferGetIOSurface(pixels) ||
       img->w!=(int)CVPixelBufferGetWidth(pixels) || img->h!=(int)CVPixelBufferGetHeight(pixels))return NULL;
    if(out_left)*out_left=(img->params.chroma_location==PL_CHROMA_LEFT);
    return CVPixelBufferRetain(pixels);
}
CVPixelBufferRef iive_surface_acquire_fsr_left(const struct mp_image *img) {
    bool left=false;
    if(!img || img->params.chroma_location!=PL_CHROMA_LEFT)return NULL;
    return iive_surface_acquire_fsr_nv12(img,&left);
}
bool iive_surface_is_sdr_p010(const struct mp_image *img) {
    if(!img || (img->fields & MP_IMGFIELD_INTERLACED) || img->imgfmt!=IMGFMT_VIDEOTOOLBOX || !img->planes[3] ||
       img->params.repr.levels!=PL_COLOR_LEVELS_LIMITED || !iive_is_sdr_bt709_matrix(img) ||
       (img->params.chroma_location!=PL_CHROMA_CENTER && img->params.chroma_location!=PL_CHROMA_LEFT))return false;
    CVPixelBufferRef pixels=(CVPixelBufferRef)img->planes[3];
    return CVPixelBufferGetPixelFormatType(pixels)==kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange &&
        CVPixelBufferGetPlaneCount(pixels)==2 && CVPixelBufferGetIOSurface(pixels)!=NULL &&
        img->w==(int)CVPixelBufferGetWidth(pixels) && img->h==(int)CVPixelBufferGetHeight(pixels);
}
bool iive_surface_is_sdr_10bit(const struct mp_image *img) {
    if (iive_surface_is_sdr_p010(img)) return true;
    if (!img || (img->fields & MP_IMGFIELD_INTERLACED) ||
        (mp_imgfmt_get_desc(img->imgfmt).flags & MP_IMGFLAG_HWACCEL) ||
        img->params.repr.levels != PL_COLOR_LEVELS_LIMITED ||
        !iive_is_sdr_bt709_matrix(img))
        return false;
    return img->params.repr.bits.color_depth >= 10;
}
CVPixelBufferRef iive_surface_acquire_fsr_p010(const struct mp_image *img, bool *out_left) {
    if(!iive_surface_is_sdr_p010(img))return NULL;
    CVPixelBufferRef pixels=(CVPixelBufferRef)img->planes[3];
    if(out_left)*out_left=(img->params.chroma_location==PL_CHROMA_LEFT);
    return CVPixelBufferRetain(pixels);
}
CVPixelBufferRef iive_surface_acquire_hdr_p010_ex(const struct mp_image *img, bool allow_dovi) {
    if(!img || (img->fields & MP_IMGFIELD_INTERLACED) ||
       (!allow_dovi && img->params.repr.sys==PL_COLOR_SYSTEM_DOLBYVISION) ||
       img->params.repr.levels!=PL_COLOR_LEVELS_LIMITED) return NULL;
    enum pl_color_transfer trc = img->params.color.transfer;
    if(trc!=PL_COLOR_TRC_PQ && trc!=PL_COLOR_TRC_HLG) return NULL;
    if (img->imgfmt==IMGFMT_VIDEOTOOLBOX && img->planes[3]) {
        CVPixelBufferRef pixels=(CVPixelBufferRef)img->planes[3];
        if(CVPixelBufferGetPixelFormatType(pixels)!=kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
           CVPixelBufferGetPlaneCount(pixels)!=2 || !CVPixelBufferGetIOSurface(pixels) ||
           img->w!=(int)CVPixelBufferGetWidth(pixels) || img->h!=(int)CVPixelBufferGetHeight(pixels)) return NULL;
        return CVPixelBufferRetain(pixels);
    }
    if (img->imgfmt!=IMGFMT_P010 || !img->bufs[0]) return NULL;
    CVPixelBufferRef result=NULL;
    pthread_mutex_lock(&mutex);
    for (struct surface *s=surfaces;s;s=s->next) {
        if (s->identity!=img->bufs[0]->buffer) continue;
        CVPixelBufferRef p=s->pixels;
        bool same=CVPixelBufferGetPixelFormatType(p)==kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange &&
            img->w==(int)CVPixelBufferGetWidth(p) && img->h==(int)CVPixelBufferGetHeight(p);
        for (int i=0;i<2;i++) same= same && img->planes[i]==CVPixelBufferGetBaseAddressOfPlane(p,i) && img->stride[i]==(int)CVPixelBufferGetBytesPerRowOfPlane(p,i);
        if (same) result=CVPixelBufferRetain(p);
        break;
    }
    pthread_mutex_unlock(&mutex);
    return result;
}
CVPixelBufferRef iive_surface_acquire_hdr_p010(const struct mp_image *img) {
    return iive_surface_acquire_hdr_p010_ex(img, false);
}
CVPixelBufferRef iive_surface_acquire_rife_nv12(const struct mp_image *img, bool *out_left) {
    if (!img || (img->fields & MP_IMGFIELD_INTERLACED) ||
        img->params.repr.levels != PL_COLOR_LEVELS_LIMITED ||
        !iive_is_sdr_bt709_matrix(img) ||
        (img->params.chroma_location != PL_CHROMA_CENTER && img->params.chroma_location != PL_CHROMA_LEFT))
        return NULL;
    bool is_left = (img->params.chroma_location == PL_CHROMA_LEFT);
    if (img->imgfmt == IMGFMT_VIDEOTOOLBOX && img->planes[3]) {
        CVPixelBufferRef p = (CVPixelBufferRef)img->planes[3];
        if (CVPixelBufferGetPixelFormatType(p) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            CVPixelBufferGetPlaneCount(p) != 2 || !CVPixelBufferGetIOSurface(p) ||
            img->w != (int)CVPixelBufferGetWidth(p) || img->h != (int)CVPixelBufferGetHeight(p))
            return NULL;
        CFStringRef expected_chroma = is_left ? kCVImageBufferChromaLocation_Left : kCVImageBufferChromaLocation_Center;
        if (!attachment_matches(p, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2) ||
            !attachment_matches(p, kCVImageBufferChromaLocationTopFieldKey, expected_chroma))
            return NULL;
        if (out_left) *out_left = is_left;
        return CVPixelBufferRetain(p);
    }
    if (is_left || img->imgfmt != IMGFMT_NV12 || !img->bufs[0]) return NULL;
    CVPixelBufferRef result = NULL;
    pthread_mutex_lock(&mutex);
    for (struct surface *s = surfaces; s; s = s->next) {
        if (s->identity != img->bufs[0]->buffer) continue;
        CVPixelBufferRef p = s->pixels;
        bool same = img->w == (int)CVPixelBufferGetWidth(p) && img->h == (int)CVPixelBufferGetHeight(p);
        for (int i = 0; i < 2; i++) same = same && img->planes[i] == CVPixelBufferGetBaseAddressOfPlane(p, i) && img->stride[i] == (int)CVPixelBufferGetBytesPerRowOfPlane(p, i);
        if (same) result = CVPixelBufferRetain(p);
        break;
    }
    pthread_mutex_unlock(&mutex);
    if (result && out_left) *out_left = false;
    return result;
}
CVPixelBufferRef iive_surface_acquire(const struct mp_image *img) {
    if (!iive_is_supported_sdr(img))
        return NULL;
    return iive_surface_acquire_rife_nv12(img, NULL);
}
