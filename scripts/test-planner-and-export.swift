// SPDX-License-Identifier: GPL-3.0-or-later
// Standalone Swift 6 unit test suite for PlayerEnhancementPlanner & offline export filter assembly.
import Foundation

// Minimal stub matching PlayerSystem/ChapterTrack.swift so the standalone test
// compiles without pulling in SwiftUI/AppKit runtime dependencies.
struct EffectiveSourceProfile: Equatable, Codable, Sendable {
    enum FPSDecimationMode: String, Codable, Sendable {
        case none, dropHalf, pulldown32, decimate5, adaptiveDecimate
    }
    var path: String
    var containerWidth: Int
    var containerHeight: Int
    var containerFPS: Double
    var effectiveShortSide: Int?
    var effectiveFPS: Double?
    var fpsMode: FPSDecimationMode
    var hasLargeOverlayMotion: Bool?
    var updatedAt: TimeInterval

    var downsampledDimensions: (width: Int, height: Int)? {
        guard let shortSide = effectiveShortSide, shortSide > 0, containerWidth > 0, containerHeight > 0 else { return nil }
        let ratio = Double(shortSide) / Double(min(containerWidth, containerHeight))
        guard ratio < 0.92 else { return nil }
        let w = max(2, (Int((Double(containerWidth) * ratio).rounded()) / 2) * 2)
        let h = max(2, (Int((Double(containerHeight) * ratio).rounded()) / 2) * 2)
        return (w, h)
    }

    var fpsFilterExpression: String? {
        switch fpsMode {
        case .none: return nil
        case .dropHalf: return "fps=fps=24000/1001"
        case .pulldown32: return "pullup"
        case .decimate5: return "mpdecimate"
        case .adaptiveDecimate: return "mpdecimate"
        }
    }
}

nonisolated(unsafe) private var failures = 0
nonisolated(unsafe) private var passed = 0

private func expect(_ condition: Bool, _ name: String, _ detail: String = "") {
    if condition {
        passed += 1
        print("  [PASS] \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    } else {
        failures += 1
        print("  [FAIL] \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

private func makeBaseFilterInput(
    path: String = "/Volumes/Anime/[VCB-Studio] Frieren [01][Ma10p_1080p].mkv",
    sr: String = "off",
    fi: String = "off",
    targetFPS: Int = 0,
    isAnimeSource: Bool = false,
    autoEnhancementProfile: Bool = true,
    videoBitrate: Double = 6_000_000,
    sourceBitDepth: Int = 10,
    sdr: Bool = true,
    isHDRSource: Bool = false,
    rawWidth: Double = 1280,
    rawHeight: Double = 720,
    viewportWidth: Double = 2560,
    viewportHeight: Double = 1440,
    srCompare: Bool = false,
    srSplitRatio: Double = 0.5
) -> PlayerEnhancementPlanner.FilterPlanInput {
    PlayerEnhancementPlanner.FilterPlanInput(
        path: path,
        master: true,
        fallback: false,
        loaded: true,
        hasMotionVideo: true,
        paused: false,
        automatic: true,
        sr: sr,
        fi: fi,
        tier: "balanced",
        targetFPS: targetFPS,
        appleFIFactor: 2,
        effectiveAppleFIQuality: "normal",
        rifeStage: .requested,
        effectiveRifeTier: "balanced",
        effectiveRifeFactor: 2,
        effectiveAppleFactorRequested: 2,
        srMinimumScale: 1.05,
        dynamicSRScale: true,
        srMaximumHeight: 1440,
        fiMaximumFPS: 30.5,
        fiMaximumHeight: 2160,
        animeAdaptiveDecimation: false,
        isAnimeSource: isAnimeSource,
        autoEnhancementProfile: autoEnhancementProfile,
        rifeDRBAMode: "auto",
        videoBitrate: videoBitrate,
        sourceBitDepth: sourceBitDepth,
        autoDownsampleLowEffectiveSource: false,
        effectiveSourceProfile: nil,
        deinterlaceMode: "no",
        dolbyVisionMapping: true,
        srCompare: srCompare,
        srSplitRatio: srSplitRatio,
        supportsSRComparison: true,
        shaderFailed: false,
        prevSRScaleEligible: false,
        prevLastDynamicMetalFXScale: 2.0,
        sdr: sdr,
        isHDRSource: isHDRSource,
        isDolbyVision: false,
        isDolbyVisionProfile8: false,
        nativeSRColorSupported: sdr,
        metalSRColorSupported: sdr,
        appleFIHDRSupported: true,
        hdrSRColorSupported: true,
        appleFISupported: true,
        appleSRScales: [1.5, 2.0],
        containerFPS: 23.976,
        rawWidth: rawWidth,
        rawHeight: rawHeight,
        rawDW: rawWidth,
        rawDH: rawHeight,
        viewportWidth: viewportWidth,
        viewportHeight: viewportHeight,
        voPassesDescription: "",
        rifeMeta: ["state": "active", "requested_tier": "balanced"],
        fiMeta: ["state": "active"],
        srMeta: ["state": "active", "backend": "apple-animesr-ane"]
    )
}

@main
struct PlannerAndExportTests {
    static func main() {
        print("=== Luma Player Swift 6 Planner & Export Unit Tests ===")

        // 1. Mode normalization
        expect(PlayerEnhancementPlanner.normalizedSRMode("anime_lineart") == "anime_restoration", "Normalize anime_lineart -> anime_restoration")
        expect(PlayerEnhancementPlanner.normalizedSRMode("apple") == "metalfx", "Normalize apple -> metalfx")
        expect(PlayerEnhancementPlanner.normalizedSRMode("fsrcnnx8") == "fsrcnnx_metal8", "Normalize fsrcnnx8 -> fsrcnnx_metal8")
        expect(PlayerEnhancementPlanner.isAnyAnimeSRMode("anime_neural"), "isAnyAnimeSRMode includes anime_neural")

        // 2. Anime detection vs Live-Action protection
        let animeDet = PlayerEnhancementPlanner.detectAnime(
            path: "/Volumes/Media/Anime/[VCB-Studio] Sousou no Frieren [01][Ma10p_1080p].mkv",
            metadata: [:],
            tracks: [
                ["type": "audio", "lang": "jpn", "demux-channel-count": 2],
                ["type": "sub", "codec": "ass", "title": "简日双语"]
            ],
            chapters: ["OP", "Part A", "Part B", "ED"],
            duration: 1440,
            fps: 23.976,
            rawWidth: 1920,
            rawHeight: 1080
        )
        expect(animeDet.isAnime && animeDet.score >= 100, "Detect fansub 10-bit anime", "score=\(animeDet.score)")

        let movieDet = PlayerEnhancementPlanner.detectAnime(
            path: "/Volumes/Movies/Dune.Part.Two.2024.2160p.UHD.BluRay.Remux.TrueHD.Atmos.mkv",
            metadata: ["genre": "Sci-Fi, Drama"],
            tracks: [
                ["type": "audio", "lang": "eng", "demux-channel-count": 8],
                ["type": "sub", "codec": "hdmv_pgs_subtitle"]
            ],
            duration: 9960,
            fps: 23.976,
            rawWidth: 3840,
            rawHeight: 1608
        )
        expect(!movieDet.isAnime && movieDet.score < 0, "Reject UHD Remux live-action movie", "score=\(movieDet.score)")

        let forcedLive = PlayerEnhancementPlanner.detectAnime(
            path: "/Volumes/Anime/[VCB-Studio] Frieren [01].mkv",
            metadata: [:],
            tracks: [],
            override: .liveAction
        )
        expect(!forcedLive.isAnime && forcedLive.overrideApplied == .liveAction, "Manual override .liveAction respected")

        // 3. Auto-profile recommendations
        let sdAnimeProf = PlayerEnhancementPlanner.recommendAutoProfile(.init(
            path: "/Anime/[Snow-Raws] Evangelion [01][480p].mkv",
            rawWidth: 640, rawHeight: 480, fps: 23.976,
            isHDR: false, isDolbyVision: false, isDolbyVisionProfile8: false,
            sdr: true, appleFIHDRSupported: true, appleFISupported: true,
            videoBitrate: 1_800_000, activeRendererBackend: "gpu-next-metal",
            metadata: [:], tracks: [["type": "audio", "lang": "jpn"], ["type": "sub", "codec": "ass"]],
            chapters: [], duration: 1420, bitDepth: 8, animeOverride: .auto
        ))
        expect(sdAnimeProf?.targetSR == "anime_neural" && sdAnimeProf?.targetFI == "apple" && sdAnimeProf?.lowBitrateDeband == true,
               "AutoProfile 480p 8-bit anime -> anime_neural + apple FI + deband",
               "sr=\(sdAnimeProf?.targetSR ?? "nil") deband=\(sdAnimeProf?.lowBitrateDeband ?? false)")

        let hd10AnimeProf = PlayerEnhancementPlanner.recommendAutoProfile(.init(
            path: "/Anime/[VCB-Studio] Frieren [01][Ma10p_1080p].mkv",
            rawWidth: 1920, rawHeight: 1080, fps: 23.976,
            isHDR: false, isDolbyVision: false, isDolbyVisionProfile8: false,
            sdr: true, appleFIHDRSupported: true, appleFISupported: true,
            videoBitrate: 7_500_000, activeRendererBackend: "gpu-next-metal",
            metadata: [:], tracks: [["type": "audio", "lang": "jpn"], ["type": "sub", "codec": "ass"]],
            chapters: [], duration: 1440, bitDepth: 10, animeOverride: .auto
        ))
        expect(hd10AnimeProf?.targetSR == "anime_fidelity" && hd10AnimeProf?.lowBitrateDeband == false,
               "AutoProfile 1080p 10-bit anime -> anime_fidelity without deband",
               "sr=\(hd10AnimeProf?.targetSR ?? "nil") deband=\(hd10AnimeProf?.lowBitrateDeband ?? true)")

        let dv8Prof = PlayerEnhancementPlanner.recommendAutoProfile(.init(
            path: "/Movies/Demo.1080p.DV8.mkv",
            rawWidth: 1920, rawHeight: 1080, fps: 23.976,
            isHDR: true, isDolbyVision: true, isDolbyVisionProfile8: true,
            sdr: false, appleFIHDRSupported: true, appleFISupported: true,
            videoBitrate: 12_000_000, activeRendererBackend: "gpu-next-metal",
            metadata: [:], tracks: [], chapters: [], duration: 5400, bitDepth: 10, animeOverride: .auto
        ))
        expect(dv8Prof?.targetSR == "metalfx" && dv8Prof?.targetFI == "off",
               "AutoProfile 1080p DV8 -> metalfx + FI off")

        // 4. Display refresh snap & MetalFX hysteresis
        expect(PlayerEnhancementPlanner.snapFactorForDisplay(sourceFPS: 30, requestedFactor: 4, displayRefreshHz: 60) == 2,
               "snapFactorForDisplay clamps 30fps x4 on 60Hz -> 2")
        expect(PlayerEnhancementPlanner.snapFactorForDisplay(sourceFPS: 24, requestedFactor: 4, displayRefreshHz: 120) == 4,
               "snapFactorForDisplay allows 24fps x4 on 120Hz -> 4")

        let mfxScale1 = PlayerEnhancementPlanner.resolveDynamicMetalFXScale(
            dynamicSRScale: true, displayScale: 1.6, sourceWidth: 1280, sourceHeight: 720, preScaled: false, lastScale: 0
        )
        let mfxScale2 = PlayerEnhancementPlanner.resolveDynamicMetalFXScale(
            dynamicSRScale: true, displayScale: 1.52, sourceWidth: 1280, sourceHeight: 720, preScaled: false, lastScale: mfxScale1.updatedLastScale
        )
        expect(mfxScale1.scale == 1.75 && mfxScale2.scale == 1.75,
               "Dynamic MetalFX quantizes to 1.75 and holds hysteresis",
               "s1=\(mfxScale1.scale) s2=\(mfxScale2.scale)")

        // 5. Filter Graph Assembly: Anime Neural runs BEFORE Apple FI + Bilateral ANE anime color
        let neuralPlan = PlayerEnhancementPlanner.buildPlan(makeBaseFilterInput(
            sr: "anime_neural", fi: "apple", isAnimeSource: true, rawWidth: 640, rawHeight: 480
        ))
        expect(neuralPlan.filters.count == 3 &&
               neuralPlan.filters[0].contains("mode=animesr") &&
               neuralPlan.filters[1].contains("mode=fi") &&
               neuralPlan.filters[1].contains("pre_decimate=3") &&
               neuralPlan.filters[2].contains("mode=bilateral:color_mode=anime"),
               "anime_neural scheduled BEFORE Apple FI + bilateral ANE anime color",
               "filters=\(neuralPlan.filters)")

        // 6. Filter Graph Assembly: RIFE + Anime Restoration (10-bit 720p high-bitrate skips deblock; bilateral ANE replaces GLSL color)
        let rife10Plan = PlayerEnhancementPlanner.buildPlan(makeBaseFilterInput(
            sr: "anime_restoration", fi: "rife", isAnimeSource: true, videoBitrate: 8_000_000, sourceBitDepth: 10, rawWidth: 1280, rawHeight: 720
        ))
        let hasDeblock10 = rife10Plan.shaders.contains { $0.contains("IIVE_Anime_Deblock") }
        let hasLineArt10 = rife10Plan.shaders.contains { $0.contains("IIVE_Anime_LineArt_x2") }
        let hasColorGLSL10 = rife10Plan.shaders.contains { $0.contains("IIVE_Anime_Color_Restore") }
        let hasColorANE10 = rife10Plan.filters.contains { $0.contains("mode=bilateral:color_mode=anime") }
        expect(rife10Plan.filters.first?.contains("iive-rife=fps=48:factor=cadence:tier=balanced:pre_decimate=3:max_drop=3") == true &&
               abs(rife10Plan.rifeDRBAStrength - 0.85) < 0.001 &&
               !hasDeblock10 && hasLineArt10 && !hasColorGLSL10 && hasColorANE10,
               "RIFE + 10-bit 720p high-bitrate anime_restoration: cadence+DRBA, skips Deblock, uses Bilateral ANE")

        let sdRestorePlan = PlayerEnhancementPlanner.buildPlan(makeBaseFilterInput(
            sr: "anime_restoration", fi: "off", isAnimeSource: true, videoBitrate: 2_000_000, sourceBitDepth: 8, rawWidth: 640, rawHeight: 480
        ))
        expect(sdRestorePlan.shaders.contains { $0.contains("IIVE_Anime_Deblock") },
               "480p 8-bit anime_restoration enables IIVE_Anime_Deblock")

        // 7. Fused Apple FI + MetalFX
        let fusedPlan = PlayerEnhancementPlanner.buildPlan(makeBaseFilterInput(
            sr: "metalfx", fi: "apple", isAnimeSource: false, rawWidth: 1280, rawHeight: 720, viewportWidth: 2560, viewportHeight: 1440
        ))
        expect(fusedPlan.filters.count == 1 && fusedPlan.filters[0].contains("mode=fi") && fusedPlan.filters[0].contains(":sr=metalfx:"),
               "Apple FI + MetalFX fuses into single iive-apple filter",
               "filters=\(fusedPlan.filters)")

        // 8. Offline Export Filter Mapping
        let expAnimeRestore = PlayerEnhancementPlanner.buildExportableFilters(.init(
            master: true,
            sr: "anime_restoration",
            activeAppliedFilters: ["@iive-rife:iive-rife=fps=48:factor=cadence:tier=balanced:pre_decimate=3:max_drop=3:split=0.500:fallback=yes"],
            activeAppliedShaders: [
                "/Shaders/IIVE_CfL_Chroma.glsl",
                "/Shaders/IIVE_Anime_LineArt_x2.glsl",
                "/Shaders/IIVE_Anime_Color_Restore.glsl"
            ],
            lastAppliedRifeDRBA: 0.85,
            rawWidth: 1280,
            rawHeight: 720,
            sdr: true,
            appleFIHDRSupported: true,
            hdrSRColorSupported: true,
            isDolbyVisionProfile8: false
        ))
        expect(expAnimeRestore.count == 3 &&
               expAnimeRestore[0].contains("split=0.0") &&
               expAnimeRestore[0].contains("drba=0.85") &&
               expAnimeRestore[0].contains("fallback=no") &&
               expAnimeRestore[1] == "@iive-sr:iive-apple=mode=animesr:split=0.0:fallback=no" &&
               expAnimeRestore[2] == "@iive-color:lavfi=[eq=saturation=1.06:contrast=1.02]",
               "Export anime_restoration (720p SDR) maps to iive-apple=mode=animesr + DRBA + Color",
               "filters=\(expAnimeRestore)")

        let expAnimeRestoreDV8 = PlayerEnhancementPlanner.buildExportableFilters(.init(
            master: true,
            sr: "anime_restoration",
            activeAppliedFilters: [],
            activeAppliedShaders: ["/Shaders/IIVE_Anime_LineArt_x2.glsl"],
            lastAppliedRifeDRBA: 0.0,
            rawWidth: 1920,
            rawHeight: 1080,
            sdr: false,
            appleFIHDRSupported: true,
            hdrSRColorSupported: true,
            isDolbyVisionProfile8: true
        ))
        expect(expAnimeRestoreDV8 == ["@iive-sr:iive-fsrcnnx=tier=quality:split=0.0:dv8=yes:fallback=no"],
               "Export anime_restoration (DV8) falls back cleanly to FSRCNNX quality with dv8=yes",
               "filters=\(expAnimeRestoreDV8)")

        let expAnimeFidelity = PlayerEnhancementPlanner.buildExportableFilters(.init(
            master: true,
            sr: "anime_fidelity",
            activeAppliedFilters: [],
            activeAppliedShaders: ["/Shaders/IIVE_CfL_Chroma.glsl", "/Shaders/IIVE_Anime_Fidelity_x2.glsl"],
            lastAppliedRifeDRBA: 0.0,
            rawWidth: 1920,
            rawHeight: 1080,
            sdr: true,
            appleFIHDRSupported: true,
            hdrSRColorSupported: true,
            isDolbyVisionProfile8: false
        ))
        expect(expAnimeFidelity == ["@iive-sr:iive-fsrcnnx=tier=quality:split=0.0:fallback=no"],
               "Export anime_fidelity maps to FSRCNNX quality without color boost",
               "filters=\(expAnimeFidelity)")

        let expNoDupSR = PlayerEnhancementPlanner.buildExportableFilters(.init(
            master: true,
            sr: "anime_neural",
            activeAppliedFilters: ["@iive-sr:iive-apple=mode=animesr:split=0.500:fallback=yes"],
            activeAppliedShaders: ["/Shaders/IIVE_CfL_Chroma.glsl"],
            lastAppliedRifeDRBA: 0.0,
            rawWidth: 640,
            rawHeight: 480,
            sdr: true,
            appleFIHDRSupported: true,
            hdrSRColorSupported: true,
            isDolbyVisionProfile8: false
        ))
        expect(expNoDupSR == ["@iive-sr:iive-apple=mode=animesr:split=0.0:fallback=no"],
               "Export does not duplicate native SR filter when already present",
               "filters=\(expNoDupSR)")

        // 9. SDR EDR Highlight Boost: Neural Bilateral Grid (ANE) + GLSL fallback + HDR exclusion
        var edrNeuralInput = makeBaseFilterInput(sr: "off", fi: "off", sdr: true, isHDRSource: false)
        edrNeuralInput.sdrEDRHighlightBoost = true
        edrNeuralInput.sdrEDRBoostEngine = "neural"
        let edrNeuralPlan = PlayerEnhancementPlanner.buildPlan(edrNeuralInput)
        expect(edrNeuralPlan.filters.contains(where: { $0.contains("@iive-color:iive-apple=mode=bilateral:color_mode=hdr:") }) &&
               !edrNeuralPlan.shaders.contains(where: { $0.contains("IIVE_EDR_Highlight_Boost") }),
               "SDR EDR Highlight Boost (neural) routes to Bilateral ANE hdr without double GLSL boost",
               "filters=\(edrNeuralPlan.filters) shaders=\(edrNeuralPlan.shaders)")

        var edrBothInput = makeBaseFilterInput(sr: "anime_restoration", fi: "off", isAnimeSource: true, sdr: true, isHDRSource: false)
        edrBothInput.sdrEDRHighlightBoost = true
        edrBothInput.sdrEDRBoostEngine = "neural"
        let edrBothPlan = PlayerEnhancementPlanner.buildPlan(edrBothInput)
        expect(edrBothPlan.filters.contains(where: { $0.contains("@iive-color:iive-apple=mode=bilateral:color_mode=both:") }) &&
               !edrBothPlan.shaders.contains(where: { $0.contains("IIVE_Anime_Color_Restore") }) &&
               !edrBothPlan.shaders.contains(where: { $0.contains("IIVE_EDR_Highlight_Boost") }),
               "Anime Restoration + SDR EDR Boost (neural) fuses into Bilateral ANE color_mode=both",
               "filters=\(edrBothPlan.filters) shaders=\(edrBothPlan.shaders)")

        var edrShaderInput = makeBaseFilterInput(sr: "anime_restoration", fi: "off", isAnimeSource: true, sdr: true, isHDRSource: false)
        edrShaderInput.sdrEDRHighlightBoost = true
        edrShaderInput.sdrEDRBoostEngine = "shader"
        let edrShaderPlan = PlayerEnhancementPlanner.buildPlan(edrShaderInput)
        expect(edrShaderPlan.shaders.last?.contains("IIVE_EDR_Highlight_Boost.glsl") == true &&
               edrShaderPlan.shaders.contains(where: { $0.contains("IIVE_Anime_Color_Restore.glsl") }) &&
               !edrShaderPlan.filters.contains(where: { $0.contains("mode=bilateral") }),
               "SDR EDR Highlight Boost (shader fallback) uses GLSL chain cleanly without iive-color",
               "shaders=\(edrShaderPlan.shaders)")

        var edrHDRInput = makeBaseFilterInput(sr: "off", fi: "off", sdr: false, isHDRSource: true)
        edrHDRInput.sdrEDRHighlightBoost = true
        let edrHDRPlan = PlayerEnhancementPlanner.buildPlan(edrHDRInput)
        expect(!edrHDRPlan.shaders.contains(where: { $0.contains("IIVE_EDR_Highlight_Boost") }) &&
               !edrHDRPlan.filters.contains(where: { $0.contains("mode=bilateral") }),
               "SDR EDR Highlight Boost is excluded on HDR sources",
               "filters=\(edrHDRPlan.filters) shaders=\(edrHDRPlan.shaders)")

        let expBilateral = PlayerEnhancementPlanner.buildExportableFilters(.init(
            master: true,
            sr: "anime_restoration",
            activeAppliedFilters: ["@iive-color:iive-apple=mode=bilateral:color_mode=both:strength=1.00:base_nits=203.0:peak_nits=600.0:split=0.500:fallback=yes"],
            activeAppliedShaders: ["/Shaders/IIVE_Anime_LineArt_x2.glsl"],
            lastAppliedRifeDRBA: 0.0,
            rawWidth: 1280,
            rawHeight: 720,
            sdr: true,
            appleFIHDRSupported: true,
            hdrSRColorSupported: true,
            isDolbyVisionProfile8: false
        ))
        expect(expBilateral.contains(where: { $0.contains("mode=bilateral:color_mode=both") && $0.contains("split=0.0") && $0.contains("fallback=no") }) &&
               !expBilateral.contains(where: { $0.contains("lavfi=[eq=") }),
               "Export preserves Bilateral ANE filter with split=0.0/fallback=no and skips legacy eq",
               "filters=\(expBilateral)")

        // 10. Live-action video with adaptiveDecimate effective profile must NOT show "Anime" label
        let liveProfile = EffectiveSourceProfile(
            path: "/Volumes/Movies/LiveAction.1080p.mp4",
            containerWidth: 1920,
            containerHeight: 1080,
            containerFPS: 24.0,
            effectiveShortSide: 720,
            effectiveFPS: 12.0,
            fpsMode: .adaptiveDecimate,
            hasLargeOverlayMotion: false,
            updatedAt: 0
        )
        let liveAdaptiveInput = PlayerEnhancementPlanner.FilterPlanInput(
            path: "/Volumes/Movies/LiveAction.1080p.mp4",
            master: true, fallback: false, loaded: true, hasMotionVideo: true, paused: false, automatic: true,
            sr: "metalfx", fi: "apple", tier: "balanced", targetFPS: 0, appleFIFactor: 2,
            effectiveAppleFIQuality: "normal", rifeStage: .requested, effectiveRifeTier: "balanced",
            effectiveRifeFactor: 2, effectiveAppleFactorRequested: 2, srMinimumScale: 1.05,
            dynamicSRScale: true, srMaximumHeight: 1440, fiMaximumFPS: 30.5, fiMaximumHeight: 2160,
            animeAdaptiveDecimation: false, isAnimeSource: false, autoEnhancementProfile: true,
            rifeDRBAMode: "auto", videoBitrate: 4_000_000, sourceBitDepth: 8, sdrEDRHighlightBoost: false,
            autoDownsampleLowEffectiveSource: true, effectiveSourceProfile: liveProfile,
            deinterlaceMode: "no", dolbyVisionMapping: true, srCompare: false, srSplitRatio: 0.5,
            supportsSRComparison: true, shaderFailed: false, prevSRScaleEligible: false,
            prevLastDynamicMetalFXScale: 2.0, sdr: true, isHDRSource: false, isDolbyVision: false,
            isDolbyVisionProfile8: false, nativeSRColorSupported: true, metalSRColorSupported: true,
            appleFIHDRSupported: true, hdrSRColorSupported: true, appleFISupported: true,
            appleSRScales: [1.5, 2.0], containerFPS: 24.0, rawWidth: 1920, rawHeight: 1080,
            rawDW: 1920, rawDH: 1080, viewportWidth: 2560, viewportHeight: 1440,
            voPassesDescription: "", rifeMeta: [:], fiMeta: ["state": "active"], srMeta: ["state": "active"]
        )
        let liveAdaptivePlan = PlayerEnhancementPlanner.buildPlan(liveAdaptiveInput)
        expect(liveAdaptivePlan.preScaleActiveLabel == "720p" &&
               !liveAdaptivePlan.preFPSActiveLabel.localizedCaseInsensitiveContains("anime") &&
               liveAdaptivePlan.preFPSActiveLabel == "12fps",
               "Live-action with adaptiveDecimate profile shows 720p/12fps without Anime label",
               "scale=\(liveAdaptivePlan.preScaleActiveLabel) fps=\(liveAdaptivePlan.preFPSActiveLabel)")

        print("=== Swift Planner & Export Tests Done | passed=\(passed) failures=\(failures) ===")
        exit(failures == 0 ? 0 : 1)
    }
}
