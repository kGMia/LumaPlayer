// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef IIVE_FSR_H
#define IIVE_FSR_H
#include <stdint.h>
#include <CoreVideo/CoreVideo.h>
// Serial caller, fixed dimensions, tier 8 or 16. Inputs/outputs returned +1.
void *iive_fsr_create(int32_t width, int32_t height, int32_t tier);
// Single-flight background-QoS prewarm for MPSGraph executable & Metal kernels.
void iive_fsr_prewarm(int32_t width, int32_t height, int32_t tier);
// Non-blocking acquire: returns handle (state=1) if warm in RAM, else triggers prewarm and returns NULL (state=0) or unsupported (state=-1).
void *iive_fsr_try_acquire(int32_t width, int32_t height, int32_t tier, int32_t *state);
CVPixelBufferRef iive_fsr_input(void *handle);
CVPixelBufferRef iive_fsr_input_10bit(void *handle);
CVPixelBufferRef iive_fsr_process(void *handle, CVPixelBufferRef input);
// Input: limited-range BT.709 NV12 or P010 (x420), either centered or explicitly left-sited.
CVPixelBufferRef iive_fsr_process_chroma(void *handle, CVPixelBufferRef input, int32_t left);
// Same as iive_fsr_process_chroma, with optional splitRatio in [0, 1] rendering original luma on the left.
CVPixelBufferRef iive_fsr_process_split(void *handle, CVPixelBufferRef input, int32_t left, float split_ratio);
// Same as iive_fsr_process_split, sampling an independent full-res original surface (e.g. Pre-Scale mode)
// on the left of split_ratio directly in Metal with zero CPU locks (supports 8-bit NV12 and 10-bit P010).
CVPixelBufferRef iive_fsr_process_split_orig(void *handle, CVPixelBufferRef input, CVPixelBufferRef orig_source, int32_t left, int32_t orig_left, float split_ratio);
// Double-buffered async batch SR: overlaps GPU execution across count frames, returning count +1 outputs.
int32_t iive_fsr_process_batch(void *handle, const CVPixelBufferRef *inputs, int32_t count, int32_t left, float split_ratio, CVPixelBufferRef *outputs);
// Same as iive_fsr_process_batch, with optional per-frame original surfaces (orig_sources[i] may be NULL
// to sample inputs[i] on the left of split_ratio; used for fused FI+FSRCNNX split comparison).
int32_t iive_fsr_process_batch_orig(void *handle, const CVPixelBufferRef *inputs, const CVPixelBufferRef *orig_sources, int32_t count, int32_t left, int32_t orig_left, float split_ratio, CVPixelBufferRef *outputs);
void iive_fsr_destroy(void *handle);
// Serial worker, after inference: reclaim idle surfaces without recompiling.
void iive_fsr_trim(void *handle);
// Last successful inference: GPU start-to-end span across all submissions and
// wall time blocked in the final CPU wait. They overlap; do not add them.
// Serial caller, immediately after successful process/push. Returns 1 if valid,
// otherwise 0 and writes -1. No additional synchronization. Units: milliseconds.
int32_t iive_fsr_timing(void *handle,double *gpu_span_ms,double *cpu_wait_ms);
#endif
