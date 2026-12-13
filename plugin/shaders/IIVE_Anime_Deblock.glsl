// SPDX-License-Identifier: GPL-3.0-or-later
//!PARAM split_ratio
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.0

//!PARAM deblock_strength
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.5
1.0

//!DESC LumaPlayer Anime Compression Deblock + Deringing
//!HOOK LUMA
//!BIND HOOKED
//!COMPONENTS 1

// Lightweight, 16-bit float safe anime pre-restoration filter targeting DVD / low-bitrate Web-DL:
// 1. 8x8 DCT block-boundary aware deblocking (smooths flat-region block seams while preserving ink lines).
// 2. Structure-guided bilateral deringing / mosquito-noise suppression around high-contrast anime strokes.
// Runs before IIVE_Anime_LineArt_x2 so line reconstruction never amplifies compression artifacts.

vec4 hook() {
    float c = HOOKED_texOff(vec2(0.0, 0.0)).x;
    if (deblock_strength <= 0.001 || (split_ratio > 0.001 && HOOKED_pos.x < split_ratio)) {
        return vec4(c, 0.0, 0.0, 1.0);
    }

    float n  = HOOKED_texOff(vec2( 0.0, -1.0)).x;
    float s  = HOOKED_texOff(vec2( 0.0,  1.0)).x;
    float w  = HOOKED_texOff(vec2(-1.0,  0.0)).x;
    float e  = HOOKED_texOff(vec2( 1.0,  0.0)).x;
    float nw = HOOKED_texOff(vec2(-1.0, -1.0)).x;
    float ne = HOOKED_texOff(vec2( 1.0, -1.0)).x;
    float sw = HOOKED_texOff(vec2(-1.0,  1.0)).x;
    float se = HOOKED_texOff(vec2( 1.0,  1.0)).x;

    // 1. Protect genuine 2D anime ink strokes via Sobel directional coherence.
    float gx = (ne + 2.0 * e + se) - (nw + 2.0 * w + sw);
    float gy = (sw + 2.0 * s + se) - (nw + 2.0 * n + ne);
    float grad = sqrt(gx * gx + gy * gy) * 0.25;

    float lmin = min(c, min(min(min(n, s), min(w, e)), min(min(nw, ne), min(sw, se))));
    float lmax = max(c, max(max(max(n, s), max(w, e)), max(max(nw, ne), max(sw, se))));
    float localRange = lmax - lmin;
    float coherence = grad / (localRange + 0.015);
    float lineProtect = smoothstep(0.32, 0.65, coherence) * smoothstep(0.05, 0.16, grad);

    // 2. 8x8 block-boundary aware deblocking on flat / gradient cel regions.
    vec2 pix = floor(HOOKED_pos * HOOKED_size);
    float bx = mod(pix.x, 8.0);
    float by = mod(pix.y, 8.0);
    float deblocked = c;
    float str = clamp(deblock_strength, 0.0, 1.5);
    float seamMaxStep = 0.075 * clamp(str, 0.6, 1.35);

    if (bx < 0.5 || bx > 6.5) {
        float dirX = (bx < 0.5) ? -1.0 : 1.0;
        float across = HOOKED_texOff(vec2(dirX, 0.0)).x;
        float inside = HOOKED_texOff(vec2(-dirX, 0.0)).x;
        float across2 = HOOKED_texOff(vec2(dirX * 2.0, 0.0)).x;
        float dCross = abs(c - across);
        float dInA = abs(c - inside);
        float dInB = abs(across - across2);
        float maxInner = max(dInA, dInB);
        if (dCross < seamMaxStep && dCross > maxInner * 1.35 + 0.004) {
            float seamW = smoothstep(maxInner * 1.35 + 0.004, maxInner * 2.2 + 0.016, dCross)
                        * (1.0 - smoothstep(seamMaxStep * 0.65, seamMaxStep, dCross))
                        * (1.0 - lineProtect)
                        * min(0.50, 0.34 * str);
            deblocked = mix(deblocked, 0.5 * (c + across), seamW);
        }
    }

    if (by < 0.5 || by > 6.5) {
        float dirY = (by < 0.5) ? -1.0 : 1.0;
        float across = HOOKED_texOff(vec2(0.0, dirY)).x;
        float inside = HOOKED_texOff(vec2(0.0, -dirY)).x;
        float across2 = HOOKED_texOff(vec2(0.0, dirY * 2.0)).x;
        float dCross = abs(deblocked - across);
        float dInA = abs(deblocked - inside);
        float dInB = abs(across - across2);
        float maxInner = max(dInA, dInB);
        if (dCross < seamMaxStep && dCross > maxInner * 1.35 + 0.004) {
            float seamW = smoothstep(maxInner * 1.35 + 0.004, maxInner * 2.2 + 0.016, dCross)
                        * (1.0 - smoothstep(seamMaxStep * 0.65, seamMaxStep, dCross))
                        * (1.0 - lineProtect)
                        * min(0.50, 0.34 * str);
            deblocked = mix(deblocked, 0.5 * (deblocked + across), seamW);
        }
    }

    // 3. Fast 3x3 edge-preserving bilateral deringing / mosquito-noise cleanup.
    float sigma = 0.030 * clamp(str, 0.5, 1.4);
    float invTwoSigma2 = 0.5 / max(1e-5, sigma * sigma);
    float wSum = 1.0;
    float vSum = deblocked;

    float dN  = n  - deblocked; float wN  = exp(-(dN  * dN ) * invTwoSigma2) * 0.75;
    float dS  = s  - deblocked; float wS  = exp(-(dS  * dS ) * invTwoSigma2) * 0.75;
    float dW  = w  - deblocked; float wW  = exp(-(dW  * dW ) * invTwoSigma2) * 0.75;
    float dE  = e  - deblocked; float wE  = exp(-(dE  * dE ) * invTwoSigma2) * 0.75;
    float dNW = nw - deblocked; float wNW = exp(-(dNW * dNW) * invTwoSigma2) * 0.45;
    float dNE = ne - deblocked; float wNE = exp(-(dNE * dNE) * invTwoSigma2) * 0.45;
    float dSW = sw - deblocked; float wSW = exp(-(dSW * dSW) * invTwoSigma2) * 0.45;
    float dSE = se - deblocked; float wSE = exp(-(dSE * dSE) * invTwoSigma2) * 0.45;

    vSum += n * wN + s * wS + w * wW + e * wE + nw * wNW + ne * wNE + sw * wSW + se * wSE;
    wSum += wN + wS + wW + wE + wNW + wNE + wSW + wSE;
    float bilateral = vSum / wSum;

    // Apply bilateral cleanup strongly on mosquito noise / flat cel compression,
    // while keeping coherent ink strokes untouched.
    float deringMix = clamp(0.42 * str, 0.0, 0.62) * (1.0 - 0.85 * lineProtect);
    float outLuma = mix(deblocked, bilateral, deringMix);

    return vec4(clamp(outLuma, lmin, lmax), 0.0, 0.0, 1.0);
}
