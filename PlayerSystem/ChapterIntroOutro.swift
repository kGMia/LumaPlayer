// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation
import Vision
import NaturalLanguage
import ImageIO
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Lightweight cross-container frame reader.
/// Prefers in-process libavformat + AVDISCARD_NONKEY hardware keyframe-only decoding when tolerant sampling
/// is requested (3-5x faster across MKV/WebM/MP4/MOV/TS), falling back to AVFoundation or ffmpeg.
final class ChapterFrameSampler: @unchecked Sendable {
    private static let avfExtensions: Set<String> = ["mp4", "mov", "m4v"]
    private let path: String
    private let maxSize: CGSize
    private let ffmpegURL: URL?
    private let generator: AVAssetImageGenerator?
    private let nativeReader: IIVELocalVideoPreview?
    private let usesAVF: Bool
    private let preferKeyframesOnly: Bool

    init(path: String, maxSize: CGSize, toleranceSeconds: Double, ffmpegURL: URL? = nil) {
        self.path = path
        self.maxSize = maxSize
        self.ffmpegURL = ffmpegURL
        self.preferKeyframesOnly = toleranceSeconds > 0.05
        self.nativeReader = IIVELocalVideoPreview()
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
            self.usesAVF = true
        } else {
            self.generator = nil
            self.usesAVF = false
        }
    }

    func frame(at seconds: Double) async -> CGImage? {
        guard !Task.isCancelled, seconds.isFinite, seconds >= 0 else { return nil }
        if preferKeyframesOnly, let reader = nativeReader,
           let cg = reader.readKeyframePath(path, seconds: seconds)?.image {
            return cg
        }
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
    private static let supportedExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "ts", "m2ts", "mts", "flv", "mpg", "mpeg", "wmv"
    ]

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
        guard Self.supportedExtensions.contains(ext) else { return result }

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

        let sampler = ChapterFrameSampler(path: path, maxSize: CGSize(width: 320, height: 180), toleranceSeconds: 0.8)
        defer { sampler.close() }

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
            var isCreditLike = false
            if let cg = await sampler.frame(at: t),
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
                  supportedExtensions.contains(url.pathExtension.lowercased()) else { continue }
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
        let nativeDur = IIVELocalVideoPreview.probeVideoDuration(forPath: path)
        if nativeDur.isFinite && nativeDur > 0 { return nativeDur }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard avfExtensions.contains(ext) else { return 0 }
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
        let sampler = ChapterFrameSampler(path: path, maxSize: CGSize(width: 128, height: 72), toleranceSeconds: 0.6)
        defer { sampler.close() }

        var samples: [FrameSample] = []
        var t = start
        while t <= end {
            if Task.isCancelled { break }
            if let cg = await sampler.frame(at: t),
               let fp = fingerprint(of: cg, at: t) {
                samples.append(fp)
            }
            t += step
        }
        return samples
    }

    nonisolated static func computeFingerprint(of image: CGImage) -> (dHash: UInt64, grid: [UInt8], variance: Double, meanLuma: Double)? {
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
    nonisolated static func computeColorHistogram(of image: CGImage) -> [Double]? {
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
