// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UniformTypeIdentifiers
import MediaPlayer

struct QueueItem: Identifiable, Equatable {
    let id: Int64
    let title: String
    let filename: String
    let current: Bool
}
struct MediaChapter: Identifiable, Equatable {
    let id: Int
    let title: String
    let time: Double
}

extension PlayerModel {
    var canPrevious: Bool { queueIndex > 0 }
    var canNext: Bool { queueIndex >= 0 && queueIndex + 1 < queue.count }
    var isAtBeginning: Bool {
        guard loaded, mediaSeekable else { return true }
        let pos = timeline.presentationPosition
        if PreviousMediaPolicy.isNearBeginning(position: pos, duration: duration) { return true }
        let now = ProcessInfo.processInfo.systemUptime
        if lastRestartedPath == path, now - lastRestartedToStartAt < 2.5, pos < 2.5 {
            return true
        }
        return false
    }
    func chapterTitle(at seconds: Double) -> String? {
        guard let info = chapterPreview(at: seconds) else { return nil }
        if let summary = info.summary, !summary.isEmpty {
            return "\(info.title) · \(summary)"
        }
        return info.title
    }
    func chapterDisplayParts(for chapter: MediaChapter) -> (title: String, summary: String?) {
        let rawTitle = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSummary = chapterSummary(for: chapter.id)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let summary = rawSummary, !summary.isEmpty {
            if !rawTitle.contains(summary) {
                return (rawTitle, summary)
            }
            if let sep = rawTitle.range(of: " · ") {
                let head = String(rawTitle[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = String(rawTitle[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !head.isEmpty && !tail.isEmpty {
                    return (head, tail)
                }
            }
        }
        if let sep = rawTitle.range(of: " · ") {
            let head = String(rawTitle[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(rawTitle[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty && !tail.isEmpty {
                return (head, tail)
            }
        }
        return (rawTitle, nil)
    }
    func chapterPreview(at seconds: Double) -> (title: String, summary: String?)? {
        guard !mediaSwitch.active else { return nil }
        let list = effectiveChapters
        guard !list.isEmpty, seconds.isFinite, seconds >= 0 else { return nil }
        guard let chapter = list.last(where: { $0.time <= seconds + 0.05 }) else { return nil }
        return chapterDisplayParts(for: chapter)
    }
    func previousOrRestart() {
        if loaded, !isAtBeginning {
            lastRestartedToStartAt = ProcessInfo.processInfo.systemUptime
            lastRestartedPath = path
            seek(0)
            osd.show("Beginning of Video", symbol: "backward.end.fill")
        } else if canPrevious {
            lastRestartedToStartAt = 0
            lastRestartedPath = ""
            previousFile()
            osd.show("Previous Video", symbol: "backward.end.fill")
        } else if loaded, mediaSeekable, timeline.presentationPosition > 0.05 {
            seek(0)
            osd.show("Beginning of Video", symbol: "backward.end.fill")
        }
    }
    func previousFile() { guard canPrevious else { return }; lastRestartedToStartAt = 0; lastRestartedPath = ""; cancelFolderScan(); savePosition(); command(["playlist-prev", "weak"]) }
    func nextFile() { guard canNext else { return }; lastRestartedToStartAt = 0; lastRestartedPath = ""; cancelFolderScan(); savePosition(); command(["playlist-next", "weak"]); osd.show("Next Video", symbol: "forward.end.fill") }
    func playQueueItem(_ id: Int64) {
        guard queue.contains(where: { $0.id == id }) else { return }
        systemHDRPlayback.close(restoring: false)
        beginMediaSwitch()
        cancelFolderScan(); savePosition(); session?.playPlaylistID(id)
    }
    func canPlayNextQueueItem(_ id: Int64) -> Bool {
        guard let targetIdx = queue.firstIndex(where: { $0.id == id }) else { return false }
        if queue[targetIdx].current { return false }
        if let currentIdx = queue.firstIndex(where: \.current) {
            return targetIdx != currentIdx + 1
        }
        return targetIdx != 0
    }
    func playNextQueueItem(_ id: Int64) {
        guard canPlayNextQueueItem(id) else { return }
        var order = queue.map(\.id)
        guard let sourceIdx = order.firstIndex(of: id) else { return }
        order.remove(at: sourceIdx)
        let currentID = queue.first(where: \.current)?.id
        let insertIdx: Int
        if let currentID, let curIdx = order.firstIndex(of: currentID) {
            insertIdx = min(order.count, curIdx + 1)
        } else {
            insertIdx = 0
        }
        order.insert(id, at: insertIdx)
        customQueueOrder = order
        if queueSort != "custom" {
            queueSort = "custom"
        } else {
            synchronizeQueueOrder()
        }
    }
    func removeQueueItem(_ id: Int64) {
        cancelFolderScan()
        session?.removePlaylistID(id)
    }
    func deleteQueueFile(_ item: QueueItem) {
        cancelFolderScan()
        guard item.filename.hasPrefix("/") else {
            error = "Only local files can be moved to Trash."
            return
        }
        let fileURL = URL(fileURLWithPath: item.filename).standardizedFileURL
        // Commit queue/history changes only after the filesystem operation succeeds.
        do {
            try FileManager.default.trashItem(at: fileURL, resultingItemURL: nil)
        } catch {
            self.error = "Failed to move \"\(fileURL.lastPathComponent)\" to Trash: \(error.localizedDescription)"
            return
        }
        removeQueueItem(item.id)
        OnlineMovieLibrary.shared.remove(item.filename)
        playbackMemory.remove(item.filename)
        playbackMemory.remove(fileURL.path)
        var updatedRecent = recent
        updatedRecent.removeAll { URL(fileURLWithPath: $0).standardizedFileURL == fileURL }
        if recent != updatedRecent {
            recent = updatedRecent
            UserDefaults.standard.set(recent, forKey: "recent")
        }
        if var saved = UserDefaults.standard.dictionary(forKey: "positions") {
            saved.removeValue(forKey: item.filename)
            saved.removeValue(forKey: fileURL.path)
            UserDefaults.standard.set(saved, forKey: "positions")
        }
    }
    func toggleMute() {
        if systemHDRActive { systemHDRPlayback.toggleMute(); return }
        let nextMuted = !muted
        command(["cycle", "mute"])
        osd.show(nextMuted ? "Muted" : "Unmuted · \(Int(volume.rounded()))%", symbol: nextMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
    }
    func stepFrame(backward: Bool = false) {
        guard loaded, hasMotionVideo else { return }
        // mpv pauses at the destination itself. A separate pause would reset
        // in-flight forward steps when a shortcut repeats before presentation.
        command([backward ? "frame-back-step" : "frame-step"])
        osd.show(backward ? "Previous Frame" : "Next Frame", symbol: backward ? "backward.frame.fill" : "forward.frame.fill")
    }
    func skip(_ direction: Double, long: Bool = false) {
        guard loaded else { return }
        let delta = direction * (long ? longSeekSeconds : seekSeconds)
        seek(delta, relative: true)
        osd.showSkip(delta: delta)
    }
    func changeVolume(_ direction: Double) {
        setVolume(min(100, max(0, volume + direction * volumeStep)), showOSD: true)
    }
    func handleDoubleClick() {
        if miniPlayer { toggleMiniPlayer(); return }
        switch doubleClickAction {
        case "pause": togglePause()
        case "none": break
        default: toggleFullScreen()
        }
    }
    func stop() { cancelFolderScan(); savePosition(); command(["stop"]) }
    func applyRepeat() {
        command(["set", "loop-file", repeatMode == "file" ? "inf" : "no"])
        command(["set", "loop-playlist", repeatMode == "queue" ? "inf" : "no"])
    }
    func clearRecent() {
        recent = []; UserDefaults.standard.removeObject(forKey: "recent")
        UserDefaults.standard.removeObject(forKey: "positions")
        clearPlaybackMemory()
    }
    func showInFinder(path targetPath: String? = nil) {
        let resolved = targetPath ?? path
        guard resolved.hasPrefix("/") else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: resolved)])
    }
    func saveScreenshot() { frameActions.save() }
    func saveScreenshotAs() { frameActions.saveAs() }

    func stepSubtitleDelay(later: Bool, secondary: Bool = false) {
        guard !systemHDRActive else { showSystemPlaybackLimitation(); return }
        guard loaded else { return }
        let key = secondary ? "secondary-sub-delay" : "sub-delay"
        let current = number(key) ?? 0.0
        let next = min(60.0, max(-60.0, ((current + (later ? 0.1 : -0.1)) * 10.0).rounded() / 10.0))
        command(["set", key, String(format: "%.1f", next)])
        telemetry.flush()
        let formatted = String(format: "%+.1f s", next)
        if secondary {
            osd.show("Second Subtitle Delay · \(formatted)", symbol: "captions.bubble")
        } else {
            osd.show("Subtitle Delay · \(formatted)", symbol: "captions.bubble.fill")
        }
    }

    var hasActiveSubtitleText: Bool {
        guard !systemHDRActive else { return false }
        let primaryText = (liveCaptionPlacement == "bottom" ? liveCaptions.text : (snapshot["sub-text"] as? String ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
        let secondaryText = (liveCaptionPlacement == "top" ? liveCaptions.text : (snapshot["secondary-sub-text"] as? String ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
        return !primaryText.isEmpty || !secondaryText.isEmpty
    }

    func copyCurrentSubtitle() {
        guard !systemHDRActive else { showSystemPlaybackLimitation(); return }
        let primaryText = (liveCaptionPlacement == "bottom" ? liveCaptions.text : (snapshot["sub-text"] as? String ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
        let secondaryText = (liveCaptionPlacement == "top" ? liveCaptions.text : (snapshot["secondary-sub-text"] as? String ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = [primaryText, secondaryText].filter { !$0.isEmpty }
        guard !lines.isEmpty else {
            osd.show("No active subtitle to copy", symbol: "doc.on.clipboard")
            return
        }
        let combined = lines.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(combined, forType: .string)
        osd.show("Subtitle Copied", symbol: "doc.on.clipboard.fill")
    }
}


/// Low-frequency macOS Control Center / Now Playing and hardware media key integration.
/// Updates `MPNowPlayingInfoCenter` only on track/state/rate/seek transitions (never on 4 Hz time ticks).
@MainActor final class PlayerNowPlayingController {
    private static var commandsRegistered = false
    private weak var model: PlayerModel?
    private var lastSignature = ""
    private var videoArtworkPath = ""
    private var videoArtworkRevision = 0
    private var videoArtwork: MPMediaItemArtwork?
    private var videoArtworkTask: Task<Void, Never>?

    nonisolated private static func makeArtwork(cgImage: CGImage) -> MPMediaItemArtwork {
        let size = NSSize(width: max(1, cgImage.width), height: max(1, cgImage.height))
        return MPMediaItemArtwork(boundsSize: size) { _ in
            NSImage(cgImage: cgImage, size: size)
        }
    }

    private static func targetModel() -> PlayerModel? {
        let registry = PlayerWindowRegistry.shared
        if let active = registry.activeModel, active.loaded || !active.path.isEmpty { return active }
        if let playing = registry.models.first(where: { $0.loaded && !$0.paused }) { return playing }
        return registry.activeModel ?? registry.models.first
    }

    func bind(to model: PlayerModel) {
        self.model = model
        guard !Self.commandsRegistered else { return }
        Self.commandsRegistered = true
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { _ in
            MainActor.assumeIsolated {
                guard let model = Self.targetModel(), model.loaded || !model.path.isEmpty else { return .noActionableNowPlayingItem }
                if model.systemHDRActive { model.systemHDRPlayback.setPaused(false) }
                else if model.paused { model.togglePause() }
                return .success
            }
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { _ in
            MainActor.assumeIsolated {
                guard let model = Self.targetModel(), model.loaded || !model.path.isEmpty else { return .noActionableNowPlayingItem }
                if model.systemHDRActive { model.systemHDRPlayback.setPaused(true) }
                else if !model.paused { model.togglePause() }
                return .success
            }
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { _ in
            MainActor.assumeIsolated {
                guard let model = Self.targetModel(), model.loaded || !model.path.isEmpty else { return .noActionableNowPlayingItem }
                model.togglePause()
                return .success
            }
        }

        center.nextTrackCommand.addTarget { _ in
            MainActor.assumeIsolated {
                guard let model = Self.targetModel(), model.canNext else { return .commandFailed }
                model.nextFile()
                return .success
            }
        }

        center.previousTrackCommand.addTarget { _ in
            MainActor.assumeIsolated {
                guard let model = Self.targetModel(), model.canPrevious || model.loaded else { return .commandFailed }
                model.previousOrRestart()
                return .success
            }
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: model.seekSeconds)]
        center.skipForwardCommand.addTarget { _ in
            MainActor.assumeIsolated {
                guard let model = Self.targetModel(), model.loaded else { return .noActionableNowPlayingItem }
                model.skip(1)
                return .success
            }
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: model.seekSeconds)]
        center.skipBackwardCommand.addTarget { _ in
            MainActor.assumeIsolated {
                guard let model = Self.targetModel(), model.loaded else { return .noActionableNowPlayingItem }
                model.skip(-1)
                return .success
            }
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let targetTime = posEvent.positionTime
            return MainActor.assumeIsolated {
                guard let model = Self.targetModel(), model.loaded else { return .noActionableNowPlayingItem }
                model.seek(targetTime)
                return .success
            }
        }
    }

    private func ensureVideoArtwork(for model: PlayerModel) {
        guard model.loaded, !model.audioOnly, model.hasMotionVideo, model.path.hasPrefix("/") else {
            if !videoArtworkPath.isEmpty {
                videoArtworkTask?.cancel()
                videoArtworkTask = nil
                videoArtworkPath = ""
                videoArtwork = nil
            }
            return
        }
        let targetPath = model.path
        guard videoArtworkPath != targetPath else { return }
        videoArtworkTask?.cancel()
        videoArtworkPath = targetPath
        videoArtwork = nil
        let sampleTime = model.duration > 4 ? min(12.0, max(1.0, model.duration * 0.08)) : 0.5
        let previews = model.timelinePreviews
        videoArtworkTask = Task { @MainActor [weak self, weak model] in
            guard let thumb = await previews.thumbnail(for: targetPath, at: sampleTime, allowSDRFallback: true, interactive: false),
                  !Task.isCancelled,
                  let self, let model, self.videoArtworkPath == targetPath else { return }
            self.videoArtwork = Self.makeArtwork(cgImage: thumb.image)
            self.videoArtworkRevision &+= 1
            self.sync(from: model)
        }
    }

    func sync(from model: PlayerModel, forcePosition: Double? = nil) {
        guard Self.targetModel() === model else { return }
        let infoCenter = MPNowPlayingInfoCenter.default()
        guard model.loaded, !model.path.isEmpty else {
            if !lastSignature.isEmpty {
                clear()
            }
            return
        }
        let effectivePaused = model.systemHDRActive ? model.systemHDRPlayback.isPaused : model.paused
        let effectiveRate = model.systemHDRActive ? model.systemHDRPlayback.playbackRate : (model.paused ? 0 : model.speed)
        let effectivePosition = model.systemHDRActive ? model.systemHDRPlayback.currentPosition : (forcePosition ?? model.position)
        ensureVideoArtwork(for: model)
        let durBucket = Int(model.duration.rounded())
        let sig = "\(model.path)|\(model.title)|\(model.audioOnly)|\(model.audioArtist)|\(model.audioAlbum)|\(model.audioArtwork.revision)|\(videoArtworkRevision)|\(effectivePaused)|\(effectiveRate)|\(model.systemHDRActive ? Int(effectivePosition) : 0)|\(durBucket)|\(model.canNext)|\(model.canPrevious)|\(Int(model.seekSeconds))"
        guard forcePosition != nil || sig != lastSignature else { return }
        lastSignature = sig

        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.nextTrackCommand.isEnabled = model.canNext
        commandCenter.previousTrackCommand.isEnabled = model.canPrevious || model.loaded
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: model.seekSeconds)]
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: model.seekSeconds)]

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: model.title,
            MPNowPlayingInfoPropertyMediaType: (model.audioOnly ? MPNowPlayingInfoMediaType.audio : .video).rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, effectivePosition),
            MPNowPlayingInfoPropertyPlaybackRate: effectiveRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if model.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = model.duration
        }
        if model.audioOnly {
            if !model.audioArtist.isEmpty { info[MPMediaItemPropertyArtist] = model.audioArtist }
            if !model.audioAlbum.isEmpty { info[MPMediaItemPropertyAlbumTitle] = model.audioAlbum }
            if let image = model.audioArtwork.image,
               let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                info[MPMediaItemPropertyArtwork] = Self.makeArtwork(cgImage: cgImage)
            }
        } else if let artwork = videoArtwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        infoCenter.nowPlayingInfo = info
        infoCenter.playbackState = effectivePaused ? .paused : .playing
    }

    func clear() {
        lastSignature = ""
        videoArtworkTask?.cancel()
        videoArtworkTask = nil
        videoArtworkPath = ""
        videoArtwork = nil
        if let other = Self.targetModel(), other !== model, other.loaded, !other.path.isEmpty {
            other.nowPlaying.sync(from: other, forcePosition: other.position)
            return
        }
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.nowPlayingInfo = nil
        infoCenter.playbackState = .stopped
    }
}

// MARK: - Enhanced Pipeline Offline Export & Clip Rendering

enum EnhancedExportCodec: String, CaseIterable, Identifiable {
    case hevcVT = "hevc_videotoolbox"
    case h264VT = "h264_videotoolbox"
    case proresVT = "prores_videotoolbox"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .hevcVT: return "HEVC (H.265 · VideoToolbox)"
        case .h264VT: return "H.264 (AVC · VideoToolbox)"
        case .proresVT: return "Apple ProRes 422 (VideoToolbox)"
        }
    }
    var fileExtension: String {
        self == .proresVT ? "mov" : "mp4"
    }
    var contentType: UTType {
        self == .proresVT ? .quickTimeMovie : .mpeg4Movie
    }
}

enum EnhancedExportQuality: String, CaseIterable, Identifiable {
    case balanced = "balanced"
    case high = "high"
    case master = "master"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .balanced: return "Balanced (~16 Mbps)"
        case .high: return "High (~32 Mbps)"
        case .master: return "Master (~60 Mbps)"
        }
    }
    var bitrateArgument: String {
        switch self {
        case .balanced: return "16000k"
        case .high: return "32000k"
        case .master: return "60000k"
        }
    }
}

enum EnhancedExportRangeMode: String, CaseIterable, Identifiable {
    case clip = "clip"
    case full = "full"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .clip: return "Selected Clip"
        case .full: return "Full Video"
        }
    }
}

private final class ExportLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        if lines.count > 12 { lines.removeFirst() }
        lock.unlock()
    }

    var last: String? {
        lock.lock()
        defer { lock.unlock() }
        return lines.last
    }
}

enum ExportJobStatus: Equatable {
    case pending
    case running
    case completed(String)
    case failed(String)
    case cancelled
}

struct ExportQueueJob: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let sourcePath: String
    let destinationURL: URL
    let rangeMode: EnhancedExportRangeMode
    let startTime: Double
    let endTime: Double
    let expectedDuration: Double
    let codec: EnhancedExportCodec
    let quality: EnhancedExportQuality
    let includeAudio: Bool
    let filters: [String]
    let audioFilters: [String]
    let sourceAudioCodec: String
    let isHDR: Bool
    let deinterlace: String
    var status: ExportJobStatus = .pending
}

struct SavedExportPreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var codecRaw: String
    var qualityRaw: String
    var includeAudio: Bool
}

@MainActor final class EnhancedOfflineExporter: ObservableObject {
    @Published var rangeMode: EnhancedExportRangeMode = .clip
    @Published var startTime: Double = 0
    @Published var endTime: Double = 10
    @Published var codec: EnhancedExportCodec = .hevcVT
    @Published var quality: EnhancedExportQuality = .high
    @Published var includeAudio = true

    @Published var isExporting = false
    @Published var progress: Double = 0
    @Published var statusText = ""
    @Published var speedText = ""
    @Published var elapsedText = ""
    @Published var errorMessage = ""
    @Published var outputURL: URL?
    @Published var queueJobs: [ExportQueueJob] = []
    @Published var activeJobID: UUID?
    @Published var savedPresets: [SavedExportPreset] = EnhancedOfflineExporter.loadPresets()

    private var process: Process?
    private var exportTask: Task<Void, Never>?
    private var startedAt: Date?

    private static let presetsKey = "savedExportPresets"
    private static func loadPresets() -> [SavedExportPreset] {
        guard let data = UserDefaults.standard.data(forKey: presetsKey),
              let decoded = try? JSONDecoder().decode([SavedExportPreset].self, from: data) else {
            return []
        }
        return decoded
    }
    private func persistPresets() {
        if let data = try? JSONEncoder().encode(savedPresets) {
            UserDefaults.standard.set(data, forKey: Self.presetsKey)
        }
    }
    func saveCurrentPreset(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "\(codec.fileExtension.uppercased()) · \(quality.label)" : trimmed
        let preset = SavedExportPreset(name: finalName, codecRaw: codec.rawValue, qualityRaw: quality.rawValue, includeAudio: includeAudio)
        savedPresets.removeAll { $0.name == finalName }
        savedPresets.insert(preset, at: 0)
        persistPresets()
    }
    func applyPreset(_ preset: SavedExportPreset) {
        if let c = EnhancedExportCodec(rawValue: preset.codecRaw) { codec = c }
        if let q = EnhancedExportQuality(rawValue: preset.qualityRaw) { quality = q }
        includeAudio = preset.includeAudio
    }
    func deletePreset(_ id: UUID) {
        savedPresets.removeAll { $0.id == id }
        persistPresets()
    }

    func prepare(from model: PlayerModel, prefillABLoop: Bool) {
        guard !isExporting else { return }
        errorMessage = ""
        outputURL = nil
        progress = 0
        speedText = ""
        elapsedText = ""
        statusText = ""
        let dur = max(0, model.duration)
        if prefillABLoop, let a = model.abLoopStart {
            let b = model.abLoopEnd ?? min(dur > 0 ? dur : a + 15, a + 15)
            rangeMode = .clip
            startTime = max(0, min(a, b))
            endTime = max(startTime + 0.5, max(a, b))
        } else if let a = model.abLoopStart, let b = model.abLoopEnd, b > a + 0.2 {
            rangeMode = .clip
            startTime = a
            endTime = b
        } else if dur > 0 {
            let cur = max(0, min(model.position, dur))
            rangeMode = .clip
            startTime = max(0, cur - 5)
            endTime = min(dur, startTime + 15)
            if endTime <= startTime + 0.5 {
                startTime = 0
                endTime = dur
            }
        } else {
            rangeMode = .full
            startTime = 0
            endTime = 0
        }
    }

    static func locateMPVBinaryAndLibPaths() -> (mpv: String, dyldPath: String)? {
        let fm = FileManager.default
        var candidates: [(String, [String])] = []

        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("mpv").path
            let fw = Bundle.main.privateFrameworksPath ?? ""
            candidates.append((bundled, fw.isEmpty ? [] : [fw]))
        }
        // Walk up from app bundle to locate development build/mpv/mpv
        var cursor = Bundle.main.bundleURL
        for _ in 0..<6 {
            let devMPV = cursor.appendingPathComponent("build/mpv/mpv").path
            if fm.isExecutableFile(atPath: devMPV) {
                let libs = [
                    cursor.appendingPathComponent("build/mpv").path,
                    cursor.appendingPathComponent("build/apple").path,
                    cursor.appendingPathComponent("build/rife").path,
                    Bundle.main.privateFrameworksPath ?? ""
                ].filter { !$0.isEmpty }
                candidates.append((devMPV, libs))
                break
            }
            cursor.deleteLastPathComponent()
        }
        // Explicit workspace dev fallback
        let workspaceRoot = "/Users/august/Project/video enhancer"
        let wsMPV = workspaceRoot + "/build/mpv/mpv"
        if fm.isExecutableFile(atPath: wsMPV) {
            candidates.append((wsMPV, [
                workspaceRoot + "/build/mpv",
                workspaceRoot + "/build/apple",
                workspaceRoot + "/build/rife"
            ]))
        }
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0.0) }) {
            return (found.0, found.1.joined(separator: ":"))
        }
        return nil
    }

    func chooseDestinationAndStart(model: PlayerModel) {
        guard !isExporting, !model.path.isEmpty else { return }
        let srcURL = URL(fileURLWithPath: model.path)
        let baseName = srcURL.deletingPathExtension().lastPathComponent
        let suffix = rangeMode == .clip ? "_enhanced_clip" : "_enhanced"

        let panel = NSSavePanel()
        panel.title = "Export Enhanced Video"
        panel.nameFieldStringValue = "\(baseName)\(suffix).\(codec.fileExtension)"
        panel.allowedContentTypes = [codec.contentType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.begin { [weak self] response in
            guard let self, response == .OK, let dest = panel.url else { return }
            Task { @MainActor in
                self.startExport(model: model, destination: dest)
            }
        }
    }

    func enqueueCurrentClipAndChooseDestination(model: PlayerModel) {
        guard !model.path.isEmpty else { return }
        let srcURL = URL(fileURLWithPath: model.path)
        let baseName = srcURL.deletingPathExtension().lastPathComponent
        let suffix = rangeMode == .clip ? "_clip_\(Int(startTime))s" : "_enhanced"
        let panel = NSSavePanel()
        panel.title = "Add to Export Queue"
        panel.nameFieldStringValue = "\(baseName)\(suffix).\(codec.fileExtension)"
        panel.allowedContentTypes = [codec.contentType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.begin { [weak self] response in
            guard let self, response == .OK, let dest = panel.url else { return }
            Task { @MainActor in
                let rangeClip = (self.rangeMode == .clip && self.endTime > self.startTime + 0.1)
                let clipStart = max(0, self.startTime)
                let clipEnd = max(clipStart + 0.2, self.endTime)
                let job = ExportQueueJob(
                    title: dest.lastPathComponent,
                    sourcePath: model.path,
                    destinationURL: dest,
                    rangeMode: self.rangeMode,
                    startTime: clipStart,
                    endTime: clipEnd,
                    expectedDuration: rangeClip ? (clipEnd - clipStart) : max(0.1, model.duration),
                    codec: self.codec,
                    quality: self.quality,
                    includeAudio: self.includeAudio,
                    filters: model.exportableFilters,
                    audioFilters: model.activeAudioFilters,
                    sourceAudioCodec: model.snapshot["audio-codec-name"] as? String ?? "",
                    isHDR: model.isHDRSource,
                    deinterlace: model.deinterlaceMode
                )
                self.queueJobs.append(job)
                if !self.isExporting {
                    self.startNextQueuedJob(model: model)
                }
            }
        }
    }

    func clearFinishedJobs() {
        queueJobs.removeAll {
            switch $0.status {
            case .pending, .running: return false
            case .completed, .failed, .cancelled: return true
            }
        }
    }

    func startNextQueuedJob(model: PlayerModel) {
        guard !isExporting, let idx = queueJobs.firstIndex(where: { $0.status == .pending }) else { return }
        let job = queueJobs[idx]
        queueJobs[idx].status = .running
        activeJobID = job.id
        runJob(job, model: model)
    }

    func startExport(model: PlayerModel, destination: URL) {
        guard !isExporting else { return }
        let rangeClip = (rangeMode == .clip && endTime > startTime + 0.1)
        let clipStart = max(0, startTime)
        let clipEnd = max(clipStart + 0.2, endTime)
        let job = ExportQueueJob(
            title: destination.lastPathComponent,
            sourcePath: model.path,
            destinationURL: destination,
            rangeMode: rangeMode,
            startTime: clipStart,
            endTime: clipEnd,
            expectedDuration: rangeClip ? (clipEnd - clipStart) : max(0.1, model.duration),
            codec: codec,
            quality: quality,
            includeAudio: includeAudio,
            filters: model.exportableFilters,
            audioFilters: model.activeAudioFilters,
            sourceAudioCodec: model.snapshot["audio-codec-name"] as? String ?? "",
            isHDR: model.isHDRSource,
            deinterlace: model.deinterlaceMode,
            status: .running
        )
        queueJobs.append(job)
        activeJobID = job.id
        runJob(job, model: model)
    }

    private func runJob(_ job: ExportQueueJob, model: PlayerModel) {
        guard let bin = Self.locateMPVBinaryAndLibPaths() else {
            errorMessage = "Bundled mpv offline encoder not found (build/mpv/mpv). Build mpv first."
            if let idx = queueJobs.firstIndex(where: { $0.id == job.id }) {
                queueJobs[idx].status = .failed(errorMessage)
            }
            activeJobID = nil
            return
        }

        let destination = job.destinationURL
        let inputPath = job.sourcePath
        let filters = job.filters
        let audioFilters = job.audioFilters
        let rangeClip = (job.rangeMode == .clip && job.endTime > job.startTime + 0.1)
        let clipStart = job.startTime
        let clipEnd = job.endTime
        let expectedDuration = job.expectedDuration
        let selectedCodec = job.codec
        let selectedQuality = job.quality
        let withAudio = job.includeAudio
        let isHDR = job.isHDR
        let deinterlace = job.deinterlace
        let notifyDone: @MainActor @Sendable (String) -> Void = { [weak model] message in
            model?.osd.show("\(message)", symbol: "checkmark.circle.fill")
        }
        let advanceQueue: @MainActor @Sendable () -> Void = { [weak self, weak model] in
            guard let self, let model else { return }
            self.startNextQueuedJob(model: model)
        }

        isExporting = true
        progress = 0
        errorMessage = ""
        outputURL = nil
        startedAt = Date()
        statusText = "Initializing enhancement render pipeline…"
        speedText = ""
        elapsedText = "00:00"

        var args: [String] = [
            "--no-config",
            "--no-terminal=no",
            "--msg-level=statusline=status,cplayer=warn",
            "--hwdec=auto",
            "--o=\(destination.path)",
            "--ovc=\(selectedCodec.rawValue)"
        ]
        if selectedCodec == .hevcVT {
            var opts = "b=\(selectedQuality.bitrateArgument),realtime=0,allow_sw=1"
            if isHDR { opts += ",profile=main10" }
            args.append("--ovcopts=\(opts)")
        } else if selectedCodec == .h264VT {
            args.append("--ovcopts=b=\(selectedQuality.bitrateArgument),realtime=0,allow_sw=1")
        }
        if withAudio {
            let srcAudio = job.sourceAudioCodec.lowercased()
            let mp4SafeCopy: Set<String> = ["aac", "ac3", "eac3", "alac", "mp3", "mp2"]
            let movSafeCopy: Set<String> = mp4SafeCopy.union(["flac", "lpcm"])
            let canCopyAudio = audioFilters.isEmpty && (
                (selectedCodec == .proresVT && (movSafeCopy.contains(srcAudio) || srcAudio.hasPrefix("pcm_"))) ||
                (selectedCodec != .proresVT && mp4SafeCopy.contains(srcAudio))
            )
            if canCopyAudio {
                args.append("--oac=copy")
            } else {
                args.append("--oac=aac")
                args.append("--oacopts=b=192k")
                if !audioFilters.isEmpty {
                    args.append("--af=\(audioFilters.joined(separator: ","))")
                }
            }
        } else {
            args.append("--no-audio")
        }
        if deinterlace != "no" {
            args.append("--deinterlace=\(deinterlace)")
        }
        if !filters.isEmpty {
            args.append("--vf=\(filters.joined(separator: ","))")
        }
        if rangeClip {
            args.append(String(format: "--start=%.3f", clipStart))
            args.append(String(format: "--end=%.3f", clipEnd))
        }
        args.append(inputPath)

        let mpvPath = bin.mpv
        let dyldPath = bin.dyldPath
        let finalArgs = args

        exportTask = Task.detached(priority: .userInitiated) { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: mpvPath)
            proc.arguments = finalArgs
            var env = ProcessInfo.processInfo.environment
            if !dyldPath.isEmpty {
                env["DYLD_LIBRARY_PATH"] = dyldPath
                env["DYLD_FALLBACK_LIBRARY_PATH"] = dyldPath
            }
            proc.environment = env

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe

            await MainActor.run {
                self?.process = proc
                self?.statusText = "Rendering and encoding…"
            }

            let handle = pipe.fileHandleForReading
            let tailLogs = ExportLogBuffer()
            let timeRegex = try? NSRegularExpression(pattern: #"(\d{2}):(\d{2}):(\d{2})"#)

            handle.readabilityHandler = { [weak self] fh in
                let data = fh.availableData
                guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                let lines = chunk.components(separatedBy: CharacterSet(charactersIn: "\r\n")).filter { !$0.isEmpty }
                var latestTime: Double?
                for line in lines {
                    if !line.contains("V:") && !line.contains("AV:") {
                        tailLogs.append(line)
                    } else if let regex = timeRegex,
                              let m = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                              let r1 = Range(m.range(at: 1), in: line),
                              let r2 = Range(m.range(at: 2), in: line),
                              let r3 = Range(m.range(at: 3), in: line),
                              let hh = Double(line[r1]), let mm = Double(line[r2]), let ss = Double(line[r3]) {
                        latestTime = hh * 3600 + mm * 60 + ss
                    }
                }
                if let t = latestTime {
                    let rel = rangeClip ? max(0, t - clipStart) : max(0, t)
                    let pct = min(0.99, max(0, rel / max(0.1, expectedDuration)))
                    Task { @MainActor [weak self] in
                        guard let self, self.isExporting else { return }
                        self.progress = pct
                        if let start = self.startedAt {
                            let elapsed = max(0.1, Date().timeIntervalSince(start))
                            self.elapsedText = FrameActions.timestamp(elapsed)
                            let speed = rel / elapsed
                            if speed > 0.01 {
                                self.speedText = String(format: "%.2f× realtime", speed)
                            }
                        }
                        self.statusText = String(format: "Rendering %.0f%% · %@", pct * 100, FrameActions.timestamp(rel))
                    }
                }
            }

            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                handle.readabilityHandler = nil
                await MainActor.run {
                    self?.isExporting = false
                    self?.process = nil
                    self?.errorMessage = "Failed to launch offline encoder: \(error.localizedDescription)"
                    self?.statusText = ""
                }
                return
            }

            handle.readabilityHandler = nil
            let exitCode = proc.terminationStatus
            let wasCancelled = proc.terminationReason == .uncaughtSignal

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.process = nil
                self.isExporting = false
                let idx = self.queueJobs.firstIndex(where: { $0.id == job.id })
                self.activeJobID = nil
                if wasCancelled {
                    try? FileManager.default.removeItem(at: destination)
                    self.statusText = "Export cancelled"
                    self.progress = 0
                    if let idx { self.queueJobs[idx].status = .cancelled }
                } else if exitCode == 0 && FileManager.default.fileExists(atPath: destination.path) {
                    self.progress = 1.0
                    self.outputURL = destination
                    let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
                    self.statusText = "Export complete · \(sizeStr)"
                    if let idx { self.queueJobs[idx].status = .completed(sizeStr) }
                    notifyDone("Enhanced export complete · \(sizeStr)")
                    advanceQueue()
                } else {
                    try? FileManager.default.removeItem(at: destination)
                    let detail = tailLogs.last ?? "exit code \(exitCode)"
                    self.errorMessage = "Export failed (\(detail))"
                    self.statusText = ""
                    if let idx { self.queueJobs[idx].status = .failed(detail) }
                    advanceQueue()
                }
            }
        }
    }

    func cancel() {
        process?.terminate()
        exportTask?.cancel()
        exportTask = nil
    }
}

// MARK: - Live A-B / Split Comparison & Export Helpers

extension PlayerModel {
    private var canExportAnimeRestorationViaANE: Bool {
        let rawW = Int((number("video-params/w") ?? 0).rounded())
        let rawH = Int((number("video-params/h") ?? 0).rounded())
        return !isDolbyVisionProfile8 && rawW >= 64 && rawW <= 1920 && rawH >= 64 && rawH <= 1080 && (sdr || hdrSRColorSupported)
    }

    var exportableFilters: [String] {
        // Reuse the active enhancement filter chain, forcing split=0 and fallback=no so offline encoding never silently degrades.
        var result = activeAppliedFilters.map { filter -> String in
            var out = filter
            let isIIVE = out.contains("iive-fsrcnnx") || out.contains("iive-apple") || out.contains("iive-rife")
            if isIIVE {
                out = out.replacingOccurrences(of: #"split=[0-9.]+"#, with: "split=0.0", options: .regularExpression)
                if out.contains("iive-rife") && lastAppliedRifeDRBA > 0.001 && !out.contains("drba=") {
                    out += String(format: ":drba=%.2f", lastAppliedRifeDRBA)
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
        let normSR = PlayerEnhancementPlanner.normalizedSRMode(sr)
        if master && !activeAppliedShaders.isEmpty && !hasNativeSR {
            let dv8Arg = isDolbyVisionProfile8 ? ":dv8=yes" : ""
            switch normSR {
            case "anime_restoration", "anime_lineart":
                if canExportAnimeRestorationViaANE {
                    result.append("@iive-sr:iive-apple=mode=animesr:split=0.0:fallback=no")
                } else if sdr || appleFIHDRSupported || isDolbyVisionProfile8 {
                    result.append("@iive-sr:iive-fsrcnnx=tier=quality:split=0.0\(dv8Arg):fallback=no")
                } else {
                    result.append("@iive-sr:iive-apple=mode=metalfx:scale=2.0:split=0.0:fallback=no")
                }
            case "anime_fidelity", "fsrcnnx16":
                if sdr || appleFIHDRSupported || isDolbyVisionProfile8 {
                    result.append("@iive-sr:iive-fsrcnnx=tier=quality:split=0.0\(dv8Arg):fallback=no")
                } else {
                    result.append("@iive-sr:iive-apple=mode=metalfx:scale=2.0:split=0.0:fallback=no")
                }
            case "fsrcnnx8":
                if sdr || appleFIHDRSupported || isDolbyVisionProfile8 {
                    result.append("@iive-sr:iive-fsrcnnx=tier=fast:split=0.0\(dv8Arg):fallback=no")
                } else {
                    result.append("@iive-sr:iive-apple=mode=metalfx:scale=2.0:split=0.0:fallback=no")
                }
            default:
                break
            }
            if sdr && activeAppliedShaders.contains(where: { $0.contains("IIVE_Anime_Color_Restore") }) {
                result.append("@iive-color:lavfi=[eq=saturation=1.06:contrast=1.02]")
            }
        }
        return result
    }

    var activeExportPipelineSummary: String {
        var parts: [String] = []
        if master {
            if fi != "off" {
                if fi == "rife" {
                    let drbaTag = lastAppliedRifeDRBA > 0.001 ? " DRBA" : ""
                    let fpsLabel = targetFPS == 0 ? "2×" : (targetFPS == 4 ? "4×" : "\(targetFPS)fps")
                    parts.append("RIFE\(drbaTag) \(fpsLabel)")
                } else if fi == "apple" {
                    parts.append("Apple Optical Flow \(appleFIFactor)×")
                }
            }
            let normSR = PlayerEnhancementPlanner.normalizedSRMode(sr)
            if normSR != "off" {
                let hasColorRestore = sdr && activeAppliedShaders.contains(where: { $0.contains("IIVE_Anime_Color_Restore") })
                let animeRestoreBackend = canExportAnimeRestorationViaANE ? "Anime Neural 2× ANE" : "FSRCNNX 16 Metal 2×"
                switch normSR {
                case "fsrcnnx_metal8": parts.append("FSRCNNX 8 Metal 2×")
                case "fsrcnnx_metal16": parts.append("FSRCNNX 16 Metal 2×")
                case "apple": parts.append("Apple SR")
                case "metalfx": parts.append("MetalFX Spatial")
                case "anime_neural": parts.append("Anime Neural 2× ANE")
                case "anime_fidelity": parts.append("Anime Fidelity → FSRCNNX 16 Metal 2×" + (hasColorRestore ? " + Color" : ""))
                case "anime_restoration": parts.append("Anime Restore → \(animeRestoreBackend)" + (hasColorRestore ? " + Color" : ""))
                case "anime_lineart": parts.append("Anime LineArt → \(animeRestoreBackend)" + (hasColorRestore ? " + Color" : ""))
                case "fsrcnnx16": parts.append("FSRCNNX 16 → Metal 2×")
                case "fsrcnnx8": parts.append("FSRCNNX 8 → Metal 2×")
                default: parts.append(normSR.uppercased())
                }
            }
            if let audioSummary = activeAudioSummary {
                parts.append("Audio: \(audioSummary)")
            }
        }
        return parts.isEmpty ? "Original Passthrough (AI Enhancement Off)" : parts.joined(separator: " + ")
    }

    var activeAudioFilters: [String] {
        guard master, audioEnhanceEnabled, !systemHDRActive, audioID != "no" else { return [] }
        var graph: [String] = []
        if audioDenoise {
            graph.append("afftdn=nf=-25")
        }
        if audioVoiceClarity > 0.02 {
            let gain = String(format: "%.2f", audioVoiceClarity * 5.0)
            graph.append("highpass=f=85")
            graph.append("equalizer=f=2400:t=q:w=1.2:g=\(gain)")
        }
        if abs(audioBassBoost) >= 0.2 {
            let gain = String(format: "%.2f", audioBassBoost)
            graph.append("equalizer=f=90:t=q:w=0.9:g=\(gain)")
        }
        if abs(audioTrebleBoost) >= 0.2 {
            let gain = String(format: "%.2f", audioTrebleBoost)
            graph.append("equalizer=f=10000:t=q:w=0.8:g=\(gain)")
        }
        if audioNightMode {
            graph.append("acompressor=threshold=-20dB:ratio=4:attack=15:release=200:makeup=3")
        }
        if audioLoudnessNorm {
            graph.append("dynaudnorm=f=150:g=15:p=0.92:m=10")
        }
        let channels = Int(number("audio-params/channel-count") ?? 2)
        // Skip stereo-only software spatial widening when macOS native Spatial Audio is active for stereo too.
        if audioSpatialWidth > 0.02 && channels <= 2 && nativeSpatialAudioMode != "all" {
            if resolvedSpatialTarget == "headphone" {
                graph.append("crossfeed=strength=0.45:range=0.5:slope=0.5:level_in=0.9:level_out=1.0")
                let delay = String(format: "%.1f", 10.0 + audioSpatialWidth * 6.0)
                let fb = String(format: "%.2f", 0.12 + audioSpatialWidth * 0.12)
                let cf = String(format: "%.2f", 0.15 + audioSpatialWidth * 0.12)
                graph.append("stereowiden=delay=\(delay):feedback=\(fb):crossfeed=\(cf):drymix=0.86")
            } else {
                let delay = String(format: "%.1f", 12.0 + audioSpatialWidth * 14.0)
                let fb = String(format: "%.2f", 0.15 + audioSpatialWidth * 0.22)
                let cf = String(format: "%.2f", 0.18 + audioSpatialWidth * 0.24)
                graph.append("stereowiden=delay=\(delay):feedback=\(fb):crossfeed=\(cf):drymix=0.82")
            }
        }
        guard !graph.isEmpty else { return [] }
        return ["@iive-audio:lavfi=[" + graph.joined(separator: ",") + "]"]
    }

    var resolvedSpatialTarget: String {
        if audioSpatialMode == "headphone" || audioSpatialMode == "speaker" {
            return audioSpatialMode
        }
        let activeDevice = (snapshot["audio-device"] as? String ?? "").lowercased()
        let list = snapshot["audio-device-list"] as? [[String: Any]] ?? []
        let activeDesc = list.first(where: { ($0["name"] as? String ?? "").lowercased() == activeDevice })?["description"] as? String ?? ""
        let combined = (activeDevice + " " + activeDesc).lowercased()
        let headphoneTokens = ["airpods", "headphone", "earphone", "headset", "beats", "buds", "bose", "sony wh", "sony wf", "耳机", "耳機"]
        return headphoneTokens.contains(where: { combined.contains($0) }) ? "headphone" : "speaker"
    }

    var activeAudioSummary: String? {
        guard master, audioEnhanceEnabled, !systemHDRActive, audioID != "no" else { return nil }
        let spatialSuffix = audioSpatialWidth > 0.02 ? (resolvedSpatialTarget == "headphone" ? " · Headphone Spatial" : " · Speaker Stage") : ""
        switch audioPreset {
        case "cinema": return "Cinema\(spatialSuffix)"
        case "dialogue": return "Dialogue\(spatialSuffix)"
        case "night": return "Night DRC\(spatialSuffix)"
        case "music": return "Music\(spatialSuffix)"
        default:
            var tags: [String] = []
            if audioVoiceClarity > 0.02 { tags.append("Voice Clarity") }
            if audioLoudnessNorm { tags.append("Loudness") }
            if audioNightMode { tags.append("Night DRC") }
            if audioDenoise { tags.append("FFT Denoise") }
            if audioSpatialWidth > 0.02 { tags.append(resolvedSpatialTarget == "headphone" ? "Headphone Spatial" : "Speaker Stage") }
            if abs(audioBassBoost) >= 0.2 || abs(audioTrebleBoost) >= 0.2 { tags.append("EQ") }
            return tags.isEmpty ? nil : tags.joined(separator: " · ")
        }
    }

    var liveSourceFPSLabel: String {
        let srcFPS = number("container-fps") ?? 0
        return srcFPS > 0.5 ? String(format: "%.1f", srcFPS) : "—"
    }

    var liveDropFrameCount: Int {
        Int(number("vo-drop-frame-count") ?? number("drop-frame-count") ?? 0)
    }

    func applyAudioPreset(_ preset: String) {
        audioPreset = preset
        switch preset {
        case "off":
            audioVoiceClarity = 0.0
            audioLoudnessNorm = false
            audioNightMode = false
            audioDenoise = false
            audioSpatialWidth = 0.0
            audioBassBoost = 0.0
            audioTrebleBoost = 0.0
        case "cinema":
            audioEnhanceEnabled = true
            audioVoiceClarity = 0.35
            audioLoudnessNorm = true
            audioNightMode = false
            audioDenoise = false
            audioSpatialWidth = 0.45
            audioBassBoost = 2.0
            audioTrebleBoost = 1.0
        case "dialogue":
            audioEnhanceEnabled = true
            audioVoiceClarity = 0.80
            audioLoudnessNorm = true
            audioNightMode = false
            audioDenoise = true
            audioSpatialWidth = 0.0
            audioBassBoost = -1.5
            audioTrebleBoost = 1.5
        case "night":
            audioEnhanceEnabled = true
            audioVoiceClarity = 0.50
            audioLoudnessNorm = true
            audioNightMode = true
            audioDenoise = false
            audioSpatialWidth = 0.0
            audioBassBoost = -3.0
            audioTrebleBoost = 0.0
        case "music":
            audioEnhanceEnabled = true
            audioVoiceClarity = 0.0
            audioLoudnessNorm = false
            audioNightMode = false
            audioDenoise = false
            audioSpatialWidth = 0.35
            audioBassBoost = 2.5
            audioTrebleBoost = 2.5
        default:
            break
        }
        applyAudioEnhancement()
    }

    func resetAudioEnhancement() {
        applyAudioPreset("off")
        osd.show("Audio Enhancement Reset", symbol: "waveform")
    }

    func applyAudioEnhancement() {
        guard let session else {
            if audioEnhanceStatus != "Off" { audioEnhanceStatus = "Off" }
            return
        }
        let filters = activeAudioFilters
        session.applyAudioFilters(filters)
        let nextStatus: String
        if !master || !audioEnhanceEnabled {
            nextStatus = "Off"
        } else if systemHDRActive {
            nextStatus = "Bypassed · System HDR"
        } else if audioID == "no" {
            nextStatus = "Off · No audio track"
        } else if let summary = activeAudioSummary, !filters.isEmpty {
            nextStatus = "Active · \(summary)"
        } else {
            nextStatus = "Off · Flat"
        }
        if audioEnhanceStatus != nextStatus { audioEnhanceStatus = nextStatus }
    }

    func openExportSheet(prefillABLoop: Bool = false) {
        guard loaded, !path.isEmpty else {
            osd.show("Open a video file first", symbol: "exclamationmark.triangle")
            return
        }
        offlineExport.prepare(from: self, prefillABLoop: prefillABLoop)
        showExportSheet = true
    }

    func toggleABCompare() {
        guard loaded, hasMotionVideo else { return }
        abCompareActive.toggle()
        if !abCompareActive && abLoopAutoAlternate {
            abLoopAutoAlternate = false
        }
        osd.show(abCompareActive ? "A/B Live Compare On" : "A/B Live Compare Off", symbol: "rectangle.2.swap")
    }

    func flipABComparison() {
        guard loaded, hasMotionVideo else { return }
        if !abCompareActive { abCompareActive = true }
        master.toggle()
        osd.show(master ? "B · Enhanced (\(activeExportPipelineSummary))" : "A · Original",
                 symbol: master ? "sparkles" : "eye")
    }

    var liveComparisonFPSLabel: String {
        let vfFPS = number("estimated-vf-fps") ?? number("container-fps") ?? 0
        if vfFPS > 0.5 {
            return String(format: "%.1f fps", vfFPS)
        }
        return "—"
    }

    func setABLoopStart() {
        guard loaded, duration > 0 else { return }
        let t = max(0, min(position, duration))
        abLoopStart = t
        command(["set", "ab-loop-a", String(format: "%.3f", t)])
        if let end = abLoopEnd, end <= t + 0.2 {
            abLoopEnd = nil
            command(["set", "ab-loop-b", "no"])
        }
        if !abCompareActive { abCompareActive = true }
        osd.show("A-B Start A · \(FrameActions.timestamp(t))", symbol: "a.circle.fill")
    }

    func setABLoopEnd() {
        guard loaded, duration > 0 else { return }
        let t = max(0, min(position, duration))
        if let start = abLoopStart, t > start + 0.2 {
            abLoopEnd = t
            command(["set", "ab-loop-b", String(format: "%.3f", t)])
            if !abCompareActive { abCompareActive = true }
            osd.show("A-B Loop · \(FrameActions.timestamp(start)) → \(FrameActions.timestamp(t))", symbol: "repeat.circle.fill")
        } else {
            // If B is set before A or without A, start a 6-second loop ending at current position.
            let start = max(0, t - 6.0)
            abLoopStart = start
            abLoopEnd = t
            command(["set", "ab-loop-a", String(format: "%.3f", start)])
            command(["set", "ab-loop-b", String(format: "%.3f", t)])
            if !abCompareActive { abCompareActive = true }
            osd.show("A-B Loop · \(FrameActions.timestamp(start)) → \(FrameActions.timestamp(t))", symbol: "repeat.circle.fill")
        }
    }

    func clearABLoop() {
        abLoopStart = nil
        abLoopEnd = nil
        abLoopAutoAlternate = false
        abLastObservedPosition = -1
        command(["set", "ab-loop-a", "no"])
        command(["set", "ab-loop-b", "no"])
        osd.show("A-B Loop Cleared", symbol: "repeat.circle")
    }

    func cycleABLoopPoint() {
        if abLoopStart == nil {
            setABLoopStart()
        } else if abLoopEnd == nil {
            setABLoopEnd()
        } else {
            clearABLoop()
        }
    }

    func handleABLoopPositionUpdate(_ newPosition: Double) {
        defer { abLastObservedPosition = newPosition }
        guard abCompareActive, abLoopAutoAlternate, !paused,
              let a = abLoopStart, let b = abLoopEnd, b > a + 0.5,
              abLastObservedPosition >= 0 else { return }
        // Detect mpv A-B loop wrap-around: previous position was near B, current jumped back near A.
        let wasNearEnd = abLastObservedPosition >= b - 0.6
        let nowNearStart = newPosition <= a + 0.6 && newPosition < abLastObservedPosition - 0.4
        if wasNearEnd && nowNearStart {
            master.toggle()
            osd.show(master ? "Auto Alternate · B Enhanced" : "Auto Alternate · A Original",
                     symbol: master ? "sparkles" : "eye")
        }
    }

    func cycleAudioPreset() {
        let order = ["off", "cinema", "dialogue", "night", "music"]
        let idx = order.firstIndex(of: audioPreset) ?? 0
        let next = order[(idx + 1) % order.count]
        applyAudioPreset(next)
        let label: String
        switch next {
        case "cinema": label = "Audio Preset · Cinema"
        case "dialogue": label = "Audio Preset · Dialogue"
        case "night": label = "Audio Preset · Night DRC"
        case "music": label = "Audio Preset · Music"
        default: label = "Audio Enhancement · Off"
        }
        osd.show("\(label)", symbol: "waveform")
    }

    func setCustomShortcut(_ action: CustomShortcutAction, combo: String) {
        var map = customShortcuts
        map[action.rawValue] = combo
        customShortcuts = map
    }

    func resetCustomShortcuts() {
        customShortcuts = CustomShortcutAction.defaultMap
        osd.show("Default Shortcuts Restored", symbol: "keyboard")
    }

    func handleCustomShortcutEvent(_ event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true else { return false }
        if let responder = window?.firstResponder, responder is NSTextView || responder is NSTextField {
            return false
        }
        for action in CustomShortcutAction.allCases {
            let combo = customShortcuts[action.rawValue] ?? action.defaultCombo
            if CustomShortcutAction.matches(combo: combo, event: event) {
                switch action {
                case .toggleABCompare: toggleABCompare()
                case .flipABComparison: flipABComparison()
                case .cycleABLoop: cycleABLoopPoint()
                case .exportEnhanced: openExportSheet()
                case .cycleAudioPreset: cycleAudioPreset()
                }
                return true
            }
        }
        return false
    }
}

enum CustomShortcutAction: String, CaseIterable, Identifiable {
    case toggleABCompare
    case flipABComparison
    case cycleABLoop
    case exportEnhanced
    case cycleAudioPreset

    var id: String { rawValue }
    var title: String {
        switch self {
        case .toggleABCompare: return "Toggle A/B Live Compare HUD"
        case .flipABComparison: return "Flip A/B Comparison (Original ↔ Enhanced)"
        case .cycleABLoop: return "Set / Clear A-B Loop"
        case .exportEnhanced: return "Export Enhanced Video / Clip"
        case .cycleAudioPreset: return "Cycle Audio Enhancement Preset"
        }
    }
    var defaultCombo: String {
        switch self {
        case .toggleABCompare: return "⌥B"
        case .flipABComparison: return "⇧B"
        case .cycleABLoop: return "⌥L"
        case .exportEnhanced: return "⌘⌥E"
        case .cycleAudioPreset: return "⌥A"
        }
    }
    var choices: [String] {
        switch self {
        case .toggleABCompare: return ["⌥B", "⌥C", "⌃B", "Off"]
        case .flipABComparison: return ["⇧B", "B", "⌥V", "Off"]
        case .cycleABLoop: return ["⌥L", "L", "⌃L", "Off"]
        case .exportEnhanced: return ["⌘⌥E", "⇧⌘X", "⌥E", "Off"]
        case .cycleAudioPreset: return ["⌥A", "⇧A", "⌃A", "Off"]
        }
    }
    static var defaultMap: [String: String] {
        Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0.defaultCombo) })
    }
    static func matches(combo: String, event: NSEvent) -> Bool {
        guard combo != "Off" && combo != "关闭", !combo.isEmpty else { return false }
        var expectedMods: NSEvent.ModifierFlags = []
        var keyChar = ""
        for ch in combo {
            switch ch {
            case "⌘": expectedMods.insert(.command)
            case "⌥": expectedMods.insert(.option)
            case "⌃": expectedMods.insert(.control)
            case "⇧": expectedMods.insert(.shift)
            default: keyChar.append(ch)
            }
        }
        guard !keyChar.isEmpty else { return false }
        let actualMods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let actualChar = (event.charactersIgnoringModifiers ?? "").uppercased()
        return actualMods == expectedMods && actualChar == keyChar.uppercased()
    }
}
