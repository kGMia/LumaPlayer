// SPDX-License-Identifier: GPL-3.0-or-later
//!PARAM split_ratio
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.0

//!DESC LumaPlayer Vintage Anime Color Restoration (Black-Level + Skin-Safe Vibrance)
//!HOOK MAIN
//!BIND HOOKED

// Lightweight, 16-bit float safe SDR color restoration tailored for vintage / low-res anime:
// 1. Gentle shadow toe & micro S-curve to remove elevated analog/DVD black haze without crushing detail.
// 2. Skin-tone protected adaptive vibrance to revive faded cel colors while keeping skin natural.
// 3. Soft gamut clamp + live split_ratio A/B comparison support.

vec4 hook() {
    vec4 src = HOOKED_tex(HOOKED_pos);
    if (split_ratio > 0.001 && HOOKED_pos.x < split_ratio) {
        return src;
    }

    vec3 rgb = max(src.rgb, vec3(0.0));
    float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));

    // 1. Subtle shadow haze removal + gentle filmic S-curve (preserves highlights and near-black detail)
    float lumaClamped = clamp(luma, 0.0, 1.0);
    // Smoothly deepen elevated dark gray haze (0.02..0.16) while leaving pure black (0.0) anchored
    float toeLift = smoothstep(0.0, 0.22, lumaClamped) * (1.0 - smoothstep(0.06, 0.35, lumaClamped));
    float sCurve = (lumaClamped - 0.5) * (1.0 - abs(lumaClamped - 0.5) * 2.0);
    float targetLuma = clamp(lumaClamped - toeLift * 0.026 + sCurve * 0.045, 0.0, 1.0);
    float lumaGain = (luma > 1e-4) ? (targetLuma / luma) : 1.0;
    vec3 toned = rgb * mix(1.0, lumaGain, 0.85);

    // 2. Skin-tone protected adaptive vibrance
    float maxC = max(toned.r, max(toned.g, toned.b));
    float minC = min(toned.r, min(toned.g, toned.b));
    float delta = maxC - minC;
    float sat = (maxC > 1e-4) ? (delta / maxC) : 0.0;

    // Detect warm peach/orange skin hue region (roughly 10..48 degrees in HSV)
    float hueDeg = 0.0;
    if (delta > 1e-4) {
        if (maxC == toned.r) {
            hueDeg = mod((toned.g - toned.b) / delta, 6.0) * 60.0;
        } else if (maxC == toned.g) {
            hueDeg = ((toned.b - toned.r) / delta + 2.0) * 60.0;
        } else {
            hueDeg = ((toned.r - toned.g) / delta + 4.0) * 60.0;
        }
        if (hueDeg < 0.0) hueDeg += 360.0;
    }

    float skinHueMask = smoothstep(8.0, 20.0, hueDeg) * (1.0 - smoothstep(38.0, 54.0, hueDeg));
    float skinLumaMask = smoothstep(0.18, 0.32, targetLuma) * (1.0 - smoothstep(0.84, 0.96, targetLuma));
    float skinSatMask = smoothstep(0.06, 0.14, sat) * (1.0 - smoothstep(0.55, 0.72, sat));
    float skinProtect = skinHueMask * skinLumaMask * skinSatMask;

    // Boost muted/mid-saturation cel colors; attenuate strongly on already-saturated colors,
    // near-black ink lines, bright specular highlights, and human skin tones.
    float midLumaMask = smoothstep(0.04, 0.16, targetLuma) * (1.0 - smoothstep(0.88, 0.99, targetLuma));
    float satRollOff = (1.0 - sat) * (1.0 - sat * 0.45);
    float vibranceBoost = 0.18 * satRollOff * midLumaMask * (1.0 - 0.75 * skinProtect);

    float tonedLuma = dot(toned, vec3(0.2126, 0.7152, 0.0722));
    vec3 vibrant = mix(vec3(tonedLuma), toned, 1.0 + vibranceBoost);

    // 3. Soft gamut clamp to prevent channel clipping or chroma banding
    vec3 outRGB = clamp(vibrant, vec3(0.0), vec3(1.0));
    return vec4(outRGB, src.a);
}
