// SPDX-License-Identifier: GPL-3.0-or-later
//!PARAM split_ratio
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.0

//!DESC LumaPlayer CfL Chroma (Pass 1: Luma Downscale)
//!HOOK CHROMA
//!BIND HOOKED
//!BIND LUMA
//!SAVE LUMA_LOWRES
//!WIDTH CHROMA.w
//!HEIGHT CHROMA.h
//!COMPONENTS 1
//!WHEN CHROMA.w LUMA.w < CHROMA.h LUMA.h < +

// Pass 1: Downscale LUMA to the CHROMA grid using a 4-tap box/bilinear filter
// so local luma-chroma regression compares matched spatial frequencies.
vec4 hook() {
    float y = LUMA_tex(LUMA_pos).x;
    return vec4(y, 0.0, 0.0, 1.0);
}

//!DESC LumaPlayer CfL Chroma (Pass 2: Chroma-from-Luma Prediction)
//!HOOK CHROMA
//!BIND HOOKED
//!BIND LUMA
//!BIND LUMA_LOWRES
//!WIDTH LUMA.w
//!HEIGHT LUMA.h
//!OFFSET ALIGN
//!WHEN CHROMA.w LUMA.w < CHROMA.h LUMA.h < +

// Pass 2: Closed-form Ordinary Least Squares (OLS) Chroma-from-Luma prediction
// inspired by AV1/VVC CfL. Reconstructs crisp 4:4:4 chroma along sharp luma edges
// (eliminating 4:2:0 color bleeding on anime line-art and hair) while falling back
// smoothly to bilinear chroma where luma-chroma correlation is low.

vec4 hook() {
    vec4 baseChroma = HOOKED_tex(HOOKED_pos);
    if (split_ratio > 0.001 && HOOKED_pos.x < split_ratio) {
        return baseChroma;
    }

    float yHi = LUMA_tex(LUMA_pos).x;
    vec2 chromaCoord = HOOKED_pos * HOOKED_size - 0.5;
    vec2 baseIdx = floor(chromaCoord);
    vec2 baseUV = (baseIdx + 0.5) * HOOKED_pt;

    // 4x4 neighborhood OLS statistics for Cb (x) and Cr (y)
    float sumY = 0.0;
    float sumY2 = 0.0;
    vec2 sumC = vec2(0.0);
    vec2 sumC2 = vec2(0.0);
    vec2 sumYC = vec2(0.0);

    vec2 cMin = vec2(1e6);
    vec2 cMax = vec2(-1e6);

    for (int j = -1; j <= 2; j++) {
        for (int i = -1; i <= 2; i++) {
            vec2 uv = baseUV + vec2(float(i), float(j)) * HOOKED_pt;
            float y = texture(LUMA_LOWRES_raw, uv).x;
            vec2 c = texture(HOOKED_raw, uv).xy;

            sumY += y;
            sumY2 += y * y;
            sumC += c;
            sumC2 += c * c;
            sumYC += y * c;

            // Strict 2x2 local anti-ringing bounds
            if (i >= 0 && i <= 1 && j >= 0 && j <= 1) {
                cMin = min(cMin, c);
                cMax = max(cMax, c);
            }
        }
    }

    const float invN = 1.0 / 16.0;
    float meanY = sumY * invN;
    vec2 meanC = sumC * invN;

    float varY = max(0.0, sumY2 * invN - meanY * meanY);
    vec2 varC = max(vec2(0.0), sumC2 * invN - meanC * meanC);
    vec2 covYC = sumYC * invN - meanY * meanC;

    // Regularized OLS slope & Pearson correlation r^2
    const float eps = 1e-6;
    vec2 alpha = clamp(covYC / (varY + 1e-4), vec2(-2.5), vec2(2.5));
    vec2 r2 = clamp((covYC * covYC) / (varY * varC + eps), vec2(0.0), vec2(1.0));

    // Confidence weight: only engage CfL where luma has meaningful local contrast
    float lumaActivity = smoothstep(0.00015, 0.0018, varY);
    vec2 weight = clamp(r2 * r2, vec2(0.0), vec2(1.0)) * (0.85 * lumaActivity);

    vec2 predC = clamp(meanC + alpha * (yHi - meanY), cMin, cMax);
    vec2 outC = mix(baseChroma.xy, predC, weight);

    return vec4(outC, baseChroma.zw);
}
