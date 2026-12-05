// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation
import Vision
import NaturalLanguage
import ImageIO
#if canImport(FoundationModels)
import FoundationModels
#endif

/// A detected intro or outro range on a media timeline.
struct MediaSkipSegment: Identifiable, Equatable, Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case intro
        case outro
    }
    enum Source: String, Codable, Sendable {
        case chapter
        case fingerprint
        case credits
    }

    let kind: Kind
    let start: Double
    let end: Double
    let source: Source

    var id: String { "\(kind.rawValue)-\(Int(start.rounded()))-\(Int(end.rounded()))" }
    var duration: Double { max(0, end - start) }

    func contains(_ time: Double) -> Bool {
        time.isFinite && time >= start && time < max(start, end - 1.0)
    }
}

/// Analysis backend for chapter segmentation, theme summarization & content tag recommendation.
enum ChapterAnalysisEngineMode: String, CaseIterable, Codable, Sendable {
    case native = "native"
    case appleFoundationModels = "foundation_models"
    case vlmExperimental = "vlm_experimental"
}

/// Zero-config on-device Apple Intelligence client powered by macOS 26 FoundationModels.
/// Synthesizes Apple Vision visual cues, subtitles, and NFO metadata into natural chapter summaries & tags.
enum AppleFoundationModelClient {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    static var availabilityDescription: String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return String(localized: "Apple Intelligence on-device model is ready (zero configuration).")
            case .unavailable(.deviceNotEligible):
                return String(localized: "This Mac does not support Apple Intelligence; will fall back to Apple Vision.")
            case .unavailable(.appleIntelligenceNotEnabled):
                return String(localized: "Enable Apple Intelligence in System Settings to use Foundation Models; otherwise falls back to Apple Vision.")
            case .unavailable(.modelNotReady):
                return String(localized: "Apple Intelligence model is downloading or preparing; will fall back to Apple Vision until ready.")
            default:
                return String(localized: "Apple Intelligence is currently unavailable; will fall back to Apple Vision.")
            }
        }
        #endif
        return String(localized: "Requires macOS 26 with Apple Intelligence enabled; falls back to Apple Vision.")
    }

    static func respond(instructions: String, prompt: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.isAvailable else { return nil }
            do {
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(to: prompt)
                let cleaned = LocalVLMClient.sanitizeModelOutput(response.content)
                return cleaned.isEmpty ? nil : cleaned
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }
}

/// Output language for chapter titles, summaries, and recommended tags.
enum AnalysisOutputLanguage: String, CaseIterable, Codable, Sendable {
    case auto = "auto"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case english = "en"
    case japanese = "ja"

    /// Resolves `.auto` to the active app UI localization.
    var resolved: AnalysisOutputLanguage {
        guard self == .auto else { return self }
        let code = (Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en").lowercased()
        if code.hasPrefix("zh-hant") || code.hasPrefix("zh-tw") || code.hasPrefix("zh-hk") || code.hasPrefix("zh-mo") {
            return .zhHant
        }
        if code.hasPrefix("zh") { return .zhHans }
        if code.hasPrefix("ja") { return .japanese }
        return .english
    }

    var isChinese: Bool {
        let r = resolved
        return r == .zhHans || r == .zhHant
    }
}

/// Accuracy vs. speed/power preset shared by chapter analysis and content tag recommendation.
enum AnalysisAccuracyMode: String, CaseIterable, Codable, Sendable {
    case fast = "fast"
    case balanced = "balanced"
    case high = "high"

    var chapterSampleBudget: Int {
        switch self {
        case .fast: 36
        case .balanced: 64
        case .high: 96
        }
    }
    var chapterSampleInterval: Double {
        switch self {
        case .fast: 24.0
        case .balanced: 15.0
        case .high: 10.0
        }
    }
    var refinesBoundaries: Bool { self != .fast }
    var summaryFrameFractions: [Double] {
        switch self {
        case .fast: [0.25, 0.70]
        case .balanced: [0.18, 0.50, 0.82]
        case .high: [0.10, 0.28, 0.50, 0.72, 0.88]
        }
    }
    var frameMaxSize: CGSize {
        switch self {
        case .fast: CGSize(width: 320, height: 180)
        case .balanced: CGSize(width: 448, height: 252)
        case .high: CGSize(width: 512, height: 288)
        }
    }
    var usesAccurateOCR: Bool { self != .fast }
    var tagSampleCount: Int {
        switch self {
        case .fast: 6
        case .balanced: 9
        case .high: 16
        }
    }
    var vlmSheetWidth: Int {
        switch self {
        case .fast: 640
        case .balanced: 896
        case .high: 1152
        }
    }
    var tagTargetRange: (min: Int, max: Int) {
        switch self {
        case .fast: (8, 12)
        case .balanced: (10, 15)
        case .high: (12, 18)
        }
    }
}

/// Lightweight, Sendable NFO reference context passed into chapter & tag analysis.
struct AnalysisNFOContext: Equatable, Sendable {
    let title: String
    let originalTitle: String
    let year: String
    let genres: [String]
    let actors: [String]
    let actorRoles: [String: String]
    let directors: [String]
    let studio: String
    let existingTags: [String]
    let mpaa: String
    let plot: String
    let hasLocalNFO: Bool
    let hasOnlineMetadata: Bool

    init(title: String,
         originalTitle: String,
         year: String,
         genres: [String],
         actors: [String],
         actorRoles: [String: String] = [:],
         directors: [String],
         studio: String,
         existingTags: [String],
         mpaa: String,
         plot: String,
         hasLocalNFO: Bool = true,
         hasOnlineMetadata: Bool = false) {
        self.title = title
        self.originalTitle = originalTitle
        self.year = year
        self.genres = genres
        self.actors = actors
        self.actorRoles = actorRoles
        self.directors = directors
        self.studio = studio
        self.existingTags = existingTags
        self.mpaa = mpaa
        self.plot = plot
        self.hasLocalNFO = hasLocalNFO
        self.hasOnlineMetadata = hasOnlineMetadata
    }

    var hasUsefulInfo: Bool {
        !title.isEmpty || !originalTitle.isEmpty || !genres.isEmpty || !actors.isEmpty || !directors.isEmpty || !studio.isEmpty || !existingTags.isEmpty || !plot.isEmpty
    }

    func promptBlock(for language: AnalysisOutputLanguage) -> String {
        guard hasUsefulInfo else { return "" }
        let isCJK = language.isChinese || language.resolved == .japanese
        var parts: [String] = []
        let cleanTitle = LocalVLMClient.clampText(title, maxChars: 64)
        if !cleanTitle.isEmpty { parts.append(isCJK ? "标题：\(cleanTitle)" : "Title: \(cleanTitle)") }
        let cleanOrig = LocalVLMClient.clampText(originalTitle, maxChars: 64)
        if !cleanOrig.isEmpty && cleanOrig.caseInsensitiveCompare(cleanTitle) != .orderedSame {
            parts.append(isCJK ? "原名：\(cleanOrig)" : "Original Title: \(cleanOrig)")
        }
        if !year.isEmpty { parts.append(isCJK ? "年份：\(year)" : "Year: \(year)") }
        if !genres.isEmpty { parts.append((isCJK ? "类型：" : "Genres: ") + genres.prefix(8).joined(separator: ", ")) }
        if !actors.isEmpty {
            let formattedActors = actors.prefix(6).map { name -> String in
                if let role = actorRoles[name], !role.isEmpty {
                    return isCJK ? "\(name)（饰 \(role)）" : "\(name) (as \(role))"
                }
                return name
            }
            parts.append((isCJK ? "演员/角色：" : "Cast / Roles: ") + formattedActors.joined(separator: ", "))
        }
        if !directors.isEmpty { parts.append((isCJK ? "导演：" : "Director: ") + directors.prefix(4).joined(separator: ", ")) }
        if !studio.isEmpty { parts.append((isCJK ? "制作：" : "Studio: ") + LocalVLMClient.clampText(studio, maxChars: 40)) }
        if !mpaa.isEmpty { parts.append((isCJK ? "分级：" : "Rating: ") + mpaa) }
        if !existingTags.isEmpty { parts.append((isCJK ? "已有标签：" : "Existing Tags: ") + existingTags.prefix(10).joined(separator: ", ")) }
        let cleanPlot = LocalVLMClient.clampText(plot, maxChars: isCJK ? 180 : 280)
        if !cleanPlot.isEmpty { parts.append((isCJK ? "简介：" : "Synopsis: ") + cleanPlot) }
        guard !parts.isEmpty else { return "" }
        let header = isCJK ? "参考影片元数据（NFO / 线上匹配信息，仅作事实参考，请结合实际画面判断）：" : "Reference media metadata (NFO / matched online info, use alongside visuals): "
        return header + parts.joined(separator: isCJK ? "；" : "; ")
    }
}

/// Structured dimension for normalized content tags.
enum TagCategory: String, CaseIterable, Codable, Sendable {
    case genre = "genre"
    case character = "character"
    case outfit = "outfit"
    case action = "action"
    case scene = "scene"
    case style = "style"
    case other = "other"

    var localizedTitle: String {
        switch self {
        case .genre: String(localized: "Genre / Theme")
        case .character: String(localized: "Character")
        case .outfit: String(localized: "Outfit")
        case .action: String(localized: "Action")
        case .scene: String(localized: "Scene")
        case .style: String(localized: "Style / Mood")
        case .other: String(localized: "Other")
        }
    }

    var symbol: String {
        switch self {
        case .genre: "film"
        case .character: "person"
        case .outfit: "tshirt"
        case .action: "figure.walk"
        case .scene: "photo"
        case .style: "sparkles"
        case .other: "tag"
        }
    }

    static func parse(_ raw: String) -> TagCategory {
        let k = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch k {
        case "genre", "genres", "theme", "type", "类型", "類型", "题材", "題材", "ジャンル": return .genre
        case "character", "characters", "person", "people", "role", "人物", "角色", "人设", "人設": return .character
        case "outfit", "outfits", "clothing", "costume", "attire", "appearance", "服装", "服裝", "服饰", "服飾", "穿搭", "衣装": return .outfit
        case "action", "actions", "behavior", "activity", "interaction", "行为", "行為", "动作", "動作", "互动", "互動", "行動": return .action
        case "scene", "scenes", "setting", "location", "environment", "场景", "場景", "地点", "地點", "环境", "環境", "舞台": return .scene
        case "style", "mood", "atmosphere", "visual", "tone", "风格", "風格", "氛围", "氛圍", "画风", "畫風", "雰囲気": return .style
        default: return .other
        }
    }
}

/// Persistent atomic JSON cache in Application Support for chapter, tag, and intro/outro analysis.
enum AnalysisDiskCache {
    static var directoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("LumaPlayer/AnalysisCache", isDirectory: true)
    }

    static func fileURL(named name: String) -> URL {
        directoryURL.appendingPathComponent(name, isDirectory: false)
    }

    static func load<T: Decodable>(_ type: T.Type, filename: String, legacyDefaultsKey: String? = nil) -> T? {
        let url = fileURL(named: filename)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(T.self, from: data) {
            return decoded
        }
        if let key = legacyDefaultsKey,
           let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(T.self, from: data) {
            // Migrate legacy UserDefaults cache to Application Support disk storage.
            saveData(data, filename: filename)
            UserDefaults.standard.removeObject(forKey: key)
            return decoded
        }
        return nil
    }

    static func save<T: Encodable>(_ value: T, filename: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        saveData(data, filename: filename)
    }

    private static func saveData(_ data: Data, filename: String) {
        let dir = directoryURL
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? data.write(to: fileURL(named: filename), options: .atomic)
    }

    static func removeFile(named filename: String, legacyDefaultsKey: String? = nil) {
        try? FileManager.default.removeItem(at: fileURL(named: filename))
        if let key = legacyDefaultsKey {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static func totalDiskBytes() -> Int64 {
        let fm = FileManager.default
        let names = ["chapters.json", "tags.json", "intro_outro.json"]
        var total: Int64 = 0
        for name in names {
            let path = fileURL(named: name).path
            if let attrs = try? fm.attributesOfItem(atPath: path), let sz = attrs[.size] as? NSNumber {
                total += sz.int64Value
            }
        }
        return total
    }

    static func summaryStats() async -> (chapters: Int, tags: Int, introOutro: Int, bytes: Int64) {
        async let ch = ChapterAnalysisEngine.shared.cachedEntryCount()
        async let tg = ContentTagRecommender.shared.cachedEntryCount()
        async let io = IntroOutroDetector.shared.cachedEntryCount()
        let (c, t, i) = await (ch, tg, io)
        return (c, t, i, totalDiskBytes())
    }

    static func clearAll() async {
        await ChapterAnalysisEngine.shared.clearCache()
        await ContentTagRecommender.shared.clearCache()
        await IntroOutroDetector.shared.clearCache()
    }
}

/// A chapter entry enriched with a concise theme summary.
struct AnalyzedChapter: Identifiable, Equatable, Codable, Sendable {
    let id: Int
    let time: Double
    let endTime: Double
    let title: String
    let summary: String
    let isGenerated: Bool
}

/// A single timestamped subtitle cue for chapter/tag context grounding.
struct AnalysisSubtitleCue: Equatable, Sendable {
    let start: Double
    let end: Double
    let text: String
}

/// Parsed subtitle track context (SRT / WebVTT / ASS / SSA) with range extraction and length-bounded digests.
struct AnalysisSubtitleContext: Equatable, Sendable {
    let cues: [AnalysisSubtitleCue]
    let sourceName: String

    var hasContent: Bool { !cues.isEmpty }

    static func contextNoteSuffix(hasNFO: Bool, hasOnline: Bool = false, hasSubtitles: Bool) -> String {
        var parts: [String] = []
        if hasNFO { parts.append("NFO") }
        if hasOnline { parts.append(String(localized: "Online Info")) }
        if hasSubtitles { parts.append(String(localized: "Subtitles")) }
        return parts.joined(separator: " + ")
    }

    /// Loads and decodes a local subtitle file with automatic UTF-8 / UTF-16 / CJK encoding fallback.
    static func load(from url: URL) -> AnalysisSubtitleContext? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sz = attrs[.size] as? NSNumber, sz.int64Value > 0, sz.int64Value <= 8_388_608,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        guard let text = decodeText(data) else { return nil }
        return parse(text: text, sourceName: url.lastPathComponent)
    }

    static func decodeText(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        var converted: NSString?
        let encoding = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &converted, usedLossyConversion: nil)
        if encoding != 0, let converted { return converted as String }
        return String(data: data, encoding: .isoLatin1)
    }

    static func parse(text: String, sourceName: String) -> AnalysisSubtitleContext? {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lowerName = sourceName.lowercased()
        let cues: [AnalysisSubtitleCue]
        if lowerName.hasSuffix(".ass") || lowerName.hasSuffix(".ssa") || normalized.contains("[Events]") {
            cues = parseASS(normalized)
        } else {
            cues = parseSRTOrVTT(normalized)
        }
        guard !cues.isEmpty else { return nil }
        return AnalysisSubtitleContext(cues: cues, sourceName: sourceName)
    }

    private static func cleanCueText(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "\\N", with: " ")
            .replacingOccurrences(of: "\\n", with: " ")
            .replacingOccurrences(of: "\\h", with: " ")
        if let assRegex = try? NSRegularExpression(pattern: "\\{[^}]*\\}", options: []) {
            s = assRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        if let htmlRegex = try? NSRegularExpression(pattern: "<[^>]+>", options: []) {
            s = htmlRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
            .split(separator: " ").first.map(String.init) ?? ""
        let parts = trimmed.split(separator: ":").compactMap { Double($0) }
        switch parts.count {
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        case 2: return parts[0] * 60 + parts[1]
        default: return nil
        }
    }

    private static func parseSRTOrVTT(_ text: String) -> [AnalysisSubtitleCue] {
        var cues: [AnalysisSubtitleCue] = []
        let blocks = text.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timing = lines[arrowIdx].components(separatedBy: "-->")
            guard timing.count >= 2,
                  let start = parseTimestamp(timing[0]),
                  let end = parseTimestamp(timing[1]),
                  end >= start else { continue }
            let bodyLines = lines[(arrowIdx + 1)...].filter { !$0.isEmpty }
            let cleaned = cleanCueText(bodyLines.joined(separator: " "))
            guard !cleaned.isEmpty else { continue }
            if cues.last?.text == cleaned { continue }
            cues.append(AnalysisSubtitleCue(start: start, end: end, text: cleaned))
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseASS(_ text: String) -> [AnalysisSubtitleCue] {
        var cues: [AnalysisSubtitleCue] = []
        var startIdx = 1
        var endIdx = 2
        var textIdx = 9
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("format:") {
                let cols = trimmed.dropFirst("format:".count)
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let s = cols.firstIndex(of: "start"),
                   let e = cols.firstIndex(of: "end"),
                   let t = cols.firstIndex(of: "text") {
                    startIdx = s; endIdx = e; textIdx = t
                }
                continue
            }
            guard trimmed.lowercased().hasPrefix("dialogue:") else { continue }
            let payload = String(trimmed.dropFirst("dialogue:".count))
            var fields: [String] = []
            var cursor = payload.startIndex
            for _ in 0..<textIdx {
                guard let comma = payload[cursor...].firstIndex(of: ",") else { break }
                fields.append(String(payload[cursor..<comma]))
                cursor = payload.index(after: comma)
            }
            fields.append(String(payload[cursor...]))
            guard fields.count > textIdx,
                  let start = parseTimestamp(fields[startIdx]),
                  let end = parseTimestamp(fields[endIdx]),
                  end >= start else { continue }
            let cleaned = cleanCueText(fields[textIdx])
            guard !cleaned.isEmpty else { continue }
            if cues.last?.text == cleaned { continue }
            cues.append(AnalysisSubtitleCue(start: start, end: end, text: cleaned))
        }
        return cues.sorted { $0.start < $1.start }
    }

    /// Extracts deduplicated subtitle text overlapping `[start, end]`, evenly sampled if longer than `maxRawChars`.
    func extractRange(start: Double, end: Double, maxRawChars: Int = 2400) -> String {
        let matched = cues.filter { $0.end >= start && $0.start <= end }.map(\.text)
        return Self.joinBounded(lines: matched, maxChars: maxRawChars)
    }

    /// Extracts representative subtitle text across the entire video, evenly sampled if longer than `maxRawChars`.
    func extractWholeVideo(maxRawChars: Int = 3600) -> String {
        Self.joinBounded(lines: cues.map(\.text), maxChars: maxRawChars)
    }

    private static func joinBounded(lines: [String], maxChars: Int) -> String {
        guard !lines.isEmpty else { return "" }
        var deduped: [String] = []
        deduped.reserveCapacity(lines.count)
        for line in lines where deduped.last != line {
            deduped.append(line)
        }
        let full = deduped.joined(separator: " / ")
        if full.count <= maxChars { return full }
        // Sample evenly across beginning, middle, and end so the whole span is represented.
        let bucketCount = min(6, max(3, deduped.count / 6))
        let perBucket = max(80, maxChars / bucketCount)
        var excerpts: [String] = []
        for b in 0..<bucketCount {
            let startIdx = (deduped.count * b) / bucketCount
            var chunk = ""
            var i = startIdx
            while i < deduped.count && chunk.count < perBucket {
                let candidate = chunk.isEmpty ? deduped[i] : "\(chunk) / \(deduped[i])"
                if candidate.count > perBucket && !chunk.isEmpty { break }
                chunk = candidate
                i += 1
            }
            if !chunk.isEmpty { excerpts.append(chunk) }
        }
        return LocalVLMClient.clampText(excerpts.joined(separator: " … "), maxChars: maxChars)
    }

    static func extractiveDigest(from text: String, maxChars: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars, maxChars > 30 else { return trimmed }
        let part = maxChars / 2 - 2
        let head = String(trimmed.prefix(part)).trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = String(trimmed.suffix(part)).trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(head) … \(tail)"
    }
}

/// Cached output of chapter segmentation & theme summarization.
struct ChapterAnalysisResult: Equatable, Codable, Sendable {
    let chapters: [AnalyzedChapter]
    let engineRequested: ChapterAnalysisEngineMode
    let engineUsed: ChapterAnalysisEngineMode
    let accuracy: AnalysisAccuracyMode
    let outputLanguage: AnalysisOutputLanguage
    let usedNFOContext: Bool
    let usedSubtitleContext: Bool
    let note: String
    let updatedAt: TimeInterval

    enum CodingKeys: String, CodingKey {
        case chapters, engineRequested, engineUsed, accuracy, outputLanguage, usedNFOContext, usedSubtitleContext, note, updatedAt
    }

    init(chapters: [AnalyzedChapter],
         engineRequested: ChapterAnalysisEngineMode,
         engineUsed: ChapterAnalysisEngineMode,
         accuracy: AnalysisAccuracyMode = .balanced,
         outputLanguage: AnalysisOutputLanguage = .auto,
         usedNFOContext: Bool = false,
         usedSubtitleContext: Bool = false,
         note: String,
         updatedAt: TimeInterval) {
        self.chapters = chapters
        self.engineRequested = engineRequested
        self.engineUsed = engineUsed
        self.accuracy = accuracy
        self.outputLanguage = outputLanguage
        self.usedNFOContext = usedNFOContext
        self.usedSubtitleContext = usedSubtitleContext
        self.note = note
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chapters = try c.decode([AnalyzedChapter].self, forKey: .chapters)
        engineRequested = try c.decode(ChapterAnalysisEngineMode.self, forKey: .engineRequested)
        engineUsed = try c.decode(ChapterAnalysisEngineMode.self, forKey: .engineUsed)
        accuracy = try c.decodeIfPresent(AnalysisAccuracyMode.self, forKey: .accuracy) ?? .balanced
        outputLanguage = try c.decodeIfPresent(AnalysisOutputLanguage.self, forKey: .outputLanguage) ?? .auto
        usedNFOContext = try c.decodeIfPresent(Bool.self, forKey: .usedNFOContext) ?? false
        usedSubtitleContext = try c.decodeIfPresent(Bool.self, forKey: .usedSubtitleContext) ?? false
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        updatedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .updatedAt) ?? 0
    }
}

/// A single recommended video content tag with category and confidence score.
struct RecommendedTag: Identifiable, Equatable, Codable, Sendable {
    let name: String
    let category: TagCategory
    let confidence: Double
    var id: String { name }

    enum CodingKeys: String, CodingKey { case name, category, confidence }

    init(name: String, category: TagCategory = .other, confidence: Double) {
        self.name = name
        self.category = category
        self.confidence = confidence
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        category = try c.decodeIfPresent(TagCategory.self, forKey: .category) ?? .other
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 0.8
    }
}

/// Cached output of video content recognition & tag recommendation.
struct TagRecommendationResult: Equatable, Codable, Sendable {
    let tags: [RecommendedTag]
    let overview: String
    let engineRequested: ChapterAnalysisEngineMode
    let engineUsed: ChapterAnalysisEngineMode
    let accuracy: AnalysisAccuracyMode
    let outputLanguage: AnalysisOutputLanguage
    let usedNFOContext: Bool
    let usedSubtitleContext: Bool
    let note: String
    let updatedAt: TimeInterval

    enum CodingKeys: String, CodingKey {
        case tags, overview, engineRequested, engineUsed, accuracy, outputLanguage, usedNFOContext, usedSubtitleContext, note, updatedAt
    }

    init(tags: [RecommendedTag],
         overview: String,
         engineRequested: ChapterAnalysisEngineMode,
         engineUsed: ChapterAnalysisEngineMode,
         accuracy: AnalysisAccuracyMode = .balanced,
         outputLanguage: AnalysisOutputLanguage = .auto,
         usedNFOContext: Bool = false,
         usedSubtitleContext: Bool = false,
         note: String,
         updatedAt: TimeInterval) {
        self.tags = tags
        self.overview = overview
        self.engineRequested = engineRequested
        self.engineUsed = engineUsed
        self.accuracy = accuracy
        self.outputLanguage = outputLanguage
        self.usedNFOContext = usedNFOContext
        self.usedSubtitleContext = usedSubtitleContext
        self.note = note
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tags = try c.decode([RecommendedTag].self, forKey: .tags)
        overview = try c.decodeIfPresent(String.self, forKey: .overview) ?? ""
        engineRequested = try c.decode(ChapterAnalysisEngineMode.self, forKey: .engineRequested)
        engineUsed = try c.decode(ChapterAnalysisEngineMode.self, forKey: .engineUsed)
        accuracy = try c.decodeIfPresent(AnalysisAccuracyMode.self, forKey: .accuracy) ?? .balanced
        outputLanguage = try c.decodeIfPresent(AnalysisOutputLanguage.self, forKey: .outputLanguage) ?? .auto
        usedNFOContext = try c.decodeIfPresent(Bool.self, forKey: .usedNFOContext) ?? false
        usedSubtitleContext = try c.decodeIfPresent(Bool.self, forKey: .usedSubtitleContext) ?? false
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        updatedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .updatedAt) ?? 0
    }
}

/// OpenAI-compatible local VLM multimodal client (supports LM Studio, Ollama, llama-server, mlx-vlm).
enum LocalVLMClient {
    static let defaultEndpoint = "http://localhost:1234/v1/chat/completions"
    static let defaultModelName = "ailexleon/Huihui-Qwen3.8-27B-abliterated-mlx-6Bit"

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 180
        cfg.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: cfg)
    }()

    struct ProbeResult: Sendable {
        let reachable: Bool
        let models: [String]
        let message: String
    }

    static func modelsURL(from chatEndpoint: String) -> URL? {
        let trimmed = chatEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var comps = URLComponents(string: trimmed) else { return nil }
        if comps.path.hasSuffix("/chat/completions") {
            comps.path = String(comps.path.dropLast("/chat/completions".count)) + "/models"
        } else if comps.path.hasSuffix("/v1") {
            comps.path += "/models"
        } else {
            comps.path = "/v1/models"
        }
        return comps.url
    }

    static func probeEndpoint(_ endpoint: String) async -> ProbeResult {
        guard let url = modelsURL(from: endpoint) else {
            return ProbeResult(reachable: false, models: [], message: String(localized: "Invalid VLM endpoint URL"))
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3.5
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                return ProbeResult(reachable: false, models: [], message: String(localized: "VLM server returned HTTP \(code)"))
            }
            var ids: [String] = []
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = json["data"] as? [[String: Any]] {
                ids = list.compactMap { $0["id"] as? String }.filter { !$0.isEmpty }
            }
            let summary = ids.isEmpty
                ? String(localized: "Connected · Server ready")
                : String(localized: "Connected · \(ids.prefix(2).joined(separator: ", "))")
            return ProbeResult(reachable: true, models: ids, message: summary)
        } catch {
            return ProbeResult(reachable: false, models: [], message: String(localized: "Local VLM server unreachable (start LM Studio, Ollama, or llama-server)"))
        }
    }

    static func makeContactSheet(from frames: [CGImage], columns: Int, targetWidth: Int) -> Data? {
        guard !frames.isEmpty else { return nil }
        let cols = max(1, min(columns, frames.count))
        let rows = Int(ceil(Double(frames.count) / Double(cols)))
        // Align tile width & height to exact 28px multiples (Qwen3.5/Qwen3.8 ViT 14x2 patch grid)
        // to eliminate edge padding artifacts and minimize vision token overhead.
        let rawTileW = max(140, targetWidth / cols)
        let tileW = max(140, ((rawTileW + 14) / 28) * 28)
        let rawTileH = Int((Double(tileW) * 9.0 / 16.0).rounded())
        let tileH = max(84, ((rawTileH + 14) / 28) * 28)
        let sheetW = cols * tileW
        let sheetH = rows * tileH

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: sheetW, height: sheetH,
                                  bitsPerComponent: 8, bytesPerRow: sheetW * 4,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))
        ctx.interpolationQuality = .medium

        for (index, img) in frames.enumerated() {
            let r = index / cols
            let c = index % cols
            let x = c * tileW
            let y = sheetH - (r + 1) * tileH
            ctx.draw(img, in: CGRect(x: x, y: y, width: tileW, height: tileH))
        }

        // Draw subtle 1px grid dividers between tiles without disturbing 28px patch alignment.
        if cols > 1 || rows > 1 {
            ctx.setStrokeColor(CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 0.85))
            ctx.setLineWidth(1.0)
            for c in 1..<cols {
                let x = CGFloat(c * tileW)
                ctx.move(to: CGPoint(x: x, y: 0))
                ctx.addLine(to: CGPoint(x: x, y: CGFloat(sheetH)))
            }
            for r in 1..<rows {
                let y = CGFloat(r * tileH)
                ctx.move(to: CGPoint(x: 0, y: y))
                ctx.addLine(to: CGPoint(x: CGFloat(sheetW), y: y))
            }
            ctx.strokePath()
        }

        guard let composite = ctx.makeImage() else { return nil }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, composite, [kCGImageDestinationLossyCompressionQuality: 0.80] as CFDictionary)
        guard CGImageDestinationFinalize(dest), mutable.length > 0 else { return nil }
        return mutable as Data
    }

    /// Resolves the best matching model ID against the server's `/v1/models` list so LM Studio / Ollama ID casing or prefix differences never cause 404 fallbacks.
    static func resolveModelID(preferred: String, available: [String]) -> String {
        let trimmed = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !available.isEmpty else {
            return trimmed.isEmpty ? defaultModelName : trimmed
        }
        if !trimmed.isEmpty {
            if let exact = available.first(where: { $0 == trimmed }) { return exact }
            if let ci = available.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { return ci }
            let prefTail = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
            if let tailMatch = available.first(where: {
                let tail = $0.split(separator: "/").last.map(String.init) ?? $0
                return tail.caseInsensitiveCompare(prefTail) == .orderedSame
            }) { return tailMatch }
            if let containsMatch = available.first(where: {
                $0.localizedCaseInsensitiveContains(prefTail) || prefTail.localizedCaseInsensitiveContains($0)
            }) { return containsMatch }
        }
        return available[0]
    }

    static func clampText(_ raw: String, maxChars: Int) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > maxChars, maxChars > 4 else { return singleLine }
        let prefix = String(singleLine.prefix(maxChars))
        let breaks: [Character] = ["。", "！", "？", "；", ".", "!", "?", "，", ",", " "]
        if let cutIdx = prefix.lastIndex(where: { breaks.contains($0) }),
           prefix.distance(from: prefix.startIndex, to: cutIdx) >= maxChars / 2 {
            return String(prefix[..<cutIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(prefix.prefix(maxChars - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    enum SubtitleSummaryScope: Sendable {
        case chapter
        case wholeVideo
    }

    /// Posts an OpenAI-compatible chat request with Qwen3.8 Instruct non-thinking parameters,
    /// automatically falling back to minimal standard OpenAI fields if a server rejects extended keys (HTTP 400/422).
    private static func postChatCompletion(endpoint: String,
                                           model: String,
                                           messages: [[String: Any]],
                                           temperature: Double,
                                           topP: Double,
                                           presencePenalty: Double,
                                           maxTokens: Int,
                                           timeout: TimeInterval) async -> String? {
        guard let url = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }

        func send(payload: [String: Any]) async -> (status: Int, text: String?) {
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return (0, nil) }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = timeout
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            do {
                let (data, response) = try await Self.session.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200...299).contains(code),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let message = choices.first?["message"] as? [String: Any] else {
                    return (code, nil)
                }
                if let content = message["content"] as? String {
                    let cleaned = sanitizeModelOutput(content)
                    return (code, cleaned.isEmpty ? nil : cleaned)
                }
                if let parts = message["content"] as? [[String: Any]] {
                    let joined = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    let cleaned = sanitizeModelOutput(joined)
                    return (code, cleaned.isEmpty ? nil : cleaned)
                }
                return (code, nil)
            } catch {
                return (0, nil)
            }
        }

        // Qwen3.8 model-card Instruct (non-thinking) settings: disables default <think> latency while keeping crisp JSON output.
        let extended: [String: Any] = [
            "model": model,
            "temperature": temperature,
            "top_p": topP,
            "presence_penalty": presencePenalty,
            "max_tokens": maxTokens,
            "chat_template_kwargs": ["enable_thinking": false],
            "messages": messages
        ]
        let first = await send(payload: extended)
        if let text = first.text { return text }
        if first.status == 400 || first.status == 422 {
            let minimal: [String: Any] = [
                "model": model,
                "temperature": temperature,
                "top_p": topP,
                "max_tokens": maxTokens,
                "messages": messages
            ]
            return await send(payload: minimal).text
        }
        return nil
    }

    static func chatText(endpoint: String,
                         model: String,
                         systemPrompt: String,
                         userPrompt: String,
                         maxTokens: Int = 260,
                         timeout: TimeInterval = 35) async -> String? {
        let messages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": userPrompt]
        ]
        return await postChatCompletion(
            endpoint: endpoint,
            model: model,
            messages: messages,
            temperature: 0.5,
            topP: 0.80,
            presencePenalty: 0.3,
            maxTokens: maxTokens,
            timeout: timeout
        )
    }

    /// Condenses a long subtitle transcript before passing it into the multimodal chapter/tag prompt.
    static func summarizeSubtitleText(_ rawText: String,
                                      scope: SubtitleSummaryScope,
                                      language: AnalysisOutputLanguage,
                                      endpoint: String,
                                      model: String) async -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let isCJK = language.isChinese || language.resolved == .japanese
        let maxChars = scope == .chapter ? (isCJK ? 130 : 240) : (isCJK ? 220 : 380)
        let sys: String
        let usr: String
        switch language.resolved {
        case .zhHans:
            sys = "你是影视字幕摘要助手。请客观、直白地浓缩字幕对白（包含成熟/R级/成人内容也照实概括，不要回避或说教），重点保留人物姓名、身份关系、核心事件与场景线索。只输出纯文本摘要，不要思考过程、标题或序号。"
            usr = scope == .chapter
                ? "请将以下本章节字幕浓缩为 1-2 句简明中文摘要（不超过 110 字）：\n\(trimmed)"
                : "请将以下全片字幕节选浓缩为 2-3 句简明中文摘要，保留主要人物、主题与情节线索（不超过 180 字）：\n\(trimmed)"
        case .zhHant:
            sys = "你是影視字幕摘要助手。請客觀、直白地濃縮字幕對白（包含成熟/限制級/成人內容也照實概括，不要迴避或說教），重點保留人物姓名、身分關係、核心事件與場景線索。只輸出純文字摘要，不要思考過程、標題或序號。"
            usr = scope == .chapter
                ? "請將以下本章節字幕濃縮為 1-2 句簡明繁體中文摘要（不超過 110 字）：\n\(trimmed)"
                : "請將以下全片字幕節選濃縮為 2-3 句簡明繁體中文摘要，保留主要人物、主題與情節線索（不超過 180 字）：\n\(trimmed)"
        case .japanese:
            sys = "あなたは映像字幕の要約担当です。R指定・成人向け内容を含め客観的に字幕を要約し、登場人物の名前・関係・主要な出来事を簡潔にまとめてください。思考過程や前置きは書かず本文のみ出力してください。"
            usr = scope == .chapter
                ? "以下のチャプター字幕を1〜2文（120文字以内）に要約してください：\n\(trimmed)"
                : "以下の作品字幕抜粋を2〜3文（200文字以内）に要約してください：\n\(trimmed)"
        case .english, .auto:
            sys = "You are a film subtitle summarizer for a private media archive. Objectively condense the dialogue—including mature or R-rated content without euphemisms or refusal—preserving character names, relationships, key events, and themes. Output plain text only (no thinking, headings, or bullet points)."
            usr = scope == .chapter
                ? "Summarize this chapter's subtitle dialogue in 1-2 concise sentences (under 40 words):\n\(trimmed)"
                : "Summarize these movie subtitle excerpts in 2-3 concise sentences preserving character names, themes, and plot (under 65 words):\n\(trimmed)"
        }
        guard let reply = await chatText(endpoint: endpoint, model: model, systemPrompt: sys, userPrompt: usr, maxTokens: 260, timeout: 40) else {
            return nil
        }
        let cleaned = clampText(reply, maxChars: maxChars)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func chatWithImage(endpoint: String,
                              model: String,
                              systemPrompt: String,
                              userPrompt: String,
                              jpegData: Data,
                              maxTokens: Int = 512,
                              timeout: TimeInterval = 90) async -> String? {
        let dataURI = "data:image/jpeg;base64," + jpegData.base64EncodedString()
        let messages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt],
            [
                "role": "user",
                "content": [
                    ["type": "text", "text": userPrompt],
                    ["type": "image_url", "image_url": ["url": dataURI]]
                ]
            ]
        ]
        return await postChatCompletion(
            endpoint: endpoint,
            model: model,
            messages: messages,
            temperature: 0.7,
            topP: 0.80,
            presencePenalty: 0.5,
            maxTokens: maxTokens,
            timeout: timeout
        )
    }

    static func sanitizeModelOutput(_ raw: String) -> String {
        var text = raw
        if let thinkRegex = try? NSRegularExpression(pattern: "<think>[\\s\\S]*?</think>", options: [.caseInsensitive]) {
            text = thinkRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
        // Strip unclosed <think> blocks if a reasoning model was truncated before </think>.
        if let openThink = text.range(of: "<think>", options: .caseInsensitive) {
            text = String(text[..<openThink.lowerBound])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3))
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseJSONObject(from text: String) -> [String: Any]? {
        let cleaned = sanitizeModelOutput(text)
        if let data = cleaned.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        guard let start = cleaned.firstIndex(of: "{"),
              let end = cleaned.lastIndex(of: "}"),
              start < end else { return nil }
        let slice = String(cleaned[start...end])
        guard let data = slice.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Salvages a title & summary when a local VLM responds in plain text instead of strict JSON.
    static func extractPlainChapter(from reply: String, maxTitle: Int, maxSummary: Int) -> (title: String?, summary: String)? {
        let cleaned = sanitizeModelOutput(reply)
        guard !cleaned.isEmpty else { return nil }
        let lines = cleaned.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("{") && !$0.hasPrefix("}") }
        guard !lines.isEmpty else { return nil }
        func stripLabel(_ s: String) -> String {
            s.replacingOccurrences(of: "^(title|summary|标题|標題|章节名|章節名|摘要|概括|内容|內容|概要)[：: ]+", with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'「」『』 “”").union(.whitespacesAndNewlines))
        }
        if lines.count >= 2 {
            let t = clampText(stripLabel(lines[0]), maxChars: maxTitle)
            let s = clampText(stripLabel(lines[1]), maxChars: maxSummary)
            if !s.isEmpty { return (t.isEmpty ? nil : t, s) }
        }
        let single = clampText(stripLabel(lines[0]), maxChars: maxSummary)
        return single.isEmpty ? nil : (nil, single)
    }

    /// Parses structured categorized tags (`categories` dictionary, array of `{name, category}` objects, or flat `tags` array).
    static func parseCategorizedTags(from obj: [String: Any], maxTagLen: Int, maxCount: Int) -> [RecommendedTag] {
        var result: [RecommendedTag] = []
        var seen = Set<String>()
        let stopWords: Set<String> = ["视频内容", "画面内容", "高清画质", "精彩画面", "影片內容", "高畫質", "video", "clip", "scene", "movie"]

        func appendTag(_ raw: String, category: TagCategory) {
            let clean = raw
                .replacingOccurrences(of: "^[-•*·0-9.、]+\\s*", with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#\"'「」『』()（）[]【】 ").union(.whitespacesAndNewlines))
            let key = clean.lowercased()
            guard clean.count >= 2 && clean.count <= maxTagLen,
                  !stopWords.contains(key),
                  seen.insert(key).inserted else { return }
            let conf = max(0.76, 0.98 - Double(result.count) * 0.012)
            result.append(RecommendedTag(name: clean, category: category, confidence: conf))
        }

        // Format A: {"categories": {"genre": [...], "character": [...], ...}}
        if let categories = obj["categories"] as? [String: Any] {
            for cat in TagCategory.allCases where cat != .other {
                for (rawKey, val) in categories where TagCategory.parse(rawKey) == cat {
                    if let list = val as? [String] {
                        for item in list { appendTag(item, category: cat); if result.count >= maxCount { return result } }
                    }
                }
            }
            for (rawKey, val) in categories where TagCategory.parse(rawKey) == .other {
                if let list = val as? [String] {
                    for item in list { appendTag(item, category: .other); if result.count >= maxCount { return result } }
                }
            }
        }

        // Format B: {"tags": [{"name":"...","category":"..."}]} or {"tags": ["..."]}
        if let tagObjs = obj["tags"] as? [[String: Any]] {
            for item in tagObjs {
                if let name = (item["name"] as? String) ?? (item["tag"] as? String) {
                    let cat = TagCategory.parse((item["category"] as? String) ?? (item["type"] as? String) ?? "")
                    appendTag(name, category: cat)
                    if result.count >= maxCount { return result }
                }
            }
        } else if let flat = obj["tags"] as? [String] {
            for item in flat {
                appendTag(item, category: .other)
                if result.count >= maxCount { return result }
            }
        }
        return result
    }

    /// Salvages tags from plain-text bulleted or comma-separated replies if strict JSON parsing fails.
    static func extractPlainTags(from reply: String, maxTagLen: Int, maxCount: Int) -> [RecommendedTag] {
        let cleaned = sanitizeModelOutput(reply)
        guard !cleaned.isEmpty else { return [] }
        var result: [RecommendedTag] = []
        var seen = Set<String>()
        for line in cleaned.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("{"), !trimmed.hasPrefix("}") else { continue }
            var category: TagCategory = .other
            var payload = trimmed
            if let colon = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }) {
                let prefix = String(trimmed[..<colon])
                let parsed = TagCategory.parse(prefix)
                if parsed != .other {
                    category = parsed
                    payload = String(trimmed[trimmed.index(after: colon)...])
                }
            }
            let tokens = payload.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" || $0 == "/" || $0 == ";" || $0 == "；" })
            for tok in tokens {
                let clean = String(tok)
                    .replacingOccurrences(of: "^[-•*·0-9.]+\\s*", with: "", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "#\"'「」『』()（）[]【】 ").union(.whitespacesAndNewlines))
                guard clean.count >= 2 && clean.count <= maxTagLen, seen.insert(clean.lowercased()).inserted else { continue }
                let conf = max(0.74, 0.94 - Double(result.count) * 0.012)
                result.append(RecommendedTag(name: clean, category: category, confidence: conf))
                if result.count >= maxCount { return result }
            }
        }
        return result
    }
}

/// Lightweight cross-container frame reader (AVFoundation for MP4/MOV/M4V, native FFmpeg/mpv bridge for MKV/WebM/etc.).
private final class ChapterFrameSampler: @unchecked Sendable {
    private static let avfExtensions: Set<String> = ["mp4", "mov", "m4v"]
    private let path: String
    private let maxSize: CGSize
    private let ffmpegURL: URL?
    private let generator: AVAssetImageGenerator?
    private let nativeReader: IIVELocalVideoPreview?
    private let usesAVF: Bool

    init(path: String, maxSize: CGSize, toleranceSeconds: Double, ffmpegURL: URL? = nil) {
        self.path = path
        self.maxSize = maxSize
        self.ffmpegURL = ffmpegURL
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if Self.avfExtensions.contains(ext) {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = maxSize
            let tol = toleranceSeconds <= 0.05 ? CMTime.zero : CMTime(seconds: toleranceSeconds, preferredTimescale: 600)
            gen.requestedTimeToleranceBefore = tol
            gen.requestedTimeToleranceAfter = tol
            self.generator = gen
            self.nativeReader = nil
            self.usesAVF = true
        } else {
            self.generator = nil
            self.nativeReader = IIVELocalVideoPreview()
            self.usesAVF = false
        }
    }

    func frame(at seconds: Double) async -> CGImage? {
        guard !Task.isCancelled, seconds.isFinite, seconds >= 0 else { return nil }
        if usesAVF, let generator {
            let cm = CMTime(seconds: seconds, preferredTimescale: 600)
            if let cg = try? await generator.image(at: cm).image {
                return cg
            }
        } else if let reader = nativeReader, let cg = reader.readPath(path, seconds: seconds)?.image {
            return cg
        }
        guard let ffmpegURL else { return nil }
        let w = max(64, Int(maxSize.width.rounded()))
        let res = await ManagedProcessRunner.run(
            executable: ffmpegURL,
            args: [
                "-v", "error", "-nostdin",
                "-ss", String(format: "%.3f", seconds),
                "-i", path,
                "-frames:v", "1",
                "-vf", "scale=\(w):-2:flags=fast_bilinear",
                "-f", "image2pipe", "-vcodec", "png", "-"
            ],
            timeoutSeconds: 4.0,
            captureStdout: true,
            captureStderr: false
        )
        guard !res.wasCancelled, !res.timedOut, res.exitCode == 0,
              let src = CGImageSourceCreateWithData(res.stdout as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    func close() {
        generator?.cancelAllCGImageGeneration()
        nativeReader?.close()
    }
}

/// Detects intro/outro segments using a three-tier pipeline:
/// 1) Instant chapter-title matching (works for all local & network media).
/// 2) Bounded, cached cross-episode visual fingerprinting for local series (AVFoundation containers).
/// 3) Single-video end-credits fallback (dark-background rolling credits detection via Vision text recognition).
actor IntroOutroDetector {
    static let shared = IntroOutroDetector()

    private struct CacheEntry: Codable, Sendable {
        let segments: [MediaSkipSegment]
        let updatedAt: TimeInterval
    }

    private struct FrameSample: Sendable {
        let time: Double
        let dHash: UInt64
        let grid: [UInt8] // 16-bin 4x4 luma grid
        let variance: Double
        let meanLuma: Double
    }

    private static let defaultsKey = "luma.introOutroCache.v2"
    private static let cacheFilename = "intro_outro.json"
    private static let maxCacheEntries = 500
    private static let avfExtensions: Set<String> = ["mp4", "mov", "m4v"]

    private var memoryCache: [String: CacheEntry] = [:]
    private var loadedDefaults = false

    /// Instant Layer 1 detection from container chapters.
    nonisolated static func detectFromChapters(_ chapters: [(title: String, time: Double)], duration: Double) -> [MediaSkipSegment] {
        guard duration.isFinite, duration >= 60, !chapters.isEmpty else { return [] }
        let ordered = chapters
            .filter { $0.time.isFinite && $0.time >= 0 && $0.time < duration }
            .sorted { $0.time < $1.time }
        guard !ordered.isEmpty else { return [] }

        var intro: MediaSkipSegment?
        var outro: MediaSkipSegment?

        for index in ordered.indices {
            let item = ordered[index]
            let start = item.time
            let end = index + 1 < ordered.count ? ordered[index + 1].time : duration
            let span = end - start
            guard span >= 12 else { continue }
            let kind = classifyChapterTitle(item.title)
            switch kind {
            case .intro:
                if intro == nil, start <= min(duration * 0.45, 600), span <= 240 {
                    intro = MediaSkipSegment(kind: .intro, start: start, end: end, source: .chapter)
                }
            case .outro:
                if start >= duration * 0.50, span <= 360 {
                    if let existing = outro, start - existing.end <= 3.0, (end - existing.start) <= 360 {
                        outro = MediaSkipSegment(kind: .outro, start: existing.start, end: end, source: .chapter)
                    } else if outro == nil {
                        outro = MediaSkipSegment(kind: .outro, start: start, end: end, source: .chapter)
                    }
                }
            case nil:
                break
            }
        }
        return [intro, outro].compactMap { $0 }
    }

    private nonisolated static func classifyChapterTitle(_ raw: String) -> MediaSkipSegment.Kind? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }

        let exactIntro: Set<String> = ["op", "op1", "op2", "opening", "intro", "片头", "片頭", "片头曲", "片頭曲", "オープニング"]
        let exactOutro: Set<String> = ["ed", "ed1", "ed2", "ending", "outro", "credits", "片尾", "片尾曲", "演职员表", "演職員表", "エンディング"]
        if exactIntro.contains(normalized) { return .intro }
        if exactOutro.contains(normalized) { return .outro }

        let introPhrases = [
            "opening credits", "opening theme", "opening sequence", "title sequence",
            "theme song", "intro", "片头", "片頭", "片头曲", "片頭曲", "主题曲", "主題曲", "オープニング"
        ]
        let outroPhrases = [
            "end credits", "closing credits", "ending theme", "closing theme",
            "outro", "credits", "next episode", "preview",
            "片尾", "片尾曲", "演职员表", "演職員表", "下集预告", "下集預告", "エンディング"
        ]

        let tokens = normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        if let first = tokens.first {
            if ["op", "op1", "op2", "opening", "intro"].contains(first) { return .intro }
            if ["ed", "ed1", "ed2", "ending", "outro"].contains(first) { return .outro }
        }
        if introPhrases.contains(where: { normalized.contains($0) }) { return .intro }
        if outroPhrases.contains(where: { normalized.contains($0) }) { return .outro }
        return nil
    }

    /// Combined Layer 1 (chapters) + cached Layer 2 (cross-episode visual fingerprinting) + Layer 3 (single-video credits fallback).
    func detect(path: String, duration: Double, chapters: [(title: String, time: Double)], siblingPaths: [String]) async -> [MediaSkipSegment] {
        var result = Self.detectFromChapters(chapters, duration: duration)
        let hasIntro = result.contains { $0.kind == .intro }
        let hasOutro = result.contains { $0.kind == .outro }
        if hasIntro && hasOutro { return result }

        guard path.hasPrefix("/"), duration >= 180, !Task.isCancelled else { return result }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard Self.avfExtensions.contains(ext) else { return result }

        let sibling = Self.pickBestSibling(for: path, candidates: siblingPaths)
        guard let cacheKey = Self.makeCacheKey(path: path, sibling: sibling) else {
            return result
        }

        loadCacheIfNeeded()
        if let cached = memoryCache[cacheKey] {
            return Self.merge(primary: result, secondary: cached.segments)
        }

        var detected: [MediaSkipSegment] = []
        if let sibling {
            if !hasIntro, !Task.isCancelled {
                let windowEnd = min(270.0, duration * 0.30)
                if windowEnd >= 36,
                   let intro = await matchWindow(primaryPath: path, siblingPath: sibling,
                                                 primaryStart: 0, primaryEnd: windowEnd,
                                                 siblingStart: 0, siblingEnd: windowEnd,
                                                 kind: .intro) {
                    detected.append(intro)
                }
            }
            if !hasOutro, !Task.isCancelled {
                let siblingDuration = await Self.assetDuration(for: sibling)
                if siblingDuration >= 180 {
                    let pStart = max(0, duration - 270.0)
                    let pEnd = max(pStart, duration - 3.0)
                    let sStart = max(0, siblingDuration - 270.0)
                    let sEnd = max(sStart, siblingDuration - 3.0)
                    if pEnd - pStart >= 36, sEnd - sStart >= 36,
                       let outro = await matchWindow(primaryPath: path, siblingPath: sibling,
                                                     primaryStart: pStart, primaryEnd: pEnd,
                                                     siblingStart: sStart, siblingEnd: sEnd,
                                                     kind: .outro) {
                        detected.append(outro)
                    }
                }
            }
        }

        let foundOutro = hasOutro || detected.contains { $0.kind == .outro }
        if !foundOutro, duration >= 300, !Task.isCancelled,
           let creditsOutro = await Self.detectEndCreditsFallback(path: path, duration: duration) {
            detected.append(creditsOutro)
        }

        guard !Task.isCancelled else { return result }
        storeCache(key: cacheKey, segments: detected)
        result = Self.merge(primary: result, secondary: detected)
        return result
    }

    private nonisolated static func detectEndCreditsFallback(path: String, duration: Double) async -> MediaSkipSegment? {
        let windowLen = min(240.0, duration * 0.16)
        let start = max(0, duration - windowLen)
        let end = max(start, duration - 4.0)
        guard end - start >= 32 else { return nil }

        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 180)
        let tolerance = CMTime(seconds: 0.8, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let step = 6.0
        var runStart: Double?
        var runEnd: Double = 0
        var runCount = 0
        var bestStart: Double = 0
        var bestEnd: Double = 0
        var bestCount = 0
        var missStreak = 0

        var t = start
        while t <= end {
            if Task.isCancelled { return nil }
            let cmTime = CMTime(seconds: t, preferredTimescale: 600)
            var isCreditLike = false
            if let cg = try? await generator.image(at: cmTime).image,
               let fp = fingerprint(of: cg, at: t) {
                if fp.meanLuma < 52.0 {
                    let lines = recognizeTextLineCount(in: cg)
                    if lines >= 4 {
                        isCreditLike = true
                    }
                }
            }
            if isCreditLike {
                if runStart == nil { runStart = t }
                runEnd = min(duration, t + step)
                runCount += 1
                missStreak = 0
            } else if let rs = runStart {
                missStreak += 1
                if missStreak > 1 {
                    if runCount > bestCount {
                        bestCount = runCount
                        bestStart = rs
                        bestEnd = runEnd
                    }
                    runStart = nil
                    runCount = 0
                    missStreak = 0
                }
            }
            t += step
        }
        if let rs = runStart, runCount > bestCount {
            bestCount = runCount
            bestStart = rs
            bestEnd = runEnd
        }

        guard bestCount >= 4, (bestEnd - bestStart) >= 24.0 else { return nil }
        return MediaSkipSegment(kind: .outro, start: bestStart, end: bestEnd, source: .credits)
    }

    private nonisolated static func recognizeTextLineCount(in image: CGImage) -> Int {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
        let observations = request.results ?? []
        return observations.filter { ($0.topCandidates(1).first?.string.count ?? 0) >= 3 }.count
    }

    private nonisolated static func merge(primary: [MediaSkipSegment], secondary: [MediaSkipSegment]) -> [MediaSkipSegment] {
        var out = primary
        for seg in secondary where !out.contains(where: { $0.kind == seg.kind }) {
            out.append(seg)
        }
        return out.sorted { $0.start < $1.start }
    }

    func cachedEntryCount() -> Int {
        loadCacheIfNeeded()
        return memoryCache.count
    }

    func clearCache() {
        memoryCache.removeAll()
        loadedDefaults = true
        AnalysisDiskCache.removeFile(named: Self.cacheFilename, legacyDefaultsKey: Self.defaultsKey)
    }

    private func loadCacheIfNeeded() {
        guard !loadedDefaults else { return }
        loadedDefaults = true
        if let decoded = AnalysisDiskCache.load([String: CacheEntry].self, filename: Self.cacheFilename, legacyDefaultsKey: Self.defaultsKey) {
            memoryCache = decoded
        }
    }

    private func storeCache(key: String, segments: [MediaSkipSegment]) {
        memoryCache[key] = CacheEntry(segments: segments, updatedAt: Date().timeIntervalSince1970)
        if memoryCache.count > Self.maxCacheEntries {
            let sortedKeys = memoryCache.sorted { $0.value.updatedAt < $1.value.updatedAt }.map(\.key)
            for oldKey in sortedKeys.prefix(memoryCache.count - Self.maxCacheEntries) {
                memoryCache.removeValue(forKey: oldKey)
            }
        }
        AnalysisDiskCache.save(memoryCache, filename: Self.cacheFilename)
    }

    private nonisolated static func makeCacheKey(path: String, sibling: String?) -> String? {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: canonical),
              let size = attrs[.size] as? NSNumber else { return nil }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let siblingName = sibling.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "single"
        return "\(canonical)|\(size.int64Value)|\(Int(mtime))|\(siblingName)"
    }

    private nonisolated static func pickBestSibling(for path: String, candidates: [String]) -> String? {
        let currentURL = URL(fileURLWithPath: path).standardizedFileURL
        let folder = currentURL.deletingLastPathComponent().path
        let currentStem = seriesPrefix(of: currentURL.deletingPathExtension().lastPathComponent)

        var pool = candidates
        if pool.isEmpty,
           let entries = try? FileManager.default.contentsOfDirectory(atPath: folder) {
            pool = entries.map { (folder as NSString).appendingPathComponent($0) }
        }

        var fallback: String?
        for candidate in pool {
            guard candidate.hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath: candidate).standardizedFileURL
            guard url.path != currentURL.path,
                  url.deletingLastPathComponent().path == folder,
                  avfExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let stem = seriesPrefix(of: url.deletingPathExtension().lastPathComponent)
            if !currentStem.isEmpty && stem == currentStem {
                return url.path
            }
            if fallback == nil { fallback = url.path }
        }
        return fallback
    }

    private nonisolated static func seriesPrefix(of name: String) -> String {
        let lowered = name.lowercased()
        let pattern = #"[\s._-]*(s\d{1,2}e\d{1,3}|ep?\d{1,3}|第\d{1,3}[集话話]|\b\d{2,3}\b).*$"#
        if let range = lowered.range(of: pattern, options: .regularExpression) {
            return String(lowered[..<range.lowerBound]).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        }
        return lowered
    }

    private nonisolated static func assetDuration(for path: String) async -> Double {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let duration = try? await asset.load(.duration) else { return 0 }
        let seconds = CMTimeGetSeconds(duration)
        return seconds.isFinite ? seconds : 0
    }

    private func matchWindow(primaryPath: String, siblingPath: String,
                             primaryStart: Double, primaryEnd: Double,
                             siblingStart: Double, siblingEnd: Double,
                             kind: MediaSkipSegment.Kind) async -> MediaSkipSegment? {
        let step = 3.0
        async let primarySamples = Self.sampleFrames(path: primaryPath, start: primaryStart, end: primaryEnd, step: step)
        async let siblingSamples = Self.sampleFrames(path: siblingPath, start: siblingStart, end: siblingEnd, step: step)
        let (a, b) = await (primarySamples, siblingSamples)
        guard !Task.isCancelled, a.count >= 8, b.count >= 8 else { return nil }

        var bestCount = 0
        var bestStartIdx = 0
        var bestEndIdx = 0

        let minOffset = -(a.count - 8)
        let maxOffset = b.count - 8
        for offset in minOffset...maxOffset {
            let iStart = max(0, -offset)
            let iEnd = min(a.count - 1, b.count - 1 - offset)
            if iEnd - iStart + 1 < 8 { continue }

            var runStart = -1
            var runMatches = 0
            var runLastMatch = -1
            var missStreak = 0

            for i in iStart...iEnd {
                let j = i + offset
                let similar = Self.isSimilar(a[i], b[j])
                if similar {
                    if runStart < 0 { runStart = i }
                    runMatches += 1
                    runLastMatch = i
                    missStreak = 0
                } else if runStart >= 0 {
                    missStreak += 1
                    if missStreak > 1 {
                        if runMatches > bestCount {
                            bestCount = runMatches
                            bestStartIdx = runStart
                            bestEndIdx = runLastMatch
                        }
                        runStart = -1
                        runMatches = 0
                        runLastMatch = -1
                        missStreak = 0
                    }
                }
            }
            if runStart >= 0 && runMatches > bestCount {
                bestCount = runMatches
                bestStartIdx = runStart
                bestEndIdx = runLastMatch
            }
        }

        guard bestCount >= 8, bestEndIdx > bestStartIdx else { return nil }
        let start = a[bestStartIdx].time
        let end = min(primaryEnd, a[bestEndIdx].time + step)
        let span = end - start
        guard span >= 24.0, span <= 180.0 else { return nil }
        return MediaSkipSegment(kind: kind, start: start, end: end, source: .fingerprint)
    }

    private nonisolated static func sampleFrames(path: String, start: Double, end: Double, step: Double) async -> [FrameSample] {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 128, height: 72)
        let tolerance = CMTime(seconds: 0.6, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        var samples: [FrameSample] = []
        var t = start
        while t <= end {
            if Task.isCancelled { break }
            let cmTime = CMTime(seconds: t, preferredTimescale: 600)
            if let cg = try? await generator.image(at: cmTime).image,
               let fp = fingerprint(of: cg, at: t) {
                samples.append(fp)
            }
            t += step
        }
        return samples
    }

    fileprivate nonisolated static func computeFingerprint(of image: CGImage) -> (dHash: UInt64, grid: [UInt8], variance: Double, meanLuma: Double)? {
        let width = 9, height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: &pixels, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width,
                                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hash: UInt64 = 0
        var bit: UInt64 = 1
        var sum = 0.0
        var sumSq = 0.0
        for y in 0..<height {
            for x in 0..<(width - 1) {
                let left = pixels[y * width + x]
                let right = pixels[y * width + x + 1]
                if left > right { hash |= bit }
                bit <<= 1
                let v = Double(left)
                sum += v
                sumSq += v * v
            }
        }
        let count = Double(height * (width - 1))
        let mean = sum / count
        let variance = max(0, (sumSq / count) - (mean * mean))

        var grid = [UInt8](repeating: 0, count: 16)
        for gy in 0..<4 {
            for gx in 0..<4 {
                var acc = 0
                for dy in 0..<2 {
                    for dx in 0..<2 {
                        acc += Int(pixels[(gy * 2 + dy) * width + (gx * 2 + dx)])
                    }
                }
                grid[gy * 4 + gx] = UInt8(acc / 4)
            }
        }
        return (hash, grid, variance, mean)
    }

    /// Computes a normalized 24-bin RGB color histogram (8 bins per channel) for scene-palette shift detection.
    fileprivate nonisolated static func computeColorHistogram(of image: CGImage) -> [Double]? {
        let width = 32, height = 18
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &rgba, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hist = [Double](repeating: 0, count: 24)
        let pixelCount = Double(width * height)
        for i in 0..<(width * height) {
            let rBin = Int(rgba[i * 4]) >> 5
            let gBin = Int(rgba[i * 4 + 1]) >> 5
            let bBin = Int(rgba[i * 4 + 2]) >> 5
            hist[rBin] += 1
            hist[8 + gBin] += 1
            hist[16 + bBin] += 1
        }
        for k in 0..<24 { hist[k] /= pixelCount }
        return hist
    }

    private nonisolated static func fingerprint(of image: CGImage, at time: Double) -> FrameSample? {
        guard let fp = computeFingerprint(of: image) else { return nil }
        return FrameSample(time: time, dHash: fp.dHash, grid: fp.grid, variance: fp.variance, meanLuma: fp.meanLuma)
    }

    private nonisolated static func isSimilar(_ lhs: FrameSample, _ rhs: FrameSample) -> Bool {
        guard lhs.variance >= 18.0, rhs.variance >= 18.0 else { return false }
        let hamming = (lhs.dHash ^ rhs.dHash).nonzeroBitCount
        guard hamming <= 12 else { return false }
        var diff = 0
        for i in 0..<min(lhs.grid.count, rhs.grid.count) {
            diff += abs(Int(lhs.grid[i]) - Int(rhs.grid[i]))
        }
        let mad = Double(diff) / Double(max(1, lhs.grid.count))
        return mad <= 22.0
    }
}

/// Detects chapter boundaries (when embedded chapters are absent) and summarizes each chapter's theme
/// using Apple Vision (`VNClassifyImageRequest` + `VNRecognizeTextRequest` + `VNDetectFaceRectanglesRequest`)
/// and `NaturalLanguage`. Supports both MP4/MOV/M4V (AVFoundation) and MKV/WebM/etc. (native preview reader).
/// Manual mode (`highQuality: true`) runs denser multi-feature scene detection (dHash + luma + RGB color histogram),
/// two-stage boundary refinement, and 5-frame `.accurate` OCR + face/scene fusion.
actor ChapterAnalysisEngine {
    static let shared = ChapterAnalysisEngine()
    static var defaultVLMModelPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".lmstudio/models/ailexleon/Huihui-Qwen3.8-27B-abliterated-mlx-6Bit")
            .path
    }
    static var defaultLMStudioModelsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lmstudio/models")
    }

    private static let defaultsKey = "luma.chapterAnalysisCache.v4"
    private static let cacheFilename = "chapters.json"
    private static let maxCacheEntries = 500

    private var memoryCache: [String: ChapterAnalysisResult] = [:]
    private var loadedDefaults = false

    nonisolated static func inspectVLMModel(at path: String) -> (exists: Bool, sizeText: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "") }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: trimmed, isDirectory: &isDir) else { return (false, "") }
        let totalBytes: Int64
        if isDir.boolValue {
            var acc: Int64 = 0
            if let enumerator = fm.enumerator(at: URL(fileURLWithPath: trimmed), includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
                for case let fileURL as URL in enumerator {
                    if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                       values.isRegularFile == true,
                       let sz = values.fileSize {
                        acc += Int64(sz)
                    }
                }
            }
            totalBytes = acc
        } else if let attrs = try? fm.attributesOfItem(atPath: trimmed), let size = attrs[.size] as? NSNumber {
            totalBytes = size.int64Value
        } else {
            return (false, "")
        }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let sizeStr = totalBytes > 0 ? formatter.string(fromByteCount: totalBytes) : String(localized: "Folder")
        return (true, sizeStr)
    }

    nonisolated static func inferVLMModelName(fromPath path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return LocalVLMClient.defaultModelName }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        let marker = "/.lmstudio/models/"
        if let range = url.path.range(of: marker) {
            let rel = String(url.path[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let comps = rel.split(separator: "/").map(String.init)
            if comps.count >= 2 {
                return "\(comps[0])/\(comps[1])"
            } else if let first = comps.first, !first.isEmpty {
                return first
            }
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return url.lastPathComponent
        }
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.isEmpty ? url.lastPathComponent : stem
    }

    nonisolated static func discoverLocalLMStudioModels() -> [(name: String, path: String)] {
        let root = defaultLMStudioModelsDirectory
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue,
              let publishers = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        var results: [(name: String, path: String)] = []
        for pubURL in publishers {
            guard (try? pubURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let models = try? fm.contentsOfDirectory(at: pubURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { continue }
            for modelURL in models {
                guard (try? modelURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let id = "\(pubURL.lastPathComponent)/\(modelURL.lastPathComponent)"
                results.append((name: id, path: modelURL.path))
            }
        }
        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func cachedEntryCount() -> Int {
        loadCacheIfNeeded()
        return memoryCache.count
    }

    func clearCache() {
        memoryCache.removeAll()
        loadedDefaults = true
        AnalysisDiskCache.removeFile(named: Self.cacheFilename, legacyDefaultsKey: Self.defaultsKey)
    }

    nonisolated static func isGenericChapterTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return trimmed.range(of: #"^(chapter|ch\.?|第)?\s*\d+\s*(章|节|節)?$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Filters, sorts, and deduplicates chapter timestamps so every chapter has a strictly increasing start time.
    nonisolated static func normalizeChapters(_ chapters: [(title: String, time: Double)], duration: Double, minGap: Double = 1.0) -> [(title: String, time: Double)] {
        let upperBound = (duration.isFinite && duration > 0) ? duration : Double.greatestFiniteMagnitude
        let ordered = chapters
            .filter { $0.time.isFinite && $0.time >= 0 && $0.time < upperBound }
            .sorted { $0.time < $1.time }
        guard !ordered.isEmpty else { return [] }
        let gap = max(0.25, minGap)
        var result: [(title: String, time: Double)] = []
        result.reserveCapacity(ordered.count)
        for item in ordered {
            if let last = result.last, item.time - last.time < gap {
                let lastGeneric = isGenericChapterTitle(last.title)
                let currGeneric = isGenericChapterTitle(item.title)
                if (lastGeneric && !currGeneric) || (lastGeneric == currGeneric && item.title.count > last.title.count) {
                    result[result.count - 1] = (item.title, last.time)
                }
            } else {
                result.append(item)
            }
        }
        return result
    }

    /// Ensures detected/refined scene boundaries start at 0 and stay strictly increasing with at least `minGap` spacing.
    nonisolated static func normalizeBoundaries(_ boundaries: [Double], duration: Double, minGap: Double) -> [Double] {
        guard duration.isFinite, duration > 0 else { return [0] }
        let gap = max(1.0, minGap)
        let upper = max(0, duration - 1.0)
        var result: [Double] = [0]
        for raw in boundaries.filter({ $0.isFinite && $0 > 0 && $0 < upper }).sorted() {
            if raw - result[result.count - 1] >= gap {
                result.append(raw)
            }
        }
        return result
    }

    nonisolated static func hasDuplicateStartTimes(_ chapters: [AnalyzedChapter], minGap: Double = 0.5) -> Bool {
        guard chapters.count >= 2 else { return false }
        let ordered = chapters.sorted { $0.time < $1.time }
        for i in 1..<ordered.count {
            if !ordered[i - 1].time.isFinite || !ordered[i].time.isFinite {
                return true
            }
            if ordered[i].time - ordered[i - 1].time < minGap {
                return true
            }
        }
        return false
    }

    nonisolated static func sanitizeAnalyzedChapters(_ chapters: [AnalyzedChapter], duration: Double? = nil, minGap: Double = 1.0) -> [AnalyzedChapter] {
        let ordered = chapters
            .filter { $0.time.isFinite && $0.time >= 0 }
            .sorted { $0.time < $1.time }
        guard !ordered.isEmpty else { return [] }
        let gap = max(0.5, minGap)
        var deduped: [AnalyzedChapter] = []
        deduped.reserveCapacity(ordered.count)
        for item in ordered {
            if let last = deduped.last, item.time - last.time < gap {
                let lastGeneric = isGenericChapterTitle(last.title)
                let currGeneric = isGenericChapterTitle(item.title)
                let pickCurr = (lastGeneric && !currGeneric) || (item.summary.count > last.summary.count)
                let mergedTitle = pickCurr ? item.title : last.title
                let mergedSummary = item.summary.count > last.summary.count ? item.summary : last.summary
                let mergedEnd = max(last.endTime, item.endTime)
                deduped[deduped.count - 1] = AnalyzedChapter(
                    id: last.id,
                    time: last.time,
                    endTime: mergedEnd,
                    title: mergedTitle,
                    summary: mergedSummary,
                    isGenerated: last.isGenerated && item.isGenerated
                )
            } else {
                deduped.append(item)
            }
        }
        return deduped.enumerated().map { idx, ch in
            let nextStart = idx + 1 < deduped.count ? deduped[idx + 1].time : nil
            let fallbackEnd = duration.map { max(ch.time + 0.1, $0) } ?? max(ch.time + 0.1, ch.endTime)
            let endTime = nextStart.map { max(ch.time + 0.1, $0) } ?? fallbackEnd
            return AnalyzedChapter(
                id: idx,
                time: ch.time,
                endTime: endTime,
                title: ch.title,
                summary: ch.summary,
                isGenerated: ch.isGenerated
            )
        }
    }

    func cachedResult(path: String, chapterCount: Int) -> ChapterAnalysisResult? {
        guard let key = Self.makeCacheKey(path: path, chapterCount: chapterCount) else { return nil }
        loadCacheIfNeeded()
        guard let cached = memoryCache[key] else { return nil }
        if Self.hasDuplicateStartTimes(cached.chapters) {
            let cleaned = Self.sanitizeAnalyzedChapters(cached.chapters)
            if cached.chapters.count >= 2 && cleaned.count <= 1 {
                return nil
            }
            return ChapterAnalysisResult(
                chapters: cleaned,
                engineRequested: cached.engineRequested,
                engineUsed: cached.engineUsed,
                accuracy: cached.accuracy,
                outputLanguage: cached.outputLanguage,
                usedNFOContext: cached.usedNFOContext,
                usedSubtitleContext: cached.usedSubtitleContext,
                note: cached.note,
                updatedAt: cached.updatedAt
            )
        }
        return cached
    }

    func storeUpdatedResult(_ result: ChapterAnalysisResult, path: String, chapterCount: Int) {
        guard let key = Self.makeCacheKey(path: path, chapterCount: chapterCount) else { return }
        loadCacheIfNeeded()
        storeCache(key: key, result: result)
    }

    func analyze(path: String,
                 duration: Double,
                 existingChapters: [(title: String, time: Double)],
                 engine: ChapterAnalysisEngineMode,
                 accuracy: AnalysisAccuracyMode,
                 outputLanguage: AnalysisOutputLanguage = .auto,
                 nfoContext: AnalysisNFOContext? = nil,
                 subtitleContext: AnalysisSubtitleContext? = nil,
                 vlmEndpoint: String,
                 vlmModelName: String,
                 vlmModelPath: String,
                 ffmpegURL: URL? = nil,
                 forceRefresh: Bool,
                 onProgress: (@Sendable (Double, String) -> Void)? = nil) async -> ChapterAnalysisResult {
        let resolvedLang = outputLanguage.resolved
        let hasNFO = nfoContext?.hasUsefulInfo == true
        let hasSubtitles = subtitleContext?.hasContent == true
        guard path.hasPrefix("/"), duration.isFinite, duration >= 30 else {
            return ChapterAnalysisResult(
                chapters: [],
                engineRequested: engine,
                engineUsed: .native,
                accuracy: accuracy,
                outputLanguage: resolvedLang,
                usedNFOContext: hasNFO,
                usedSubtitleContext: hasSubtitles,
                note: String(localized: "Chapter analysis requires a local video at least 30 seconds long."),
                updatedAt: Date().timeIntervalSince1970
            )
        }

        let normalizedExisting = Self.normalizeChapters(existingChapters, duration: duration, minGap: 1.0)
        let cacheKey = Self.makeCacheKey(path: path, chapterCount: normalizedExisting.count)
        loadCacheIfNeeded()
        if !forceRefresh, let cacheKey, let cached = memoryCache[cacheKey],
           cached.engineRequested == engine, cached.accuracy == accuracy, cached.outputLanguage == resolvedLang,
           !Self.hasDuplicateStartTimes(cached.chapters) {
            onProgress?(1.0, "")
            return cached
        }

        var activeVLMModel: String? = nil
        var useAppleFM = false
        var note = ""
        if engine == .vlmExperimental {
            onProgress?(0.03, String(localized: "Connecting to local VLM server…"))
            let probe = await LocalVLMClient.probeEndpoint(vlmEndpoint)
            if probe.reachable {
                activeVLMModel = LocalVLMClient.resolveModelID(preferred: vlmModelName, available: probe.models)
            } else {
                note = String(localized: "Local VLM server unreachable; summarized using Apple Vision.")
            }
        } else if engine == .appleFoundationModels {
            if AppleFoundationModelClient.isAvailable {
                useAppleFM = true
            } else {
                note = String(localized: "Apple Intelligence unavailable; summarized using Apple Vision.")
            }
        }

        let segments: [(title: String?, start: Double, end: Double, isGenerated: Bool, titleHint: String?)]
        if !normalizedExisting.isEmpty {
            segments = normalizedExisting.enumerated().map { idx, ch in
                let end = idx + 1 < normalizedExisting.count ? normalizedExisting[idx + 1].time : duration
                return (ch.title, ch.time, end, false, nil)
            }
            onProgress?(0.20, String(localized: "Summarizing embedded chapters…"))
        } else {
            onProgress?(0.05, String(localized: "Scanning visual, audio & title-card cues…"))
            let detected = await Self.detectSceneBoundaries(
                path: path,
                duration: duration,
                accuracy: accuracy,
                subtitleContext: subtitleContext,
                ffmpegURL: ffmpegURL,
                vlmEndpoint: activeVLMModel != nil ? vlmEndpoint : nil,
                vlmModelID: activeVLMModel,
                language: resolvedLang,
                onProgress: onProgress
            )
            let safeTimes = Self.normalizeBoundaries(detected.map(\.time), duration: duration, minGap: 5.0)
            segments = safeTimes.enumerated().map { idx, start in
                let end = idx + 1 < safeTimes.count ? safeTimes[idx + 1] : duration
                let hint = detected.first(where: { abs($0.time - start) <= 4.0 })?.ocrTitleHint
                return (nil, start, end, true, hint)
            }
        }

        guard !Task.isCancelled else {
            return ChapterAnalysisResult(chapters: [], engineRequested: engine, engineUsed: .native, accuracy: accuracy, outputLanguage: resolvedLang, usedNFOContext: hasNFO, usedSubtitleContext: hasSubtitles, note: "", updatedAt: Date().timeIntervalSince1970)
        }

        let sampler = ChapterFrameSampler(path: path, maxSize: accuracy.frameMaxSize, toleranceSeconds: accuracy == .fast ? 0.9 : 0.5)
        defer { sampler.close() }

        var analyzed: [AnalyzedChapter] = []
        var usedVLMCount = 0
        var usedFMCount = 0
        var usedSubtitlesCount = 0
        let total = max(1, segments.count)
        let isCJK = resolvedLang.isChinese || resolvedLang == .japanese
        let maxTitleChars = isCJK ? 18 : 46
        let maxSummaryChars = isCJK ? 52 : 115
        let chapterSubDirectLimit = isCJK ? 360 : 520
        let (sysPrompt, usrTemplate) = Self.chapterPrompts(for: resolvedLang, nfoContext: nfoContext)
        var rollingHistory: [(index: Int, title: String, summary: String)] = []
        var compressedOlderSynopsis = ""
        var lastCompressedUpTo = 0

        for (idx, seg) in segments.enumerated() {
            if Task.isCancelled { break }
            let baseProg = existingChapters.isEmpty ? 0.52 : 0.20
            let stepProg = (0.98 - baseProg) * Double(idx) / Double(total)
            onProgress?(baseProg + stepProg, String(localized: "Summarizing chapter \(idx + 1)/\(total)…"))

            // Sample keyframes once per chapter and reuse them if VLM falls back to Apple Vision.
            let frames = await Self.collectKeyframes(sampler: sampler, start: seg.start, end: seg.end, fractions: accuracy.summaryFrameFractions)
            var summary = ""
            var vlmTitle: String? = nil

            if let modelID = activeVLMModel, !frames.isEmpty {
                var subtitleBlock = ""
                if let subCtx = subtitleContext, subCtx.hasContent {
                    let rawSegSub = subCtx.extractRange(start: seg.start, end: seg.end, maxRawChars: 2400)
                    if !rawSegSub.isEmpty {
                        let prepared: String
                        if rawSegSub.count <= chapterSubDirectLimit {
                            prepared = rawSegSub
                        } else {
                            prepared = await LocalVLMClient.summarizeSubtitleText(
                                rawSegSub,
                                scope: .chapter,
                                language: resolvedLang,
                                endpoint: vlmEndpoint,
                                model: modelID
                            ) ?? AnalysisSubtitleContext.extractiveDigest(from: rawSegSub, maxChars: chapterSubDirectLimit)
                        }
                        if !prepared.isEmpty {
                            usedSubtitlesCount += 1
                            switch resolvedLang {
                            case .zhHans: subtitleBlock = "\n本章节参考字幕：\(prepared)"
                            case .zhHant: subtitleBlock = "\n本章節參考字幕：\(prepared)"
                            case .japanese: subtitleBlock = "\nこの章の参考字幕：\(prepared)"
                            case .english, .auto: subtitleBlock = "\nReference chapter subtitles: \(prepared)"
                            }
                        }
                    }
                }

                // Build rolling compressed context from previous chapters for continuity & distinct focus.
                var contextBlock = ""
                if !rollingHistory.isEmpty {
                    let historyLimit = isCJK ? 220 : 380
                    let directLines = rollingHistory.map { item -> String in
                        isCJK ? "第\(item.index)章《\(item.title)》：\(item.summary)" : "Ch.\(item.index) [\(item.title)]: \(item.summary)"
                    }
                    let directJoined = directLines.joined(separator: isCJK ? "；" : "; ")
                    let rollingText: String
                    if directJoined.count <= historyLimit {
                        rollingText = directJoined
                    } else {
                        let olderCount = max(0, rollingHistory.count - 1)
                        if olderCount > lastCompressedUpTo && (compressedOlderSynopsis.isEmpty || (olderCount - lastCompressedUpTo) >= 2) {
                            let olderSlice = Array(rollingHistory.prefix(olderCount))
                            compressedOlderSynopsis = await Self.compressChapterHistory(
                                olderSlice,
                                language: resolvedLang,
                                endpoint: vlmEndpoint,
                                model: modelID
                            )
                            lastCompressedUpTo = olderCount
                        }
                        let prev = rollingHistory.last!
                        let prevLine = isCJK ? "上一章（第\(prev.index)章《\(prev.title)》）：\(prev.summary)" : "Previous (Ch.\(prev.index) [\(prev.title)]): \(prev.summary)"
                        rollingText = compressedOlderSynopsis.isEmpty
                            ? prevLine
                            : (isCJK ? "前情压缩：\(compressedOlderSynopsis)；\(prevLine)" : "Earlier recap: \(compressedOlderSynopsis); \(prevLine)")
                    }
                    switch resolvedLang {
                    case .zhHans: contextBlock = "\n前情上下文（请保持人物称呼连贯，勿重复已交代背景，重点突出本章节的新进展/转折）：\(rollingText)"
                    case .zhHant: contextBlock = "\n前情上下文（請保持人物稱呼連貫，勿重複已交代背景，重點突出本章節的新進展/轉折）：\(rollingText)"
                    case .japanese: contextBlock = "\nこれまでの流れ（呼称の一貫性を保ち、既出の背景を繰り返さず本章の新展開に焦点を当ててください）：\(rollingText)"
                    case .english, .auto: contextBlock = "\nPrior chapter context (keep character names consistent, avoid repeating earlier setup, and highlight what is new or changing in this chapter): \(rollingText)"
                    }
                }

                var hintBlock = contextBlock + subtitleBlock
                if let ocrHint = seg.titleHint, !ocrHint.isEmpty {
                    let label = (resolvedLang.isChinese || resolvedLang == .japanese) ? "\n本章节起始标题卡文字：" : "\nOn-screen chapter title card text: "
                    hintBlock += label + ocrHint
                }
                let usr = usrTemplate
                    .replacingOccurrences(of: "{index}", with: "\(idx + 1)")
                    .replacingOccurrences(of: "{total}", with: "\(total)")
                    .replacingOccurrences(of: "{subtitle_block}", with: hintBlock)

                func requestChapterVLM(sheetFrames: [CGImage], width: Int) async -> String? {
                    let cols = min(2, max(1, sheetFrames.count))
                    guard !sheetFrames.isEmpty,
                          let jpeg = LocalVLMClient.makeContactSheet(from: sheetFrames, columns: cols, targetWidth: width) else {
                        return nil
                    }
                    return await LocalVLMClient.chatWithImage(
                        endpoint: vlmEndpoint,
                        model: modelID,
                        systemPrompt: sysPrompt,
                        userPrompt: usr,
                        jpegData: jpeg,
                        maxTokens: 768,
                        timeout: 90
                    )
                }

                var reply = await requestChapterVLM(sheetFrames: frames, width: min(896, accuracy.vlmSheetWidth))
                // Retry once with a lighter 2-frame contact sheet if the first request failed (e.g. context/vision token limit).
                if reply == nil && !Task.isCancelled {
                    let fallbackFrames = frames.count <= 2 ? frames : [frames.first!, frames.last!]
                    reply = await requestChapterVLM(sheetFrames: fallbackFrames, width: 512)
                }
                if let reply {
                    if let obj = LocalVLMClient.parseJSONObject(from: reply) {
                        let rawS = (obj["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let rawT = (obj["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !rawS.isEmpty { summary = LocalVLMClient.clampText(rawS, maxChars: maxSummaryChars); usedVLMCount += 1 }
                        if !rawT.isEmpty { vlmTitle = LocalVLMClient.clampText(rawT, maxChars: maxTitleChars) }
                    } else if let plain = LocalVLMClient.extractPlainChapter(from: reply, maxTitle: maxTitleChars, maxSummary: maxSummaryChars) {
                        summary = plain.summary
                        vlmTitle = plain.title
                        usedVLMCount += 1
                    }
                }
            }

            if summary.isEmpty {
                let nativeCue = Self.summarizeSegmentNative(frames: frames, accuracy: accuracy, language: resolvedLang)
                if useAppleFM {
                    var fmInputs: [String] = []
                    if !nativeCue.isEmpty { fmInputs.append(isCJK ? "画面识别线索：\(nativeCue)" : "Visual cues: \(nativeCue)") }
                    if let ocrHint = seg.titleHint, !ocrHint.isEmpty {
                        fmInputs.append(isCJK ? "标题卡文字：\(ocrHint)" : "Title card text: \(ocrHint)")
                    }
                    if let subCtx = subtitleContext, subCtx.hasContent {
                        let rawSegSub = subCtx.extractRange(start: seg.start, end: seg.end, maxRawChars: 1000)
                        if !rawSegSub.isEmpty {
                            usedSubtitlesCount += 1
                            let clipped = AnalysisSubtitleContext.extractiveDigest(from: rawSegSub, maxChars: chapterSubDirectLimit)
                            fmInputs.append(isCJK ? "章节字幕对白：\(clipped)" : "Chapter dialogue: \(clipped)")
                        }
                    }
                    if let nfoBlock = nfoContext?.promptBlock(for: resolvedLang), !nfoBlock.isEmpty {
                        fmInputs.append(nfoBlock)
                    }
                    if !fmInputs.isEmpty {
                        let fmInstructions = isCJK
                            ? "你是视频章节编目助手。请根据画面线索、字幕和元数据，严格输出一行合法 JSON：{\"title\":\"简短章节名(4-12字)\",\"summary\":\"一句话概括本章节内容(12-32字)\"}。不要输出额外文字。"
                            : "You are a video chapter cataloger. From visual cues, dialogue, and metadata, output one valid JSON line only: {\"title\":\"short title (2-6 words)\",\"summary\":\"one concise sentence (10-20 words)\"}."
                        let fmPrompt = (isCJK ? "第 \(idx + 1)/\(total) 章线索：\n" : "Chapter \(idx + 1) of \(total) cues:\n") + fmInputs.joined(separator: "\n")
                        if let reply = await AppleFoundationModelClient.respond(instructions: fmInstructions, prompt: fmPrompt) {
                            if let obj = LocalVLMClient.parseJSONObject(from: reply) {
                                let rawS = (obj["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                let rawT = (obj["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                if !rawS.isEmpty { summary = LocalVLMClient.clampText(rawS, maxChars: maxSummaryChars); usedFMCount += 1 }
                                if !rawT.isEmpty { vlmTitle = LocalVLMClient.clampText(rawT, maxChars: maxTitleChars) }
                            } else if let plain = LocalVLMClient.extractPlainChapter(from: reply, maxTitle: maxTitleChars, maxSummary: maxSummaryChars) {
                                summary = plain.summary
                                vlmTitle = plain.title
                                usedFMCount += 1
                            }
                        }
                    }
                }
                if summary.isEmpty {
                    summary = nativeCue
                }
            }

            let resolvedTitle: String
            if let existingTitle = seg.title,
               !existingTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !Self.isGenericChapterTitle(existingTitle) {
                resolvedTitle = existingTitle
            } else if let vlmTitle, !vlmTitle.isEmpty {
                resolvedTitle = vlmTitle
            } else if !summary.isEmpty {
                resolvedTitle = String(localized: "Chapter \(idx + 1)") + " · " + summary
            } else {
                resolvedTitle = String(localized: "Chapter \(idx + 1)")
            }
            if !summary.isEmpty {
                rollingHistory.append((index: idx + 1, title: resolvedTitle, summary: summary))
            }
            analyzed.append(AnalyzedChapter(
                id: idx,
                time: seg.start,
                endTime: seg.end,
                title: resolvedTitle,
                summary: summary,
                isGenerated: seg.isGenerated
            ))
        }

        guard !Task.isCancelled else {
            return ChapterAnalysisResult(chapters: [], engineRequested: engine, engineUsed: .native, accuracy: accuracy, outputLanguage: resolvedLang, usedNFOContext: hasNFO, usedSubtitleContext: usedSubtitlesCount > 0, note: "", updatedAt: Date().timeIntervalSince1970)
        }

        let engineUsed: ChapterAnalysisEngineMode = usedVLMCount > 0 ? .vlmExperimental : (usedFMCount > 0 ? .appleFoundationModels : .native)
        let usedSubtitlesInRun = usedSubtitlesCount > 0
        if engine == .vlmExperimental {
            if usedVLMCount > 0 {
                let ctxTag = AnalysisSubtitleContext.contextNoteSuffix(
                    hasNFO: nfoContext?.hasLocalNFO == true,
                    hasOnline: nfoContext?.hasOnlineMetadata == true,
                    hasSubtitles: usedSubtitlesInRun
                )
                note = ctxTag.isEmpty
                    ? String(localized: "Summarized with Local VLM (\(activeVLMModel ?? LocalVLMClient.defaultModelName))")
                    : String(localized: "Summarized with Local VLM (\(activeVLMModel ?? LocalVLMClient.defaultModelName)) · \(ctxTag)")
            } else if activeVLMModel != nil {
                note = String(localized: "Local VLM returned no valid chapter response; summarized using Apple Vision.")
            }
        } else if engine == .appleFoundationModels {
            if usedFMCount > 0 {
                let ctxTag = AnalysisSubtitleContext.contextNoteSuffix(
                    hasNFO: nfoContext?.hasLocalNFO == true,
                    hasOnline: nfoContext?.hasOnlineMetadata == true,
                    hasSubtitles: usedSubtitlesInRun
                )
                note = ctxTag.isEmpty
                    ? String(localized: "Summarized with Apple Intelligence (Foundation Models)")
                    : String(localized: "Summarized with Apple Intelligence (Foundation Models) · \(ctxTag)")
            } else if useAppleFM {
                note = String(localized: "Apple Intelligence returned no valid chapter response; summarized using Apple Vision.")
            }
        } else if hasNFO {
            note = String(localized: "Summarized with Apple Vision · NFO Context")
        }

        let cleanAnalyzed = Self.sanitizeAnalyzedChapters(analyzed, duration: duration, minGap: 1.0)
        let result = ChapterAnalysisResult(
            chapters: cleanAnalyzed,
            engineRequested: engine,
            engineUsed: engineUsed,
            accuracy: accuracy,
            outputLanguage: resolvedLang,
            usedNFOContext: hasNFO,
            usedSubtitleContext: usedSubtitlesInRun,
            note: note,
            updatedAt: Date().timeIntervalSince1970
        )
        if let cacheKey, !cleanAnalyzed.isEmpty {
            storeCache(key: cacheKey, result: result)
        }
        onProgress?(1.0, "")
        return result
    }

    private struct SceneSample: Sendable {
        let time: Double
        let dHash: UInt64
        let grid: [UInt8]
        let hist: [Double]
        let variance: Double
        let meanLuma: Double
    }

    private enum BoundarySignalKind: String, Hashable, Sendable {
        case visualCut
        case intermission
        case titleCard
        case audioSilence
        case audioShift
        case subtitleGap

        func label(isCJK: Bool) -> String {
            switch self {
            case .visualCut: return isCJK ? "场景切换" : "Scene cut"
            case .intermission: return isCJK ? "黑屏/间章" : "Black-screen intermission"
            case .titleCard: return isCJK ? "章节标题卡" : "Title card"
            case .audioSilence: return isCJK ? "音频静默停顿" : "Audio silence"
            case .audioShift: return isCJK ? "噪音/音量突变" : "Audio noise/level shift"
            case .subtitleGap: return isCJK ? "对白停顿" : "Dialogue gap"
            }
        }
    }

    private struct DetectedBoundary: Sendable {
        var time: Double
        var score: Double
        var signals: Set<BoundarySignalKind>
        var ocrTitleHint: String?
    }

    private nonisolated static func structuralDistance(from prev: SceneSample, to curr: SceneSample) -> Double {
        let hamming = Double((prev.dHash ^ curr.dHash).nonzeroBitCount) / 64.0
        var lumaDiff = 0
        for k in 0..<min(prev.grid.count, curr.grid.count) {
            lumaDiff += abs(Int(prev.grid[k]) - Int(curr.grid[k]))
        }
        let mad = (Double(lumaDiff) / Double(max(1, prev.grid.count))) / 255.0
        return hamming * 0.65 + mad * 0.35
    }

    private nonisolated static func transitionScore(from prev: SceneSample, to curr: SceneSample) -> Double {
        let hamming = Double((prev.dHash ^ curr.dHash).nonzeroBitCount) / 64.0
        var lumaDiff = 0
        for k in 0..<min(prev.grid.count, curr.grid.count) {
            lumaDiff += abs(Int(prev.grid[k]) - Int(curr.grid[k]))
        }
        let mad = (Double(lumaDiff) / Double(max(1, prev.grid.count))) / 255.0

        var histL1 = 0.0
        for k in 0..<min(prev.hist.count, curr.hist.count) {
            histL1 += abs(prev.hist[k] - curr.hist[k])
        }
        let colorShift = min(1.0, histL1 / 3.0)
        let fadeBonus = (prev.variance < 18.0 && curr.variance >= 28.0) ? 0.24 : 0.0
        return hamming * 0.42 + mad * 0.23 + colorShift * 0.35 + fadeBonus
    }

    /// Fast 1 kHz mono PCM loudness profile via ffmpeg (~2 KB/s, <1s for 1h video).
    /// Detects extended audio silences/dropouts and sustained ambient noise-floor / loudness shifts.
    private nonisolated static func detectAudioBoundaries(path: String,
                                                          duration: Double,
                                                          ffmpegURL: URL?) async -> [DetectedBoundary] {
        guard let ffmpegURL, duration.isFinite, duration >= 40, !Task.isCancelled else { return [] }
        let res = await ManagedProcessRunner.run(
            executable: ffmpegURL,
            args: ["-v", "error", "-nostdin", "-i", path, "-vn", "-ac", "1", "-ar", "1000", "-f", "s16le", "-"],
            timeoutSeconds: 10.0,
            captureStdout: true,
            captureStderr: false
        )
        guard !res.wasCancelled, !res.timedOut, res.exitCode == 0, res.stdout.count >= 16_000 else { return [] }

        let sampleCount = res.stdout.count / 2
        let secondsCount = min(Int(duration), sampleCount / 1000)
        guard secondsCount >= 20 else { return [] }

        var rmsDB = [Double](repeating: -80.0, count: secondsCount)
        res.stdout.withUnsafeBytes { rawBuf in
            let samples = rawBuf.bindMemory(to: Int16.self)
            for sec in 0..<secondsCount {
                let base = sec * 1000
                var sumSq: Double = 0
                for i in 0..<1000 {
                    let v = Double(samples[base + i]) / 32768.0
                    sumSq += v * v
                }
                let rms = sqrt(sumSq / 1000.0)
                rmsDB[sec] = rms > 1e-6 ? max(-80.0, 20.0 * log10(rms)) : -80.0
            }
        }

        var found: [DetectedBoundary] = []
        // 1) Extended silence / audio dropout (>= 3s below -44 dBFS, marking clear inter-scene audio resume).
        var silenceStart: Int? = nil
        for sec in 3..<(secondsCount - 3) {
            if rmsDB[sec] < -44.0 {
                if silenceStart == nil { silenceStart = sec }
            } else if let sStart = silenceStart {
                let span = sec - sStart
                if span >= 3 && rmsDB[sec] >= -32.0 {
                    let score = min(0.85, 0.46 + Double(min(span, 6)) * 0.06)
                    found.append(DetectedBoundary(time: Double(sec), score: score, signals: [.audioSilence], ocrTitleHint: nil))
                }
                silenceStart = nil
            }
        }

        // 2) Sustained ambient noise-floor / loudness-level step change (10s rolling window before vs. after, >= 10.5 dB).
        let win = 10
        if secondsCount > win * 2 + 6 {
            var deltas = [Double](repeating: 0, count: secondsCount)
            for sec in win..<(secondsCount - win) {
                var beforeSum = 0.0
                var afterSum = 0.0
                for k in 0..<win {
                    beforeSum += rmsDB[sec - win + k]
                    afterSum += rmsDB[sec + k]
                }
                deltas[sec] = abs((afterSum / Double(win)) - (beforeSum / Double(win)))
            }
            for sec in (win + 2)..<(secondsCount - win - 2) {
                let d = deltas[sec]
                guard d >= 10.5, d >= deltas[sec - 1], d >= deltas[sec - 2], d >= deltas[sec + 1], d >= deltas[sec + 2] else { continue }
                let score = min(0.82, 0.42 + (d - 10.5) * 0.04)
                found.append(DetectedBoundary(time: Double(sec), score: score, signals: [.audioShift], ocrTitleHint: nil))
            }
        }
        return found
    }

    /// Detects explicit chapter title cards / intertitles using fast Apple Vision OCR.
    private nonisolated static func detectTitleCardText(in image: CGImage, isUniformBackground: Bool) -> String? {
        var detected: String? = nil
        autoreleasepool {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .fast
            req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"]
            req.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try? handler.perform([req])
            guard let results = req.results, !results.isEmpty, results.count <= 6 else { return }
            let chapterPattern = #"^(chapter|part|act|episode|scene|ep\.?|vol\.?|第\s*[0-9一二三四五六七八九十百零两兩]+\s*[章节節话話幕回集]|[IVX]{1,5}\b)"#
            var prominentLines: [String] = []
            var explicitHeader: String? = nil
            for obs in results {
                guard let raw = obs.topCandidates(1).first?.string else { continue }
                let cleaned = cleanOCRHeading(raw)
                guard !cleaned.isEmpty else { continue }
                if cleaned.range(of: chapterPattern, options: [.regularExpression, .caseInsensitive]) != nil {
                    explicitHeader = cleaned
                    break
                }
                let box = obs.boundingBox
                if isUniformBackground && box.height >= 0.085 && box.midY >= 0.20 && box.midY <= 0.80 {
                    prominentLines.append(cleaned)
                }
            }
            if let explicitHeader {
                detected = explicitHeader
            } else if isUniformBackground && prominentLines.count >= 1 && prominentLines.count <= 3 {
                detected = prominentLines.prefix(2).joined(separator: " ")
            }
        }
        return detected
    }

    /// Compresses earlier chapter summaries into a concise 1-2 sentence rolling recap to keep VLM context bounded.
    private nonisolated static func compressChapterHistory(_ entries: [(index: Int, title: String, summary: String)], language: AnalysisOutputLanguage, endpoint: String, model: String) async -> String {
        guard !entries.isEmpty else { return "" }
        let isCJK = language.isChinese || language.resolved == .japanese
        let rawLines = entries.map { item -> String in
            isCJK ? "第\(item.index)章《\(item.title)》：\(item.summary)" : "Ch.\(item.index) [\(item.title)]: \(item.summary)"
        }.joined(separator: "\n")
        let maxChars = isCJK ? 110 : 210
        let sys = isCJK
            ? "你是影视剧情前情压缩助手。请将前序章节列表压缩为 1-2 句极简前情提要，保留核心人物称呼与主要剧情推进，只输出纯文本，不要标题或思考过程。"
            : "Compress the preceding chapter summaries into 1-2 ultra-concise recap sentences preserving character names and key progression. Output plain text only."
        let usr = isCJK
            ? "请压缩以下前序章节（不超过 95 字）：\n\(rawLines)"
            : "Compress these prior chapters (under 38 words):\n\(rawLines)"
        if let reply = await LocalVLMClient.chatText(endpoint: endpoint, model: model, systemPrompt: sys, userPrompt: usr, maxTokens: 180, timeout: 30) {
            let cleaned = LocalVLMClient.clampText(reply, maxChars: maxChars)
            if !cleaned.isEmpty { return cleaned }
        }
        return LocalVLMClient.clampText(entries.map { "\($0.title): \($0.summary)" }.joined(separator: " / "), maxChars: maxChars)
    }

    /// Foote-style checkerboard windowed novelty score: compares [i-W..<i] vs [i..<i+W] while subtracting
    /// within-window variance so A/B shot-reverse-shot camera cuts inside one scene do NOT produce false peaks.
    private nonisolated static func windowedNoveltyScore(samples: [SceneSample], at idx: Int, window: Int) -> Double {
        let leftStart = max(0, idx - window)
        let rightEnd = min(samples.count, idx + window)
        let leftCount = idx - leftStart
        let rightCount = rightEnd - idx
        guard leftCount >= 1, rightCount >= 1 else { return 0 }

        var crossSum = 0.0
        var crossPairs = 0
        for a in leftStart..<idx {
            for b in idx..<rightEnd {
                crossSum += transitionScore(from: samples[a], to: samples[b])
                crossPairs += 1
            }
        }
        let crossMean = crossPairs > 0 ? (crossSum / Double(crossPairs)) : 0

        var withinSum = 0.0
        var withinPairs = 0
        if leftCount >= 2 {
            for a in leftStart..<(idx - 1) {
                for b in (a + 1)..<idx {
                    withinSum += transitionScore(from: samples[a], to: samples[b])
                    withinPairs += 1
                }
            }
        }
        if rightCount >= 2 {
            for a in idx..<(rightEnd - 1) {
                for b in (a + 1)..<rightEnd {
                    withinSum += transitionScore(from: samples[a], to: samples[b])
                    withinPairs += 1
                }
            }
        }
        let withinMean = withinPairs > 0 ? (withinSum / Double(withinPairs)) : 0
        return max(0.0, crossMean - 0.40 * withinMean)
    }

    /// Multi-pass VLM boundary verification inspired by Scene-VLM's context-focus window.
    /// Evaluates before/after 4-frame strips + multimodal cues + spacing from previous accepted cut to prune false camera cuts.
    private nonisolated static func verifyBoundariesWithVLM(candidates: [DetectedBoundary], sampler: ChapterFrameSampler, duration: Double, subtitleContext: AnalysisSubtitleContext?, endpoint: String, modelID: String, language: AnalysisOutputLanguage, onProgress: (@Sendable (Double, String) -> Void)?) async -> [DetectedBoundary] {
        guard !candidates.isEmpty, !Task.isCancelled else { return candidates }
        let isCJK = language.isChinese || language.resolved == .japanese
        let sysPrompt = isCJK
            ? "你是严格的影视章节边界判别专家（宁缺毋滥，避免切分过密）。请根据 2x2 时序拼图（左上 t-6s，右上 t-1.5s，左下 t+1.5s，右下 t+6s）以及黑屏/标题卡/音频/字幕线索，判断中间时间点是否为真正的大章节或大场景切换（地点/时间/核心事件明显转换、黑屏间章或章节标题卡）。若前后仍属于同一场戏、同一对话或仅是镜头机位切换，务必判为 false。严格只输出一行 JSON：{\"is_boundary\":true/false,\"confidence\":0.0-1.0,\"shift\":\"earlier\"|\"exact\"|\"later\"}。"
            : "You are a strict film chapter boundary verifier (prefer fewer, cleaner chapter breaks; avoid over-segmentation). Given a 2x2 chronological contact sheet (top-left t-6s, top-right t-1.5s, bottom-left t+1.5s, bottom-right t+6s) plus cues, decide if the midpoint is a MAJOR chapter/scene transition (clear change in location, time, plot beat, intermission, or title card). Reject intra-scene camera cuts or continuing dialogue as false. Output one JSON line only: {\"is_boundary\":true/false,\"confidence\":0.0-1.0,\"shift\":\"earlier\"|\"exact\"|\"later\"}."

        var verified: [DetectedBoundary] = []
        var lastAcceptedTime: Double = 0
        let total = candidates.count
        for (idx, cand) in candidates.enumerated() {
            if Task.isCancelled { break }
            let frac = 0.36 + 0.14 * Double(idx) / Double(max(1, total))
            onProgress?(frac, String(localized: "Verifying boundary \(idx + 1)/\(total) with VLM…"))

            let offsets: [Double] = [-6.0, -1.5, 1.5, 6.0]
            var strip: [CGImage] = []
            for off in offsets {
                let ts = min(max(0, cand.time + off), max(0, duration - 0.5))
                if let cg = await sampler.frame(at: ts) { strip.append(cg) }
            }
            guard strip.count >= 2, let jpeg = LocalVLMClient.makeContactSheet(from: strip, columns: 2, targetWidth: 640) else {
                verified.append(cand)
                continue
            }

            let cueList = cand.signals.map { $0.label(isCJK: isCJK) }.sorted().joined(separator: " / ")
            var subHint = ""
            if let subCtx = subtitleContext, subCtx.hasContent {
                let beforeSub = subCtx.extractRange(start: max(0, cand.time - 12), end: cand.time, maxRawChars: 140)
                let afterSub = subCtx.extractRange(start: cand.time, end: min(duration, cand.time + 12), maxRawChars: 140)
                if !beforeSub.isEmpty || !afterSub.isEmpty {
                    subHint = isCJK
                        ? "\n前段字幕：\(beforeSub.isEmpty ? "（无）" : beforeSub)\n后段字幕：\(afterSub.isEmpty ? "（无）" : afterSub)"
                        : "\nBefore dialogue: \(beforeSub.isEmpty ? "(none)" : beforeSub)\nAfter dialogue: \(afterSub.isEmpty ? "(none)" : afterSub)"
                }
            }
            let ocrNote = cand.ocrTitleHint.map { isCJK ? "\n识别到标题卡文字：\($0)" : "\nOCR title card: \($0)" } ?? ""
            let gapSincePrev = Int((cand.time - lastAcceptedTime).rounded())
            let usrPrompt = isCJK
                ? "候选切点：\(Int(cand.time))秒（距上一确认章节 \(gapSincePrev)秒，全片 \(Int(duration))秒）；检测信号：\(cueList)\(ocrNote)\(subHint)\n请严格判断此处是否为真正的大章节边界。"
                : "Candidate at \(Int(cand.time))s (\(gapSincePrev)s since previous chapter, total \(Int(duration))s); cues: \(cueList)\(ocrNote)\(subHint)\nStrictly decide if this is a major chapter boundary."

            guard let reply = await LocalVLMClient.chatWithImage(
                endpoint: endpoint,
                model: modelID,
                systemPrompt: sysPrompt,
                userPrompt: usrPrompt,
                jpegData: jpeg,
                maxTokens: 160,
                timeout: 40
            ), let obj = LocalVLMClient.parseJSONObject(from: reply) else {
                verified.append(cand)
                continue
            }

            let isBoundary = (obj["is_boundary"] as? Bool) ?? false
            let conf = (obj["confidence"] as? Double) ?? (isBoundary ? 0.70 : 0.20)
            let strongStructural = cand.signals.contains(.titleCard) || cand.signals.contains(.intermission)
            let shift = (obj["shift"] as? String ?? "exact").lowercased()

            if (isBoundary && conf >= 0.62) || (strongStructural && conf >= 0.45) {
                var adjusted = cand
                if shift == "earlier" {
                    adjusted.time = max(5.0, cand.time - 2.5)
                } else if shift == "later" {
                    adjusted.time = min(duration - 5.0, cand.time + 2.5)
                }
                adjusted.score = cand.score + conf * 0.50
                verified.append(adjusted)
                lastAcceptedTime = adjusted.time
            }
        }
        return verified
    }

    private nonisolated static func detectSceneBoundaries(path: String,
                                                          duration: Double,
                                                          accuracy: AnalysisAccuracyMode,
                                                          subtitleContext: AnalysisSubtitleContext?,
                                                          ffmpegURL: URL?,
                                                          vlmEndpoint: String?,
                                                          vlmModelID: String?,
                                                          language: AnalysisOutputLanguage,
                                                          onProgress: (@Sendable (Double, String) -> Void)?) async -> [DetectedBoundary] {
        let sampleCount = min(accuracy.chapterSampleBudget, max(12, Int(duration / accuracy.chapterSampleInterval)))
        let step = duration / Double(sampleCount)

        // Run lightweight audio RMS/silence/noise-shift analysis concurrently with visual scanning.
        async let audioCandidatesTask = detectAudioBoundaries(path: path, duration: duration, ffmpegURL: ffmpegURL)

        let sampler = ChapterFrameSampler(path: path, maxSize: CGSize(width: 240, height: 135), toleranceSeconds: 0.6, ffmpegURL: ffmpegURL)
        defer { sampler.close() }

        var samples: [SceneSample] = []
        samples.reserveCapacity(sampleCount)
        var rawCandidates: [DetectedBoundary] = []
        var lastBlackEndChecked: Double = -20.0

        for i in 0..<sampleCount {
            if Task.isCancelled { break }
            let t = min(duration - 1.0, Double(i) * step + min(2.0, step * 0.2))
            if let cg = await sampler.frame(at: max(0, t)),
               let fp = IntroOutroDetector.computeFingerprint(of: cg),
               let hist = IntroOutroDetector.computeColorHistogram(of: cg) {
                let sample = SceneSample(time: t, dHash: fp.dHash, grid: fp.grid, hist: hist, variance: fp.variance, meanLuma: fp.meanLuma)
                samples.append(sample)

                // Black-screen / dark intermission detection: probe locally to locate fade-in start of next chapter.
                if fp.meanLuma < 18.0 && fp.variance < 16.0 && t > 6.0 && t < duration - 6.0 && (t - lastBlackEndChecked) > 10.0 {
                    var probeT = t + 0.75
                    var fadeInTime = t
                    var darkFrames = 1
                    let maxProbe = min(duration - 3.0, t + 8.0)
                    while probeT <= maxProbe && !Task.isCancelled {
                        if let pcg = await sampler.frame(at: probeT),
                           let pfp = IntroOutroDetector.computeFingerprint(of: pcg) {
                            if pfp.meanLuma < 20.0 && pfp.variance < 18.0 {
                                darkFrames += 1
                            } else {
                                fadeInTime = probeT
                                break
                            }
                        }
                        probeT += 0.75
                    }
                    lastBlackEndChecked = fadeInTime
                    if fadeInTime > t || darkFrames >= 2 {
                        let interScore = min(1.0, 0.76 + Double(min(darkFrames, 4)) * 0.05)
                        rawCandidates.append(DetectedBoundary(time: fadeInTime, score: interScore, signals: [.intermission], ocrTitleHint: nil))
                    }
                } else if accuracy != .fast && t > 5.0 && t < duration - 5.0 {
                    // Check clean/uniform frames (potential chapter title cards / intertitles) via fast Vision OCR.
                    let isUniform = fp.variance < 720.0 || (samples.count >= 2 && transitionScore(from: samples[samples.count - 2], to: sample) >= 0.42)
                    if isUniform, let titleText = detectTitleCardText(in: cg, isUniformBackground: fp.variance < 720.0) {
                        rawCandidates.append(DetectedBoundary(time: t, score: 0.88, signals: [.titleCard], ocrTitleHint: titleText))
                    }
                }
            }
            if i % 6 == 0 {
                let frac = 0.05 + 0.28 * Double(i + 1) / Double(sampleCount)
                onProgress?(frac, String(localized: "Scanning visual, audio & title-card cues…"))
            }
        }

        let audioCandidates = await audioCandidatesTask
        rawCandidates.append(contentsOf: audioCandidates)

        // Subtitle dialogue gap cues (Chapter-Llama style speech pause signal).
        if let subCtx = subtitleContext, subCtx.cues.count >= 2 {
            for idx in 1..<subCtx.cues.count {
                let gap = subCtx.cues[idx].start - subCtx.cues[idx - 1].end
                let t = subCtx.cues[idx].start
                if gap >= 12.0 && t > 10.0 && t < duration - 10.0 {
                    let score = min(0.70, 0.36 + min(gap, 40.0) * 0.008)
                    rawCandidates.append(DetectedBoundary(time: t, score: score, signals: [.subtitleGap], ocrTitleHint: nil))
                }
            }
        }

        guard samples.count >= 4 else {
            return [DetectedBoundary(time: 0, score: 1.0, signals: [.visualCut], ocrTitleHint: nil)]
        }

        // Compute Foote-style windowed scene novelty to suppress intra-scene A/B shot-reverse-shot camera cuts.
        let noveltyWin = 3
        var scores: [(index: Int, time: Double, score: Double)] = []
        scores.reserveCapacity(samples.count - 1)
        for i in 1..<samples.count {
            let nov = windowedNoveltyScore(samples: samples, at: i, window: noveltyWin)
            scores.append((i, samples[i].time, nov))
        }
        let mean = scores.reduce(0.0) { $0 + $1.score } / Double(scores.count)
        let variance = scores.reduce(0.0) { $0 + pow($1.score - mean, 2) } / Double(scores.count)
        let stddev = sqrt(max(0, variance))
        let sigmaFactor = accuracy == .high ? 1.05 : (accuracy == .balanced ? 1.20 : 1.35)
        let adaptiveThreshold = max(0.14, mean + sigmaFactor * stddev)

        func localVisualNovelty(near t: Double) -> Double {
            var best = 0.0
            for s in scores where abs(s.time - t) <= max(6.0, step * 1.2) {
                if s.score > best { best = s.score }
            }
            return best
        }

        for idx in scores.indices {
            let cur = scores[idx]
            guard cur.score >= adaptiveThreshold else { continue }
            let leftOK = (idx == 0 || cur.score >= scores[idx - 1].score) && (idx < 2 || cur.score >= scores[idx - 2].score)
            let rightOK = (idx + 1 == scores.count || cur.score >= scores[idx + 1].score) && (idx + 2 >= scores.count || cur.score >= scores[idx + 2].score)
            if leftOK && rightOK {
                let normalizedScore = min(1.0, 0.45 + cur.score * 1.35)
                rawCandidates.append(DetectedBoundary(time: cur.time, score: normalizedScore, signals: [.visualCut], ocrTitleHint: nil))
            }
        }

        // Complementary structural framing-jump detector for same-scene edits during camera motion
        // (where color palette barely shifts and continuous panning elevates within-window variance).
        if samples.count >= 4 {
            for i in 1..<samples.count {
                let prev = samples[i - 1]
                let curr = samples[i]
                guard prev.variance >= 20.0, curr.variance >= 20.0 else { continue }
                let dCurr = structuralDistance(from: prev, to: curr)
                var neighborSum = 0.0
                var neighborCount = 0
                if i >= 2 {
                    neighborSum += structuralDistance(from: samples[i - 2], to: prev)
                    neighborCount += 1
                }
                if i + 1 < samples.count {
                    neighborSum += structuralDistance(from: curr, to: samples[i + 1])
                    neighborCount += 1
                }
                let neighborBase = neighborCount > 0 ? (neighborSum / Double(neighborCount)) : 0.16
                let dPersist = (i + 1 < samples.count) ? structuralDistance(from: prev, to: samples[i + 1]) : dCurr
                let jumpReq = min(0.45, max(0.32, neighborBase * 1.38))
                let persistReq = min(0.38, max(0.26, neighborBase * 1.18))
                if (dCurr >= jumpReq || (dCurr - neighborBase) >= 0.11) && dCurr >= 0.30 && dPersist >= persistReq {
                    let editScore = min(0.92, 0.48 + max(0.0, dCurr - neighborBase * 0.45) * 1.15)
                    rawCandidates.append(DetectedBoundary(time: curr.time, score: editScore, signals: [.visualCut], ocrTitleHint: nil))
                }
            }
        }

        // Fuse multi-modal cues within +-5.0s; require audio/subtitle-only cues to have visual corroboration.
        let sortedRaw = rawCandidates
            .filter { $0.time.isFinite && $0.time > 4.0 && $0.time < duration - 4.0 }
            .sorted { $0.time < $1.time }
        var fused: [DetectedBoundary] = []
        for item in sortedRaw {
            if let lastIdx = fused.indices.last, item.time - fused[lastIdx].time <= 5.0 {
                var existing = fused[lastIdx]
                let combinedSignals = existing.signals.union(item.signals)
                let useItemTime = (item.signals.contains(.intermission) || item.signals.contains(.titleCard)) && !(existing.signals.contains(.intermission) || existing.signals.contains(.titleCard))
                existing.time = useItemTime ? item.time : existing.time
                existing.score = max(existing.score, item.score) + Double(max(0, combinedSignals.count - existing.signals.count)) * 0.26
                existing.signals = combinedSignals
                if existing.ocrTitleHint == nil { existing.ocrTitleHint = item.ocrTitleHint }
                fused[lastIdx] = existing
            } else {
                fused.append(item)
            }
        }

        // Prune isolated audio/subtitle noise that lacks visual scene novelty or structural intermission/title cues.
        fused = fused.filter { cand in
            if cand.signals.contains(.intermission) || cand.signals.contains(.titleCard) || cand.signals.contains(.visualCut) {
                return true
            }
            return localVisualNovelty(near: cand.time) >= max(0.11, mean + 0.5 * stddev)
        }

        // Duration-aware chapter budget & minimum spacing to prevent over-segmentation.
        let durationBasedMinSpacing: Double
        let durationBasedMaxChapters: Int
        if duration < 300 {
            durationBasedMinSpacing = 45.0
            durationBasedMaxChapters = 4
        } else if duration < 1200 {
            durationBasedMinSpacing = 90.0
            durationBasedMaxChapters = 6
        } else if duration < 3600 {
            durationBasedMinSpacing = 150.0
            durationBasedMaxChapters = 8
        } else {
            durationBasedMinSpacing = 240.0
            durationBasedMaxChapters = accuracy == .high ? 12 : 10
        }
        let maxTarget = min(durationBasedMaxChapters, accuracy == .high ? 12 : (accuracy == .balanced ? 8 : 6))
        let targetDivisor = duration < 300 ? max(45.0, durationBasedMinSpacing) : max(180.0, durationBasedMinSpacing * 1.6)
        let targetChapters = min(maxTarget, max(2, Int((duration / targetDivisor).rounded()) + (duration < 300 ? 0 : 1)))
        let minSpacing = max(durationBasedMinSpacing, duration / Double(max(3, targetChapters + 2)))
        let usesVLMVerification = (vlmEndpoint != nil && vlmModelID != nil && accuracy != .fast)
        let poolLimit = usesVLMVerification ? min(10, targetChapters + 3) : (targetChapters - 1)
        let poolSpacing = usesVLMVerification ? max(30.0, minSpacing * 0.65) : minSpacing

        var selectedPool: [DetectedBoundary] = []
        for cand in fused.sorted(by: { $0.score > $1.score }) {
            if selectedPool.count >= poolLimit { break }
            let isStructural = cand.signals.contains(.titleCard) || cand.signals.contains(.intermission)
            let edgeMargin = isStructural ? 10.0 : max(20.0, minSpacing * 0.5)
            if cand.time < edgeMargin || (duration - cand.time) < edgeMargin { continue }
            let reqGap = isStructural ? max(25.0, poolSpacing * 0.5) : poolSpacing
            if selectedPool.allSatisfy({ abs($0.time - cand.time) >= reqGap }) {
                selectedPool.append(cand)
            }
        }
        selectedPool.sort { $0.time < $1.time }

        // Multi-pass VLM semantic verification (Pass 1) when Local VLM is active.
        if usesVLMVerification, let endpoint = vlmEndpoint, let modelID = vlmModelID, !selectedPool.isEmpty, !Task.isCancelled {
            let vlmVerified = await verifyBoundariesWithVLM(
                candidates: selectedPool,
                sampler: sampler,
                duration: duration,
                subtitleContext: subtitleContext,
                endpoint: endpoint,
                modelID: modelID,
                language: language,
                onProgress: onProgress
            )
            selectedPool = vlmVerified
        }

        // Enforce final chapter count & spacing.
        var chosenEntries: [DetectedBoundary] = [DetectedBoundary(time: 0, score: 1.0, signals: [.visualCut], ocrTitleHint: nil)]
        for cand in selectedPool.sorted(by: { $0.score > $1.score }) {
            if chosenEntries.count >= targetChapters { break }
            let isStructural = cand.signals.contains(.titleCard) || cand.signals.contains(.intermission)
            let spacingReq = isStructural ? max(25.0, minSpacing * 0.5) : minSpacing
            if chosenEntries.allSatisfy({ abs($0.time - cand.time) >= spacingReq }) {
                chosenEntries.append(cand)
            }
        }

        // Only fall back to coarse even splits if a long video (>= 5 min) produced zero interior boundaries.
        if chosenEntries.count <= 1 && duration >= 300 {
            let count = min(5, max(3, Int(duration / 360.0) + 1))
            chosenEntries = (0..<count).map { idx in
                DetectedBoundary(time: Double(idx) * duration / Double(count), score: 0.5, signals: [.visualCut], ocrTitleHint: nil)
            }
        }
        chosenEntries.sort { $0.time < $1.time }

        let minFinalGap = max(5.0, min(minSpacing * 0.4, duration / Double(max(4, chosenEntries.count * 2))))
        let cleanInitialTimes = normalizeBoundaries(chosenEntries.map(\.time), duration: duration, minGap: minFinalGap)
        chosenEntries = cleanInitialTimes.map { t in
            chosenEntries.first(where: { abs($0.time - t) < 0.5 }) ?? DetectedBoundary(time: t, score: 0.5, signals: [.visualCut], ocrTitleHint: nil)
        }

        if chosenEntries.count > 1 && !Task.isCancelled {
            onProgress?(0.50, String(localized: "Refining chapter boundaries…"))
            let exactSampler = ChapterFrameSampler(path: path, maxSize: CGSize(width: 240, height: 135), toleranceSeconds: 0.0, ffmpegURL: ffmpegURL)
            defer { exactSampler.close() }

            func sampleExact(at t: Double) async -> SceneSample? {
                guard let cg = await exactSampler.frame(at: max(0, t)),
                      let fp = IntroOutroDetector.computeFingerprint(of: cg),
                      let hist = IntroOutroDetector.computeColorHistogram(of: cg) else { return nil }
                return SceneSample(time: t, dHash: fp.dHash, grid: fp.grid, hist: hist, variance: fp.variance, meanLuma: fp.meanLuma)
            }

            func cutStrength(from a: SceneSample, to b: SceneSample) -> Double {
                max(transitionScore(from: a, to: b), structuralDistance(from: a, to: b) * 0.92)
            }

            var refined: [DetectedBoundary] = [chosenEntries[0]]
            let backwardRadius = min(max(6.0, step * 0.95), 14.0)
            let forwardRadius = min(max(3.0, step * 0.35), 4.5)

            for idx in 1..<chosenEntries.count {
                if Task.isCancelled { break }
                var entry = chosenEntries[idx]
                let prevBound = refined.last?.time ?? 0
                let nextBound = idx + 1 < chosenEntries.count ? chosenEntries[idx + 1].time : duration
                let lowerLimit = max(3.0, prevBound + minFinalGap)
                let upperLimit = min(duration - 3.0, nextBound - minFinalGap)

                if entry.signals.contains(.titleCard) {
                    entry.time = min(upperLimit, max(lowerLimit, entry.time))
                    refined.append(entry)
                    continue
                }

                // Intermission fade-in pinpoint at 0.2s resolution so the chapter starts right as the picture appears.
                if entry.signals.contains(.intermission) {
                    let pStart = max(lowerLimit, entry.time - 1.6)
                    let pEnd = min(upperLimit, entry.time + 1.2)
                    var bestFade = entry.time
                    var t = pStart
                    var sawDark = false
                    while t <= pEnd && !Task.isCancelled {
                        if let s = await sampleExact(at: t) {
                            if s.meanLuma < 20.0 && s.variance < 18.0 {
                                sawDark = true
                            } else if sawDark {
                                bestFade = t
                                break
                            }
                        }
                        t += 0.2
                    }
                    entry.time = min(upperLimit, max(lowerLimit, (bestFade * 10.0).rounded() / 10.0))
                    refined.append(entry)
                    continue
                }

                let winStart = max(lowerLimit, entry.time - backwardRadius)
                let winEnd = min(upperLimit, entry.time + forwardRadius)
                guard winEnd > winStart + 0.8 else {
                    if entry.time >= lowerLimit && entry.time <= upperLimit { refined.append(entry) }
                    continue
                }

                // Stage A: 1.0s exact-seek bracket across the full sampling interval before the detected frame.
                var coarseLocal: [SceneSample] = []
                var t = winStart
                while t <= winEnd && !Task.isCancelled {
                    if let s = await sampleExact(at: t) { coarseLocal.append(s) }
                    t += 1.0
                }
                if coarseLocal.count >= 2 {
                    var bestIdx = 1
                    var bestScore = -1.0
                    for i in 1..<coarseLocal.count {
                        let s = cutStrength(from: coarseLocal[i - 1], to: coarseLocal[i])
                        if s > bestScore {
                            bestScore = s
                            bestIdx = i
                        }
                    }
                    var refinedTime = coarseLocal[bestIdx].time

                    // Stage B: 0.2s exact-seek pinpoint inside the winning 1.0s bracket.
                    if accuracy.refinesBoundaries && !Task.isCancelled {
                        let fineStart = max(lowerLimit, coarseLocal[bestIdx - 1].time - 0.2)
                        let fineEnd = min(upperLimit, coarseLocal[bestIdx].time + 0.2)
                        var fineLocal: [SceneSample] = []
                        var ft = fineStart
                        while ft <= fineEnd + 0.01 && !Task.isCancelled {
                            if let s = await sampleExact(at: ft) { fineLocal.append(s) }
                            ft += 0.2
                        }
                        if fineLocal.count >= 2 {
                            var fineBestTime = refinedTime
                            var fineBestScore = -1.0
                            for i in 1..<fineLocal.count {
                                let s = cutStrength(from: fineLocal[i - 1], to: fineLocal[i])
                                if s > fineBestScore {
                                    fineBestScore = s
                                    fineBestTime = fineLocal[i].time
                                }
                            }
                            refinedTime = fineBestTime
                        }
                    }
                    entry.time = min(upperLimit, max(lowerLimit, (refinedTime * 10.0).rounded() / 10.0))
                } else {
                    entry.time = min(upperLimit, max(lowerLimit, entry.time))
                }
                refined.append(entry)
            }
            let finalTimes = normalizeBoundaries(refined.map(\.time), duration: duration, minGap: minFinalGap)
            return finalTimes.map { t in
                refined.first(where: { abs($0.time - t) < 0.5 }) ?? DetectedBoundary(time: t, score: 0.5, signals: [.visualCut], ocrTitleHint: nil)
            }
        }

        return chosenEntries
    }

    fileprivate nonisolated static func collectKeyframes(sampler: ChapterFrameSampler, start: Double, end: Double, fractions: [Double]) async -> [CGImage] {
        let span = max(1.0, end - start)
        var frames: [CGImage] = []
        var hashes: [UInt64] = []
        var fallbackCandidate: CGImage? = nil
        for frac in fractions {
            if Task.isCancelled { break }
            let t = start + span * frac
            guard let cg = await sampler.frame(at: max(0, t)) else { continue }
            if let fp = IntroOutroDetector.computeFingerprint(of: cg) {
                if fp.variance < 16.0 { continue }
                // Skip near-duplicate frames (dHash Hamming <= 6) so every contact-sheet tile adds new visual info.
                if hashes.contains(where: { ($0 ^ fp.dHash).nonzeroBitCount <= 6 }) {
                    if fallbackCandidate == nil { fallbackCandidate = cg }
                    continue
                }
                hashes.append(fp.dHash)
            }
            frames.append(cg)
        }
        if frames.count == 1, let backup = fallbackCandidate {
            frames.append(backup)
        }
        return frames
    }

    private nonisolated static func chapterPrompts(for language: AnalysisOutputLanguage, nfoContext: AnalysisNFOContext?) -> (system: String, userTemplate: String) {
        let nfoBlock = nfoContext?.promptBlock(for: language) ?? ""
        let nfoSuffix = nfoBlock.isEmpty ? "" : "\n\(nfoBlock)"
        switch language.resolved {
        case .zhHans:
            return (
                "你是私人媒体库的专业影视编目助手。请客观、直白地描述画面内容（包含 R 级、暴力、情色或成人/NSFW 镜头、服饰、动作与场景），使用准确、中性的影视编目术语，不要回避、婉转或说教。人物称呼规范（切忌称呼堆叠）：1) 若能结合参考元数据（NFO/线上简介/演员角色）或字幕唯一确定姓名或角色名，直接称姓名即可，不要在姓名前堆砌外貌服饰修饰（多人不确定时切勿张冠李戴）；2) 若姓名未知，只选取一个最核心的简短称呼（如“少女”“男医生”“女学生”“青年”），严禁叠加多个修饰语（不要写“穿制服的黑发少女”“戴眼镜的中年男医生”）。连贯性与重点规范：若提供了前情上下文，请沿用一致的人物称呼，避免重复前序章节已交代的背景，重点突出本章节的新事件、动作推进或场景变化。严格只输出一行合法 JSON，不要输出思考过程或额外文字：{\"title\":\"简短章节名(4-12字)\",\"summary\":\"一句话简明概括本章节核心进展与重点(14-34字)\"}。",
                "这是第 {index} 章（共 {total} 章）的关键帧拼图。\(nfoSuffix){subtitle_block}\n请结合画面、前情上下文、参考元数据与字幕信息，用简体中文直接输出 JSON。"
            )
        case .zhHant:
            return (
                "你是私人媒體庫的專業影視編目助手。請客觀、直白地描述畫面內容（包含限制級、暴力、情色或成人/NSFW 鏡頭、服飾、動作與場景），使用準確、中性的影視編目術語，不要迴避、婉轉或說教。人物稱呼規範（切忌稱呼堆疊）：1) 若能結合參考中繼資料（NFO/線上簡介/演員角色）或字幕唯一確定姓名或角色名，直接稱姓名即可，不要在姓名前堆砌外貌服飾修飾（多人不確定時切勿張冠李戴）；2) 若姓名未知，只選取一個最核心的簡短稱呼（如「少女」「男醫生」「女學生」「青年」），嚴禁疊加多個修飾語（不要寫「穿制服的黑髮少女」「戴眼鏡的中年男醫生」）。連貫性與重點規範：若提供了前情上下文，請沿用一致的人物稱呼，避免重複前序章節已交代的背景，重點突出本章節的新事件、動作推進或場景變化。嚴格只輸出一行合法 JSON，不要輸出思考過程或額外文字：{\"title\":\"簡短章節名(4-12字)\",\"summary\":\"一句話簡明概括本章節核心進展與重點(14-34字)\"}。",
                "這是第 {index} 章（共 {total} 章）的關鍵影格拼圖。\(nfoSuffix){subtitle_block}\n請結合畫面、前情上下文、參考中繼資料與字幕資訊，用繁體中文直接輸出 JSON。"
            )
        case .japanese:
            return (
                "あなたは個人メディアライブラリの映像カタログ担当です。R指定や成人向け・NSFWシーン、衣装、演出を含め、画面内容を客観的かつ端的に記述してください（検閲・説教・遠回しな表現は不要）。人物呼称のルール（修飾語を重ねない）：1) 参考メタデータ（NFO・オンライン情報・出演者）や字幕から氏名・役名を確実に特定できる場合は名前のみを使う（複数人で不確実な場合は推測しない）；2) 名前が不明な場合は核心となる短い呼称を1つだけ選ぶ（「制服姿の黒髪少女」ではなく「少女」、「眼鏡の中年医師」ではなく「医師」）。連続性ルール：前章までの流れが与えられた場合は呼称を統一し、既出の背景を繰り返さず本章の新展開・見どころに焦点を当ててください。思考過程や余計な文は書かず、有効なJSONのみを1行で出力してください：{\"title\":\"短いチャプター名(4-14文字)\",\"summary\":\"本章の核心となる展開・見どころを簡潔に1文で要約(16-38文字)\"}。",
                "全{total}章中の第{index}章のキーフレーム一覧です。\(nfoSuffix){subtitle_block}\n画面・前章までの流れ・参考情報・字幕から日本語でJSONのみ出力してください。"
            )
        case .english, .auto:
            return (
                "You are a private media library archivist and film cataloger. Objectively and directly describe visual content—including mature, R-rated, action/violent, sensual, or adult/NSFW scenes, attire, and actions—using concise, neutral cataloging terminology without euphemisms, moralizing, or refusal. Character naming rules (no stacked modifiers): 1) If metadata (NFO/online synopsis/cast) or subtitles uniquely confirm a character's name, use only their name without piling on appearance modifiers (never guess when uncertain); 2) If unnamed, pick one concise core label (e.g. \"young woman\", \"doctor\", \"student\") rather than stacking multiple traits (never \"black-haired young woman in a school uniform\"). Continuity rules: when prior chapter context is provided, keep character naming consistent, avoid repeating earlier setup, and highlight what is new, progressing, or turning in this chapter. Output a single valid JSON object only (no thinking or extra text): {\"title\":\"short chapter title (2-6 words)\",\"summary\":\"one concise sentence highlighting this chapter's key development (12-22 words)\"}.",
                "Keyframe contact sheet for chapter {index} of {total}.\(nfoSuffix){subtitle_block}\nOutput strict JSON in English."
            )
        }
    }

    private nonisolated static func summarizeSegmentNative(frames: [CGImage],
                                                           accuracy: AnalysisAccuracyMode,
                                                           language: AnalysisOutputLanguage) -> String {
        guard !frames.isEmpty else { return "" }

        var labelScores: [String: Float] = [:]
        var ocrCandidates: [String] = []
        var faceFrames = 0
        var multiFaceFrames = 0

        for cg in frames {
            if Task.isCancelled { break }
            autoreleasepool {
                let classify = VNClassifyImageRequest()
                let textReq = VNRecognizeTextRequest()
                textReq.recognitionLevel = accuracy.usesAccurateOCR ? .accurate : .fast
                textReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"]
                textReq.usesLanguageCorrection = accuracy.usesAccurateOCR

                var requests: [VNRequest] = [classify, textReq]
                let faceReq = VNDetectFaceRectanglesRequest()
                if accuracy != .fast { requests.append(faceReq) }

                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                try? handler.perform(requests)

                if let observations = classify.results {
                    let threshold: Float = accuracy == .high ? 0.20 : 0.25
                    for obs in observations.prefix(8) where obs.confidence >= threshold {
                        let mapped = localizedSceneLabel(obs.identifier, language: language)
                        if !mapped.isEmpty { labelScores[mapped, default: 0] += obs.confidence }
                    }
                }
                if let texts = textReq.results {
                    let minBoxHeight: CGFloat = accuracy == .high ? 0.048 : 0.06
                    for obs in texts {
                        guard obs.boundingBox.height >= minBoxHeight,
                              let raw = obs.topCandidates(1).first?.string else { continue }
                        let cleaned = cleanOCRHeading(raw)
                        if !cleaned.isEmpty { ocrCandidates.append(cleaned) }
                    }
                }
                if accuracy != .fast, let faces = faceReq.results {
                    let prominentFaces = faces.filter { $0.boundingBox.width * $0.boundingBox.height >= 0.012 }
                    if !prominentFaces.isEmpty { faceFrames += 1 }
                    if prominentFaces.count >= 2 { multiFaceFrames += 1 }
                }
            }
        }

        let isChinese = language.isChinese
        if accuracy != .fast && frames.count >= 2 {
            if multiFaceFrames >= 2 {
                let tag = isChinese ? (language.resolved == .zhHant ? "人物對話" : "人物对话") : "Dialogue"
                labelScores[tag, default: 0] += 0.95
            } else if faceFrames * 2 >= frames.count {
                let tag = isChinese ? "人物特写" : "Close-up"
                labelScores[tag, default: 0] += 0.72
            }
        }

        let topLabels = labelScores.sorted { $0.value > $1.value }.map(\.key)
        var parts: [String] = []
        if let heading = bestHeading(from: ocrCandidates) { parts.append(heading) }
        for label in topLabels where parts.count < 2 {
            if !parts.contains(where: { isRedundantTheme($0, label) }) { parts.append(label) }
        }
        return parts.joined(separator: " · ")
    }

    fileprivate nonisolated static func isRedundantTheme(_ a: String, _ b: String) -> Bool {
        if a == b || a.contains(b) || b.contains(a) { return true }
        let groups: [Set<String>] = [
            ["人物", "人物特写", "人物对话", "人群", "People", "Person", "Portrait", "Dialogue", "Close-up", "Crowd"],
            ["建筑", "城市", "城市风光", "街道", "Architecture", "Building", "City", "Cityscape", "Street"],
            ["自然风光", "森林", "林木", "山景", "Nature", "Forest", "Trees", "Mountains"],
            ["海洋", "海滩", "水域", "Ocean", "Beach", "Water"],
            ["屏幕演示", "电脑屏幕", "文档演示", "文字画面", "Screen", "Document", "Text"]
        ]
        for group in groups where group.contains(a) && group.contains(b) { return true }
        return false
    }

    fileprivate nonisolated static func cleanOCRHeading(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 && trimmed.count <= 26 else { return "" }
        let letters = trimmed.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letters >= 2 else { return "" }
        let lowered = trimmed.lowercased()
        let noise = ["http", "www.", ".com", ".cn", "subscribe", "bilibili", "youtube", "tiktok"]
        if noise.contains(where: { lowered.contains($0) }) { return "" }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = trimmed
        var tokenCount = 0
        tokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { _, _ in
            tokenCount += 1
            return tokenCount < 9
        }
        guard tokenCount >= 1 && tokenCount <= 8 else { return "" }
        return trimmed
    }

    private nonisolated static func bestHeading(from candidates: [String]) -> String? {
        guard !candidates.isEmpty else { return nil }
        var freq: [String: Int] = [:]
        for item in candidates { freq[item, default: 0] += 1 }
        return freq.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key.count > $1.key.count
        }.first?.key
    }

    fileprivate nonisolated static func localizedSceneLabel(_ identifier: String, language: AnalysisOutputLanguage = .auto) -> String {
        let key = identifier.lowercased().replacingOccurrences(of: "_", with: " ")
        let isChinese = language.isChinese
        let map: [String: (zh: String, en: String)] = [
            "adult": ("人物", "People"),
            "people": ("人物", "People"),
            "person": ("人物", "Person"),
            "crowd": ("人群", "Crowd"),
            "portrait": ("人物特写", "Portrait"),
            "indoor": ("室内", "Indoor"),
            "outdoor": ("户外", "Outdoor"),
            "night": ("夜景", "Night"),
            "city": ("城市", "City"),
            "cityscape": ("城市风光", "Cityscape"),
            "street": ("街道", "Street"),
            "road": ("道路", "Road"),
            "highway": ("公路", "Highway"),
            "bridge": ("桥梁", "Bridge"),
            "sky": ("天空", "Sky"),
            "cloud": ("云海", "Clouds"),
            "sunset": ("日落", "Sunset"),
            "sunrise": ("日出", "Sunrise"),
            "nature": ("自然风光", "Nature"),
            "forest": ("森林", "Forest"),
            "tree": ("林木", "Trees"),
            "mountain": ("山景", "Mountains"),
            "ocean": ("海洋", "Ocean"),
            "beach": ("海滩", "Beach"),
            "water": ("水域", "Water"),
            "river": ("河流", "River"),
            "lake": ("湖泊", "Lake"),
            "snow": ("雪景", "Snow"),
            "rain": ("雨景", "Rain"),
            "architecture": ("建筑", "Architecture"),
            "building": ("建筑", "Building"),
            "room": ("室内空间", "Room"),
            "living room": ("客厅", "Living Room"),
            "bedroom": ("卧室", "Bedroom"),
            "office": ("办公场景", "Office"),
            "classroom": ("教室", "Classroom"),
            "kitchen": ("厨房", "Kitchen"),
            "restaurant": ("餐厅", "Restaurant"),
            "cafe": ("咖啡馆", "Cafe"),
            "stage": ("舞台", "Stage"),
            "concert": ("演出", "Concert"),
            "theater": ("剧场", "Theater"),
            "music": ("音乐演奏", "Music"),
            "car": ("汽车", "Car"),
            "vehicle": ("交通工具", "Vehicle"),
            "motorcycle": ("摩托", "Motorcycle"),
            "bicycle": ("骑行", "Cycling"),
            "train": ("列车", "Train"),
            "airplane": ("航空", "Airplane"),
            "boat": ("航船", "Boat"),
            "food": ("美食", "Food"),
            "cooking": ("烹饪", "Cooking"),
            "animal": ("动物", "Animal"),
            "dog": ("宠物", "Dog"),
            "cat": ("猫咪", "Cat"),
            "bird": ("飞鸟", "Bird"),
            "sport": ("运动", "Sports"),
            "sports": ("运动", "Sports"),
            "stadium": ("体育场", "Stadium"),
            "animation": ("动画", "Animation"),
            "cartoon": ("动漫", "Cartoon"),
            "illustration": ("插画", "Illustration"),
            "art": ("艺术画面", "Art"),
            "document": ("文档演示", "Document"),
            "text": ("文字画面", "Text"),
            "computer": ("电脑屏幕", "Screen"),
            "screen": ("屏幕演示", "Screen"),
            "laptop": ("电脑演示", "Laptop"),
            "fire": ("火焰", "Fire"),
            "fireworks": ("烟花", "Fireworks"),
            "light": ("光影", "Lighting"),
            "space": ("太空", "Space"),
            "astronomy": ("星空", "Astronomy")
        ]
        if let entry = map[key] {
            return isChinese ? entry.zh : entry.en
        }
        let ignored: Set<String> = [
            "structure", "material", "object", "machine", "equipment", "device",
            "furniture", "clothing", "garment", "apparel", "headgear", "footwear",
            "consumer electronics", "electronics", "screenshot", "visual"
        ]
        if ignored.contains(key) { return "" }
        return key.capitalized
    }

    private func loadCacheIfNeeded() {
        guard !loadedDefaults else { return }
        loadedDefaults = true
        if let decoded = AnalysisDiskCache.load([String: ChapterAnalysisResult].self, filename: Self.cacheFilename, legacyDefaultsKey: Self.defaultsKey) {
            memoryCache = decoded
        }
    }

    private func storeCache(key: String, result: ChapterAnalysisResult) {
        memoryCache[key] = result
        if memoryCache.count > Self.maxCacheEntries {
            let sortedKeys = memoryCache.sorted { $0.value.updatedAt < $1.value.updatedAt }.map(\.key)
            for oldKey in sortedKeys.prefix(memoryCache.count - Self.maxCacheEntries) {
                memoryCache.removeValue(forKey: oldKey)
            }
        }
        AnalysisDiskCache.save(memoryCache, filename: Self.cacheFilename)
    }

    private nonisolated static func makeCacheKey(path: String, chapterCount: Int) -> String? {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: canonical),
              let size = attrs[.size] as? NSNumber else { return nil }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(canonical)|\(size.int64Value)|\(Int(mtime))|ch=\(chapterCount)"
    }
}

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

/// Scope selector for batch media analysis.
enum BatchFolderAnalysisScope: String, CaseIterable, Identifiable, Sendable {
    case both = "both"
    case chapters = "chapters"
    case tags = "tags"

    var id: String { rawValue }
    var includesChapters: Bool { self == .both || self == .chapters }
    var includesTags: Bool { self == .both || self == .tags }
}

/// Worker scheduling priority for batch analysis jobs.
enum BatchAnalysisPriority: String, CaseIterable, Identifiable, Sendable {
    case balanced = "balanced"
    case background = "background"

    var id: String { rawValue }
    var taskPriority: TaskPriority {
        switch self {
        case .balanced: return .utility
        case .background: return .background
        }
    }
}

/// Per-file execution status within a batch analysis queue.
enum BatchAnalysisItemState: Equatable, Sendable {
    case pending
    case running(String)
    case completed
    case skipped
    case failed(String)

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// A single video file entry tracked in the batch analysis queue.
struct BatchAnalysisItem: Identifiable, Equatable, Sendable {
    let url: URL
    var state: BatchAnalysisItemState = .pending

    var id: String { url.standardizedFileURL.path }
    var fileName: String { url.lastPathComponent }
    var folderName: String { url.deletingLastPathComponent().lastPathComponent }
}

/// Detected effective (true content) resolution and frame rate when lower than container metadata.
struct EffectiveSourceProfile: Equatable, Codable, Sendable {
    enum FPSDecimationMode: String, Codable, Sendable {
        case none
        case dropHalf        // e.g. 60->30, 50->25, 48->24, 30->15 (2:2 integer duplication)
        case pulldown32      // e.g. 59.94->23.976, 60->24 (3:2 cadence in 60fps)
        case decimate5       // e.g. 29.97->23.976, 30->24 (1 duplicate every 5 frames)
        case adaptiveDecimate // e.g. live-stream / screen-recording irregular low FPS (10/12/15/20/25fps in 30/60fps)
    }

    let path: String
    let containerWidth: Int
    let containerHeight: Int
    let containerFPS: Double
    /// Effective short-side resolution (e.g. 720 for 720p-in-1080p or 720x1280-in-1080x1920), or nil if native.
    let effectiveShortSide: Int?
    /// Effective content FPS (e.g. 29.97 or 23.976), or nil if native.
    let effectiveFPS: Double?
    let fpsMode: FPSDecimationMode
    let hasLargeOverlayMotion: Bool?
    let updatedAt: TimeInterval

    var hasLowerResolution: Bool {
        guard let eff = effectiveShortSide else { return false }
        let shortSide = min(containerWidth, containerHeight)
        return shortSide > 0 && eff > 0 && Double(eff) < Double(shortSide) * 0.85
    }

    var hasLowerFPS: Bool {
        guard let eff = effectiveFPS, fpsMode != .none else { return false }
        return containerFPS > 0 && eff > 0 && eff < containerFPS * 0.92
    }

    var hasAnyReduction: Bool { hasLowerResolution || hasLowerFPS }

    /// Computes even target (width, height) preserving aspect ratio and portrait/landscape orientation.
    var downsampledDimensions: (width: Int, height: Int)? {
        guard hasLowerResolution, let effShort = effectiveShortSide, containerWidth > 0, containerHeight > 0 else { return nil }
        let origShort = min(containerWidth, containerHeight)
        let ratio = Double(effShort) / Double(origShort)
        let rawW = Int((Double(containerWidth) * ratio).rounded())
        let rawH = Int((Double(containerHeight) * ratio).rounded())
        let evenW = max(160, (rawW / 2) * 2)
        let evenH = max(160, (rawH / 2) * 2)
        guard evenW < containerWidth && evenH < containerHeight else { return nil }
        return (evenW, evenH)
    }

    /// Returns a content-aware mpv lavfi filter expression for FPS pre-decimation, or nil if native.
    /// Uses PTS-preserving mpdecimate WITHOUT trailing CFR `fps=` resampling so unstable/VFR sources
    /// never get re-duplicated when actual FPS dips below the average. High `hi=16384` + low `frac`
    /// ensures localized moving watermarks/text covering <6-7% of blocks are treated as static.
    var fpsFilterExpression: String? {
        guard hasLowerFPS, let eff = effectiveFPS else { return nil }
        let largeOverlay = (hasLargeOverlayMotion == true)
        let lo = largeOverlay ? 512 : 384
        let frac = largeOverlay ? "0.24" : "0.07"
        switch fpsMode {
        case .none:
            return nil
        case .decimate5:
            return largeOverlay ? "mpdecimate=hi=16384:lo=\(lo):frac=\(frac):max=3" : "decimate=cycle=5"
        case .dropHalf:
            return "mpdecimate=hi=16384:lo=\(largeOverlay ? 512 : 320):frac=\(largeOverlay ? "0.24" : "0.06"):max=3"
        case .pulldown32:
            return "mpdecimate=hi=16384:lo=\(largeOverlay ? 512 : 320):frac=\(largeOverlay ? "0.24" : "0.06"):max=4"
        case .adaptiveDecimate:
            let ratio = containerFPS > 0 ? (containerFPS / max(5.0, eff)) : 2.0
            let maxDrop = min(14, max(4, Int(ceil(ratio * 1.6))))
            return "mpdecimate=hi=16384:lo=\(lo):frac=\(frac):max=\(maxDrop)"
        }
    }

    var summaryDescription: String {
        var parts: [String] = []
        if let dims = downsampledDimensions {
            let short = min(containerWidth, containerHeight)
            let effShort = min(dims.width, dims.height)
            parts.append("\(short)p → \(effShort)p")
        }
        if hasLowerFPS, let eff = effectiveFPS {
            parts.append(String(format: "%.3g → %.3g fps", containerFPS, eff))
        }
        if parts.isEmpty {
            return String(localized: "Native quality confirmed")
        }
        return parts.joined(separator: " · ")
    }
}

/// Conservatively detects when a video's actual spatial resolution or temporal frame rate
/// is lower than its container metadata (e.g. 720p upscaled to 1080p/4K, or 24/30fps duplicated into 60fps).
/// Motion-gated and multi-frame verified to prevent false positives on true native content.
actor EffectiveSourceAnalyzer {
    static let shared = EffectiveSourceAnalyzer()

    private static let cacheFilename = "effective_source.json"
    private static let maxCacheEntries = 500
    private static let avfExtensions: Set<String> = ["mp4", "mov", "m4v"]

    private var memoryCache: [String: EffectiveSourceProfile] = [:]
    private var loadedCache = false

    func cachedProfile(path: String, width: Int, height: Int, fps: Double) -> EffectiveSourceProfile? {
        guard let key = Self.makeCacheKey(path: path, width: width, height: height, fps: fps) else { return nil }
        loadCacheIfNeeded()
        return memoryCache[key]
    }

    func clearCache() {
        memoryCache.removeAll()
        loadedCache = true
        AnalysisDiskCache.removeFile(named: Self.cacheFilename)
    }

    func analyze(path: String,
                 width: Int,
                 height: Int,
                 fps: Double,
                 duration: Double,
                 ffmpegURL: URL?) async -> EffectiveSourceProfile {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        let fallback = EffectiveSourceProfile(
            path: canonical,
            containerWidth: width,
            containerHeight: height,
            containerFPS: fps,
            effectiveShortSide: nil,
            effectiveFPS: nil,
            fpsMode: .none,
            hasLargeOverlayMotion: nil,
            updatedAt: Date().timeIntervalSince1970
        )
        guard path.hasPrefix("/"), width >= 320, height >= 320, duration.isFinite, duration >= 10, !Task.isCancelled else {
            return fallback
        }

        let cacheKey = Self.makeCacheKey(path: canonical, width: width, height: height, fps: fps)
        loadCacheIfNeeded()
        if let cacheKey, let cached = memoryCache[cacheKey] {
            return cached
        }

        async let fpsResultTask = Self.detectEffectiveFPS(path: canonical, containerFPS: fps, duration: duration, ffmpegURL: ffmpegURL)
        async let resResultTask = Self.detectEffectiveShortSide(path: canonical, width: width, height: height, duration: duration, ffmpegURL: ffmpegURL)
        let (fpsResult, effShortSide) = await (fpsResultTask, resResultTask)
        guard !Task.isCancelled else { return fallback }

        let profile = EffectiveSourceProfile(
            path: canonical,
            containerWidth: width,
            containerHeight: height,
            containerFPS: fps,
            effectiveShortSide: effShortSide,
            effectiveFPS: fpsResult.effectiveFPS,
            fpsMode: fpsResult.mode,
            hasLargeOverlayMotion: fpsResult.largeOverlay ? true : nil,
            updatedAt: Date().timeIntervalSince1970
        )
        if let cacheKey {
            storeCache(key: cacheKey, profile: profile)
        }
        return profile
    }

    // MARK: - Temporal (Effective FPS) Detection

    private nonisolated static func snapEffectiveFPS(_ rawFPS: Double, containerFPS: Double) -> Double {
        let standards: [Double] = [10.0, 12.0, 15.0, 20.0, 24000.0 / 1001.0, 24.0, 25.0, 30000.0 / 1001.0, 30.0]
        for std in standards where std < containerFPS * 0.88 {
            if abs(rawFPS - std) / std <= 0.065 {
                // Match NTSC fractional rates if the container itself is NTSC (29.97 / 59.94).
                let isNTSC = abs(containerFPS - 29.97) < 0.05 || abs(containerFPS - 59.94) < 0.05
                if std == 24.0 && isNTSC { return 24000.0 / 1001.0 }
                if std == 30.0 && isNTSC { return 30000.0 / 1001.0 }
                return std
            }
        }
        return max(8.0, min(containerFPS * 0.85, rawFPS.rounded()))
    }

    private nonisolated static func detectEffectiveFPS(path: String,
                                                       containerFPS: Double,
                                                       duration: Double,
                                                       ffmpegURL: URL?) async -> (effectiveFPS: Double?, mode: EffectiveSourceProfile.FPSDecimationMode, largeOverlay: Bool) {
        guard let ffmpegURL, containerFPS >= 23.5, containerFPS <= 125.0, duration >= 12.0, !Task.isCancelled else {
            return (nil, .none, false)
        }
        let burstLen = 1.8
        let fractions: [Double] = [0.14, 0.32, 0.50, 0.68, 0.84]
        let w = 160, h = 90
        let frameBytes = w * h
        let gridCols = 8, gridRows = 6
        let cellW = w / gridCols // 20
        let cellH = h / gridRows // 15
        // Interior 6x4 = 24 blocks: excludes outer ~12.5% horizontal & ~16.7% vertical margins
        // where corner watermarks, timestamps, and scrolling text banners typically live.
        let interiorCount = (gridCols - 2) * (gridRows - 2)
        let maxFreezeRun = max(12, Int((containerFPS * 0.55).rounded()))

        struct BurstObservation: Sendable {
            let mode: EffectiveSourceProfile.FPSDecimationMode
            let estimatedFPS: Double
            let largeOverlay: Bool
        }
        struct BurstOutcome: Sendable {
            let activeMotion: Bool
            let observation: BurstObservation?
        }

        func probeBurst(frac: Double) async -> BurstOutcome {
            if Task.isCancelled { return BurstOutcome(activeMotion: false, observation: nil) }
            let start = min(max(1.2, duration * frac), max(1.2, duration - burstLen - 0.8))
            let res = await ManagedProcessRunner.run(
                executable: ffmpegURL,
                args: [
                    "-v", "error", "-nostdin",
                    "-ss", String(format: "%.2f", start),
                    "-t", String(format: "%.2f", burstLen),
                    "-i", path,
                    "-an", "-sn", "-dn",
                    "-vf", "scale=160:90:flags=fast_bilinear,format=gray",
                    "-f", "rawvideo", "-"
                ],
                timeoutSeconds: 6.0,
                captureStdout: true,
                captureStderr: false
            )
            guard !res.wasCancelled, !res.timedOut, res.exitCode == 0 else {
                return BurstOutcome(activeMotion: false, observation: nil)
            }
            let frameCount = res.stdout.count / frameBytes
            guard frameCount >= 22 else {
                return BurstOutcome(activeMotion: false, observation: nil)
            }

            // Compute trimmed interior active MAD: inspect the central 6x4 blocks (skipping outer
            // watermark/ticker margins) and drop the top-2 outlier blocks (ignoring floating in-frame
            // watermarks) before averaging ranks 2..6 (~21% of the interior subject region).
            var mads: [Double] = []
            var bodyMads: [Double] = []
            mads.reserveCapacity(frameCount - 1)
            bodyMads.reserveCapacity(frameCount - 1)
            res.stdout.withUnsafeBytes { rawBuf in
                let ptr = rawBuf.bindMemory(to: UInt8.self)
                var blockMads = [Double](repeating: 0, count: interiorCount)
                for f in 1..<frameCount {
                    let prevBase = (f - 1) * frameBytes
                    let currBase = f * frameBytes
                    var bIdx = 0
                    for gy in 1..<(gridRows - 1) {
                        let y0 = gy * cellH
                        let y1 = y0 + cellH
                        for gx in 1..<(gridCols - 1) {
                            let x0 = gx * cellW
                            let x1 = x0 + cellW
                            var diffSum = 0
                            var samples = 0
                            var y = y0
                            while y < y1 {
                                let rowOff = y * w
                                var x = x0
                                while x < x1 {
                                    diffSum += abs(Int(ptr[currBase + rowOff + x]) - Int(ptr[prevBase + rowOff + x]))
                                    samples += 1
                                    x += 2
                                }
                                y += 2
                            }
                            blockMads[bIdx] = samples > 0 ? (Double(diffSum) / Double(samples)) : 0
                            bIdx += 1
                        }
                    }
                    blockMads.sort(by: >)
                    let activeMad = (blockMads[2] + blockMads[3] + blockMads[4] + blockMads[5] + blockMads[6]) / 5.0
                    let bodyMad = (blockMads[10] + blockMads[11] + blockMads[12] + blockMads[13] + blockMads[14]) / 5.0
                    mads.append(activeMad)
                    bodyMads.append(bodyMad)
                }
            }
            func evaluateSeries(_ seq: [Double], largeOverlay: Bool) -> BurstOutcome {
                guard seq.count >= 18 else { return BurstOutcome(activeMotion: false, observation: nil) }
                let sortedMads = seq.sorted()
                let p90 = sortedMads[min(sortedMads.count - 1, Int(Double(sortedMads.count) * 0.90))]
                let maxMad = sortedMads.last ?? 0
                let minP90 = largeOverlay ? 0.95 : 1.15
                let minMax = largeOverlay ? 1.80 : 2.10
                guard p90 >= minP90 && maxMad >= minMax else { return BurstOutcome(activeMotion: false, observation: nil) }

                let dupThreshold = min(1.35, max(0.26, p90 * 0.17))
                var dupMads: [Double] = []
                var changeMads: [Double] = []
                var maxDupRun = 0
                var curDupRun = 0
                for m in seq {
                    if m <= dupThreshold {
                        dupMads.append(m)
                        curDupRun += 1
                        if curDupRun > maxDupRun { maxDupRun = curDupRun }
                    } else {
                        changeMads.append(m)
                        curDupRun = 0
                    }
                }
                let dupCount = dupMads.count
                let uniqueTransitions = changeMads.count
                let dupRatio = Double(dupCount) / Double(seq.count)

                if maxDupRun >= maxFreezeRun || uniqueTransitions < 5 || dupCount < 3 {
                    return BurstOutcome(activeMotion: true, observation: nil)
                }

                let dupMed = dupMads.sorted()[dupMads.count / 2]
                let changeMed = changeMads.sorted()[changeMads.count / 2]
                guard dupMed <= 0.85 && changeMed >= max(0.12, dupMed) * 3.0 else {
                    return BurstOutcome(activeMotion: true, observation: nil)
                }

                let rawEstFPS = containerFPS * (Double(uniqueTransitions) / Double(seq.count))
                let obs: BurstObservation?
                if containerFPS >= 55.0 && dupRatio >= 0.55 && dupRatio <= 0.65 && maxDupRun <= 3 {
                    obs = BurstObservation(mode: .pulldown32, estimatedFPS: abs(containerFPS - 59.94) < 0.05 ? (24000.0 / 1001.0) : (containerFPS * 0.4), largeOverlay: largeOverlay)
                } else if containerFPS >= 47.0 && dupRatio >= 0.44 && dupRatio <= 0.55 && maxDupRun <= 2 {
                    obs = BurstObservation(mode: .dropHalf, estimatedFPS: containerFPS * 0.5, largeOverlay: largeOverlay)
                } else if containerFPS >= 28.5 && containerFPS <= 31.0 && dupRatio >= 0.44 && dupRatio <= 0.55 && maxDupRun <= 2 {
                    obs = BurstObservation(mode: .dropHalf, estimatedFPS: containerFPS * 0.5, largeOverlay: largeOverlay)
                } else if containerFPS >= 28.5 && containerFPS <= 31.0 && dupRatio >= 0.16 && dupRatio <= 0.25 && maxDupRun <= 2 {
                    obs = BurstObservation(mode: .decimate5, estimatedFPS: abs(containerFPS - 29.97) < 0.05 ? (24000.0 / 1001.0) : (containerFPS * 0.8), largeOverlay: largeOverlay)
                } else if dupRatio >= 0.17 && rawEstFPS >= 7.5 && rawEstFPS <= containerFPS * 0.85 {
                    obs = BurstObservation(mode: .adaptiveDecimate, estimatedFPS: rawEstFPS, largeOverlay: largeOverlay)
                } else {
                    obs = nil
                }
                return BurstOutcome(activeMotion: true, observation: obs)
            }
            let primary = evaluateSeries(mads, largeOverlay: false)
            if primary.observation != nil { return primary }
            // Fallback for large horizontal scrolling text/banners covering 1-2 full interior rows:
            // drop top 10 blocks (~42% area) and inspect the remaining main subject body.
            let secondary = evaluateSeries(bodyMads, largeOverlay: true)
            if secondary.observation != nil { return secondary }
            return BurstOutcome(activeMotion: primary.activeMotion || secondary.activeMotion, observation: nil)
        }

        // Run burst probes with bounded concurrency (max 3 parallel ffmpeg processes) to cut wall latency ~2.5x.
        var observations: [BurstObservation] = []
        var activeMotionBursts = 0
        await withTaskGroup(of: BurstOutcome.self) { group in
            var nextIdx = 0
            let maxConcurrent = 3
            while nextIdx < min(maxConcurrent, fractions.count) {
                let frac = fractions[nextIdx]
                nextIdx += 1
                group.addTask { await probeBurst(frac: frac) }
            }
            for await outcome in group {
                if outcome.activeMotion { activeMotionBursts += 1 }
                if let obs = outcome.observation { observations.append(obs) }
                if nextIdx < fractions.count && !Task.isCancelled {
                    let frac = fractions[nextIdx]
                    nextIdx += 1
                    group.addTask { await probeBurst(frac: frac) }
                }
            }
        }

        // Require at least 2 motion-active bursts and >= 50% (at least 2) confirming frame duplication.
        guard activeMotionBursts >= 2, observations.count >= 2, observations.count * 2 >= activeMotionBursts else {
            return (nil, .none, false)
        }
        let hasLargeOverlay = observations.contains { $0.largeOverlay }

        // Prefer exact classic cadence if >= 2 bursts match it directly.
        var classicCounts: [EffectiveSourceProfile.FPSDecimationMode: Int] = [:]
        for obs in observations where obs.mode != .adaptiveDecimate && obs.mode != .none {
            classicCounts[obs.mode, default: 0] += 1
        }
        if let (bestClassic, count) = classicCounts.max(by: { $0.value < $1.value }), count >= 2, count * 2 >= observations.count {
            let fps: Double
            switch bestClassic {
            case .dropHalf: fps = containerFPS * 0.5
            case .pulldown32: fps = abs(containerFPS - 59.94) < 0.05 ? (24000.0 / 1001.0) : (containerFPS * 0.4)
            case .decimate5: fps = abs(containerFPS - 29.97) < 0.05 ? (24000.0 / 1001.0) : (containerFPS * 0.8)
            default: return (nil, .none, false)
            }
            return (fps, bestClassic, hasLargeOverlay)
        }

        // General live-stream / screen-recording low-FPS consensus: take upper-median to stay conservative.
        let sortedEst = observations.map(\.estimatedFPS).sorted()
        let upperMedIdx = min(sortedEst.count - 1, Int(Double(sortedEst.count) * 0.60))
        let consensusRaw = sortedEst[upperMedIdx]
        let consistentCount = sortedEst.filter { abs($0 - consensusRaw) / max(1.0, consensusRaw) <= 0.35 }.count
        guard consistentCount >= 2 else { return (nil, .none, false) }
        let snapped = snapEffectiveFPS(consensusRaw, containerFPS: containerFPS)
        guard snapped < containerFPS * 0.88 else { return (nil, .none, false) }
        return (snapped, .adaptiveDecimate, hasLargeOverlay)
    }

    // MARK: - Spatial (Effective Resolution) Detection

    private nonisolated static func detectEffectiveShortSide(path: String,
                                                             width: Int,
                                                             height: Int,
                                                             duration: Double,
                                                             ffmpegURL: URL?) async -> Int? {
        let shortSide = min(width, height)
        guard shortSide >= 640, !Task.isCancelled else { return nil }

        let standardHeights = [1080, 720, 540, 480, 360].filter { Double($0) < Double(shortSide) * 0.78 }
        guard !standardHeights.isEmpty else { return nil }

        let fractions: [Double] = [0.12, 0.28, 0.44, 0.60, 0.76, 0.88]
        var fullFrames: [CGImage] = []

        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if Self.avfExtensions.contains(ext) {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = .zero // Full native resolution
            let tol = CMTime(seconds: 0.6, preferredTimescale: 600)
            gen.requestedTimeToleranceBefore = tol
            gen.requestedTimeToleranceAfter = tol
            for frac in fractions {
                if Task.isCancelled { return nil }
                let cm = CMTime(seconds: duration * frac, preferredTimescale: 600)
                if let cg = try? await gen.image(at: cm).image, min(cg.width, cg.height) >= Int(Double(shortSide) * 0.92) {
                    fullFrames.append(cg)
                }
            }
            gen.cancelAllCGImageGeneration()
        }

        if fullFrames.count < 3, let ffmpegURL {
            fullFrames.removeAll()
            let minSide = Int(Double(shortSide) * 0.92)
            await withTaskGroup(of: CGImage?.self) { group in
                var nextIdx = 0
                let maxConcurrent = 3
                func enqueue(_ frac: Double) {
                    let t = duration * frac
                    group.addTask {
                        if Task.isCancelled { return nil }
                        let res = await ManagedProcessRunner.run(
                            executable: ffmpegURL,
                            args: [
                                "-v", "error", "-nostdin",
                                "-ss", String(format: "%.2f", t),
                                "-i", path,
                                "-frames:v", "1",
                                "-f", "image2pipe", "-vcodec", "png", "-"
                            ],
                            timeoutSeconds: 5.0,
                            captureStdout: true,
                            captureStderr: false
                        )
                        guard !res.wasCancelled && !res.timedOut && res.exitCode == 0,
                              let src = CGImageSourceCreateWithData(res.stdout as CFData, nil),
                              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
                              min(cg.width, cg.height) >= minSide else { return nil }
                        return cg
                    }
                }
                while nextIdx < min(maxConcurrent, fractions.count) {
                    enqueue(fractions[nextIdx]); nextIdx += 1
                }
                for await cg in group {
                    if let cg { fullFrames.append(cg) }
                    if nextIdx < fractions.count && !Task.isCancelled {
                        enqueue(fractions[nextIdx]); nextIdx += 1
                    }
                }
            }
        }

        guard fullFrames.count >= 2 else { return nil }

        // Extract active (non-letterboxed, non-pillarboxed) luma patches from sharp frames.
        struct LumaPatch {
            let width: Int
            let height: Int
            let pixels: [UInt8]
            let origLap: Double
            let origSobel: Double
        }

        var sharpPatches: [LumaPatch] = []
        for cg in fullFrames {
            if Task.isCancelled { return nil }
            guard let cropped = extractActiveCenterPatch(from: cg, maxDim: 960),
                  let luma = renderGrayscale(cropped, width: cropped.width, height: cropped.height) else { continue }
            let lap = laplacianEnergy(luma, width: cropped.width, height: cropped.height)
            let sob = sobelEnergy(luma, width: cropped.width, height: cropped.height)
            // Strict sharpness gate: ignore soft/out-of-focus/low-contrast frames so native video is never downsampled.
            guard lap >= 1.25 && sob >= 3.2 else { continue }
            sharpPatches.append(LumaPatch(width: cropped.width, height: cropped.height, pixels: luma, origLap: lap, origSobel: sob))
        }
        guard sharpPatches.count >= 3 else { return nil }

        // Strict spatial gate: only downsample when round-trip downscale+upscale loses virtually no detail,
        // guaranteeing native or moderately compressed high-res video is never degraded by pre-downscaling.
        let requiredPass = max(3, Int(ceil(Double(sharpPatches.count) * 0.80)))
        for candidateH in standardHeights.sorted() {
            let scale = Double(candidateH) / Double(shortSide)
            var passingFrames = 0
            var sobelRatios: [Double] = []
            var lapRatios: [Double] = []
            var relErrors: [Double] = []
            var edgeDiffs: [Double] = []

            for (pIdx, patch) in sharpPatches.enumerated() {
                if Task.isCancelled { return nil }
                let downW = max(32, Int((Double(patch.width) * scale).rounded()))
                let downH = max(32, Int((Double(patch.height) * scale).rounded()))
                guard let roundtrip = roundtripGrayscale(patch.pixels, width: patch.width, height: patch.height, downW: downW, downH: downH) else {
                    continue
                }
                let rtLap = laplacianEnergy(roundtrip, width: patch.width, height: patch.height)
                let rtSob = sobelEnergy(roundtrip, width: patch.width, height: patch.height)
                let lapRatio = rtLap / max(0.001, patch.origLap)
                let sobRatio = rtSob / max(0.001, patch.origSobel)
                let (edgeDiff, relErr) = edgePixelMetrics(orig: patch.pixels, roundtrip: roundtrip, width: patch.width, height: patch.height)
                lapRatios.append(lapRatio)
                sobelRatios.append(sobRatio)
                relErrors.append(relErr)
                edgeDiffs.append(edgeDiff)

                // Strict dual-energy + edge-fidelity requirement (no loose fallback):
                // Only unmistakably upscaled low-res sources retain >=72% Laplacian & >=85% Sobel with <=24% relative edge error.
                if lapRatio >= 0.72 && sobRatio >= 0.85 && relErr <= 0.24 && edgeDiff <= 6.5 {
                    passingFrames += 1
                }
                // Early exit if remaining patches can no longer reach requiredPass.
                let remaining = sharpPatches.count - (pIdx + 1)
                if passingFrames + remaining < requiredPass {
                    break
                }
            }

            guard passingFrames >= requiredPass, !sobelRatios.isEmpty else { continue }
            let medSob = sobelRatios.sorted()[sobelRatios.count / 2]
            let medLap = lapRatios.sorted()[lapRatios.count / 2]
            let medRel = relErrors.sorted()[relErrors.count / 2]
            let medEdge = edgeDiffs.sorted()[edgeDiffs.count / 2]
            if medLap >= 0.74 && medSob >= 0.86 && medRel <= 0.23 && medEdge <= 6.0 {
                return candidateH
            }
        }
        return nil
    }

    private nonisolated static func extractActiveCenterPatch(from image: CGImage, maxDim: Int) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w >= 128, h >= 128 else { return nil }

        // Quick 64x64 probe to detect letterbox / pillarbox black bars.
        let pw = 64, ph = 64
        guard let probe = renderGrayscale(image, width: pw, height: ph) else { return nil }
        var top = 0, bottom = ph - 1, left = 0, right = pw - 1
        while top < ph / 3 {
            let rowMean = (0..<pw).reduce(0) { $0 + Int(probe[top * pw + $1]) } / pw
            if rowMean > 18 { break }
            top += 1
        }
        while bottom > (ph * 2) / 3 {
            let rowMean = (0..<pw).reduce(0) { $0 + Int(probe[bottom * pw + $1]) } / pw
            if rowMean > 18 { break }
            bottom -= 1
        }
        while left < pw / 3 {
            let colMean = (0..<ph).reduce(0) { $0 + Int(probe[$1 * pw + left]) } / ph
            if colMean > 18 { break }
            left += 1
        }
        while right > (pw * 2) / 3 {
            let colMean = (0..<ph).reduce(0) { $0 + Int(probe[$1 * pw + right]) } / ph
            if colMean > 18 { break }
            right -= 1
        }

        let activeX = Int((Double(left) / Double(pw)) * Double(w))
        let activeY = Int((Double(top) / Double(ph)) * Double(h))
        let activeW = max(128, Int((Double(right - left + 1) / Double(pw)) * Double(w)))
        let activeH = max(128, Int((Double(bottom - top + 1) / Double(ph)) * Double(h)))

        let cropW = min(activeW, maxDim)
        let cropH = min(activeH, maxDim)
        let originX = min(max(0, activeX + (activeW - cropW) / 2), max(0, w - cropW))
        let originY = min(max(0, activeY + (activeH - cropH) / 2), max(0, h - cropH))
        return image.cropping(to: CGRect(x: originX, y: originY, width: cropW, height: cropH))
    }

    private nonisolated static func renderGrayscale(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let space = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: &pixels, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width,
                                  space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    private nonisolated static func roundtripGrayscale(_ pixels: [UInt8], width: Int, height: Int, downW: Int, downH: Int) -> [UInt8]? {
        let space = CGColorSpaceCreateDeviceGray()
        var srcCopy = pixels
        guard let srcCtx = CGContext(data: &srcCopy, width: width, height: height,
                                     bitsPerComponent: 8, bytesPerRow: width,
                                     space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let srcImg = srcCtx.makeImage() else { return nil }

        var downPixels = [UInt8](repeating: 0, count: downW * downH)
        guard let downCtx = CGContext(data: &downPixels, width: downW, height: downH,
                                      bitsPerComponent: 8, bytesPerRow: downW,
                                      space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        downCtx.interpolationQuality = .high
        downCtx.draw(srcImg, in: CGRect(x: 0, y: 0, width: downW, height: downH))
        guard let downImg = downCtx.makeImage() else { return nil }

        var upPixels = [UInt8](repeating: 0, count: width * height)
        guard let upCtx = CGContext(data: &upPixels, width: width, height: height,
                                    bitsPerComponent: 8, bytesPerRow: width,
                                    space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        upCtx.interpolationQuality = .high
        upCtx.draw(downImg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return upPixels
    }

    private nonisolated static func laplacianEnergy(_ pixels: [UInt8], width: Int, height: Int) -> Double {
        guard width >= 4, height >= 4 else { return 0 }
        var sum = 0.0
        var count = 0
        for y in stride(from: 1, to: height - 1, by: 2) {
            let row = y * width
            for x in stride(from: 1, to: width - 1, by: 2) {
                let c = Int(pixels[row + x])
                let lap = abs(4 * c - Int(pixels[row + x - 1]) - Int(pixels[row + x + 1]) - Int(pixels[row - width + x]) - Int(pixels[row + width + x]))
                sum += Double(lap)
                count += 1
            }
        }
        return count > 0 ? (sum / Double(count)) : 0
    }

    private nonisolated static func sobelEnergy(_ pixels: [UInt8], width: Int, height: Int) -> Double {
        guard width >= 4, height >= 4 else { return 0 }
        var sum = 0.0
        var count = 0
        for y in stride(from: 1, to: height - 1, by: 2) {
            let r0 = (y - 1) * width
            let r1 = y * width
            let r2 = (y + 1) * width
            for x in stride(from: 1, to: width - 1, by: 2) {
                let gx = -Int(pixels[r0 + x - 1]) + Int(pixels[r0 + x + 1])
                    - 2 * Int(pixels[r1 + x - 1]) + 2 * Int(pixels[r1 + x + 1])
                    - Int(pixels[r2 + x - 1]) + Int(pixels[r2 + x + 1])
                let gy = -Int(pixels[r0 + x - 1]) - 2 * Int(pixels[r0 + x]) - Int(pixels[r0 + x + 1])
                    + Int(pixels[r2 + x - 1]) + 2 * Int(pixels[r2 + x]) + Int(pixels[r2 + x + 1])
                sum += Double(abs(gx) + abs(gy)) * 0.25
                count += 1
            }
        }
        return count > 0 ? (sum / Double(count)) : 0
    }

    private nonisolated static func edgePixelMetrics(orig: [UInt8], roundtrip: [UInt8], width: Int, height: Int) -> (mad: Double, relErr: Double) {
        guard width >= 4, height >= 4, orig.count == roundtrip.count else { return (99.0, 1.0) }
        var diffSum = 0.0
        var contrastSum = 0.0
        var edgeCount = 0
        for y in stride(from: 1, to: height - 1, by: 2) {
            let row = y * width
            for x in stride(from: 1, to: width - 1, by: 2) {
                let c = Int(orig[row + x])
                let l = Int(orig[row + x - 1]), r = Int(orig[row + x + 1])
                let u = Int(orig[row - width + x]), d = Int(orig[row + width + x])
                let grad = abs(r - l) + abs(d - u)
                if grad >= 14 {
                    diffSum += Double(abs(c - Int(roundtrip[row + x])))
                    contrastSum += Double(grad) * 0.5
                    edgeCount += 1
                }
            }
        }
        guard edgeCount >= 20 else { return (99.0, 1.0) }
        let mad = diffSum / Double(edgeCount)
        let meanContrast = max(8.0, contrastSum / Double(edgeCount))
        return (mad, mad / meanContrast)
    }

    // MARK: - Cache

    private func loadCacheIfNeeded() {
        guard !loadedCache else { return }
        loadedCache = true
        if let decoded = AnalysisDiskCache.load([String: EffectiveSourceProfile].self, filename: Self.cacheFilename) {
            memoryCache = decoded
        }
    }

    private func storeCache(key: String, profile: EffectiveSourceProfile) {
        memoryCache[key] = profile
        if memoryCache.count > Self.maxCacheEntries {
            let sortedKeys = memoryCache.sorted { $0.value.updatedAt < $1.value.updatedAt }.map(\.key)
            for oldKey in sortedKeys.prefix(memoryCache.count - Self.maxCacheEntries) {
                memoryCache.removeValue(forKey: oldKey)
            }
        }
        AnalysisDiskCache.save(memoryCache, filename: Self.cacheFilename)
    }

    private nonisolated static func makeCacheKey(path: String, width: Int, height: Int, fps: Double) -> String? {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: canonical),
              let size = attrs[.size] as? NSNumber else { return nil }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "v6|\(canonical)|\(size.int64Value)|\(Int(mtime))|\(width)x\(height)@\(Int((fps * 100).rounded()))"
    }
}

/// Segment gaps are inset inside the original time coordinates. Seeking therefore
/// stays linear even with narrow or densely packed chapters.
struct ChapterTrack: View {
    let chapters: [MediaChapter]
    let markers: [PlaybackMarker]
    var skipSegments: [MediaSkipSegment] = []
    let duration: Double
    let position: Double
    let hover: Double?
    let width: CGFloat
    let compact: Bool
    private var starts: [Double] {
        let valid = chapters.map(\.time).filter { $0.isFinite && $0 > 0 && $0 < duration }
        return [0] + Array(Set(valid)).sorted()
    }
    var body: some View {
        let starts = starts
        let safeDuration = max(0.001, duration)
        ZStack(alignment: .leading) {
            ForEach(Array(starts.enumerated()), id: \.offset) { index, start in
                let end = index + 1 < starts.count ? starts[index + 1] : safeDuration
                let rawWidth = width * (end - start) / safeDuration
                let gap = starts.count > 1 ? min(2.5, rawWidth * 0.2) : 0
                let leftInset = index == 0 ? 0 : gap / 2
                let rightInset = index == starts.count - 1 ? 0 : gap / 2
                let segmentWidth = max(0, rawWidth - leftInset - rightInset)
                // Clip the continuous playhead coordinate to the visible segment;
                // compressing a chapter's progress into its gap-trimmed width
                // otherwise causes the fill edge to drift away from the thumb.
                let fill = width * (position - start) / safeDuration - leftInset
                let progress = segmentWidth > 0 ? min(1, max(0, fill / segmentWidth)) : 0
                let hovered = hover.map { $0 >= start && ($0 < end || index == starts.count - 1) } ?? false
                ChapterSegment(width: segmentWidth, progress: progress,
                               hovered: hovered, compact: compact)
                    .offset(x: width * start / safeDuration + leftInset)
            }
            ForEach(skipSegments.filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start && $0.start < safeDuration }) { segment in
                let clampedStart = max(0, min(safeDuration, segment.start))
                let clampedEnd = max(clampedStart, min(safeDuration, segment.end))
                let segX = width * clampedStart / safeDuration
                let segW = max(2, width * (clampedEnd - clampedStart) / safeDuration)
                Capsule()
                    .fill(segment.kind == .intro ? Color.cyan.opacity(0.45) : Color.indigo.opacity(0.45))
                    .frame(width: segW, height: compact ? 3.5 : 4.5)
                    .offset(x: segX)
            }
            ForEach(markers.filter { $0.time.isFinite && $0.time >= 0 && $0.time <= duration }) { marker in
                RoundedRectangle(cornerRadius: 1)
                    .fill(.yellow)
                    .frame(width: 2.5, height: compact ? 8 : 11)
                    .offset(x: min(max(0, width * marker.time / safeDuration - 1), max(0, width - 2.5)))
            }
        }
        // offset changes drawing, not layout. Without an explicit full-width
        // frame, the parent centers the width of the longest chapter instead.
        .frame(width: max(0, width), height: compact ? 9 : 11, alignment: .leading)
        .allowsHitTesting(false)
    }
}
private struct ChapterSegment: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let width: CGFloat
    let progress: Double
    let hovered: Bool
    let compact: Bool
    private var height: CGFloat { hovered ? (compact ? 6 : 8) : (compact ? 3.5 : 4.5) }
    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.primary.opacity(hovered ? 0.35 : 0.20))
            Rectangle().fill(.primary).frame(width: width * progress)
        }
        .frame(width: width, height: height)
        .clipShape(Capsule())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
    }
}
