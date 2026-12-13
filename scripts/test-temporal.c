// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * Comprehensive unit-test suite for native/mpv-filter/iive_temporal.h
 * Covers Phase 1 (P0) + Phase 4 (P1) temporal cadence, scene-cut/flash/fade,
 * adaptive noise floor, gradient orientation protection, robust 2D GMC,
 * regional mixed-cadence detection, and CadenceConfidence x SceneConfidence DRBA scaling.
 */
#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "iive_temporal.h"

static void set_px(uint8_t sig[384], int x, int y, uint8_t val) {
    int gx = x >> 2, gy = y >> 2, sx = x & 3, sy = y & 3;
    sig[((gy * 6 + gx) << 4) + (sy << 2) + sx] = val;
}

static uint8_t clamp_u8(int v) {
    if (v < 16) return 16;
    if (v > 235) return 235;
    return (uint8_t)v;
}

static void fill_bg_pattern(uint8_t sig[384], int shift_x, int shift_y) {
    for (int y = 0; y < 16; y++) {
        for (int x = 0; x < 24; x++) {
            int sx = x + shift_x;
            int sy = y + shift_y;
            double v = 128.0 + 55.0 * sin(sx * 0.72) + 35.0 * cos(sy * 0.85)
                     + 22.0 * sin((sx + sy) * 0.55);
            set_px(sig, x, y, clamp_u8((int)lround(v)));
        }
    }
}

/* Deterministic pseudo-random helper for grain tests. */
static uint32_t xorshift32(uint32_t *state) {
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *state = x;
    return x;
}

/* 1. Identical frame -> duplicate; subtle cel line-art shift -> protected via grad_orient_diff. */
static void test_duplicate_vs_cel_line_art(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t base[384], shifted[384];
    memset(base, 120, sizeof(base));
    for (int y = 2; y <= 9; y++) {
        set_px(base, 10, y, 22);
        set_px(base, 11, y, 22);
    }

    struct iive_temporal_result r0 = iive_temporal_analyze(&st, base, 3, 1.0 / 24.0, 3);
    assert(!r0.is_duplicate);

    struct iive_temporal_result r1 = iive_temporal_analyze(&st, base, 3, 1.0 / 24.0, 3);
    assert(r1.is_duplicate);
    assert(r1.grad_orient_diff < 0.01);

    memcpy(shifted, base, sizeof(base));
    for (int y = 2; y <= 9; y++) {
        set_px(shifted, 10, y, 120);
        set_px(shifted, 11, y, 22);
        set_px(shifted, 12, y, 22);
    }
    struct iive_temporal_result r2 = iive_temporal_analyze(&st, shifted, 3, 1.0 / 24.0, 3);
    assert(!r2.is_duplicate);
    assert(r2.grad_orient_diff > 0.08);
    printf("  [PASS] 1. Duplicate vs cel line-art shift (grad_orient_diff=%.3f)\n",
           r2.grad_orient_diff);
}

/* 2. Mild film grain on static frames: online noise floor adapts and still deduplicates cleanly. */
static void test_noisy_static_deduplication(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t base[384], noisy[384];
    fill_bg_pattern(base, 0, 0);
    uint32_t rng = 0x13579BDFu;
    int dups = 0;

    for (int f = 0; f < 16; f++) {
        memcpy(noisy, base, sizeof(noisy));
        /* Add +/-1 isotropic compression grain without coherent edges. */
        for (int i = 0; i < 384; i++) {
            int jitter = (int)(xorshift32(&rng) % 3u) - 1;
            noisy[i] = clamp_u8((int)noisy[i] + jitter);
        }
        struct iive_temporal_result r = iive_temporal_analyze(&st, noisy, 3, 1.0 / 24.0, 3);
        if (f > 0 && r.is_duplicate) dups++;
    }
    assert(st.noise_floor > 0.1f);
    assert(dups >= 8);
    printf("  [PASS] 2. Noisy static deduplication (noise_floor=%.2f, dups=%d/15)\n",
           st.noise_floor, dups);
}

/* 3. 24fps global background pan + 8fps stationary character -> robust GMC regional_mixed. */
static void test_gmc_pan_with_held_character(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    bool detected_gmc_mixed = false;
    bool any_dup_during_pan = false;

    for (int f = 0; f < 6; f++) {
        uint8_t sig[384];
        fill_bg_pattern(sig, f, 0);
        for (int y = 4; y < 12; y++) {
            for (int x = 8; x < 16; x++) {
                set_px(sig, x, y, ((x + y) % 2 == 0) ? 210 : 45);
            }
        }
        struct iive_temporal_result r = iive_temporal_analyze(&st, sig, 3, 1.0 / 24.0, 3);
        if (f >= 1) {
            if (r.is_duplicate) any_dup_during_pan = true;
            if (r.global_pan && r.regional_mixed) {
                detected_gmc_mixed = true;
                assert(r.pan_dx != 0);
                assert(r.drba_scale <= 0.56f);
            }
        }
    }
    assert(detected_gmc_mixed);
    assert(!any_dup_during_pan);
    assert(st.cadence == IIVE_CADENCE_MIXED);
    printf("  [PASS] 3. 24fps pan + 8fps held character -> GMC regional_mixed & Mixed cadence\n");
}

/* 4. Regional temporal frequency split (Ones region + Twos region over stable scene). */
static void test_regional_frequency_split(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    bool detected_freq_mixed = false;
    uint8_t base[384], sig[384];
    fill_bg_pattern(base, 0, 0);

    for (int f = 0; f < 10; f++) {
        memcpy(sig, base, sizeof(sig));
        for (int y = 0; y < 12; y++) {
            for (int x = 0; x < 8; x++) {
                int delta = ((f % 2 == 0) ? 10 : -10);
                set_px(sig, x, y, clamp_u8((int)iive_sig_at(base, x, y) + delta));
            }
        }
        int phase2 = (f / 2) % 2;
        for (int y = 0; y < 12; y++) {
            for (int x = 16; x < 24; x++) {
                int delta = (phase2 == 0 ? 10 : -10);
                set_px(sig, x, y, clamp_u8((int)iive_sig_at(base, x, y) + delta));
            }
        }
        struct iive_temporal_result r = iive_temporal_analyze(&st, sig, 3, 1.0 / 24.0, 3);
        assert(r.scene_event == IIVE_SCENE_NORMAL);
        if (f >= 6 && r.regional_mixed) {
            detected_freq_mixed = true;
            assert(!r.is_duplicate);
            assert(r.drba_scale <= 0.56f);
        }
    }
    assert(detected_freq_mixed);
    printf("  [PASS] 4. Regional Ones + Twos frequency split -> regional_mixed\n");
}

/* 5. Classic Anime on Twos (12fps inside 24fps container) -> locks TWOS & high drba_scale. */
static void test_cadence_twos_lock(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t base[384], sig[384];
    fill_bg_pattern(base, 0, 0);
    struct iive_temporal_result last = {0};

    for (int f = 0; f < 14; f++) {
        int pose = f / 2;
        memcpy(sig, base, sizeof(sig));
        /* Local character arm moves every 2 frames without triggering global pan or hard cut. */
        int bar_x = 6 + (pose % 6) * 2;
        for (int y = 3; y < 10; y++) {
            set_px(sig, bar_x, y, 22);
            set_px(sig, bar_x + 1, y, 22);
        }
        last = iive_temporal_analyze(&st, sig, 3, 1.0 / 24.0, 3);
    }
    assert(last.cadence == IIVE_CADENCE_TWOS);
    assert(last.cadence_confidence >= 0.70f);
    assert(last.drba_scale >= 0.90f);
    printf("  [PASS] 5. Anime on Twos lock (cadence=%s conf=%.2f drba_scale=%.2f)\n",
           iive_cadence_name(last.cadence), last.cadence_confidence, last.drba_scale);
}

/* 6. Classic Anime on Threes (8fps inside 24fps container) -> locks THREES. */
static void test_cadence_threes_lock(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t base[384], sig[384];
    fill_bg_pattern(base, 0, 0);
    struct iive_temporal_result last = {0};

    for (int f = 0; f < 18; f++) {
        int pose = f / 3;
        memcpy(sig, base, sizeof(sig));
        int bar_x = 5 + (pose % 6) * 2;
        for (int y = 3; y < 10; y++) {
            set_px(sig, bar_x, y, 25);
            set_px(sig, bar_x + 1, y, 25);
        }
        last = iive_temporal_analyze(&st, sig, 3, 1.0 / 24.0, 3);
    }
    assert(last.cadence == IIVE_CADENCE_THREES);
    assert(last.cadence_confidence >= 0.65f);
    printf("  [PASS] 6. Anime on Threes lock (cadence=%s conf=%.2f drba_scale=%.2f)\n",
           iive_cadence_name(last.cadence), last.cadence_confidence, last.drba_scale);
}

/* 7. Hard cut resets temporal state and sets skip_interpolation + drba_scale=0. */
static void test_hard_cut_reset(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t a[384], b[384];
    for (int y = 0; y < 16; y++) {
        for (int x = 0; x < 24; x++) {
            set_px(a, x, y, (uint8_t)(x < 12 ? 30 : 210));
            set_px(b, x, y, (uint8_t)(y < 8 ? 225 : 20));
        }
    }
    iive_temporal_analyze(&st, a, 3, 1.0 / 24.0, 3);
    struct iive_temporal_result rc = iive_temporal_analyze(&st, b, 3, 1.0 / 24.0, 3);
    assert(rc.scene_event == IIVE_SCENE_HARD_CUT);
    assert(rc.skip_interpolation);
    assert(!rc.is_duplicate);
    assert(rc.drba_scale == 0.0f);
    assert(st.scene_cuts == 1);
    assert(st.hist_frames == 0);
    printf("  [PASS] 7. Hard cut detection & full temporal reset (hist=%.3f zncc=%.3f)\n",
           rc.hist_dist, rc.zncc);
}

/* 8. Flash vs Fade distinction: flash skips interpolation; fade never deduplicates & scales DRBA=0.45. */
static void test_flash_and_fade_events(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t base[384], flashed[384], faded[384];
    fill_bg_pattern(base, 0, 0);
    iive_temporal_analyze(&st, base, 3, 1.0 / 24.0, 3);

    /* Sudden +45 luma exposure flash preserving structure (high ZNCC). */
    for (int i = 0; i < 384; i++) flashed[i] = clamp_u8((int)base[i] + 45);
    struct iive_temporal_result rf = iive_temporal_analyze(&st, flashed, 3, 1.0 / 24.0, 3);
    assert(rf.scene_event == IIVE_SCENE_FLASH);
    assert(rf.skip_interpolation);
    assert(rf.drba_scale == 0.0f);
    assert(st.flash_events == 1);

    /* Reset and verify smooth fade-out (-6 luma per frame over 4 frames). */
    iive_temporal_reset_all(&st);
    iive_temporal_analyze(&st, base, 3, 1.0 / 24.0, 3);
    bool saw_fade = false;
    for (int step = 1; step <= 4; step++) {
        for (int i = 0; i < 384; i++) faded[i] = clamp_u8((int)base[i] - step * 6);
        struct iive_temporal_result r = iive_temporal_analyze(&st, faded, 3, 1.0 / 24.0, 3);
        assert(!r.is_duplicate);
        assert(r.scene_event != IIVE_SCENE_HARD_CUT);
        if (r.scene_event == IIVE_SCENE_FADE) {
            saw_fade = true;
            assert(fabsf(r.drba_scale - 0.45f) < 1e-3f);
        }
    }
    assert(saw_fade);
    printf("  [PASS] 8. Flash skip & Fade protection (flashes=%llu, fade_frames=%llu)\n",
           (unsigned long long)1, (unsigned long long)st.fade_frames);
}

/* 9. Localized lip-flap / eye-blink micro-motion protected even on mildly noisy anime. */
static void test_micro_motion_lip_flap_protection(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t base[384], frame[384];
    fill_bg_pattern(base, 0, 0);
    uint32_t rng = 0x9E3779B9u;

    /* Warm up mild online noise floor (~0.7-1.0) with isotropic +/-1 grain. */
    for (int f = 0; f < 10; f++) {
        memcpy(frame, base, sizeof(frame));
        for (int i = 0; i < 384; i++) {
            int jitter = (int)(xorshift32(&rng) % 3u) - 1;
            frame[i] = clamp_u8((int)frame[i] + jitter);
        }
        iive_temporal_analyze(&st, frame, 3, 1.0 / 24.0, 3);
    }
    assert(st.noise_floor > 0.2f);

    /* Hold the background clean (copied from prev_sig) and apply a subtle 2x2
     * connected lip-flap (+6 luma, below noisy px_thresh=8) inside a single core block. */
    memcpy(frame, st.prev_sig, sizeof(frame));
    for (int y = 5; y <= 6; y++) {
        for (int x = 9; x <= 10; x++) {
            set_px(frame, x, y, clamp_u8((int)iive_sig_at(st.prev_sig, x, y) + 6));
        }
    }
    struct iive_temporal_result r = iive_temporal_analyze(&st, frame, 3, 1.0 / 24.0, 3);
    assert(r.micro_local_motion);
    assert(!r.is_duplicate);
    printf("  [PASS] 9. Localized lip-flap/eye-blink micro-motion protection (nf=%.2f)\n",
           st.noise_floor);
}

/* 10. Cadence-aware decimation: confident ONES protects subtle motion; exact static still dedups. */
static void test_cadence_aware_decimation(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t base[384], sig[384];
    fill_bg_pattern(base, 0, 0);

    /* Establish confident ONES cadence (24fps sakuga). */
    for (int f = 0; f < 8; f++) {
        memcpy(sig, base, sizeof(sig));
        int bar_x = 4 + (f % 6) * 2;
        for (int y = 2; y < 10; y++) {
            set_px(sig, bar_x, y, 25);
            set_px(sig, bar_x + 1, y, 25);
        }
        iive_temporal_analyze(&st, sig, 3, 1.0 / 24.0, 3);
    }
    assert(st.cadence == IIVE_CADENCE_ONES);
    assert(st.cadence_confidence >= 0.70f);

    /* Subtle 1-level global cel shift (core_trimmed ~0.72, below base 0.85 but above 0.85*0.70=0.595)
     * should be preserved during confident ONES, while an exact duplicate still deduplicates. */
    memcpy(sig, st.prev_sig, sizeof(sig));
    for (int y = 0; y < 12; y++) {
        for (int x = 0; x < 24; x++) {
            int d = ((x + y) % 4 == 0) ? 0 : (((x + y) & 1) ? 1 : -1);
            set_px(sig, x, y, clamp_u8((int)iive_sig_at(st.prev_sig, x, y) + d));
        }
    }
    struct iive_temporal_result r_subtle = iive_temporal_analyze(&st, sig, 3, 1.0 / 24.0, 3);
    assert(!r_subtle.is_duplicate);

    memcpy(sig, st.prev_sig, sizeof(sig));
    struct iive_temporal_result r_exact = iive_temporal_analyze(&st, sig, 3, 1.0 / 24.0, 3);
    assert(r_exact.is_duplicate);
    printf("  [PASS] 10. Cadence-aware ONES sakuga protection & exact-hold dedup (trimmed=%.2f)\n",
           r_subtle.core_trimmed_mad);
}

/* 11. Gap-length-aware anime_ghost_hold on 3s pose-snap + post-decimation DRBA taper. */
static void test_gap_aware_anime_ghost_hold(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t base[384], snap[384];
    fill_bg_pattern(base, 0, 0);

    /* Frame 0 + 2 exact duplicates -> prev_dropped_streak == 2 (3s hold, ~125ms gap). */
    iive_temporal_analyze(&st, base, 3, 1.0 / 24.0, 3);
    struct iive_temporal_result d1 = iive_temporal_analyze(&st, base, 3, 1.0 / 24.0, 3);
    struct iive_temporal_result d2 = iive_temporal_analyze(&st, base, 3, 2.0 / 24.0, 3);
    assert(d1.is_duplicate && d2.is_duplicate);

    /* Construct a large anime pose-snap across the core (core_trimmed ~24, zncc ~0.50-0.65,
     * NOT a hard cut because global histogram stays similar) to verify gap-aware 3s ghost_hold. */
    memcpy(snap, base, sizeof(snap));
    for (int y = 0; y < 12; y++) {
        for (int x = 0; x < 24; x++) {
            int shifted = (int)iive_sig_at(base, (x + 5) % 24, (y + 3) % 12);
            int cur = (int)iive_sig_at(base, x, y);
            int v = (cur + shifted * 2) / 3;
            set_px(snap, x, y, clamp_u8(v));
        }
    }
    struct iive_temporal_result r_snap = iive_temporal_analyze(&st, snap, 3, 3.0 / 24.0, 3);
    assert(r_snap.scene_event == IIVE_SCENE_NORMAL);
    assert(!r_snap.is_duplicate);
    assert(r_snap.prev_dropped_streak == 2);
    assert(r_snap.anime_ghost_hold);
    assert(r_snap.drba_scale == 0.0f);
    assert(st.ghost_holds == 1);
    printf("  [PASS] 11. Gap-aware 3s anime_ghost_hold (trimmed=%.1f zncc=%.2f ghost_holds=%llu)\n",
           r_snap.core_trimmed_mad, r_snap.zncc, (unsigned long long)st.ghost_holds);
}

/* 12. Grainy 480p DVD/WebRip static warmup: noise_floor must converge without deadlocking
 * on initial core_coherent_local spikes and deduplicate static frames cleanly. */
static void test_heavy_480p_dvd_grain_convergence(void) {
    struct iive_temporal_state st;
    iive_temporal_reset_all(&st);

    uint8_t base[384], noisy[384];
    fill_bg_pattern(base, 0, 0);
    uint32_t rng = 0xCAFEBABEu;
    int dups = 0;

    for (int f = 0; f < 24; f++) {
        memcpy(noisy, base, sizeof(noisy));
        /* +/-2..3 DVD mosquito grain (can hit ad>=7 on adjacent pixels before warmup). */
        for (int i = 0; i < 384; i++) {
            int jitter = (int)(xorshift32(&rng) % 5u) - 2;
            noisy[i] = clamp_u8((int)noisy[i] + jitter);
        }
        struct iive_temporal_result r = iive_temporal_analyze(&st, noisy, 3, 1.0 / 24.0, 3);
        if (f >= 6 && r.is_duplicate) dups++;
    }
    assert(st.noise_floor >= 0.8f);
    assert(dups >= 6);
    printf("  [PASS] 12. 480p DVD grain noise_floor convergence & dedup (nf=%.2f, dups=%d/18)\n",
           st.noise_floor, dups);
}

int main(void) {
    printf("=== Luma Player Temporal Cadence & Scene Regression Suite ===\n");
    test_duplicate_vs_cel_line_art();
    test_noisy_static_deduplication();
    test_gmc_pan_with_held_character();
    test_regional_frequency_split();
    test_cadence_twos_lock();
    test_cadence_threes_lock();
    test_hard_cut_reset();
    test_flash_and_fade_events();
    test_micro_motion_lip_flap_protection();
    test_cadence_aware_decimation();
    test_gap_aware_anime_ghost_hold();
    test_heavy_480p_dvd_grain_convergence();
    printf("=== All 12 temporal regression tests PASSED ===\n");
    return 0;
}
