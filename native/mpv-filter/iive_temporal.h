// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef IIVE_TEMPORAL_H
#define IIVE_TEMPORAL_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * Real-time temporal analyzer operating on the GPU-computed 384-byte interior
 * luma signature (6x4 blocks of 4x4 samples = 24x16 grid; bottom row gy==3 is
 * excluded from core anime motion/pan decisions to stay immune to subtitles).
 *
 * Phase 1 (P0) + Phase 4 (P1) capabilities:
 *   1. Scene Cut / Flash / Fade pre-detection before RIFE inference.
 *   2. Precision-first adaptive deduplication:
 *        - Sliding-window global + per-block local noise-floor estimation.
 *        - Block mean-normalized structural diff + 4-neighbor Census distance.
 *        - Sobel-like Gradient Orientation Difference (distinguishes real cel
 *          line-art motion from grain or luminance flicker).
 *        - Top-K local block protection with 4-connected spatial coherence.
 *   3. 2D coarse Global Motion Estimation & Compensation (GMC) + regional
 *      residual & per-block cadence activity map -> detects Mixed cadence
 *      (e.g. 24fps background pan + 8fps character, or mixed-rate regions)
 *      and disables global deduplication automatically.
 *   4. Hysteresis cadence state machine (Unknown / Ones / Twos / Threes /
 *      Mixed / Static) plus CadenceConfidence x SceneConfidence DRBA scaling.
 */

enum iive_scene_event {
    IIVE_SCENE_NORMAL = 0,
    IIVE_SCENE_HARD_CUT = 1,
    IIVE_SCENE_FLASH = 2,
    IIVE_SCENE_FADE = 3
};

enum iive_cadence_state {
    IIVE_CADENCE_UNKNOWN = 0,
    IIVE_CADENCE_ONES = 1,
    IIVE_CADENCE_TWOS = 2,
    IIVE_CADENCE_THREES = 3,
    IIVE_CADENCE_MIXED = 4,
    IIVE_CADENCE_STATIC = 5
};

static inline const char *iive_scene_event_name(enum iive_scene_event ev) {
    switch (ev) {
    case IIVE_SCENE_HARD_CUT: return "hard-cut";
    case IIVE_SCENE_FLASH:    return "flash";
    case IIVE_SCENE_FADE:     return "fade";
    default:                  return "normal";
    }
}

static inline const char *iive_cadence_name(enum iive_cadence_state c) {
    switch (c) {
    case IIVE_CADENCE_ONES:   return "ones";
    case IIVE_CADENCE_TWOS:   return "twos";
    case IIVE_CADENCE_THREES: return "threes";
    case IIVE_CADENCE_MIXED:  return "mixed";
    case IIVE_CADENCE_STATIC: return "static";
    default:                  return "unknown";
    }
}

#define IIVE_TEMP_NOISE_WIN      20
#define IIVE_TEMP_RUN_WIN        12
#define IIVE_CORE_BLOCKS         18
#define IIVE_SIG_LUMA_BYTES      384
#define IIVE_SIG_CHROMA_CB_OFF   384
#define IIVE_SIG_CHROMA_CR_OFF   408
#define IIVE_SIG_CHROMA_FLAG_OFF 432
#define IIVE_SIG_BYTES           512

struct iive_temporal_state {
    uint8_t prev_sig[IIVE_SIG_BYTES];
    bool has_prev;

    /* Sliding window of recent core_trimmed_mad values for online noise floor. */
    float noise_ring[IIVE_TEMP_NOISE_WIN];
    int noise_count;
    int noise_head;
    float noise_floor;

    /* Per-block local noise floor EMA & 6-frame regional activity history. */
    float block_noise[IIVE_CORE_BLOCKS];
    uint8_t block_active_hist[IIVE_CORE_BLOCKS];
    uint8_t block_cadence_map[IIVE_CORE_BLOCKS];
    float block_motion_conf[IIVE_CORE_BLOCKS];
    int hist_frames;

    /* Fade / flash tracking. */
    int fade_streak;
    int fade_dir; /* +1 brightening, -1 darkening, 0 none */
    int flash_cooldown;

    /* Global pan / regional Mixed-cadence hysteresis. */
    int pan_streak;
    int regional_mixed_streak;
    int mixed_hold;

    /* Cadence run-length history (1 = ones, 2 = twos, 3 = threes, >=4 = static). */
    int dropped_streak;
    int run_ring[IIVE_TEMP_RUN_WIN];
    int run_count;
    int run_head;
    enum iive_cadence_state cadence;
    float cadence_confidence;

    /* Telemetry counters. */
    uint64_t scene_cuts;
    uint64_t flash_events;
    uint64_t fade_frames;
    uint64_t mixed_frames;
    uint64_t ghost_holds;
};

struct iive_temporal_result {
    enum iive_scene_event scene_event;
    enum iive_cadence_state cadence;
    bool is_duplicate;
    bool skip_interpolation;
    bool large_motion;
    bool anime_ghost_hold;
    float scene_confidence;
    float cadence_confidence;
    float drba_scale;

    /* Diagnostic telemetry / unit-test inspection. */
    double hist_dist;
    double zncc;
    double mean_delta;
    double core_trimmed_mad;
    double chroma_mad;
    double noise_floor;
    double grad_orient_diff;
    double pan_gain;
    int pan_dx;
    int pan_dy;
    int prev_dropped_streak;
    float mixed_block_ratio;
    bool global_pan;
    bool regional_mixed;
    bool coherent_local_motion;
    bool micro_local_motion;
};

static inline void iive_temporal_reset(struct iive_temporal_state *st) {
    if (!st) return;
    uint64_t cuts = st->scene_cuts;
    uint64_t flashes = st->flash_events;
    uint64_t fades = st->fade_frames;
    uint64_t mixed = st->mixed_frames;
    uint64_t ghosts = st->ghost_holds;
    memset(st, 0, sizeof(*st));
    st->scene_cuts = cuts;
    st->flash_events = flashes;
    st->fade_frames = fades;
    st->mixed_frames = mixed;
    st->ghost_holds = ghosts;
}

static inline void iive_temporal_reset_all(struct iive_temporal_state *st) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
}

/* Map 2D grid coordinates (x in 0..23, y in 0..15) into the 384-byte block layout. */
static inline uint8_t iive_sig_at(const uint8_t sig[384], int x, int y) {
    if (x < 0) x = 0; else if (x > 23) x = 23;
    if (y < 0) y = 0; else if (y > 15) y = 15;
    int gx = x >> 2;
    int gy = y >> 2;
    int sx = x & 3;
    int sy = y & 3;
    return sig[((gy * 6 + gx) << 4) + (sy << 2) + sx];
}

/* 4-neighbor Census bitmask around (x, y) in the 24x16 grid with deadzone tol. */
static inline uint8_t iive_census4(const uint8_t sig[384], int x, int y, int tol) {
    int c = (int)iive_sig_at(sig, x, y);
    int xm = x > 0 ? x - 1 : 0;
    int xp = x < 23 ? x + 1 : 23;
    int ym = y > 0 ? y - 1 : 0;
    int yp = y < 15 ? y + 1 : 15;
    uint8_t bits = 0;
    if ((int)iive_sig_at(sig, xm, y) > c + tol) bits |= 1u;
    if ((int)iive_sig_at(sig, xp, y) > c + tol) bits |= 2u;
    if ((int)iive_sig_at(sig, x, ym) > c + tol) bits |= 4u;
    if ((int)iive_sig_at(sig, x, yp) > c + tol) bits |= 8u;
    return bits;
}

static inline int iive_popcnt4(uint8_t v) {
    static const uint8_t lut[16] = {0,1,1,2,1,2,2,3,1,2,2,3,2,3,3,4};
    return lut[v & 0x0Fu];
}

static inline int iive_popcnt6(uint8_t v) {
    return iive_popcnt4(v & 0x0Fu) + iive_popcnt4((uint8_t)((v >> 4) & 0x03u));
}

/*
 * Sobel-like Gradient Orientation Difference over the 24x12 interior core grid.
 * Distinguishes real cel line-art movement (edge orientation flips/shifts) from
 * isotropic film grain or global exposure flicker.
 */
static inline double iive_core_grad_orient_diff(const uint8_t cur[384],
                                                const uint8_t prev[384],
                                                float noise_floor,
                                                int *out_flip_count) {
    double grad_thresh = fmax(8.0, 6.0 + 4.5 * (double)noise_floor);
    double sum_diff = 0.0;
    int edge_pixels = 0;
    int flip_count = 0;

    for (int y = 1; y < 11; y++) {
        for (int x = 1; x < 23; x++) {
            double gxa = (double)iive_sig_at(cur, x + 1, y) - (double)iive_sig_at(cur, x - 1, y);
            double gya = (double)iive_sig_at(cur, x, y + 1) - (double)iive_sig_at(cur, x, y - 1);
            double gxb = (double)iive_sig_at(prev, x + 1, y) - (double)iive_sig_at(prev, x - 1, y);
            double gyb = (double)iive_sig_at(prev, x, y + 1) - (double)iive_sig_at(prev, x, y - 1);

            double ma = sqrt(gxa * gxa + gya * gya);
            double mb = sqrt(gxb * gxb + gyb * gyb);
            if (ma < grad_thresh && mb < grad_thresh) continue;

            edge_pixels++;
            if (ma < grad_thresh * 0.45 || mb < grad_thresh * 0.45) {
                /* Edge appeared or vanished cleanly across the threshold. */
                sum_diff += 1.0;
                flip_count++;
            } else {
                double cos_t = (gxa * gxb + gya * gyb) / (ma * mb + 1e-6);
                if (cos_t > 1.0) cos_t = 1.0;
                else if (cos_t < -1.0) cos_t = -1.0;
                double d = 0.5 * (1.0 - cos_t); /* [0, 1] */
                sum_diff += d;
                if (d >= 0.25) flip_count++;
            }
        }
    }
    if (out_flip_count) *out_flip_count = flip_count;
    return edge_pixels > 0 ? (sum_diff / (double)edge_pixels) : 0.0;
}

static inline float iive_temporal_update_noise_floor(struct iive_temporal_state *st, float sample) {
    if (sample >= 0.0f && sample < 12.0f) {
        st->noise_ring[st->noise_head] = sample;
        st->noise_head = (st->noise_head + 1) % IIVE_TEMP_NOISE_WIN;
        if (st->noise_count < IIVE_TEMP_NOISE_WIN) st->noise_count++;
    }
    if (st->noise_count < 3) {
        st->noise_floor = 0.0f;
        return 0.0f;
    }
    /* Compute the 20th-percentile positive diff so clean duplicate frames don't
     * collapse a genuinely noisy source's floor while avoiding motion distortion. */
    float vals[IIVE_TEMP_NOISE_WIN];
    int n = 0;
    for (int i = 0; i < st->noise_count; i++) {
        float v = st->noise_ring[i];
        if (v > 0.02f) vals[n++] = v;
    }
    if (n < 2) {
        st->noise_floor = 0.0f;
        return 0.0f;
    }
    for (int i = 1; i < n; i++) {
        float key = vals[i];
        int j = i - 1;
        while (j >= 0 && vals[j] > key) { vals[j + 1] = vals[j]; j--; }
        vals[j + 1] = key;
    }
    int idx = n / 5;
    if (idx < 1) idx = 1;
    if (idx >= n) idx = n - 1;
    float nf = vals[idx];
    if (nf > 2.2f) nf = 2.2f;
    st->noise_floor = st->noise_floor > 0.0f ? (st->noise_floor * 0.7f + nf * 0.3f) : nf;
    return st->noise_floor;
}

static inline void iive_temporal_record_run(struct iive_temporal_state *st, int run_len) {
    if (run_len < 1) run_len = 1;
    if (run_len > 6) run_len = 6;
    st->run_ring[st->run_head] = run_len;
    st->run_head = (st->run_head + 1) % IIVE_TEMP_RUN_WIN;
    if (st->run_count < IIVE_TEMP_RUN_WIN) st->run_count++;

    if (st->mixed_hold > 0) {
        st->cadence = IIVE_CADENCE_MIXED;
        st->cadence_confidence = 0.85f;
        return;
    }
    if (st->run_count < 3) {
        st->cadence = IIVE_CADENCE_UNKNOWN;
        st->cadence_confidence = 0.25f;
        return;
    }
    int c1 = 0, c2 = 0, c3 = 0, cstatic = 0;
    for (int i = 0; i < st->run_count; i++) {
        int r = st->run_ring[i];
        if (r == 1) c1++;
        else if (r == 2) c2++;
        else if (r == 3) c3++;
        else cstatic++;
    }
    int total = st->run_count;
    enum iive_cadence_state next = st->cadence;
    float conf = 0.5f;

    if (cstatic * 2 >= total) {
        next = IIVE_CADENCE_STATIC;
        conf = (float)cstatic / (float)total;
    } else if (c3 >= c2 && c3 >= c1 && c3 * 3 >= total) {
        next = IIVE_CADENCE_THREES;
        conf = (float)(c3 + c2 / 2) / (float)total;
    } else if ((c2 + c3) * 2 >= total && c2 >= c1) {
        next = IIVE_CADENCE_TWOS;
        conf = (float)(c2 + c3) / (float)total;
    } else if (c1 * 3 >= total * 2) {
        next = IIVE_CADENCE_ONES;
        conf = (float)c1 / (float)total;
    } else if (c1 > 0 && (c2 + c3) > 0) {
        next = IIVE_CADENCE_MIXED;
        conf = 0.6f;
    }
    if (conf > 1.0f) conf = 1.0f;

    /* Hysteresis: require stronger evidence (>=0.55) to flip away from an established state. */
    if (st->cadence == IIVE_CADENCE_UNKNOWN || next == st->cadence || conf >= 0.55f) {
        st->cadence = next;
        st->cadence_confidence = conf;
    }
}

/*
 * Coarse 2D global translation estimation on the 24x12 core grid:
 *   1. Fast 1D horizontal & vertical projection cross-correlation for initial (dx, dy).
 *   2. 2D local verification over the interior overlap [2..21] x [2..9] to confirm
 *      true coherent camera pan/tilt and return exact integer shift (out_dx, out_dy).
 */
static inline bool iive_estimate_global_motion(const uint8_t cur[384],
                                               const uint8_t prev[384],
                                               int *out_dx,
                                               int *out_dy,
                                               double *out_pan_gain) {
    double hx_cur[24], hx_prev[24];
    double vy_cur[12], vy_prev[12];
    for (int x = 0; x < 24; x++) {
        double sc = 0, sp = 0;
        for (int y = 0; y < 12; y++) {
            sc += (double)iive_sig_at(cur, x, y);
            sp += (double)iive_sig_at(prev, x, y);
        }
        hx_cur[x] = sc / 12.0;
        hx_prev[x] = sp / 12.0;
    }
    for (int y = 0; y < 12; y++) {
        double sc = 0, sp = 0;
        for (int x = 0; x < 24; x++) {
            sc += (double)iive_sig_at(cur, x, y);
            sp += (double)iive_sig_at(prev, x, y);
        }
        vy_cur[y] = sc / 24.0;
        vy_prev[y] = sp / 24.0;
    }

    double h_err0 = 0.0, h_best = 1e9;
    int h_best_d = 0;
    for (int d = -2; d <= 2; d++) {
        double err = 0.0;
        for (int x = 2; x < 22; x++) err += fabs(hx_cur[x] - hx_prev[x + d]);
        err /= 20.0;
        if (d == 0) h_err0 = err;
        else if (err < h_best) { h_best = err; h_best_d = d; }
    }

    double v_err0 = 0.0, v_best = 1e9;
    int v_best_d = 0;
    for (int d = -2; d <= 2; d++) {
        double err = 0.0;
        for (int y = 2; y < 10; y++) err += fabs(vy_cur[y] - vy_prev[y + d]);
        err /= 8.0;
        if (d == 0) v_err0 = err;
        else if (err < v_best) { v_best = err; v_best_d = d; }
    }

    int cand_dx = (h_err0 >= 1.25 && (h_err0 - h_best) / h_err0 >= 0.22) ? h_best_d : 0;
    int cand_dy = (v_err0 >= 1.25 && (v_err0 - v_best) / v_err0 >= 0.22) ? v_best_d : 0;

    if (cand_dx == 0 && cand_dy == 0) {
        if (out_dx) *out_dx = 0;
        if (out_dy) *out_dy = 0;
        if (out_pan_gain) *out_pan_gain = 0.0;
        return false;
    }

    /* 2D robust verification: clipped interior residual + per-block inlier consensus
     * so a high-contrast stationary foreground character cannot mask a real background pan. */
    double err0 = 0.0, err_best = 0.0;
    for (int y = 2; y < 10; y++) {
        for (int x = 2; x < 22; x++) {
            int c = (int)iive_sig_at(cur, x, y);
            int d0 = abs(c - (int)iive_sig_at(prev, x, y));
            int db = abs(c - (int)iive_sig_at(prev, x + cand_dx, y + cand_dy));
            err0 += (double)(d0 > 24 ? 24 : d0);
            err_best += (double)(db > 24 ? 24 : db);
        }
    }
    err0 /= 160.0;
    err_best /= 160.0;

    int inlier_blocks = 0;
    double inlier_err0 = 0.0, inlier_err_best = 0.0;
    for (int gy = 0; gy < 3; gy++) {
        for (int gx = 0; gx < 6; gx++) {
            int b0 = 0, bb = 0;
            for (int sy = 0; sy < 4; sy++) {
                int y = (gy << 2) + sy;
                for (int sx = 0; sx < 4; sx++) {
                    int x = (gx << 2) + sx;
                    int c = (int)iive_sig_at(cur, x, y);
                    b0 += abs(c - (int)iive_sig_at(prev, x, y));
                    bb += abs(c - (int)iive_sig_at(prev, x + cand_dx, y + cand_dy));
                }
            }
            double m0 = (double)b0 / 16.0;
            double mb = (double)bb / 16.0;
            if (m0 >= 1.5 && mb < m0 * 0.65) {
                inlier_blocks++;
                inlier_err0 += m0;
                inlier_err_best += mb;
            }
        }
    }

    double gain2d = (err0 >= 1.35) ? ((err0 - err_best) / err0) : 0.0;
    double inlier_gain = (inlier_blocks > 0 && inlier_err0 > 1e-3)
        ? ((inlier_err0 - inlier_err_best) / inlier_err0) : 0.0;
    double h_gain = (h_err0 >= 1.35 && cand_dx != 0) ? ((h_err0 - h_best) / h_err0) : 0.0;
    double v_gain = (v_err0 >= 1.35 && cand_dy != 0) ? ((v_err0 - v_best) / v_err0) : 0.0;
    double proj_gain = h_gain > v_gain ? h_gain : v_gain;
    double effective_gain = gain2d > proj_gain * 0.85 ? gain2d : proj_gain;
    if (inlier_blocks >= 5 && inlier_gain > effective_gain) effective_gain = inlier_gain;

    if (out_dx) *out_dx = cand_dx;
    if (out_dy) *out_dy = cand_dy;
    if (out_pan_gain) *out_pan_gain = effective_gain;
    /* Require >=6 core inlier blocks (~33% of scene) so a single walking anime
     * character on a static background cannot masquerade as a global camera pan. */
    return (inlier_blocks >= 6) &&
           ((gain2d >= 0.24) ||
            (proj_gain >= 0.30 && gain2d >= 0.14) ||
            (inlier_gain >= 0.35));
}

static inline void iive_temporal_store_sig(uint8_t dst[IIVE_SIG_BYTES], const uint8_t *src, int len) {
    if (len >= IIVE_SIG_BYTES) {
        memcpy(dst, src, IIVE_SIG_BYTES);
    } else {
        memcpy(dst, src, IIVE_SIG_LUMA_BYTES);
        memset(dst + IIVE_SIG_LUMA_BYTES, 0, IIVE_SIG_BYTES - IIVE_SIG_LUMA_BYTES);
    }
}

/*
 * Main per-frame entry point. Must be called BEFORE RIFE inference.
 *   curr_len:     384 (luma-only) or 512 (2x2-pooled luma + 24-block Cb/Cr chroma)
 *   pre_decimate: 0=off, 1=conservative, 2=moderate, 3=anime-core
 *   pair_dt:      PTS delta from previous retained frame in seconds
 *   max_drop:     maximum consecutive duplicate frames allowed to drop
 */
static inline struct iive_temporal_result iive_temporal_analyze_ex(
    struct iive_temporal_state *st,
    const uint8_t *curr,
    int curr_len,
    int pre_decimate,
    double pair_dt,
    int max_drop
) {
    struct iive_temporal_result out;
    memset(&out, 0, sizeof(out));
    out.scene_event = IIVE_SCENE_NORMAL;
    out.cadence = st ? st->cadence : IIVE_CADENCE_UNKNOWN;
    out.scene_confidence = 1.0f;
    out.cadence_confidence = st ? st->cadence_confidence : 0.0f;
    out.drba_scale = 1.0f;

    if (!st || !curr || curr_len < IIVE_SIG_LUMA_BYTES) return out;
    if (!st->has_prev) {
        iive_temporal_store_sig(st->prev_sig, curr, curr_len);
        st->has_prev = true;
        st->dropped_streak = 0;
        return out;
    }

    /* 1. Global luma histogram (16 bins), mean, variance & ZNCC for scene detection. */
    int hist_a[16] = {0}, hist_b[16] = {0};
    double sum_a = 0.0, sum_b = 0.0;
    double global_abs = 0.0;
    for (int i = 0; i < 384; i++) {
        int a = curr[i], b = st->prev_sig[i];
        hist_a[a >> 4]++;
        hist_b[b >> 4]++;
        sum_a += (double)a;
        sum_b += (double)b;
        global_abs += (double)abs(a - b);
    }
    double mean_a = sum_a / 384.0;
    double mean_b = sum_b / 384.0;
    double mean_delta = mean_a - mean_b;
    double abs_mean_delta = fabs(mean_delta);
    double global_mad = global_abs / 384.0;

    double bc = 0.0;
    for (int k = 0; k < 16; k++) {
        bc += sqrt(((double)hist_a[k] / 384.0) * ((double)hist_b[k] / 384.0));
    }
    if (bc > 1.0) bc = 1.0;
    double hist_dist = sqrt(fmax(0.0, 1.0 - bc));

    double var_a = 0.0, var_b = 0.0, cov = 0.0;
    for (int i = 0; i < 384; i++) {
        double da = (double)curr[i] - mean_a;
        double db = (double)st->prev_sig[i] - mean_b;
        var_a += da * da;
        var_b += db * db;
        cov += da * db;
    }
    double denom = sqrt(var_a * var_b);
    double zncc = denom > 1e-3 ? (cov / denom) : (abs_mean_delta < 4.0 ? 1.0 : 0.0);

    bool has_chroma = (curr_len >= IIVE_SIG_BYTES &&
                       curr[IIVE_SIG_CHROMA_FLAG_OFF] == 1 &&
                       st->prev_sig[IIVE_SIG_CHROMA_FLAG_OFF] == 1);
    double chroma_mad = 0.0;
    if (has_chroma) {
        double c_abs = 0.0;
        for (int i = 0; i < 48; i++) {
            c_abs += (double)abs((int)curr[IIVE_SIG_CHROMA_CB_OFF + i] - (int)st->prev_sig[IIVE_SIG_CHROMA_CB_OFF + i]);
        }
        chroma_mad = c_abs / 48.0;
    }

    out.hist_dist = hist_dist;
    out.zncc = zncc;
    out.mean_delta = mean_delta;
    out.chroma_mad = chroma_mad;

    /* 2. Classify Scene Event: Flash vs Fade vs Hard Cut. */
    bool near_solid_a = (var_a / 384.0) < 12.0;
    bool near_solid_b = (var_b / 384.0) < 12.0;
    bool is_flash = false;
    bool is_fade = false;
    bool is_hard_cut = false;

    if (abs_mean_delta >= 26.0 && (zncc >= 0.52 || near_solid_a || near_solid_b)) {
        is_flash = true;
    } else if (abs_mean_delta >= 2.2 && abs_mean_delta < 26.0 && zncc >= 0.72 && hist_dist < 0.45) {
        int dir = mean_delta > 0.0 ? 1 : -1;
        if (st->fade_dir == dir) st->fade_streak++;
        else { st->fade_dir = dir; st->fade_streak = 1; }
        if (st->fade_streak >= 2) is_fade = true;
    } else {
        st->fade_streak = 0;
        st->fade_dir = 0;
    }

    if (!is_flash && !is_fade) {
        bool structural_break = (zncc < 0.36 && hist_dist >= 0.28 && global_mad >= 14.0);
        bool extreme_hist_break = (hist_dist >= 0.44 && global_mad >= 20.0 && zncc < 0.62);
        bool chroma_hard_cut = has_chroma && (chroma_mad >= 22.0);
        if (structural_break || extreme_hist_break || chroma_hard_cut) {
            is_hard_cut = true;
        }
    }

    if (is_hard_cut) {
        st->scene_cuts++;
        st->dropped_streak = 0;
        st->fade_streak = 0;
        st->fade_dir = 0;
        st->pan_streak = 0;
        st->regional_mixed_streak = 0;
        st->mixed_hold = 0;
        st->flash_cooldown = 0;
        st->run_count = 0;
        st->run_head = 0;
        st->hist_frames = 0;
        st->noise_count = 0;
        st->noise_head = 0;
        st->noise_floor = 0.0f;
        memset(st->block_noise, 0, sizeof(st->block_noise));
        memset(st->block_active_hist, 0, sizeof(st->block_active_hist));
        memset(st->block_cadence_map, 0, sizeof(st->block_cadence_map));
        memset(st->block_motion_conf, 0, sizeof(st->block_motion_conf));
        st->cadence = IIVE_CADENCE_UNKNOWN;
        st->cadence_confidence = 0.0f;
        iive_temporal_store_sig(st->prev_sig, curr, curr_len);

        out.scene_event = IIVE_SCENE_HARD_CUT;
        out.cadence = IIVE_CADENCE_UNKNOWN;
        out.is_duplicate = false;
        out.skip_interpolation = true;
        out.scene_confidence = (float)fmin(1.0, fmax(hist_dist * 1.8, chroma_mad / 28.0));
        out.drba_scale = 0.0f;
        return out;
    }

    if (is_flash) {
        st->flash_events++;
        st->flash_cooldown = 2;
        st->dropped_streak = 0;
        iive_temporal_store_sig(st->prev_sig, curr, curr_len);

        out.scene_event = IIVE_SCENE_FLASH;
        out.is_duplicate = false;
        out.skip_interpolation = true;
        out.scene_confidence = 0.9f;
        out.drba_scale = 0.0f;
        return out;
    }

    if (st->flash_cooldown > 0) st->flash_cooldown--;

    if (is_fade) {
        st->fade_frames++;
        out.scene_event = IIVE_SCENE_FADE;
        out.scene_confidence = 0.8f;
    }

    /* 3. Coarse 2D Global Motion Estimation (GMC) before regional residual analysis. */
    int pan_dx = 0, pan_dy = 0;
    double pan_gain = 0.0;
    bool proj_pan = !is_fade && iive_estimate_global_motion(curr, st->prev_sig, &pan_dx, &pan_dy, &pan_gain);

    /* 4. Block-level analysis: local noise, mean-normalized diff, Census, GMC residual & coherence. */
    double total_mad = 0.0, max1 = 0.0, max2 = 0.0, max_bshift = 0.0;
    int moving_blocks = 0, strong_blocks = 0, subtle_pan_blocks = 0, quiet_blocks = 0;
    double core_mad = 0.0, core_norm_mad = 0.0, core_max1 = 0.0, core_max_bshift = 0.0;
    int core_max_px = 0, core_coherent_local = 0, core_pan_blocks = 0, core_strong_blocks = 0;
    int core_pos_shift_blocks = 0, core_neg_shift_blocks = 0;
    int core_census_diff = 0;
    int gmc_bg_match_blocks = 0, gmc_fg_residual_blocks = 0;
    double core_bmad[IIVE_CORE_BLOCKS] = {0};
    float core_local_nf[IIVE_CORE_BLOCKS] = {0};
    int core_sig_conn[IIVE_CORE_BLOCKS] = {0};

    float cur_nf = st->noise_floor;
    int census_tol = (int)lround(fmax(3.0, 2.5 + 1.8 * (double)cur_nf));
    double pan_blk_thresh = 0.40 + 0.25 * (double)cur_nf;

    for (int blk = 0; blk < 24; blk++) {
        bool is_core = (blk < IIVE_CORE_BLOCKS);
        int gx = blk % 6;
        int gy = blk / 6;
        int base = blk * 16;

        /* Blend global noise floor with per-block local noise floor for core blocks. */
        float local_nf = is_core ? fmaxf(cur_nf * 0.65f, st->block_noise[blk]) : cur_nf;
        int sig_thresh = (int)lround(fmax(4.0, 3.0 + 1.5 * (double)local_nf));
        int px_thresh = (int)lround(fmax(7.0, 5.5 + 2.5 * (double)local_nf));

        int sum_abs = 0, sum_signed = 0, sig_px = 0, blk_max_px = 0;
        uint8_t active_mask[16] = {0};
        uint8_t sig_mask[16] = {0};

        for (int i = 0; i < 16; i++) {
            int d = (int)curr[base + i] - (int)st->prev_sig[base + i];
            int ad = abs(d);
            sum_abs += ad;
            sum_signed += d;
            if (ad >= sig_thresh) { sig_px++; sig_mask[i] = 1; }
            if (ad >= px_thresh) active_mask[i] = 1;
            if (ad > blk_max_px) blk_max_px = ad;
        }
        double signed_mean = (double)sum_signed / 16.0;
        double bmad = (double)sum_abs / 16.0;
        double bshift = fabs(signed_mean);

        /* Mean-normalized structural block MAD (invariant to small brightness drift). */
        double norm_abs = 0.0;
        for (int i = 0; i < 16; i++) {
            double d = (double)((int)curr[base + i] - (int)st->prev_sig[base + i]) - signed_mean;
            norm_abs += fabs(d);
        }
        double bnorm_mad = norm_abs / 16.0;

        /* 4-connected spatial coherence inside the 4x4 block (strong + sub-threshold micro-motion). */
        bool has_connected_pair = false;
        int active_cnt = 0;
        int sig_conn_cnt = 0;
        for (int sy = 0; sy < 4; sy++) {
            for (int sx = 0; sx < 4; sx++) {
                int idx = (sy << 2) + sx;
                if (active_mask[idx]) {
                    active_cnt++;
                    if ((sx < 3 && active_mask[idx + 1]) || (sy < 3 && active_mask[idx + 4])) {
                        has_connected_pair = true;
                    }
                }
                if (sig_mask[idx]) {
                    bool conn = (sx > 0 && sig_mask[idx - 1]) || (sx < 3 && sig_mask[idx + 1]) ||
                                (sy > 0 && sig_mask[idx - 4]) || (sy < 3 && sig_mask[idx + 4]);
                    if (conn) sig_conn_cnt++;
                }
            }
        }

        if (is_core) {
            /* Update per-block local noise EMA on quiet/non-fade frames. */
            if (!is_fade && bmad < 4.0) {
                float capped = (float)fmin(2.4, bmad);
                st->block_noise[blk] = st->block_noise[blk] > 0.0f
                    ? (st->block_noise[blk] * 0.85f + capped * 0.15f)
                    : capped;
            }

            /* Sample 4 interior Census points per core block (72 total). */
            for (int sy = 1; sy <= 2; sy++) {
                for (int sx = 1; sx <= 2; sx++) {
                    int x = (gx << 2) + sx;
                    int y = (gy << 2) + sy;
                    uint8_t ca = iive_census4(curr, x, y, census_tol);
                    uint8_t cb = iive_census4(st->prev_sig, x, y, census_tol);
                    core_census_diff += iive_popcnt4((uint8_t)(ca ^ cb));
                }
            }

            /* Regional GMC residual analysis (separates moving background from held character). */
            double bmad_comp = bmad;
            if (proj_pan && (pan_dx != 0 || pan_dy != 0)) {
                int comp_abs = 0;
                for (int sy = 0; sy < 4; sy++) {
                    int y = (gy << 2) + sy;
                    for (int sx = 0; sx < 4; sx++) {
                        int x = (gx << 2) + sx;
                        int a = (int)iive_sig_at(curr, x, y);
                        int b = (int)iive_sig_at(st->prev_sig, x + pan_dx, y + pan_dy);
                        comp_abs += abs(a - b);
                    }
                }
                bmad_comp = (double)comp_abs / 16.0;
                double bg_lim = 1.65 + (double)local_nf * 0.90;
                double fg_lim = 2.60 + (double)local_nf * 1.15;
                if (bmad_comp < bg_lim && bmad > bmad_comp * 1.20) {
                    gmc_bg_match_blocks++;
                    st->block_cadence_map[blk] = (uint8_t)IIVE_CADENCE_ONES;
                    st->block_motion_conf[blk] = (float)fmin(1.0, (bmad - bmad_comp) / fmax(1.0, bmad));
                } else if (bmad_comp > fg_lim && bmad_comp > bmad * 0.65) {
                    gmc_fg_residual_blocks++;
                    st->block_cadence_map[blk] = (uint8_t)IIVE_CADENCE_MIXED;
                    st->block_motion_conf[blk] = (float)fmin(1.0, bmad_comp / 8.0);
                } else {
                    st->block_cadence_map[blk] = (uint8_t)IIVE_CADENCE_STATIC;
                    st->block_motion_conf[blk] = 0.0f;
                }
            }

            /* Update 6-frame regional block motion bitmask. */
            bool blk_moved = (bmad >= (1.35 + (double)local_nf * 0.85)) || has_connected_pair;
            st->block_active_hist[blk] = (uint8_t)(((st->block_active_hist[blk] << 1) | (blk_moved ? 1u : 0u)) & 0x3Fu);
        }

        total_mad += bmad;
        if (bmad >= max1) { max2 = max1; max1 = bmad; }
        else if (bmad > max2) { max2 = bmad; }
        if (bshift > max_bshift) max_bshift = bshift;
        if (bmad >= 1.5 || bshift >= 0.85 || sig_px >= 3) moving_blocks++;
        if (bmad >= 3.2 || sig_px >= 5) strong_blocks++;
        if (bshift >= 0.45) subtle_pan_blocks++;
        if (bmad < 1.2) quiet_blocks++;

        if (is_core) {
            core_bmad[blk] = bmad;
            core_local_nf[blk] = local_nf;
            core_sig_conn[blk] = sig_conn_cnt;
            core_mad += bmad;
            core_norm_mad += bnorm_mad;
            if (bmad > core_max1) core_max1 = bmad;
            if (bshift > core_max_bshift) core_max_bshift = bshift;
            if (blk_max_px > core_max_px) core_max_px = blk_max_px;
            if (has_connected_pair || active_cnt >= 4) core_coherent_local++;
            if (bshift >= pan_blk_thresh) core_pan_blocks++;
            if (signed_mean >= (0.25 + 0.20 * (double)cur_nf)) core_pos_shift_blocks++;
            else if (signed_mean <= -(0.25 + 0.20 * (double)cur_nf)) core_neg_shift_blocks++;
            if (bmad >= (2.2 + 0.8 * (double)local_nf) || sig_px >= 5) core_strong_blocks++;
        }
    }

    if (st->hist_frames < 6) st->hist_frames++;

    double core_trimmed = (core_mad - core_max1) / 17.0;
    double core_norm_mean = core_norm_mad / 18.0;
    double census_ratio = (double)core_census_diff / (72.0 * 4.0);

    /* Localized 1-block micro-motion guard (lip-flap / eye-blink / subtle cel shift):
     * detects a single block whose MAD spikes cleanly above the frame's trimmed median
     * with >=3 4-connected pixels exceeding sig_thresh, while staying immune to isotropic grain. */
    bool core_micro_motion = false;
    for (int blk = 0; blk < IIVE_CORE_BLOCKS; blk++) {
        double outlier_margin = 1.15 + 0.45 * (double)core_local_nf[blk];
        if (core_sig_conn[blk] >= 3 && (core_bmad[blk] - core_trimmed) >= outlier_margin) {
            core_micro_motion = true;
            break;
        }
    }

    int grad_flips = 0;
    double grad_orient_diff = is_fade ? 0.0
        : iive_core_grad_orient_diff(curr, st->prev_sig, cur_nf, &grad_flips);
    out.grad_orient_diff = grad_orient_diff;

    /* Update online noise floor on non-fade, non-pan, low-edge-change frames so
     * sustained 24fps sakuga motion cannot inflate the static grain noise floor,
     * while avoiding circular dependence on core_coherent_local (which depends on noise_floor)
     * so grainy 480p DVD/WebRip sources converge cleanly. */
    bool quiet_for_noise = !is_fade && !proj_pan && (grad_orient_diff < 0.14) && (core_trimmed < 3.5);
    float noise_floor = quiet_for_noise
        ? iive_temporal_update_noise_floor(st, (float)core_trimmed)
        : st->noise_floor;
    out.core_trimmed_mad = core_trimmed;
    out.noise_floor = noise_floor;
    out.coherent_local_motion = (core_coherent_local > 0);
    out.micro_local_motion = core_micro_motion;

    /* 5. Global Pan & Regional Mixed-Cadence detection. */
    bool coherent_shift_pan =
        (core_pos_shift_blocks >= 10 && core_neg_shift_blocks <= 2) ||
        (core_neg_shift_blocks >= 10 && core_pos_shift_blocks <= 2);
    bool global_pan = proj_pan || (coherent_shift_pan && core_trimmed >= 0.70);
    out.pan_gain = pan_gain;
    out.pan_dx = pan_dx;
    out.pan_dy = pan_dy;
    out.global_pan = global_pan;

    /* Case A: 24fps global background pan + 8fps held/independent character residual. */
    bool gmc_regional_mixed = proj_pan && (gmc_bg_match_blocks >= 5) && (gmc_fg_residual_blocks >= 2);

    /* Case B: Regional temporal frequency split (Ones region + Twos/Threes region coexisting). */
    int ones_blocks = 0, low_rate_blocks = 0;
    if (st->hist_frames >= 6 && !is_fade) {
        for (int blk = 0; blk < IIVE_CORE_BLOCKS; blk++) {
            uint8_t h = st->block_active_hist[blk];
            int ones = iive_popcnt6(h);
            if (ones >= 5) {
                ones_blocks++;
                if (!proj_pan) {
                    st->block_cadence_map[blk] = (uint8_t)IIVE_CADENCE_ONES;
                    st->block_motion_conf[blk] = (float)ones / 6.0f;
                }
            } else if (ones >= 2 && ones <= 3) {
                /* Require alternating transitions (not a single burst) to confirm Twos/Threes. */
                uint8_t trans = (uint8_t)((h ^ (h >> 1)) & 0x1Fu);
                if (iive_popcnt6(trans) >= 2) {
                    low_rate_blocks++;
                    if (!proj_pan) {
                        st->block_cadence_map[blk] = (uint8_t)(ones == 3 ? IIVE_CADENCE_TWOS : IIVE_CADENCE_THREES);
                        st->block_motion_conf[blk] = 0.7f;
                    }
                }
            }
        }
    }
    bool freq_regional_mixed = (ones_blocks >= 3 && low_rate_blocks >= 3);
    bool regional_mixed = gmc_regional_mixed || freq_regional_mixed;
    out.regional_mixed = regional_mixed;
    out.mixed_block_ratio = proj_pan
        ? ((float)gmc_fg_residual_blocks / (float)IIVE_CORE_BLOCKS)
        : ((float)(ones_blocks + low_rate_blocks) / (float)IIVE_CORE_BLOCKS);

    if (global_pan && !is_fade) {
        st->pan_streak++;
        if (st->pan_streak >= 2) {
            st->mixed_hold = 6;
            st->mixed_frames++;
        }
    } else {
        st->pan_streak = 0;
    }

    if (regional_mixed && !is_fade) {
        st->regional_mixed_streak++;
        if (st->regional_mixed_streak >= 2 || gmc_regional_mixed) {
            if (st->mixed_hold < 8) st->mixed_hold = 8;
            st->mixed_frames++;
        }
    } else {
        st->regional_mixed_streak = 0;
    }

    if (!global_pan && !regional_mixed && st->mixed_hold > 0) {
        st->mixed_hold--;
    }

    /* 6. Precision-first cadence-aware adaptive duplicate decision. */
    int prev_dropped_streak = st->dropped_streak;
    out.prev_dropped_streak = prev_dropped_streak;
    bool allow_dup = (pre_decimate > 0) && !is_fade && (st->flash_cooldown == 0) &&
                     !global_pan && !regional_mixed && (st->mixed_hold == 0) &&
                     (!has_chroma || chroma_mad < 4.0) &&
                     (pair_dt > 0.0 && pair_dt < 0.25) &&
                     (st->dropped_streak < max_drop);
    bool is_dup = false;

    if (allow_dup) {
        double noise_pad = fmin(1.45, (double)noise_floor * 0.80);
        double grad_lim = 0.085 + (double)noise_floor * 0.055;
        int grad_flip_lim = (int)lround(5.0 + (double)noise_floor * 4.0);
        bool grad_ok = (grad_orient_diff < grad_lim) && (grad_flips <= grad_flip_lim);

        if (pre_decimate == 3) {
            /* Cadence-aware feedback:
             *  - Confident ONES (24fps sakuga): tighten tolerance to protect subtle true motion.
             *  - Confident TWOS (12fps) about to drop a 2nd consecutive frame: tighten to avoid 2-2-3-1 wobble.
             *  - Already 2+ frames dropped: require strong static evidence before extending gap to 4 frames. */
            double cadence_tighten = 1.0;
            if (st->cadence == IIVE_CADENCE_ONES && st->cadence_confidence >= 0.75f && st->run_count >= 5 && st->dropped_streak == 0) {
                cadence_tighten = 0.72;
            } else if (st->cadence == IIVE_CADENCE_TWOS && st->cadence_confidence >= 0.70f && st->dropped_streak >= 1) {
                cadence_tighten = 0.75;
            } else if (st->dropped_streak >= 2) {
                cadence_tighten = 0.80;
            }

            double trimmed_lim = (0.85 + noise_pad) * cadence_tighten;
            double max1_lim = (1.85 + noise_pad * 1.25) * cadence_tighten;
            double norm_lim = (0.90 + noise_pad * 0.95) * cadence_tighten;
            double census_lim = (0.065 + (double)noise_floor * 0.085) * cadence_tighten;
            double max_bshift_lim = (0.72 + (double)noise_floor * 0.40) * cadence_tighten;
            int anime_flip_lim = (int)lround((double)grad_flip_lim * cadence_tighten);
            if (anime_flip_lim < 3) anime_flip_lim = 3;
            bool anime_grad_ok = (grad_orient_diff < grad_lim * cadence_tighten) && (grad_flips <= anime_flip_lim);
            bool isolated_grain_ok = (core_coherent_local == 0) && !core_micro_motion;
            bool px_ok = (core_max_px < (int)lround(10.0 + (double)noise_floor * 3.0));
            is_dup = isolated_grain_ok && px_ok && anime_grad_ok &&
                     (core_trimmed < trimmed_lim) &&
                     (core_max1 < max1_lim) &&
                     (core_norm_mean < norm_lim) &&
                     (census_ratio < census_lim) &&
                     (core_strong_blocks == 0) &&
                     (core_pan_blocks <= (noise_floor >= 0.7f ? 6 : 2)) &&
                     (core_max_bshift < max_bshift_lim);
        } else {
            double trimmed_mean = (total_mad - max1 - max2) / 22.0;
            bool strict_dup = grad_ok &&
                              (trimmed_mean < 0.45 + noise_pad * 0.4) &&
                              (max1 < 2.2 + noise_pad) &&
                              (strong_blocks == 0) && (subtle_pan_blocks < 5) &&
                              (core_coherent_local == 0);
            bool grainy_static = grad_ok &&
                                 (trimmed_mean < 0.95 + noise_pad * 0.7) &&
                                 (max_bshift < 0.75) && (moving_blocks <= 1) &&
                                 (strong_blocks == 0) && (subtle_pan_blocks < 4) &&
                                 (core_coherent_local == 0);
            is_dup = strict_dup || grainy_static ||
                     (pre_decimate == 2 && grad_ok && quiet_blocks >= 16 && subtle_pan_blocks < 7 && core_coherent_local == 0);
        }
    }

    if (is_dup) {
        st->dropped_streak++;
        out.is_duplicate = true;
    } else {
        int completed_run = st->dropped_streak + 1;
        iive_temporal_record_run(st, completed_run);
        iive_temporal_store_sig(st->prev_sig, curr, curr_len);
        st->dropped_streak = 0;
        out.is_duplicate = false;
    }

    out.cadence = st->cadence;
    out.cadence_confidence = st->cadence_confidence;

    /* 7. Gap-length-aware large-motion ghost-hold protection for anime decimation. */
    bool large_motion = false;
    if (!is_dup && !out.skip_interpolation) {
        if (prev_dropped_streak >= 2) {
            /* 3s+ gap (~125ms+, 5-7 synthesized frames): stricter guard against multi-frame morphing. */
            large_motion = (core_trimmed > 18.0 && zncc < 0.74) ||
                           (core_trimmed > 14.0 && zncc < 0.58 && grad_orient_diff > 0.35);
        } else {
            /* 2s gap (~83ms) or 1s gap: guard extreme pose snaps / whip-pans. */
            large_motion = (core_trimmed > 24.0 && zncc < 0.68) ||
                           (core_trimmed > 18.0 && zncc < 0.52 && grad_orient_diff > 0.42);
        }
    }
    out.large_motion = large_motion;
    if (pre_decimate == 3 && !is_dup && !out.skip_interpolation &&
        prev_dropped_streak > 0 && large_motion) {
        out.anime_ghost_hold = true;
        st->ghost_holds++;
    }

    /* 8. CadenceConfidence x SceneConfidence DRBA scaling (with post-decimation motion taper). */
    if (out.anime_ghost_hold) {
        out.drba_scale = 0.0f;
    } else if (is_fade) {
        out.drba_scale = 0.45f;
    } else if (st->cadence == IIVE_CADENCE_MIXED || global_pan || regional_mixed) {
        out.drba_scale = 0.55f;
    } else if (st->cadence == IIVE_CADENCE_ONES) {
        out.drba_scale = 0.65f;
    } else if (st->cadence == IIVE_CADENCE_TWOS || st->cadence == IIVE_CADENCE_THREES) {
        out.drba_scale = 0.75f + 0.25f * st->cadence_confidence;
    } else {
        out.drba_scale = 0.85f;
    }
    if (!out.anime_ghost_hold && pre_decimate == 3 && prev_dropped_streak > 0 &&
        core_trimmed > 12.0 && zncc < 0.80) {
        out.drba_scale *= 0.70f;
    }
    return out;
}

static inline struct iive_temporal_result iive_temporal_analyze(
    struct iive_temporal_state *st,
    const uint8_t curr[384],
    int pre_decimate,
    double pair_dt,
    int max_drop
) {
    return iive_temporal_analyze_ex(st, curr, IIVE_SIG_LUMA_BYTES, pre_decimate, pair_dt, max_drop);
}

#endif /* IIVE_TEMPORAL_H */
