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
 * Phase 1 (P0) capabilities:
 *   1. Scene Cut / Flash / Fade pre-detection before RIFE inference.
 *   2. Precision-first adaptive deduplication:
 *        - Sliding-window online noise-floor estimation (handles grainy cel anime).
 *        - Block mean-normalized structural diff + 4-neighbor Census distance.
 *        - Top-K local block protection with 4-connected spatial coherence
 *          (preserves subtle mouth/eye motion while rejecting isolated grain).
 *   3. Lightweight 1D projection cross-correlation global pan detector ->
 *      automatically flags Mixed cadence and disables global deduplication so
 *      24fps camera pans over 8fps characters never judder.
 *   4. Hysteresis cadence state machine (Unknown / Ones / Twos / Threes /
 *      Mixed / Static) plus confidence-modulated DRBA scaling.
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

#define IIVE_TEMP_NOISE_WIN 20
#define IIVE_TEMP_RUN_WIN   12

struct iive_temporal_state {
    uint8_t prev_sig[384];
    bool has_prev;

    /* Sliding window of recent core_trimmed_mad values for online noise floor. */
    float noise_ring[IIVE_TEMP_NOISE_WIN];
    int noise_count;
    int noise_head;
    float noise_floor;

    /* Fade / flash tracking. */
    int fade_streak;
    int fade_dir; /* +1 brightening, -1 darkening, 0 none */
    int flash_cooldown;

    /* Global pan / Mixed-cadence hysteresis. */
    int pan_streak;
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
};

struct iive_temporal_result {
    enum iive_scene_event scene_event;
    enum iive_cadence_state cadence;
    bool is_duplicate;
    bool skip_interpolation;
    float scene_confidence;
    float cadence_confidence;
    float drba_scale;

    /* Diagnostic telemetry / unit-test inspection. */
    double hist_dist;
    double zncc;
    double mean_delta;
    double core_trimmed_mad;
    double noise_floor;
    double pan_gain;
    bool global_pan;
    bool coherent_local_motion;
};

static inline void iive_temporal_reset(struct iive_temporal_state *st) {
    if (!st) return;
    uint64_t cuts = st->scene_cuts;
    uint64_t flashes = st->flash_events;
    uint64_t fades = st->fade_frames;
    uint64_t mixed = st->mixed_frames;
    memset(st, 0, sizeof(*st));
    st->scene_cuts = cuts;
    st->flash_events = flashes;
    st->fade_frames = fades;
    st->mixed_frames = mixed;
}

static inline void iive_temporal_reset_all(struct iive_temporal_state *st) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
}

/* Map 2D grid coordinates (x in 0..23, y in 0..15) into the 384-byte block layout. */
static inline uint8_t iive_sig_at(const uint8_t sig[384], int x, int y) {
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
    /* Compute the 20th-percentile (2nd-smallest in <=20 samples) positive diff
     * so clean duplicate frames don't collapse a genuinely noisy source's floor
     * while avoiding distortion from active motion frames. */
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
 * Lightweight 1D horizontal & vertical projection cross-correlation on the core
 * 24x12 region (top 3 block rows, excluding bottom subtitle band).
 * Detects coherent global camera translation (pan/tilt) at O(W+H) cost.
 */
static inline bool iive_detect_global_pan(const uint8_t cur[384], const uint8_t prev[384],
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

    /* Evaluate zero-shift vs +-1..2 grid-step shifts on interior overlap. */
    double h_err0 = 0.0, h_best = 1e9;
    int h_best_d = 0;
    for (int d = -2; d <= 2; d++) {
        double err = 0.0;
        int cnt = 0;
        for (int x = 2; x < 22; x++) {
            err += fabs(hx_cur[x] - hx_prev[x + d]);
            cnt++;
        }
        err /= (double)cnt;
        if (d == 0) h_err0 = err;
        else if (err < h_best) { h_best = err; h_best_d = d; }
    }

    double v_err0 = 0.0, v_best = 1e9;
    int v_best_d = 0;
    for (int d = -2; d <= 2; d++) {
        double err = 0.0;
        int cnt = 0;
        for (int y = 2; y < 10; y++) {
            err += fabs(vy_cur[y] - vy_prev[y + d]);
            cnt++;
        }
        err /= (double)cnt;
        if (d == 0) v_err0 = err;
        else if (err < v_best) { v_best = err; v_best_d = d; }
    }

    double h_gain = (h_err0 >= 1.35 && h_best_d != 0) ? ((h_err0 - h_best) / h_err0) : 0.0;
    double v_gain = (v_err0 >= 1.35 && v_best_d != 0) ? ((v_err0 - v_best) / v_err0) : 0.0;
    double best_gain = h_gain > v_gain ? h_gain : v_gain;
    if (out_pan_gain) *out_pan_gain = best_gain;
    return best_gain >= 0.30;
}

/*
 * Main per-frame entry point. Must be called BEFORE RIFE inference.
 *   pre_decimate: 0=off, 1=conservative, 2=moderate, 3=anime-core
 *   pair_dt:      PTS delta from previous retained frame in seconds
 *   max_drop:     maximum consecutive duplicate frames allowed to drop
 */
static inline struct iive_temporal_result iive_temporal_analyze(
    struct iive_temporal_state *st,
    const uint8_t curr[384],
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

    if (!st || !curr) return out;
    if (!st->has_prev) {
        memcpy(st->prev_sig, curr, 384);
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

    out.hist_dist = hist_dist;
    out.zncc = zncc;
    out.mean_delta = mean_delta;

    /* 2. Classify Scene Event: Flash vs Fade vs Hard Cut. */
    bool near_solid_a = (var_a / 384.0) < 12.0;
    bool near_solid_b = (var_b / 384.0) < 12.0;
    bool is_flash = false;
    bool is_fade = false;
    bool is_hard_cut = false;

    if (abs_mean_delta >= 26.0 && (zncc >= 0.52 || near_solid_a || near_solid_b)) {
        /* Sudden global flash-to-white/black or recovery from flash while structure remains. */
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
        if (structural_break || extreme_hist_break) {
            is_hard_cut = true;
        }
    }

    if (is_hard_cut) {
        st->scene_cuts++;
        st->dropped_streak = 0;
        st->fade_streak = 0;
        st->fade_dir = 0;
        st->pan_streak = 0;
        st->mixed_hold = 0;
        st->flash_cooldown = 0;
        st->run_count = 0;
        st->run_head = 0;
        st->cadence = IIVE_CADENCE_UNKNOWN;
        st->cadence_confidence = 0.0f;
        memcpy(st->prev_sig, curr, 384);

        out.scene_event = IIVE_SCENE_HARD_CUT;
        out.cadence = IIVE_CADENCE_UNKNOWN;
        out.is_duplicate = false;
        out.skip_interpolation = true;
        out.scene_confidence = (float)fmin(1.0, hist_dist * 1.8);
        out.drba_scale = 0.0f;
        return out;
    }

    if (is_flash) {
        st->flash_events++;
        st->flash_cooldown = 2;
        st->dropped_streak = 0;
        memcpy(st->prev_sig, curr, 384);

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

    /* 3. Block-level analysis: mean-normalized diff, Census, Top-K & spatial coherence. */
    double total_mad = 0.0, max1 = 0.0, max2 = 0.0, max_bshift = 0.0;
    int moving_blocks = 0, strong_blocks = 0, subtle_pan_blocks = 0, quiet_blocks = 0;
    double core_mad = 0.0, core_norm_mad = 0.0, core_max1 = 0.0, core_max_bshift = 0.0;
    int core_max_px = 0, core_coherent_local = 0, core_pan_blocks = 0, core_strong_blocks = 0;
    int core_pos_shift_blocks = 0, core_neg_shift_blocks = 0;
    int core_census_diff = 0;

    float cur_nf = st->noise_floor;
    int sig_thresh = (int)lround(fmax(4.0, 3.0 + 1.5 * (double)cur_nf));
    int px_thresh = (int)lround(fmax(7.0, 5.5 + 2.5 * (double)cur_nf));
    int census_tol = (int)lround(fmax(3.0, 2.5 + 1.8 * (double)cur_nf));
    double pan_blk_thresh = 0.40 + 0.25 * (double)cur_nf;

    for (int blk = 0; blk < 24; blk++) {
        bool is_core = (blk < 18);
        int gx = blk % 6;
        int gy = blk / 6;
        int base = blk * 16;
        int sum_abs = 0, sum_signed = 0, sig_px = 0, blk_max_px = 0;
        uint8_t active_mask[16] = {0};

        for (int i = 0; i < 16; i++) {
            int d = (int)curr[base + i] - (int)st->prev_sig[base + i];
            int ad = abs(d);
            sum_abs += ad;
            sum_signed += d;
            if (ad >= sig_thresh) sig_px++;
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

        /* 4-connected spatial coherence inside the 4x4 block: distinguishes real
         * localized mouth/eye movement from isolated single-pixel film grain. */
        bool has_connected_pair = false;
        int active_cnt = 0;
        for (int sy = 0; sy < 4; sy++) {
            for (int sx = 0; sx < 4; sx++) {
                int idx = (sy << 2) + sx;
                if (!active_mask[idx]) continue;
                active_cnt++;
                if ((sx < 3 && active_mask[idx + 1]) || (sy < 3 && active_mask[idx + 4])) {
                    has_connected_pair = true;
                }
            }
        }

        if (is_core) {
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
            core_mad += bmad;
            core_norm_mad += bnorm_mad;
            if (bmad > core_max1) core_max1 = bmad;
            if (bshift > core_max_bshift) core_max_bshift = bshift;
            if (blk_max_px > core_max_px) core_max_px = blk_max_px;
            if (has_connected_pair || active_cnt >= 4) core_coherent_local++;
            if (bshift >= pan_blk_thresh) core_pan_blocks++;
            if (signed_mean >= (0.25 + 0.20 * (double)cur_nf)) core_pos_shift_blocks++;
            else if (signed_mean <= -(0.25 + 0.20 * (double)cur_nf)) core_neg_shift_blocks++;
            if (bmad >= (2.2 + 0.8 * (double)cur_nf) || sig_px >= 5) core_strong_blocks++;
        }
    }

    double core_trimmed = (core_mad - core_max1) / 17.0;
    double core_norm_mean = core_norm_mad / 18.0;
    double census_ratio = (double)core_census_diff / (72.0 * 4.0);

    /* Update online noise floor on non-fade, non-cut frames. */
    float noise_floor = is_fade ? st->noise_floor
                                : iive_temporal_update_noise_floor(st, (float)core_trimmed);
    out.core_trimmed_mad = core_trimmed;
    out.noise_floor = noise_floor;
    out.coherent_local_motion = (core_coherent_local > 0);

    /* 4. Global Pan / Mixed-Cadence detection. */
    double pan_gain = 0.0;
    bool proj_pan = iive_detect_global_pan(curr, st->prev_sig, &pan_gain);
    bool coherent_shift_pan =
        (core_pos_shift_blocks >= 10 && core_neg_shift_blocks <= 2) ||
        (core_neg_shift_blocks >= 10 && core_pos_shift_blocks <= 2);
    bool global_pan = proj_pan || (coherent_shift_pan && core_trimmed >= 0.70);
    out.pan_gain = pan_gain;
    out.global_pan = global_pan;

    if (global_pan && !is_fade) {
        st->pan_streak++;
        if (st->pan_streak >= 2) {
            st->mixed_hold = 6;
            st->mixed_frames++;
        }
    } else {
        st->pan_streak = 0;
        if (st->mixed_hold > 0) st->mixed_hold--;
    }

    /* 5. Precision-first adaptive duplicate decision. */
    bool allow_dup = (pre_decimate > 0) && !is_fade && (st->flash_cooldown == 0) &&
                     !global_pan && (st->mixed_hold == 0) &&
                     (pair_dt > 0.0 && pair_dt < 0.25) &&
                     (st->dropped_streak < max_drop);
    bool is_dup = false;

    if (allow_dup) {
        double noise_pad = fmin(1.45, (double)noise_floor * 0.80);
        if (pre_decimate == 3) {
            /* Anime-core mode: precision-first with adaptive noise pad + Census +
             * spatial-coherence local motion protection (preserves lip-sync / blinks). */
            double trimmed_lim = 0.85 + noise_pad;
            double max1_lim = 1.85 + noise_pad * 1.25;
            double norm_lim = 0.90 + noise_pad * 0.95;
            double census_lim = 0.065 + (double)noise_floor * 0.085;
            double max_bshift_lim = 0.72 + (double)noise_floor * 0.40;
            bool isolated_grain_ok = (core_coherent_local == 0);
            bool px_ok = (core_max_px < (int)lround(10.0 + (double)noise_floor * 3.0));
            is_dup = isolated_grain_ok && px_ok &&
                     (core_trimmed < trimmed_lim) &&
                     (core_max1 < max1_lim) &&
                     (core_norm_mean < norm_lim) &&
                     (census_ratio < census_lim) &&
                     (core_strong_blocks == 0) &&
                     (core_pan_blocks <= (noise_floor >= 0.7f ? 6 : 2)) &&
                     (core_max_bshift < max_bshift_lim);
        } else {
            double trimmed_mean = (total_mad - max1 - max2) / 22.0;
            bool strict_dup = (trimmed_mean < 0.45 + noise_pad * 0.4) &&
                              (max1 < 2.2 + noise_pad) &&
                              (strong_blocks == 0) && (subtle_pan_blocks < 5) &&
                              (core_coherent_local == 0);
            bool grainy_static = (trimmed_mean < 0.95 + noise_pad * 0.7) &&
                                 (max_bshift < 0.75) && (moving_blocks <= 1) &&
                                 (strong_blocks == 0) && (subtle_pan_blocks < 4) &&
                                 (core_coherent_local == 0);
            is_dup = strict_dup || grainy_static ||
                     (pre_decimate == 2 && quiet_blocks >= 16 && subtle_pan_blocks < 7 && core_coherent_local == 0);
        }
    }

    if (is_dup) {
        st->dropped_streak++;
        out.is_duplicate = true;
    } else {
        int completed_run = st->dropped_streak + 1;
        iive_temporal_record_run(st, completed_run);
        memcpy(st->prev_sig, curr, 384);
        st->dropped_streak = 0;
        out.is_duplicate = false;
    }

    out.cadence = st->cadence;
    out.cadence_confidence = st->cadence_confidence;

    /* 6. Confidence-modulated DRBA scaling. */
    if (is_fade) {
        out.drba_scale = 0.50f;
    } else if (st->cadence == IIVE_CADENCE_MIXED || global_pan) {
        out.drba_scale = 0.60f;
    } else if (st->cadence == IIVE_CADENCE_ONES) {
        out.drba_scale = 0.70f;
    } else {
        out.drba_scale = 1.0f;
    }
    return out;
}

#endif /* IIVE_TEMPORAL_H */
