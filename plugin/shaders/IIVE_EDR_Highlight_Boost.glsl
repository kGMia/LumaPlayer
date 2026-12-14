//!DESC IIVE EDR Highlight Boost (203-nit Anchor + Subtitle Guard + Split Compare)
//!HOOK LINEAR
//!BIND HOOKED
//!PARAM split_ratio
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.0
//!PARAM edr_headroom
//!TYPE float
//!MINIMUM 1.0
//!MAXIMUM 3.2
1.0
//!PARAM edr_strength
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.5
1.0
//!PARAM edr_knee
//!TYPE float
//!MINIMUM 0.45
//!MAXIMUM 0.90
0.72

// Runs in linear light (1.0 == 203 nits SDR reference white) before mpv subtitle/OSD compositing.
// Pixels with max(R,G,B) <= edr_knee pass through bit-exact (gain = 1.0) to anchor midtones & skin tones.

float luma709(vec3 c) {
    return dot(max(c, vec3(0.0)), vec3(0.2126, 0.7152, 0.0722));
}

vec4 hook() {
    vec4 src = HOOKED_texOff(0);
    if (split_ratio > 0.001 && HOOKED_pos.x < split_ratio) {
        return src;
    }
    if (edr_headroom <= 1.02 || edr_strength <= 0.001) {
        return src;
    }

    vec3 rgb = max(src.rgb, vec3(0.0));
    float maxC = max(rgb.r, max(rgb.g, rgb.b));
    if (maxC <= edr_knee) {
        return src;
    }

    float minC = min(rgb.r, min(rgb.g, rgb.b));
    float Y = luma709(rgb);
    float sat = (maxC - minC) / max(maxC, 1e-4);

    // Drive combines luminance and peak channel so saturated highlights (neon, fire, speculars)
    // expand cleanly while preserving CIE xy chromaticity via uniform scalar gain.
    float drive = mix(Y, maxC, 0.35);
    float t = clamp((drive - edr_knee) / max(1.0 - edr_knee, 0.05), 0.0, 1.0);
    float s = t * t * (3.0 - 2.0 * t);
    if (s <= 1e-5) {
        return src;
    }

    float effectiveHeadroom = 1.0 + (edr_headroom - 1.0) * min(edr_strength, 1.0);
    float curvePush = max(edr_strength, 1.0);
    float sPush = 1.0 - pow(1.0 - s, curvePush);

    float atten = 1.0;

    // 1. Wide-area APL glare roll-off: prevent full-screen white flashes/backgrounds from becoming blinding.
    if (sat < 0.14 && Y > 0.76) {
        float y0 = luma709(HOOKED_texOff(vec2( 12.0,  12.0)).rgb);
        float y1 = luma709(HOOKED_texOff(vec2(-12.0,  12.0)).rgb);
        float y2 = luma709(HOOKED_texOff(vec2( 12.0, -12.0)).rgb);
        float y3 = luma709(HOOKED_texOff(vec2(-12.0, -12.0)).rgb);
        float avgY = 0.25 * (y0 + y1 + y2 + y3);
        float glare = smoothstep(0.80, 0.94, avgY) * (1.0 - smoothstep(0.05, 0.14, sat));
        atten *= mix(1.0, 0.25, glare);
    }

    // 2. Burned-in hardsub isolation: keep bright achromatic text with dark outline in lower band at 203 nits.
    if (HOOKED_pos.y > 0.76 && sat < 0.14 && Y > 0.58) {
        float yL = luma709(HOOKED_texOff(vec2(-2.0,  0.0)).rgb);
        float yR = luma709(HOOKED_texOff(vec2( 2.0,  0.0)).rgb);
        float yU = luma709(HOOKED_texOff(vec2( 0.0, -2.0)).rgb);
        float yD = luma709(HOOKED_texOff(vec2( 0.0,  2.0)).rgb);
        float minNbY = min(min(yL, yR), min(yU, yD));
        float subGuard = (1.0 - smoothstep(0.06, 0.14, sat))
                       * smoothstep(0.58, 0.72, Y)
                       * (1.0 - smoothstep(0.08, 0.22, minNbY))
                       * smoothstep(0.76, 0.80, HOOKED_pos.y);
        atten *= (1.0 - subGuard);
    }

    float rawGain = 1.0 + (effectiveHeadroom - 1.0) * sPush * atten;

    // 3. Soft rational shoulder above 90% headroom so no channel hard-clips past display peak.
    float peakOut = maxC * rawGain;
    float kneeOut = edr_headroom * 0.90;
    if (peakOut > kneeOut) {
        float margin = max(edr_headroom - kneeOut, 0.05);
        float over = peakOut - kneeOut;
        float compressed = kneeOut + margin * (over / (over + margin));
        rawGain = compressed / max(maxC, 1e-4);
    }

    return vec4(rgb * rawGain, src.a);
}
