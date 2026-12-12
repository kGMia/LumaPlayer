// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import Observation
import Speech
import AVFoundation
import UniformTypeIdentifiers
#if canImport(Translation)
import Translation
#endif

private struct CaptionPacket: Sendable {
    let data: Data
    let pts: Double
    let identity: String
    let state: String
}

/// Bounded async FIFO queue providing true producer backpressure for offline pre-transcription
/// so ffmpeg never outruns SpeechAnalyzer or drops audio chunks.
private actor BoundedCaptionQueue {
    private let capacity: Int
    private var buffer: [CaptionPacket] = []
    private var finished = false
    private var producerWaiters: [CheckedContinuation<Void, Never>] = []
    private var consumerWaiters: [CheckedContinuation<CaptionPacket?, Never>] = []

    init(capacity: Int = 8) {
        self.capacity = max(1, capacity)
    }

    func enqueue(_ packet: CaptionPacket) async {
        guard !finished else { return }
        if !consumerWaiters.isEmpty {
            let consumer = consumerWaiters.removeFirst()
            consumer.resume(returning: packet)
            return
        }
        while buffer.count >= capacity && !finished {
            await withCheckedContinuation { continuation in
                producerWaiters.append(continuation)
            }
        }
        guard !finished else { return }
        if !consumerWaiters.isEmpty {
            let consumer = consumerWaiters.removeFirst()
            consumer.resume(returning: packet)
        } else {
            buffer.append(packet)
        }
    }

    func dequeue() async -> CaptionPacket? {
        if !buffer.isEmpty {
            let packet = buffer.removeFirst()
            if !producerWaiters.isEmpty {
                let producer = producerWaiters.removeFirst()
                producer.resume()
            }
            return packet
        }
        if finished { return nil }
        return await withCheckedContinuation { continuation in
            consumerWaiters.append(continuation)
        }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        let producers = producerWaiters
        producerWaiters.removeAll()
        for p in producers { p.resume() }
        let consumers = consumerWaiters
        consumerWaiters.removeAll()
        for c in consumers { c.resume(returning: nil) }
    }
}
private struct CaptionCue: Sendable {
    let start: Double
    let end: Double
    let text: String
}
struct RecordedCaptionEntry: Sendable, Equatable, Codable {
    let start: Double
    let end: Double
    let text: String
    var translated: String?
}

private struct PersistedCaptionDiskRecord: Codable {
    let path: String
    let language: String
    let translationTarget: String
    let updatedAt: TimeInterval
    let entries: [RecordedCaptionEntry]
}
private enum CaptionFailure: LocalizedError, Equatable {
    case unavailable, language, modelRequired, format, overrun, tap
    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "Apple SpeechTranscriber is unavailable on this Mac.")
        case .language: return String(localized: "This language is not supported by Apple SpeechTranscriber.")
        case .modelRequired: return String(localized: "Download the Apple speech model for this language to begin.")
        case .format: return String(localized: "Could not prepare the speech audio format.")
        case .overrun: return String(localized: "Recognition fell behind. Select Live Captions again to retry.")
        case .tap: return String(localized: "The audio tap is unavailable for this track.")
        }
    }
}

/// Audio conversion and analysis stay off the UI actor. Queues are bounded and a
/// discontinuity starts a new analysis epoch rather than splicing unrelated speech.
private actor CaptionRecognizer {
    private var analyzer: SpeechAnalyzer?
    private var resultTask: Task<Void, Never>?
    private var analysisTask: Task<Void, Never>?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerFormat: AVAudioFormat?
    private var audioConverter: AVAudioConverter?
    private var locale: Locale?
    private var identity = ""
    private var expected: Double?
    private var origin = 0.0
    private var epoch = UUID()
    private var failure: Error?
    private var finalized = false
    private let emit: @Sendable (CaptionCue?) async -> Void
    private static let inputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
    init(emit: @escaping @Sendable (CaptionCue?) async -> Void) { self.emit = emit }

    func prepare(language: String, download: Bool) async throws {
        guard SpeechTranscriber.isAvailable else { throw CaptionFailure.unavailable }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
            throw CaptionFailure.language
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        if await AssetInventory.status(forModules: [transcriber]) != .installed {
            guard download else { throw CaptionFailure.modelRequired }
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
        try Task.checkCancellation()
        self.locale = locale
        // Preheat before enabling the tap so model setup cannot fill its bounded queue.
        try await begin(at: 0)
    }
    private func begin(at pts: Double) async throws {
        await endSegment()
        try Task.checkCancellation()
        guard let locale else { throw CaptionFailure.language }
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let srcFormat = Self.inputFormat else {
            throw CaptionFailure.format
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .utility, modelRetention: .lingering))
        self.analyzer = analyzer
        try await analyzer.prepareToAnalyze(in: format)
        try Task.checkCancellation()
        analyzerFormat = format
        if format == srcFormat {
            audioConverter = nil
        } else {
            guard let converter = AVAudioConverter(from: srcFormat, to: format) else {
                throw CaptionFailure.format
            }
            converter.primeMethod = .none
            audioConverter = converter
        }
        origin = pts
        let stream = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(24))
        continuation = stream.continuation
        let currentEpoch = epoch, base = pts, emit = emit
        resultTask = Task {
            do {
                for try await result in transcriber.results {
                    guard !Task.isCancelled, currentEpoch == self.epoch else { break }
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    let start = base + result.range.start.seconds
                    let end = base + CMTimeRangeGetEnd(result.range).seconds
                    if !text.isEmpty, start.isFinite, end.isFinite {
                        await emit(CaptionCue(start: start, end: end, text: text))
                    }
                }
            } catch { if !Task.isCancelled, currentEpoch == self.epoch { self.failure = error } }
        }
        analysisTask = Task {
            do { try await analyzer.start(inputSequence: stream.stream) }
            catch { if !Task.isCancelled, currentEpoch == self.epoch { self.failure = error } }
        }
    }
    private func convertBuffer(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        guard let converter = audioConverter, let dstFormat = analyzerFormat else {
            return buffer
        }
        let ratio = dstFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(max(1, Int((Double(buffer.frameLength) * ratio).rounded(.up)) + 64))
        guard let output = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: capacity) else {
            throw CaptionFailure.format
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            throw error ?? CaptionFailure.format
        }
        return output
    }
    func consume(_ packets: AsyncStream<CaptionPacket>) async throws {
        for await packet in packets {
            try await processPacket(packet)
        }
    }
    func consume(_ queue: BoundedCaptionQueue) async throws {
        while let packet = await queue.dequeue() {
            try await processPacket(packet)
        }
    }
    private func processPacket(_ packet: CaptionPacket) async throws {
        try Task.checkCancellation()
        if let failure { throw failure }
        if ["tap-unavailable", "unsupported-audio", "conversion-unavailable", "conversion-error"].contains(packet.state) {
            throw CaptionFailure.tap
        }
        if packet.data.isEmpty {
            if packet.state == "finished" { try await finishInput() }
            return
        }
        guard packet.data.count % 4 == 0, packet.pts.isFinite, packet.pts >= 0 else { return }
        if identity.isEmpty { identity = packet.identity }
        if packet.identity != identity || expected.map({ abs(packet.pts - $0) > 0.1 }) == true || analyzer == nil {
            await emit(nil)
            try await begin(at: packet.pts)
            identity = packet.identity
        }
        let frames = packet.data.count / 4
        guard frames <= 32_000,
              let format = Self.inputFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData?[0] else { throw CaptionFailure.format }
        buffer.frameLength = AVAudioFrameCount(frames)
        packet.data.copyBytes(to: UnsafeMutableRawBufferPointer(start: channel, count: packet.data.count))
        expected = packet.pts + Double(frames) / 16_000
        let converted = try convertBuffer(buffer)
        if converted.frameLength > 0 {
            // Sample-clock timestamps are relative to this epoch, mapped back to media PTS in results.
            let startTime = CMTime(value: CMTimeValue(((packet.pts - origin) * 16_000).rounded()), timescale: 16_000)
            let input = AnalyzerInput(buffer: converted, bufferStartTime: startTime)
            if case .dropped = continuation?.yield(input) { throw CaptionFailure.overrun }
        }
        if packet.state == "finished" { try await finishInput() }
    }
    private func finishInput() async throws {
        guard let analyzer, !finalized else { return }
        finalized = true
        if let converter = audioConverter, let dstFormat = analyzerFormat,
           let output = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: 4096) {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if status != .error, output.frameLength > 0 {
                let input = AnalyzerInput(buffer: output)
                if case .dropped = continuation?.yield(input) { throw CaptionFailure.overrun }
            }
        }
        continuation?.finish(); continuation = nil
        try await analyzer.finalizeAndFinishThroughEndOfInput()
    }
    private func endSegment() async {
        epoch = UUID()
        continuation?.finish(); continuation = nil
        resultTask?.cancel(); resultTask = nil
        analysisTask?.cancel(); analysisTask = nil
        let old = analyzer; analyzer = nil; audioConverter = nil; analyzerFormat = nil; failure = nil; finalized = false
        await old?.cancelAndFinishNow()
    }
    func stop() async { await endSegment(); expected = nil; identity = "" }
}

@MainActor @Observable final class LiveCaptionController {
    private(set) var text = ""
    private(set) var translatedText = ""
    private(set) var status = String(localized: "Off")
    private(set) var translationStatus = ""
    private(set) var needsDownload = false
    private(set) var activeSourceLanguage = "en-US"
    private(set) var activeTranslationTarget = "off"
    private(set) var recordedCueCount = 0
    private(set) var preTranscribing = false
    private(set) var preTranscribeProgress: Double = 0.0
    private(set) var preTranscribeStatus = ""
    private(set) var batchTranslating = false
    private(set) var batchTranslateTrigger = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var worker: CaptionRecognizer?
    @ObservationIgnored private var preTranscribeTask: Task<Void, Never>?
    @ObservationIgnored private var preTranscribeWorker: CaptionRecognizer?
    @ObservationIgnored private var preTranscribeProcess: Process?
    @ObservationIgnored private var preTranscribeQueue: BoundedCaptionQueue?
    @ObservationIgnored private var preTranscribeToken = UUID()
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var key = ""
    @ObservationIgnored private var cues: [CaptionCue] = []
    @ObservationIgnored private var recordedCues: [RecordedCaptionEntry] = []
    @ObservationIgnored private var recordedMediaPath = ""
    @ObservationIgnored private var recordedLanguage = ""
    @ObservationIgnored private var recordedDirty = false
    @ObservationIgnored private var lastDiskSaveUptime = 0.0
    @ObservationIgnored private weak var session: MPVSession?
    @ObservationIgnored private var lastPosition = 0.0
    @ObservationIgnored private var lastClock = 0.0
    @ObservationIgnored private var recognizing = false
    @ObservationIgnored private var translationCache: [String: String] = [:]

    var isTranslationActive: Bool {
        guard activeTranslationTarget != "off", !activeTranslationTarget.isEmpty else { return false }
        let srcBase = activeSourceLanguage.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        let dstBase = activeTranslationTarget.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        if srcBase == "zh" && dstBase == "zh" {
            return activeSourceLanguage.lowercased() != activeTranslationTarget.lowercased()
        }
        return !dstBase.isEmpty && srcBase != dstBase
    }

    func setTranslatedText(_ translated: String, forSource source: String) {
        if !translated.isEmpty {
            translationCache[source] = translated
            if translationCache.count > 256 { translationCache.removeAll(keepingCapacity: true) }
            for idx in recordedCues.indices.reversed() where recordedCues[idx].text == source {
                if recordedCues[idx].translated != translated {
                    recordedCues[idx].translated = translated
                    recordedDirty = true
                }
                break
            }
            saveDiskCacheIfNeeded(force: false)
        }
        guard source == text else { return }
        if translatedText != translated { translatedText = translated }
    }

    func setTranslationStatus(_ status: String) {
        if translationStatus != status { translationStatus = status }
    }

    func cachedTranslation(for source: String) -> String? {
        translationCache[source]
    }

    func untranslatedCueTexts() -> [String] {
        var seen = Set<String>()
        var pending: [String] = []
        for entry in recordedCues {
            let src = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !src.isEmpty else { continue }
            if let existing = entry.translated, !existing.isEmpty { continue }
            if translationCache[src] != nil { continue }
            if seen.insert(src).inserted { pending.append(src) }
        }
        return pending
    }

    func applyBatchTranslations(_ pairs: [(source: String, translated: String)]) {
        guard !pairs.isEmpty else { return }
        var map: [String: String] = [:]
        for (src, tr) in pairs where !tr.isEmpty {
            map[src] = tr
            translationCache[src] = tr
        }
        guard !map.isEmpty else { return }
        for idx in recordedCues.indices {
            if let tr = map[recordedCues[idx].text], recordedCues[idx].translated != tr {
                recordedCues[idx].translated = tr
                recordedDirty = true
            }
        }
        if let currentMatch = map[text], translatedText != currentMatch {
            translatedText = currentMatch
        }
        saveDiskCacheIfNeeded(force: true)
    }

    func setBatchTranslationState(active: Bool, status: String? = nil) {
        if batchTranslating != active { batchTranslating = active }
        if let status, preTranscribeStatus != status { preTranscribeStatus = status }
    }

    func triggerBatchTranslationIfNeeded() {
        guard isTranslationActive, !untranslatedCueTexts().isEmpty else { return }
        batchTranslating = true
        preTranscribeStatus = String(localized: "Translating cached captions…")
        batchTranslateTrigger = UUID()
    }

    func makeSRTContent(bilingual: Bool = true) -> String {
        let sorted = recordedCues.filter { !$0.text.isEmpty && $0.start.isFinite && $0.end.isFinite }
            .sorted { $0.start < $1.start }
        guard !sorted.isEmpty else { return "" }
        var lines: [String] = []
        lines.reserveCapacity(sorted.count * 5)
        for (idx, entry) in sorted.enumerated() {
            let start = max(0.0, entry.start)
            var end = max(start + 0.4, entry.end)
            if idx + 1 < sorted.count {
                let nextStart = max(0.0, sorted[idx + 1].start)
                if nextStart > start + 0.15 {
                    end = min(end, nextStart - 0.02)
                }
            }
            lines.append("\(idx + 1)")
            lines.append("\(Self.formatSRTTime(start)) --> \(Self.formatSRTTime(end))")
            lines.append(entry.text)
            if bilingual, let trans = entry.translated?.trimmingCharacters(in: .whitespacesAndNewlines), !trans.isEmpty {
                lines.append(trans)
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func formatSRTTime(_ seconds: Double) -> String {
        let totalMS = max(0, Int((seconds * 1000.0).rounded()))
        let ms = totalMS % 1000
        let totalS = totalMS / 1000
        let s = totalS % 60
        let m = (totalS / 60) % 60
        let h = totalS / 3600
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    func update(session: MPVSession?, path: String, audio: String, language: String,
                translationTarget: String = "off",
                enabled: Bool, position: Double, paused: Bool, seeking: Bool, download: Bool = false) {
        let mediaOrLangChanged = !path.isEmpty && (path != recordedMediaPath || language != recordedLanguage)
        if mediaOrLangChanged {
            cancelPreTranscription()
            saveDiskCacheIfNeeded(force: true)
            recordedMediaPath = path
            recordedLanguage = language
            recordedCues.removeAll(keepingCapacity: true)
            recordedDirty = false
            loadDiskCache(forPath: path, language: language, translationTarget: translationTarget)
            recordedCueCount = recordedCues.count
        }
        if activeSourceLanguage != language || activeTranslationTarget != translationTarget {
            activeSourceLanguage = language
            activeTranslationTarget = translationTarget
            translationCache.removeAll(keepingCapacity: true)
            if !recordedCues.isEmpty {
                for entry in recordedCues {
                    if let tr = entry.translated, !tr.isEmpty { translationCache[entry.text] = tr }
                }
            }
            translatedText = ""
            translationStatus = ""
        }
        let desired = enabled && !path.isEmpty && audio != "no" ? path + "|" + audio + "|" + language : ""
        if desired != key || download {
            stop()
            activeSourceLanguage = language
            activeTranslationTarget = translationTarget
            if !recordedCues.isEmpty {
                for entry in recordedCues {
                    if let tr = entry.translated, !tr.isEmpty { translationCache[entry.text] = tr }
                }
            }
            key = desired
            if !desired.isEmpty, let session { start(session: session, language: language, download: download) }
            else if enabled { status = String(localized: "Waiting for an audio track") }
        }
        if enabled && desired.isEmpty && status != String(localized: "Waiting for an audio track") { status = String(localized: "Waiting for an audio track") }
        if recognizing {
            let phase = paused ? String(localized: "Paused · On-device") : String(localized: "Listening · On-device")
            if status != phase { status = phase }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if seeking || (lastClock > 0 && abs(position - lastPosition) > max(2, (now - lastClock) * 4)) {
            cues.removeAll(); text = ""; translatedText = ""
        }
        lastClock = now; lastPosition = position
        cues.removeAll { $0.end < position - 5 }
        // Never show decode-ahead text before its media timestamp. Late partial
        // results can remain readable briefly; this is live ASR, not zero-latency subtitles.
        // Fall back to persisted recorded cues so reopened files and backward seeks display instantly.
        let liveCurrent = cues.last { $0.start <= position + 0.15 && $0.end + 3 >= position }
        let cachedCurrent = liveCurrent == nil ? recordedCues.last { $0.start <= position + 0.15 && $0.end + 0.5 >= position } : nil
        let next = seeking ? "" : (liveCurrent?.text ?? cachedCurrent?.text ?? "")
        if text != next {
            text = next
            if next.isEmpty || !isTranslationActive {
                translatedText = ""
            } else if let cached = translationCache[next] ?? cachedCurrent?.translated {
                translatedText = cached
            }
        }
        saveDiskCacheIfNeeded(force: false)
    }
    private func start(session: MPVSession, language: String, download: Bool) {
        self.session = session
        let token = generation
        status = download ? String(localized: "Downloading Apple speech model…") : String(localized: "Preparing Apple Speech…")
        let worker = CaptionRecognizer { [weak self] cue in
            await self?.receive(cue, generation: token)
        }
        self.worker = worker
        task = Task { [weak self, weak session] in
            defer { Task { await worker.stop() } }
            do {
                try await worker.prepare(language: language, download: download)
                try Task.checkCancellation()
                guard let self, let session, self.generation == token else { return }
                let stream = AsyncStream<CaptionPacket>.makeStream(bufferingPolicy: .bufferingNewest(8))
                session.setCaptionAudioEnabled(true) { packet in
                    let data = packet["data"] as? Data ?? Data()
                    let pts = Double(packet["pts"] as? String ?? "") ?? .nan
                    let identity = "\(packet["epoch"] ?? "")|\(packet["serial"] ?? "")"
                    stream.continuation.yield(CaptionPacket(data: data, pts: pts, identity: identity,
                                                           state: packet["state"] as? String ?? "waiting"))
                }
                self.recognizing = true
                self.status = String(localized: "Listening · On-device")
                try await worker.consume(stream.stream)
            } catch {
                if !Task.isCancelled, let self, self.generation == token {
                    self.recognizing = false; self.cues.removeAll(); self.text = ""
                    self.needsDownload = (error as? CaptionFailure) == .modelRequired
                    self.status = error.localizedDescription
                    session?.setCaptionAudioEnabled(false, handler: nil)
                }
            }
        }
    }
    private func receive(_ cue: CaptionCue?, generation token: UUID) {
        guard token == generation else { return }
        guard let cue else { cues.removeAll(); text = ""; return }
        // Progressive results replace overlapping volatile phrases.
        cues.removeAll { $0.start >= cue.start - 0.05 || ($0.end > cue.start && $0.start <= cue.start) }
        cues.append(cue)
        if cues.count > 24 { cues.removeFirst(cues.count - 24) }
        recordedCues.removeAll { $0.start >= cue.start - 0.05 && $0.start <= cue.end + 0.05 && ($0.end > cue.start && $0.start <= cue.start + 0.05) }
        let entry = RecordedCaptionEntry(start: cue.start, end: cue.end, text: cue.text, translated: translationCache[cue.text])
        recordedCues.append(entry)
        if recordedCues.count > 10_000 { recordedCues.removeFirst(recordedCues.count - 10_000) }
        if recordedCueCount != recordedCues.count { recordedCueCount = recordedCues.count }
        recordedDirty = true
        saveDiskCacheIfNeeded(force: false)
    }
    func stop() {
        cancelPreTranscription()
        saveDiskCacheIfNeeded(force: true)
        generation = UUID(); task?.cancel(); task = nil
        if let worker { Task { await worker.stop() } }; worker = nil
        session?.setCaptionAudioEnabled(false, handler: nil); session = nil
        key = ""; cues.removeAll(); text = ""; translatedText = ""; translationCache.removeAll()
        status = String(localized: "Off"); translationStatus = ""; needsDownload = false
        lastClock = 0; recognizing = false
    }

    /// Background faster-than-realtime full-video pre-transcription (local files only).
    func startPreTranscription(path: String, duration: Double, language: String) {
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
            preTranscribeStatus = String(localized: "Pre-transcription requires a local video file.")
            return
        }
        guard let ffmpegURL = FFmpegPreviewDecoder.executable else {
            preTranscribeStatus = String(localized: "ffmpeg not found for background pre-transcription.")
            return
        }
        cancelPreTranscription()
        let token = UUID()
        preTranscribeToken = token
        recordedMediaPath = path
        recordedLanguage = language
        activeSourceLanguage = language
        preTranscribing = true
        preTranscribeProgress = 0.0
        preTranscribeStatus = String(localized: "Pre-transcribing audio ahead of playback…")
        let worker = CaptionRecognizer { [weak self] cue in
            await self?.receivePreTranscribed(cue, duration: duration, token: token)
        }
        self.preTranscribeWorker = worker

        preTranscribeTask = Task { [weak self] in
            defer {
                Task { await worker.stop() }
                Task { @MainActor [weak self] in
                    guard let self, self.preTranscribeToken == token else { return }
                    self.preTranscribeProcess?.terminate()
                    self.preTranscribeProcess = nil
                    self.preTranscribeQueue = nil
                    self.preTranscribeWorker = nil
                    self.preTranscribing = false
                }
            }
            do {
                try await worker.prepare(language: language, download: false)
                try Task.checkCancellation()
                let proc = Process()
                proc.executableURL = ffmpegURL
                proc.arguments = [
                    "-v", "error", "-nostdin",
                    "-i", path,
                    "-vn", "-sn", "-dn",
                    "-ac", "1", "-ar", "16000",
                    "-f", "f32le", "-"
                ]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = FileHandle.nullDevice
                try proc.run()
                let queue = BoundedCaptionQueue(capacity: 8)
                let stillActive = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.preTranscribeToken == token else { return false }
                    self.preTranscribeProcess = proc
                    self.preTranscribeQueue = queue
                    return true
                }
                if !stillActive {
                    proc.terminate()
                    await queue.finish()
                    return
                }

                let handle = pipe.fileHandleForReading
                let identity = "pretranscribe|\(token.uuidString)"
                let readerTask = Task.detached(priority: .utility) {
                    let chunkBytes = 16_000 * 4
                    var sampleOffset: Int64 = 0
                    while !Task.isCancelled {
                        let chunk = handle.readData(ofLength: chunkBytes)
                        if chunk.isEmpty { break }
                        let alignedCount = (chunk.count / 4) * 4
                        guard alignedCount > 0 else { continue }
                        let data = alignedCount == chunk.count ? chunk : chunk.prefix(alignedCount)
                        let pts = Double(sampleOffset) / 16_000.0
                        sampleOffset += Int64(alignedCount / 4)
                        await queue.enqueue(CaptionPacket(data: data, pts: pts, identity: identity, state: "active"))
                    }
                    await queue.enqueue(CaptionPacket(data: Data(), pts: Double(sampleOffset) / 16_000.0, identity: identity, state: "finished"))
                    await queue.finish()
                }
                defer {
                    readerTask.cancel()
                    Task { await queue.finish() }
                }
                try await withTaskCancellationHandler {
                    try await worker.consume(queue)
                } onCancel: {
                    Task { await queue.finish() }
                }
                await MainActor.run { [weak self] in
                    guard let self, self.preTranscribeToken == token else { return }
                    self.preTranscribeProgress = 1.0
                    self.preTranscribeStatus = String(localized: "Pre-transcription complete (\(self.recordedCueCount) cues cached)")
                    self.saveDiskCacheIfNeeded(force: true)
                    self.triggerBatchTranslationIfNeeded()
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run { [weak self] in
                        guard let self, self.preTranscribeToken == token else { return }
                        self.preTranscribeStatus = error.localizedDescription
                    }
                }
            }
        }
    }

    func cancelPreTranscription() {
        preTranscribeToken = UUID()
        preTranscribeTask?.cancel()
        preTranscribeTask = nil
        if let q = preTranscribeQueue { Task { await q.finish() } }
        preTranscribeQueue = nil
        if let proc = preTranscribeProcess, proc.isRunning { proc.terminate() }
        preTranscribeProcess = nil
        if let w = preTranscribeWorker { Task { await w.stop() } }
        preTranscribeWorker = nil
        batchTranslating = false
        if preTranscribing {
            preTranscribing = false
            preTranscribeStatus = String(localized: "Pre-transcription stopped")
            saveDiskCacheIfNeeded(force: true)
        }
    }

    private func receivePreTranscribed(_ cue: CaptionCue?, duration: Double, token: UUID) {
        guard token == preTranscribeToken, let cue else { return }
        recordedCues.removeAll { $0.start >= cue.start - 0.05 && $0.start <= cue.end + 0.05 && ($0.end > cue.start && $0.start <= cue.start + 0.05) }
        let entry = RecordedCaptionEntry(start: cue.start, end: cue.end, text: cue.text, translated: translationCache[cue.text])
        recordedCues.append(entry)
        recordedCues.sort { $0.start < $1.start }
        if recordedCues.count > 10_000 { recordedCues.removeFirst(recordedCues.count - 10_000) }
        if recordedCueCount != recordedCues.count { recordedCueCount = recordedCues.count }
        if duration.isFinite && duration > 0 {
            preTranscribeProgress = min(0.99, max(preTranscribeProgress, cue.end / duration))
            let pct = Int((preTranscribeProgress * 100).rounded())
            preTranscribeStatus = String(localized: "Pre-transcribing… \(pct)% (\(recordedCueCount) cues)")
        }
        recordedDirty = true
        saveDiskCacheIfNeeded(force: false)
    }

    private static func cacheDirectoryURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Luma Player/LiveCaptionsCache", isDirectory: true)
    }

    private static func cacheFileURL(forPath path: String, language: String) -> URL {
        var stamp = ""
        if path.hasPrefix("/"),
           let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let size = attrs[.size] as? NSNumber {
            let mtime = Int((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            stamp = "|\(size.int64Value)|\(mtime)"
        }
        let keyString = path + stamp + "|" + language
        var hash: UInt64 = 14695981039346656037
        for byte in keyString.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let filename = String(format: "%016llx.json", hash)
        return cacheDirectoryURL().appendingPathComponent(filename, isDirectory: false)
    }

    private func loadDiskCache(forPath path: String, language: String, translationTarget: String) {
        guard !path.isEmpty, !language.isEmpty else { return }
        let url = Self.cacheFileURL(forPath: path, language: language)
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(PersistedCaptionDiskRecord.self, from: data),
              record.path == path, record.language == language else { return }
        recordedCues = record.entries
        if record.translationTarget == translationTarget || translationTarget == "off" {
            for entry in record.entries {
                if let tr = entry.translated, !tr.isEmpty { translationCache[entry.text] = tr }
            }
        }
    }

    private func saveDiskCacheIfNeeded(force: Bool) {
        guard recordedDirty, !recordedMediaPath.isEmpty, !recordedLanguage.isEmpty, !recordedCues.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !force && now - lastDiskSaveUptime < 4.0 { return }
        recordedDirty = false
        lastDiskSaveUptime = now
        let record = PersistedCaptionDiskRecord(
            path: recordedMediaPath,
            language: recordedLanguage,
            translationTarget: activeTranslationTarget,
            updatedAt: Date().timeIntervalSince1970,
            entries: recordedCues
        )
        let url = Self.cacheFileURL(forPath: recordedMediaPath, language: recordedLanguage)
        let dir = Self.cacheDirectoryURL()
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(record) {
                try? data.write(to: url, options: .atomic)
            }
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]),
               files.count > 64 {
                let sorted = files.sorted {
                    let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return d0 < d1
                }
                for stale in sorted.prefix(files.count - 64) {
                    try? fm.removeItem(at: stale)
                }
            }
        }
    }
}

struct SubtitleAppearance {
    struct Option: Identifiable, Equatable {
        let id: String
        let title: String
    }

    static var colorPresets: [Option] {
        [
            Option(id: "#FFFFFFFF", title: String(localized: "White")),
            Option(id: "#FFFFE14A", title: String(localized: "Yellow")),
            Option(id: "#FF5CE1FF", title: String(localized: "Cyan")),
            Option(id: "#FF7CFC8A", title: String(localized: "Green")),
            Option(id: "#FFF5E6C8", title: String(localized: "Warm Paper")),
            Option(id: "#FFD8DCE3", title: String(localized: "Soft Gray"))
        ]
    }

    static var fontPresets: [Option] {
        [
            Option(id: "sans-serif", title: String(localized: "System Sans-Serif")),
            Option(id: "PingFang TC", title: "PingFang TC"),
            Option(id: "PingFang SC", title: "PingFang SC"),
            Option(id: "Heiti TC", title: "Heiti TC"),
            Option(id: "Songti TC", title: "Songti TC"),
            Option(id: "Kaiti TC", title: "Kaiti TC"),
            Option(id: "Hiragino Sans", title: "Hiragino Sans"),
            Option(id: "Helvetica Neue", title: "Helvetica Neue"),
            Option(id: "Avenir Next", title: "Avenir Next"),
            Option(id: "Menlo", title: "Menlo")
        ]
    }

    static let sizePresets: [Int] = [28, 34, 38, 44, 52, 64]

    static func parseRGBA(_ hex: String) -> (r: Double, g: Double, b: Double, a: Double) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard let value = UInt64(cleaned, radix: 16) else { return (1, 1, 1, 1) }
        if cleaned.count == 8 {
            let a = Double((value >> 24) & 0xFF) / 255.0
            let r = Double((value >> 16) & 0xFF) / 255.0
            let g = Double((value >> 8) & 0xFF) / 255.0
            let b = Double(value & 0xFF) / 255.0
            return (r, g, b, a)
        } else if cleaned.count == 6 {
            let r = Double((value >> 16) & 0xFF) / 255.0
            let g = Double((value >> 8) & 0xFF) / 255.0
            let b = Double(value & 0xFF) / 255.0
            return (r, g, b, 1.0)
        }
        return (1, 1, 1, 1)
    }

    static func color(from hex: String) -> Color {
        let rgba = parseRGBA(hex)
        return Color(.sRGB, red: rgba.r, green: rgba.g, blue: rgba.b, opacity: rgba.a)
    }

    static func hex(from color: Color) -> String {
        guard let nsColor = NSColor(color).usingColorSpace(.sRGB) else { return "#FFFFFFFF" }
        let a = Int((min(1, max(0, nsColor.alphaComponent)) * 255.0).rounded())
        let r = Int((min(1, max(0, nsColor.redComponent)) * 255.0).rounded())
        let g = Int((min(1, max(0, nsColor.greenComponent)) * 255.0).rounded())
        let b = Int((min(1, max(0, nsColor.blueComponent)) * 255.0).rounded())
        return String(format: "#%02X%02X%02X%02X", a, r, g, b)
    }
}

struct LiveCaptionOverlay: View {
    @ObservedObject var model: PlayerModel
    let captions: LiveCaptionController
    var compact = false

    private var isSecondarySlot: Bool {
        model.liveCaptionPlacement == "top"
    }

    private var isTop: Bool {
        isSecondarySlot && model.secondarySubtitlePosition == "top"
    }

    private var bottomPadding: CGFloat {
        if isTop { return compact ? 58 : 96 }
        let scale = max(0.5, min(2.5, model.number("sub-scale") ?? 1.0))
        let gap: CGFloat = model.bilingualSubtitleSpacing == "standard" ? (compact ? 6 : 10) : (compact ? 1 : 2)
        // When Primary is Live Captions (upper) and Secondary mpv track is below it,
        // offset by the lower subtitle's rendered height + constant gap so the gap stays invariant when lower size changes.
        if !isSecondarySlot && model.secondarySubtitlePosition == "below" && model.secondarySubtitleID != "no" {
            let lowerDisplayHeight = CGFloat(max(18.0, min(96.0, model.secondarySubtitleFontSize)) * scale * (compact ? 0.48 : 0.72)) + 10
            return (compact ? 42 : 68) + lowerDisplayHeight + gap
        }
        // When Secondary is Live Captions (lower) placed below Primary mpv track.
        if isSecondarySlot && model.secondarySubtitlePosition == "below" && model.subtitleID != "no" {
            return compact ? 38 : 62
        }
        return compact ? 58 : 96
    }

    private var activeFontSize: Double {
        isSecondarySlot ? model.secondarySubtitleFontSize : model.subtitleFontSize
    }

    private var activeColorHex: String {
        isSecondarySlot ? model.secondarySubtitleColor : model.subtitleColor
    }

    private var captionFont: Font {
        let scale = max(0.5, min(2.5, model.number("sub-scale") ?? 1.0))
        let base = max(18.0, min(96.0, activeFontSize)) * scale
        let size = CGFloat(compact ? base * 0.42 : base * 0.63)
        let family = model.subtitleFont.trimmingCharacters(in: .whitespacesAndNewlines)
        if family.isEmpty || family == "sans-serif" {
            return .system(size: size, weight: .medium)
        }
        return .custom(family, size: size)
    }

    private var translationFont: Font {
        let scale = max(0.5, min(2.5, model.number("sub-scale") ?? 1.0))
        let base = max(16.0, min(88.0, model.secondarySubtitleFontSize)) * scale
        let size = CGFloat(compact ? base * 0.40 : base * 0.58)
        let family = model.subtitleFont.trimmingCharacters(in: .whitespacesAndNewlines)
        if family.isEmpty || family == "sans-serif" {
            return .system(size: size, weight: .medium)
        }
        return .custom(family, size: size)
    }

    var body: some View {
        VStack {
            if !isTop { Spacer(minLength: 0) }
            if !captions.text.isEmpty {
                let isBox = model.subtitleBorderStyle == "box"
                let shadowRadius: CGFloat = model.subtitleOutlineSize == "bold" ? 4.5 : model.subtitleOutlineSize == "thin" ? 1.5 : 3.0
                let boxShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                let spacing: CGFloat = model.bilingualSubtitleSpacing == "standard" ? (compact ? 4 : 6) : (compact ? 1 : 2)
                VStack(spacing: spacing) {
                    Text(captions.text)
                        .font(captionFont)
                        .foregroundStyle(SubtitleAppearance.color(from: activeColorHex))
                        .multilineTextAlignment(.center)
                        .lineLimit(3).truncationMode(.head)
                    if captions.isTranslationActive && !captions.translatedText.isEmpty {
                        Text(captions.translatedText)
                            .font(translationFont)
                            .foregroundStyle(SubtitleAppearance.color(from: model.secondarySubtitleColor))
                            .multilineTextAlignment(.center)
                            .lineLimit(3).truncationMode(.head)
                    }
                }
                .padding(.horizontal, isBox ? 14 : 6)
                .padding(.vertical, isBox ? 6 : 2)
                .shadow(color: isBox ? .clear : .black.opacity(0.95), radius: shadowRadius, x: 0, y: 1)
                .shadow(color: isBox ? .clear : .black.opacity(0.85), radius: shadowRadius * 0.6, x: 0, y: 0)
                .background {
                    if isBox {
                        boxShape
                            .fill(Color.black.opacity(0.42))
                            .glassEffect(.regular, in: boxShape)
                    }
                }
                .padding(.horizontal, compact ? 20 : 54)
                .accessibilityLabel(captions.translatedText.isEmpty ? "Live captions: " + captions.text : "Live captions: " + captions.text + ", " + captions.translatedText)
            }
            if isTop { Spacer(minLength: 0) }
        }
        .padding(.top, compact ? 32 : 52)
        .padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .modifier(LiveCaptionTranslationModifier(captions: captions, enabled: model.liveCaptionPlacement != "off"))
    }
}

struct SubtitleStyleControls: View {
    @ObservedObject var model: PlayerModel

    private var primaryColorBinding: Binding<Color> {
        Binding(
            get: { SubtitleAppearance.color(from: model.subtitleColor) },
            set: { model.subtitleColor = SubtitleAppearance.hex(from: $0) }
        )
    }

    private var secondaryColorBinding: Binding<Color> {
        Binding(
            get: { SubtitleAppearance.color(from: model.secondarySubtitleColor) },
            set: { model.secondarySubtitleColor = SubtitleAppearance.hex(from: $0) }
        )
    }

    private func matchingPresetColor(_ hex: String) -> String {
        let current = hex.uppercased()
        if SubtitleAppearance.colorPresets.contains(where: { $0.id.uppercased() == current }) {
            return current
        }
        return "custom"
    }

    var body: some View {
        Picker("Second Subtitle Position", selection: $model.secondarySubtitlePosition) {
            Text("Below Primary Subtitles").tag("below")
            Text("Top of Video").tag("top")
        }
        if model.secondarySubtitlePosition == "below" {
            Picker("Bilingual Subtitle Spacing", selection: $model.bilingualSubtitleSpacing) {
                Text("Compact").tag("compact")
                Text("Standard").tag("standard")
            }
        }
        Picker("Subtitle Font", selection: $model.subtitleFont) {
            ForEach(SubtitleAppearance.fontPresets) { preset in
                Text(preset.title).tag(preset.id)
            }
            if !SubtitleAppearance.fontPresets.contains(where: { $0.id == model.subtitleFont }) {
                Text(model.subtitleFont).tag(model.subtitleFont)
            }
            Divider()
            ForEach(NSFontManager.shared.availableFontFamilies.filter { family in
                !SubtitleAppearance.fontPresets.contains(where: { $0.id == family })
            }, id: \.self) { family in
                Text(family).tag(family)
            }
        }
        Picker("Subtitle Background", selection: $model.subtitleBorderStyle) {
            Text("Outline & Shadow").tag("outline")
            Text("Translucent Box").tag("box")
        }
        if model.subtitleBorderStyle != "box" {
            Picker("Outline Thickness", selection: $model.subtitleOutlineSize) {
                Text("Thin").tag("thin")
                Text("Standard").tag("standard")
                Text("Bold").tag("bold")
            }
        }
        LabeledContent("Primary Subtitle Size") {
            HStack(spacing: 8) {
                Slider(value: $model.subtitleFontSize, in: 18...96, step: 2)
                    .frame(width: 150)
                    .accessibilityLabel("Primary Subtitle Size")
                Text("\(Int(model.subtitleFontSize.rounded())) pt")
                    .monospacedDigit()
                    .frame(minWidth: 42, alignment: .trailing)
            }
        }
        HStack(spacing: 10) {
            let currentPrimary = matchingPresetColor(model.subtitleColor)
            Picker("Primary Subtitle Color", selection: Binding(
                get: { currentPrimary },
                set: { newValue in
                    if newValue != "custom" { model.subtitleColor = newValue }
                }
            )) {
                ForEach(SubtitleAppearance.colorPresets) { preset in
                    Text(preset.title).tag(preset.id)
                }
                if currentPrimary == "custom" {
                    Text("Custom").tag("custom")
                }
            }
            ColorPicker("", selection: primaryColorBinding, supportsOpacity: true)
                .labelsHidden()
                .help("Choose custom subtitle color")
        }
        LabeledContent("Second Subtitle Size") {
            HStack(spacing: 8) {
                Slider(value: $model.secondarySubtitleFontSize, in: 18...96, step: 2)
                    .frame(width: 150)
                    .accessibilityLabel("Second Subtitle Size")
                Text("\(Int(model.secondarySubtitleFontSize.rounded())) pt")
                    .monospacedDigit()
                    .frame(minWidth: 42, alignment: .trailing)
            }
        }
        HStack(spacing: 10) {
            let currentSecondary = matchingPresetColor(model.secondarySubtitleColor)
            Picker("Second Subtitle Color", selection: Binding(
                get: { currentSecondary },
                set: { newValue in
                    if newValue != "custom" { model.secondarySubtitleColor = newValue }
                }
            )) {
                ForEach(SubtitleAppearance.colorPresets) { preset in
                    Text(preset.title).tag(preset.id)
                }
                if currentSecondary == "custom" {
                    Text("Custom").tag("custom")
                }
            }
            ColorPicker("", selection: secondaryColorBinding, supportsOpacity: true)
                .labelsHidden()
                .help("Choose custom subtitle color")
        }
        Toggle("Apply Style to ASS / Styled Subtitles", isOn: $model.subtitleOverrideASS)
        Picker("HDR Subtitle Brightness", selection: $model.subtitleHDRPeakMode) {
            Text("Auto").tag("auto")
            Text("SDR Reference").tag("sdr")
            Text("200 nits · Comfortable").tag("200")
            Text("300 nits").tag("300")
            Text("400 nits").tag("400")
        }
    }
}

struct SubtitleControls: View {
    @ObservedObject var model: PlayerModel
    let captions: LiveCaptionController
    init(model: PlayerModel) { self.model = model; self.captions = model.liveCaptions }
    var body: some View {
        Picker("Primary Subtitles", selection: Binding(get: {
            !model.systemHDRActive && model.liveCaptionPlacement == "bottom" ? "live" : model.subtitleID
        }, set: { model.selectSubtitle($0, secondary: false) })) {
            Text(String(localized: "Off")).tag("no")
            Label("Live Captions · Apple Speech", systemImage: "waveform").tag("live")
            ForEach(model.subtitles) { Text($0.title).tag(String($0.id)) }
        }
        Picker(model.secondarySubtitlePosition == "below" ? String(localized: "Second Subtitles · Below") : String(localized: "Second Subtitles · Top"), selection: Binding(get: {
            !model.systemHDRActive && model.liveCaptionPlacement == "top" ? "live" : model.secondarySubtitleID
        }, set: { model.selectSubtitle($0, secondary: true) })) {
            Text(String(localized: "Off")).tag("no")
            Label("Live Captions · Apple Speech", systemImage: "waveform").tag("live")
            ForEach(model.subtitles) { Text($0.title).tag(String($0.id)) }
        }
        Button("Load Subtitles…", systemImage: "doc.badge.plus") { model.openPanel(subtitle: true) }
        Button("Load Second Subtitles…", systemImage: "captions.bubble") { model.openPanel(subtitle: true, secondary: true) }
        SubtitleStyleControls(model: model)
        Picker("Speech Language", selection: $model.captionLanguage) {
            Text("English (US)").tag("en-US")
            Text("Chinese (Simplified)").tag("zh-CN")
            Text("Chinese (Traditional)").tag("zh-TW")
            Text("Japanese").tag("ja-JP")
            Text("Korean").tag("ko-KR")
            Text("French").tag("fr-FR")
            Text("German").tag("de-DE")
            Text("Spanish").tag("es-ES")
        }
        Picker("Live Translation (Bilingual)", selection: $model.captionTranslationTarget) {
            Text("Off (Original Only)").tag("off")
            Text("简体中文").tag("zh-Hans")
            Text("繁體中文").tag("zh-Hant")
            Text("English").tag("en")
            Text("日本語").tag("ja")
            Text("한국어").tag("ko")
            Text("Français").tag("fr")
            Text("Deutsch").tag("de")
            Text("Español").tag("es")
        }
        if model.liveCaptionPlacement != "off" {
            Label(captions.status, systemImage: "waveform")
                .font(.caption).foregroundStyle(.secondary)
            if !captions.translationStatus.isEmpty {
                Label(captions.translationStatus, systemImage: "translate")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if captions.needsDownload {
                Button("Download Apple Speech Model", systemImage: "arrow.down.circle") { model.updateLiveCaptions(download: true) }
            } else {
                Button("Restart Live Captions", systemImage: "arrow.clockwise") { model.liveCaptions.stop(); model.updateLiveCaptions() }
            }
        }
        if model.loaded && model.path.hasPrefix("/") {
            if captions.preTranscribing {
                HStack(spacing: 8) {
                    ProgressView(value: captions.preTranscribeProgress)
                        .controlSize(.small)
                    Button("Stop", role: .cancel) { captions.cancelPreTranscription() }
                        .controlSize(.small)
                }
            } else {
                Button("Pre-Transcribe Full Video (Fast)", systemImage: "bolt.horizontal.fill") {
                    captions.startPreTranscription(path: model.path, duration: model.duration, language: model.captionLanguage)
                }
                .disabled(captions.needsDownload)
            }
            if !captions.preTranscribeStatus.isEmpty {
                Text(captions.preTranscribeStatus)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if captions.recordedCueCount > 0 && captions.isTranslationActive && !captions.preTranscribing && !captions.batchTranslating && !captions.untranslatedCueTexts().isEmpty {
            Button("Translate All Cached Captions", systemImage: "translate") {
                captions.triggerBatchTranslationIfNeeded()
            }
        }
        if captions.recordedCueCount > 0 {
            Button("Export Live Captions (.srt)… (\(captions.recordedCueCount))", systemImage: "square.and.arrow.up") {
                model.exportLiveCaptionsSRT(bilingual: true)
            }
        }
        Text("Live captions and bilingual translation run on-device using Apple Speech and Apple Translation; no microphone is recorded. Language pack availability varies by macOS region.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// Attaches Apple's on-device TranslationSession when live or offline batch bilingual translation is active (macOS 15+).
private struct LiveCaptionTranslationModifier: ViewModifier {
    let captions: LiveCaptionController
    let enabled: Bool

    #if canImport(Translation)
    @State private var configuration: TranslationSession.Configuration?
    #endif

    private var sessionNeeded: Bool {
        captions.isTranslationActive && (enabled || captions.batchTranslating || captions.preTranscribing)
    }

    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            content
                .onAppear { syncConfiguration() }
                .onChange(of: enabled) { _, _ in syncConfiguration() }
                .onChange(of: captions.activeSourceLanguage) { _, _ in syncConfiguration() }
                .onChange(of: captions.activeTranslationTarget) { _, _ in syncConfiguration() }
                .onChange(of: captions.batchTranslating) { _, _ in syncConfiguration() }
                .onChange(of: captions.preTranscribing) { _, _ in syncConfiguration() }
                .onChange(of: captions.batchTranslateTrigger) { _, _ in
                    guard sessionNeeded else { return }
                    if configuration == nil { syncConfiguration() }
                    configuration?.invalidate()
                }
                .onChange(of: captions.text) { _, newText in
                    guard enabled, captions.isTranslationActive, !newText.isEmpty else { return }
                    if let cached = captions.cachedTranslation(for: newText) {
                        captions.setTranslatedText(cached, forSource: newText)
                        return
                    }
                    configuration?.invalidate()
                }
                .translationTask(configuration) { session in
                    guard sessionNeeded else { return }
                    nonisolated(unsafe) let translator = session

                    if enabled {
                        let sourceText = await MainActor.run { captions.text }
                        if !sourceText.isEmpty {
                            if let cached = await MainActor.run(body: { captions.cachedTranslation(for: sourceText) }) {
                                await MainActor.run { captions.setTranslatedText(cached, forSource: sourceText) }
                            } else {
                                do {
                                    let response = try await translator.translate(sourceText)
                                    let translated = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                                    await MainActor.run {
                                        captions.setTranslatedText(translated, forSource: sourceText)
                                        captions.setTranslationStatus(String(localized: "Translating · On-device"))
                                    }
                                } catch {
                                    await MainActor.run {
                                        captions.setTranslationStatus(String(localized: "Translation pack unavailable or downloading"))
                                    }
                                }
                            }
                        }
                    }

                    let shouldBatch = await MainActor.run { captions.batchTranslating }
                    if shouldBatch {
                        let pending = await MainActor.run { captions.untranslatedCueTexts() }
                        guard !pending.isEmpty else {
                            await MainActor.run {
                                captions.setBatchTranslationState(active: false, status: String(localized: "Bilingual captions ready (\(captions.recordedCueCount) cues)"))
                            }
                            return
                        }
                        let total = pending.count
                        var done = 0
                        var chunk: [(source: String, translated: String)] = []
                        chunk.reserveCapacity(16)
                        do {
                            for src in pending {
                                try Task.checkCancellation()
                                let stillActive = await MainActor.run { captions.batchTranslating && captions.isTranslationActive }
                                guard stillActive else { break }
                                let response = try await translator.translate(src)
                                let translated = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !translated.isEmpty {
                                    chunk.append((source: src, translated: translated))
                                }
                                done += 1
                                if chunk.count >= 16 || done == total {
                                    let batch = chunk
                                    chunk.removeAll(keepingCapacity: true)
                                    await MainActor.run {
                                        captions.applyBatchTranslations(batch)
                                        captions.setBatchTranslationState(active: true, status: String(localized: "Translating captions… \(done)/\(total)"))
                                    }
                                }
                            }
                            await MainActor.run {
                                if captions.batchTranslating {
                                    captions.setBatchTranslationState(active: false, status: String(localized: "Bilingual captions ready (\(captions.recordedCueCount) cues)"))
                                }
                            }
                        } catch {
                            if !chunk.isEmpty {
                                let batch = chunk
                                await MainActor.run { captions.applyBatchTranslations(batch) }
                            }
                            await MainActor.run {
                                captions.setBatchTranslationState(active: false, status: String(localized: "Batch translation paused (\(done)/\(total))"))
                                captions.setTranslationStatus(String(localized: "Translation pack unavailable or downloading"))
                            }
                        }
                    }
                }
        } else {
            content
        }
        #else
        content
        #endif
    }

    #if canImport(Translation)
    private func syncConfiguration() {
        guard #available(macOS 15.0, *) else { return }
        guard sessionNeeded else {
            configuration = nil
            captions.setTranslationStatus("")
            return
        }
        let source = Locale.Language(identifier: captions.activeSourceLanguage)
        let target = Locale.Language(identifier: captions.activeTranslationTarget)
        configuration = TranslationSession.Configuration(source: source, target: target)
        captions.setTranslationStatus(String(localized: "Translation Ready · On-device"))
    }
    #endif
}
