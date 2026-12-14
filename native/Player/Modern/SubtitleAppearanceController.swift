// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import SwiftUI
import CryptoKit

/// Pure mpv subtitle-styling command builder decoupled from PlayerModel/MPVSession.
struct SubtitleAppearanceCommandPlan: Equatable, Sendable {
    let font: String
    let primaryFontSize: Double
    let secondaryFontSize: Double
    let primaryScale: Double
    let primaryColor: String
    let secondaryColor: String
    let borderStyle: String
    let outlineSize: String
    let secondaryPosition: String
    let bilingualSpacing: String
    let overrideASS: Bool
    let hasSecondary: Bool
    let hdrPeakMode: String
    let isHDR: Bool
    var isSDREDRBoost: Bool = false

    func commands() -> [[String]] {
        let trimmedFont = font.trimmingCharacters(in: .whitespacesAndNewlines)
        let primarySize = max(18.0, min(96.0, primaryFontSize))
        let secondarySize = max(18.0, min(96.0, secondaryFontSize))
        let clampedPrimaryScale = max(0.5, min(2.5, primaryScale))
        let secondaryScale = max(0.1, min(10.0, (secondarySize / primarySize) * clampedPrimaryScale))

        let isBox = borderStyle == "box"
        let borderSize = outlineSize == "thin" ? "1.0" : outlineSize == "bold" ? "2.6" : "1.65"
        let placeBelow = secondaryPosition == "below"
        // Two spacing tiers measured strictly from upper subtitle bottom to lower subtitle top in 720p PlayResY px:
        // "compact" (-2.0 px trims outer outline padding so strokes sit ~2 px apart), "standard" (+6.0 px).
        let stackGapPlayRes = bilingualSpacing == "standard" ? 6.0 : -2.0
        // Fallback single-line offset when only primary subtitle is visible at the current timestamp.
        let singleLineOffset = max(2.2, min(12.0, ((secondarySize * clampedPrimaryScale * 0.78 + max(0.0, stackGapPlayRes)) / 686.0) * 100.0))
        let primaryPos = (placeBelow && hasSecondary) ? max(80.0, 100.0 - singleLineOffset) : 100.0
        let secondaryPos = placeBelow ? 100.0 : 0.0

        return [
            ["set", "sub-font", trimmedFont.isEmpty ? "sans-serif" : trimmedFont],
            ["set", "sub-font-size", String(Int(primarySize.rounded()))],
            ["set", "sub-color", primaryColor],
            ["set", "secondary-sub-color", secondaryColor],
            ["set", "secondary-sub-scale", String(format: "%.4f", secondaryScale)],
            ["set", "sub-border-style", isBox ? "opaque-box" : "outline-and-shadow"],
            ["set", "sub-back-color", isBox ? "#B0000000" : "#AF000000"],
            ["set", "sub-border-size", isBox ? "4.0" : borderSize],
            ["set", "sub-shadow-offset", isBox ? "0.0" : "1.2"],
            ["set", "sub-stack-gap", (placeBelow && hasSecondary) ? String(format: "%.1f", stackGapPlayRes) : "-100"],
            ["set", "sub-ass-override", (overrideASS || (placeBelow && hasSecondary)) ? "force" : "scale"],
            ["set", "secondary-sub-ass-override", "strip"],
            ["set", "sub-pos", String(format: "%.1f", primaryPos)],
            ["set", "secondary-sub-pos", String(format: "%.1f", secondaryPos)],
            ["set", "sub-hdr-peak", isSDREDRBoost ? "sdr" : (isHDR ? (["sdr", "200", "300", "400"].contains(hdrPeakMode) ? hdrPeakMode : "auto") : "auto")],
            ["set", "image-subs-hdr-peak", isSDREDRBoost ? "sdr" : (isHDR ? (["sdr", "200", "300", "400"].contains(hdrPeakMode) ? hdrPeakMode : "video") : "video")],
        ]
    }
}

extension PlayerModel {
    func applySubtitleAppearance() {
        guard let session else { return }
        let plan = SubtitleAppearanceCommandPlan(
            font: subtitleFont,
            primaryFontSize: subtitleFontSize,
            secondaryFontSize: secondarySubtitleFontSize,
            primaryScale: number("sub-scale") ?? 1.0,
            primaryColor: subtitleColor,
            secondaryColor: secondarySubtitleColor,
            borderStyle: subtitleBorderStyle,
            outlineSize: subtitleOutlineSize,
            secondaryPosition: secondarySubtitlePosition,
            bilingualSpacing: bilingualSubtitleSpacing,
            overrideASS: subtitleOverrideASS,
            hasSecondary: secondarySubtitleID != "no" || liveCaptionPlacement == "top",
            hdrPeakMode: subtitleHDRPeakMode,
            isHDR: isHDRSource,
            isSDREDRBoost: isSDREDRBoostActive
        )
        guard plan != lastAppliedSubtitlePlan else { return }
        lastAppliedSubtitlePlan = plan
        for args in plan.commands() {
            session.command(args)
        }
    }

    func resetSubtitleAppearanceAndTiming() {
        command(["set", "audio-delay", "0"])
        command(["set", "sub-delay", "0"])
        command(["set", "secondary-sub-delay", "0"])
        command(["set", "sub-scale", "1"])
        subtitleBorderStyle = "outline"
        subtitleOutlineSize = "standard"
        bilingualSubtitleSpacing = "compact"
        subtitleFontSize = 38
        subtitleColor = "#FFFFFFFF"
        secondarySubtitleFontSize = 32
        secondarySubtitleColor = "#FFFFFFFF"
        subtitleFont = "sans-serif"
        subtitleOverrideASS = true
        subtitleHDRPeakMode = "200"
        applySubtitleAppearance()
    }

    func updateLiveCaptions(download: Bool = false) {
        guard !systemHDRActive else { liveCaptions.stop(); return }
        liveCaptions.update(session: session, path: path, audio: audioID, language: captionLanguage,
            translationTarget: captionTranslationTarget,
            enabled: liveCaptionPlacement != "off", position: position - (number("audio-delay") ?? 0), paused: paused,
            seeking: snapshot["seeking"] as? Bool == true, download: download)
    }

    func selectSubtitle(_ id: String, secondary: Bool) {
        if systemHDRActive {
            guard id != "live" else { showSystemPlaybackLimitation(); return }
            command(["set", secondary ? "secondary-sid" : "sid", id])
            return
        }
        let placement = secondary ? "top" : "bottom"
        if id == "live" {
            liveCaptionPlacement = placement
            command(["set", secondary ? "secondary-sid" : "sid", "no"])
        } else {
            if liveCaptionPlacement == placement { liveCaptionPlacement = "off" }
            // One embedded/external track cannot occupy both native slots.
            if id != "no", id == (secondary ? subtitleID : secondarySubtitleID) {
                command(["set", secondary ? "sid" : "secondary-sid", "no"])
            }
            command(["set", secondary ? "secondary-sid" : "sid", id])
        }
        applySubtitleAppearance()
        updateLiveCaptions()
    }

    func loadExternalSubtitle(_ url: URL, secondary: Bool = false, showOSD: Bool = true) {
        if systemHDRActive {
            if systemHDRPlayback.loadExternalSubtitle(url, secondary: secondary) {
                if showOSD {
                    osd.show("Subtitle Loaded · \(url.lastPathComponent)", symbol: "captions.bubble.fill")
                }
            } else if showOSD {
                osd.show("Unsupported Subtitle · \(url.lastPathComponent)", symbol: "exclamationmark.triangle")
            }
            return
        }
        if liveCaptionPlacement == (secondary ? "top" : "bottom") {
            liveCaptionPlacement = "off"
            updateLiveCaptions()
        }
        session?.loadSubtitle(url.path, secondary: secondary)
        if showOSD {
            osd.show("Subtitle Loaded · \(url.lastPathComponent)", symbol: "captions.bubble.fill")
        }
    }

    func autoLoadMatchingSubtitles(for videoURL: URL) {
        subtitleDiscoveryTask?.cancel()
        guard autoLoadExternalSubtitles else { return }
        subtitleDiscoveryTask = Task { [weak self] in
            // Brief yield so directory enumeration (especially on SMB/NAS mounts)
            // never competes with initial video demuxer & first-frame decode.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled else { return }
            let match = await Task.detached(priority: .utility) {
                FolderMedia.matchingSubtitles(for: videoURL)
            }.value
            guard !Task.isCancelled, let self, self.path == videoURL.path,
                  self.loaded, self.autoLoadExternalSubtitles else { return }
            if let primary = match.primary {
                self.loadExternalSubtitle(primary, secondary: false, showOSD: false)
            }
            if let secondary = match.secondary {
                self.loadExternalSubtitle(secondary, secondary: true, showOSD: false)
            }
        }
    }
}

// MARK: - Lightweight Online Subtitle Search (Shooter Hash + OpenSubtitles REST)

struct OnlineSubtitleResult: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let language: String
    let format: String
    let source: String
    let downloadURL: URL?
    let openSubtitlesFileID: Int?
}

enum OnlineSubtitleLanguage: String, CaseIterable, Identifiable, Sendable {
    case zhCN = "zh-cn"
    case zhTW = "zh-tw"
    case en = "en"
    case ja = "ja"
    case all = "all"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .zhCN: return "简体中文"
        case .zhTW: return "繁體中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .all: return "All Languages"
        }
    }
    var shooterParam: String {
        switch self {
        case .en: return "Eng"
        default: return "Chn"
        }
    }
}

enum OnlineSubtitleService {
    static let cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("LumaPlayer/OnlineSubtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func cleanedTitleQuery(from path: String, fallbackTitle: String) -> String {
        let raw = path.hasPrefix("/")
            ? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            : fallbackTitle
        var s = raw.replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
        let noisePattern = #"\b(2160p|1080p|720p|480p|4k|uhd|hdr10\+?|hdr|dovi|dv|hlg|x264|x265|h264|h265|hevc|av1|10bit|8bit|web-?dl|webrip|bluray|bdrip|remux|aac|dts|ac3|atmos|truehd)\b"#
        if let regex = try? NSRegularExpression(pattern: noisePattern, options: .caseInsensitive) {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        return s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Classic Shooter 4x4KB MD5 file hash (reads only 16 KB total).
    static func computeShooterHash(for url: URL) -> String? {
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init), size >= 8192 else { return nil }
        let offsets: [UInt64] = [4096, size / 3 * 2, size / 3, size - 8192]
        var hashes: [String] = []
        for offset in offsets {
            do {
                try handle.seek(toOffset: offset)
                guard let chunk = try handle.read(upToCount: 4096), !chunk.isEmpty else { return nil }
                let digest = Insecure.MD5.hash(data: chunk)
                hashes.append(digest.map { String(format: "%02x", $0) }.joined())
            } catch {
                return nil
            }
        }
        return hashes.joined(separator: ";")
    }

    /// Standard OpenSubtitles 64-bit file hash (first 64 KB + last 64 KB + file size).
    static func computeOpenSubtitlesHash(for url: URL) -> String? {
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let chunkSize = 65536
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init), size >= UInt64(chunkSize) else { return nil }
        func sumChunk(_ data: Data) -> UInt64 {
            var total: UInt64 = 0
            data.withUnsafeBytes { raw in
                let count = raw.count / 8
                for i in 0..<count {
                    var v: UInt64 = 0
                    withUnsafeMutableBytes(of: &v) { dst in
                        dst.copyBytes(from: UnsafeRawBufferPointer(rebasing: raw[(i * 8)..<((i + 1) * 8)]))
                    }
                    total &+= UInt64(littleEndian: v)
                }
            }
            return total
        }
        do {
            try handle.seek(toOffset: 0)
            guard let head = try handle.read(upToCount: chunkSize), head.count == chunkSize else { return nil }
            try handle.seek(toOffset: size - UInt64(chunkSize))
            guard let tail = try handle.read(upToCount: chunkSize), tail.count == chunkSize else { return nil }
            let hash = size &+ sumChunk(head) &+ sumChunk(tail)
            return String(format: "%016llx", hash)
        } catch {
            return nil
        }
    }

    static func searchShooter(videoURL: URL, language: OnlineSubtitleLanguage) async throws -> [OnlineSubtitleResult] {
        guard let hash = computeShooterHash(for: videoURL) else { return [] }
        let session = URLSession(configuration: NetworkRequestPolicy.configuration(remaining: 15))
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: URL(string: "https://www.shooter.cn/api/subapi.php")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        var bodyComps = URLComponents()
        bodyComps.queryItems = [
            URLQueryItem(name: "filehash", value: hash),
            URLQueryItem(name: "pathinfo", value: videoURL.lastPathComponent),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "lang", value: language.shooterParam)
        ]
        req.httpBody = bodyComps.percentEncodedQuery?.data(using: .utf8)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else { return [] }
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var out: [OnlineSubtitleResult] = []
        for (groupIdx, item) in array.enumerated() {
            guard let files = item["Files"] as? [[String: Any]] else { continue }
            let desc = (item["Desc"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            for (fileIdx, file) in files.enumerated() {
                guard let link = file["Link"] as? String, let url = URL(string: link) else { continue }
                let ext = ((file["Ext"] as? String) ?? "srt").lowercased()
                guard ["srt", "ass", "ssa", "vtt"].contains(ext) else { continue }
                let label = desc.isEmpty ? "\(videoURL.deletingPathExtension().lastPathComponent).\(ext)" : "\(desc) (.\(ext))"
                out.append(OnlineSubtitleResult(
                    id: "shooter-\(groupIdx)-\(fileIdx)",
                    title: label,
                    language: language == .en ? "EN" : "ZH",
                    format: ext.uppercased(),
                    source: "Shooter Hash Match",
                    downloadURL: url,
                    openSubtitlesFileID: nil
                ))
            }
        }
        return out
    }

    static func searchOpenSubtitles(query: String, movieHash: String?, language: OnlineSubtitleLanguage, apiKey: String) async throws -> [OnlineSubtitleResult] {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { return [] }
        let session = URLSession(configuration: NetworkRequestPolicy.configuration(remaining: 15))
        defer { session.invalidateAndCancel() }
        var comps = URLComponents(string: "https://api.opensubtitles.com/api/v1/subtitles")!
        var qItems: [URLQueryItem] = []
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty { qItems.append(URLQueryItem(name: "query", value: trimmedQuery)) }
        if let movieHash, !movieHash.isEmpty { qItems.append(URLQueryItem(name: "moviehash", value: movieHash)) }
        if language != .all { qItems.append(URLQueryItem(name: "languages", value: language.rawValue)) }
        comps.queryItems = qItems
        var req = URLRequest(url: comps.url!)
        req.setValue(cleanKey, forHTTPHeaderField: "Api-Key")
        req.setValue("LumaPlayer v0.4", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { return [] }
        guard (200...299).contains(http.statusCode) else { throw NetworkMediaError.http(http.statusCode) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["data"] as? [[String: Any]] else { return [] }
        var results: [OnlineSubtitleResult] = []
        for entry in entries.prefix(25) {
            guard let attrs = entry["attributes"] as? [String: Any],
                  let files = attrs["files"] as? [[String: Any]],
                  let firstFile = files.first,
                  let fileID = firstFile["file_id"] as? Int else { continue }
            let release = (attrs["release"] as? String) ?? (firstFile["file_name"] as? String) ?? "Subtitle #\(fileID)"
            let lang = ((attrs["language"] as? String) ?? "").uppercased()
            let hashMatch = (attrs["moviehash_match"] as? Bool) == true
            results.append(OnlineSubtitleResult(
                id: "os-\(fileID)",
                title: release,
                language: lang.isEmpty ? "--" : lang,
                format: "SRT",
                source: hashMatch ? "OpenSubtitles · Hash Match" : "OpenSubtitles",
                downloadURL: nil,
                openSubtitlesFileID: fileID
            ))
        }
        return results
    }

    static func download(_ item: OnlineSubtitleResult, openSubtitlesAPIKey: String) async throws -> URL {
        let session = URLSession(configuration: NetworkRequestPolicy.configuration(remaining: 20))
        defer { session.invalidateAndCancel() }
        let targetURL: URL
        if let direct = item.downloadURL {
            targetURL = direct
        } else if let fileID = item.openSubtitlesFileID {
            let cleanKey = openSubtitlesAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            var req = URLRequest(url: URL(string: "https://api.opensubtitles.com/api/v1/download")!)
            req.httpMethod = "POST"
            req.setValue(cleanKey, forHTTPHeaderField: "Api-Key")
            req.setValue("LumaPlayer v0.4", forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["file_id": fileID])
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let linkStr = json["link"] as? String, let linkURL = URL(string: linkStr) else {
                throw NetworkMediaError.invalid("Failed to get OpenSubtitles download link. Check your API key quota.")
            }
            targetURL = linkURL
        } else {
            throw NetworkMediaError.invalid("This subtitle entry has no available download link.")
        }
        let (data, response) = try await session.data(from: targetURL)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
            throw NetworkMediaError.invalid("Failed to download subtitle file.")
        }
        let ext = ["srt", "ass", "ssa", "vtt"].contains(item.format.lowercased()) ? item.format.lowercased() : "srt"
        let safeName = item.title.replacingOccurrences(of: "/", with: "_").prefix(64)
        let fileURL = cacheDirectory.appendingPathComponent("\(safeName)-\(UUID().uuidString.prefix(6)).\(ext)")
        try data.write(to: fileURL, options: .atomic)
        pruneCacheIfNeeded()
        return fileURL
    }

    private static func pruneCacheIfNeeded() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles),
              files.count > 100 else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
        for old in sorted.prefix(files.count - 80) { try? fm.removeItem(at: old) }
    }
}

struct OnlineSubtitleSheet: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("onlineSubtitles.openSubtitlesAPIKey") private var openSubtitlesAPIKey = ""
    @State private var query = ""
    @State private var language: OnlineSubtitleLanguage = .en
    @State private var results: [OnlineSubtitleResult] = []
    @State private var searching = false
    @State private var downloadingID: String? = nil
    @State private var statusMessage = ""
    @State private var showAPIKeyField = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Online Subtitle Search", systemImage: "captions.bubble.fill")
                    .font(.title3.bold())
                Spacer()
                Button(showAPIKeyField ? "Hide API Settings" : "OpenSubtitles API Key") {
                    showAPIKeyField.toggle()
                }
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                TextField("Title keywords (local videos also use automatic hash matching)", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { runSearch() }
                Picker("Language", selection: $language) {
                    ForEach(OnlineSubtitleLanguage.allCases) { Text($0.title).tag($0) }
                }
                .frame(width: 120)
                Button("Search", systemImage: "magnifyingglass") { runSearch() }
                    .buttonStyle(.borderedProminent)
                    .disabled(searching)
            }

            if showAPIKeyField {
                VStack(alignment: .leading, spacing: 4) {
                    SecureField("OpenSubtitles REST API Key (optional, enables global keyword search)", text: $openSubtitlesAPIKey)
                        .textFieldStyle(.roundedBorder)
                    Text("Without an API key, Shooter local file-hash matching is used automatically.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }

            if searching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Searching online subtitles…").font(.caption).foregroundStyle(.secondary)
                }
            }

            List(results) { item in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.callout).lineLimit(1)
                        Text("\(item.language) · \(item.format) · \(item.source)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if downloadingID == item.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Secondary") { downloadAndLoad(item, secondary: true) }
                            .controlSize(.small)
                            .disabled(downloadingID != nil)
                        Button("Primary") { downloadAndLoad(item, secondary: false) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(downloadingID != nil)
                    }
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 220, maxHeight: 320)

            if !statusMessage.isEmpty {
                Text(statusMessage).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }

            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 560)
        .onAppear {
            if query.isEmpty {
                query = OnlineSubtitleService.cleanedTitleQuery(from: model.path, fallbackTitle: model.title)
            }
            runSearch()
        }
    }

    private func runSearch() {
        searching = true
        statusMessage = ""
        let currentPath = model.path
        let currentQuery = query
        let lang = language
        let apiKey = openSubtitlesAPIKey
        Task {
            var merged: [OnlineSubtitleResult] = []
            var notes: [String] = []
            let localURL = currentPath.hasPrefix("/") ? URL(fileURLWithPath: currentPath) : nil
            if let localURL {
                if let shooterItems = try? await OnlineSubtitleService.searchShooter(videoURL: localURL, language: lang) {
                    merged.append(contentsOf: shooterItems)
                }
            }
            if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                do {
                    let hash = localURL.flatMap { OnlineSubtitleService.computeOpenSubtitlesHash(for: $0) }
                    let osItems = try await OnlineSubtitleService.searchOpenSubtitles(query: currentQuery, movieHash: hash, language: lang, apiKey: apiKey)
                    merged.append(contentsOf: osItems)
                } catch {
                    notes.append("OpenSubtitles: \(NetworkMediaError.message(for: error))")
                }
            } else if merged.isEmpty {
                notes.append(localURL == nil
                    ? "Enter an OpenSubtitles API Key to search subtitles by title for network streams."
                    : "No Shooter hash match found. Add a free OpenSubtitles API Key above to search by title.")
            }
            await MainActor.run {
                results = merged
                searching = false
                statusMessage = merged.isEmpty ? notes.joined(separator: " ") : "Found \(merged.count) subtitle(s). Click to download and load."
            }
        }
    }

    private func downloadAndLoad(_ item: OnlineSubtitleResult, secondary: Bool) {
        downloadingID = item.id
        statusMessage = "Downloading subtitle…"
        let apiKey = openSubtitlesAPIKey
        Task {
            do {
                let localURL = try await OnlineSubtitleService.download(item, openSubtitlesAPIKey: apiKey)
                await MainActor.run {
                    downloadingID = nil
                    model.loadExternalSubtitle(localURL, secondary: secondary, showOSD: true)
                    statusMessage = secondary ? "Loaded as secondary subtitle." : "Loaded as primary subtitle."
                    if !secondary { dismiss() }
                }
            } catch {
                await MainActor.run {
                    downloadingID = nil
                    statusMessage = NetworkMediaError.message(for: error)
                }
            }
        }
    }
}
