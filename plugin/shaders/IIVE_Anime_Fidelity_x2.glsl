// SPDX-License-Identifier: GPL-3.0-or-later
//!PARAM split_ratio
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.0

//!PARAM line_strength
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.5
1.0

//!DESC LumaPlayer Anime Fidelity 2x (Pass 1: Structure-Tensor Edge Anti-Aliasing)
//!HOOK LUMA
//!BIND HOOKED
//!COMPONENTS 1

// Pass 1 (1x native grid): Edge-preserving tangent smoothing via 3x3 Scharr structure tensor.
// Suppresses stair-stepping along diagonal anime strokes while leaving film grain, flat cel
// gradients, and original line thickness untouched (zero artificial thickening or haloing).
// Runs in mpv's 16-bit float LUMA pipeline for full SDR and HDR10/HLG fidelity, including
// 1:1 / windowed 720p playback where Pass 2 upscaling may not be needed.

vec4 hook() {
    float c  = HOOKED_texOff(vec2( 0.0,  0.0)).x;
    if (split_ratio > 0.001 && HOOKED_pos.x < split_ratio) {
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

    // 3x3 Scharr gradients for rotationally accurate edge orientation
    float gx = (3.0 * ne + 10.0 * e + 3.0 * se) - (3.0 * nw + 10.0 * w + 3.0 * sw);
    float gy = (3.0 * sw + 10.0 * s + 3.0 * se) - (3.0 * nw + 10.0 * n + 3.0 * ne);
    float g2 = gx * gx + gy * gy;
    float grad = sqrt(g2) * (1.0 / 16.0);

    // Local tangent direction perpendicular to gradient
    vec2 tangent = (g2 > 1e-6) ? normalize(vec2(-gy, gx)) : vec2(1.0, 0.0);

    // Sample along the edge tangent to reduce jaggies without blurring across the stroke
    float tPos = HOOKED_tex(HOOKED_pos + tangent * HOOKED_pt * 0.65).x;
    float tNeg = HOOKED_tex(HOOKED_pos - tangent * HOOKED_pt * 0.65).x;
    float tangentAvg = 0.5 * (tPos + tNeg);

    // Noise-aware coherence gate: coherent edges have high directional gradient relative to
    // local 3x3 range, whereas isolated film grain has high local range with weak coherence.
    float lmin = min(c, min(min(min(n, s), min(w, e)), min(min(nw, ne), min(sw, se))));
    float lmax = max(c, max(max(max(n, s), max(w, e)), max(max(nw, ne), max(sw, se))));
    float localRange = lmax - lmin;
    float coherence = grad / (localRange + 0.015);
    float gateLo = mix(0.36, 0.28, clamp(line_strength, 0.0, 1.0));
    float noiseGate = smoothstep(gateLo, gateLo + 0.34, coherence);

    // Engage gently only on coherent strokes; preserve subtle detail & film grain
    float edgeWeight = smoothstep(0.04, 0.18, grad) * noiseGate * (0.22 * line_strength);
    float aa = mix(c, tangentAvg, clamp(edgeWeight, 0.0, 0.35));

    // Subtle micro-contrast recovery with over-sharpen guard on already-crisp native BD lines
    float sharpGuard = 1.0 - 0.45 * smoothstep(0.45, 0.85, localRange);
    float avg4 = 0.25 * (n + s + w + e);
    float crisp = aa + (aa - avg4) * (0.14 * line_strength * smoothstep(0.035, 0.16, grad) * noiseGate * sharpGuard);

    return vec4(clamp(crisp, lmin, lmax), 0.0, 0.0, 1.0);
}

//!DESC LumaPlayer Anime Fidelity 2x (Pass 2: Directional Anti-Ringing 2x Upscale)
//!HOOK LUMA
//!BIND HOOKED
//!WIDTH LUMA.w 2 *
//!HEIGHT LUMA.h 2 *
//!WHEN OUTPUT.w LUMA.w / 1.005 > OUTPUT.h LUMA.h / 1.005 > + split_ratio 0.001 > +

// Pass 2 (2x output grid): 4x4 Catmull-Rom bicubic upscale with strict 2x2 anti-ringing
// and live A/B split-screen comparison support.

vec4 catmullRomWeights(float x) {
    float x2 = x * x;
    float x3 = x2 * x;
    return vec4(
        -0.5 * x3 +       x2 - 0.5 * x,
         1.5 * x3 - 2.5 * x2 + 1.0,
        -1.5 * x3 + 2.0 * x2 + 0.5 * x,
         0.5 * x3 - 0.5 * x2
    );
}

vec4 hook() {
    if (split_ratio > 0.001 && HOOKED_pos.x < split_ratio) {
        return vec4(HOOKED_tex(HOOKED_pos).x, 0.0, 0.0, 1.0);
    }

    vec2 coord = HOOKED_pos * HOOKED_size - 0.5;
    vec2 baseIdx = floor(coord);
    vec2 f = coord - baseIdx;
    vec2 baseUV = (baseIdx + 0.5) * HOOKED_pt;

    vec4 wx = catmullRomWeights(f.x);
    vec4 wy = catmullRomWeights(f.y);

    float sum = 0.0;
    for (int j = -1; j <= 2; j++) {
        float rowSum = 0.0;
        for (int i = -1; i <= 2; i++) {
            float s = texture(HOOKED_raw, baseUV + vec2(float(i), float(j)) * HOOKED_pt).x;
            rowSum += s * wx[i + 1];
        }
        sum += rowSum * wy[j + 1];
    }

    float c00 = texture(HOOKED_raw, baseUV).x;
    float c10 = texture(HOOKED_raw, baseUV + vec2(HOOKED_pt.x, 0.0)).x;
    float c01 = texture(HOOKED_raw, baseUV + vec2(0.0, HOOKED_pt.y)).x;
    float c11 = texture(HOOKED_raw, baseUV + HOOKED_pt).x;
    float arMin = min(min(c00, c10), min(c01, c11));
    float arMax = max(max(c00, c10), max(c01, c11));

    return vec4(clamp(sum, arMin, arMax), 0.0, 0.0, 1.0);
}
