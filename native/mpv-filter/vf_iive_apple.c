/* SPDX-License-Identifier: GPL-3.0-or-later
 * Separate mpv build. One serial worker, one job, <=8 ready + <=8 worker output frames.
 * The worker never accesses mpv pins; reset invalidates results by generation.
 * CPU conversion/copies remain explicit. No IINA.app replacement or zero-copy claim.
 */
#include <math.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <time.h>
#include <CoreVideo/CoreVideo.h>
#include "common/common.h"
#include "common/msg.h"
#include "common/tags.h"
#include "filters/filter.h"
#include "filters/filter_internal.h"
#include "filters/user_filters.h"
#include "options/m_option.h"
#include "video/mp_image.h"
#include "video/img_format.h"
#include "video/sws_utils.h"
#include "IIVEApple.h"
#include "IIVEFSR.h"
#include "iive_surface.h"
#include "iive_temporal.h"
#include "iive_latency.h"
#include "iive_profile.h"
#include "iive_queue_budget.h"
#include "iive_preroll.h"
#define CAPACITY 16
struct opts { int mode, factor, quality, max_fps, pre_decimate, max_drop, prefetch, pre_w, pre_h, sr_mode, color_mode; float scale, split, strength, base_nits, peak_nits; bool fallback, dv8; };
struct batch {struct mp_frame frames[CAPACITY]; bool synthesized[CAPACITY]; double enqueued[CAPACITY]; int count;};
struct engine {
    struct mp_sws_context *sws;
    struct iive_normalizer normalizer;
    double input_ms, model_ms, output_ms, pair_span;
    bool timing_valid;
    double gpu_span_ms, cpu_wait_ms;
    void *stream;
    void *sr_stream;
    struct mp_image *previous;
    CVPixelBufferRef previous_pixels, cached_input, cached_output;
    double cached_pre_pts;
    CVPixelBufferRef cached_pre_sr;
    bool cached_left;
    float cached_split;
    uint8_t cached_sig[IIVE_SIG_BYTES];
    bool has_cached_sig;
    struct iive_temporal_state temporal;
    enum iive_cadence_state last_cadence;
    enum iive_scene_event last_scene_event;
    float last_noise_floor;
    float last_grad_orient_diff;
    bool last_regional_mixed;
    uint64_t reused_outputs, preroll_bypassed, duplicate_holds, decimated_frames;
    int width, height, sr_w, sr_h, bad, pairs, mode, sr_mode;
    bool fallback, input_left, frc_random, is_10bit, prev_emitted, allow_dv8;
    uint64_t shared_inputs, copied_inputs, normalized_inputs;
    const char *input_surface;
    const char *state;
};
struct priv {
    struct opts *opts;
    pthread_t thread;
    pthread_mutex_t mutex;
    pthread_cond_t cond;
    bool started, stop, busy, reset_pending, input_ended;
    struct mp_frame job;
    struct batch ready;
    uint64_t generation, job_generation, emitted, generated, stale;
    double speed, job_speed, last_ms, total_ms, peak_ms, source_fps, pair_span;
    struct iive_latency_window latency;
    struct iive_profile_stages profile;
    double submitted_at;
    uint64_t output_frame_bytes;
    int memory_prefetch_limit, effective_prefetch_limit;
    struct iive_queue_timeline queue_timeline;
    double queue_ahead_ms, queue_budget_ms;
    bool time_prefetch_blocked;
    uint64_t time_prefetch_deferrals;
    float split, job_split, strength, job_strength, base_nits, job_base_nits, peak_nits, job_peak_nits;
    uint64_t jobs, shared_inputs, copied_inputs, normalized_inputs, reused_outputs, preroll_bypassed, duplicate_holds, decimated_frames;
    uint64_t scene_cuts, flash_events, fade_frames, mixed_frames, ghost_holds;
    enum iive_cadence_state cadence;
    enum iive_scene_event scene_event;
    float noise_floor;
    float grad_orient_diff;
    bool regional_mixed;
    double input_ms, model_ms, output_ms;
    bool timing_valid, is_10bit;
    double gpu_span_ms, cpu_wait_ms;
    const char *input_surface;
    const char *state;
};
static inline int img_bpp_half(const struct mp_image *img) {
    if (!img) return 8;
    enum mp_imgfmt fmt = (img->imgfmt == IMGFMT_VIDEOTOOLBOX && img->params.hw_subfmt)
        ? img->params.hw_subfmt : img->imgfmt;
    if (fmt == IMGFMT_NV12) return 3;
    if (fmt == IMGFMT_P010) return 6;
    return 8;
}
static double seconds(void) {struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec/1e9;}
static void discard(struct batch *b) {for(int i=0;i<b->count;i++)mp_frame_unref(&b->frames[i]);memset(b,0,sizeof(*b));}
static bool append(struct batch *b, struct mp_frame frame, bool synthesized) {
    if(b->count==CAPACITY){mp_frame_unref(&frame);return false;}
    b->frames[b->count]=frame;b->synthesized[b->count++]=synthesized;return true;
}
static void clear_engine(struct engine *e, bool destroy) {
    if(e->cached_input)CVPixelBufferRelease(e->cached_input);
    if(e->cached_output)CVPixelBufferRelease(e->cached_output);
    if(e->cached_pre_sr)CVPixelBufferRelease(e->cached_pre_sr);
    e->cached_input=e->cached_output=e->cached_pre_sr=NULL;
    e->cached_pre_pts=MP_NOPTS_VALUE;
    e->has_cached_sig=false;
    TA_FREEP(&e->previous);
    if(e->previous_pixels)CVPixelBufferRelease(e->previous_pixels);
    e->previous_pixels=NULL;
    if(destroy){
        if(e->sr_stream){
            if(e->sr_mode==2||e->sr_mode==3)iive_fsr_destroy(e->sr_stream);else iive_apple_destroy(e->sr_stream);
            e->sr_stream=NULL;
        }
        e->sr_mode=0;
        if(e->mode==2||e->mode==3)iive_fsr_destroy(e->stream);else if(e->mode==5)iive_animesr_destroy(e->stream);else if(e->mode==6)iive_bilateral_destroy(e->stream);else iive_apple_destroy(e->stream);
        e->stream=NULL;iive_surface_normalizer_destroy(&e->normalizer);
    } else {
        if(e->sr_stream){
            if(e->sr_mode==2||e->sr_mode==3)iive_fsr_trim(e->sr_stream);else iive_apple_trim(e->sr_stream);
        }
        if(e->stream){
            if(e->mode==2||e->mode==3)iive_fsr_trim(e->stream);else if(e->mode==5)iive_animesr_trim(e->stream);else if(e->mode==6){iive_bilateral_reset_temporal(e->stream);iive_bilateral_trim(e->stream);}else iive_apple_trim(e->stream);
        }
    }
    iive_temporal_reset(&e->temporal);
    e->last_cadence=IIVE_CADENCE_UNKNOWN;e->last_scene_event=IIVE_SCENE_NORMAL;e->last_noise_floor=0.0f;e->last_grad_orient_diff=0.0f;e->last_regional_mixed=false;
    e->prev_emitted=false;e->bad=e->pairs=0;e->pair_span=0;e->fallback=false;e->frc_random=true;e->state="warming";
}
static bool supported(struct mp_image *img, bool fi, int mode, bool allow_dv8) {
    // Allow up to 60fps nominal_fps even in 4x mode because upstream pre-decimation
    // (lavfi fps=...) updates frame PTS spacing while container nominal_fps may stay 60.
    bool is_dovi = (img->params.repr.sys == PL_COLOR_SYSTEM_DOLBYVISION);
    bool dovi_hdr_bl = (img->params.transfer_orig == PL_COLOR_TRC_PQ ||
                        img->params.transfer_orig == PL_COLOR_TRC_HLG) &&
                       (img->params.sys_orig == PL_COLOR_SYSTEM_BT_2020_NC ||
                        img->params.sys_orig == PL_COLOR_SYSTEM_UNKNOWN);
    bool dovi_allowed = is_dovi && dovi_hdr_bl && !fi && (mode == 2 || mode == 3 || mode == 4 || mode == 5) && allow_dv8;
    if(!(img->w>0 && img->h>0 && !(img->w%2) && !(img->h%2) &&
         (!is_dovi || dovi_allowed) &&
         img->pts!=MP_NOPTS_VALUE && isfinite(img->pts) &&
         img->nominal_fps>0 && (!fi || img->nominal_fps<=60.01) && iive_surface_supported_input(img)))
        return false;
    if(mode==2||mode==3) {
        enum pl_color_transfer trc=img->params.color.transfer;
        if(trc==PL_COLOR_TRC_V_LOG || trc==PL_COLOR_TRC_S_LOG1 || trc==PL_COLOR_TRC_S_LOG2)
            return false;
        if(trc==PL_COLOR_TRC_PQ || trc==PL_COLOR_TRC_HLG) {
            enum pl_color_primaries prim=img->params.color.primaries;
            return prim==PL_COLOR_PRIM_BT_2020 || prim==PL_COLOR_PRIM_DISPLAY_P3 || prim==PL_COLOR_PRIM_BT_709;
        }
        return true;
    }
    if(mode==6) {
        enum pl_color_primaries prim=img->params.color.primaries;
        enum pl_color_transfer trc=img->params.color.transfer;
        return (prim==PL_COLOR_PRIM_BT_709 || prim==PL_COLOR_PRIM_DISPLAY_P3 ||
                prim==PL_COLOR_PRIM_BT_601_525 || prim==PL_COLOR_PRIM_BT_601_625 ||
                prim==PL_COLOR_PRIM_EBU_3213) &&
               (trc==PL_COLOR_TRC_BT_1886 || trc==PL_COLOR_TRC_SRGB ||
                trc==PL_COLOR_TRC_GAMMA22 || trc==PL_COLOR_TRC_GAMMA28);
    }
    if(fi || mode==4 || mode==5) {
        enum pl_color_primaries prim=img->params.color.primaries;
        enum pl_color_transfer trc=img->params.color.transfer;
        return (prim==PL_COLOR_PRIM_BT_709 || prim==PL_COLOR_PRIM_DISPLAY_P3 ||
                prim==PL_COLOR_PRIM_BT_2020 || prim==PL_COLOR_PRIM_BT_601_525 ||
                prim==PL_COLOR_PRIM_BT_601_625 || prim==PL_COLOR_PRIM_EBU_3213) &&
               (trc==PL_COLOR_TRC_BT_1886 || trc==PL_COLOR_TRC_SRGB ||
                trc==PL_COLOR_TRC_GAMMA22 || trc==PL_COLOR_TRC_GAMMA28 ||
                trc==PL_COLOR_TRC_PQ || trc==PL_COLOR_TRC_HLG);
    }
    return img->params.color.primaries==PL_COLOR_PRIM_BT_709 &&
        img->params.color.transfer==PL_COLOR_TRC_BT_1886;
}
// Zero-copy IOSurface acquisition for VT hwdec and upstream filters; swscale fallback into pooled NV12/P010.
static CVPixelBufferRef convert_input(struct engine *e, struct mp_image *img, uint8_t *out_sig, bool *has_sig) {
    e->input_left=false;
    if (has_sig) *has_sig = false;
    if (e->is_10bit) {
        bool is_fsr = (e->mode == 2 || e->mode == 3);
        bool is_animesr = (e->mode == 5);
        bool is_bilateral = (e->mode == 6);
        if (is_fsr) e->input_left = (img->params.chroma_location == PL_CHROMA_LEFT);
        CVPixelBufferRef hdr_shared = iive_surface_acquire_hdr_p010_ex(img, e->allow_dv8);
        if (hdr_shared) { e->shared_inputs++; e->input_surface="shared-hdr-p010"; return hdr_shared; }
        CVPixelBufferRef sdr_p010 = iive_surface_acquire_fsr_p010(img, &e->input_left);
        if (sdr_p010) { e->shared_inputs++; e->input_surface=e->input_left?"fused-metal-p010-chroma":"shared-p010-iosurface"; return sdr_p010; }
        CVPixelBufferRef pixels = is_fsr ? iive_fsr_input_10bit(e->stream) : (is_animesr ? iive_animesr_input(e->stream) : (is_bilateral ? iive_bilateral_input(e->stream) : iive_apple_input(e->stream)));
        if (!pixels) return NULL;
        e->copied_inputs++; e->input_surface="swscale-hdr-p010";
        if (CVPixelBufferLockBaseAddress(pixels, 0)) { CVPixelBufferRelease(pixels); return NULL; }
        struct mp_image view={0}; mp_image_setfmt(&view, IMGFMT_P010); mp_image_set_size(&view, img->w, img->h);
        struct pl_bit_encoding dst_bits = view.params.repr.bits;
        view.params.color = img->params.color; view.params.repr = img->params.repr;
        view.params.repr.bits = dst_bits;
        view.params.chroma_location = img->params.chroma_location != PL_CHROMA_UNKNOWN ? img->params.chroma_location : PL_CHROMA_CENTER;
        if (view.params.repr.sys == PL_COLOR_SYSTEM_UNKNOWN || view.params.repr.sys == PL_COLOR_SYSTEM_DOLBYVISION) view.params.repr.sys = PL_COLOR_SYSTEM_BT_2020_NC;
        view.params.repr.levels = PL_COLOR_LEVELS_LIMITED;
        for (int i=0;i<2;i++) { view.planes[i]=CVPixelBufferGetBaseAddressOfPlane(pixels,i); view.stride[i]=CVPixelBufferGetBytesPerRowOfPlane(pixels,i); }
        int result = iive_surface_scale_input(e->sws, &view, img); mp_image_unref_data(&view);
        CVPixelBufferUnlockBaseAddress(pixels, 0);
        if (result < 0) { CVPixelBufferRelease(pixels); return NULL; }
        CFStringRef cvMat = (img->params.repr.sys == PL_COLOR_SYSTEM_BT_709) ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_2020;
        CFStringRef cvPrim = (img->params.color.primaries == PL_COLOR_PRIM_DISPLAY_P3) ? kCVImageBufferColorPrimaries_P3_D65 : (img->params.color.primaries == PL_COLOR_PRIM_BT_709 ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_ITU_R_2020);
        CFStringRef cvTrc = (img->params.color.transfer == PL_COLOR_TRC_HLG) ? kCVImageBufferTransferFunction_ITU_R_2100_HLG
            : (img->params.color.transfer == PL_COLOR_TRC_PQ ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
            : (img->params.color.transfer == PL_COLOR_TRC_SRGB ? kCVImageBufferTransferFunction_sRGB : kCVImageBufferTransferFunction_ITU_R_709_2));
        CFStringRef cvLoc = (view.params.chroma_location == PL_CHROMA_LEFT) ? kCVImageBufferChromaLocation_Left : kCVImageBufferChromaLocation_Center;
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, cvMat, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, cvLoc, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey, cvPrim, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey, cvTrc, kCVAttachmentMode_ShouldPropagate);
        return pixels;
    }
    CVPixelBufferRef shared=iive_surface_acquire(img);
    if(shared){e->shared_inputs++;e->input_surface="shared-iosurface";return shared;}
    bool is_fsr = (e->mode == 2 || e->mode == 3);
    bool is_animesr = (e->mode == 5);
    bool is_bilateral = (e->mode == 6);
    // Apple FRC (RGBA16F), MetalFX, AnimeSR, Bilateral, and FSRCNNX (per-frame chroma siting in processBatch)
    // resample left-sited chroma in-shader, enabling 100% zero-copy VT NV12 input.
    bool accepts_left_nv12 = is_fsr || (e->stream && (is_animesr ? iive_animesr_accepts_left_chroma(e->stream) : (is_bilateral ? iive_bilateral_accepts_left_chroma(e->stream) : iive_apple_accepts_left_chroma(e->stream))));
    if(accepts_left_nv12 && (shared=iive_surface_acquire_fsr_nv12(img,&e->input_left))) {
        e->shared_inputs++;
        e->input_surface=e->input_left?"fused-metal-chroma":"shared-iosurface";
        return shared;
    }
    if(is_fsr && (shared=iive_surface_acquire_fsr_p010(img,&e->input_left))) {
        e->shared_inputs++;
        e->input_surface=e->input_left?"fused-metal-p010-chroma":"shared-p010-iosurface";
        return shared;
    }
    CVPixelBufferRef pixels=is_fsr?iive_fsr_input(e->stream):(is_animesr?iive_animesr_input(e->stream):(is_bilateral?iive_bilateral_input(e->stream):iive_apple_input(e->stream)));
    if(!pixels)return NULL;
    if(iive_surface_normalize_with_sig(&e->normalizer,pixels,img,out_sig)) {
        if (out_sig && has_sig) *has_sig = true;
        e->normalized_inputs++;e->input_surface="metal-normalized";return pixels;
    }
    e->copied_inputs++;e->input_surface="swscale-copy";
    if(CVPixelBufferLockBaseAddress(pixels,0)){CVPixelBufferRelease(pixels);return NULL;}
    struct mp_image view={0};mp_image_setfmt(&view,IMGFMT_NV12);mp_image_set_size(&view,img->w,img->h);
    struct pl_bit_encoding dst_bits=view.params.repr.bits;
    view.params.color=img->params.color;view.params.repr=img->params.repr;
    view.params.repr.bits=dst_bits;
    view.params.chroma_location=PL_CHROMA_CENTER;
    view.params.repr.sys=PL_COLOR_SYSTEM_BT_709;view.params.repr.levels=PL_COLOR_LEVELS_LIMITED;
    for(int i=0;i<2;i++){view.planes[i]=CVPixelBufferGetBaseAddressOfPlane(pixels,i);view.stride[i]=CVPixelBufferGetBytesPerRowOfPlane(pixels,i);}
    int result=iive_surface_scale_input(e->sws,&view,img);mp_image_unref_data(&view);
    CVPixelBufferUnlockBaseAddress(pixels,0);
    if(result<0){CVPixelBufferRelease(pixels);return NULL;}
    CVBufferSetAttachment(pixels,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pixels,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pixels,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pixels,kCVImageBufferChromaLocationTopFieldKey,kCVImageBufferChromaLocation_Center,kCVAttachmentMode_ShouldPropagate);
    return pixels;
}
static CVPixelBufferRef convert_input_scaled(struct engine *e, struct mp_image *img, int target_w, int target_h) {
    e->input_left = false;
    CVPixelBufferRef pixels = e->is_10bit ? iive_fsr_input_10bit(e->stream) : iive_fsr_input(e->stream);
    if (!pixels) return NULL;
    e->copied_inputs++;
    e->input_surface = e->is_10bit ? "pre-downscaled-p010" : "pre-downscaled";
    if (CVPixelBufferLockBaseAddress(pixels, 0)) { CVPixelBufferRelease(pixels); return NULL; }
    struct mp_image view = {0};
    mp_image_setfmt(&view, e->is_10bit ? IMGFMT_P010 : IMGFMT_NV12);
    mp_image_set_size(&view, target_w, target_h);
    struct pl_bit_encoding dst_bits = view.params.repr.bits;
    view.params.color = img->params.color;
    view.params.repr = img->params.repr;
    view.params.repr.bits = dst_bits;
    view.params.chroma_location = PL_CHROMA_CENTER;
    if (e->is_10bit) {
        if (view.params.repr.sys == PL_COLOR_SYSTEM_UNKNOWN || view.params.repr.sys == PL_COLOR_SYSTEM_DOLBYVISION) view.params.repr.sys = PL_COLOR_SYSTEM_BT_2020_NC;
    } else {
        view.params.repr.sys = PL_COLOR_SYSTEM_BT_709;
    }
    view.params.repr.levels = PL_COLOR_LEVELS_LIMITED;
    for (int i = 0; i < 2; i++) {
        view.planes[i] = CVPixelBufferGetBaseAddressOfPlane(pixels, i);
        view.stride[i] = CVPixelBufferGetBytesPerRowOfPlane(pixels, i);
    }
    int result = iive_surface_scale_input(e->sws, &view, img);
    mp_image_unref_data(&view);
    CVPixelBufferUnlockBaseAddress(pixels, 0);
    if (result < 0) { CVPixelBufferRelease(pixels); return NULL; }
    if (e->is_10bit) {
        CFStringRef cvMat = (img->params.repr.sys == PL_COLOR_SYSTEM_BT_709) ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_2020;
        CFStringRef cvPrim = (img->params.color.primaries == PL_COLOR_PRIM_DISPLAY_P3) ? kCVImageBufferColorPrimaries_P3_D65 : (img->params.color.primaries == PL_COLOR_PRIM_BT_709 ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_ITU_R_2020);
        CFStringRef cvTrc = (img->params.color.transfer == PL_COLOR_TRC_HLG) ? kCVImageBufferTransferFunction_ITU_R_2100_HLG
            : (img->params.color.transfer == PL_COLOR_TRC_PQ ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
            : (img->params.color.transfer == PL_COLOR_TRC_SRGB ? kCVImageBufferTransferFunction_sRGB : kCVImageBufferTransferFunction_ITU_R_709_2));
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, cvMat, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey, cvPrim, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey, cvTrc, kCVAttachmentMode_ShouldPropagate);
    } else {
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    }
    CVBufferSetAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    return pixels;
}


static CVPixelBufferRef fused_sr_single(struct engine *e, CVPixelBufferRef src, float split) {
    if (!e->sr_stream || !src) return NULL;
    return (e->sr_mode == 1)
        ? iive_apple_process_split(e->sr_stream, src, split)
        : iive_fsr_process_split(e->sr_stream, src, 0, split);
}
static void tail_with_pixels(struct engine *e, struct batch *b, CVPixelBufferRef override_pixels) {
    if(e->previous){
        struct mp_image *out=e->previous;
        CVPixelBufferRef src_pb = override_pixels ? override_pixels : (e->previous_pixels ? CVPixelBufferRetain(e->previous_pixels) : NULL);
        if(src_pb){
            struct mp_image *wrapped=iive_surface_wrap(src_pb,out);
            if(wrapped){talloc_free(out);out=wrapped;}
        }
        append(b,(struct mp_frame){MP_FRAME_VIDEO,out},false);e->previous=NULL;
    } else if (override_pixels) {
        CVPixelBufferRelease(override_pixels);
    }
}
static void tail(struct engine *e, struct batch *b) {
    if (e->previous && e->prev_emitted) {
        TA_FREEP(&e->previous);
        e->prev_emitted = false;
        return;
    }
    if (e->previous && e->sr_stream && e->previous_pixels) {
        CVPixelBufferRef up = fused_sr_single(e, e->previous_pixels, 0.0f);
        if (up) { tail_with_pixels(e, b, up); return; }
    }
    tail_with_pixels(e, b, NULL);
}
// Reset may race a model compile/conversion. Check between expensive stages;
// already-submitted GPU work is allowed to finish and is discarded by the worker.
static bool job_canceled(struct priv *p, uint64_t generation) {
    pthread_mutex_lock(&p->mutex);
    bool canceled=p->stop || p->generation!=generation;
    pthread_mutex_unlock(&p->mutex);
    return canceled;
}
static void run_job(struct engine *e,const struct opts *o,struct mp_frame frame,double speed,float split,struct batch *b,struct priv *p,uint64_t generation) {
    if(job_canceled(p,generation)){mp_frame_unref(&frame);return;}
    bool fi=o->mode==1;
    if(mp_frame_is_signaling(frame)) {bool degraded=e->fallback;tail(e,b);clear_engine(e,false);e->fallback=degraded;e->state=degraded?"degraded-finished":"finished";append(b,frame,false);return;}
    if(frame.type!=MP_FRAME_VIDEO){append(b,frame,false);return;}
    bool is_fsr = (e->mode == 2 || e->mode == 3);
    bool is_mfx = (e->mode == 4);
    bool is_animesr = (e->mode == 5);
    bool is_bilateral = (e->mode == 6);
    int mult = (fi && o->factor == 4) ? 4 : 2;
    struct mp_image *img=frame.data;bool usable=supported(img,fi,e->mode,o->dv8);
    bool is_hdr_trc = (img->params.color.transfer == PL_COLOR_TRC_PQ || img->params.color.transfer == PL_COLOR_TRC_HLG);
    bool is_sdr_10bit = !is_hdr_trc && ((fi && o->quality > 0) || is_mfx || is_fsr || is_animesr || is_bilateral) && iive_surface_is_sdr_10bit(img);
    bool use_hdr_p010 = ((fi || is_mfx || is_fsr || is_animesr) && is_hdr_trc) || is_sdr_10bit;
    bool use_pre = (is_fsr && o->pre_w>=160 && o->pre_h>=160 && !(o->pre_w%2) && !(o->pre_h%2) && o->pre_w<img->w && o->pre_h<img->h);
    int sr_w = use_pre ? o->pre_w : img->w;
    int sr_h = use_pre ? o->pre_h : img->h;
    if((e->stream || e->sr_stream || e->previous) && (img->w!=e->width || img->h!=e->height || sr_w!=e->sr_w || sr_h!=e->sr_h || use_hdr_p010!=e->is_10bit || !usable ||
        (e->previous && (img->pts<=e->previous->pts || img->pts-e->previous->pts>1.5 ||
        img->params.color.transfer!=e->previous->params.color.transfer ||
        img->params.color.primaries!=e->previous->params.color.primaries ||
        img->params.repr.sys!=e->previous->params.repr.sys ||
        img->params.repr.levels!=e->previous->params.repr.levels ||
        img->params.chroma_location!=e->previous->params.chroma_location)))) {tail(e,b);clear_engine(e,true);}
    if(!usable){e->state="bypassed-format";append(b,frame,false);return;}
    if(e->fallback){append(b,frame,false);return;}
    if(img->iive_preroll) {
        if(e->previous){tail(e,b);clear_engine(e,false);}
        e->preroll_bypassed++;e->state="seek-preroll";append(b,frame,false);return;
    }
    double start=seconds();
    if(!e->stream){
        e->width=img->w;e->height=img->h;e->sr_w=sr_w;e->sr_h=sr_h;e->is_10bit=use_hdr_p010;e->frc_random=true;
        if (fi) {
            int fi_state = 0;
            e->stream = iive_apple_try_acquire_fi_hdr(img->w, img->h, mult, o->quality, use_hdr_p010 ? 1 : 0, &fi_state);
            if (!e->stream) {
                if (fi_state < 0) {
                    e->fallback = true; e->state = "unsupported-or-model-unavailable"; append(b, frame, false); return;
                }
                // Non-blocking warm-up passthrough: while VTFrameProcessor warms in the background,
                // prewarm fused FSRCNNX asynchronously and pass raw frames straight through with <0.1ms
                // latency so audio/video stay locked (zero catch-up frame drops).
                if (o->sr_mode == 2 || o->sr_mode == 3) {
                    iive_fsr_prewarm(img->w, img->h, o->sr_mode == 3 ? 16 : 8);
                }
                e->state = "warming";
                append(b, frame, false);
                return;
            }
        } else if (is_fsr) {
            int32_t sr_state = 0;
            e->stream = iive_fsr_try_acquire(sr_w, sr_h, e->mode == 2 ? 8 : 16, &sr_state);
            if (!e->stream) {
                if (sr_state < 0) {
                    e->fallback = true; e->state = "unsupported-or-model-unavailable"; append(b, frame, false); return;
                }
                e->state = "warming";
                append(b, frame, false);
                return;
            }
        } else if (is_animesr) {
            int sr_state = 0;
            e->stream = iive_animesr_try_acquire(img->w, img->h, use_hdr_p010 ? 1 : 0, NULL, &sr_state);
            if (!e->stream) {
                if (sr_state < 0) {
                    e->fallback = true; e->state = "unsupported-or-model-unavailable"; append(b, frame, false); return;
                }
                e->state = "warming";
                append(b, frame, false);
                return;
            }
        } else if (is_bilateral) {
            int bi_state = 0;
            e->stream = iive_bilateral_try_acquire(img->w, img->h, use_hdr_p010 ? 1 : 0, o->color_mode, o->strength, o->base_nits, o->peak_nits, NULL, &bi_state);
            if (!e->stream) {
                if (bi_state < 0) {
                    e->fallback = true; e->state = "unsupported-or-model-unavailable"; append(b, frame, false); return;
                }
                e->state = "warming";
                append(b, frame, false);
                return;
            }
        } else {
            e->stream=is_mfx?iive_apple_create_metalfx(img->w,img->h,o->scale,use_hdr_p010?1:0):iive_apple_create(img->w,img->h,0,o->scale);
        }
    }
    if (fi && e->stream && o->sr_mode > 0 && !e->sr_stream) {
        if (o->sr_mode == 1) {
            float sr_sc = o->scale > 1.01f ? o->scale : 2.0f;
            e->sr_stream = iive_apple_create_metalfx(img->w, img->h, sr_sc, use_hdr_p010 ? 1 : 0);
            e->sr_mode = e->sr_stream ? 1 : 0;
        } else if (o->sr_mode == 2 || o->sr_mode == 3) {
            // Non-blocking fused FSRCNNX attach: while MPSGraph warms asynchronously,
            // Apple FI runs smoothly without stalling; SR engages seamlessly on the next frame once warm.
            int32_t sr_state = 0;
            e->sr_stream = iive_fsr_try_acquire(img->w, img->h, o->sr_mode == 3 ? 16 : 8, &sr_state);
            if (e->sr_stream) e->sr_mode = o->sr_mode;
        }
    }
    if(!e->stream){e->fallback=true;e->state="unsupported-or-model-unavailable";append(b,frame,false);return;}
    if(job_canceled(p,generation)){mp_frame_unref(&frame);return;}
    bool backstep_preroll = fi && img->iive_backstep_preroll;
    uint8_t curr_sig[IIVE_SIG_BYTES];
    bool has_curr_sig = false;
    double phase=seconds();
    bool pre_sr_hit = (use_pre && e->cached_pre_sr && fabsf(split - e->cached_split) < 1e-4f && img->pts != MP_NOPTS_VALUE && e->cached_pre_pts != MP_NOPTS_VALUE && fabs(img->pts - e->cached_pre_pts) < 1e-5);
    CVPixelBufferRef input = pre_sr_hit ? NULL : (use_pre ? convert_input_scaled(e, img, sr_w, sr_h) : convert_input(e, img, ((fi && !backstep_preroll) || is_animesr) ? curr_sig : NULL, &has_curr_sig));
    e->input_ms=(seconds()-phase)*1000;
    if(!pre_sr_hit && !input){tail(e,b);clear_engine(e,true);e->fallback=true;e->state="error-bypass";append(b,frame,false);return;}
    if(job_canceled(p,generation)){if(input)CVPixelBufferRelease(input);mp_frame_unref(&frame);return;}
    if(backstep_preroll) e->preroll_bypassed++;
    bool cut=false, dup=false, anime_ghost_hold=false;
    double pair_dt = (fi && e->previous) ? (img->pts - e->previous->pts) : 0;
    if(fi && !backstep_preroll) {
        if (!has_curr_sig) has_curr_sig = iive_surface_luma_sig(&e->normalizer, input, curr_sig);
        int max_drop = o->max_drop > 0 ? o->max_drop : (o->pre_decimate == 3 ? 3 : 4);
        if (e->previous && pair_dt > 0.35) {
            dup = true;
            if (has_curr_sig) {
                memcpy(e->temporal.prev_sig, curr_sig, IIVE_SIG_BYTES);
                e->temporal.has_prev = true;
                e->temporal.dropped_streak = 0;
            }
        } else {
            if (e->previous && !e->temporal.has_prev && e->previous_pixels) {
                if (iive_surface_luma_sig(&e->normalizer, e->previous_pixels, e->temporal.prev_sig))
                    e->temporal.has_prev = true;
            }
            if (has_curr_sig) {
                int eff_dec = o->pre_decimate > 0 ? o->pre_decimate : 1;
                struct iive_temporal_result tr = iive_temporal_analyze_ex(
                    &e->temporal, curr_sig, IIVE_SIG_BYTES, eff_dec, pair_dt, max_drop);
                e->last_cadence = tr.cadence;
                e->last_scene_event = tr.scene_event;
                e->last_noise_floor = (float)tr.noise_floor;
                e->last_grad_orient_diff = (float)tr.grad_orient_diff;
                e->last_regional_mixed = tr.regional_mixed;
                if (e->previous) {
                    if (o->pre_decimate > 0 && tr.is_duplicate) {
                        e->decimated_frames++;
                        if (input) CVPixelBufferRelease(input);
                        mp_frame_unref(&frame);
                        return;
                    }
                    if (tr.is_duplicate) dup = true;
                    if (tr.skip_interpolation) cut = true;
                    if (tr.anime_ghost_hold) anime_ghost_hold = true;
                }
            } else if (e->previous) {
                cut = true;
            }
        }
    }
    if(dup) e->duplicate_holds++;
    int local_mult = mult;
    if(fi && o->max_fps > 0 && e->previous && isfinite(pair_dt) && pair_dt > 0.001 && pair_dt <= 0.5) {
        int desired = (int)llround(pair_dt * (double)o->max_fps);
        if(desired < 1) desired = 1;
        if (o->pre_decimate == 3) {
            int max_span = (o->quality > 0) ? 8 : mult;
            if (desired > max_span) desired = max_span;
            local_mult = desired;
        } else if (desired < local_mult) {
            local_mult = desired;
        }
    }
    int local_interp_n = local_mult - 1;
    bool hold = cut || dup || backstep_preroll || anime_ghost_hold;
    if(fi && hold) e->frc_random = true;
    bool fi_ready = !fi || (e->stream != NULL);
    bool needs_output=!fi || (fi_ready && e->previous && !hold && local_interp_n > 0);
    struct mp_image *out=NULL;
    struct mp_image *fi_outs[7]={NULL};
    CVPixelBufferRef fused_curr_sr=NULL;
    int fi_out_count=0;
    bool animesr_sig_reuse=false;
    if(needs_output) {
        phase=seconds();
        if(fi) {
            CVPixelBufferRef fi_bufs[7]={NULL};
            int got = 0;
            if (e->sr_stream && e->sr_mode == 1) {
                got = iive_apple_process_fi_metalfx(e->stream, e->sr_stream, input, e->previous_pixels, img->pts, e->previous->pts, e->frc_random, true, split, &fused_curr_sr, fi_bufs, local_interp_n);
            } else {
                got = iive_apple_process_fi_split(e->stream, input, e->previous_pixels, img->pts, e->previous->pts, e->frc_random, (!e->sr_stream ? split : 0.0f), fi_bufs, local_interp_n);
                if (got == local_interp_n && e->sr_stream && (e->sr_mode == 2 || e->sr_mode == 3)) {
                    CVPixelBufferRef batch_in[8] = {NULL};
                    CVPixelBufferRef batch_orig[8] = {NULL};
                    CVPixelBufferRef batch_out[8] = {NULL};
                    int batch_n = 0;
                    for (int k = 0; k < got; k++) {
                        batch_in[batch_n] = fi_bufs[k];
                        batch_orig[batch_n] = e->previous_pixels;
                        batch_n++;
                    }
                    batch_in[batch_n] = input;
                    batch_orig[batch_n] = NULL;
                    batch_n++;
                    int sr_got = (split > 0.001f)
                        ? iive_fsr_process_batch_orig(e->sr_stream, batch_in, batch_orig, batch_n, 0, 0, split, batch_out)
                        : iive_fsr_process_batch(e->sr_stream, batch_in, batch_n, 0, split, batch_out);
                    for (int k = 0; k < got; k++) { if (fi_bufs[k]) CVPixelBufferRelease(fi_bufs[k]); fi_bufs[k] = NULL; }
                    if (sr_got == batch_n) {
                        for (int k = 0; k < got; k++) fi_bufs[k] = batch_out[k];
                        fused_curr_sr = batch_out[got];
                    } else {
                        for (int k = 0; k < sr_got; k++) if (batch_out[k]) CVPixelBufferRelease(batch_out[k]);
                        got = 0;
                    }
                }
            }
            e->model_ms=(seconds()-phase)*1000;phase=seconds();
            if(job_canceled(p,generation)){
                if(fused_curr_sr) CVPixelBufferRelease(fused_curr_sr);
                for(int k=0;k<got;k++) if(fi_bufs[k]) CVPixelBufferRelease(fi_bufs[k]);
                if(input)CVPixelBufferRelease(input);mp_frame_unref(&frame);return;
            }
            if(got == local_interp_n) {
                e->frc_random = false;
                e->timing_valid = iive_apple_timing(e->stream, &e->gpu_span_ms, &e->cpu_wait_ms) == 1;
                bool wrap_ok = true;
                for(int k=0;k<got;k++) {
                    fi_outs[k] = iive_surface_wrap(fi_bufs[k], img);
                    if(!fi_outs[k]) { wrap_ok = false; for(int j=k+1;j<got;j++) CVPixelBufferRelease(fi_bufs[j]); break; }
                }
                if(wrap_ok) fi_out_count = got;
                else { for(int k=0;k<got;k++) talloc_free(fi_outs[k]); memset(fi_outs,0,sizeof(fi_outs)); }
            } else {
                for(int k=0;k<got;k++) if(fi_bufs[k]) CVPixelBufferRelease(fi_bufs[k]);
            }
            e->output_ms=(seconds()-phase)*1000;
        } else {
            CVPixelBufferRef pixels=NULL;
            // Frame holds emitted by interpolation can reference the exact same retained
            // immutable surface. Spatial SR engines reuse the cached output surface on
            // pointer-identical holds; AnimeSR also checks a 24x16 luma block signature
            // to skip redundant ANE inference on anime Twos/Threes duplicate frames.
            if (is_animesr && input) {
                if (!has_curr_sig) has_curr_sig = iive_surface_luma_sig(&e->normalizer, input, curr_sig);
                if (e->cached_output && e->has_cached_sig && has_curr_sig && fabsf(split - e->cached_split) < 1e-4f) {
                    int sum_abs = 0, max_abs = 0, outliers = 0, chroma_sum_abs = 0;
                    for (int i = 0; i < 384; i++) {
                        int d = abs((int)curr_sig[i] - (int)e->cached_sig[i]);
                        sum_abs += d;
                        if (d > max_abs) max_abs = d;
                        if (d >= 5) outliers++;
                    }
                    if (curr_sig[IIVE_SIG_CHROMA_FLAG_OFF] == 1 && e->cached_sig[IIVE_SIG_CHROMA_FLAG_OFF] == 1) {
                        for (int i = 0; i < 48; i++) {
                            chroma_sum_abs += abs((int)curr_sig[IIVE_SIG_CHROMA_CB_OFF + i] - (int)e->cached_sig[IIVE_SIG_CHROMA_CB_OFF + i]);
                        }
                    }
                    // Tolerate mild DVD/WebRip compression noise across the 24x16 grid
                    // while preserving fresh ANE inference for localized eye/mouth/subtitle/chroma motion.
                    if (sum_abs <= 420 && max_abs <= 6 && outliers <= 3 && chroma_sum_abs <= 96) animesr_sig_reuse = true;
                }
            }
            if(pre_sr_hit) {
                pixels = CVPixelBufferRetain(e->cached_pre_sr);
                e->reused_outputs++;
            } else if(animesr_sig_reuse || ((is_fsr || is_mfx || is_animesr) && !use_pre && input==e->cached_input && e->input_left==e->cached_left && fabsf(split-e->cached_split)<1e-4f && e->cached_output)) {
                pixels=CVPixelBufferRetain(e->cached_output);e->reused_outputs++;
            } else {
                if(is_fsr && use_pre && split > 0.001f) {
                    bool orig_left = false;
                    CVPixelBufferRef orig_pb = NULL;
                    if (e->is_10bit) {
                        orig_pb = iive_surface_acquire_hdr_p010_ex(img, e->allow_dv8);
                        if (!orig_pb) orig_pb = iive_surface_acquire_fsr_p010(img, &orig_left);
                        else orig_left = (img->params.chroma_location == PL_CHROMA_LEFT);
                    } else {
                        orig_pb = iive_surface_acquire(img);
                        if (!orig_pb) orig_pb = iive_surface_acquire_fsr_nv12(img, &orig_left);
                    }
                    pixels = iive_fsr_process_split_orig(e->stream, input, orig_pb, e->input_left, orig_left, split);
                    if (orig_pb) CVPixelBufferRelease(orig_pb);
                } else {
                    if(is_bilateral) {
                        pthread_mutex_lock(&p->mutex);
                        float cur_str=p->strength, cur_base=p->base_nits, cur_peak=p->peak_nits;
                        pthread_mutex_unlock(&p->mutex);
                        iive_bilateral_set_params(e->stream, cur_str, cur_base, cur_peak);
                        pixels = iive_bilateral_process_split(e->stream, input, split);
                    } else {
                        pixels=is_fsr?iive_fsr_process_split(e->stream,input,e->input_left,split):(is_animesr?iive_animesr_process_split(e->stream,input,split):(is_mfx?iive_apple_process_split(e->stream,input,split):iive_apple_process(e->stream,input,e->previous_pixels,img->pts,e->previous?e->previous->pts:0)));
                    }
                }
                if(is_bilateral && pixels) {
                    e->timing_valid = iive_bilateral_timing(e->stream, &e->gpu_span_ms, &e->cpu_wait_ms) == 1;
                }
                if(is_mfx || is_animesr) {
                    if(pixels) e->timing_valid=(is_animesr?iive_animesr_timing(e->stream,&e->gpu_span_ms,&e->cpu_wait_ms):iive_apple_timing(e->stream,&e->gpu_span_ms,&e->cpu_wait_ms))==1;
                    if(e->cached_input)CVPixelBufferRelease(e->cached_input);
                    if(e->cached_output)CVPixelBufferRelease(e->cached_output);
                    e->cached_input=e->cached_output=NULL;
                    e->has_cached_sig=false;
                    bool allow_mfx_cache = (e->width * e->height <= 1920 * 1080);
                    bool is_shared_surf = (!strcmp(e->input_surface,"shared-iosurface") ||
                                  !strcmp(e->input_surface,"fused-metal-chroma") ||
                                  !strcmp(e->input_surface,"shared-p010-iosurface") ||
                                  !strcmp(e->input_surface,"fused-metal-p010-chroma") ||
                                  !strcmp(e->input_surface,"shared-hdr-p010"));
                    if(allow_mfx_cache && pixels && (is_shared_surf || (is_animesr && has_curr_sig))) {
                        if (is_shared_surf) e->cached_input=CVPixelBufferRetain(input);
                        e->cached_output=CVPixelBufferRetain(pixels);e->cached_left=e->input_left;e->cached_split=split;
                        if (is_animesr && has_curr_sig) {
                            memcpy(e->cached_sig, curr_sig, IIVE_SIG_BYTES);
                            e->has_cached_sig = true;
                        }
                    }
                }
                if(is_fsr) {
                    if(pixels)e->timing_valid=iive_fsr_timing(e->stream,&e->gpu_span_ms,&e->cpu_wait_ms)==1;
                    if(use_pre) {
                        if(e->cached_pre_sr){CVPixelBufferRelease(e->cached_pre_sr);e->cached_pre_sr=NULL;}
                        e->cached_pre_pts=MP_NOPTS_VALUE;
                        if(pixels && e->sr_w * e->sr_h <= 1920 * 1080) {
                            e->cached_pre_sr=CVPixelBufferRetain(pixels);
                            e->cached_pre_pts=img->pts;
                            e->cached_split=split;
                        }
                    }
                    if(e->cached_input)CVPixelBufferRelease(e->cached_input);
                    if(e->cached_output)CVPixelBufferRelease(e->cached_output);
                    e->cached_input=e->cached_output=NULL;
                    // Resolution-only memory policy; P95 is not consulted here.
                    // Avoid retaining another large SR surface for inputs above 1080p.
                    bool allow_sr_cache = (!use_pre && e->width * e->height <= 1920 * 1080);
                    if(allow_sr_cache && pixels && (!strcmp(e->input_surface,"shared-iosurface") ||
                                  !strcmp(e->input_surface,"fused-metal-chroma") ||
                                  !strcmp(e->input_surface,"shared-p010-iosurface") ||
                                  !strcmp(e->input_surface,"shared-hdr-p010") ||
                                  !strcmp(e->input_surface,"fused-metal-p010-chroma"))) {
                        e->cached_input=CVPixelBufferRetain(input);e->cached_output=CVPixelBufferRetain(pixels);e->cached_left=e->input_left;e->cached_split=split;
                    }
                }
            }
            e->model_ms=(seconds()-phase)*1000;phase=seconds();
            if(job_canceled(p,generation)){
                if(pixels)CVPixelBufferRelease(pixels);
                if(input)CVPixelBufferRelease(input);mp_frame_unref(&frame);return;
            }
            out=iive_surface_wrap(pixels,img);
            e->output_ms=(seconds()-phase)*1000;
        }
    }
    double dt = (fi && e->previous) ? (img->pts - e->previous->pts) : 0;
    if(fi && isfinite(dt) && dt>=0.001 && dt<=0.5)
        e->pair_span = e->pair_span>0 ? (e->pair_span*0.7 + dt*0.3) : dt;
    if(!backstep_preroll) e->pairs++;
    double budget = (fi && isfinite(dt) && dt>=0.001 && dt<=0.5) ? (dt/speed) : (1.0/img->nominal_fps/speed);
    if(!backstep_preroll && !dup && o->fallback && e->pairs>48) {
        if (seconds()-start > budget*1.25) e->bad++;
        else if (animesr_sig_reuse) e->bad = e->bad > 2 ? e->bad - 2 : 0;
        else if (e->bad > 0) e->bad--;
    }
    bool missing_output = needs_output && (fi ? (fi_out_count != local_interp_n) : (!out));
    int bad_limit = is_animesr ? 24 : 8;
    if(missing_output || e->bad>=bad_limit) {
        bool error=missing_output; talloc_free(out);
        if(fused_curr_sr) CVPixelBufferRelease(fused_curr_sr);
        for(int k=0;k<7;k++) talloc_free(fi_outs[k]);
        if(input)CVPixelBufferRelease(input);tail(e,b);clear_engine(e,true);
        e->fallback=true;e->state=error?"error-bypass":"degraded";append(b,frame,false);return;
    }
    if(fi) {
        if(!fi_ready || !e->previous) {
            // Zero-wait Frame-0 & warming passthrough: display immediately (with single-frame SR if fused)
            // while VTFrameProcessor warms asynchronously in the background.
            if (e->previous) {
                if (!e->prev_emitted) tail(e, b);
                else { TA_FREEP(&e->previous); e->prev_emitted = false; }
            }
            CVPixelBufferRef emit_pb = e->sr_stream ? fused_sr_single(e, input, split) : NULL;
            if (!emit_pb) emit_pb = CVPixelBufferRetain(input);
            struct mp_image *out_curr = iive_surface_wrap(emit_pb, img);
            if (out_curr) append(b, (struct mp_frame){MP_FRAME_VIDEO, out_curr}, false);
            if(e->previous_pixels) CVPixelBufferRelease(e->previous_pixels);
            e->previous_pixels = input;
            e->previous = img;
            e->prev_emitted = true;
            if(!has_curr_sig) e->temporal.has_prev = false;
            e->state = fi_ready ? "active" : "warming";
            return;
        }
        double prev_pts = e->previous->pts;
        double step = (img->pts - prev_pts) / (double)local_mult;
        double eff_in_fps = (isfinite(dt) && dt >= 0.005 && dt <= 0.5) ? (1.0 / dt) : img->nominal_fps;
        if (e->sr_stream && !fused_curr_sr) {
            fused_curr_sr = fused_sr_single(e, input, split);
        }
        struct mp_image *hold_template = (dup && !cut && !backstep_preroll) ? img : (e->previous ? e->previous : img);
        if (!e->prev_emitted) {
            e->previous->nominal_fps = eff_in_fps * local_mult;
            e->previous->pkt_duration = step;
            CVPixelBufferRef prev_sr = e->sr_stream ? fused_sr_single(e, e->previous_pixels, split) : NULL;
            CVPixelBufferRef hold_prev_sr = (hold && !(dup && !cut && !backstep_preroll) && prev_sr) ? CVPixelBufferRetain(prev_sr) : NULL;
            tail_with_pixels(e, b, prev_sr);
            CVPixelBufferRef hold_pixels = NULL;
            if (hold) {
                hold_pixels = hold_prev_sr ? hold_prev_sr
                    : ((dup && !cut && !backstep_preroll && fused_curr_sr) ? CVPixelBufferRetain(fused_curr_sr)
                    : (e->sr_stream ? fused_sr_single(e, e->previous_pixels, split) : CVPixelBufferRetain(e->previous_pixels)));
            } else if (hold_prev_sr) {
                CVPixelBufferRelease(hold_prev_sr);
            }
            for(int k=0;k<local_interp_n;k++) {
                double fpts = prev_pts + step * (double)(k + 1);
                struct mp_image *inter = hold ? (hold_pixels ? iive_surface_wrap(CVPixelBufferRetain(hold_pixels), hold_template) : NULL) : fi_outs[k];
                if(inter) {
                    inter->pts = fpts;
                    inter->dts = MP_NOPTS_VALUE;
                    inter->nominal_fps = eff_in_fps * local_mult;
                    inter->pkt_duration = step;
                    append(b,(struct mp_frame){MP_FRAME_VIDEO,inter},!hold);
                }
            }
            if (hold_pixels) CVPixelBufferRelease(hold_pixels);
        } else {
            CVPixelBufferRef hold_pixels = NULL;
            if (hold) {
                if (dup && !cut && !backstep_preroll && fused_curr_sr) {
                    hold_pixels = CVPixelBufferRetain(fused_curr_sr);
                } else if (e->sr_stream) {
                    hold_pixels = fused_sr_single(e, e->previous_pixels, split);
                }
                if (!hold_pixels && e->previous_pixels) {
                    hold_pixels = CVPixelBufferRetain(e->previous_pixels);
                }
            }
            for(int k=0;k<local_interp_n;k++) {
                double fpts = prev_pts + step * (double)(k + 1);
                struct mp_image *inter = hold ? (hold_pixels ? iive_surface_wrap(CVPixelBufferRetain(hold_pixels), hold_template) : NULL) : fi_outs[k];
                if(inter) {
                    inter->pts = fpts;
                    inter->dts = MP_NOPTS_VALUE;
                    inter->nominal_fps = eff_in_fps * local_mult;
                    inter->pkt_duration = step;
                    append(b,(struct mp_frame){MP_FRAME_VIDEO,inter},!hold);
                }
            }
            if (hold_pixels) CVPixelBufferRelease(hold_pixels);
            TA_FREEP(&e->previous);
        }
        CVPixelBufferRef curr_pb = fused_curr_sr ? fused_curr_sr : CVPixelBufferRetain(input);
        fused_curr_sr = NULL;
        struct mp_image *out_curr = iive_surface_wrap(curr_pb, img);
        if (out_curr) {
            out_curr->nominal_fps = eff_in_fps * local_mult;
            out_curr->pkt_duration = step;
            append(b, (struct mp_frame){MP_FRAME_VIDEO, out_curr}, false);
        }
        if(e->previous_pixels)CVPixelBufferRelease(e->previous_pixels);
        e->previous_pixels=input;e->previous=img;e->prev_emitted=true;
        if(!has_curr_sig) e->temporal.has_prev = false;
        e->state=backstep_preroll?"backstep-preroll":cut?"scene-cut-hold":dup?"duplicate-hold":(fi_out_count>0)?"active":"warming";
    } else {
        if(input)CVPixelBufferRelease(input);talloc_free(img);append(b,(struct mp_frame){MP_FRAME_VIDEO,out},false);e->state="active";
    }
}
static void *worker(void *arg)
{
    struct mp_filter *f=arg;struct priv *p=f->priv;
    struct engine e={.sws=mp_sws_alloc(NULL),.state="warming",.mode=p->opts->mode,.allow_dv8=p->opts->dv8};e.sws->log=f->log;
    pthread_mutex_lock(&p->mutex);
    while(!p->stop) {
        while(!p->stop && !p->job.type && !p->reset_pending)pthread_cond_wait(&p->cond,&p->mutex);
        if(p->stop)break;
        if(p->reset_pending){
            p->reset_pending=false;pthread_mutex_unlock(&p->mutex);
            clear_engine(&e,false);pthread_mutex_lock(&p->mutex);continue;
        }
        struct mp_frame frame=p->job;p->job=MP_NO_FRAME;
        uint64_t generation=p->job_generation;double speed=p->job_speed;float split=p->job_split;
        double dispatch_ms=(seconds()-p->submitted_at)*1000;
        double input_pts=frame.type==MP_FRAME_VIDEO?((struct mp_image *)frame.data)->pts:MP_NOPTS_VALUE;
        pthread_mutex_unlock(&p->mutex);
        struct batch b={0};e.timing_valid=false;e.gpu_span_ms=e.cpu_wait_ms=-1;e.input_ms=e.model_ms=e.output_ms=0;double start=seconds();run_job(&e,p->opts,frame,speed,split,&b,p,generation);
        double finished=seconds(),ms=(finished-start)*1000;
        pthread_mutex_lock(&p->mutex);
        // One completed worker batch may wait behind the bounded ready queue.
        // Consumption, seek/reset and shutdown all signal this condition.
        while(!p->stop && generation==p->generation && b.count>CAPACITY-p->ready.count)
            pthread_cond_wait(&p->cond,&p->mutex);
        p->busy=false;
        if(generation!=p->generation || p->stop){p->stale++;discard(&b);}
        else {
            uint64_t output_bytes=0;
            for(int i=0;i<b.count;i++)if(b.frames[i].type==MP_FRAME_VIDEO) {
                struct mp_image *img=b.frames[i].data;
                uint64_t bytes=iive_queue_frame_estimate_bpp_half(img->w,img->h,img_bpp_half(img));
                if(bytes>output_bytes)output_bytes=bytes;
            }
            if(output_bytes)p->output_frame_bytes=output_bytes;
            for(int i=0;i<b.count;i++) {
                p->ready.frames[p->ready.count]=b.frames[i];
                p->ready.enqueued[p->ready.count]=seconds();
                p->ready.synthesized[p->ready.count++]=b.synthesized[i];
            }
            p->reused_outputs=e.reused_outputs;p->duplicate_holds=e.duplicate_holds;p->pair_span=e.pair_span;p->state=e.state;p->is_10bit=e.is_10bit;p->shared_inputs=e.shared_inputs;p->copied_inputs=e.copied_inputs;p->normalized_inputs=e.normalized_inputs;p->input_ms=e.input_ms;p->model_ms=e.model_ms;p->output_ms=e.output_ms;p->input_surface=e.input_surface;p->last_ms=ms;
            p->preroll_bypassed=e.preroll_bypassed;
            p->decimated_frames=e.decimated_frames;
            p->scene_cuts=e.temporal.scene_cuts;
            p->flash_events=e.temporal.flash_events;
            p->fade_frames=e.temporal.fade_frames;
            p->mixed_frames=e.temporal.mixed_frames;
            p->ghost_holds=e.temporal.ghost_holds;
            p->cadence=e.last_cadence;
            p->scene_event=e.last_scene_event;
            p->noise_floor=e.last_noise_floor;
            p->grad_orient_diff=e.last_grad_orient_diff;
            p->regional_mixed=e.last_regional_mixed;
            if(strcmp(e.state,"seek-preroll") && strcmp(e.state,"backstep-preroll") && strcmp(e.state,"duplicate-hold")) {
                p->total_ms+=ms;p->peak_ms=fmax(p->peak_ms,ms);p->jobs++;
            }
            p->timing_valid=e.timing_valid && !e.fallback;
            p->gpu_span_ms=e.gpu_span_ms;p->cpu_wait_ms=e.cpu_wait_ms;
            double backpressure_ms=(seconds()-finished)*1000;
            iive_latency_add(&p->profile.dispatch,dispatch_ms);
            iive_latency_add(&p->profile.backpressure,backpressure_ms);
            if((unsigned)p->ready.count>p->profile.ready_peak)p->profile.ready_peak=p->ready.count;
            if(iive_profile_enabled()) {
                char gpu[40]="null",wait[40]="null";
                if(p->timing_valid) {
                    snprintf(gpu,sizeof(gpu),"%.6f",p->gpu_span_ms);
                    snprintf(wait,sizeof(wait),"%.6f",p->cpu_wait_ms);
                }
                MP_INFO(f,"IIVE_PROFILE {\"stage\":\"%s\",\"event\":\"job\",\"generation\":%llu,\"job\":%llu,\"pts\":%.9f,\"time_s\":%.9f,\"state\":\"%s\",\"outputs\":%d,\"dispatch_ms\":%.6f,\"processing_ms\":%.6f,\"input_ms\":%.6f,\"model_call_ms\":%.6f,\"gpu_span_ms\":%s,\"cpu_wait_ms\":%s,\"output_ms\":%.6f,\"backpressure_ms\":%.6f}\n",
                    (p->opts->mode==1?"apple-fi":"sr"),(unsigned long long)p->generation,(unsigned long long)p->jobs,
                    input_pts,seconds(),e.state,b.count,dispatch_ms,ms,e.input_ms,e.model_ms,gpu,wait,e.output_ms,backpressure_ms);
            }

            // Exclude EOF, warm-up without output, bypass and canceled generations.
            // A job may generate several frames; this is not per-output-frame latency.
            if(frame.type==MP_FRAME_VIDEO && b.count>0 &&
               (!strcmp(e.state,"active") || !strcmp(e.state,"scene-cut-hold")))
                iive_latency_add(&p->latency,ms);
        }
        mp_filter_wakeup(f);
    }
    mp_frame_unref(&p->job);pthread_mutex_unlock(&p->mutex);
    clear_engine(&e,true);iive_surface_normalizer_destroy(&e.normalizer);talloc_free(e.sws);return NULL;
}
static void reset(struct mp_filter *f)
{
    struct priv *p=f->priv;pthread_mutex_lock(&p->mutex);
    p->timing_valid=false;
    p->generation++;p->input_ended=false;discard(&p->ready);
    p->output_frame_bytes=0;p->memory_prefetch_limit=p->effective_prefetch_limit=0;
    memset(&p->profile,0,sizeof(p->profile));
    memset(&p->queue_timeline,0,sizeof(p->queue_timeline));
    p->queue_ahead_ms=p->queue_budget_ms=-1;p->time_prefetch_blocked=false;
    p->time_prefetch_deferrals=0;
    iive_latency_reset(&p->latency);p->source_fps=0;p->pair_span=0;
    if(p->job.type){mp_frame_unref(&p->job);p->busy=false;}
    p->reset_pending=true;p->state="warming";
    pthread_cond_signal(&p->cond);pthread_mutex_unlock(&p->mutex);
}
static void process(struct mp_filter *f)
{
    struct priv *p=f->priv;
    if(!mp_pin_in_needs_data(f->ppins[1]))return;
    pthread_mutex_lock(&p->mutex);
    struct mp_frame output=MP_NO_FRAME;
    if(p->ready.count) {
        output=p->ready.frames[0];bool synth=p->ready.synthesized[0];
        double ready_ms=(seconds()-p->ready.enqueued[0])*1000;
        memmove(p->ready.enqueued,p->ready.enqueued+1,(p->ready.count-1)*sizeof(double));
        memmove(p->ready.frames,p->ready.frames+1,(p->ready.count-1)*sizeof(struct mp_frame));
        memmove(p->ready.synthesized,p->ready.synthesized+1,(p->ready.count-1)*sizeof(bool));p->ready.count--;
        if(output.type==MP_FRAME_VIDEO){
            struct mp_image *delivered=output.data;
            iive_queue_note_output(&p->queue_timeline,
                delivered->pts==MP_NOPTS_VALUE?NAN:delivered->pts,delivered->nominal_fps);
            p->emitted++;p->generated+=synth;
            iive_latency_add(&p->profile.ready,ready_ms);
            if(iive_profile_enabled())MP_INFO(f,"IIVE_PROFILE {\"stage\":\"%s\",\"event\":\"output\",\"generation\":%llu,\"pts\":%.9f,\"time_s\":%.9f,\"ready_ms\":%.6f,\"queued\":%d,\"synthesized\":%d}\n",
                (p->opts->mode==1?"apple-fi":"sr"),(unsigned long long)p->generation,((struct mp_image*)output.data)->pts,seconds(),ready_ms,p->ready.count,synth);

            MP_VERBOSE(f,"output pts=%.9f synthesized=%d generation=%llu\n",((struct mp_image*)output.data)->pts,synth,(unsigned long long)p->generation);
        }
        pthread_cond_signal(&p->cond);
    }
    // Start the next input while downstream processes the emitted frame. At
    // most one job is in flight; a full ready queue applies backpressure above.
    uint64_t frame_bytes=p->output_frame_bytes;
    // A resolution change may leave larger old frames in the ready queue.
    for(int i=0;i<p->ready.count;i++)if(p->ready.frames[i].type==MP_FRAME_VIDEO) {
        struct mp_image *img=p->ready.frames[i].data;
        uint64_t bytes=iive_queue_frame_estimate_bpp_half(img->w,img->h,img_bpp_half(img));
        if(bytes>frame_bytes)frame_bytes=bytes;
    }
    p->memory_prefetch_limit=iive_queue_prefetch_limit(frame_bytes,p->opts->mode==1?3:2,CAPACITY/2);
    int requested_prefetch=p->opts->prefetch?p->opts->prefetch:CAPACITY/2;
    int max_prefetch=p->memory_prefetch_limit<requested_prefetch?p->memory_prefetch_limit:requested_prefetch;
    p->effective_prefetch_limit=max_prefetch;
    double p50_est=0,p95_est=-1;
    if(!p->busy && !p->input_ended && !p->opts->prefetch && p->latency.count>=8)
        iive_latency_read(&p->latency,&p50_est,&p95_est);
    double tail_pts=NAN;
    for(int i=0;i<p->ready.count;i++) {
        // An EOF/non-video tail cannot supply a future presentation timestamp.
        if(p->ready.frames[i].type==MP_FRAME_VIDEO) {
            double pts=((struct mp_image *)p->ready.frames[i].data)->pts;
            tail_pts=pts==MP_NOPTS_VALUE?NAN:pts;
        } else tail_pts=NAN;
    }
    bool time_admit=iive_queue_time_admit(&p->queue_timeline,tail_pts,p->ready.count,
        p->speed,p95_est,&p->queue_ahead_ms,&p->queue_budget_ms);
    // Fixed prefetch remains an explicit diagnostics override, still memory-bound.
    p->time_prefetch_blocked=!p->opts->prefetch && !time_admit;
    if(!p->busy && !p->input_ended && p->time_prefetch_blocked)p->time_prefetch_deferrals++;
    if(!p->busy && !p->input_ended && p->ready.count<=max_prefetch && !p->time_prefetch_blocked) {
        struct mp_frame frame=mp_pin_out_read(f->ppins[0]);
        if(frame.type){
            if(frame.type==MP_FRAME_VIDEO)
                p->source_fps=((struct mp_image *)frame.data)->nominal_fps;
            p->submitted_at=seconds();
            p->job=frame;p->busy=true;p->job_generation=p->generation;p->job_speed=p->speed;p->job_split=p->split;
            if(frame.type==MP_FRAME_EOF)p->input_ended=true;
            pthread_cond_signal(&p->cond);
        }
    }
    pthread_mutex_unlock(&p->mutex);
    if(output.type)mp_pin_in_write(f->ppins[1],output);
}
static bool command(struct mp_filter *f, struct mp_filter_command *cmd)
{
    struct priv *p=f->priv;
    if(cmd->type==MP_FILTER_COMMAND_TEXT && !strcmp(cmd->cmd,"speed")){
        char *end;double speed=strtod(cmd->arg?cmd->arg:"",&end);
        if(!cmd->arg || end==cmd->arg || *end || !isfinite(speed) || speed<=0)return false;
        pthread_mutex_lock(&p->mutex);p->speed=speed;pthread_mutex_unlock(&p->mutex);return true;
    }
    if(cmd->type==MP_FILTER_COMMAND_TEXT && !strcmp(cmd->cmd,"split")){
        char *end;double split=strtod(cmd->arg?cmd->arg:"",&end);
        if(!cmd->arg || end==cmd->arg || *end || !isfinite(split) || split<0 || split>1)return false;
        pthread_mutex_lock(&p->mutex);p->split=(float)split;pthread_mutex_unlock(&p->mutex);return true;
    }
    if(cmd->type==MP_FILTER_COMMAND_TEXT && !strcmp(cmd->cmd,"strength")){
        char *end;double v=strtod(cmd->arg?cmd->arg:"",&end);
        if(!cmd->arg || end==cmd->arg || *end || !isfinite(v) || v<0 || v>2.0)return false;
        pthread_mutex_lock(&p->mutex);p->strength=(float)v;pthread_mutex_unlock(&p->mutex);return true;
    }
    if(cmd->type==MP_FILTER_COMMAND_TEXT && !strcmp(cmd->cmd,"base_nits")){
        char *end;double v=strtod(cmd->arg?cmd->arg:"",&end);
        if(!cmd->arg || end==cmd->arg || *end || !isfinite(v) || v<60 || v>400)return false;
        pthread_mutex_lock(&p->mutex);p->base_nits=(float)v;pthread_mutex_unlock(&p->mutex);return true;
    }
    if(cmd->type==MP_FILTER_COMMAND_TEXT && !strcmp(cmd->cmd,"peak_nits")){
        char *end;double v=strtod(cmd->arg?cmd->arg:"",&end);
        if(!cmd->arg || end==cmd->arg || *end || !isfinite(v) || v<200 || v>4000)return false;
        pthread_mutex_lock(&p->mutex);p->peak_nits=(float)v;pthread_mutex_unlock(&p->mutex);return true;
    }
    if(cmd->type!=MP_FILTER_COMMAND_GET_META)return false;
    struct mp_tags *tags=talloc_zero(NULL,struct mp_tags);pthread_mutex_lock(&p->mutex);
    mp_tags_set_str(tags,"state",p->state);
    mp_tags_set_str(tags,"input_surface",p->input_surface?p->input_surface:"pending");
    mp_tags_set_str(tags,"reused_outputs",mp_tprintf(32,"%llu",(unsigned long long)p->reused_outputs));
    mp_tags_set_str(tags,"duplicate_holds",mp_tprintf(32,"%llu",(unsigned long long)p->duplicate_holds));
    mp_tags_set_str(tags,"decimated_frames",mp_tprintf(32,"%llu",(unsigned long long)p->decimated_frames));
    mp_tags_set_str(tags,"preroll_bypassed",mp_tprintf(32,"%llu",(unsigned long long)p->preroll_bypassed));
    if(p->opts->mode==1) {
        mp_tags_set_str(tags,"cadence",iive_cadence_name(p->cadence));
        mp_tags_set_str(tags,"scene_event",iive_scene_event_name(p->scene_event));
        mp_tags_set_str(tags,"scene_cuts",mp_tprintf(32,"%llu",(unsigned long long)p->scene_cuts));
        mp_tags_set_str(tags,"flash_events",mp_tprintf(32,"%llu",(unsigned long long)p->flash_events));
        mp_tags_set_str(tags,"fade_frames",mp_tprintf(32,"%llu",(unsigned long long)p->fade_frames));
        mp_tags_set_str(tags,"mixed_frames",mp_tprintf(32,"%llu",(unsigned long long)p->mixed_frames));
        mp_tags_set_str(tags,"ghost_holds",mp_tprintf(32,"%llu",(unsigned long long)p->ghost_holds));
        mp_tags_set_str(tags,"regional_mixed",p->regional_mixed?"yes":"no");
        mp_tags_set_str(tags,"grad_orient_diff",mp_tprintf(32,"%.3f",p->grad_orient_diff));
        mp_tags_set_str(tags,"noise_floor",mp_tprintf(32,"%.2f",p->noise_floor));
        mp_tags_set_str(tags,"pair_budget_ms",mp_tprintf(32,"%.3f",iive_pair_budget_ms(p->pair_span,p->source_fps,p->speed)));
        mp_tags_set_str(tags,"factor",p->opts->factor==4?"4x":"2x");
        mp_tags_set_str(tags,"quality",(p->is_10bit&&p->opts->quality==0)?"normal":(p->opts->quality==2?"quality":p->opts->quality==1?"normal":"low_latency"));
        mp_tags_set_str(tags,"hdr_p010",p->is_10bit?"yes":"no");
        mp_tags_set_str(tags,"fused_sr",p->opts->sr_mode>0?"yes":"no");
        if(p->opts->sr_mode>0) {
            const char *sr_b = p->opts->sr_mode==1?(p->is_10bit?"apple-metalfx-hdr":"apple-metalfx"):(p->opts->sr_mode==3?"fsrcnnx16-mpsgraph":"fsrcnnx8-mpsgraph");
            mp_tags_set_str(tags,"sr_backend",sr_b);
        }
    }
    mp_tags_set_str(tags,"shared_inputs",mp_tprintf(32,"%llu",(unsigned long long)p->shared_inputs));
    mp_tags_set_str(tags,"copied_inputs",mp_tprintf(32,"%llu",(unsigned long long)p->copied_inputs));
    const char *backend_name = p->opts->mode==2?"fsrcnnx8-mpsgraph":p->opts->mode==3?"fsrcnnx16-mpsgraph":p->opts->mode==4?(p->is_10bit?"apple-metalfx-hdr":"apple-metalfx"):p->opts->mode==5?(p->is_10bit?"apple-animesr-ane-hdr":"apple-animesr-ane"):p->opts->mode==6?(p->opts->color_mode==1?"apple-bilateral-ane-anime":(p->opts->color_mode==3?"apple-bilateral-ane-both":"apple-bilateral-ane-hdr")):(p->opts->mode==1&&p->is_10bit?(p->opts->quality==2?"apple-vt-frc-hdr-quality":"apple-vt-frc-hdr-normal"):(p->opts->mode==1&&p->opts->quality==2?"apple-vt-frc-quality":p->opts->mode==1&&p->opts->quality==1?"apple-vt-frc-normal":"apple-videotoolbox"));
    mp_tags_set_str(tags,"backend",backend_name);
    mp_tags_set_str(tags,"split_ratio",mp_tprintf(32,"%.3f",p->split));
    mp_tags_set_str(tags,"generated",mp_tprintf(32,"%llu",(unsigned long long)p->generated));
    mp_tags_set_str(tags,"emitted",mp_tprintf(32,"%llu",(unsigned long long)p->emitted));
    mp_tags_set_str(tags,"generation",mp_tprintf(32,"%llu",(unsigned long long)p->generation));
    mp_tags_set_str(tags,"stale_jobs_discarded",mp_tprintf(32,"%llu",(unsigned long long)p->stale));
    mp_tags_set_str(tags,"queued",mp_tprintf(32,"%d",p->ready.count));
    if(p->queue_ahead_ms>=0)mp_tags_set_str(tags,"queue_ahead_ms",mp_tprintf(32,"%.3f",p->queue_ahead_ms));
    if(p->queue_budget_ms>=0)mp_tags_set_str(tags,"queue_budget_ms",mp_tprintf(32,"%.3f",p->queue_budget_ms));
    mp_tags_set_str(tags,"time_prefetch_blocked",p->time_prefetch_blocked?"1":"0");
    mp_tags_set_str(tags,"time_prefetch_deferrals",mp_tprintf(32,"%llu",(unsigned long long)p->time_prefetch_deferrals));
    mp_tags_set_str(tags,"queue_surface_target_bytes",mp_tprintf(32,"%llu",(unsigned long long)IIVE_QUEUE_SURFACE_TARGET));
    mp_tags_set_str(tags,"queue_frame_estimate_bytes",mp_tprintf(32,"%llu",(unsigned long long)p->output_frame_bytes));
    mp_tags_set_str(tags,"memory_prefetch_limit",mp_tprintf(32,"%d",p->memory_prefetch_limit));
    mp_tags_set_str(tags,"queue_reserved_frames",mp_tprintf(32,"%d",p->opts->mode==1?3:2));
    mp_tags_set_str(tags,"inflight",p->busy?"1":"0");
    mp_tags_set_str(tags,"normalized_inputs",mp_tprintf(32,"%llu",(unsigned long long)p->normalized_inputs));
    mp_tags_set_str(tags,"input_ms",mp_tprintf(32,"%.3f",p->input_ms));
    mp_tags_set_str(tags,"model_call_ms",mp_tprintf(32,"%.3f",p->model_ms));
    if(p->timing_valid) {
        mp_tags_set_str(tags,"gpu_span_ms",mp_tprintf(32,"%.3f",p->gpu_span_ms));
        mp_tags_set_str(tags,"cpu_wait_ms",mp_tprintf(32,"%.3f",p->cpu_wait_ms));
    }
    mp_tags_set_str(tags,"output_ms",mp_tprintf(32,"%.3f",p->output_ms));
    mp_tags_set_str(tags,"processing_ms",mp_tprintf(32,"%.3f",p->last_ms));
    mp_tags_set_str(tags,"mean_processing_ms",mp_tprintf(32,"%.3f",p->jobs?p->total_ms/p->jobs:0));
    mp_tags_set_str(tags,"peak_processing_ms",mp_tprintf(32,"%.3f",p->peak_ms));
    mp_tags_set_str(tags,"latency_samples",mp_tprintf(32,"%u",p->latency.count));
    mp_tags_set_str(tags,"ready_peak",mp_tprintf(32,"%u",p->profile.ready_peak));
    mp_tags_set_str(tags,"prefetch_mode",p->opts->prefetch?"fixed":"default");
    mp_tags_set_str(tags,"prefetch_limit",mp_tprintf(32,"%d",p->effective_prefetch_limit));
    struct iive_latency_window *stages[]={&p->profile.dispatch,&p->profile.ready,&p->profile.backpressure};
    const char *names[]={"p95_dispatch_ms","p95_ready_ms","p95_backpressure_ms"};
    for(int i=0;i<3;i++) {double median,tail;
        if(iive_latency_read(stages[i],&median,&tail))mp_tags_set_str(tags,names[i],mp_tprintf(32,"%.3f",tail));
    }

    double p50,p95;
    if(iive_latency_read(&p->latency,&p50,&p95)) {
        mp_tags_set_str(tags,"p50_processing_ms",mp_tprintf(32,"%.3f",p50));
        mp_tags_set_str(tags,"p95_processing_ms",mp_tprintf(32,"%.3f",p95));
    }
    mp_tags_set_str(tags,"fallback",(!strncmp(p->state,"degraded",8)||!strcmp(p->state,"error-bypass"))?"yes":"no");
    pthread_mutex_unlock(&p->mutex);*(struct mp_tags**)cmd->res=tags;return true;
}
static void destroy(struct mp_filter *f)
{
    struct priv *p=f->priv;pthread_mutex_lock(&p->mutex);p->stop=true;
    pthread_cond_signal(&p->cond);pthread_mutex_unlock(&p->mutex);
    if(p->started)pthread_join(p->thread,NULL);
    discard(&p->ready);pthread_cond_destroy(&p->cond);pthread_mutex_destroy(&p->mutex);
    MP_INFO(f,"Native enhancement totals: emitted=%llu synthesized=%llu stale_jobs=%llu\n",(unsigned long long)p->emitted,(unsigned long long)p->generated,(unsigned long long)p->stale);
}
static const struct mp_filter_info info={.name="iive-apple",.priv_size=sizeof(struct priv),.process=process,.reset=reset,.destroy=destroy,.command=command};
static struct mp_filter *create(struct mp_filter *parent, void *options)
{
    struct mp_filter *f=mp_filter_create(parent,&info);
    if(!f){talloc_free(options);return NULL;}
    struct priv *p=f->priv;p->opts=talloc_steal(p,options);p->speed=1;p->split=p->opts->split;p->strength=p->opts->strength;p->base_nits=p->opts->base_nits;p->peak_nits=p->opts->peak_nits;p->state="warming";
    p->opts->prefetch=iive_profile_prefetch(p->opts->prefetch);
    p->queue_ahead_ms=p->queue_budget_ms=-1;
    pthread_mutex_init(&p->mutex,NULL);pthread_cond_init(&p->cond,NULL);
    mp_filter_add_pin(f,MP_PIN_IN,"in");mp_filter_add_pin(f,MP_PIN_OUT,"out");
    if(pthread_create(&p->thread,NULL,worker,f)){talloc_free(f);return NULL;}
    p->started=true;return f;
}
#define OPT_BASE_STRUCT struct opts
static const struct m_option options[]={
    {"mode",OPT_CHOICE(mode,{"sr",0},{"fi",1},{"metalfx",4},{"animesr",5},{"bilateral",6})},
    {"color_mode",OPT_CHOICE(color_mode,{"anime",1},{"hdr",2},{"both",3})},
    {"strength",OPT_FLOAT(strength),M_RANGE(0.0,2.0)},
    {"base_nits",OPT_FLOAT(base_nits),M_RANGE(60.0,400.0)},
    {"peak_nits",OPT_FLOAT(peak_nits),M_RANGE(200.0,4000.0)},
    {"factor",OPT_CHOICE(factor,{"2x",2},{"4x",4})},
    {"quality",OPT_CHOICE(quality,{"low_latency",0},{"normal",1},{"quality",2})},
    {"scale",OPT_FLOAT(scale),M_RANGE(1.0,4.0)},
    {"split",OPT_FLOAT(split),M_RANGE(0.0,1.0)},
    {"prefetch",OPT_CHOICE(prefetch,{"auto",0},{"1",1},{"2",2},{"4",4})},
    {"max_fps",OPT_INT(max_fps),M_RANGE(0,240)},
    {"pre_decimate",OPT_INT(pre_decimate),M_RANGE(0,3)},
    {"max_drop",OPT_INT(max_drop),M_RANGE(1,14)},
    {"sr",OPT_CHOICE(sr_mode,{"off",0},{"metalfx",1},{"fsrcnnx8",2},{"fsrcnnx16",3})},
    {"dv8",OPT_BOOL(dv8)},
    {"fallback",OPT_BOOL(fallback)}, {0}
};
static const struct opts defaults={.mode=0,.color_mode=2,.strength=0.85f,.base_nits=150.0f,.peak_nits=1000.0f,.factor=2,.quality=0,.scale=2,.split=0,.max_fps=0,.pre_decimate=0,.max_drop=4,.sr_mode=0,.fallback=true,.dv8=false};
const struct mp_user_filter_entry vf_iive_apple={
    .desc={.name="iive-apple",.description="Apple low-latency SDR super resolution / midpoint interpolation",
    .priv_size=sizeof(struct opts),.priv_defaults=&defaults,.options=options},.create=create,
};

// Shares the bounded worker, cancellation generation and color conversion with
// the Apple adapter; model execution is a distinct Swift/MPSGraph C ABI.
static const struct m_option fsr_options[]={
    {"tier",OPT_CHOICE(mode,{"fast",2},{"quality",3})},
    {"split",OPT_FLOAT(split),M_RANGE(0.0,1.0)},
    {"pre_w",OPT_INT(pre_w),M_RANGE(0,4096)},
    {"pre_h",OPT_INT(pre_h),M_RANGE(0,4096)},
    {"prefetch",OPT_CHOICE(prefetch,{"auto",0},{"1",1},{"2",2},{"4",4})},
    {"dv8",OPT_BOOL(dv8)},
    {"fallback",OPT_BOOL(fallback)}, {0}
};
static const struct opts fsr_defaults={.mode=2,.pre_w=0,.pre_h=0,.scale=2,.split=0,.fallback=true,.dv8=false};
const struct mp_user_filter_entry vf_iive_fsrcnnx={
    .desc={.name="iive-fsrcnnx",.description="Native FSRCNNX 8/16 MPSGraph 2x SDR super resolution",
    .priv_size=sizeof(struct opts),.priv_defaults=&fsr_defaults,.options=fsr_options},.create=create,
};
