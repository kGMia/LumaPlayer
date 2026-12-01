// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Metal

/// Lightweight Apple Silicon GPU/memory headroom detector for RIFE & FSRCNNX recommendations.
struct AppleSiliconHeadroom: Sendable {
    let gpuName: String
    let unifiedMemoryGB: Int
    let cpuCores: Int
    let isHighHeadroom: Bool

    static let current: AppleSiliconHeadroom = detect()

    static func detect() -> AppleSiliconHeadroom {
        let memoryGB = Int((ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)))
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let device = MTLCreateSystemDefaultDevice()
        let gpuName = device?.name ?? "Apple GPU"
        let hasUnified = device?.hasUnifiedMemory ?? false
        let lowered = gpuName.lowercased()
        let isProOrHigher = lowered.contains("pro") || lowered.contains("max") || lowered.contains("ultra")
        let high = hasUnified && ((isProOrHigher && memoryGB >= 24) || (cores >= 12 && memoryGB >= 24))
        return AppleSiliconHeadroom(
            gpuName: gpuName,
            unifiedMemoryGB: memoryGB,
            cpuCores: cores,
            isHighHeadroom: high
        )
    }

    var recommendedRIFETier: String { isHighHeadroom ? "balanced" : "fast" }
    var recommendedTargetFPS: Int { 0 }
    /// On high-headroom Apple Silicon (e.g. M4/M5 Pro+), 1080p RIFE Fast (48 fps) + FSRCNNX8 fits inside frame budget.
    var supportsConcurrent1080pFastRIFEAndSR: Bool { isHighHeadroom }

    var recommendationSummary: String {
        if isHighHeadroom {
            return String(localized: "Recommended for this Mac: RIFE Balanced · Auto 2× (Dynamic Adjustment on).")
        }
        return String(localized: "Recommended for this Mac: RIFE Fast · Auto 2× (Dynamic Adjustment on).")
    }
}

/// A short stable interval is required after an interruption before evaluating
/// playback pressure or admitting optional background work. Uses monotonic time.
struct PlaybackContinuityGate {
    private var resumeAfter: Double = 0
    private(set) var reason = ""
    mutating func update(now: Double, interruption: String?, grace: Double = 2) -> Bool {
        guard now.isFinite else { reason = "invalid-clock"; return false }
        if let interruption {
            resumeAfter = now + grace; reason = interruption; return false
        }
        guard now >= resumeAfter else { reason = "recovery-grace"; return false }
        reason = ""; return true
    }
}

/// Per-file lightweight dynamic quality adjustment (zero extra CPU/GPU overhead).
/// Steps down smoothly under sustained GPU/frame-drop pressure (4× -> 2× -> balanced/low-latency -> fast -> off)
/// and safely recovers upward with hysteresis when GPU headroom stays comfortably low.
struct RIFEPerformancePolicy {
    enum Stage: String { case requested, x2, balanced, fast, off }
    private(set) var stage: Stage = .requested
    private(set) var reason = ""
    private(set) var isThermalThrottled = false
    private var started: Double?
    private var lastTime: Double?
    private var generation: String?
    private var lastDrops: Double?
    private var budgetSince: Double?
    private var playbackSince: Double?
    private var thermalSince: Double?
    private var headroomSince: Double?
    private var lastDowngradeAt: Double = 0
    private var upgradesPerformed: Int = 0

    func effectiveFactor(_ requestedFactor: Int) -> Int {
        guard requestedFactor >= 4 else { return requestedFactor }
        return stage == .requested ? requestedFactor : 2
    }

    func effectiveTier(_ requested: String) -> String {
        switch stage {
        case .requested, .x2: return requested
        case .balanced:
            if requested == "hq" { return "balanced" }
            if requested == "apple_quality" { return "apple_normal" }
            return requested
        case .fast:
            if requested == "apple_quality" || requested == "apple_normal" {
                return "apple_low_latency"
            }
            if requested == "apple_low_latency" || requested == "apple" {
                return requested
            }
            return "fast"
        case .off: return "off"
        }
    }
    mutating func reset() { self = Self() }
    mutating func suspend() {
        started = nil; lastTime = nil; generation = nil; lastDrops = nil
        budgetSince = nil; playbackSince = nil; thermalSince = nil; headroomSince = nil
    }

    /// Returns the destination stage only when a transition occurs.
    mutating func observe(now: Double, requestedTier: String, requestedFactor: Int = 2,
                          observedTier: String?,
                          generation nextGeneration: String?, state: String,
                          p95: Double?, budget: Double?, samples: Int,
                          drops: Double?, avsync: Double?,
                          thermalState: ProcessInfo.ThermalState = .nominal,
                          eligible: Bool) -> Stage? {
        guard eligible, stage != .off, now.isFinite,
              observedTier == effectiveTier(requestedTier) else {
            suspend(); return nil
        }
        if let lastTime, now <= lastTime { return nil }
        if generation != nextGeneration || lastTime.map({ now - $0 > 1 }) == true {
            suspend()
        }
        generation = nextGeneration; lastTime = now
        // The native worker has already restored source playback: don't wait for
        // a second warm-up grace period before recovering at a cheaper tier.
        if state == "degraded" || state == "degraded-finished" {
            return stepDown(requestedTier, requestedFactor: requestedFactor, now: now, thermal: false, reason: "native processing budget exceeded")
        }
        guard state == "active" || state == "duplicate-hold" || state == "scene-cut-hold" else { suspend(); return nil }
        if started == nil { started = now }
        let dropDelta = drops.flatMap { current in lastDrops.map { max(0, current - $0) } } ?? 0
        lastDrops = drops
        guard now - (started ?? now) >= 6 else { return nil }

        let ratio: Double? = {
            guard let p95, let budget, p95.isFinite, budget.isFinite, budget > 0, samples >= 48 else { return nil }
            return p95 / budget
        }()

        // P5-1 Thermal throttling guard: proactively step down under serious/critical system heat
        // before thermal throttling triggers severe GPU clock drops and A/V drift.
        let currentTier = effectiveTier(requestedTier)
        let isHeavyStage = (stage == .requested && requestedFactor >= 4) || currentTier == "hq" || currentTier == "apple_quality" || currentTier == "apple_normal"
        if thermalState == .critical {
            headroomSince = nil
            if thermalSince == nil { thermalSince = now }
            if now - (thermalSince ?? now) >= 1.5 {
                return stepDown(requestedTier, requestedFactor: requestedFactor, now: now, thermal: true, reason: "critical thermal pressure")
            }
        } else if thermalState == .serious && (isHeavyStage || (ratio ?? 0) > 0.72) {
            headroomSince = nil
            if thermalSince == nil { thermalSince = now }
            if now - (thermalSince ?? now) >= 4.0 {
                return stepDown(requestedTier, requestedFactor: requestedFactor, now: now, thermal: true, reason: "high thermal pressure")
            }
        } else {
            thermalSince = nil
        }

        let highRatioThreshold = (thermalState == .serious) ? 0.78 : 0.92
        if let ratio {
            if ratio > highRatioThreshold {
                headroomSince = nil
                if budgetSince == nil { budgetSince = now }
                if now - (budgetSince ?? now) >= 2 {
                    return stepDown(requestedTier, requestedFactor: requestedFactor, now: now, thermal: thermalState == .serious, reason: "sustained inference budget pressure")
                }
            } else if ratio < 0.72 {
                budgetSince = nil
            }
        } else {
            budgetSince = nil
        }

        let syncPressure = avsync.map { $0.isFinite && abs($0) > 0.080 } ?? false
        if dropDelta >= 2 || syncPressure {
            headroomSince = nil
            if playbackSince == nil { playbackSince = now }
            if now - (playbackSince ?? now) >= 2 {
                return stepDown(requestedTier, requestedFactor: requestedFactor, now: now, thermal: false, reason: "sustained drops or A/V drift")
            }
        } else {
            playbackSince = nil
        }

        // Safe hysteresis recovery: block upward recovery while system heat is serious/critical.
        let thermalCool = (thermalState == .nominal || thermalState == .fair)
        if stage != .requested, thermalCool, upgradesPerformed < 3, now - lastDowngradeAt >= 25.0,
           let ratio, ratio < 0.58, dropDelta == 0,
           (avsync.map { $0.isFinite && abs($0) < 0.035 } ?? true) {
            if headroomSince == nil { headroomSince = now }
            if now - (headroomSince ?? now) >= 14.0 {
                return stepUp(requestedTier, requestedFactor: requestedFactor, reason: isThermalThrottled ? "thermal & GPU headroom recovery" : "sustained GPU headroom recovery")
            }
        } else {
            headroomSince = nil
        }

        return nil
    }

    private mutating func stepDown(_ requested: String, requestedFactor: Int, now: Double, thermal: Bool, reason: String) -> Stage {
        if stage == .requested && requestedFactor >= 4 {
            stage = .x2
        } else {
            let current = effectiveTier(requested)
            switch current {
            case "hq", "apple_quality": stage = .balanced
            case "balanced", "apple_normal": stage = .fast
            default: stage = .off
            }
        }
        lastDowngradeAt = now
        isThermalThrottled = thermal
        self.reason = reason
        suspend()
        return stage
    }

    private mutating func stepUp(_ requested: String, requestedFactor: Int, reason: String) -> Stage {
        switch stage {
        case .fast:
            if requested == "hq" || requested == "apple_quality" {
                stage = .balanced
            } else if requested == "balanced" || requested == "apple_normal" {
                stage = requestedFactor >= 4 ? .x2 : .requested
            } else {
                stage = .requested
            }
        case .balanced:
            stage = requestedFactor >= 4 ? .x2 : .requested
        case .x2:
            stage = .requested
        case .requested, .off:
            return stage
        }
        if stage == .requested { isThermalThrottled = false }
        upgradesPerformed += 1
        self.reason = reason
        suspend()
        return stage
    }
}
