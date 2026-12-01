//!DESC LumaPlayer Anime Line-Art 2x (HDR/SDR 16-bit Float Luma Edge Thinning + Anti-Ringing)
//!HOOK LUMA
//!BIND HOOKED
//!WHEN OUTPUT.w LUMA.w / 1.15 > OUTPUT.h LUMA.h / 1.15 > *

// Lightweight real-time 2D anime line reconstruction & adaptive deblur shader.
// Runs directly on vo_gpu's 16-bit float LUMA plane so it preserves full SDR & HDR10/HLG dynamic range.

vec4 hook() {
    vec2 pt = HOOKED_pt;
    float c  = HOOKED_texOff(vec2( 0.0,  0.0)).x;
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

    // Local 3x3 bounds for strict anti-ringing clamp.
    float lmin = min(c, min(min(min(n, s), min(w, e)), min(min(nw, ne), min(sw, se))));
    float lmax = max(c, max(max(max(n, s), max(w, e)), max(max(nw, ne), max(sw, se))));

    // Adaptive unsharp mask + subtle dark-line thinning along strong cel edges.
    float avg = (n + s + w + e) * 0.25;
    float detail = c - avg;
    float edgeMask = smoothstep(0.025, 0.14, grad);
    float thinStrength = (c < avg) ? 0.42 : 0.24;
    float enhanced = c + detail * (0.38 + thinStrength * edgeMask);

    // Clamp tightly within local neighborhood to prevent haloing or HDR overshoot.
    enhanced = clamp(enhanced, lmin, lmax);
    return vec4(enhanced, 0.0, 0.0, 1.0);
}
