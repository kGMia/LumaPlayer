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

//!DESC LumaPlayer Anime Line-Art 2x (Pass 1: Edge Thinning + Anti-Ringing)
//!HOOK LUMA
//!BIND HOOKED
//!COMPONENTS 1

// Pass 1 (1x native pixel grid): Lightweight 2D anime line reconstruction & adaptive deblur.
// Runs directly on vo_gpu's 16-bit float LUMA plane so it preserves full SDR & HDR10/HLG dynamic range,
// including 1:1 / windowed 720p playback where Pass 2 upscaling may not be needed.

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

    // Sobel gradient magnitude to isolate anime line art while leaving flat cel shading clean.
    float gx = (ne + 2.0 * e + se) - (nw + 2.0 * w + sw);
    float gy = (sw + 2.0 * s + se) - (nw + 2.0 * n + ne);
    float grad = sqrt(gx * gx + gy * gy);

    // Local 3x3 bounds & noise-aware coherence for strict anti-ringing without grain amplification.
    float lmin = min(c, min(min(min(n, s), min(w, e)), min(min(nw, ne), min(sw, se))));
    float lmax = max(c, max(max(max(n, s), max(w, e)), max(max(nw, ne), max(sw, se))));
    float localRange = lmax - lmin;
    // Normalized Sobel coherence distinguishes true 2D ink strokes from isolated film grain.
    float coherence = (grad * 0.25) / (localRange + 0.015);
    float gateLo = mix(0.32, 0.24, clamp(line_strength, 0.0, 1.0));
    float noiseGate = smoothstep(gateLo, gateLo + 0.34, coherence);
    // Converge sharpening on already razor-sharp native BD edges to prevent white halos.
    float sharpGuard = 1.0 - 0.45 * smoothstep(0.45, 0.85, localRange);

    // Adaptive unsharp mask + subtle dark-line thinning along coherent cel edges only.
    float avg = (n + s + w + e) * 0.25;
    float detail = c - avg;
    float edgeMask = smoothstep(0.03, 0.15, grad) * noiseGate;
    float thinStrength = ((c < avg) ? 0.42 : 0.22) * line_strength;
    float baseGain = 0.34 * line_strength * smoothstep(0.02, 0.09, grad) * noiseGate;
    float enhanced = c + detail * (baseGain + thinStrength * edgeMask) * sharpGuard;

    // Clamp tightly within local neighborhood to prevent haloing or HDR overshoot.
    enhanced = clamp(enhanced, lmin, lmax);
    return vec4(enhanced, 0.0, 0.0, 1.0);
}

//!DESC LumaPlayer Anime Line-Art 2x (Pass 2: 2x Anti-Ringing Upscale)
//!HOOK LUMA
//!BIND HOOKED
//!WIDTH LUMA.w 2 *
//!HEIGHT LUMA.h 2 *
//!WHEN OUTPUT.w LUMA.w / 1.005 > OUTPUT.h LUMA.h / 1.005 > + split_ratio 0.001 > +

// Pass 2 (2x output grid): 4x4 Catmull-Rom bicubic upscale with strict 2x2 anti-ringing
// so LUMA genuinely doubles to 2x resolution without ringing or softening line art.
// When split_ratio > 0, the left side displays the untouched original LUMA for live A/B wipe comparison.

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

    // Strict 2x2 local anti-ringing clamp so cel edges stay crisp without overshoot.
    float c00 = texture(HOOKED_raw, baseUV).x;
    float c10 = texture(HOOKED_raw, baseUV + vec2(HOOKED_pt.x, 0.0)).x;
    float c01 = texture(HOOKED_raw, baseUV + vec2(0.0, HOOKED_pt.y)).x;
    float c11 = texture(HOOKED_raw, baseUV + HOOKED_pt).x;
    float arMin = min(min(c00, c10), min(c01, c11));
    float arMax = max(max(c00, c10), max(c01, c11));

    float outLuma = clamp(sum, arMin, arMax);
    return vec4(outLuma, 0.0, 0.0, 1.0);
}
