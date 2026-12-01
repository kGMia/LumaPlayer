// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import AVKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

struct SystemPlaybackReturn {
    let position: Double
    let paused: Bool
    let speed: Double
    let error: String?
    let tracks: [String: TrackHandoffChoice]
}

struct ExternalSubtitleCue: Sendable, Equatable {
    let start: Double
    let end: Double
    let text: String
}

struct ExternalSubtitleTrack: Sendable {
    let id: Int
    let title: String
    let url: URL
    let cues: [ExternalSubtitleCue]

    func text(at seconds: Double) -> String {
        guard !cues.isEmpty, seconds.isFinite, seconds >= 0 else { return "" }
        var lo = 0
        var hi = cues.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= seconds { lo = mid + 1 } else { hi = mid }
        }
        var active: [String] = []
        var i = lo - 1
        var scanned = 0
        while i >= 0 && scanned < 24 {
            let cue = cues[i]
            if cue.end >= seconds {
                active.append(cue.text)
            } else if seconds - cue.start > 60 {
                break
            }
            i -= 1
            scanned += 1
        }
        guard !active.isEmpty else { return "" }
        return active.reversed().joined(separator: "\n")
    }
}

enum ExternalSubtitleParser {
    static func parse(url: URL) -> [ExternalSubtitleCue]? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty, let raw = decodeText(data) else { return nil }
        let ext = url.pathExtension.lowercased()
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let cues: [ExternalSubtitleCue]
        switch ext {
        case "ass", "ssa":
            cues = parseASS(normalized)
        default:
            cues = parseSRTOrVTT(normalized)
        }
        guard !cues.isEmpty else { return nil }
        return cues.sorted { a, b in
            if a.start != b.start { return a.start < b.start }
            return a.end < b.end
        }
    }

    private static func decodeText(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8.hasPrefix("\u{FEFF}") ? String(utf8.dropFirst()) : utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16.hasPrefix("\u{FEFF}") ? String(utf16.dropFirst()) : utf16
        }
        let cfEncodings: [CFStringEncodings] = [.GB_18030_2000, .big5, .shiftJIS]
        for cfEnc in cfEncodings {
            let nsEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEnc.rawValue))
            if let decoded = String(data: data, encoding: String.Encoding(rawValue: nsEnc)) {
                return decoded
            }
        }
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func parseSRTOrVTT(_ text: String) -> [ExternalSubtitleCue] {
        var cues: [ExternalSubtitleCue] = []
        let blocks = text.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
            guard let arrowIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timingLine = lines[arrowIndex]
            let parts = timingLine.components(separatedBy: "-->")
            guard parts.count >= 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1].split(separator: " ").first.map(String.init) ?? parts[1]),
                  end > start else { continue }
            let payload = lines[(arrowIndex + 1)...]
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = cleanMarkup(payload)
            if !cleaned.isEmpty {
                cues.append(ExternalSubtitleCue(start: start, end: end, text: cleaned))
            }
        }
        return cues
    }

    private static func parseASS(_ text: String) -> [ExternalSubtitleCue] {
        var cues: [ExternalSubtitleCue] = []
        var inEvents = false
        var startIndex = 1
        var endIndex = 2
        var textIndex = 9
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = line.lowercased() == "[events]"
                continue
            }
            guard inEvents else { continue }
            if line.lowercased().hasPrefix("format:") {
                let cols = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let s = cols.firstIndex(of: "start") { startIndex = s }
                if let e = cols.firstIndex(of: "end") { endIndex = e }
                if let t = cols.firstIndex(of: "text") { textIndex = t }
            } else if line.lowercased().hasPrefix("dialogue:") {
                let body = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
                let fields = splitASSFields(body, maxFields: textIndex + 1)
                guard fields.count > textIndex,
                      let start = parseTimestamp(fields[startIndex]),
                      let end = parseTimestamp(fields[endIndex]),
                      end > start else { continue }
                let cleaned = cleanASS(fields[textIndex])
                if !cleaned.isEmpty {
                    cues.append(ExternalSubtitleCue(start: start, end: end, text: cleaned))
                }
            }
        }
        return cues
    }

    private static func splitASSFields(_ line: String, maxFields: Int) -> [String] {
        guard maxFields > 1 else { return [line] }
        var result: [String] = []
        result.reserveCapacity(maxFields)
        var start = line.startIndex
        while result.count < maxFields - 1, let comma = line[start...].firstIndex(of: ",") {
            result.append(String(line[start..<comma]).trimmingCharacters(in: .whitespaces))
            start = line.index(after: comma)
        }
        result.append(String(line[start...]))
        return result
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let parts = trimmed.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        if parts.count == 3 {
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
            return h * 3600 + m * 60 + s
        } else {
            guard let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
            return m * 60 + s
        }
    }

    private static func cleanMarkup(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var inTag = false
        for ch in text {
            if ch == "<" { inTag = true; continue }
            if ch == ">" { inTag = false; continue }
            if !inTag { result.append(ch) }
        }
        return cleanASS(result)
    }

    private static func cleanASS(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var inBrace = false
        for ch in text {
            if ch == "{" { inBrace = true; continue }
            if ch == "}" { inBrace = false; continue }
            if !inBrace { result.append(ch) }
        }
        return result
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Inline native playback. mpv retains the queue while its transport is paused.
@MainActor final class SystemHDRPlayback: NSObject, ObservableObject {
    @Published private(set) var status = String(localized: "Preparing system playback…")
    @Published private(set) var primaryExternalText = ""
    @Published private(set) var secondaryExternalText = ""
    private var externalSubtitles: [ExternalSubtitleTrack] = []
    private var selectedPrimaryExternalID: Int?
    private var selectedSecondaryExternalID: Int?
    private(set) var player: AVPlayer?
    var onEnd: (() -> Void)?
    var onTimeUpdate: ((Double) -> Void)?
    var onStateChange: (() -> Void)?
    private var seeks = SystemHDRSeekState()
    private var ended: Bool { seeks.ended }
    private var seekTarget: Double? { seeks.target }
    private var wantsPaused = true
    private var startingHandoff = false
    private var openedAt = Date()
    private var openedUptime = 0.0
    private var readyMilliseconds: Double?
    private var seekMeasurements: [[String: Any]] = []
    private var overwrittenSeekMeasurements = 0
    var diagnostics: [String: Any] {
        ["backend": "avkit", "opened_monotonic_s": openedUptime, "ready_after_open_ms": readyMilliseconds.map { $0 as Any } ?? NSNull(),
         "seek_completions": seekMeasurements, "seek_history_overwritten": overwrittenSeekMeasurements,
         "first_presented_ms": NSNull(), "first_enhanced_ms": NSNull()]
    }
    private var monitor: Task<Void, Never>?
    private var startupTimeout: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private var endObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    weak var hostWindow: NSWindow?
    private var audioGroup: AVMediaSelectionGroup?
    private var subtitleGroup: AVMediaSelectionGroup?
    private var selectionReady = false
    private var memoryStamp: PlaybackFileStamp?
    private var rememberSelections = false
    private var captureGenerator: AVAssetImageGenerator?
    private var captureToken: UUID?
    private var completion: ((SystemPlaybackReturn, Bool) -> Void)?
    private var scopedURL: URL?
    private var scoped = false
    private var running = false
    private var started = false
    private var initialPosition = 0.0
    private var lastSpeed = 1.0
    private var failure: String?

    func open(url: URL, position: Double, paused: Bool, speed: Double, volume: Double,
              muted: Bool, audioLanguages: String, subtitleLanguages: String, automaticSubtitles: Bool, rememberSelections: Bool, initialTracks: [String: TrackHandoffChoice], completion: @escaping (SystemPlaybackReturn, Bool) -> Void) {
        if running { return }
        running = true; started = false; failure = nil; seeks.reset(); openedAt = Date()
        openedUptime = ProcessInfo.processInfo.systemUptime; readyMilliseconds = nil
        seekMeasurements.removeAll(keepingCapacity: true); overwrittenSeekMeasurements = 0
        wantsPaused = paused
        initialPosition = position.isFinite ? max(0, position) : 0
        lastSpeed = speed.isFinite ? min(8, max(0.1, speed)) : 1
        self.completion = completion
        scopedURL = url; scoped = url.startAccessingSecurityScopedResource()
        let player = AVPlayer(url: url)
        self.player = player
        self.rememberSelections = rememberSelections
        memoryStamp = nil
        for (characteristic, languages) in [(AVMediaCharacteristic.audible, audioLanguages), (.legible, subtitleLanguages)] {
            let preferred = languages.split(separator: ",").map(String.init)
            if !preferred.isEmpty {
                player.setMediaSelectionCriteria(AVPlayerMediaSelectionCriteria(
                    preferredLanguages: preferred, preferredMediaCharacteristics: nil), forMediaCharacteristic: characteristic)
            }
        }
        selectionReady = false; audioGroup = nil; subtitleGroup = nil
        selectionTask = Task { [weak self, weak player] in
            guard let player, let item = player.currentItem else { return }
            do {
                let stamp = await Task.detached(priority: .utility) { PlaybackFileStamp.read(url.path) }.value
                let audio = try await item.asset.loadMediaSelectionGroup(for: .audible)
                let subtitles = try await item.asset.loadMediaSelectionGroup(for: .legible)
                guard let self, !Task.isCancelled, self.player === player else { return }
                self.memoryStamp = stamp
                self.audioGroup = audio; self.subtitleGroup = subtitles
                self.selectionReady = true
                if let audio { item.selectMediaOptionAutomatically(in: audio) }
                if let subtitles {
                    if automaticSubtitles { item.selectMediaOptionAutomatically(in: subtitles) }
                    else if subtitles.allowsEmptySelection { item.select(nil, in: subtitles) }
                }
                // Carry an unambiguous current selection across before applying
                // explicitly remembered native choices.
                for (type, group) in [("aid", audio), ("sid", subtitles)] {
                    guard let choice = initialTracks[type], let group else { continue }
                    let candidates = group.options.enumerated().map { (String($0.offset), Self.choice($0.element)) }
                    if let id = TrackHandoffChoice.match(choice, among: candidates) {
                        if id == "no" { if group.allowsEmptySelection { item.select(nil, in: group) } }
                        else if let index = Int(id) { item.select(group.options[index], in: group) }
                    }
                }
                if rememberSelections, let stamp {
                    let saved = SystemTrackMemory.selections(for: url.path, stamp: stamp)
                    for (type, group) in [("aid", audio), ("sid", subtitles)] {
                        guard let data = saved[type], let group else { continue }
                        if data.isEmpty {
                            if group.allowsEmptySelection { item.select(nil, in: group) }
                        } else if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                                  let option = group.mediaSelectionOption(withPropertyList: plist) {
                            item.select(option, in: group)
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.selectionReady = true
            }
        }
        player.volume = Float(min(1, max(0, volume / 100)))
        player.isMuted = muted
        startingHandoff = false
        if let item = player.currentItem {
            endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self, weak player] _ in
                MainActor.assumeIsolated {
                    guard let self, let player, self.player === player, self.running, self.started, self.seeks.acceptEnd() else { return }
                    self.wantsPaused = true
                    self.onStateChange?()
                    self.onEnd?()
                }
            }
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self, weak player] observedItem, _ in
                Task { @MainActor [weak self, weak player] in
                    guard let self, let player, self.running, self.player === player else { return }
                    self.handleItemStatusChange(player: player, item: observedItem)
                }
            }
        }
        // 15 Hz smooth playhead updates on main queue (avoids 250 ms mpv poll stutter).
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1.0 / 15.0, preferredTimescale: 600), queue: .main) { [weak self, weak player] time in
            MainActor.assumeIsolated {
                guard let self, let player, self.player === player, self.running, self.started, self.seekTarget == nil else { return }
                let seconds = time.seconds
                if seconds.isFinite && seconds >= 0 {
                    self.updateExternalSubtitles(at: seconds)
                    self.onTimeUpdate?(seconds)
                }
            }
        }
        status = String(localized: "Preparing system playback…")
        startupTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard let self, self.running, !self.started else { return }
            self.failure = String(localized: "System playback timed out; restored mpv.")
            self.close()
        }
        monitor = Task { [weak self, weak player] in
            guard let player else { return }
            while !Task.isCancelled {
                guard let self, self.running else { return }
                if let item = player.currentItem {
                    if item.status == .failed {
                        self.failure = item.error?.localizedDescription ?? String(localized: "System playback failed.")
                        self.status = self.failure!
                        self.close(); return
                    } else if item.status == .readyToPlay && !self.started {
                        self.handleItemStatusChange(player: player, item: item)
                    }
                    if self.started && self.failure == nil {
                        let nextStatus = self.resolvedDisplayStatus()
                        if self.status != nextStatus { self.status = nextStatus }
                        if player.rate > 0 { self.lastSpeed = Double(player.rate) }
                    }
                }
                if !self.started && Date().timeIntervalSince(self.openedAt) > 20 {
                    self.failure = String(localized: "System playback timed out; restored mpv.")
                    self.close(); return
                }
                if self.started, !self.ended, !self.wantsPaused, self.seekTarget == nil,
                   let item = player.currentItem, item.duration.seconds.isFinite,
                   item.duration.seconds > 0, player.rate == 0,
                   player.currentTime().seconds >= item.duration.seconds - 0.05 {
                    guard self.seeks.acceptEnd() else { continue }
                    self.wantsPaused = true
                    self.onStateChange?()
                    self.onEnd?()
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    private func resolvedDisplayStatus() -> String {
        guard let screen = hostWindow?.screen ?? NSScreen.main else {
            return AVPlayer.eligibleForHDRPlayback
                ? String(localized: "System AVKit · HDR eligible")
                : String(localized: "System AVKit · Display-dependent output")
        }
        let currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue
        let potentialEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
        if currentEDR > 1.05 {
            return String(format: String(localized: "System AVKit · Display EDR headroom %.1f×"), Double(currentEDR))
        }
        if potentialEDR > 1.05 || AVPlayer.eligibleForHDRPlayback {
            return String(localized: "System AVKit · HDR eligible (EDR display)")
        }
        return String(localized: "System AVKit · SDR display")
    }
    var isPaused: Bool { wantsPaused }
    var requestedRate: Double { lastSpeed }
    var isSeeking: Bool { seekTarget != nil }
    var isPreparing: Bool { !started }
    var currentPosition: Double {
        let value = player?.currentTime().seconds ?? .nan
        return seekTarget ?? (started && value.isFinite ? value : initialPosition)
    }
    private func handleItemStatusChange(player: AVPlayer, item: AVPlayerItem) {
        if item.status == .failed {
            failure = item.error?.localizedDescription ?? String(localized: "System playback failed.")
            status = failure!
            close()
            return
        }
        guard item.status == .readyToPlay, !started, !startingHandoff else { return }
        startingHandoff = true
        let duration = item.duration.seconds
        let target = duration.isFinite && duration > 0 ? min(initialPosition, max(0, duration - 0.001)) : initialPosition
        Task { @MainActor [weak self, weak player] in
            guard let self, let player, self.running, self.player === player else { return }
            let finished = await player.seek(to: CMTime(seconds: target, preferredTimescale: 60_000),
                                             toleranceBefore: .zero, toleranceAfter: .zero)
            guard self.running, self.player === player else { return }
            guard finished else {
                self.failure = String(localized: "System playback could not restore the playback position.")
                self.close()
                return
            }
            self.readyMilliseconds = (ProcessInfo.processInfo.systemUptime - self.openedUptime) * 1000
            self.started = true
            self.startingHandoff = false
            self.startupTimeout?.cancel(); self.startupTimeout = nil
            if !self.wantsPaused { player.playImmediately(atRate: Float(self.lastSpeed)) }
            let nextStatus = self.resolvedDisplayStatus()
            if self.status != nextStatus { self.status = nextStatus }
            self.updateExternalSubtitles(at: target)
            self.onTimeUpdate?(target)
            self.onStateChange?()
        }
    }
    var playbackRate: Double { isPaused ? 0 : Double(player?.rate ?? 0) }
    func setPaused(_ paused: Bool) {
        wantsPaused = paused
        guard started, let player else { onStateChange?(); return }
        if paused { player.pause() } else { player.playImmediately(atRate: Float(lastSpeed)) }
        onStateChange?()
    }
    func togglePause() { setPaused(!wantsPaused) }
    func setSpeed(_ value: Double) {
        guard value.isFinite else { return }
        lastSpeed = min(8, max(0.1, value))
        if started && !wantsPaused { player?.playImmediately(atRate: Float(lastSpeed)) }
        onStateChange?()
    }
    func step(backward: Bool) {
        setPaused(true)
        player?.currentItem?.step(byCount: backward ? -1 : 1)
        if let seconds = player?.currentTime().seconds, seconds.isFinite && seconds >= 0 {
            updateExternalSubtitles(at: seconds)
            onTimeUpdate?(seconds)
        }
    }
    /// Coalesced keyframe-tolerant scrubbing for smooth 4K HDR timeline dragging.
    func previewScrub(to seconds: Double) {
        guard let player, started, seconds.isFinite else { return }
        var target = max(0, seconds)
        if let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
            target = min(target, duration)
        }
        updateExternalSubtitles(at: target)
        if let request = seeks.request(target, precise: false, now: ProcessInfo.processInfo.systemUptime) {
            issueSeek(request, on: player)
        }
    }
    private func issueSeek(_ request: SystemHDRSeekState.Request, on player: AVPlayer) {
        let tolerance = request.precise ? CMTime.zero : CMTime(seconds: 0.35, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: request.target, preferredTimescale: 60_000),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self, weak player] finished in
            Task { @MainActor in
                guard let self, let player, self.running, self.player === player,
                      self.seeks.accepts(request) else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.seekMeasurements.count == 32 {
                    self.seekMeasurements.removeFirst(); self.overwrittenSeekMeasurements += 1
                }
                self.seekMeasurements.append(["token": request.token, "precise": request.precise,
                    "finished": finished, "elapsed_ms": (now-request.issuedAt)*1000])
                if let next = self.seeks.complete(request, finished: finished, now: now) {
                    self.issueSeek(next, on: player)
                } else {
                    let actual = player.currentTime().seconds
                    if actual.isFinite && actual >= 0 {
                        self.updateExternalSubtitles(at: actual)
                        self.onTimeUpdate?(actual)
                    }
                    self.onStateChange?()
                }
            }
        }
    }
    func seek(_ seconds: Double, relative: Bool) {
        guard let player, started, seconds.isFinite else { return }
        let current = currentPosition
        var target = max(0, relative && current.isFinite ? current + seconds : seconds)
        if let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
            target = min(target, duration)
        }
        if let request = seeks.request(target, precise: true, now: ProcessInfo.processInfo.systemUptime) {
            updateExternalSubtitles(at: target)
            onTimeUpdate?(target)
            issueSeek(request, on: player)
        }
    }

    func loadExternalSubtitle(_ url: URL, secondary: Bool) -> Bool {
        let std = url.standardizedFileURL
        let trackID: Int
        if let existing = externalSubtitles.first(where: { $0.url.standardizedFileURL == std }) {
            trackID = existing.id
        } else {
            guard let cues = ExternalSubtitleParser.parse(url: url), !cues.isEmpty else { return false }
            trackID = -(externalSubtitles.count + 2000)
            let title = url.lastPathComponent
            externalSubtitles.append(ExternalSubtitleTrack(id: trackID, title: title, url: std, cues: cues))
        }
        if secondary {
            if selectedPrimaryExternalID == trackID { selectedPrimaryExternalID = nil }
            selectedSecondaryExternalID = trackID
        } else {
            if selectedSecondaryExternalID == trackID { selectedSecondaryExternalID = nil }
            selectedPrimaryExternalID = trackID
            if let group = subtitleGroup, group.allowsEmptySelection {
                player?.currentItem?.select(nil, in: group)
            }
        }
        updateExternalSubtitles(at: currentPosition)
        onStateChange?()
        return true
    }

    private func updateExternalSubtitles(at seconds: Double) {
        let nextPrimary = selectedPrimaryExternalID
            .flatMap { id in externalSubtitles.first(where: { $0.id == id }) }
            .map { $0.text(at: seconds) } ?? ""
        let nextSecondary = selectedSecondaryExternalID
            .flatMap { id in externalSubtitles.first(where: { $0.id == id }) }
            .map { $0.text(at: seconds) } ?? ""
        if primaryExternalText != nextPrimary { primaryExternalText = nextPrimary }
        if secondaryExternalText != nextSecondary { secondaryExternalText = nextSecondary }
    }

    /// IDs belong only to this AVPlayerItem; never pass them to mpv.
    var selectionTracks: [[String: Any]] {
        guard let item = player?.currentItem else { return [] }
        var result = [("audio", audioGroup), ("sub", subtitleGroup)].flatMap { type, group -> [[String: Any]] in
            guard let group else { return [] }
            let selected = item.currentMediaSelection.selectedMediaOption(in: group)
            let suppressedByExternal = (type == "sub" && selectedPrimaryExternalID != nil)
            return group.options.enumerated().map { index, option in
                ["id": -(index + 1000), "type": type, "title": option.displayName,
                 "selected": !suppressedByExternal && option === selected, "main-selection": 0]
            }
        }
        for track in externalSubtitles {
            let isPrimary = selectedPrimaryExternalID == track.id
            let isSecondary = selectedSecondaryExternalID == track.id
            result.append([
                "id": track.id,
                "type": "sub",
                "title": track.title,
                "selected": isPrimary || isSecondary,
                "main-selection": (isSecondary && !isPrimary) ? 1 : 0,
                "external": true
            ])
        }
        return result
    }

    func selectTrack(_ type: String, id: String) -> String? {
        if type == "secondary-sid" {
            if id == "no" {
                selectedSecondaryExternalID = nil
                updateExternalSubtitles(at: currentPosition)
                onStateChange?()
                return nil
            }
            if let numericID = Int(id), numericID <= -2000,
               externalSubtitles.contains(where: { $0.id == numericID }) {
                if selectedPrimaryExternalID == numericID { selectedPrimaryExternalID = nil }
                selectedSecondaryExternalID = numericID
                updateExternalSubtitles(at: currentPosition)
                onStateChange?()
                return nil
            }
            return String(localized: "Load an external subtitle file (.srt/.ass/.vtt) for second subtitles in system HDR playback.")
        }
        if type == "sid" {
            if let numericID = Int(id), numericID <= -2000,
               externalSubtitles.contains(where: { $0.id == numericID }) {
                if selectedSecondaryExternalID == numericID { selectedSecondaryExternalID = nil }
                selectedPrimaryExternalID = numericID
                if let group = subtitleGroup, group.allowsEmptySelection {
                    player?.currentItem?.select(nil, in: group)
                }
                updateExternalSubtitles(at: currentPosition)
                onStateChange?()
                return nil
            }
            selectedPrimaryExternalID = nil
            updateExternalSubtitles(at: currentPosition)
            if id == "no" {
                if let group = subtitleGroup, group.allowsEmptySelection {
                    player?.currentItem?.select(nil, in: group)
                    remember(nil, type: type)
                }
                onStateChange?()
                return nil
            }
        }
        guard selectionReady, let item = player?.currentItem else {
            return String(localized: "System media tracks are still loading.")
        }
        guard let group = type == "aid" ? audioGroup : subtitleGroup else {
            return id == "no" ? nil : String(localized: "This track is unavailable in system playback.")
        }
        if id == "auto" {
            item.selectMediaOptionAutomatically(in: group)
            onStateChange?()
            return nil
        }
        if id == "no" {
            guard group.allowsEmptySelection else {
                return String(localized: "This media group requires a selected track.")
            }
            item.select(nil, in: group); remember(nil, type: type); onStateChange?(); return nil
        }
        guard let numericID = Int(id), numericID <= -1000,
              group.options.indices.contains(-numericID - 1000) else {
            return String(localized: "This track is unavailable in system playback.")
        }
        let option = group.options[-numericID - 1000]
        item.select(option, in: group)
        remember(option, type: type)
        onStateChange?()
        return nil
    }
    private static func choice(_ option: AVMediaSelectionOption) -> TrackHandoffChoice {
        TrackHandoffChoice(language: option.extendedLanguageTag ?? option.locale?.identifier ?? "", title: option.displayName)
    }
    private var handoffTracks: [String: TrackHandoffChoice] {
        guard selectionReady, let item = player?.currentItem else { return [:] }
        var result: [String: TrackHandoffChoice] = [:]
        for (type, group) in [("aid", audioGroup), ("sid", subtitleGroup)] {
            guard let group else { continue }
            result[type] = item.currentMediaSelection.selectedMediaOption(in: group).map(Self.choice) ?? .off
        }
        return result
    }
    private func remember(_ option: AVMediaSelectionOption?, type: String) {
        guard rememberSelections, let stamp = memoryStamp, let url = scopedURL else { return }
        let data: Data
        if let option {
            guard let encoded = try? PropertyListSerialization.data(fromPropertyList: option.propertyList(), format: .binary, options: 0) else { return }
            data = encoded
        } else { data = Data() }
        SystemTrackMemory.save(data, type: type, path: url.path, stamp: stamp)
    }

    /// Export a source frame at the requested playhead, not the parked mpv FBO.
    /// PNG is explicitly SDR and does not contain AVKit's subtitle composition.
    func capture(to url: URL, preservingHDR: Bool = false, maximumPixelSize: Int? = nil) async throws {
        guard captureGenerator == nil else { throw NSError(domain: "LumaCapture", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "A frame capture is already in progress.")]) }
        guard let item = player?.currentItem, started else { throw CancellationError() }
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.dynamicRangePolicy = preservingHDR ? .matchSource : .forceSDR
        if let maximumPixelSize { generator.maximumSize = CGSize(width: maximumPixelSize, height: maximumPixelSize) }
        let token = UUID()
        captureToken = token; captureGenerator = generator
        let timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.cancelCapture(token)
        }
        defer {
            timeout.cancel()
            if captureToken == token { captureGenerator = nil; captureToken = nil }
        }
        try Task.checkCancellation()
        let position = currentPosition
        let image: CGImage = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: CMTime(seconds: position, preferredTimescale: 60_000))]) { _, image, _, status, error in
                    if status == .succeeded, let image { continuation.resume(returning: image) }
                    else { continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.cancelCapture(token) }
        }
        guard !Task.isCancelled, player?.currentItem === item else { throw CancellationError() }
        let data = try await Task.detached(priority: .utility) {
            func invalidHDR() -> NSError {
                NSError(domain: "LumaCapture", code: 2, userInfo: [NSLocalizedDescriptionKey: String(localized: "HDR preservation could not be verified for this frame. Use Save Image for SDR PNG.")])
            }
            func headroom(_ image: CGImage) -> Float {
                let metadata = image.contentHeadroom
                return metadata.isFinite && metadata > 0 ? metadata : image.calculatedContentHeadroom
            }
            if preservingHDR, headroom(image) <= 1 { throw invalidHDR() }
            let bytes = NSMutableData()
            let type = preservingHDR ? UTType.heic : UTType.png
            guard let destination = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
            let properties: CFDictionary? = preservingHDR ? [
                kCGImageDestinationEncodeRequest: kCGImageDestinationEncodeToISOHDR,
                kCGImageDestinationLossyCompressionQuality: 0.95
            ] as CFDictionary : nil
            CGImageDestinationAddImage(destination, image, properties)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            let data = bytes as Data
            if preservingHDR {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let decoded = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR] as CFDictionary),
                      headroom(decoded) > 1 else { throw invalidHDR() }
            }
            return data
        }.value
        guard !Task.isCancelled, player?.currentItem === item else { throw CancellationError() }
        try await Task.detached(priority: .utility) { try data.write(to: url, options: .atomic) }.value
    }
    private func cancelCapture(_ token: UUID) {
        guard captureToken == token else { return }
        captureGenerator?.cancelAllCGImageGeneration()
    }
    func setVolume(_ value: Double) { player?.volume = Float(min(1, max(0, value / 100))); onStateChange?() }
    func toggleMute() { if let player { player.isMuted.toggle(); onStateChange?() } }
    func close(restoring: Bool = true) { finish(restoring: restoring) }
    private func finish(restoring: Bool) {
        guard running else { return }
        running = false
        let time = player?.currentTime().seconds ?? .nan
        let result = SystemPlaybackReturn(position: seekTarget ?? (started && time.isFinite ? time : initialPosition),
                                          paused: wantsPaused,
                                          speed: lastSpeed, error: failure, tracks: handoffTracks)
        let callback = completion; completion = nil
        statusObservation?.invalidate(); statusObservation = nil
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        hostWindow = nil
        startingHandoff = false
        captureGenerator?.cancelAllCGImageGeneration()
        monitor?.cancel(); monitor = nil
        startupTimeout?.cancel(); startupTimeout = nil
        selectionTask?.cancel(); selectionTask = nil
        audioGroup = nil; subtitleGroup = nil; selectionReady = false
        externalSubtitles.removeAll()
        selectedPrimaryExternalID = nil; selectedSecondaryExternalID = nil
        primaryExternalText = ""; secondaryExternalText = ""
        player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
        onEnd = nil; onTimeUpdate = nil; onStateChange = nil; seeks.reset()
        if scoped, let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
        scoped = false; scopedURL = nil
        callback?(result, restoring)
    }
}

/// Renders external primary & secondary subtitles (.srt/.vtt/.ass) above AVPlayerView during System HDR playback.
struct SystemHDRSubtitleOverlay: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var hdr: SystemHDRPlayback
    var compact = false

    private func subtitleFont(size baseSize: Double) -> Font {
        let clamped = max(18.0, min(96.0, baseSize))
        let scaled = CGFloat(compact ? clamped * 0.42 : clamped * 0.63)
        let family = model.subtitleFont.trimmingCharacters(in: .whitespacesAndNewlines)
        if family.isEmpty || family == "sans-serif" {
            return .system(size: scaled, weight: .medium)
        }
        return .custom(family, size: scaled)
    }

    @ViewBuilder
    private func subtitleBubble(_ text: String, size: Double, colorHex: String) -> some View {
        let isBox = model.subtitleBorderStyle == "box"
        let shadowRadius: CGFloat = model.subtitleOutlineSize == "bold" ? 4.5 : model.subtitleOutlineSize == "thin" ? 1.5 : 3.0
        let boxShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Text(text)
            .font(subtitleFont(size: size))
            .foregroundStyle(SubtitleAppearance.color(from: colorHex))
            .multilineTextAlignment(.center)
            .padding(.horizontal, isBox ? 14 : 6)
            .padding(.vertical, isBox ? 6 : 2)
            .shadow(color: isBox ? .clear : .black.opacity(0.95), radius: shadowRadius, x: 0, y: 1)
            .shadow(color: isBox ? .clear : .black.opacity(0.85), radius: shadowRadius * 0.6, x: 0, y: 0)
            .background {
                if isBox {
                    boxShape
                        .fill(Color.black.opacity(0.45))
                        .glassEffect(.regular, in: boxShape)
                }
            }
            .padding(.horizontal, compact ? 18 : 54)
    }

    var body: some View {
        let hasPrimary = !hdr.primaryExternalText.isEmpty
        let hasSecondary = !hdr.secondaryExternalText.isEmpty
        if hasPrimary || hasSecondary {
            let secondaryAtTop = model.secondarySubtitlePosition == "top"
            let stackGap: CGFloat = model.bilingualSubtitleSpacing == "standard" ? (compact ? 6 : 10) : (compact ? 2 : 4)
            VStack(spacing: 0) {
                if secondaryAtTop && hasSecondary {
                    subtitleBubble(hdr.secondaryExternalText, size: model.secondarySubtitleFontSize, colorHex: model.secondarySubtitleColor)
                        .padding(.top, compact ? 26 : 48)
                }
                Spacer(minLength: 0)
                VStack(spacing: stackGap) {
                    if hasPrimary {
                        subtitleBubble(hdr.primaryExternalText, size: model.subtitleFontSize, colorHex: model.subtitleColor)
                    }
                    if !secondaryAtTop && hasSecondary {
                        subtitleBubble(hdr.secondaryExternalText, size: model.secondarySubtitleFontSize, colorHex: model.secondarySubtitleColor)
                    }
                }
                .padding(.bottom, compact ? 44 : 78)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
        }
    }
}

/// AVKit owns HDR color management. Hit testing passes through to the existing
/// player canvas, preserving click, scroll, and fullscreen gestures.
struct SystemHDRSurface: NSViewRepresentable {
    let player: AVPlayer
    var videoGravity: AVLayerVideoGravity = .resizeAspect
    final class Surface: AVPlayerView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.controlsStyle = .none
        view.videoGravity = videoGravity
        view.player = player
        return view
    }
    func updateNSView(_ view: Surface, context: Context) {
        if view.player !== player { view.player = player }
        if view.videoGravity != videoGravity { view.videoGravity = videoGravity }
    }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.player = nil }
}

extension PlayerModel {
    private func trackChoice(_ track: [String: Any]) -> TrackHandoffChoice {
        TrackHandoffChoice(language: track["lang"] as? String ?? "", title: track["title"] as? String ?? "")
    }
    private var currentMPVTrackChoices: [String: TrackHandoffChoice] {
        let tracks = snapshot["track-list"] as? [[String: Any]] ?? []
        var result: [String: TrackHandoffChoice] = [:]
        for (key, kind) in [("aid", "audio"), ("sid", "sub")] {
            if let track = tracks.first(where: { $0["type"] as? String == kind && $0["selected"] as? Bool == true && ($0["main-selection"] as? Int ?? 0) == 0 }) {
                if track["external"] as? Bool != true { result[key] = trackChoice(track) }
            } else { result[key] = .off }
        }
        return result
    }
    private func restoreMPVTracks(_ selections: [String: TrackHandoffChoice]) {
        let tracks = snapshot["track-list"] as? [[String: Any]] ?? []
        var unmatched = false
        for (key, kind) in [("aid", "audio"), ("sid", "sub")] {
            guard let choice = selections[key] else { continue }
            let candidates: [(String, TrackHandoffChoice)] = tracks.compactMap { track in
                guard track["type"] as? String == kind, track["external"] as? Bool != true,
                      let id = track["id"] as? Int else { return nil }
                return (String(id), trackChoice(track))
            }
            if let id = TrackHandoffChoice.match(choice, among: candidates) {
                session?.command(["set", key, id])
            } else { unmatched = true }
        }
        if unmatched { osd.show("Some tracks could not be matched; mpv selections were kept.", symbol: "info.circle") }
    }
    func openSystemHDRPlayback() {
        if systemHDRActive { return }
        guard loaded, hasMotionVideo, path.hasPrefix("/") else {
            error = String(localized: "System HDR playback currently requires an opened local video.")
            return
        }
        let source = path
        let epoch = (snapshot["media-epoch"] as? NSNumber)?.uint64Value
        let wasPaused = paused
        let handoffPosition = timeline.presentationPosition
        savePosition(); cancelScrubbing(); timeline.cancelSeek()
        markSystemHDRAttempt()
        session?.command(["set", "pause", "yes"])
        systemHDRPlayback.hostWindow = window
        systemHDRPlayback.open(url: URL(fileURLWithPath: source), position: handoffPosition,
                               paused: wasPaused, speed: speed, volume: volume, muted: muted,
                               audioLanguages: playbackPreferences.audioLanguages,
                               subtitleLanguages: playbackPreferences.subtitleLanguages,
                               automaticSubtitles: playbackPreferences.automaticSubtitles,
                               rememberSelections: rememberMediaSelections, initialTracks: currentMPVTrackChoices) { [weak self] result, restoring in
            guard let self else { return }
            self.session?.setNativePlaybackMetrics(nil)
            guard self.loaded, self.path == source,
                  (self.snapshot["media-epoch"] as? NSNumber)?.uint64Value == epoch else {
                self.systemHDRActive = false
                return
            }
            self.saveSystemHDRReturn(result, restoring: restoring)
            self.systemHDRActive = false
            self.apply()
            guard restoring else {
                // mpv was parked paused. Do not let that internal pause leak to
                // the next file when navigating or advancing the queue.
                self.session?.command(["set", "pause", result.paused ? "yes" : "no"])
                return
            }
            self.restoreMPVTracks(result.tracks)
            self.session?.command(["set", "volume", String(self.volume)])
            self.session?.command(["set", "mute", self.muted ? "yes" : "no"])
            self.command(["set", "speed", String(result.speed)])
            self.seek(result.position)
            self.command(["set", "pause", result.paused ? "yes" : "no"])
            if let failure = result.error { self.error = failure }
        }
        systemHDRActive = true
        session?.setNativePlaybackMetrics(systemHDRPlayback.diagnostics)
        liveCaptions.stop()
        apply()
        systemHDRPlayback.onTimeUpdate = { [weak self] seconds in
            guard let self, self.systemHDRActive, self.path == source else { return }
            self.timeline.setDirectPosition(seconds, path: source)
        }
        systemHDRPlayback.onStateChange = { [weak self] in
            guard let self, self.systemHDRActive, self.path == source else { return }
            self.session?.setNativePlaybackMetrics(self.systemHDRPlayback.diagnostics)
            let nextPaused = self.systemHDRPlayback.isPaused
            if self.paused != nextPaused { self.paused = nextPaused }
            let nextSpeed = self.systemHDRPlayback.requestedRate
            if abs(self.speed - nextSpeed) > 0.001 { self.speed = nextSpeed }
            let nextMuted = self.systemHDRPlayback.player?.isMuted ?? self.muted
            if self.muted != nextMuted { self.muted = nextMuted }
            let hdrTracks = self.systemHDRPlayback.selectionTracks
            let nextSubs = hdrTracks.filter { $0["type"] as? String == "sub" }.compactMap { t -> MediaTrack? in
                guard let id = t["id"] as? Int else { return nil }
                let title = (t["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Track \(id)"
                return MediaTrack(id: id, title: title)
            }
            if self.subtitles != nextSubs { self.subtitles = nextSubs }
            let nextPrimarySub = hdrTracks.first { $0["type"] as? String == "sub" && $0["selected"] as? Bool == true && ($0["main-selection"] as? Int ?? 0) == 0 }.flatMap { ($0["id"] as? Int).map(String.init) } ?? "no"
            if self.subtitleID != nextPrimarySub { self.subtitleID = nextPrimarySub }
            let nextSecondarySub = hdrTracks.first { $0["type"] as? String == "sub" && $0["selected"] as? Bool == true && ($0["main-selection"] as? Int ?? 0) == 1 }.flatMap { ($0["id"] as? Int).map(String.init) } ?? "no"
            if self.secondarySubtitleID != nextSecondarySub { self.secondarySubtitleID = nextSecondarySub }
            self.menuState.sync(from: self)
            self.nowPlaying.sync(from: self, forcePosition: self.systemHDRPlayback.currentPosition)
        }
        systemHDRPlayback.onEnd = { [weak self] in
            guard let self else { return }
            if self.repeatMode == "file" {
                self.systemHDRPlayback.seek(0, relative: false)
                self.systemHDRPlayback.setPaused(false)
            } else if self.canNext {
                self.nextFile()
                self.session?.command(["set", "pause", "no"])
            } else if self.repeatMode == "queue", let first = self.queue.first {
                self.playQueueItem(first.id)
                self.session?.command(["set", "pause", "no"])
            }
        }
        if autoLoadExternalSubtitles {
            autoLoadMatchingSubtitles(for: URL(fileURLWithPath: source))
        }
    }
}

/// Shared explanation for controls belonging to the parked mpv backend.
struct SystemPlaybackNotice: View {
    @ObservedObject var model: PlayerModel
    var body: some View {
        if model.systemHDRActive {
            VStack(alignment: .leading, spacing: 6) {
                Label("System HDR playback", systemImage: "play.rectangle")
                    .font(.callout.weight(.semibold))
                Text("AVKit manages color, decoding and audio output. External & bilingual subtitles (.srt/.ass/.vtt) are supported; mpv-only filters are paused.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Screenshots export an SDR source frame at the playhead, without subtitles or HDR metadata.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Return to mpv playback", systemImage: "arrow.uturn.backward") { model.systemHDRPlayback.close() }
            }
        }
    }
}
