//!DESC IIVE EDR Specular Highlight Boost (Reference-White Anchor + Local Specular Mask + Split Compare)
//!HOOK OUTPUT
//!BIND HOOKED
//!PARAM split_ratio
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.0
//!PARAM edr_mode
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
1.0
//!PARAM edr_base_nits
//!TYPE float
//!MINIMUM 80.0
//!MAXIMUM 250.0
203.0
//!PARAM edr_headroom
//!TYPE float
//!MINIMUM 1.0
//!MAXIMUM 5.0
1.0
//!PARAM edr_strength
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.5
1.0
//!PARAM edr_knee
//!TYPE float
//!MINIMUM 0.55
//!MAXIMUM 0.90
0.72

// Runs at OUTPUT (always executed regardless of scaling, before OSD/subtitles).
// edr_mode == 1.0: gpu-next PQ output (decodes PQ -> recovers SDR linear via /203 -> re-anchors SDR 1.0 to edr_base_nits
//                  so macOS XDR midtones/skin stay 1:1 with native SDR brightness, then expands local specular highlights).
// edr_mode == 0.0: OpenGL extended-linear Display P3 output (1.0 is already desktop SDR white).

const float PQ_M1 = 0.1593017578125;
const float PQ_M2 = 78.84375;
const float PQ_C1 = 0.8359375;
const float PQ_C2 = 18.8515625;
const float PQ_C3 = 18.6875;

vec3 pqToLinearNits(vec3 pq) {
    vec3 p = pow(clamp(pq, vec3(0.0), vec3(1.0)), vec3(1.0 / PQ_M2));
    vec3 num = max(p - PQ_C1, vec3(0.0));
    vec3 den = max(PQ_C2 - PQ_C3 * p, vec3(1e-6));
    return 10000.0 * pow(num / den, vec3(1.0 / PQ_M1));
}

vec3 linearNitsToPQ(vec3 nits) {
    vec3 y = pow(clamp(nits / 10000.0, vec3(0.0), vec3(1.0)), vec3(PQ_M1));
    return pow((PQ_C1 + PQ_C2 * y) / (1.0 + PQ_C3 * y), vec3(PQ_M2));
}

vec3 sampleSDRLinear(vec2 offsetPx) {
    vec3 raw = HOOKED_texOff(offsetPx).rgb;
    if (edr_mode > 0.5) {
        return pqToLinearNits(raw) / 203.0;
    }
    return max(raw, vec3(0.0));
}

float lumaOut(vec3 c) {
    // BT.2020 luma for gpu-next PQ mode, Rec.709/P3 luma for OpenGL linear mode.
    if (edr_mode > 0.5) {
        return dot(max(c, vec3(0.0)), vec3(0.2627, 0.6780, 0.0593));
    }
    return dot(max(c, vec3(0.0)), vec3(0.2126, 0.7152, 0.0722));
}

vec4 encodeOutput(vec3 sdrLin, float gain, float alpha) {
    if (edr_mode > 0.5) {
        vec3 outNits = sdrLin * (edr_base_nits * gain);
        return vec4(linearNitsToPQ(outNits), alpha);
    }
    return vec4(sdrLin * gain, alpha);
}

vec4 hook() {
    vec4 src = HOOKED_texOff(0);
    vec3 rgb = (edr_mode > 0.5) ? (pqToLinearNits(src.rgb) / 203.0) : max(src.rgb, vec3(0.0));

    // Left side of Split Compare shows strictly reference-white-anchored SDR (gain = 1.0).
    if (split_ratio > 0.001 && HOOKED_pos.x < split_ratio) {
        return encodeOutput(rgb, 1.0, src.a);
    }
    if (edr_headroom <= 1.02 || edr_strength <= 0.001) {
        return encodeOutput(rgb, 1.0, src.a);
    }

    float maxC = max(rgb.r, max(rgb.g, rgb.b));
    if (maxC <= edr_knee) {
        return encodeOutput(rgb, 1.0, src.a);
    }

    float minC = min(rgb.r, min(rgb.g, rgb.b));
    float Y = lumaOut(rgb);
    float sat = (maxC - minC) / max(maxC, 1e-4);

    // Drive emphasizes true specular peaks and high-chroma emissives (neon, fire, laser)
    // while keeping midtones and diffuse surfaces strictly anchored.
    float emissiveDrive = mix(Y, maxC, mix(0.30, 0.62, smoothstep(0.35, 0.85, sat)));
    float t = clamp((emissiveDrive - edr_knee) / max(1.0 - edr_knee, 0.05), 0.0, 1.0);
    float s = t * t * (3.0 - 2.0 * t);
    if (s <= 1e-5) {
        return encodeOutput(rgb, 1.0, src.a);
    }

    // 1. Two-ring local luminance sampling for specular highlight isolation (Local Contrast Mask).
    // Separates compact light sources / specular reflections from large flat bright areas (sky, white walls, shirts).
    float yN1 = lumaOut(sampleSDRLinear(vec2( 10.0,  10.0)));
    float yN2 = lumaOut(sampleSDRLinear(vec2(-10.0,  10.0)));
    float yN3 = lumaOut(sampleSDRLinear(vec2( 10.0, -10.0)));
    float yN4 = lumaOut(sampleSDRLinear(vec2(-10.0, -10.0)));
    float yF1 = lumaOut(sampleSDRLinear(vec2( 28.0,   0.0)));
    float yF2 = lumaOut(sampleSDRLinear(vec2(-28.0,   0.0)));
    float yF3 = lumaOut(sampleSDRLinear(vec2(  0.0,  28.0)));
    float yF4 = lumaOut(sampleSDRLinear(vec2(  0.0, -28.0)));
    float localAvgY = 0.5 * (0.25 * (yN1 + yN2 + yN3 + yN4)) + 0.5 * (0.25 * (yF1 + yF2 + yF3 + yF4));

    // Specular prominence: high when pixel stands out above surrounding background, low on flat white surfaces.
    float localDelta = max(emissiveDrive - localAvgY, 0.0);
    float localProminence = smoothstep(0.04, 0.30, localDelta);
    // Extreme clipped white peaks (>0.94 linear) retain modest headroom even inside bright scenes,
    // while flat 0.75-0.90 diffuse surfaces stay nearly untouched.
    float extremePeakFloor = smoothstep(0.92, 0.99, emissiveDrive) * 0.28;
    float specularMask = clamp(max(localProminence, extremePeakFloor), 0.0, 1.0);

    // Wide-area glare suppression: prevent full-screen white flashes/clouds from pushing brightness.
    float flatGlare = smoothstep(0.72, 0.90, localAvgY) * (1.0 - smoothstep(0.06, 0.20, sat));
    specularMask *= mix(1.0, 0.15, flatGlare);

    // 2. Skin-tone protection: warm diffuse faces (R > G > B, moderate chroma) stay anchored at SDR white.
    float skinMask = smoothstep(0.02, 0.10, rgb.r - rgb.g)
                   * smoothstep(0.02, 0.12, rgb.g - rgb.b)
                   * smoothstep(0.12, 0.25, sat)
                   * (1.0 - smoothstep(0.55, 0.78, sat))
                   * (1.0 - smoothstep(0.90, 0.98, maxC));
    specularMask *= (1.0 - 0.85 * skinMask);

    // 3. Burned-in hardsub isolation: keep bright achromatic text with dark outline in lower band anchored.
    if (HOOKED_pos.y > 0.76 && sat < 0.14 && Y > 0.58) {
        float yL = lumaOut(sampleSDRLinear(vec2(-2.0,  0.0)));
        float yR = lumaOut(sampleSDRLinear(vec2( 2.0,  0.0)));
        float yU = lumaOut(sampleSDRLinear(vec2( 0.0, -2.0)));
        float yD = lumaOut(sampleSDRLinear(vec2( 0.0,  2.0)));
        float minNbY = min(min(yL, yR), min(yU, yD));
        float subGuard = (1.0 - smoothstep(0.06, 0.14, sat))
                       * smoothstep(0.58, 0.72, Y)
                       * (1.0 - smoothstep(0.08, 0.22, minNbY))
                       * smoothstep(0.76, 0.80, HOOKED_pos.y);
        specularMask *= (1.0 - subGuard);
    }

    float effectiveHeadroom = 1.0 + (edr_headroom - 1.0) * min(edr_strength, 1.0);
    float curvePush = max(edr_strength, 1.0);
    float sPush = 1.0 - pow(1.0 - s, curvePush);

    // Super-linear specular curve (sPush * sPush blend) keeps near-knee transition gentle
    // while giving true emissive highlights dramatic HDR punch.
    float highlightCurve = mix(sPush * sPush, sPush, 0.35);
    float rawGain = 1.0 + (effectiveHeadroom - 1.0) * highlightCurve * specularMask;

    // 4. Soft rational shoulder above 90% headroom so no channel hard-clips past display peak.
    float peakOut = maxC * rawGain;
    float kneeOut = edr_headroom * 0.90;
    if (peakOut > kneeOut) {
        float margin = max(edr_headroom - kneeOut, 0.05);
        float over = peakOut - kneeOut;
        float compressed = kneeOut + margin * (over / (over + margin));
        rawGain = compressed / max(maxC, 1e-4);
    }

    return encodeOutput(rgb, rawGain, src.a);
}
