// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation

/// Presentation may lead the decoder during an explicit seek. The measured
/// clock remains separate for history, subtitles, telemetry, and screenshots.
@MainActor @Observable final class PlayerTimelineState {
    struct PendingSeek: Equatable {
        let id: String
        let target: Double
        let issuedAt: Double
        var observedSeeking = false
    }
    enum SeekOutcome { case failed, timedOut }
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var pendingSeek: PendingSeek?
    @ObservationIgnored private var mediaPath = ""
    var presentationPosition: Double { pendingSeek?.target ?? position }

    @discardableResult
    func beginSeek(to target: Double, path: String, now: Double = ProcessInfo.processInfo.systemUptime) -> PendingSeek? {
        guard target.isFinite, duration > 0, !path.isEmpty else { return nil }
        let request = PendingSeek(id: UUID().uuidString, target: min(duration, max(0, target)), issuedAt: now)
        mediaPath = path
        pendingSeek = request
        return request
    }

    @discardableResult
    func update(position nextPosition: Double?, duration nextDuration: Double, path: String,
                seeking: Bool, requestID: String?, commandResult: Int?, speed: Double,
                now: Double = ProcessInfo.processInfo.systemUptime) -> SeekOutcome? {
        if path != mediaPath {
            mediaPath = path; cancelSeek()
            if position != 0 { position = 0 }
        }
        let validDuration = nextDuration.isFinite ? max(0, nextDuration) : 0
        if abs(duration - validDuration) > 0.001 { duration = validDuration }
        let actual = nextPosition.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        if let actual, abs(position - actual) > 0.001 { position = actual }
        guard var pending = pendingSeek else { return nil }
        if requestID == pending.id {
            if let commandResult, commandResult < 0 {
                cancelSeek(); return .failed
            }
            if commandResult != nil {
                if seeking, !pending.observedSeeking {
                    pending.observedSeeking = true
                    pendingSeek = pending
                }
                // Short seeks may finish between two 250 ms polls. Otherwise
                // observe the transition out of seeking and accept the real clock.
                let tolerance = max(0.15, min(2, abs(speed.isFinite ? speed : 1) * 0.35))
                if !seeking, let actual,
                   pending.observedSeeking || abs(actual - pending.target) <= tolerance {
                    cancelSeek(); return nil
                }
            }
        }
        // A command failure/stall must never pin the UI to an invented clock forever.
        if now - pending.issuedAt >= 8 { cancelSeek(); return .timedOut }
        return nil
    }

    /// Smooth playhead updates from native AVKit playback without waiting for the 4 Hz mpv poll.
    func setDirectPosition(_ nextPosition: Double, path: String) {
        guard nextPosition.isFinite, nextPosition >= 0, path == mediaPath || mediaPath.isEmpty, pendingSeek == nil else { return }
        if mediaPath.isEmpty { mediaPath = path }
        let clamped = duration > 0 ? min(duration, nextPosition) : nextPosition
        if abs(position - clamped) > 0.001 { position = clamped }
    }

    func cancelSeek() { if pendingSeek != nil { pendingSeek = nil } }
    func reset() {
        cancelSeek(); mediaPath = ""
        if position != 0 { position = 0 }
        if duration != 0 { duration = 0 }
    }
}

/// Previous skips within the shorter of ten seconds and a quarter of the item.
enum PreviousMediaPolicy {
    static func isNearBeginning(position: Double, duration: Double) -> Bool {
        guard position.isFinite else { return true }
        let threshold = duration.isFinite && duration > 0 ? min(10, duration / 4) : 10
        return position < threshold
    }
}

/// Uses a playback epoch, not the filename: consecutive queue entries can refer
/// to the same URL. Seeks and metadata changes do not restart the notice timer.
struct MediaTitleNotice {
    private var epoch: UInt64?
    private var expires: Double?
    mutating func update(epoch: UInt64, ready: Bool, title: String, now: Double, hovering: Bool = false) -> String {
        if self.epoch != epoch { self.epoch = epoch; expires = nil }
        guard ready else { return "" }
        if expires == nil { expires = now + 2.3 }
        if hovering { expires = max(expires!, now + 0.5) }
        return now < expires! ? title : ""
    }
}

/// Serial transport policy shared by AVKit and its no-GUI regression tests.
/// Tokens survive reset so completions from a previous file cannot match a new seek.
struct SystemHDRSeekState {
    struct Request: Equatable {
        let token: UInt64
        let target: Double
        let precise: Bool
        let issuedAt: Double
    }
    private(set) var active: Request?
    private var pending: Double?
    private var serial: UInt64 = 0
    private(set) var ended = false
    private(set) var completedMilliseconds: Double?
    private(set) var lastFinished: Bool?
    var target: Double? { pending ?? active?.target }

    mutating func reset() {
        serial &+= 1; active = nil; pending = nil; ended = false
        completedMilliseconds = nil; lastFinished = nil
    }
    mutating func request(_ target: Double, precise: Bool, now: Double) -> Request? {
        guard target.isFinite, target >= 0, now.isFinite else { return nil }
        ended = false
        if !precise, active?.precise == false { pending = target; return nil }
        pending = nil
        serial &+= 1
        let next = Request(token: serial, target: target, precise: precise, issuedAt: now)
        active = next
        return next
    }
    func accepts(_ request: Request) -> Bool { active?.token == request.token }
    mutating func complete(_ request: Request, finished: Bool, now: Double) -> Request? {
        guard accepts(request) else { return nil }
        active = nil
        lastFinished = finished
        completedMilliseconds = finished && now.isFinite && now >= request.issuedAt
            ? (now - request.issuedAt) * 1000 : nil
        guard let next = pending else { return nil }
        pending = nil
        return self.request(next, precise: false, now: now)
    }
    mutating func acceptEnd() -> Bool {
        guard active == nil, !ended else { return false }
        ended = true
        return true
    }
}
