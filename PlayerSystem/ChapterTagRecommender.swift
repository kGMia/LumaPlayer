// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation
import Vision
import NaturalLanguage
import ImageIO
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Manually-triggered, cached video content recognizer & tag recommender.
actor ContentTagRecommender {
    static let shared = ContentTagRecommender()

    private static let defaultsKey = "luma.contentTagCache.v2"
    private static let cacheFilename = "tags.json"
    private static let maxCacheEntries = 800

    private var memoryCache: [String: TagRecommendationResult] = [:]
    private var loadedDefaults = false

    func cachedEntryCount() -> Int {
        loadCacheIfNeeded()
        return memoryCache.count
    }

    func clearCache() {
        memoryCache.removeAll()
        loadedDefaults = true
        AnalysisDiskCache.removeFile(named: Self.cacheFilename, legacyDefaultsKey: Self.defaultsKey)
    }

    func cachedResult(path: String) -> TagRecommendationResult? {
        guard let key = Self.makeCacheKey(path: path) else { return nil }
        loadCacheIfNeeded()
        return memoryCache[key]
    }

    func storeUpdatedResult(_ result: TagRecommendationResult, path: String) {
        guard let key = Self.makeCacheKey(path: path) else { return }
        loadCacheIfNeeded()
        storeCache(key: key, result: result)
    }

    private nonisolated static func tagPrompts(for language: AnalysisOutputLanguage,
                                               titleHint: String,
                                               nfoContext: AnalysisNFOContext?,
                                               subtitleSummary: String?,
                                               accuracy: AnalysisAccuracyMode) -> (system: String, user: String) {
        let range = accuracy.tagTargetRange
        let nfoBlock = nfoContext?.promptBlock(for: language) ?? ""
        let nfoSuffix = nfoBlock.isEmpty ? "" : "\n\(nfoBlock)"
        let subTrimmed = subtitleSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let subSuffix: String
        if subTrimmed.isEmpty {
            subSuffix = ""
        } else {
            switch language.resolved {
            case .zhHans: subSuffix = "\n参考字幕对白/摘要：\(subTrimmed)"
            case .zhHant: subSuffix = "\n參考字幕對白/摘要：\(subTrimmed)"
            case .japanese: subSuffix = "\n参考字幕・セリフ要約：\(subTrimmed)"
            case .english, .auto: subSuffix = "\nReference subtitle dialogue/summary: \(subTrimmed)"
            }
        }
        switch language.resolved {
        case .zhHans:
            return (
                "你是私人媒体库的专业影视编目标签助手。请客观、直白地识别画面内容（包含 R 级、暴力、情色或成人/NSFW 题材、人物特征、服饰、具体行为/动作、场景、道具与氛围），使用规范、具体、中性的检索标签，不要回避、婉转或说教。请严格只输出一行合法 JSON，不要输出思考过程：{\"overview\":\"一句话简明概括内容与风格(18-42字)\",\"tags\":[\"标签1\",\"标签2\",...]}。规范要求：1) 给出 \(range.min) 到 \(range.max) 个高信息量、细节化的简体中文标签，可参考人物、服装、行为、场景、类型、风格等方向，但无需局限于固定分类；2) 尽量拆分为原子短标签，不要把多个属性拼成复合词（例如拆成“黑发”和“少女”而不是“黑发少女”，拆成“雨夜”和“街头”而不是“雨夜街头”）；3) 字数在 2～5 字之间自然混搭（优先使用 2字词、3字词，搭配少量 4～5 字词，切忌清一色四字词），避免空泛词与重复。",
                "文件名线索：\(titleHint)。\(nfoSuffix)\(subSuffix)\n请结合画面关键帧、参考元数据与字幕信息，用简体中文输出扁平化的 JSON 标签列表。"
            )
        case .zhHant:
            return (
                "你是私人媒體庫的專業影視編目標籤助手。請客觀、直白地識別畫面內容（包含限制級、暴力、情色或成人/NSFW 題材、人物特徵、服飾、具體行為/動作、場景、道具與氛圍），使用規範、具體、中性的檢索標籤，不要迴避、婉轉或說教。請嚴格只輸出一行合法 JSON，不要輸出思考過程：{\"overview\":\"一句話簡明概括內容與風格(18-42字)\",\"tags\":[\"標籤1\",\"標籤2\",...]}。規範要求：1) 給出 \(range.min) 到 \(range.max) 個高資訊量、細節化的繁體中文標籤，可參考人物、服裝、行為、場景、類型、風格等方向，但無需侷限於固定分類；2) 盡量拆分為原子短標籤，不要把多個屬性拼成複合詞（例如拆成「黑髮」和「少女」而不是「黑髮少女」，拆成「雨夜」和「街頭」而不是「雨夜街頭」）；3) 字數在 2～5 字之間自然混搭（優先使用 2字詞、3字詞，搭配少量 4～5 字詞，切忌清一色四字詞），避免空泛詞與重複。",
                "檔名線索：\(titleHint)。\(nfoSuffix)\(subSuffix)\n請結合畫面關鍵影格、參考中繼資料與字幕資訊，用繁體中文輸出扁平化的 JSON 標籤列表。"
            )
        case .japanese:
            return (
                "あなたは個人メディアライブラリのタグ付け担当です。R指定・成人向け・NSFWの題材、人物特徴、衣装、行為・動作、シーン、小道具、雰囲気を含め、客観的かつ具体的な検索用タグを作成してください（検閲や説教は不要）。思考過程を書かず有効なJSONのみ1行で出力してください：{\"overview\":\"内容と雰囲気を簡潔に1文で要約(20-45文字)\",\"tags\":[\"タグ1\",\"タグ2\",...]}。人物・衣装・行為・シーン・ジャンル等を参考にしつつ固定カテゴリに縛られず、複合語は原子タグに分解し（例：「黒髪少女」ではなく「黒髪」「少女」）、合計\(range.min)〜\(range.max)個の2〜7文字の具体的で重複のない日本語タグを挙げてください。",
                "ファイル名ヒント：\(titleHint)。\(nfoSuffix)\(subSuffix)\n画面・参考情報・字幕から日本語でJSONのみ出力してください。"
            )
        case .english, .auto:
            return (
                "You are a private media library archivist and tagging specialist. Objectively and directly catalog the video content—including mature, R-rated, action/violent, sensual, or adult/NSFW themes, character traits, outfits, concrete actions, settings, props, and mood—using normalized, specific library tags without euphemisms, moralizing, or refusal. Output a single valid JSON object only (no thinking or extra text): {\"overview\":\"one concise sentence summarizing the content and visual style (14-26 words)\",\"tags\":[\"Tag1\",\"Tag2\",...]}. Provide \(range.min) to \(range.max) specific, non-overlapping tags; use dimensions like character, outfit, action, scene, genre, and mood as inspiration without restricting to fixed buckets, and split compound phrases into atomic tags (e.g. \"Black Hair\" + \"Young Woman\" instead of \"Black-Haired Young Woman\").",
                "Filename hint: \(titleHint).\(nfoSuffix)\(subSuffix)\nIdentify the video content from visuals, metadata, and subtitles, and output strict JSON in English."
            )
        }
    }

    func recommend(path: String,
                   duration: Double,
                   titleHint: String,
                   engine: ChapterAnalysisEngineMode,
                   accuracy: AnalysisAccuracyMode,
                   outputLanguage: AnalysisOutputLanguage = .auto,
                   nfoContext: AnalysisNFOContext? = nil,
                   subtitleContext: AnalysisSubtitleContext? = nil,
                   vlmEndpoint: String,
                   vlmModelName: String,
                   forceRefresh: Bool,
                   onProgress: (@Sendable (Double, String) -> Void)? = nil) async -> TagRecommendationResult {
        let resolvedLang = outputLanguage.resolved
        let hasNFO = nfoContext?.hasUsefulInfo == true
        let hasSubtitles = subtitleContext?.hasContent == true
        guard path.hasPrefix("/"), duration.isFinite, duration >= 10 else {
            return TagRecommendationResult(
                tags: [],
                overview: "",
                engineRequested: engine,
                engineUsed: .native,
                accuracy: accuracy,
                outputLanguage: resolvedLang,
                usedNFOContext: hasNFO,
                usedSubtitleContext: hasSubtitles,
                note: String(localized: "Tag recommendation requires a local video file."),
                updatedAt: Date().timeIntervalSince1970
            )
        }

        let cacheKey = Self.makeCacheKey(path: path)
        loadCacheIfNeeded()
        if !forceRefresh, let cacheKey, let cached = memoryCache[cacheKey],
           cached.engineRequested == engine, cached.accuracy == accuracy, cached.outputLanguage == resolvedLang {
            onProgress?(1.0, "")
            return cached
        }

        onProgress?(0.08, String(localized: "Sampling representative keyframes…"))
        let sampleCount = accuracy.tagSampleCount
        let start = duration * 0.06
        let end = max(start + 1, duration * 0.92)
        let fractions = (0..<sampleCount).map { Double($0) / Double(max(1, sampleCount - 1)) }

        let sampler = ChapterFrameSampler(path: path, maxSize: accuracy.frameMaxSize, toleranceSeconds: 0.7)
        defer { sampler.close() }
        let frames = await ChapterAnalysisEngine.collectKeyframes(sampler: sampler, start: start, end: end, fractions: fractions)
        guard !Task.isCancelled else {
            return TagRecommendationResult(tags: [], overview: "", engineRequested: engine, engineUsed: .native, accuracy: accuracy, outputLanguage: resolvedLang, usedNFOContext: hasNFO, usedSubtitleContext: hasSubtitles, note: "", updatedAt: Date().timeIntervalSince1970)
        }

        let isChinese = resolvedLang.isChinese
        let maxOverviewChars = isChinese || resolvedLang == .japanese ? 72 : 140
        let maxTagLen = isChinese ? 5 : (resolvedLang == .japanese ? 8 : 22)
        let maxTagCount = accuracy.tagTargetRange.max
        var vlmTags: [RecommendedTag] = []
        var vlmOverview = ""
        var usedVLM = false
        var vlmReachable = false
        var usedSubtitlesInPrompt = false
        var note = ""

        if engine == .vlmExperimental && !frames.isEmpty {
            onProgress?(0.36, String(localized: "Connecting to local VLM server…"))
            let probe = await LocalVLMClient.probeEndpoint(vlmEndpoint)
            if probe.reachable {
                vlmReachable = true
                let modelID = LocalVLMClient.resolveModelID(preferred: vlmModelName, available: probe.models)

                var preparedSubtitleRef: String? = nil
                if let subCtx = subtitleContext, subCtx.hasContent {
                    let rawSub = subCtx.extractWholeVideo(maxRawChars: 3600)
                    if !rawSub.isEmpty {
                        let directLimit = (isChinese || resolvedLang == .japanese) ? 500 : 750
                        if rawSub.count <= directLimit {
                            preparedSubtitleRef = rawSub
                        } else {
                            onProgress?(0.46, String(localized: "Summarizing subtitles…"))
                            preparedSubtitleRef = await LocalVLMClient.summarizeSubtitleText(
                                rawSub,
                                scope: .wholeVideo,
                                language: resolvedLang,
                                endpoint: vlmEndpoint,
                                model: modelID
                            ) ?? AnalysisSubtitleContext.extractiveDigest(from: rawSub, maxChars: directLimit)
                        }
                        usedSubtitlesInPrompt = !(preparedSubtitleRef ?? "").isEmpty
                    }
                }

                onProgress?(0.58, String(localized: "Analyzing content with Local VLM…"))
                let (sys, usr) = Self.tagPrompts(for: resolvedLang, titleHint: titleHint, nfoContext: nfoContext, subtitleSummary: preparedSubtitleRef, accuracy: accuracy)

                func requestTagsVLM(sheetFrames: [CGImage], cols: Int, width: Int) async -> String? {
                    guard !sheetFrames.isEmpty,
                          let jpeg = LocalVLMClient.makeContactSheet(from: sheetFrames, columns: cols, targetWidth: width) else {
                        return nil
                    }
                    return await LocalVLMClient.chatWithImage(
                        endpoint: vlmEndpoint,
                        model: modelID,
                        systemPrompt: sys,
                        userPrompt: usr,
                        jpegData: jpeg,
                        maxTokens: 1200,
                        timeout: 120
                    )
                }

                let cols = accuracy == .high ? 4 : 3
                var reply = await requestTagsVLM(sheetFrames: frames, cols: cols, width: accuracy.vlmSheetWidth)
                if reply == nil && frames.count > 6 && !Task.isCancelled {
                    let strideStep = max(1, frames.count / 6)
                    let lighter = stride(from: 0, to: frames.count, by: strideStep).prefix(6).map { frames[$0] }
                    reply = await requestTagsVLM(sheetFrames: Array(lighter), cols: 3, width: 640)
                }
                if let reply {
                    if let obj = LocalVLMClient.parseJSONObject(from: reply) {
                        let rawOverview = (obj["overview"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        vlmOverview = LocalVLMClient.clampText(rawOverview, maxChars: maxOverviewChars)
                        vlmTags = LocalVLMClient.parseCategorizedTags(from: obj, maxTagLen: maxTagLen, maxCount: maxTagCount)
                    } else {
                        vlmTags = LocalVLMClient.extractPlainTags(from: reply, maxTagLen: maxTagLen, maxCount: maxTagCount)
                    }
                    if !vlmTags.isEmpty {
                        usedVLM = true
                        let ctxTag = AnalysisSubtitleContext.contextNoteSuffix(
                            hasNFO: nfoContext?.hasLocalNFO == true,
                            hasOnline: nfoContext?.hasOnlineMetadata == true,
                            hasSubtitles: usedSubtitlesInPrompt
                        )
                        note = ctxTag.isEmpty
                            ? String(localized: "Recommended by Local VLM (\(modelID))")
                            : String(localized: "Recommended by Local VLM (\(modelID)) · \(ctxTag)")
                    }
                }
            }
            if !usedVLM {
                note = vlmReachable
                    ? String(localized: "Local VLM returned no valid tags; recommended using Apple Vision.")
                    : String(localized: "Local VLM server unreachable; recommended using Apple Vision.")
            }
        }

        var finalTags = vlmTags
        var finalOverview = vlmOverview

        if !usedVLM {
            onProgress?(0.55, String(localized: "Recognizing visual scenes & objects…"))
            var scores: [String: Float] = [:]
            var faceFrames = 0
            var multiFaceFrames = 0

            for (idx, cg) in frames.enumerated() {
                if Task.isCancelled { break }
                autoreleasepool {
                    let classify = VNClassifyImageRequest()
                    var requests: [VNRequest] = [classify]
                    let faceReq = VNDetectFaceRectanglesRequest()
                    if accuracy != .fast { requests.append(faceReq) }
                    let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                    try? handler.perform(requests)

                    if let observations = classify.results {
                        let threshold: Float = accuracy == .high ? 0.18 : 0.24
                        for obs in observations.prefix(10) where obs.confidence >= threshold {
                            let mapped = ChapterAnalysisEngine.localizedSceneLabel(obs.identifier, language: resolvedLang)
                            if !mapped.isEmpty { scores[mapped, default: 0] += obs.confidence }
                        }
                    }
                    if accuracy != .fast, let faces = faceReq.results {
                        let prominent = faces.filter { $0.boundingBox.width * $0.boundingBox.height >= 0.012 }
                        if !prominent.isEmpty { faceFrames += 1 }
                        if prominent.count >= 2 { multiFaceFrames += 1 }
                    }
                }
                if idx % 3 == 0 {
                    onProgress?(0.55 + 0.35 * Double(idx + 1) / Double(max(1, frames.count)), String(localized: "Recognizing visual scenes & objects…"))
                }
            }

            if !frames.isEmpty {
                if multiFaceFrames * 3 >= frames.count {
                    let tag = isChinese ? (resolvedLang == .zhHant ? "人物對話" : "人物对话") : "Dialogue"
                    scores[tag, default: 0] += Float(frames.count) * 0.42
                } else if faceFrames * 2 >= frames.count {
                    let tag = isChinese ? (resolvedLang == .zhHant ? "人物特寫" : "人物特写") : "Portrait"
                    scores[tag, default: 0] += Float(frames.count) * 0.35
                }
            }

            let maxScore = max(1.0, scores.values.max() ?? 1.0)
            var deduped: [RecommendedTag] = []
            // Incorporate NFO genres as high-confidence genre tags in native fallback mode.
            if let nfo = nfoContext {
                for g in nfo.genres.prefix(4) {
                    let clean = g.trimmingCharacters(in: .whitespacesAndNewlines)
                    if clean.count >= 2 && clean.count <= maxTagLen,
                       !deduped.contains(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
                        deduped.append(RecommendedTag(name: clean, category: .genre, confidence: 0.90))
                    }
                }
            }
            for (label, score) in scores.sorted(by: { $0.value > $1.value }) {
                if deduped.contains(where: { ChapterAnalysisEngine.isRedundantTheme($0.name, label) }) { continue }
                let conf = min(0.96, max(0.35, Double(score / maxScore)))
                deduped.append(RecommendedTag(name: label, category: .scene, confidence: conf))
                if deduped.count >= min(12, maxTagCount) { break }
            }
            finalTags = deduped
            if finalOverview.isEmpty && !deduped.isEmpty {
                let top = deduped.prefix(4).map(\.name).joined(separator: isChinese ? "、" : ", ")
                finalOverview = isChinese ? "主要包含\(top)等画面主题" : "Features \(top)"
            }
            if note.isEmpty && hasNFO {
                note = String(localized: "Recommended with Apple Vision · NFO Context")
            }
        }

        var usedAppleFM = false
        if engine == .appleFoundationModels && !usedVLM && !Task.isCancelled {
            if AppleFoundationModelClient.isAvailable {
                onProgress?(0.86, String(localized: "Refining tags with Apple Intelligence…"))
                var cues: [String] = []
                let visualList = finalTags.map(\.name).joined(separator: isChinese ? "、" : ", ")
                if !visualList.isEmpty { cues.append(isChinese ? "视觉识别线索：\(visualList)" : "Visual scene cues: \(visualList)") }
                if let subCtx = subtitleContext, subCtx.hasContent {
                    let rawSub = subCtx.extractWholeVideo(maxRawChars: 1800)
                    if !rawSub.isEmpty {
                        usedSubtitlesInPrompt = true
                        let digest = AnalysisSubtitleContext.extractiveDigest(from: rawSub, maxChars: isChinese ? 420 : 640)
                        cues.append(isChinese ? "参考字幕：\(digest)" : "Subtitle excerpts: \(digest)")
                    }
                }
                let (sys, usr) = Self.tagPrompts(for: resolvedLang, titleHint: titleHint, nfoContext: nfoContext, subtitleSummary: cues.joined(separator: "\n"), accuracy: accuracy)
                if let reply = await AppleFoundationModelClient.respond(instructions: sys, prompt: usr) {
                    var fmTags: [RecommendedTag] = []
                    var fmOverview = ""
                    if let obj = LocalVLMClient.parseJSONObject(from: reply) {
                        let rawOverview = (obj["overview"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        fmOverview = LocalVLMClient.clampText(rawOverview, maxChars: maxOverviewChars)
                        fmTags = LocalVLMClient.parseCategorizedTags(from: obj, maxTagLen: maxTagLen, maxCount: maxTagCount)
                    } else {
                        fmTags = LocalVLMClient.extractPlainTags(from: reply, maxTagLen: maxTagLen, maxCount: maxTagCount)
                    }
                    if !fmTags.isEmpty {
                        finalTags = fmTags
                        if !fmOverview.isEmpty { finalOverview = fmOverview }
                        usedAppleFM = true
                        let ctxTag = AnalysisSubtitleContext.contextNoteSuffix(
                            hasNFO: nfoContext?.hasLocalNFO == true,
                            hasOnline: nfoContext?.hasOnlineMetadata == true,
                            hasSubtitles: usedSubtitlesInPrompt
                        )
                        note = ctxTag.isEmpty
                            ? String(localized: "Recommended by Apple Intelligence (Foundation Models)")
                            : String(localized: "Recommended by Apple Intelligence (Foundation Models) · \(ctxTag)")
                    }
                }
                if !usedAppleFM {
                    note = String(localized: "Apple Intelligence returned no valid tags; recommended using Apple Vision.")
                }
            } else {
                note = String(localized: "Apple Intelligence unavailable; recommended using Apple Vision.")
            }
        }

        guard !Task.isCancelled else {
            return TagRecommendationResult(tags: [], overview: "", engineRequested: engine, engineUsed: .native, accuracy: accuracy, outputLanguage: resolvedLang, usedNFOContext: hasNFO, usedSubtitleContext: usedSubtitlesInPrompt, note: "", updatedAt: Date().timeIntervalSince1970)
        }

        let resolvedEngine: ChapterAnalysisEngineMode = usedVLM ? .vlmExperimental : (usedAppleFM ? .appleFoundationModels : .native)
        let result = TagRecommendationResult(
            tags: finalTags,
            overview: finalOverview,
            engineRequested: engine,
            engineUsed: resolvedEngine,
            accuracy: accuracy,
            outputLanguage: resolvedLang,
            usedNFOContext: hasNFO,
            usedSubtitleContext: usedSubtitlesInPrompt,
            note: note,
            updatedAt: Date().timeIntervalSince1970
        )
        if let cacheKey, !finalTags.isEmpty {
            storeCache(key: cacheKey, result: result)
        }
        onProgress?(1.0, "")
        return result
    }

    private func loadCacheIfNeeded() {
        guard !loadedDefaults else { return }
        loadedDefaults = true
        if let decoded = AnalysisDiskCache.load([String: TagRecommendationResult].self, filename: Self.cacheFilename, legacyDefaultsKey: Self.defaultsKey) {
            memoryCache = decoded
        }
    }

    private func storeCache(key: String, result: TagRecommendationResult) {
        memoryCache[key] = result
        if memoryCache.count > Self.maxCacheEntries {
            let sortedKeys = memoryCache.sorted { $0.value.updatedAt < $1.value.updatedAt }.map(\.key)
            for oldKey in sortedKeys.prefix(memoryCache.count - Self.maxCacheEntries) {
                memoryCache.removeValue(forKey: oldKey)
            }
        }
        AnalysisDiskCache.save(memoryCache, filename: Self.cacheFilename)
    }

    private nonisolated static func makeCacheKey(path: String) -> String? {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: canonical),
              let size = attrs[.size] as? NSNumber else { return nil }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(canonical)|\(size.int64Value)|\(Int(mtime))"
    }
}

/// Losslessly writes chapter markers into local video containers (MP4/M4V/MOV/MKV/WebM/M4A)
/// using FFmpeg stream copy (`-c copy`, no re-encoding) and atomic same-directory replacement.
enum ChapterFileWriter {
    static let supportedExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "m4a"]

    struct ChapterEntry: Sendable, Equatable {
        let title: String
        let start: Double
        let end: Double
    }

    enum WriterError: LocalizedError, Sendable {
        case unsupportedContainer(String)
        case missingFFmpeg
        case noChapters
        case fileNotWritable
        case processFailed(String)
        case outputVerificationFailed
        case cancelled

        var errorDescription: String? {
            switch self {
            case .unsupportedContainer(let ext):
                let label = ext.isEmpty ? String(localized: "this format") : ext.uppercased()
                return String(localized: "Writing chapters is not supported for \(label) files. Supported formats: MP4, M4V, MOV, MKV, WebM, M4A.")
            case .missingFFmpeg:
                return String(localized: "Writing chapters requires ffmpeg (install via Homebrew: brew install ffmpeg).")
            case .noChapters:
                return String(localized: "No chapters available to write.")
            case .fileNotWritable:
                return String(localized: "The video file or its folder is not writable.")
            case .processFailed(let detail):
                return detail.isEmpty
                    ? String(localized: "FFmpeg failed to write chapters into the video file.")
                    : String(localized: "FFmpeg failed: \(detail)")
            case .outputVerificationFailed:
                return String(localized: "Output file verification failed; the original video was left untouched.")
            case .cancelled:
                return String(localized: "Chapter writing was cancelled.")
            }
        }
    }

    static func supports(path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    static func escapeFFMetadata(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count + 8)
        for ch in raw {
            switch ch {
            case "\\", "=", ";", "#":
                out.append("\\")
                out.append(ch)
            case "\n", "\r":
                out.append(" ")
            default:
                out.append(ch)
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizeEntries(_ chapters: [ChapterEntry], minGap: Double = 1.0) -> [ChapterEntry] {
        let ordered = chapters
            .filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 }
            .sorted { $0.start < $1.start }
        guard !ordered.isEmpty else { return [] }
        let gap = max(0.5, minGap)
        var deduped: [ChapterEntry] = []
        deduped.reserveCapacity(ordered.count)
        for item in ordered {
            if let last = deduped.last, item.start - last.start < gap {
                let lastGeneric = ChapterAnalysisEngine.isGenericChapterTitle(last.title)
                let currGeneric = ChapterAnalysisEngine.isGenericChapterTitle(item.title)
                let title = ((lastGeneric && !currGeneric) || (lastGeneric == currGeneric && item.title.count > last.title.count)) ? item.title : last.title
                deduped[deduped.count - 1] = ChapterEntry(title: title, start: last.start, end: max(last.end, item.end))
            } else {
                deduped.append(item)
            }
        }
        return deduped.enumerated().map { idx, ch in
            let nextStart = idx + 1 < deduped.count ? deduped[idx + 1].start : nil
            let end = nextStart.map { max(ch.start + 0.1, $0) } ?? max(ch.start + 1.0, ch.end)
            return ChapterEntry(title: ch.title, start: ch.start, end: end)
        }
    }

    static func buildFFMetadata(chapters: [ChapterEntry]) -> String {
        let ordered = normalizeEntries(chapters, minGap: 1.0)
        var lines: [String] = [";FFMETADATA1"]
        var prevStartMs: Int64 = -1000
        for (idx, ch) in ordered.enumerated() {
            let rawStartMs = max(0, Int64((ch.start * 1000.0).rounded()))
            let startMs = idx == 0 ? rawStartMs : max(prevStartMs + 1000, rawStartMs)
            prevStartMs = startMs
            let nextStartMs: Int64? = idx + 1 < ordered.count
                ? max(startMs + 1000, Int64((ordered[idx + 1].start * 1000.0).rounded()))
                : nil
            let rawEndMs = max(startMs + 1000, Int64((ch.end * 1000.0).rounded()))
            let endMs = nextStartMs.map { min(rawEndMs, $0) } ?? rawEndMs
            let title = escapeFFMetadata(ch.title.isEmpty ? "Chapter \(idx + 1)" : ch.title)
            lines.append("")
            lines.append("[CHAPTER]")
            lines.append("TIMEBASE=1/1000")
            lines.append("START=\(startMs)")
            lines.append("END=\(endMs)")
            lines.append("title=\(title)")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    static func write(chapters: [ChapterEntry], toVideoPath path: String, ffmpegURL: URL?) async throws {
        guard !chapters.isEmpty else { throw WriterError.noChapters }
        let originalURL = URL(fileURLWithPath: path).standardizedFileURL
        let ext = originalURL.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            throw WriterError.unsupportedContainer(ext)
        }
        guard let ffmpegURL else {
            throw WriterError.missingFFmpeg
        }
        let fm = FileManager.default
        let parentDir = originalURL.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: originalURL.path),
              fm.isWritableFile(atPath: parentDir.path),
              let origAttrs = try? fm.attributesOfItem(atPath: originalURL.path),
              let origSizeNum = origAttrs[.size] as? NSNumber else {
            throw WriterError.fileNotWritable
        }
        let originalSize = origSizeNum.int64Value
        let origCreationDate = origAttrs[.creationDate] as? Date
        let origModificationDate = origAttrs[.modificationDate] as? Date
        let origPosixPermissions = origAttrs[.posixPermissions] as? NSNumber
        let origExtensionHidden = origAttrs[.extensionHidden] as? Bool
        let origResources = try? originalURL.resourceValues(forKeys: [
            .creationDateKey, .contentModificationDateKey, .tagNamesKey, .isHiddenKey, .hasHiddenExtensionKey
        ])
        let origTagNames = origResources?.tagNames
        let origIsHidden = origResources?.isHidden
        let token = UUID().uuidString.prefix(8)
        let baseName = originalURL.deletingPathExtension().lastPathComponent
        let metadataURL = fm.temporaryDirectory.appendingPathComponent("luma-chapters-\(token).ffmeta")
        let tempVideoURL = parentDir.appendingPathComponent(".\(baseName).luma-chapters-\(token).\(ext)")

        let metadataText = buildFFMetadata(chapters: chapters)
        try metadataText.write(to: metadataURL, atomically: true, encoding: .utf8)

        defer {
            try? fm.removeItem(at: metadataURL)
            if fm.fileExists(atPath: tempVideoURL.path) {
                try? fm.removeItem(at: tempVideoURL)
            }
        }

        var attempts: [[String]] = []
        let basePrefix: [String] = [
            "-y", "-hide_banner", "-nostdin", "-loglevel", "error",
            "-i", originalURL.path,
            "-i", metadataURL.path
        ]
        let mp4Family = ["mp4", "m4v", "mov", "m4a"].contains(ext)
        let tailFlags: [String] = (mp4Family ? ["-movflags", "+faststart"] : []) + ["-max_interleave_delta", "0", tempVideoURL.path]

        // Attempt 1: Full lossless stream copy (preserves video, audio, subtitles, cover art/attachments).
        attempts.append(basePrefix + [
            "-map", "0", "-dn", "-ignore_unknown",
            "-map_metadata", "0", "-map_chapters", "1", "-c", "copy"
        ] + tailFlags)

        // Attempt 2: Exclude attached_pic cover streams (capital `V` selects motion video only), which commonly carry
        // invalid >32-bit durations in MP4 (`Application provided duration ... in stream N is invalid`), while keeping subtitles.
        attempts.append(basePrefix + [
            "-map", "0:V?", "-map", "0:a?", "-map", "0:s?", "-dn", "-ignore_unknown",
            "-map_metadata", "0", "-map_chapters", "1", "-c", "copy"
        ] + tailFlags)

        // Attempt 3 (MP4/MOV family): Also skip malformed subtitle / legacy QuickTime chapter text tracks if needed,
        // keeping all motion video & audio tracks 100% lossless.
        if mp4Family {
            attempts.append(basePrefix + [
                "-map", "0:V?", "-map", "0:a?", "-dn", "-ignore_unknown",
                "-map_metadata", "0", "-map_chapters", "1", "-c", "copy"
            ] + tailFlags)
        }

        let minExpected = max(Int64(1024), originalSize / 2)
        var succeeded = false
        var lastErrorText = ""

        for args in attempts {
            if Task.isCancelled { throw WriterError.cancelled }
            if fm.fileExists(atPath: tempVideoURL.path) {
                try? fm.removeItem(at: tempVideoURL)
            }
            let (exitCode, stderrText, wasCancelled) = await runFFmpeg(executable: ffmpegURL, args: args)
            if wasCancelled || Task.isCancelled {
                throw WriterError.cancelled
            }
            if exitCode == 0,
               let outAttrs = try? fm.attributesOfItem(atPath: tempVideoURL.path),
               let outSizeNum = outAttrs[.size] as? NSNumber,
               outSizeNum.int64Value >= minExpected {
                succeeded = true
                break
            }
            lastErrorText = stderrText
        }

        guard succeeded else {
            if lastErrorText.isEmpty {
                throw WriterError.outputVerificationFailed
            }
            throw WriterError.processFailed(LocalVLMClient.clampText(lastErrorText, maxChars: 160))
        }

        // Omit `.usingNewMetadataOnly` so macOS preserves original creation date, xattrs, ACLs, and Finder tags.
        var replacedURL = try fm.replaceItemAt(
            originalURL,
            withItemAt: tempVideoURL,
            backupItemName: nil,
            options: []
        ) ?? originalURL

        // Explicitly restore timestamps, permissions, hidden flags, and Finder tags across all filesystems.
        var restoredAttrs: [FileAttributeKey: Any] = [:]
        if let creation = origResources?.creationDate ?? origCreationDate {
            restoredAttrs[.creationDate] = creation
        }
        if let modification = origResources?.contentModificationDate ?? origModificationDate {
            restoredAttrs[.modificationDate] = modification
        }
        if let perms = origPosixPermissions {
            restoredAttrs[.posixPermissions] = perms
        }
        if let extHidden = origResources?.hasHiddenExtension ?? origExtensionHidden {
            restoredAttrs[.extensionHidden] = extHidden
        }
        if !restoredAttrs.isEmpty {
            try? fm.setAttributes(restoredAttrs, ofItemAtPath: replacedURL.path)
        }
        var resourceValues = URLResourceValues()
        if let creation = origResources?.creationDate ?? origCreationDate {
            resourceValues.creationDate = creation
        }
        if let modification = origResources?.contentModificationDate ?? origModificationDate {
            resourceValues.contentModificationDate = modification
        }
        if let origIsHidden {
            resourceValues.isHidden = origIsHidden
        }
        try? replacedURL.setResourceValues(resourceValues)
        if let origTagNames, !origTagNames.isEmpty {
            try? (replacedURL as NSURL).setResourceValue(origTagNames, forKey: .tagNamesKey)
        }
    }

    private static func runFFmpeg(executable: URL, args: [String], timeoutSeconds: Double = 180.0) async -> (exitCode: Int32, stderrText: String, wasCancelled: Bool) {
        let res = await ManagedProcessRunner.run(
            executable: executable,
            args: args,
            timeoutSeconds: timeoutSeconds,
            captureStdout: false,
            captureStderr: true
        )
        if res.wasCancelled {
            return (-2, "", true)
        }
        if res.timedOut {
            return (-3, "Timed out while remuxing video.", false)
        }
        let errStr = String(data: res.stderr, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (res.exitCode, errStr, false)
    }

    /// Probes video duration and embedded chapters for background batch analysis without loading the file in mpv.
    /// Prefers `ffprobe` (matching mpv's libavformat demuxer) and deduplicates identical chapter start times.
    static func probeMediaInfo(for path: String, ffmpegURL: URL?) async -> (duration: Double, chapters: [(title: String, time: Double)]) {
        if let ffmpegURL {
            let ffprobeURL = ffmpegURL.deletingLastPathComponent().appendingPathComponent("ffprobe")
            if FileManager.default.isExecutableFile(atPath: ffprobeURL.path) {
                let res = await ManagedProcessRunner.run(
                    executable: ffprobeURL,
                    args: ["-v", "error", "-print_format", "json", "-show_format", "-show_chapters", path],
                    timeoutSeconds: 6.0,
                    captureStdout: true,
                    captureStderr: false
                )
                if !res.wasCancelled && !res.timedOut && res.exitCode == 0,
                   let json = try? JSONSerialization.jsonObject(with: res.stdout) as? [String: Any] {
                    let durStr = (json["format"] as? [String: Any])?["duration"] as? String ?? ""
                    let dur = Double(durStr) ?? 0
                    var chs: [(title: String, time: Double)] = []
                    if let rawList = json["chapters"] as? [[String: Any]] {
                        for (idx, item) in rawList.enumerated() {
                            let startStr = item["start_time"] as? String ?? ""
                            guard let start = Double(startStr), start.isFinite, start >= 0 else { continue }
                            let title = ((item["tags"] as? [String: Any])?["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            chs.append((title.isEmpty ? "Chapter \(idx + 1)" : title, start))
                        }
                    }
                    let safeDur = dur.isFinite ? dur : 0
                    if safeDur > 0 {
                        return (safeDur, ChapterAnalysisEngine.normalizeChapters(chs, duration: safeDur, minGap: 1.0))
                    }
                }
            }
        }
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        if ["mp4", "m4v", "mov"].contains(ext) {
            let asset = AVURLAsset(url: url)
            if let cmDur = try? await asset.load(.duration) {
                let sec = CMTimeGetSeconds(cmDur)
                if sec.isFinite, sec > 0 {
                    var embedded: [(title: String, time: Double)] = []
                    if let locales = try? await asset.load(.availableChapterLocales), !locales.isEmpty,
                       let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages) {
                        for (idx, group) in groups.enumerated() {
                            let t = CMTimeGetSeconds(group.timeRange.start)
                            guard t.isFinite, t >= 0 else { continue }
                            var title = ""
                            for item in group.items where item.commonKey == .commonKeyTitle {
                                if let s = try? await item.load(.stringValue), !s.isEmpty {
                                    title = s
                                    break
                                }
                            }
                            embedded.append((title.isEmpty ? "Chapter \(idx + 1)" : title, t))
                        }
                    }
                    return (sec, ChapterAnalysisEngine.normalizeChapters(embedded, duration: sec, minGap: 1.0))
                }
            }
        }
        guard let ffmpegURL else { return (0, []) }
        // Fallback: parse `Duration: HH:MM:SS.xx` from `ffmpeg -i`.
        let (_, stderrText, _) = await runFFmpeg(executable: ffmpegURL, args: ["-hide_banner", "-nostdin", "-i", path], timeoutSeconds: 5.0)
        if let range = stderrText.range(of: #"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)"#, options: .regularExpression) {
            let match = String(stderrText[range])
            let nums = match.replacingOccurrences(of: "Duration:", with: "")
                .trimmingCharacters(in: .whitespaces)
                .split(separator: ":")
                .compactMap { Double($0) }
            if nums.count == 3 {
                return (nums[0] * 3600 + nums[1] * 60 + nums[2], [])
            }
        }
        return (0, [])
    }
}

/// Centralized Swift-6-safe child process runner for background ffmpeg/ffprobe workers.
/// Tracks active subprocesses, responds immediately to Swift Task cancellation via `withTaskCancellationHandler`,
/// escalates SIGTERM → SIGKILL if a child hangs, and supports global cleanup on app shutdown.
enum ManagedProcessRunner {
    struct Output: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let wasCancelled: Bool
        let timedOut: Bool
    }

    private final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var active: [UUID: Process] = [:]

        func register(_ proc: Process) -> UUID {
            let id = UUID()
            lock.lock()
            active[id] = proc
            lock.unlock()
            return id
        }

        func unregister(_ id: UUID) {
            lock.lock()
            active.removeValue(forKey: id)
            lock.unlock()
        }

        func terminate(id: UUID) {
            lock.lock()
            let proc = active[id]
            lock.unlock()
            if let proc { Self.stopProcess(proc) }
        }

        func terminateAll() {
            lock.lock()
            let procs = Array(active.values)
            active.removeAll()
            lock.unlock()
            for proc in procs {
                Self.stopProcess(proc)
            }
        }

        static func stopProcess(_ proc: Process) {
            guard proc.isRunning else { return }
            let pid = proc.processIdentifier
            proc.terminate()
            guard pid > 0 else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.45) {
                if proc.isRunning {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    private final class CompletionFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var timedOutFlag = false
        private var cancelledFlag = false

        func markTimedOut() {
            lock.lock(); timedOutFlag = true; lock.unlock()
        }
        func markCancelled() {
            lock.lock(); cancelledFlag = true; lock.unlock()
        }
        var isTimedOut: Bool {
            lock.lock(); defer { lock.unlock() }; return timedOutFlag
        }
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }; return cancelledFlag
        }
        func tryComplete() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    static func terminateAll() {
        Registry.shared.terminateAll()
    }

    static func run(executable: URL,
                    args: [String],
                    timeoutSeconds: Double,
                    captureStdout: Bool,
                    captureStderr: Bool,
                    priority: TaskPriority = .utility) async -> Output {
        if Task.isCancelled {
            return Output(exitCode: -2, stdout: Data(), stderr: Data(), wasCancelled: true, timedOut: false)
        }
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = args
        let outPipe = captureStdout ? Pipe() : nil
        let errPipe = captureStderr ? Pipe() : nil
        proc.standardOutput = outPipe ?? FileHandle.nullDevice
        proc.standardError = errPipe ?? FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice

        let flag = CompletionFlag()
        let token = Registry.shared.register(proc)

        do {
            try proc.run()
        } catch {
            Registry.shared.unregister(token)
            let errData = error.localizedDescription.data(using: .utf8) ?? Data()
            return Output(exitCode: -1, stdout: Data(), stderr: errData, wasCancelled: false, timedOut: false)
        }

        let outTask: Task<Data, Never>? = outPipe.map { pipe in
            let handle = pipe.fileHandleForReading
            return Task.detached(priority: priority) { handle.readDataToEndOfFile() }
        }
        let errTask: Task<Data, Never>? = errPipe.map { pipe in
            let handle = pipe.fileHandleForReading
            return Task.detached(priority: priority) { handle.readDataToEndOfFile() }
        }

        let timeoutTask = Task.detached(priority: .utility) {
            let ms = max(100, Int((timeoutSeconds * 1000.0).rounded()))
            try? await Task.sleep(for: .milliseconds(ms))
            if !Task.isCancelled && proc.isRunning {
                flag.markTimedOut()
                Registry.shared.terminate(id: token)
            }
        }

        let exitCode: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                proc.terminationHandler = { finished in
                    if flag.tryComplete() {
                        continuation.resume(returning: finished.terminationStatus)
                    }
                }
                if !proc.isRunning, flag.tryComplete() {
                    continuation.resume(returning: proc.terminationStatus)
                }
            }
        } onCancel: {
            flag.markCancelled()
            Registry.shared.terminate(id: token)
        }

        timeoutTask.cancel()
        Registry.shared.unregister(token)
        let stdoutData = await outTask?.value ?? Data()
        let stderrData = await errTask?.value ?? Data()
        return Output(
            exitCode: exitCode,
            stdout: stdoutData,
            stderr: stderrData,
            wasCancelled: flag.isCancelled || Task.isCancelled,
            timedOut: flag.isTimedOut
        )
    }
}
