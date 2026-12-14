// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreGraphics

/// Pure-value enhancement planner extracted from `PlayerModel` so auto-profile selection,
/// dynamic MetalFX scale quantization, and mpv filter-graph assembly are isolated,
/// deterministic, and unit-testable without MainActor/UI dependencies.
enum PlayerEnhancementPlanner {

    enum AnimeClassificationOverride: String, CaseIterable, Codable, Sendable {
        case auto
        case anime
        case liveAction = "live_action"
    }

    struct NFOAnimeSignals: Equatable, Sendable {
        var title: String = ""
        var originalTitle: String = ""
        var genres: [String] = []
        var tags: [String] = []
        var studio: String = ""
        var plot: String = ""
    }

    struct AnimeDetectionResult: Equatable, Sendable {
        let isAnime: Bool
        let score: Int
        let overrideApplied: AnimeClassificationOverride
        let reasons: [String]
        let confidence: Double

        static let none = AnimeDetectionResult(isAnime: false, score: 0, overrideApplied: .auto, reasons: [], confidence: 0)
    }

    struct AutoProfileInput {
        let path: String
        let rawWidth: Double
        let rawHeight: Double
        let fps: Double
        let isHDR: Bool
        let isDolbyVision: Bool
        let isDolbyVisionProfile8: Bool
        let sdr: Bool
        let appleFIHDRSupported: Bool
        let appleFISupported: Bool
        let videoBitrate: Double
        let activeRendererBackend: String
        let metadata: [String: String]
        let tracks: [[String: Any]]
        let chapters: [String]
        let duration: Double
        let bitDepth: Int
        let animeOverride: AnimeClassificationOverride
        var nfo: NFOAnimeSignals? = nil
        var visualAnimeScore: Double? = nil
        var displayRefreshHz: Double = 0
    }

    struct AutoProfileRecommendation {
        let key: String
        let targetSR: String
        let targetFI: String
        let targetFactor: Int
        let summary: String
        let lowBitrateDeband: Bool
        let animeDetection: AnimeDetectionResult
    }

    struct DynamicMetalFXScaleResult {
        let scale: Double
        let updatedLastScale: Double
    }

    struct FilterPlanInput {
        let path: String
        let master: Bool
        let fallback: Bool
        let loaded: Bool
        let hasMotionVideo: Bool
        let paused: Bool
        let automatic: Bool
        let sr: String
        let fi: String
        let tier: String
        let targetFPS: Int
        let appleFIFactor: Int
        let effectiveAppleFIQuality: String
        let rifeStage: RIFEPerformancePolicy.Stage
        let effectiveRifeTier: String
        let effectiveRifeFactor: Int
        let effectiveAppleFactorRequested: Int
        let srMinimumScale: Double
        let dynamicSRScale: Bool
        let srMaximumHeight: Double
        let fiMaximumFPS: Double
        let fiMaximumHeight: Double
        let animeAdaptiveDecimation: Bool
        var isAnimeSource: Bool = false
        var autoEnhancementProfile: Bool = false
        var rifeDRBAMode: String = "auto"
        var videoBitrate: Double = 0
        var sourceBitDepth: Int = 8
        var sdrEDRHighlightBoost: Bool = false
        var sdrEDRBoostEngine: String = "neural"
        var sdrEDRBoostStrength: Double = 1.0
        var sdrEDRBaseNits: Double = 203.0
        var sdrEDRPeakNits: Double = 600.0
        var bilateralModelAvailable: Bool = true
        let autoDownsampleLowEffectiveSource: Bool
        let effectiveSourceProfile: EffectiveSourceProfile?
        let deinterlaceMode: String
        let dolbyVisionMapping: Bool
        let srCompare: Bool
        let srSplitRatio: Double
        let supportsSRComparison: Bool
        let shaderFailed: Bool
        let prevSRScaleEligible: Bool
        let prevLastDynamicMetalFXScale: Double

        let sdr: Bool
        let isHDRSource: Bool
        let isDolbyVision: Bool
        let isDolbyVisionProfile8: Bool
        let nativeSRColorSupported: Bool
        let metalSRColorSupported: Bool
        let appleFIHDRSupported: Bool
        let hdrSRColorSupported: Bool
        let appleFISupported: Bool
        let appleSRScales: [Double]

        let containerFPS: Double
        let rawWidth: Double
        let rawHeight: Double
        let rawDW: Double
        let rawDH: Double
        let viewportWidth: Double?
        let viewportHeight: Double?
        let voPassesDescription: String
        let rifeMeta: [String: String]
        let fiMeta: [String: String]
        let srMeta: [String: String]
    }

    struct FilterPlanOutput {
        let filters: [String]
        let shaders: [String]
        let fiStatus: String
        let srStatus: String
        let preScaleActiveLabel: String
        let preFPSActiveLabel: String
        let srEffectActive: Bool
        let fiEffectActive: Bool
        let activeFIDisplayTag: String
        let rifeDRBAStrength: Double
        let nextSRScaleEligible: Bool
        let nextLastDynamicMetalFXScale: Double

        var shader: String? { shaders.last }
    }

    // MARK: - Mode Normalization & Shader Resolution

    static func normalizedSRMode(_ mode: String) -> String {
        switch mode {
        case "anime_lineart": return "anime_restoration"
        case "apple": return "metalfx"
        case "fsrcnnx8": return "fsrcnnx_metal8"
        case "fsrcnnx16": return "fsrcnnx_metal16"
        default: return mode
        }
    }

    static func isAnimeSRMode(_ mode: String) -> Bool {
        let normalized = normalizedSRMode(mode)
        return normalized == "anime_fidelity" || normalized == "anime_restoration"
    }

    static func isAnyAnimeSRMode(_ mode: String) -> Bool {
        isAnimeSRMode(mode) || normalizedSRMode(mode) == "anime_neural"
    }

    static func resolveShaderPath(named resourceName: String) -> String? {
        if let bundled = Bundle.main.url(forResource: resourceName, withExtension: "glsl", subdirectory: "Shaders")?.path {
            return bundled
        }
        let devFallback = "/Users/august/Project/video enhancer/plugin/shaders/\(resourceName).glsl"
        return FileManager.default.fileExists(atPath: devFallback) ? devFallback : nil
    }

    static func isBilateralModelAvailable() -> Bool {
        if Bundle.main.url(forResource: "bilateral-color-ane", withExtension: "mlmodelc", subdirectory: "Models") != nil {
            return true
        }
        if Bundle.main.url(forResource: "bilateral-color-ane", withExtension: "mlpackage", subdirectory: "Models") != nil {
            return true
        }
        let devFallback = "/Users/august/Project/video enhancer/build/models/bilateral-color-ane.mlpackage"
        return FileManager.default.fileExists(atPath: devFallback)
    }

    // MARK: - Weighted Multi-Signal Anime Detection

    private static let animeGenreTokens: [String] = [
        "anime", "animation", "donghua", "动画", "动漫", "番剧", "国漫", "アニメ"
    ]

    private static let liveActionGenreTokens: [String] = [
        "documentary", "live-action", "live action", "drama", "reality", "concert",
        "music video", "sports", "news", "talk show", "variety",
        "纪录片", "真人", "日剧", "韩剧", "美剧", "英剧", "港剧", "台剧", "国产剧", "演唱会", "综艺", "体育"
    ]

    private static let knownAnimeStudios: [String] = [
        "kyoto animation", "ufotable", "mappa", "madhouse", "a-1 pictures", "wit studio",
        "cloverworks", "bones", "trigger", "shaft", "p.a.works", "production i.g",
        "studio ghibli", "ghibli", "toei animation", "sunrise", "j.c.staff", "white fox",
        "david production", "science saru", "c2c", "kinema citrus", "silver link",
        "doga kobo", "lidenfilms", "comix wave", "khara", "gainax", "tatsunoko",
        "studio bind", "pierrot", "tms entertainment", "olm", "lerche", "feel.",
        "京都动画", "飞碟社", "骨头社", "玄机科技", "绘梦", "艺画开天", "若森数字",
        "彩条屋", "追光动画", "福煦影视", "中影年年", "幻维数码", "原力数字"
    ]

    private static let knownAnimeReleaseGroups: [String] = [
        "[subsplease]", "[erai-raws]", "[judas]", "[ember]", "[vcb-studio]", "[snow-raws]",
        "[lolihouse]", "[nekomoe]", "[sakurato]", "[sweetsub]", "[ani]", "[b-global]",
        "[moozzi2]", "[beatrice-raws]", "[reinforce]", "[kamigami]", "[ank-raws]",
        "[lilith-raws]", "[horriblesubs]", "[commie]", "[coalgirls]", "[kawaiika-raws]",
        "[ohys-raws]", "[leopard-raws]", "[zero-raws]", "[dmhy]", "[kisssub]", "[acgrip]",
        "[桜都字幕组]", "[喵萌奶茶屋]", "[北宇治字幕组]", "[澄空学园]", "[华盟字幕社]",
        "[诸神字幕组]", "[漫猫字幕组]", "[千夏字幕组]", "[幻樱字幕组]", "[轻之国度]",
        "[动漫国字幕组]", "[极影字幕社]", "[雪飘工作室]", "[悠哈璃羽字幕社]"
    ]

    private static let animeTrackTitleTokens: [String] = [
        "signs & songs", "signs and songs", "songs & signs", "简日", "繁日", "日简", "日繁",
        "简中双语", "繁中双语", "字幕组", "喵萌", "桜都", "北宇治", "澄空", "华盟", "诸神", "千夏", "幻樱", "雪飘"
    ]

    private static let animeFolderTokens: [String] = [
        "anime", "animation", "bangumi", "donghua", "番剧", "动画", "动漫", "新番", "国漫", "アニメ"
    ]

    private static let animeStructuralTokens: [String] = [
        "ova", "oad", "ona", "ncop", "nced", "ma10p", "hi10p", "bd-box", "bdbox", "sp01", "sp02"
    ]

    private static let animeChapterTokens: [String] = [
        "op", "opening", "ed", "ending", "avant", "part a", "part b", "preview",
        "eyecatch", "next episode", "片头", "片尾", "预告", "正片", "オープニング", "エンディング"
    ]

    private static let liveActionReleaseTokens: [String] = [
        "imax", "truehd", "atmos", "dovi", "dolby.vision", "dolby vision", "hdr10+",
        "dts-hd", "dts.hd", "ddp5.1", "dd5.1", "ac3", "criterion", "prores",
        "dji_", "img_", "fx3", "a7s", "gh6", "redcode",
        "web-dl.hdtv", "hdtv.x264", "blu-ray.remux", "nf.web-dl", "amzn", "dsnp", "atvp", "hmax",
        "chd", "wiki", "hdsky", "frds", "cmct", "mteam", "sparks", "rarbg", "yify", "ntb", "flux",
        "电视剧", "电影", "美剧", "韩剧", "日剧", "英剧", "港剧", "台剧", "国产剧", "纪录片", "实拍", "航拍"
    ]

    private static func containsWholeToken(_ haystack: String, token: String) -> Bool {
        guard !token.isEmpty else { return false }
        // CJK tokens can match directly without ASCII word boundaries.
        if token.unicodeScalars.contains(where: { $0.value >= 0x2E80 }) {
            return haystack.contains(token)
        }
        let escaped = NSRegularExpression.escapedPattern(for: token)
        let pattern = "(?:^|[^a-z0-9])\(escaped)(?:$|[^a-z0-9])"
        return haystack.range(of: pattern, options: .regularExpression) != nil
    }

    static func detectAnime(
        path: String,
        metadata: [String: String],
        tracks: [[String: Any]],
        chapters: [String] = [],
        duration: Double = 0,
        fps: Double = 0,
        rawWidth: Double = 0,
        rawHeight: Double = 0,
        override: AnimeClassificationOverride = .auto,
        nfo: NFOAnimeSignals? = nil,
        visualAnimeScore: Double? = nil
    ) -> AnimeDetectionResult {
        if override == .anime {
            return AnimeDetectionResult(isAnime: true, score: 100, overrideApplied: .anime, reasons: ["Manual override: Anime"], confidence: 1.0)
        }
        if override == .liveAction {
            return AnimeDetectionResult(isAnime: false, score: -100, overrideApplied: .liveAction, reasons: ["Manual override: Live-Action"], confidence: 1.0)
        }

        var score = 0
        var reasons: [String] = []
        var hasStrongAnimeAnchor = false
        var hasStrongLiveActionAnchor = false

        // 1. NFO & container metadata genre, tags, and studio
        var genreAnimeMatched = false
        var genreLiveMatched = false
        var studioAnimeMatched = false
        var nfoGenreHit = false

        if let nfo {
            let nfoGenreBlob = (nfo.genres + nfo.tags).joined(separator: " ").lowercased()
            if !nfoGenreBlob.isEmpty {
                if animeGenreTokens.contains(where: { containsWholeToken(nfoGenreBlob, token: $0) }) {
                    genreAnimeMatched = true
                    nfoGenreHit = true
                }
                if liveActionGenreTokens.contains(where: { containsWholeToken(nfoGenreBlob, token: $0) }) {
                    genreLiveMatched = true
                }
            }
            let nfoStudioLower = nfo.studio.lowercased()
            if !nfoStudioLower.isEmpty, knownAnimeStudios.contains(where: { containsWholeToken(nfoStudioLower, token: $0) }) {
                studioAnimeMatched = true
            }
        }

        for (k, v) in metadata {
            let lk = k.lowercased(), lv = v.lowercased()
            if lk.contains("genre") || lk.contains("comment") || lk.contains("description") || lk.contains("keywords") {
                if !genreAnimeMatched, animeGenreTokens.contains(where: { containsWholeToken(lv, token: $0) }) {
                    genreAnimeMatched = true
                }
                if !genreLiveMatched, liveActionGenreTokens.contains(where: { containsWholeToken(lv, token: $0) }) {
                    genreLiveMatched = true
                }
            }
            if !studioAnimeMatched && (lk.contains("studio") || lk.contains("publisher") || lk.contains("copyright") || lk.contains("encoder")) {
                if knownAnimeStudios.contains(where: { containsWholeToken(lv, token: $0) }) {
                    studioAnimeMatched = true
                }
            }
        }
        if genreAnimeMatched {
            let pts = nfoGenreHit ? 65 : 60
            score += pts
            hasStrongAnimeAnchor = true
            reasons.append("+\(pts) \(nfoGenreHit ? "NFO" : "metadata") genre")
        }
        if genreLiveMatched && !genreAnimeMatched {
            let pts = nfo != nil ? 65 : 60
            score -= pts
            hasStrongLiveActionAnchor = true
            reasons.append("-\(pts) live-action genre")
        }
        if studioAnimeMatched && !genreAnimeMatched {
            score += 60
            hasStrongAnimeAnchor = true
            reasons.append("+60 anime studio")
        } else if studioAnimeMatched {
            score += 20
            reasons.append("+20 anime studio")
        }

        let url = URL(fileURLWithPath: path)
        let lowerFileName = url.lastPathComponent.lowercased()
        let parentComponents = url.deletingLastPathComponent().pathComponents.suffix(3).map { $0.lowercased() }

        // 2. Known anime fansub / BD-Rip release groups
        if knownAnimeReleaseGroups.contains(where: { lowerFileName.contains($0) }) {
            score += 55
            hasStrongAnimeAnchor = true
            reasons.append("+55 anime release group")
        }

        // 3. Parent folder structure (up to 3 levels)
        if parentComponents.contains(where: { comp in animeFolderTokens.contains(where: { containsWholeToken(comp, token: $0) }) }) {
            score += 40
            reasons.append("+40 anime folder")
        }

        // 4. Anime structural tokens in filename (OVA/OAD/Ma10p/Hi10p/NCOP/NCED/BD-Box)
        if animeStructuralTokens.contains(where: { containsWholeToken(lowerFileName, token: $0) }) {
            score += 30
            reasons.append("+30 anime tag")
        }

        // 5. Chapter markers (OP/ED/Avant/Part A/Part B/Preview)
        let matchedChapterCount = chapters.reduce(0) { acc, title in
            let lt = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lt.isEmpty else { return acc }
            let hit = animeChapterTokens.contains { tok in
                lt == tok || containsWholeToken(lt, token: tok)
            }
            return acc + (hit ? 1 : 0)
        }
        if matchedChapterCount >= 1 {
            score += 30
            reasons.append("+30 anime chapters")
        }

        // 6. Audio / Subtitle track signals & titles
        let hasJapaneseAudio = tracks.contains {
            ($0["type"] as? String) == "audio" && ["ja", "jpn", "japanese"].contains(($0["lang"] as? String ?? "").lowercased())
        }
        let hasChineseAudio = tracks.contains {
            ($0["type"] as? String) == "audio" && ["zh", "zho", "chi", "cmn", "chinese"].contains(($0["lang"] as? String ?? "").lowercased())
        }
        let hasASSSubtitle = tracks.contains {
            ($0["type"] as? String) == "sub" && ["ass", "ssa"].contains(($0["codec"] as? String ?? "").lowercased())
        }
        let hasAnimeTrackTitle = tracks.contains { track in
            let title = (track["title"] as? String ?? "").lowercased()
            guard !title.isEmpty else { return false }
            return animeTrackTitleTokens.contains { containsWholeToken(title, token: $0) }
        }
        let maxAudioChannels: Int = tracks.reduce(0) { acc, track in
            guard (track["type"] as? String) == "audio" else { return acc }
            let ch = (track["demux-channel-count"] as? NSNumber)?.intValue
                ?? (track["audio-channels"] as? NSNumber)?.intValue
                ?? 0
            return max(acc, ch)
        }
        if hasJapaneseAudio && hasASSSubtitle {
            score += 25
            reasons.append("+25 JP audio + ASS")
        } else if hasAnimeTrackTitle {
            score += 20
            reasons.append("+20 anime track title")
        }

        // 7. Bracketed fansub filename syntax: "[Group] Title - 01" or "第01话" / "[01]"
        let hasFansubSyntax =
            lowerFileName.range(of: #"^\[[^\]]{2,32}\]\s*.+(?:\s-\s\d{1,3}|\[\d{2,3}\]|e\d{2})"#, options: .regularExpression) != nil ||
            lowerFileName.range(of: #"第\s*\d{1,3}\s*[话話集]"#, options: .regularExpression) != nil
        if hasFansubSyntax {
            score += 25
            reasons.append("+25 fansub naming")
        }

        // 8. Typical anime TV episode duration (19-28 min or short 3-14 min) with JP/ZH audio or ASS
        let isAnimeEpisodeDuration = (duration >= 1140 && duration <= 1680) || (duration >= 180 && duration <= 840)
        if isAnimeEpisodeDuration && (hasJapaneseAudio || hasChineseAudio || hasASSSubtitle) {
            score += 25
            reasons.append("+25 episode duration")
        }

        // 9. Negative live-action signals (protect movies, dramas, UHD remuxes, surround sound, camera clips)
        let hasLiveActionToken = liveActionReleaseTokens.contains { containsWholeToken(lowerFileName, token: $0) }
        let isUHDRemux = (containsWholeToken(lowerFileName, token: "2160p") || containsWholeToken(lowerFileName, token: "uhd")) &&
            containsWholeToken(lowerFileName, token: "remux")
        if (hasLiveActionToken || isUHDRemux) && !hasStrongAnimeAnchor {
            score -= 35
            reasons.append("-35 live-action release tag")
        }

        if maxAudioChannels >= 6 && !hasStrongAnimeAnchor {
            score -= 20
            reasons.append("-20 surround audio")
        }

        if duration >= 2400 && duration <= 4200 && !hasStrongAnimeAnchor {
            score -= 15
            reasons.append("-15 drama duration")
        } else if duration > 4500 && !hasStrongAnimeAnchor {
            score -= 15
            reasons.append("-15 feature duration")
        }

        if fps >= 48.0 && !hasStrongAnimeAnchor {
            score -= 30
            reasons.append("-30 high-fps source")
        }

        if rawWidth > 0 && rawHeight > 0 && duration > 4500 && !hasStrongAnimeAnchor {
            let aspect = rawWidth / rawHeight
            if aspect >= 2.25 {
                score -= 20
                reasons.append("-20 cinema scope feature")
            }
        }

        // 10. Frame-level visual cel-art / line-art classifier signal (-1.0 live-action .. +1.0 anime)
        if let visual = visualAnimeScore, visual.isFinite {
            let clamped = max(-1.0, min(1.0, visual))
            let weight = (hasStrongAnimeAnchor || hasStrongLiveActionAnchor) ? 25.0 : 55.0
            let delta = Int((clamped * weight).rounded())
            if abs(delta) >= 5 {
                score += delta
                reasons.append("\(delta >= 0 ? "+" : "")\(delta) visual cel analysis")
            }
        }

        let isAnime = score >= 50
        let confidence = min(1.0, max(0.0, Double(abs(score)) / 100.0))
        return AnimeDetectionResult(
            isAnime: isAnime,
            score: score,
            overrideApplied: .auto,
            reasons: reasons,
            confidence: confidence
        )
    }

    static func isLikelyAnimeSource(
        path: String,
        metadata: [String: String],
        tracks: [[String: Any]],
        chapters: [String] = [],
        duration: Double = 0,
        fps: Double = 0,
        rawWidth: Double = 0,
        rawHeight: Double = 0,
        override: AnimeClassificationOverride = .auto,
        nfo: NFOAnimeSignals? = nil,
        visualAnimeScore: Double? = nil
    ) -> Bool {
        detectAnime(
            path: path,
            metadata: metadata,
            tracks: tracks,
            chapters: chapters,
            duration: duration,
            fps: fps,
            rawWidth: rawWidth,
            rawHeight: rawHeight,
            override: override,
            nfo: nfo,
            visualAnimeScore: visualAnimeScore
        ).isAnime
    }

    static func recommendAutoProfile(_ input: AutoProfileInput) -> AutoProfileRecommendation? {
        let shortSide = (input.rawWidth > 0 && input.rawHeight > 0) ? min(input.rawWidth, input.rawHeight) : input.rawHeight
        guard shortSide > 0 else { return nil }
        let animeResult = detectAnime(
            path: input.path,
            metadata: input.metadata,
            tracks: input.tracks,
            chapters: input.chapters,
            duration: input.duration,
            fps: input.fps,
            rawWidth: input.rawWidth,
            rawHeight: input.rawHeight,
            override: input.animeOverride,
            nfo: input.nfo,
            visualAnimeScore: input.visualAnimeScore
        )
        let isAnime = animeResult.isAnime
        // Deband only on 8-bit SDR under gpu-next-metal: 10-bit anime/SDR already avoids 8-bit banding,
        // and applying deband to 10-bit or HDR risks smoothing subtle film grain or gradients.
        let is8BitSDR = !input.isHDR && input.bitDepth <= 8
        let lowBitrateDeband = input.activeRendererBackend == "gpu-next-metal" && is8BitSDR &&
            ((input.videoBitrate > 0 && input.videoBitrate < 4_500_000) || isAnime)
        let highBitrateAnime = isAnime && shortSide >= 900 && (input.videoBitrate == 0 || input.videoBitrate >= 2_200_000)
        let refreshBucket = input.displayRefreshHz >= 115.0 ? 120 : (input.displayRefreshHz >= 55.0 ? 60 : 0)
        let key = "\(input.path)|\(Int(input.rawWidth.rounded()))x\(Int(input.rawHeight.rounded()))|\(Int((input.fps * 10).rounded()))|\(input.isHDR)|\(input.isDolbyVision)|\(input.isDolbyVisionProfile8)|\(input.bitDepth)|\(isAnime)|\(highBitrateAnime)|\(input.animeOverride.rawValue)|\(refreshBucket)"

        let targetSR: String
        let targetFI: String
        let targetFactor = snapFactorForDisplay(sourceFPS: input.fps, requestedFactor: 2, displayRefreshHz: input.displayRefreshHz)
        let summary: String
        let canInterpolate = !input.isDolbyVision && input.fps > 0 && input.fps <= 30.5 && (input.sdr || input.appleFIHDRSupported) && input.appleFISupported

        if shortSide >= 1440 {
            targetSR = "off"
            if canInterpolate {
                targetFI = "apple"
                summary = input.isHDR ? String(localized: "4K HDR · Native + Apple FI 2×") : String(localized: "4K · Native + Apple FI 2×")
            } else {
                targetFI = "off"
                summary = input.isHDR ? String(localized: "4K HDR · Native Passthrough") : String(localized: "4K · Native Passthrough")
            }
        } else if isAnime && !input.isDolbyVision && shortSide >= 240 {
            if shortSide <= 576 {
                targetSR = "anime_neural"
                targetFI = canInterpolate ? "apple" : "off"
                summary = canInterpolate ? String(localized: "Anime SD · Neural 2× ANE + Apple FI 2×") : String(localized: "Anime SD · Neural 2× ANE")
            } else if highBitrateAnime {
                targetSR = "anime_fidelity"
                targetFI = canInterpolate ? "apple" : "off"
                summary = canInterpolate ? String(localized: "Anime · Fidelity 2× + Apple FI 2×") : String(localized: "Anime · Fidelity 2×")
            } else {
                targetSR = "anime_restoration"
                targetFI = canInterpolate ? "apple" : "off"
                summary = canInterpolate ? String(localized: "Anime · Restoration 2× + Apple FI 2×") : String(localized: "Anime · Restoration 2×")
            }
        } else if shortSide >= 900 {
            if input.isDolbyVision {
                targetSR = input.isDolbyVisionProfile8 ? "metalfx" : "off"
                targetFI = "off"
                summary = input.isDolbyVisionProfile8 ? String(localized: "1080p Dolby Vision · MetalFX 2×") : String(localized: "1080p Dolby Vision · Native Passthrough")
            } else {
                targetSR = "metalfx"
                targetFI = canInterpolate ? "apple" : "off"
                if input.isHDR {
                    summary = canInterpolate ? String(localized: "1080p HDR · MetalFX 2× + Apple FI 2×") : String(localized: "1080p HDR · MetalFX 2×")
                } else {
                    summary = canInterpolate ? String(localized: "1080p SDR · MetalFX 2× + Apple FI 2×") : String(localized: "1080p SDR · MetalFX 2×")
                }
            }
        } else {
            if input.isDolbyVision {
                targetSR = input.isDolbyVisionProfile8 ? "fsrcnnx_metal8" : "off"
                targetFI = "off"
                summary = input.isDolbyVisionProfile8 ? String(localized: "SD/720p Dolby Vision · FSRCNNX Fast") : String(localized: "SD/720p Dolby Vision · Native")
            } else {
                targetSR = (input.sdr || input.appleFIHDRSupported) ? "fsrcnnx_metal8" : "metalfx"
                targetFI = canInterpolate ? "apple" : "off"
                summary = canInterpolate ? String(localized: "SD/720p · FSRCNNX Fast + Apple FI 2×") : String(localized: "SD/720p · FSRCNNX Fast")
            }
        }

        return AutoProfileRecommendation(
            key: key,
            targetSR: targetSR,
            targetFI: targetFI,
            targetFactor: targetFactor,
            summary: summary,
            lowBitrateDeband: lowBitrateDeband,
            animeDetection: animeResult
        )
    }

    /// Clamps requested interpolation factor to an integer rhythm that fits the active display's
    /// refresh ceiling (e.g. prevents wasteful 30fps x 4 = 120fps on a 60Hz panel while allowing
    /// clean 24 -> 48/96fps cadence on 120Hz ProMotion displays).
    static func snapFactorForDisplay(sourceFPS: Double, requestedFactor: Int, displayRefreshHz: Double) -> Int {
        guard requestedFactor >= 4, sourceFPS > 0, displayRefreshHz >= 45.0 else {
            return max(2, requestedFactor)
        }
        let projected = sourceFPS * Double(requestedFactor)
        if projected > displayRefreshHz + 4.0 {
            return 2
        }
        return requestedFactor
    }

    // MARK: - Dynamic MetalFX Scale Quantization & Formatting

    static func resolveDynamicMetalFXScale(
        dynamicSRScale: Bool,
        displayScale: Double,
        sourceWidth: Double,
        sourceHeight: Double,
        preScaled: Bool,
        lastScale: Double
    ) -> DynamicMetalFXScaleResult {
        guard dynamicSRScale, !preScaled else {
            return DynamicMetalFXScaleResult(scale: 2.0, updatedLastScale: lastScale)
        }
        let maxSafeScale = min(3.0, min(7680.0 / max(1, sourceWidth), 4320.0 / max(1, sourceHeight)))
        guard maxSafeScale >= 1.25 else {
            return DynamicMetalFXScaleResult(scale: 2.0, updatedLastScale: lastScale)
        }
        let target = max(1.25, min(maxSafeScale, displayScale))
        let quantized = min(maxSafeScale, max(1.25, ceil(target * 4.0 - 1e-4) / 4.0))
        let rounded = (quantized * 100.0).rounded() / 100.0
        if lastScale >= 1.25, lastScale <= maxSafeScale {
            if abs(displayScale - lastScale) <= 0.12 ||
               (displayScale <= lastScale && lastScale - displayScale <= 0.32) {
                return DynamicMetalFXScaleResult(scale: lastScale, updatedLastScale: lastScale)
            }
        }
        return DynamicMetalFXScaleResult(scale: rounded, updatedLastScale: rounded)
    }

    static func formatScaleFactor(_ factor: Double) -> String {
        let rounded = (factor * 100.0).rounded() / 100.0
        if abs(rounded - rounded.rounded()) < 0.01 { return "\(Int(rounded.rounded()))×" }
        if abs(rounded * 10 - (rounded * 10).rounded()) < 0.05 { return String(format: "%.1f×", rounded) }
        return String(format: "%.2f×", rounded)
    }

    // MARK: - Filter Graph Planning

    static func isFilterFailedOrBypassed(_ metadata: [String: String]) -> Bool {
        guard let st = metadata["state"], !st.isEmpty else { return false }
        return st == "unsupported-or-model-unavailable"
            || st == "error-bypass"
            || st == "degraded"
            || st == "degraded-finished"
            || st.hasPrefix("bypassed")
    }

    static func describeFilterState(_ metadata: [String: String], paused: Bool) -> String {
        switch metadata["state"] ?? "warming" {
        case "active": return paused ? "Paused · ready" : "Active"
        case "duplicate-hold": return paused ? "Paused · ready" : "Active · static hold"
        case "warming": return "Warming model"
        case "seek-preroll": return "Seeking · preparing source frames"
        case "backstep-preroll": return "Stepping · holding source"
        case "switching-source": return "Switching model · source playback"
        case "finished": return "Finished"
        case "scene-cut-hold": return "Scene cut · holding source"
        case "degraded", "degraded-finished": return "Degraded · processing too slow"
        case "unsupported-or-model-unavailable": return "Unavailable · dimensions or system model"
        case "error-bypass":
            let code = metadata["error_code"] ?? "?"
            let stage = metadata["error_stage"] ?? "unknown"
            let reason = metadata["error_reason"] ?? "unknown"
            return "Error · \(stage) / \(reason) [\(code)] · source playback restored"
        default: return "Bypassed · unsupported input"
        }
    }

    static func buildPlan(_ input: FilterPlanInput) -> FilterPlanOutput {
        let srMode = normalizedSRMode(input.sr)
        var filters: [String] = []
        var shaders: [String] = []
        if input.isDolbyVision && !input.dolbyVisionMapping {
            filters.append("@iive-dovi-base:format=dolbyvision=no")
        }
        let disabled = !input.master || input.fallback
        let allowAppleHDRFI = !input.sdr && input.fi == "apple" && input.appleFIHDRSupported
        let allowRIFEHDRFI = !input.sdr && input.fi == "rife" && input.appleFIHDRSupported
        let isGLSLSR = srMode == "fsrcnnx8" || srMode == "fsrcnnx16" || isAnimeSRMode(srMode)
        let glslSRColorAllowed = isGLSLSR && (!input.isDolbyVision || input.isDolbyVisionProfile8)
        let allowHDRSR = !input.sdr && (((srMode == "metalfx" || srMode == "anime_neural" || srMode.hasPrefix("fsrcnnx_metal")) && input.hdrSRColorSupported) || glslSRColorAllowed)
        let base = disabled ? (input.fallback ? "Degraded · Retry to restore" : "Off") : !input.loaded ? "Waiting for video" : !input.hasMotionVideo ? "Not applicable · no video" : (!input.sdr && !allowAppleHDRFI && !allowRIFEHDRFI && !allowHDRSR) ? "Bypassed · HDR or unknown color metadata" : nil

        var nextFiStatus = input.fi == "off" ? "Off" : (!input.sdr && !allowAppleHDRFI && !allowRIFEHDRFI ? "Bypassed · HDR or unknown color metadata" : (base ?? "Warming"))
        var nextSrStatus = srMode == "off" ? "Off" : (!input.sdr && !allowHDRSR ? "Bypassed · HDR or unknown color metadata" : (base ?? "Warming"))
        var nextPreScaleLabel = ""
        var nextPreFPSLabel = ""
        var nextSRActive = false
        var nextFIActive = false
        var nextFIDisplayTag = ""
        var nextRifeDRBAStrength = 0.0
        var nextSRScaleEligible = input.prevSRScaleEligible
        var nextLastDynamicMetalFXScale = input.prevLastDynamicMetalFXScale
        let fallbackOption = input.automatic ? "yes" : "no"

        if base == nil {
            let containerFPS = input.containerFPS
            let rawW = input.rawWidth
            let rawH = input.rawHeight
            let containerShortSide = (rawW > 0 && rawH > 0) ? min(rawW, rawH) : rawH
            let canonicalPath = input.path.hasPrefix("/") ? URL(fileURLWithPath: input.path).standardizedFileURL.path : ""
            let matchedProfile: EffectiveSourceProfile? = {
                guard input.autoDownsampleLowEffectiveSource,
                      let prof = input.effectiveSourceProfile,
                      !canonicalPath.isEmpty,
                      prof.path == canonicalPath,
                      prof.containerWidth == Int(rawW.rounded()),
                      prof.containerHeight == Int(rawH.rounded()) else { return nil }
                return prof
            }()

            let preScaleDims: (width: Int, height: Int)? = (srMode != "off") ? matchedProfile?.downsampledDimensions : nil
            let effectiveW = preScaleDims.map { Double($0.width) } ?? rawW
            let effectiveH = preScaleDims.map { Double($0.height) } ?? rawH
            let sourceHeight = (effectiveW > 0 && effectiveH > 0) ? min(effectiveW, effectiveH) : containerShortSide
            let sourcePixels = effectiveW * effectiveH

            // Zero-copy native pre-decimation inside vf_iive_apple / vf_iive_rife supports both 8-bit SDR and 10-bit HDR10 P010.
            let isAnimeContext = input.isAnimeSource || isAnyAnimeSRMode(srMode) || input.animeAdaptiveDecimation
            let is24pAnimeAdaptive = isAnimeContext && (matchedProfile?.fpsMode == .adaptiveDecimate && containerFPS >= 23.0 && containerFPS <= 25.5)
            let preFPSExpr: String? = (input.fi != "off" && input.deinterlaceMode == "no" && !is24pAnimeAdaptive) ? matchedProfile?.fpsFilterExpression : nil
            let autoAnimeDecimate = isAnyAnimeSRMode(srMode) || (input.isAnimeSource && input.autoEnhancementProfile)
            let useAnimeAdaptiveDecimation = input.fi != "off" && input.deinterlaceMode == "no" && containerFPS > 0 && containerFPS <= 31.0 &&
                (input.animeAdaptiveDecimation || is24pAnimeAdaptive || (preFPSExpr == nil && autoAnimeDecimate))
            let preDecimateMode: Int = (preFPSExpr != nil) ? ((matchedProfile?.hasLargeOverlayMotion == true) ? 2 : 1) : (useAnimeAdaptiveDecimation ? 3 : 0)
            let preMaxDrop: Int = {
                if useAnimeAdaptiveDecimation { return 3 }
                guard preFPSExpr != nil, let eff = matchedProfile?.effectiveFPS, containerFPS > 0 else { return 4 }
                return min(14, max(4, Int(ceil((containerFPS / max(5.0, eff)) * 1.6))))
            }()
            let fps = (preFPSExpr != nil ? matchedProfile?.effectiveFPS : nil) ?? containerFPS
            let preScaleTag: String? = preScaleDims.map { dims in
                let effShort = min(dims.width, dims.height)
                return "Pre-downscaled \(Int(containerShortSide.rounded()))p→\(effShort)p (2× → \(effShort * 2)p)"
            }
            let preFPSTag: String? = (preFPSExpr != nil && matchedProfile?.effectiveFPS != nil)
                ? String(format: "Pre-decimated %.3g→%.3g fps", containerFPS, fps)
                : nil

            let effectiveRifeFactor = input.effectiveRifeFactor
            let effectiveRifeTargetFPS: Int = {
                if input.targetFPS == 4 {
                    guard fps > 0 else { return effectiveRifeFactor == 4 ? 96 : 48 }
                    return min(120, max(16, Int((fps * Double(effectiveRifeFactor)).rounded())))
                }
                if input.targetFPS == 0 {
                    guard fps > 0 else { return 48 }
                    let cap = min(120, max(60, Int((input.fiMaximumFPS * 2.0).rounded())))
                    return min(cap, max(16, Int((fps * 2.0).rounded())))
                }
                if preFPSExpr != nil, fps > 0 {
                    return min(input.targetFPS, max(16, Int((fps * 2.0).rounded())))
                }
                return input.targetFPS
            }()

            let fiWithinFPS = fps <= input.fiMaximumFPS + 0.01
            let fiWithinHeight = input.fiMaximumHeight == 0 || sourceHeight <= input.fiMaximumHeight
            let fiWithinLimits = fiWithinFPS && fiWithinHeight
            var rifeScheduled = false
            var fiScheduled = false
            var fiFilterToInsert: String? = nil

            if input.fi != "off" && input.deinterlaceMode != "no" {
                nextFiStatus = "Bypassed · deinterlacing active"
            } else if input.fi != "off" && input.rifeStage == .off {
                nextFiStatus = "Dynamic protection · interpolation off · Retry to restore"
            } else if input.fi != "off" && !fiWithinLimits {
                nextFiStatus = !fiWithinFPS
                    ? "Bypassed · source exceeds \(Int(input.fiMaximumFPS)) fps limit"
                    : "Bypassed · source exceeds \(Int(input.fiMaximumHeight))p limit"
            } else if input.fi == "rife", fps > 0, fps >= Double(effectiveRifeTargetFPS) - 0.05 {
                nextFiStatus = String(format: "Bypassed · already %.3g fps", fps)
            } else if input.fi == "rife" && !input.sdr && !allowRIFEHDRFI {
                nextFiStatus = "Bypassed · RIFE requires SDR or HDR10"
            } else if input.fi == "rife", fps > 0, fps < Double(effectiveRifeTargetFPS) {
                rifeScheduled = true
                fiScheduled = true
                let effectiveTier = input.effectiveRifeTier
                let rifeFactorArg: String = {
                    if useAnimeAdaptiveDecimation { return "cadence" }
                    if input.targetFPS == 4 { return effectiveRifeFactor == 4 ? "4x" : "2x" }
                    if input.targetFPS == 0 || preFPSExpr != nil { return "2x" }
                    return "auto"
                }()
                let useRifeDRBA: Bool = {
                    switch input.rifeDRBAMode {
                    case "on": return true
                    case "off": return false
                    default: return isAnyAnimeSRMode(srMode) || (input.isAnimeSource && (input.autoEnhancementProfile || useAnimeAdaptiveDecimation))
                    }
                }()
                nextRifeDRBAStrength = useRifeDRBA ? 0.85 : 0.0
                let decimateArg = preDecimateMode > 0 ? ":pre_decimate=\(preDecimateMode):max_drop=\(preMaxDrop)" : ""
                // DRBA strength is applied live via vf-command iive-rife drba so Auto/On/Off toggles never rebuild the filter graph.
                fiFilterToInsert = "@iive-rife:iive-rife=fps=\(effectiveRifeTargetFPS):factor=\(rifeFactorArg):tier=\(effectiveTier)\(decimateArg):fallback=\(fallbackOption)"
                let is4x = (input.targetFPS == 4 && effectiveRifeFactor == 4 && abs(Double(effectiveRifeTargetFPS) - fps * 4.0) < 1.2)
                let is2x = !is4x && (input.targetFPS == 0 || input.targetFPS == 4 || preFPSExpr != nil || abs(Double(effectiveRifeTargetFPS) - fps * 2.0) < 0.6)
                let cadenceSuffix = is4x ? " (4×)" : (is2x ? " (2×)" : "")
                let hdrSuffix = allowRIFEHDRFI ? " · HDR10 P010" : ""
                let animeSuffix = useAnimeAdaptiveDecimation ? " · Anime Decimate" : ""
                let drbaSuffix = useRifeDRBA ? " · DRBA" : ""
                let rifeBase = input.rifeMeta["state"] == "switching-source" ? describeFilterState(input.rifeMeta, paused: input.paused) :
                    input.rifeMeta["requested_tier"] == effectiveTier ? describeFilterState(input.rifeMeta, paused: input.paused) : "Warming model"
                nextFiStatus = rifeBase + String(format: " · %.3g → %d fps%@%@%@%@", fps, effectiveRifeTargetFPS, cadenceSuffix, hdrSuffix, animeSuffix, drbaSuffix)
                if input.rifeStage == .x2 {
                    nextFiStatus += " · Dynamic → 2×"
                    nextFIDisplayTag = allowRIFEHDRFI ? "RIFE HDR↓2×" : "RIFE↓2×"
                } else if input.rifeStage == .balanced {
                    nextFiStatus += " · Dynamic → Balanced"
                    nextFIDisplayTag = allowRIFEHDRFI ? "RIFE HDR↓Bal" : "RIFE↓Bal"
                } else if input.rifeStage == .fast {
                    nextFiStatus += " · Dynamic → Fast"
                    nextFIDisplayTag = allowRIFEHDRFI ? "RIFE HDR↓Fast" : "RIFE↓Fast"
                } else {
                    let prefix = allowRIFEHDRFI ? (useRifeDRBA ? "RIFE HDR DRBA" : "RIFE HDR") : (useRifeDRBA ? "RIFE DRBA" : "RIFE")
                    nextFIDisplayTag = is4x ? "\(prefix) 4×" : (is2x ? "\(prefix) 2×" : "\(prefix) \(effectiveRifeTargetFPS)")
                }
                if input.rifeMeta["state"] == "active", let inputPath = input.rifeMeta["input_path"] {
                    nextFiStatus += allowRIFEHDRFI ? " · Metal P010" : (inputPath == "nv12-metal" ? (input.rifeMeta["output_path"] == "nv12-metal" ? " · Metal NV12" : " · NV12 → Metal") : " · BGRA")
                }
            } else if input.fi == "apple", input.appleFISupported, fps > 0, fps <= 60.01 {
                fiScheduled = true
                let effectiveAppleFactor = (fps > 30.01) ? 2 : input.effectiveAppleFactorRequested
                let baseQuality = input.effectiveAppleFIQuality
                let effectiveQuality = ((allowAppleHDRFI || useAnimeAdaptiveDecimation) && baseQuality == "low_latency") ? "normal" : baseQuality
                let appleMaxFPS = (preFPSExpr != nil || useAnimeAdaptiveDecimation) ? Int((fps * Double(effectiveAppleFactor)).rounded()) : 0
                let maxFPSArg = appleMaxFPS > 0 ? ":max_fps=\(appleMaxFPS)" : ""
                let decimateArg = preDecimateMode > 0 ? ":pre_decimate=\(preDecimateMode):max_drop=\(preMaxDrop)" : ""
                fiFilterToInsert = "@iive-fi:iive-apple=mode=fi:factor=\(effectiveAppleFactor)x:quality=\(effectiveQuality)\(maxFPSArg)\(decimateArg):fallback=\(fallbackOption)"
                let qualityLabel = effectiveQuality == "quality" ? " · FRC Quality" : (effectiveQuality == "normal" ? " · FRC Normal" : "")
                let hdrSuffix = allowAppleHDRFI ? " · HDR10 P010" : ""
                let animeSuffix = useAnimeAdaptiveDecimation ? " · Anime Decimate" : ""
                nextFiStatus = describeFilterState(input.fiMeta, paused: input.paused) + String(format: " · %.3g → %.3g fps (%d×)%@%@%@", fps, fps * Double(effectiveAppleFactor), effectiveAppleFactor, qualityLabel, hdrSuffix, animeSuffix)
                if input.rifeStage == .x2 {
                    nextFiStatus += " · Dynamic → 2×"
                    nextFIDisplayTag = allowAppleHDRFI ? "Apple HDR↓2×" : "Apple↓2×"
                } else if input.rifeStage == .fast {
                    nextFiStatus += allowAppleHDRFI ? " · Dynamic → FRC Normal" : " · Dynamic → Low Latency"
                    nextFIDisplayTag = allowAppleHDRFI ? "Apple HDR↓N" : "Apple↓LL"
                } else if allowAppleHDRFI {
                    let qShort = effectiveQuality == "quality" ? " HQ" : ""
                    nextFIDisplayTag = "Apple HDR\(qShort) \(effectiveAppleFactor)×"
                } else {
                    let qShort = effectiveQuality == "quality" ? " HQ" : (effectiveQuality == "normal" ? " FRC" : "")
                    nextFIDisplayTag = "Apple\(qShort) \(effectiveAppleFactor)×"
                }
            } else if input.fi != "off" {
                nextFiStatus = "Unavailable for this source / target"
            }

            let scaleFactorForPreDown = (preScaleDims != nil && containerShortSide > 0) ? (sourceHeight / containerShortSide) : 1.0
            let w = max(1, input.rawDW * scaleFactorForPreDown)
            let h = max(1, input.rawDH * scaleFactorForPreDown)
            let scale = min((input.viewportWidth ?? w) / w, (input.viewportHeight ?? h) / h)
            let minimumScale = srMode.hasPrefix("fsrcnnx") && !srMode.contains("metal") ? max(1.3, input.srMinimumScale) : input.srMinimumScale
            // Anime SR (CfL chroma + Pass 1 edge AA/line restoration) improves 720p/1080p even at 1:1;
            // Pass 2 2x upscale self-gates via shader //!WHEN whenever OUTPUT > LUMA.
            nextSRScaleEligible = isAnyAnimeSRMode(srMode) || (input.srCompare && input.supportsSRComparison) || preScaleDims != nil || (scale > (nextSRScaleEligible ? max(srMode.hasPrefix("fsrcnnx") && !srMode.contains("metal") ? 1.3 : 1.01, minimumScale - 0.1) : minimumScale))
            let srWithinLimits = input.srMaximumHeight == 0 || sourceHeight <= input.srMaximumHeight
            var srScheduled = false
            var srFilterToInsert: String? = nil
            var usesInternalFSRPreScale = false
            let isHDRCapableSR = ((srMode == "metalfx" || srMode == "anime_neural" || srMode.hasPrefix("fsrcnnx_metal")) && input.hdrSRColorSupported) || glslSRColorAllowed
            let dv8Arg = input.isDolbyVisionProfile8 ? ":dv8=yes" : ""

            if srMode != "off" && !input.sdr && !isHDRCapableSR {
                nextSrStatus = "Bypassed · HDR requires MetalFX/FSRCNNX/GLSL/Anime SR"
            } else if srMode != "off" && !srWithinLimits {
                nextSrStatus = "Bypassed · source exceeds super resolution limit"
            } else if srMode != "off" && !nextSRScaleEligible {
                nextSrStatus = "Bypassed · below upscaling threshold"
            } else if srMode == "apple" && !input.nativeSRColorSupported {
                nextSrStatus = "Bypassed · Apple SR requires BT.709 / BT.1886 SDR"
            } else if srMode.hasPrefix("fsrcnnx_metal") && !input.metalSRColorSupported && !input.hdrSRColorSupported {
                nextSrStatus = "Bypassed · Metal SR requires SDR or HDR10/DV8"
            } else if input.automatic && rifeScheduled && srMode.hasPrefix("fsrcnnx_metal") && !input.srCompare && sourcePixels >= 1920 * 1080 &&
                !(AppleSiliconHeadroom.current.supportsConcurrent1080pFastRIFEAndSR && srMode == "fsrcnnx_metal8" && ["fast", "balanced"].contains(input.effectiveRifeTier) && effectiveRifeTargetFPS <= 60 && sourcePixels <= 1920 * 1080) {
                nextSrStatus = "Bypassed · 1080p+ RIFE \(effectiveRifeTargetFPS)fps budget guard"
            } else if srMode.hasPrefix("fsrcnnx_metal") {
                srScheduled = true
                let is16 = srMode == "fsrcnnx_metal16"
                let model = is16 ? "quality" : "fast"
                let initialSplit = input.srCompare ? String(format: "%.3f", input.srSplitRatio) : "0.0"
                if let dims = preScaleDims {
                    usesInternalFSRPreScale = true
                    srFilterToInsert = "@iive-sr:iive-fsrcnnx=tier=\(model):split=\(initialSplit):pre_w=\(dims.width):pre_h=\(dims.height)\(dv8Arg):fallback=\(fallbackOption)"
                } else {
                    srFilterToInsert = "@iive-sr:iive-fsrcnnx=tier=\(model):split=\(initialSplit)\(dv8Arg):fallback=\(fallbackOption)"
                }
                let backend = is16 ? "fsrcnnx16-mpsgraph" : "fsrcnnx8-mpsgraph"
                let hdrTag = input.isDolbyVisionProfile8 ? " · DV8 P010" : (input.appleFIHDRSupported ? " · HDR10 P010" : "")
                let baseStatus = input.srMeta["backend"] == backend ? describeFilterState(input.srMeta, paused: input.paused) + " · MPSGraph 2×\(hdrTag)" : "Warming native FSRCNNX"
                nextSrStatus = input.srCompare ? baseStatus + " · Split Compare" : baseStatus
            } else if input.shaderFailed && srMode.hasPrefix("fsrcnnx") && !srMode.contains("metal") {
                nextSrStatus = "Disabled · shader execution not confirmed; Retry"
            } else if srMode == "apple" {
                let supported = input.appleSRScales.filter { $0 > 1 }.sorted()
                let chosenFactor: Double?
                if preScaleDims != nil || !input.dynamicSRScale {
                    chosenFactor = supported.first(where: { abs($0 - 2.0) < 0.05 }) ?? (supported.first(where: { $0 >= scale }) ?? supported.last)
                } else {
                    chosenFactor = supported.first(where: { $0 >= scale }) ?? supported.last
                }
                if let factor = chosenFactor {
                    srScheduled = true
                    srFilterToInsert = "@iive-sr:iive-apple=mode=sr:scale=\(factor):fallback=\(fallbackOption)"
                    nextSrStatus = describeFilterState(input.srMeta, paused: input.paused) + " · \(formatScaleFactor(factor))"
                } else {
                    nextSrStatus = "Unavailable · no supported scale for source"
                }
            } else if srMode == "metalfx" {
                srScheduled = true
                let scaleRes = resolveDynamicMetalFXScale(
                    dynamicSRScale: input.dynamicSRScale,
                    displayScale: scale,
                    sourceWidth: w,
                    sourceHeight: h,
                    preScaled: preScaleDims != nil,
                    lastScale: nextLastDynamicMetalFXScale
                )
                nextLastDynamicMetalFXScale = scaleRes.updatedLastScale
                let initialSplit = input.srCompare ? String(format: "%.3f", input.srSplitRatio) : "0.0"
                srFilterToInsert = "@iive-sr:iive-apple=mode=metalfx:scale=\(String(format: "%.2f", scaleRes.scale)):split=\(initialSplit)\(dv8Arg):fallback=\(fallbackOption)"
                let hdrTag = input.isDolbyVisionProfile8 ? " · DV8 P010" : (input.appleFIHDRSupported ? " · HDR10 P010" : "")
                let splitTag = input.srCompare ? " · Split Compare" : ""
                nextSrStatus = describeFilterState(input.srMeta, paused: input.paused) + " · MetalFX \(formatScaleFactor(scaleRes.scale))\(hdrTag)\(splitTag)"
            } else if srMode == "anime_neural" {
                srScheduled = true
                let initialSplit = input.srCompare ? String(format: "%.3f", input.srSplitRatio) : "0.0"
                srFilterToInsert = "@iive-sr:iive-apple=mode=animesr:split=\(initialSplit)\(dv8Arg):fallback=\(fallbackOption)"
                let hdrTag = input.isDolbyVisionProfile8 ? " · DV8 P010" : (input.appleFIHDRSupported ? " · HDR10 P010" : "")
                let splitTag = input.srCompare ? " · Split Compare" : ""
                let backend = input.srMeta["backend"] ?? ""
                let baseStatus = ["apple-animesr-ane", "apple-animesr-ane-hdr"].contains(backend)
                    ? describeFilterState(input.srMeta, paused: input.paused) + " · Anime Neural 2× ANE\(hdrTag)"
                    : "Warming Anime Neural ANE"
                nextSrStatus = baseStatus + splitTag
            } else if srMode == "anime_fidelity" {
                let cfl = resolveShaderPath(named: "IIVE_CfL_Chroma")
                let luma = resolveShaderPath(named: "IIVE_Anime_Fidelity_x2")
                if let cfl { shaders.append(cfl) }
                if let luma { shaders.append(luma) }
                srScheduled = luma != nil
                let hdrTag = input.isHDRSource ? " · 16-bit HDR" : ""
                let cflTag = cfl != nil ? " + CfL" : ""
                let splitTag = input.srCompare ? " · Split Compare" : ""
                nextSrStatus = luma == nil ? "Error · Anime Fidelity shader missing" : "Active · Anime Fidelity 2×\(cflTag)\(hdrTag)\(splitTag)"
            } else if srMode == "anime_restoration" {
                let cfl = resolveShaderPath(named: "IIVE_CfL_Chroma")
                let needsAnimeDeblock = (sourceHeight > 0 && sourceHeight <= 576)
                    || (input.videoBitrate > 0 && input.videoBitrate < 4_500_000)
                    || (input.sourceBitDepth < 10 && sourceHeight > 0 && sourceHeight <= 720)
                let deblock = needsAnimeDeblock ? resolveShaderPath(named: "IIVE_Anime_Deblock") : nil
                let luma = resolveShaderPath(named: "IIVE_Anime_LineArt_x2")
                let useBilateralForAnime = input.sdr && !input.isHDRSource && input.sdrEDRBoostEngine == "neural" && input.bilateralModelAvailable
                let color = (!input.isHDRSource && !useBilateralForAnime) ? resolveShaderPath(named: "IIVE_Anime_Color_Restore") : nil
                if let cfl { shaders.append(cfl) }
                if let deblock { shaders.append(deblock) }
                if let luma { shaders.append(luma) }
                if let color { shaders.append(color) }
                srScheduled = luma != nil
                let hdrTag = input.isHDRSource ? " · 16-bit HDR" : ""
                let cflTag = cfl != nil ? " + CfL" : ""
                let deblockTag = deblock != nil ? " + Deblock" : ""
                let colorTag = useBilateralForAnime ? " + Color ANE" : (color != nil ? " + Color" : "")
                let splitTag = input.srCompare ? " · Split Compare" : ""
                nextSrStatus = luma == nil ? "Error · Anime Restoration shader missing" : "Active · Anime Restoration 2×\(cflTag)\(deblockTag)\(colorTag)\(hdrTag)\(splitTag)"
            } else if srMode.hasPrefix("fsrcnnx") {
                if srMode.contains("metal") {
                    nextSrStatus = "Bypassed · no upscaling needed"
                } else {
                    let name = srMode == "fsrcnnx16" ? "FSRCNNX_x2_16-0-4-1" : "FSRCNNX_x2_8-0-4-1"
                    if let path = Bundle.main.url(forResource: name, withExtension: "glsl", subdirectory: "Shaders")?.path {
                        shaders = [path]
                    }
                    srScheduled = !shaders.isEmpty
                    let hdrTag = input.isHDRSource ? " · 16-bit HDR" : ""
                    nextSrStatus = shaders.isEmpty ? "Error · shader resource missing" : input.voPassesDescription.contains(srMode == "fsrcnnx16" ? "IIVE FSRCNNX 16 / aggregation" : "IIVE FSRCNNX 8 / aggregation") ? "Active · GPU pass confirmed\(hdrTag)" : "Verifying GPU shader execution\(hdrTag)"
                }
            }

            let useBilateralEngine = input.sdr && !input.isHDRSource && input.sdrEDRBoostEngine == "neural" && input.bilateralModelAvailable
            let wantBilateralHDR = useBilateralEngine && input.sdrEDRHighlightBoost
            let wantBilateralAnime = useBilateralEngine && (srMode == "anime_restoration" || srMode == "anime_neural")

            if input.sdr && !input.isHDRSource && input.sdrEDRHighlightBoost && !wantBilateralHDR,
               let edrBoost = resolveShaderPath(named: "IIVE_EDR_Highlight_Boost") {
                shaders.append(edrBoost)
            }

            let fusedSRArg: String? = (fiScheduled && !rifeScheduled && srScheduled && preScaleDims == nil) ? {
                switch srMode {
                case "metalfx": return "metalfx"
                case "fsrcnnx_metal8": return "fsrcnnx8"
                case "fsrcnnx_metal16": return "fsrcnnx16"
                default: return nil
                }
            }() : nil
            let fiHealthy = fiScheduled && !isFilterFailedOrBypassed(rifeScheduled ? input.rifeMeta : input.fiMeta)
            let srHealthy = srScheduled && (fusedSRArg != nil ? fiHealthy : (srFilterToInsert == nil || !isFilterFailedOrBypassed(input.srMeta)))
            nextSRActive = srHealthy
            nextFIActive = fiHealthy
            if !fiHealthy { nextFIDisplayTag = "" }
            if srScheduled, let dims = preScaleDims {
                if !usesInternalFSRPreScale {
                    filters.append("@iive-pre-scale:format=w=\(dims.width):h=\(dims.height):convert=yes")
                }
                nextPreScaleLabel = "\(min(dims.width, dims.height))p"
                if let preScaleTag { nextSrStatus += " · \(preScaleTag)" }
            }
            if fiScheduled, preDecimateMode > 0 {
                if useAnimeAdaptiveDecimation {
                    let labelPrefix = (input.isAnimeSource || isAnyAnimeSRMode(srMode)) ? "Anime" : "Cadence"
                    if is24pAnimeAdaptive, let eff = matchedProfile?.effectiveFPS {
                        nextPreFPSLabel = String(format: "\(labelPrefix) %.3g", eff)
                    } else {
                        nextPreFPSLabel = labelPrefix
                    }
                } else {
                    nextPreFPSLabel = String(format: "%.3gfps", fps)
                }
                if let preFPSTag { nextFiStatus += " · \(preFPSTag) (Zero-Copy)" }
            }
            if let fusedSRArg, let baseFI = fiFilterToInsert {
                let splitArg = input.srCompare ? String(format: "%.3f", input.srSplitRatio) : "0.0"
                let fusedScale: Double
                if fusedSRArg == "metalfx" {
                    let scaleRes = resolveDynamicMetalFXScale(
                        dynamicSRScale: input.dynamicSRScale,
                        displayScale: scale,
                        sourceWidth: w,
                        sourceHeight: h,
                        preScaled: preScaleDims != nil,
                        lastScale: nextLastDynamicMetalFXScale
                    )
                    nextLastDynamicMetalFXScale = scaleRes.updatedLastScale
                    fusedScale = scaleRes.scale
                } else {
                    fusedScale = 2.0
                }
                filters.append("\(baseFI):sr=\(fusedSRArg):scale=\(String(format: "%.2f", fusedScale)):split=\(splitArg)")
                let fusedState = describeFilterState(input.fiMeta, paused: input.paused)
                let hdrTag = input.appleFIHDRSupported ? " · HDR10 P010" : ""
                let splitTag = input.srCompare ? " · Split Compare" : ""
                nextSrStatus = fusedState + (fusedSRArg == "metalfx" ? " · Fused MetalFX \(formatScaleFactor(fusedScale))\(hdrTag)\(splitTag)" : " · Fused MPSGraph 2×\(hdrTag)\(splitTag)")
            } else {
                if srMode == "anime_neural", let srFilterToInsert {
                    // Run ANE neural SR at native source FPS (24/30fps) BEFORE frame interpolation
                    // so ANE never processes 2x/4x interpolated frames and pipelines in parallel with GPU FI.
                    filters.append(srFilterToInsert)
                    if let fiFilterToInsert {
                        filters.append(fiFilterToInsert)
                    }
                } else {
                    if let fiFilterToInsert {
                        let fiSplitSuffix = (!srScheduled && input.srCompare) ? ":split=\(String(format: "%.3f", input.srSplitRatio))" : ""
                        filters.append(fiFilterToInsert + fiSplitSuffix)
                    }
                    if let srFilterToInsert { filters.append(srFilterToInsert) }
                }
            }
            if wantBilateralHDR || wantBilateralAnime {
                let colorMode = (wantBilateralHDR && wantBilateralAnime) ? "both" : (wantBilateralHDR ? "hdr" : "anime")
                let colorSplit = input.srCompare ? String(format: "%.3f", input.srSplitRatio) : "0.0"
                let strArg = String(format: "%.2f", max(0.0, min(1.5, input.sdrEDRBoostStrength)))
                let baseArg = String(format: "%.1f", max(60.0, min(300.0, input.sdrEDRBaseNits)))
                let peakArg = String(format: "%.1f", max(input.sdrEDRBaseNits + 20.0, min(2000.0, input.sdrEDRPeakNits)))
                filters.append("@iive-color:iive-apple=mode=bilateral:color_mode=\(colorMode):strength=\(strArg):base_nits=\(baseArg):peak_nits=\(peakArg):split=\(colorSplit):fallback=\(fallbackOption)")
            }
        }

        return FilterPlanOutput(
            filters: filters,
            shaders: shaders,
            fiStatus: nextFiStatus,
            srStatus: nextSrStatus,
            preScaleActiveLabel: nextPreScaleLabel,
            preFPSActiveLabel: nextPreFPSLabel,
            srEffectActive: nextSRActive,
            fiEffectActive: nextFIActive,
            activeFIDisplayTag: nextFIDisplayTag,
            rifeDRBAStrength: nextRifeDRBAStrength,
            nextSRScaleEligible: nextSRScaleEligible,
            nextLastDynamicMetalFXScale: nextLastDynamicMetalFXScale
        )
    }

    // MARK: - Offline Export Filter Assembly

    struct ExportFilterPlanInput: Sendable {
        let master: Bool
        let sr: String
        let activeAppliedFilters: [String]
        let activeAppliedShaders: [String]
        let lastAppliedRifeDRBA: Double
        let rawWidth: Int
        let rawHeight: Int
        let sdr: Bool
        let appleFIHDRSupported: Bool
        let hdrSRColorSupported: Bool
        let isDolbyVisionProfile8: Bool
    }

    static func canExportAnimeRestorationViaANE(
        rawWidth: Int,
        rawHeight: Int,
        sdr: Bool,
        hdrSRColorSupported: Bool,
        isDolbyVisionProfile8: Bool
    ) -> Bool {
        !isDolbyVisionProfile8 && rawWidth >= 64 && rawWidth <= 1920 && rawHeight >= 64 && rawHeight <= 1080 && (sdr || hdrSRColorSupported)
    }

    static func buildExportableFilters(_ input: ExportFilterPlanInput) -> [String] {
        // Reuse the active enhancement filter chain, forcing split=0 and fallback=no so offline encoding never silently degrades.
        var result = input.activeAppliedFilters.map { filter -> String in
            var out = filter
            let isIIVE = out.contains("iive-fsrcnnx") || out.contains("iive-apple") || out.contains("iive-rife")
            if isIIVE {
                out = out.replacingOccurrences(of: #"split=[0-9.]+"#, with: "split=0.0", options: .regularExpression)
                if out.contains("iive-rife") && input.lastAppliedRifeDRBA > 0.001 && !out.contains("drba=") {
                    out += String(format: ":drba=%.2f", input.lastAppliedRifeDRBA)
                }
                if out.range(of: #"fallback=(yes|no|1|0)"#, options: .regularExpression) != nil {
                    out = out.replacingOccurrences(of: #"fallback=(yes|no|1|0)"#, with: "fallback=no", options: .regularExpression)
                } else {
                    out += ":fallback=no"
                }
            }
            return out
        }
        // Offline mpv --o encoding does not execute vo_gpu GLSL user shaders; map active GLSL SR/Anime shaders
        // to their native Metal/ANE SR equivalent (and SDR old-anime color restore) so export matches preview.
        let hasNativeSR = result.contains { $0.contains("iive-fsrcnnx") || $0.contains("mode=sr") || $0.contains("mode=metalfx") || $0.contains("mode=animesr") || $0.contains(":sr=") }
        let normSR = normalizedSRMode(input.sr)
        if input.master && !input.activeAppliedShaders.isEmpty && !hasNativeSR {
            let dv8Arg = input.isDolbyVisionProfile8 ? ":dv8=yes" : ""
            let canANE = canExportAnimeRestorationViaANE(
                rawWidth: input.rawWidth,
                rawHeight: input.rawHeight,
                sdr: input.sdr,
                hdrSRColorSupported: input.hdrSRColorSupported,
                isDolbyVisionProfile8: input.isDolbyVisionProfile8
            )
            switch normSR {
            case "anime_restoration", "anime_lineart":
                if canANE {
                    result.append("@iive-sr:iive-apple=mode=animesr:split=0.0:fallback=no")
                } else if input.sdr || input.appleFIHDRSupported || input.isDolbyVisionProfile8 {
                    result.append("@iive-sr:iive-fsrcnnx=tier=quality:split=0.0\(dv8Arg):fallback=no")
                } else {
                    result.append("@iive-sr:iive-apple=mode=metalfx:scale=2.0:split=0.0:fallback=no")
                }
            case "anime_fidelity", "fsrcnnx16":
                if input.sdr || input.appleFIHDRSupported || input.isDolbyVisionProfile8 {
                    result.append("@iive-sr:iive-fsrcnnx=tier=quality:split=0.0\(dv8Arg):fallback=no")
                } else {
                    result.append("@iive-sr:iive-apple=mode=metalfx:scale=2.0:split=0.0:fallback=no")
                }
            case "fsrcnnx8":
                if input.sdr || input.appleFIHDRSupported || input.isDolbyVisionProfile8 {
                    result.append("@iive-sr:iive-fsrcnnx=tier=fast:split=0.0\(dv8Arg):fallback=no")
                } else {
                    result.append("@iive-sr:iive-apple=mode=metalfx:scale=2.0:split=0.0:fallback=no")
                }
            default:
                break
            }
            if input.sdr && input.activeAppliedShaders.contains(where: { $0.contains("IIVE_Anime_Color_Restore") }) && !result.contains(where: { $0.contains("mode=bilateral") }) {
                result.append("@iive-color:lavfi=[eq=saturation=1.06:contrast=1.02]")
            }
        }
        return result
    }
}

/// Lightweight, zero-dependency cel-art vs. photographic frame analyzer.
/// Evaluates downscaled 320x180 keyframes using five orthogonal visual cues:
///   1. Flat cel-shading fraction (near-zero Sobel luma gradient)
///   2. Edge bimodality (sharp ink contours vs. continuous photographic micro-texture)
///   3. Local RGB neighbor smoothness (quantized cel fills vs. sensor noise / natural gradients)
///   4. Connected dark-stroke valley ratio (1–2px dark ink lines vs. photographic step edges/specks)
///   5. Quantized 512-bin RGB palette entropy (curated cel palette vs. continuous natural gamut)
/// Returns a calibrated score in [-1.0, +1.0] (+1.0 = strong 2D cel animation, -1.0 = live-action).
enum AnimeVisualClassifier {
    static func score(image: CGImage) -> Double? {
        let w = 320
        let h = 180
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * h)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &rgba,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let pixelCount = w * h
        var luma = [Float](repeating: 0, count: pixelCount)
        var paletteHist = [Int](repeating: 0, count: 512)
        var lumaSum: Double = 0
        var lumaSqSum: Double = 0
        for i in 0..<pixelCount {
            let base = i * 4
            let r8 = rgba[base]
            let g8 = rgba[base + 1]
            let b8 = rgba[base + 2]
            let r = Float(r8) * (1.0 / 255.0)
            let g = Float(g8) * (1.0 / 255.0)
            let b = Float(b8) * (1.0 / 255.0)
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            luma[i] = y
            let yd = Double(y)
            lumaSum += yd
            lumaSqSum += yd * yd
            let bin = (Int(r8 >> 5) << 6) | (Int(g8 >> 5) << 3) | Int(b8 >> 5)
            paletteHist[bin] += 1
        }

        let meanLuma = lumaSum / Double(pixelCount)
        let variance = max(0.0, lumaSqSum / Double(pixelCount) - meanLuma * meanLuma)
        // Skip fade-to-black, solid title cards, or overexposed flashes.
        guard meanLuma >= 0.08, meanLuma <= 0.94, variance >= 0.0012 else {
            return nil
        }

        // Normalized Shannon entropy of the 8x8x8 quantized RGB palette (0..1).
        var entropy = 0.0
        let invPixels = 1.0 / Double(pixelCount)
        for count in paletteHist where count > 0 {
            let p = Double(count) * invPixels
            entropy -= p * log2(p)
        }
        let normEntropy = entropy / 9.0 // log2(512) == 9

        var flatCount = 0
        var midTexCount = 0
        var strongEdgeCount = 0
        var smoothColorCount = 0
        var darkValleyMask = [UInt8](repeating: 0, count: pixelCount)
        let interiorCount = (w - 2) * (h - 2)

        for y in 1..<(h - 1) {
            let row = y * w
            let rowUp = (y - 1) * w
            let rowDn = (y + 1) * w
            let hasR2Y = y >= 2 && y < (h - 2)
            let rowUp2 = hasR2Y ? (y - 2) * w : rowUp
            let rowDn2 = hasR2Y ? (y + 2) * w : rowDn
            for x in 1..<(w - 1) {
                let c  = luma[row + x]
                let nw = luma[rowUp + x - 1]
                let n  = luma[rowUp + x]
                let ne = luma[rowUp + x + 1]
                let wl = luma[row + x - 1]
                let el = luma[row + x + 1]
                let sw = luma[rowDn + x - 1]
                let s  = luma[rowDn + x]
                let se = luma[rowDn + x + 1]

                let gx = (ne + 2.0 * el + se) - (nw + 2.0 * wl + sw)
                let gy = (sw + 2.0 * s + se) - (nw + 2.0 * n + ne)
                // Normalize 3x3 Sobel magnitude (~0..1)
                let grad = sqrt(gx * gx + gy * gy) * 0.25

                if grad < 0.025 {
                    flatCount += 1
                } else if grad <= 0.10 {
                    midTexCount += 1
                } else if grad > 0.14 {
                    strongEdgeCount += 1
                }

                // Local dark-stroke valley check (1–2px ink lines are darker than both opposing sides).
                let vThresh: Float = 0.045
                var isDarkValley =
                    (min(wl, el) - c >= vThresh) ||
                    (min(n, s) - c >= vThresh) ||
                    (min(nw, se) - c >= vThresh) ||
                    (min(ne, sw) - c >= vThresh)
                if !isDarkValley && x >= 2 && x < (w - 2) && hasR2Y {
                    let wl2 = luma[row + x - 2]
                    let el2 = luma[row + x + 2]
                    let n2  = luma[rowUp2 + x]
                    let s2  = luma[rowDn2 + x]
                    isDarkValley =
                        (min(max(wl, wl2), max(el, el2)) - c >= vThresh) ||
                        (min(max(n, n2), max(s, s2)) - c >= vThresh)
                }
                if isDarkValley && grad >= 0.06 {
                    darkValleyMask[row + x] = 1
                }

                let idx = (row + x) * 4
                let rIdx = (row + x + 1) * 4
                let dIdx = (rowDn + x) * 4
                let dr = max(abs(Int(rgba[idx]) - Int(rgba[rIdx])), abs(Int(rgba[idx]) - Int(rgba[dIdx])))
                let dg = max(abs(Int(rgba[idx + 1]) - Int(rgba[rIdx + 1])), abs(Int(rgba[idx + 1]) - Int(rgba[dIdx + 1])))
                let db = max(abs(Int(rgba[idx + 2]) - Int(rgba[rIdx + 2])), abs(Int(rgba[idx + 2]) - Int(rgba[dIdx + 2])))
                if max(dr, max(dg, db)) <= 4 {
                    smoothColorCount += 1
                }
            }
        }

        // Spatial 8-neighbor connectivity filter: keeps continuous ink lines, rejects isolated dark specks.
        var connectedDarkStrokes = 0
        for y in 2..<(h - 2) {
            let row = y * w
            let rowUp = (y - 1) * w
            let rowDn = (y + 1) * w
            for x in 2..<(w - 2) {
                guard darkValleyMask[row + x] != 0 else { continue }
                let neighbors =
                    Int(darkValleyMask[rowUp + x - 1]) + Int(darkValleyMask[rowUp + x]) + Int(darkValleyMask[rowUp + x + 1]) +
                    Int(darkValleyMask[row + x - 1]) + Int(darkValleyMask[row + x + 1]) +
                    Int(darkValleyMask[rowDn + x - 1]) + Int(darkValleyMask[rowDn + x]) + Int(darkValleyMask[rowDn + x + 1])
                if neighbors >= 1 {
                    connectedDarkStrokes += 1
                }
            }
        }

        let denom = Double(max(1, interiorCount))
        let flatRatio = Double(flatCount) / denom
        let bimodalRatio = Double(strongEdgeCount) / Double(max(1, midTexCount))
        let chromaSmoothRatio = Double(smoothColorCount) / denom
        let darkStrokeRatio = Double(connectedDarkStrokes) / Double(max(1, strongEdgeCount))

        func clampUnit(_ v: Double) -> Double { max(-1.0, min(1.0, v)) }
        let sFlat = clampUnit((flatRatio - 0.34) / 0.24)
        let sBimodal = clampUnit((bimodalRatio - 0.22) / 0.18)
        let sChroma = clampUnit((chromaSmoothRatio - 0.40) / 0.22)
        let sDarkStroke = strongEdgeCount >= 30 ? clampUnit((darkStrokeRatio - 0.10) / 0.16) : 0.0
        let sEntropy = clampUnit((0.50 - normEntropy) / 0.22)

        return clampUnit(0.28 * sFlat + 0.22 * sBimodal + 0.18 * sChroma + 0.18 * sDarkStroke + 0.14 * sEntropy)
    }

    static func aggregate(scores: [Double]) -> Double? {
        let valid = scores.filter { $0.isFinite }.sorted()
        guard !valid.isEmpty else { return nil }
        let mid = valid.count / 2
        if valid.count % 2 == 1 {
            return valid[mid]
        }
        return 0.5 * (valid[mid - 1] + valid[mid])
    }
}

