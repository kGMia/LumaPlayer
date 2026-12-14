// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <CoreVideo/CoreVideo.h>
#include <stdbool.h>
// Single worker ownership. Returned buffers are retained; caller releases.
// quality: 0 = VTLowLatencyFrameInterpolationConfiguration,
//          1 = VTFrameRateConversionConfiguration (Normal),
//          2 = VTFrameRateConversionConfiguration (Quality).
void *iive_apple_create(int width, int height, int interpolation, float scale);
void *iive_apple_create_metalfx(int width, int height, float scale, int is_10bit);
void *iive_apple_create_fi(int width, int height, int multiplier);
void *iive_apple_create_fi_ex(int width, int height, int multiplier, int quality);
void *iive_apple_create_fi_hdr(int width, int height, int multiplier, int quality, int is_10bit);
// Non-blocking warm-cache pickup for FI: returns handle immediately if warm (*out_state=1),
// kicks off background prewarm and returns NULL (*out_state=0) while warming, or *out_state=-1 on failure.
void *iive_apple_try_acquire_fi_hdr(int width, int height, int multiplier, int quality, int is_10bit, int *out_state);
bool iive_apple_accepts_left_chroma(void *handle);
CVPixelBufferRef iive_apple_input(void *handle);
CVPixelBufferRef iive_apple_process(void *handle, CVPixelBufferRef current,
                                  CVPixelBufferRef previous, double pts, double previous_pts);
CVPixelBufferRef iive_apple_process_split(void *handle, CVPixelBufferRef current, float split);
int iive_apple_timing(void *handle, double *gpu_ms, double *wait_ms);
int iive_apple_process_fi(void *handle, CVPixelBufferRef current,
                          CVPixelBufferRef previous, double pts, double previous_pts,
                          CVPixelBufferRef *outputs, int max_outputs);
int iive_apple_process_fi_ex(void *handle, CVPixelBufferRef current,
                             CVPixelBufferRef previous, double pts, double previous_pts,
                             bool random_access, CVPixelBufferRef *outputs, int max_outputs);
int iive_apple_process_fi_split(void *handle, CVPixelBufferRef current,
                                CVPixelBufferRef previous, double pts, double previous_pts,
                                bool random_access, float split,
                                CVPixelBufferRef *outputs, int max_outputs);
// Fused Apple FI -> MetalFX 2x SR in one MTLCommandBuffer: keeps RGBA16F directly from
// VTFrameRateConversion into MTLFXSpatialScaler with zero intermediate 4:2:0 chroma loss.
int iive_apple_process_fi_metalfx(void *fi_handle, void *mfx_handle,
                                  CVPixelBufferRef current, CVPixelBufferRef previous,
                                  double pts, double previous_pts, bool random_access,
                                  bool include_curr, float split,
                                  CVPixelBufferRef *out_curr,
                                  CVPixelBufferRef *outputs, int max_outputs);
void iive_apple_trim(void *handle);
void iive_apple_destroy(void *handle);
void iive_apple_prewarm_fi(int width, int height, int multiplier, int quality);
void iive_apple_prewarm_fi_hdr(int width, int height, int multiplier, int quality, int is_10bit);
// Per-worker Metal converter; converts range, chroma siting, bit depth, and optional BT.601 -> BT.709 matrix.
void *iive_nv12_create(void);
bool iive_nv12_normalize(void *handle, CVPixelBufferRef source, CVPixelBufferRef destination, bool full_range, bool left_chroma);
bool iive_nv12_normalize_matrix(void *handle, CVPixelBufferRef source, CVPixelBufferRef destination, bool full_range, bool left_chroma, bool bt601_matrix);
// Fused single-MTLCommandBuffer normalize + 512-byte luma+chroma signature extraction.
bool iive_nv12_normalize_matrix_and_sig(void *handle, CVPixelBufferRef source, CVPixelBufferRef destination, bool full_range, bool left_chroma, bool bt601_matrix, uint8_t out_sig[512]);
bool iive_nv12_luma_sig(void *handle, CVPixelBufferRef source, uint8_t out_sig[512]);
void iive_nv12_destroy(void *handle);
// Quality-first Vintage Anime 2x Neural Super-Resolution & Restoration (Core ML / ANE, SPAN FP16).
void *iive_animesr_create(int width, int height, int is_10bit, const char *model_path);
void *iive_animesr_try_acquire(int width, int height, int is_10bit, const char *model_path, int *out_state);
bool iive_animesr_accepts_left_chroma(void *handle);
CVPixelBufferRef iive_animesr_input(void *handle);
CVPixelBufferRef iive_animesr_process_split(void *handle, CVPixelBufferRef current, float split);
int iive_animesr_timing(void *handle, double *gpu_ms, double *wait_ms);
void iive_animesr_trim(void *handle);
void iive_animesr_destroy(void *handle);
// 256x144 Bilateral Grid ANE Engine:
// color_mode: 1 = vintage anime SDR color restoration (keeps NV12/P010 SDR)
//             2 = semantic SDR->HDR10 PQ inverse tone mapping (outputs BT.2020 PQ P010)
//             3 = combined (vintage anime restoration + semantic SDR->HDR10 PQ P010)
void *iive_bilateral_create(int width, int height, int is_10bit, int color_mode,
                            float strength, float base_nits, float peak_nits,
                            const char *model_path);
void *iive_bilateral_try_acquire(int width, int height, int is_10bit, int color_mode,
                                 float strength, float base_nits, float peak_nits,
                                 const char *model_path, int *out_state);
bool iive_bilateral_accepts_left_chroma(void *handle);
void iive_bilateral_set_params(void *handle, float strength, float base_nits, float peak_nits);
void iive_bilateral_reset_temporal(void *handle);
CVPixelBufferRef iive_bilateral_input(void *handle);
CVPixelBufferRef iive_bilateral_process_split(void *handle, CVPixelBufferRef current, float split);
int iive_bilateral_timing(void *handle, double *gpu_ms, double *wait_ms);
void iive_bilateral_trim(void *handle);
void iive_bilateral_destroy(void *handle);
