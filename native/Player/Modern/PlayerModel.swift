// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation
import Observation
import UniformTypeIdentifiers

extension Notification.Name {
    static let lumaSharedSettingsDidChange = Notification.Name("LumaSharedSettingsDidChange")
}

/// Tracks all open player windows, routes menu bar / Dock / media-key / App Intent actions to the
/// focused window, and aggregates system sleep assertions across concurrent playback sessions.
@MainActor final class PlayerWindowRegistry: ObservableObject {
    static let shared = PlayerWindowRegistry()
    @Published private(set) var models: [PlayerModel] = []
    @Published private(set) var activeModel: PlayerModel?
    let activeMenuState = PlayerMenuState()
    private var consumedLaunchInput = false

    var hasAnyMiniPlayerOrTransition: Bool {
        models.contains { $0.miniPlayer || $0.windowTransition || $0.windowModes.hasMiniPlayerWindow }
    }

    func consumeLaunchInput() -> Bool {
        guard !consumedLaunchInput else { return false }
        consumedLaunchInput = true
        return true
    }

    func register(_ model: PlayerModel) {
        if !models.contains(where: { $0 === model }) {
            models.append(model)
        }
        if activeModel == nil {
            setActive(model)
        }
    }

    func unregister(_ model: PlayerModel) {
        models.removeAll { $0 === model }
        if activeModel === model {
            activeModel = models.last
            if let next = activeModel {
                activeMenuState.sync(from: next)
                if next.loaded && !next.path.isEmpty {
                    next.nowPlaying.sync(from: next, forcePosition: next.position)
                } else {
                    next.nowPlaying.clear()
                }
            } else {
                activeMenuState.reset()
                PlayerUserActivityController.shared.clear()
            }
        }
        syncSleepAssertion()
    }

    func setActive(_ model: PlayerModel) {
        if !models.contains(where: { $0 === model }) {
            models.append(model)
        }
        let changed = activeModel !== model
        activeModel = model
        activeMenuState.sync(from: model)
        if changed {
            if model.loaded && !model.path.isEmpty {
                model.nowPlaying.sync(from: model, forcePosition: model.position)
                PlayerUserActivityController.shared.update(path: model.path, title: model.title, loaded: model.loaded)
            } else {
                PlayerUserActivityController.shared.clear()
            }
        }
    }

    func syncSleepAssertion() {
        if let videoModel = models.first(where: { $0.loaded && !$0.paused && $0.hasMotionVideo && !$0.audioOnly }) {
            PlayerSleepAssertionManager.shared.update(loaded: true, paused: false, hasMotionVideo: true, audioOnly: false, title: videoModel.title)
        } else if let audioModel = models.first(where: { $0.loaded && !$0.paused }) {
            PlayerSleepAssertionManager.shared.update(loaded: true, paused: false, hasMotionVideo: false, audioOnly: true, title: audioModel.title)
        } else {
            PlayerSleepAssertionManager.shared.releaseAssertion()
        }
    }

    func pauseAllForAudioRouteChange() {
        for model in models where model.loaded && !model.paused {
            model.togglePause()
            model.osd.show("Audio Output Changed · Paused", symbol: "headphones")
        }
    }

    func shutdownAll() {
        let snapshot = models
        for model in snapshot {
            model.shutdown()
        }
        models.removeAll()
        activeModel = nil
        activeMenuState.reset()
        PlayerSleepAssertionManager.shared.releaseAssertion()
    }
}

struct MediaTrack: Identifiable, Equatable {
    let id: Int
    let title: String
}

/// High-frequency HUD and Inspector telemetry state (4 Hz), observed via Swift `Observation`
/// only by `VideoInformationHUD`, `VideoInformationRows`, and `EnhancementInspector`.
@MainActor @Observable final class PlayerTelemetryState {
    @ObservationIgnored var raw: [String: Any] = [:]
    private(set) var snapshot: [String: Any] = [:]
    private(set) var revision: UInt64 = 0

    func update(_ value: [String: Any], visible: Bool) {
        raw = value
        if visible {
            snapshot = value
            revision &+= 1
        }
    }
    func flush() {
        snapshot = raw
        revision &+= 1
    }
    func reset() {
        raw = [:]
        snapshot = [:]
        revision &+= 1
    }
}

/// Recording counters must not broadcast through the window-wide PlayerModel.
@MainActor @Observable final class PlayerDiagnosticsState {
    var samples = 0
    var status = "Idle · 4 Hz sampled JSONL (per-frame raw trace off)"
}

/// Dedicated low-frequency state for the macOS system menu bar (.commands).
/// Decouples NSApp.mainMenu and its 2nd-level submenus from playback telemetry updates.
@MainActor final class PlayerMenuState: ObservableObject {
    @Published var paused = true
    @Published var loaded = false
    @Published var canPrevious = false
    @Published var canNext = false
    @Published var muted = false
    @Published var hasVideo = false
    @Published var hasPath = false
    @Published var fullScreen = false
    @Published var miniPlayer = false
    @Published var floatOnTop = false
    @Published var master = true
    @Published var showVideoInfo = true
    @Published var showSummaryCard = false
    @Published var showTimelinePreview = true
    @Published var inspector = false
    @Published var repeatMode = "off"
    @Published var seekSeconds = 5.0
    @Published var longSeekSeconds = 30.0
    @Published var recent: [String] = []
    @Published var chapters: [MediaChapter] = []
    @Published var playbackShortcutsEnabled = false
    @Published var playerWindowCommandsEnabled = false
    @Published var recordingMetrics = false
    @Published var hasMetricsRecording = false
    @Published var abCompareActive = false
    @Published var srCompare = false
    @Published var supportsSRComparison = false
    @Published var abLoopActive = false

    func sync(from model: PlayerModel) {
        guard !model.isMenuTracking else { return }
        if paused != model.paused { paused = model.paused }
        if loaded != model.loaded { loaded = model.loaded }
        if hasVideo != model.hasMotionVideo { hasVideo = model.hasMotionVideo }
        if canPrevious != model.canPrevious { canPrevious = model.canPrevious }
        if canNext != model.canNext { canNext = model.canNext }
        if muted != model.muted { muted = model.muted }
        let pathPresent = !model.path.isEmpty
        if hasPath != pathPresent { hasPath = pathPresent }
        if fullScreen != model.fullScreen { fullScreen = model.fullScreen }
        if miniPlayer != model.miniPlayer { miniPlayer = model.miniPlayer }
        if floatOnTop != model.mainWindowFloatOnTop { floatOnTop = model.mainWindowFloatOnTop }
        if master != model.master { master = model.master }
        if showVideoInfo != model.showVideoInfo { showVideoInfo = model.showVideoInfo }
        if showSummaryCard != model.showSummaryCard { showSummaryCard = model.showSummaryCard }
        if showTimelinePreview != model.showTimelinePreview { showTimelinePreview = model.showTimelinePreview }
        if inspector != model.inspector { inspector = model.inspector }
        if repeatMode != model.repeatMode { repeatMode = model.repeatMode }
        if seekSeconds != model.seekSeconds { seekSeconds = model.seekSeconds }
        if longSeekSeconds != model.longSeekSeconds { longSeekSeconds = model.longSeekSeconds }
        if recent != model.recent { recent = model.recent }
        let nextChapters = model.effectiveChapters
        let orderedChapters = nextChapters.sorted { $0.time < $1.time }
        if chapters != orderedChapters { chapters = orderedChapters }
        if recordingMetrics != model.recordingMetrics { recordingMetrics = model.recordingMetrics }
        let hasSaved = model.lastMetricsURL != nil
        if hasMetricsRecording != hasSaved { hasMetricsRecording = hasSaved }
        if abCompareActive != model.abCompareActive { abCompareActive = model.abCompareActive }
        if srCompare != model.srCompare { srCompare = model.srCompare }
        if supportsSRComparison != model.supportsSplitComparison { supportsSRComparison = model.supportsSplitComparison }
        let loopOn = model.abLoopStart != nil || model.abLoopEnd != nil
        if abLoopActive != loopOn { abLoopActive = loopOn }
        syncKeyboardFocus(from: model)
        if self !== PlayerWindowRegistry.shared.activeMenuState, PlayerWindowRegistry.shared.activeModel === model {
            PlayerWindowRegistry.shared.activeMenuState.sync(from: model)
        }
    }
    func syncKeyboardFocus(from model: PlayerModel) {
        let context = model.playbackInputContext
        if playbackShortcutsEnabled != context.allowsTransportKeys { playbackShortcutsEnabled = context.allowsTransportKeys }
        if playerWindowCommandsEnabled != context.allowsWindowCommands { playerWindowCommandsEnabled = context.allowsWindowCommands }
        if self !== PlayerWindowRegistry.shared.activeMenuState, PlayerWindowRegistry.shared.activeModel === model {
            PlayerWindowRegistry.shared.activeMenuState.syncKeyboardFocus(from: model)
        }
    }
    func reset() {
        paused = true; loaded = false; canPrevious = false; canNext = false; muted = false
        hasVideo = false; hasPath = false; fullScreen = false; miniPlayer = false; floatOnTop = false
        inspector = false; chapters = []; playbackShortcutsEnabled = false; playerWindowCommandsEnabled = false
        recordingMetrics = false; hasMetricsRecording = false
    }
}

/// Lightweight transient OSD status toast state (e.g. Volume, Speed, Mute, cumulative Skip, Enhancement toggle),
/// migrated to Swift `Observation` for per-property tracking in `OSDToastView`.
@MainActor @Observable final class PlayerOSDState {
    var symbol = ""
    var text = ""
    var visible = false
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var accumulatedSkip = 0.0
    @ObservationIgnored private var lastSkipUptime = 0.0

    func show(_ text: String.LocalizationValue, symbol: String) {
        accumulatedSkip = 0
        self.symbol = symbol
        self.text = String(localized: text)
        if !visible { visible = true }
        scheduleDismiss()
    }

    /// Accumulates consecutive fast-forward/rewind steps while the OSD toast remains active (e.g. +5s -> +10s -> +15s).
    func showSkip(delta: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        if visible, now - lastSkipUptime < 1.35, accumulatedSkip != 0 {
            accumulatedSkip += delta
        } else {
            accumulatedSkip = delta
        }
        lastSkipUptime = now
        let total = Int(accumulatedSkip.rounded())
        if total == 0 {
            symbol = "clock.arrow.circlepath"
            text = "0s"
        } else {
            let sign = total > 0 ? "+" : ""
            symbol = total > 0 ? "goforward" : "gobackward"
            text = "\(sign)\(total)s"
        }
        if !visible { visible = true }
        scheduleDismiss()
    }

    private func scheduleDismiss() {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1250))
            guard !Task.isCancelled else { return }
            self?.visible = false
            self?.accumulatedSkip = 0
        }
    }
}

@MainActor final class PlayerModel: ObservableObject {
    let systemHDRPlayback = SystemHDRPlayback()
    @Published var systemHDRActive = false {
        didSet {
            if oldValue != systemHDRActive {
                syncLuminanceSampling()
                applyColorProfile()
            }
        }
    }
    @Published var automaticSystemHDR = UserDefaults.standard.object(forKey: "automaticSystemHDR") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automaticSystemHDR, forKey: "automaticSystemHDR"); broadcastSharedSettings() }
    }
    @Published var mpvEDREnabled = UserDefaults.standard.object(forKey: "mpvEDREnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(mpvEDREnabled, forKey: "mpvEDREnabled")
            if !supportsSplitComparison && srCompare { srCompare = false }
            applyColorProfile()
            applySubtitleAppearance()
            scheduleApply()
            broadcastSharedSettings()
        }
    }
    @Published var mpvEDRHeadroomScale = preference("mpvEDRHeadroomScale", default: 1.0, range: 0.5...1.0) {
        didSet { defaults.set(mpvEDRHeadroomScale, forKey: "mpvEDRHeadroomScale"); applyColorProfile(); broadcastSharedSettings() }
    }
    @Published var sdrEDRHighlightBoost = UserDefaults.standard.bool(forKey: "sdrEDRHighlightBoost") {
        didSet {
            UserDefaults.standard.set(sdrEDRHighlightBoost, forKey: "sdrEDRHighlightBoost")
            if !supportsSplitComparison && srCompare { srCompare = false }
            applyColorProfile()
            applySubtitleAppearance()
            scheduleApply()
            broadcastSharedSettings()
        }
    }
    @Published var sdrEDRBoostEngine: String = {
        let saved = UserDefaults.standard.string(forKey: "sdrEDRBoostEngine") ?? "neural"
        return ["neural", "shader"].contains(saved) ? saved : "neural"
    }() {
        didSet {
            defaults.set(sdrEDRBoostEngine, forKey: "sdrEDRBoostEngine")
            if !supportsSplitComparison && srCompare { srCompare = false }
            applyColorProfile()
            scheduleApply()
            broadcastSharedSettings()
        }
    }
    @Published var sdrEDRBoostStrength = preference("sdrEDRBoostStrength", default: 1.0, range: 0.4...1.4) {
        didSet {
            defaults.set(sdrEDRBoostStrength, forKey: "sdrEDRBoostStrength")
            syncAdaptiveAnimeShaderParams()
            broadcastSharedSettings()
        }
    }
    @Published var sdrEDRReferenceWhiteNits = preference("sdrEDRReferenceWhiteNits", default: 150.0, range: 100.0...220.0) {
        didSet {
            defaults.set(sdrEDRReferenceWhiteNits, forKey: "sdrEDRReferenceWhiteNits")
            syncAdaptiveAnimeShaderParams()
            broadcastSharedSettings()
        }
    }
    @Published var mpvToneMapping = UserDefaults.standard.string(forKey: "mpvToneMapping") ?? "spline" {
        didSet { UserDefaults.standard.set(mpvToneMapping, forKey: "mpvToneMapping"); applyColorProfile(); broadcastSharedSettings() }
    }
    @Published var mpvGamutMapping = UserDefaults.standard.string(forKey: "mpvGamutMapping") ?? "perceptual" {
        didSet { UserDefaults.standard.set(mpvGamutMapping, forKey: "mpvGamutMapping"); applyColorProfile(); broadcastSharedSettings() }
    }
    @Published var mpvDebandEnabled = UserDefaults.standard.bool(forKey: "mpvDebandEnabled") {
        didSet { UserDefaults.standard.set(mpvDebandEnabled, forKey: "mpvDebandEnabled"); applyDeband(); broadcastSharedSettings() }
    }
    @Published var videoRendererBackend: String = {
        let saved = UserDefaults.standard.string(forKey: "videoRendererBackend") ?? "gpu-next-metal"
        return ["gpu-next-metal", "opengl"].contains(saved) ? saved : "gpu-next-metal"
    }() {
        didSet {
            defaults.set(videoRendererBackend, forKey: "videoRendererBackend")
            broadcastSharedSettings()
        }
    }
    @Published private(set) var activeRendererBackend = "gpu-next-metal"
    var activeRendererDescription: String {
        activeRendererBackend == "gpu-next-metal" ? "Metal / Vulkan (gpu-next)" : "OpenGL + Metal EDR (Compatibility)"
    }
    @Published var customShortcuts: [String: String] = (UserDefaults.standard.dictionary(forKey: "customShortcuts") as? [String: String]) ?? CustomShortcutAction.defaultMap {
        didSet { defaults.set(customShortcuts, forKey: "customShortcuts"); broadcastSharedSettings() }
    }
    @Published var mpvEDRActive = false
    @Published var mpvEDRPeakNits = 203
    var lastEDRConfigKey = ""
    var lastAppliedColorSignature = ""
    var lastAppliedBaseColorSignature = ""
    var lastAppliedSubtitlePlan: SubtitleAppearanceCommandPlan? = nil
    var startupQuietUntil = 0.0
    private var systemHDRAttempt = ""
    func markSystemHDRAttempt() {
        systemHDRAttempt = "\(path)|\((snapshot["media-epoch"] as? NSNumber)?.uint64Value ?? 0)"
    }
    var isHDRSource: Bool {
        guard loaded, hasMotionVideo else { return false }
        let transfer = (source["gamma"] as? String ?? "").lowercased()
        return ["pq", "hlg", "dovi", "smpte2084", "arib-std-b67"].contains(transfer) || isDolbyVision
    }
    static let sdrEDRHighlightBoostAvailable = false
    var isSDREDRBoostActive: Bool {
        Self.sdrEDRHighlightBoostAvailable &&
            !systemHDRActive && loaded && hasMotionVideo && master && !fallback && sdr && !isHDRSource &&
            sdrEDRHighlightBoost && mpvEDREnabled && displayEDRHeadroom > 1.05 &&
            (activeRendererBackend == "gpu-next-metal" || (videoView?.supportsExtendedDynamicRangeSurface() ?? false))
    }
    var displayEDRHeadroom: Double {
        let screen = videoView?.window?.screen ?? window?.screen ?? NSScreen.main
        let val = Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        return val.isFinite ? max(1.0, val) : 1.0
    }
    var displayPotentialEDRHeadroom: Double {
        let screen = videoView?.window?.screen ?? window?.screen ?? NSScreen.main
        let val = Double(screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0)
        return val.isFinite ? max(1.0, val) : 1.0
    }
    var displayEDRInspectorSummary: String {
        let hz = currentDisplayRefreshHz()
        let hzText = hz >= 24.0 ? String(format: "%.0f Hz", hz.rounded()) : nil
        let cur = displayEDRHeadroom
        let pot = max(cur, displayPotentialEDRHeadroom)
        let edrText: String
        if systemHDRActive {
            edrText = cur > 1.05 ? String(format: "System HDR · EDR %.1f×/%.1f×", cur, pot) : "System HDR"
        } else if mpvEDRActive {
            edrText = String(format: "EDR %.1f×/%.1f× · %d nits", cur, pot, mpvEDRPeakNits)
        } else if cur > 1.05 {
            edrText = String(format: "SDR · Cap %.1f×/%.1f×", cur, pot)
        } else {
            edrText = "SDR · 203 nits"
        }
        return [hzText, edrText].compactMap { $0 }.joined(separator: " · ")
    }
    var systemHDRHUDOutputDescription: String {
        let headroom = displayEDRHeadroom
        if headroom > 1.05 {
            return String(format: "AVKit · System HDR (EDR %.1f×)", headroom)
        }
        return "AVKit · System HDR"
    }
    let menuState = PlayerMenuState()
    let nowPlaying = PlayerNowPlayingController()
    let timeline = PlayerTimelineState()
    let timelinePreviews = TimelinePreviewGenerator()
    let audioArtwork = AudioArtworkState()
    @Published var audioOnly = false
    @Published var hasMotionVideo = false {
        didSet {
            menuState.sync(from: self)
            syncLuminanceSampling()
            if !hasMotionVideo { adaptiveLightGlass = false }
        }
    }
    private(set) var chromeVisible = true
    func setChromeVisible(_ visible: Bool) {
        guard chromeVisible != visible else { return }
        chromeVisible = visible
        syncLuminanceSampling()
    }
    private func syncLuminanceSampling() {
        let sampleLuma = chromeVisible && !systemHDRActive && chromeTheme == "adaptive" && hasMotionVideo
        videoView?.setLuminanceSamplingEnabled(sampleLuma)
        session?.setLuminanceSamplingEnabled(sampleLuma)
    }
    @Published var audioArtist = ""
    @Published var audioAlbum = ""
    private var seekPreviewTask: Task<Void, Never>?
    var scrubPath: String?
    let telemetry = PlayerTelemetryState()
    let osd = PlayerOSDState()
    let liveCaptions = LiveCaptionController()

    @Published var title = PlayerIdentity.displayName
    @Published var showNetworkSheet = false
    @Published var showExportSheet = false
    @Published var showOnlineSubtitleSheet = false
    @Published var showOnboarding = false
    let offlineExport = EnhancedOfflineExporter()
    var activeAppliedFilters: [String] = []
    var activeAppliedShaders: [String] = []
    var lastAppliedRifeDRBA: Double = -1.0
    @Published var networkBuffering = false
    @Published var networkReconnecting = false
    @Published var networkRetryAvailable = false
    @Published var networkRetryAttempt = 0
    @Published var streamResolving = false
    @Published var streamResolveMessage = ""
    var pendingStreamChapters: (url: String, chapters: [MediaChapter])?
    @Published var recentStreamURLs: [String] = (UserDefaults.standard.stringArray(forKey: "recentStreamURLs") ?? [])
    @Published var ytdlpMaxHeight: Int = UserDefaults.standard.integer(forKey: "ytdlpMaxHeight") {
        didSet { defaults.set(ytdlpMaxHeight, forKey: "ytdlpMaxHeight"); broadcastSharedSettings() }
    }
    @Published var ytdlpBrowserCookies: String = UserDefaults.standard.string(forKey: "ytdlpBrowserCookies") ?? "none" {
        didSet { defaults.set(ytdlpBrowserCookies, forKey: "ytdlpBrowserCookies"); broadcastSharedSettings() }
    }
    @Published var rememberNetworkProgress = UserDefaults.standard.object(forKey: "rememberNetworkProgress") as? Bool ?? true {
        didSet { defaults.set(rememberNetworkProgress, forKey: "rememberNetworkProgress"); broadcastSharedSettings() }
    }
    @Published var networkResumeStatus = ""
    let remotePlaybackMemory = RemotePlaybackMemory()
    var remotePlaybackContext: (key: String, identity: String, revision: String)?
    var activeMediaServerPlayback: (kind: MediaServerKind, streamURL: String, baseURL: URL, token: String, itemID: String, durationSeconds: Double)?
    var mediaServerQueueMetadata: [String: (kind: MediaServerKind, baseURL: URL, token: String, itemID: String, durationSeconds: Double, chapters: [NetworkStreamChapter])] = [:]
    var onMediaServerProgressUpdate: ((String, Double) -> Void)? = nil
    private(set) var metadataPriorityRevision: UInt64 = 0
    @Published var remoteMetadataDeferred = false {
        didSet {
            guard remoteMetadataDeferred != oldValue else { return }
            metadataPriorityRevision &+= 1
            let revision = metadataPriorityRevision, suspended = remoteMetadataDeferred
            let cache = remoteMetadata
            Task { await cache.setPlaybackPriority(suspended: suspended, revision: revision) }
        }
    }
    @Published var networkCachePolicy = NetworkCachePolicy(rawValue: UserDefaults.standard.string(forKey: "networkCachePolicy") ?? "") ?? .balanced {
        didSet { defaults.set(networkCachePolicy.rawValue, forKey: "networkCachePolicy"); broadcastSharedSettings() }
    }
    var metadataContinuity = PlaybackContinuityGate()
    var performanceContinuity = PlaybackContinuityGate()
    @Published private(set) var transportTitle = ""
    @Published private(set) var transportArtwork: NSImage? = nil
    private var transportArtworkPath = ""
    private var transportArtworkTask: Task<Void, Never>?
    @Published private(set) var resumedFrom: Double?
    private var resumeNotice = PlaybackResumeNotice()
    @Published private(set) var playbackActivity: PlaybackActivity = .idle
    @Published private(set) var mediaOpening = false
    @Published private(set) var mediaSwitch = MediaSwitchPresentation()
    /// True whenever media is loaded or actively transitioning to another item, keeping UI controls mounted continuously.
    var hasActiveMediaSession: Bool { loaded || mediaSwitch.active }
    func beginMediaSwitch() {
        frameActions.textSession.close()
        subtitleDiscoveryTask?.cancel(); subtitleDiscoveryTask = nil
        seekPreviewTask?.cancel(); seekPreviewTask = nil
        transportArtworkTask?.cancel(); transportArtworkTask = nil
        transportArtworkPath = ""
        // Clear previous media's chapters immediately so timeline preview bubbles never flash stale chapter info.
        cachedChapters = nil
        if !chapters.isEmpty { chapters = [] }
        if !generatedChapters.isEmpty { generatedChapters = [] }
        if !chapterSummaries.isEmpty { chapterSummaries = [:] }
        if !skipSegments.isEmpty { skipSegments = [] }
        // Cancel obsolete preview decoders at navigation intent, not only after
        // mpv publishes the next path. Shared artwork caches remain reusable.
        let previous = path, previews = timelinePreviews
        Task { await previews.cancel(for: previous) }
        var state = mediaSwitch
        state.begin(epoch: (snapshot["media-epoch"] as? NSNumber)?.uint64Value ?? 0,
                    now: ProcessInfo.processInfo.systemUptime)
        mediaSwitch = state
        prioritizePlaybackIO()
    }
    func stopMediaSwitch() { var state = mediaSwitch; state.stop(); mediaSwitch = state }

    var transportTitleHovered = false
    private var mediaTitleNotice = MediaTitleNotice()
    @Published var mediaSeekable = true
    var pendingNetwork: (NetworkMediaRequest, Bool)?
    var pendingRemote: RemoteQueueRequest?
    private(set) var remoteNextRevision: UInt64 = 0
    var remoteEntries: [String: RemoteQueueEntry] = [:] { didSet { cachedPlaylist = nil } }
    private var cachedPlaylist: NSArray?
    private var cachedChapters: NSArray?
    var remoteResolution: Task<Void, Never>?
    let remoteMetadata = RemoteQueueMetadataCache()
    @Published var path = "" {
        didSet {
            if path != oldValue {
                cancelScrubbing(for: oldValue)
                seekPreviewTask?.cancel(); seekPreviewTask = nil
                let previous = oldValue, previews = timelinePreviews
                Task { await previews.cancel(for: previous) }
                frameActions.loadMarkers()
            }
            menuState.sync(from: self)
        }
    }
    let fileDialogs = PlayerFileDialogs()
    lazy var frameActions = FrameActions(model: self)
    @Published var markers: [PlaybackMarker] = []
    @Published var screenshotFolder = UserDefaults.standard.string(forKey: "screenshotFolder") ?? "" {
        didSet { UserDefaults.standard.set(screenshotFolder, forKey: "screenshotFolder"); broadcastSharedSettings() }
    }
    @Published var paused = true { didSet { menuState.sync(from: self); windowModes.syncSystemPiPPlaybackState(self) } }
    var position: Double { timeline.position }
    var duration: Double { timeline.duration }
    var snapshot: [String: Any] { telemetry.raw }
    @Published var loaded = false { didSet { menuState.sync(from: self); updateTelemetryDemand() } }
    @Published var muted = false { didSet { menuState.sync(from: self) } }
    @Published var queue: [QueueItem] = [] { didSet { menuState.sync(from: self) } }
    @Published var chapters: [MediaChapter] = [] { didSet { menuState.sync(from: self) } }
    @Published var detectIntroOutro = UserDefaults.standard.object(forKey: "detectIntroOutro") as? Bool ?? true {
        didSet {
            defaults.set(detectIntroOutro, forKey: "detectIntroOutro")
            if detectIntroOutro {
                introOutroRequestKey = ""
                refreshIntroOutroDetectionIfNeeded()
            } else {
                introOutroTask?.cancel(); introOutroTask = nil
                introOutroRequestKey = ""
                if !skipSegments.isEmpty { skipSegments = [] }
            }
            broadcastSharedSettings()
        }
    }
    @Published var autoSkipIntro = UserDefaults.standard.bool(forKey: "autoSkipIntro") {
        didSet { defaults.set(autoSkipIntro, forKey: "autoSkipIntro"); broadcastSharedSettings() }
    }
    @Published var autoSkipOutro = UserDefaults.standard.bool(forKey: "autoSkipOutro") {
        didSet { defaults.set(autoSkipOutro, forKey: "autoSkipOutro"); broadcastSharedSettings() }
    }
    @Published var skipSegments: [MediaSkipSegment] = []
    @Published var dismissedSkipSegmentIDs: Set<String> = []
    var autoSkippedSegmentIDs: Set<String> = []
    var introOutroTask: Task<Void, Never>?
    var introOutroRequestKey = ""
    @Published var autoDetectChapters = UserDefaults.standard.bool(forKey: "autoDetectChapters") {
        didSet {
            defaults.set(autoDetectChapters, forKey: "autoDetectChapters")
            if autoDetectChapters {
                restoreOrAutoAnalyzeChaptersIfNeeded()
            }
            broadcastSharedSettings()
        }
    }
    @Published var chapterAnalysisEngine = UserDefaults.standard.string(forKey: "chapterAnalysisEngine") ?? ChapterAnalysisEngineMode.native.rawValue {
        didSet { defaults.set(chapterAnalysisEngine, forKey: "chapterAnalysisEngine"); broadcastSharedSettings() }
    }
    @Published var analysisAccuracy = UserDefaults.standard.string(forKey: "analysisAccuracy") ?? AnalysisAccuracyMode.balanced.rawValue {
        didSet { defaults.set(analysisAccuracy, forKey: "analysisAccuracy"); broadcastSharedSettings() }
    }
    @Published var analysisOutputLanguage = UserDefaults.standard.string(forKey: "analysisOutputLanguage") ?? AnalysisOutputLanguage.auto.rawValue {
        didSet { defaults.set(analysisOutputLanguage, forKey: "analysisOutputLanguage"); broadcastSharedSettings() }
    }
    @Published var chapterVLMEndpoint = UserDefaults.standard.string(forKey: "chapterVLMEndpoint") ?? LocalVLMClient.defaultEndpoint {
        didSet { defaults.set(chapterVLMEndpoint, forKey: "chapterVLMEndpoint"); broadcastSharedSettings() }
    }
    @Published var chapterVLMModelName: String = {
        let saved = UserDefaults.standard.string(forKey: "chapterVLMModelName")
        if let saved, !saved.isEmpty, saved != "qwen3.5-9b" { return saved }
        return LocalVLMClient.defaultModelName
    }() {
        didSet { defaults.set(chapterVLMModelName, forKey: "chapterVLMModelName"); broadcastSharedSettings() }
    }
    @Published var chapterVLMModelPath: String = {
        let saved = UserDefaults.standard.string(forKey: "chapterVLMModelPath")
        if let saved, !saved.isEmpty, !saved.hasSuffix("qwen3.5_9b_int8_convrot.safetensors") { return saved }
        return ChapterAnalysisEngine.defaultVLMModelPath
    }() {
        didSet { defaults.set(chapterVLMModelPath, forKey: "chapterVLMModelPath"); broadcastSharedSettings() }
    }
    @Published var showDetectedChapters = UserDefaults.standard.object(forKey: "showDetectedChapters") as? Bool ?? true {
        didSet {
            defaults.set(showDetectedChapters, forKey: "showDetectedChapters")
            menuState.sync(from: self)
            broadcastSharedSettings()
        }
    }
    @Published var generatedChapters: [MediaChapter] = [] { didSet { menuState.sync(from: self) } }
    @Published var chapterSummaries: [Int: String] = [:]
    @Published var chapterAnalysisBusy = false
    @Published var chapterWriteBusy = false
    @Published var chapterAnalysisProgress: Double = 0
    @Published var chapterAnalysisEngineUsed: ChapterAnalysisEngineMode = .native
    @Published var chapterAnalysisAccuracyUsed: AnalysisAccuracyMode = .balanced
    @Published var chapterAnalysisStatus = ""
    var chapterAnalysisTask: Task<Void, Never>?
    var chapterWriteTask: Task<Void, Never>?
    var chapterAnalysisKey = ""
    @Published var recommendedTags: [RecommendedTag] = []
    @Published var recommendedTagOverview = ""
    @Published var selectedRecommendedTags: Set<String> = []
    @Published var tagRecommendationBusy = false
    @Published var tagRecommendationProgress: Double = 0
    @Published var tagRecommendationEngineUsed: ChapterAnalysisEngineMode = .native
    @Published var tagRecommendationStatus = ""
    var tagRecommendationTask: Task<Void, Never>?
    var tagRecommendationKey = ""
    @Published var folderBatchBusy = false
    @Published var folderBatchPaused = false
    @Published var folderBatchProgress: Double = 0
    @Published var folderBatchStatus = ""
    @Published var folderBatchSummary = ""
    @Published var folderBatchCurrentFile = ""
    @Published var folderBatchETA = ""
    @Published var folderBatchCompletedCount = 0
    @Published var folderBatchTotalCount = 0
    @Published var folderBatchSkippedCount = 0
    @Published var folderBatchFailedCount = 0
    @Published var folderBatchItems: [BatchAnalysisItem] = []
    @Published var folderBatchPauseWhilePlaying = UserDefaults.standard.bool(forKey: "folderBatchPauseWhilePlaying") {
        didSet { defaults.set(folderBatchPauseWhilePlaying, forKey: "folderBatchPauseWhilePlaying") }
    }
    @Published var folderBatchPriority: BatchAnalysisPriority = BatchAnalysisPriority(rawValue: UserDefaults.standard.string(forKey: "folderBatchPriority") ?? "") ?? .balanced {
        didSet { defaults.set(folderBatchPriority.rawValue, forKey: "folderBatchPriority") }
    }
    var folderBatchLastScope: BatchFolderAnalysisScope = .both
    var folderBatchLastWriteChapters = false
    var folderBatchLastSaveTags = false
    var folderBatchTask: Task<Void, Never>?
    @Published var queueIndex = -1 { didSet { menuState.sync(from: self) } }
    @Published var volume = 50.0
    @Published var speed = 1.0
    @Published var master = true { didSet { if preferencesReady { configure(); applyAudioEnhancement(); menuState.sync(from: self); if !isApplyingSyncedSettings { osd.show(master ? "Enhancement On" : "Enhancement Off", symbol: "sparkles") } } } }
    @Published var sr: String {
        didSet {
            if preferencesReady {
                if !supportsSplitComparison && srCompare { srCompare = false }
                configure()
            }
        }
    }
    private var fiManualSelectionPinned = UserDefaults.standard.bool(forKey: "fiManualSelectionPinned")
    @Published var fi: String {
        didSet {
            if preferencesReady {
                if !isApplyingSyncedSettings && oldValue != fi {
                    fiManualSelectionPinned = true
                    defaults.set(true, forKey: "fiManualSelectionPinned")
                    if autoEnhancementProfile {
                        lastAutoProfileKey = ""
                    }
                }
                if !supportsSplitComparison && srCompare { srCompare = false }
                configure()
            }
        }
    }
    @Published var tier: String { didSet { if preferencesReady { configure() } } }
    @Published var targetFPS: Int { didSet { if preferencesReady { configure() } } }
    @Published var appleFIFactor: Int {
        didSet {
            if preferencesReady {
                if !isApplyingSyncedSettings && oldValue != appleFIFactor {
                    fiManualSelectionPinned = true
                    defaults.set(true, forKey: "fiManualSelectionPinned")
                    if autoEnhancementProfile {
                        lastAutoProfileKey = ""
                    }
                }
                configure()
            }
        }
    }
    @Published var appleFIQuality: String { didSet { if preferencesReady { configure() } } }
    @Published var automatic: Bool { didSet { if preferencesReady { configure() } } }
    @Published var autoEnhancementProfile = UserDefaults.standard.bool(forKey: "autoEnhancementProfile") {
        didSet {
            defaults.set(autoEnhancementProfile, forKey: "autoEnhancementProfile")
            lastAutoProfileKey = ""
            if !autoEnhancementProfile {
                if !autoProfileSummary.isEmpty { autoProfileSummary = "" }
            } else if preferencesReady {
                applyAutoEnhancementProfileIfNeeded()
            }
            broadcastSharedSettings()
        }
    }
    @Published private(set) var autoProfileSummary = ""
    private var lastAutoProfileKey = ""
    var lastAutoDebandValue: Bool? = nil
    private var lastAppliedDebandAnimeState: Bool? = nil
    var lastAppliedDebandNoiseTier: Int = 1
    var lastAppliedShaderAdaptiveKey: String = ""
    var lastAppliedBilateralKey: String = ""
    var currentDebandNoiseTierLabel: String {
        switch lastAppliedDebandNoiseTier {
        case 0: return "Clean"
        case 2: return "Strong"
        default: return "Balanced"
        }
    }
    @Published var srCompare = false {
        didSet {
            guard oldValue != srCompare else { return }
            let ratio = srCompare ? srSplitRatio : 0.0
            scheduleApply()
            if supportsSplitComparison {
                session?.updateSplit(ratio, expectedPath: path)
            }
            let label = (!supportsSRComparison && supportsFIComparison) ? "FI Split Compare" : "SR Split Compare"
            osd.show(srCompare ? "\(label) On" : "\(label) Off", symbol: "rectangle.split.2x1")
        }
    }
    @Published var srSplitRatio = 0.5 {
        didSet {
            let clamped = min(0.95, max(0.05, srSplitRatio))
            if abs(clamped - srSplitRatio) > 0.0001 {
                srSplitRatio = clamped
                return
            }
            if srCompare && supportsSplitComparison {
                session?.updateSplit(srSplitRatio, expectedPath: path)
            }
        }
    }
    var supportsSRComparison: Bool {
        ["fsrcnnx_metal8", "fsrcnnx_metal16", "metalfx", "anime_neural", "anime_fidelity", "anime_restoration", "anime_lineart"].contains(sr)
    }
    var supportsFIComparison: Bool { fi == "apple" || fi == "rife" }
    var supportsSplitComparison: Bool { supportsSRComparison || supportsFIComparison || isSDREDRBoostActive }
    var isSRSplitActive: Bool {
        if PlayerEnhancementPlanner.isAnimeSRMode(sr) {
            return srCompare && supportsSRComparison && master && !fallback && loaded && !miniPlayer &&
                (!isDolbyVision || isDolbyVisionProfile8) && srEffectActive && (number("shader-split-ratio") ?? 0) > 0
        }
        if !supportsSRComparison && isSDREDRBoostActive {
            if activeAppliedFilters.contains(where: { $0.contains("iive-color") }) {
                let colorMeta = meta("iive-color")
                return srCompare && !miniPlayer && ["active", "finished"].contains(colorMeta["state"] ?? "") &&
                    (Double(colorMeta["split_ratio"] ?? "") ?? 0) > 0
            }
            return srCompare && !miniPlayer && (number("shader-split-ratio") ?? 0) > 0
        }
        let fiMeta = meta("iive-fi")
        let isFused = fiMeta["fused_sr"] == "yes"
        let metadata = isFused ? fiMeta : meta("iive-sr")
        let reportedBackend = (isFused ? metadata["sr_backend"] : metadata["backend"]) ?? ""
        let colorOK = (sr == "metalfx" || sr == "anime_neural" || sr.hasPrefix("fsrcnnx_metal")) ? (sdr || hdrSRColorSupported) : metalSRColorSupported
        let backendOK: Bool = {
            if sr == "metalfx" { return ["apple-metalfx", "apple-metalfx-hdr"].contains(reportedBackend) }
            if sr == "anime_neural" { return ["apple-animesr-ane", "apple-animesr-ane-hdr"].contains(reportedBackend) }
            let expected = sr == "fsrcnnx_metal16" ? "fsrcnnx16-mpsgraph" : "fsrcnnx8-mpsgraph"
            return reportedBackend == expected
        }()
        return srCompare && supportsSRComparison && master && !fallback && loaded && !miniPlayer && colorOK &&
            backendOK && ["active", "finished"].contains(metadata["state"] ?? "") &&
            (Double(metadata["split_ratio"] ?? "") ?? 0) > 0
    }
    var isFISplitActive: Bool {
        guard srCompare && !isSRSplitActive && supportsFIComparison && master && !fallback && loaded && !miniPlayer else {
            return false
        }
        let fiLabel = fi == "rife" ? "iive-rife" : "iive-fi"
        let metadata = meta(fiLabel)
        return ["active", "finished", "duplicate-hold", "scene-cut-hold"].contains(metadata["state"] ?? "") &&
            (Double(metadata["split_ratio"] ?? "") ?? 0) > 0
    }
    var isSplitCompareActive: Bool { isSRSplitActive || isFISplitActive }
    @Published var abCompareActive = false { didSet { menuState.sync(from: self) } }
    @Published var abLoopStart: Double? = nil { didSet { menuState.sync(from: self) } }
    @Published var abLoopEnd: Double? = nil { didSet { menuState.sync(from: self) } }
    @Published var abLoopAutoAlternate = false
    var abLastObservedPosition: Double = -1
    @Published var audioEnhanceEnabled = UserDefaults.standard.object(forKey: "audioEnhanceEnabled") as? Bool ?? true {
        didSet { defaults.set(audioEnhanceEnabled, forKey: "audioEnhanceEnabled"); if preferencesReady { applyAudioEnhancement(); broadcastSharedSettings() } }
    }
    @Published var audioPreset = UserDefaults.standard.string(forKey: "audioPreset") ?? "off" {
        didSet { defaults.set(audioPreset, forKey: "audioPreset"); if preferencesReady { broadcastSharedSettings() } }
    }
    @Published var audioVoiceClarity = preference("audioVoiceClarity", default: 0.0, range: 0.0...1.0) {
        didSet { defaults.set(audioVoiceClarity, forKey: "audioVoiceClarity"); if preferencesReady { applyAudioEnhancement(); broadcastSharedSettings() } }
    }
    @Published var audioLoudnessNorm = UserDefaults.standard.bool(forKey: "audioLoudnessNorm") {
        didSet { defaults.set(audioLoudnessNorm, forKey: "audioLoudnessNorm"); if preferencesReady { applyAudioEnhancement(); broadcastSharedSettings() } }
    }
    @Published var audioNightMode = UserDefaults.standard.bool(forKey: "audioNightMode") {
        didSet { defaults.set(audioNightMode, forKey: "audioNightMode"); if preferencesReady { applyAudioEnhancement(); broadcastSharedSettings() } }
    }
    @Published var audioDenoise = UserDefaults.standard.bool(forKey: "audioDenoise") {
        didSet { defaults.set(audioDenoise, forKey: "audioDenoise"); if preferencesReady { applyAudioEnhancement(); broadcastSharedSettings() } }
    }
    @Published var audioSpatialWidth = preference("audioSpatialWidth", default: 0.0, range: 0.0...1.0) {
        didSet { defaults.set(audioSpatialWidth, forKey: "audioSpatialWidth"); if preferencesReady { applyAudioEnhancement(); broadcastSharedSettings() } }
    }
    @Published var audioSpatialMode = UserDefaults.standard.string(forKey: "audioSpatialMode") ?? "auto" {
        didSet { defaults.set(audioSpatialMode, forKey: "audioSpatialMode"); if preferencesReady { applyAudioEnhancement(); broadcastSharedSettings() } }
    }
    @Published var nativeSpatialAudioMode = UserDefaults.standard.string(forKey: "nativeSpatialAudioMode") ?? "multichannel" {
        didSet {
            guard oldValue != nativeSpatialAudioMode else { return }
            defaults.set(nativeSpatialAudioMode, forKey: "nativeSpatialAudioMode")
            if preferencesReady {
                session?.setNativeSpatialAudioMode(nativeSpatialAudioMode)
                applyAudioEnhancement()
                broadcastSharedSettings()
            }
        }
    }
    @Published var audioBassBoost = preference("audioBassBoost", default: 0.0, range: -6.0...6.0) {
        didSet { defaults.set(audioBassBoost, forKey: "audioBassBoost"); if preferencesReady { applyAudioEnhancement(); broadcastSharedSettings() } }
    }
    @Published var audioTrebleBoost = preference("audioTrebleBoost", default: 0.0, range: -6.0...6.0) {
        didSet { defaults.set(audioTrebleBoost, forKey: "audioTrebleBoost"); if preferencesReady { applyAudioEnhancement(); broadcastSharedSettings() } }
    }
    @Published var audioEnhanceStatus = "Off"
    var lastRestartedToStartAt = 0.0
    var lastRestartedPath = ""
    private var preferencesReady = false
    // Read bounded preferences so manually edited defaults cannot disable safeguards.
    @Published var seekSeconds = preference("seekSeconds", default: 5, range: 1...120) {
        didSet { defaults.set(seekSeconds, forKey: "seekSeconds"); menuState.sync(from: self); broadcastSharedSettings() }
    }
    @Published var longSeekSeconds = preference("longSeekSeconds", default: 30, range: 1...600) {
        didSet { defaults.set(longSeekSeconds, forKey: "longSeekSeconds"); menuState.sync(from: self); broadcastSharedSettings() }
    }
    @Published var controlsHideDelay = preference("controlsHideDelay", default: 3, range: 1...15) {
        didSet { defaults.set(controlsHideDelay, forKey: "controlsHideDelay"); broadcastSharedSettings() }
    }
    @Published var volumeStep = preference("volumeStep", default: 5, range: 1...20) {
        didSet { defaults.set(volumeStep, forKey: "volumeStep"); broadcastSharedSettings() }
    }
    @Published var doubleClickAction = UserDefaults.standard.string(forKey: "doubleClickAction") ?? "fullscreen" {
        didSet { defaults.set(doubleClickAction, forKey: "doubleClickAction"); broadcastSharedSettings() }
    }
    @Published var srMinimumScale = preference("srMinimumScale", default: 1.3, range: 1.05...2.0) {
        didSet { if preferencesReady { configure() } }
    }
    @Published var dynamicSRScale = UserDefaults.standard.object(forKey: "dynamicSRScale") as? Bool ?? true {
        didSet {
            defaults.set(dynamicSRScale, forKey: "dynamicSRScale")
            if preferencesReady { configure() }
        }
    }
    private var lastDynamicMetalFXScale: Double = 0
    @Published var srMaximumHeight = preference("srMaximumHeight", default: 0, range: 0...4320) {
        didSet { if preferencesReady { configure() } }
    }
    @Published var fiMaximumFPS = preference("fiMaximumFPS", default: 30, range: 24...60) {
        didSet { if preferencesReady { configure() } }
    }
    @Published var fiMaximumHeight = preference("fiMaximumHeight", default: 0, range: 0...4320) {
        didSet { if preferencesReady { configure() } }
    }
    @Published var animeAdaptiveDecimation = UserDefaults.standard.bool(forKey: "animeAdaptiveDecimation") {
        didSet {
            defaults.set(animeAdaptiveDecimation, forKey: "animeAdaptiveDecimation")
            if preferencesReady { configure() }
        }
    }
    @Published var rifeDRBAMode: String = {
        let d = UserDefaults.standard
        if let v = d.string(forKey: "rifeDRBAMode"), ["auto", "on", "off"].contains(v) { return v }
        return d.bool(forKey: "rifeAnimeDRBA") ? "on" : "auto"
    }() {
        didSet {
            defaults.set(rifeDRBAMode, forKey: "rifeDRBAMode")
            if preferencesReady { apply(); broadcastSharedSettings() }
        }
    }
    @Published var autoDownsampleLowEffectiveSource = UserDefaults.standard.bool(forKey: "autoDownsampleLowEffectiveSource") {
        didSet {
            defaults.set(autoDownsampleLowEffectiveSource, forKey: "autoDownsampleLowEffectiveSource")
            if autoDownsampleLowEffectiveSource {
                effectiveSourceKey = ""
                refreshEffectiveSourceIfNeeded()
            } else {
                effectiveSourceTask?.cancel()
                effectiveSourceTask = nil
                effectiveSourceKey = ""
                if effectiveSourceAnalyzing { effectiveSourceAnalyzing = false }
            }
            if preferencesReady { scheduleApply(); broadcastSharedSettings() }
        }
    }
    @Published var effectiveSourceProfile: EffectiveSourceProfile? = nil
    @Published var effectiveSourceAnalyzing = false
    @Published private(set) var preScaleActiveLabel = ""
    @Published private(set) var preFPSActiveLabel = ""
    @Published private(set) var srEffectActive = false
    @Published private(set) var fiEffectActive = false
    @Published private(set) var activeFIDisplayTag = ""
    var fiDynamicStage: RIFEPerformancePolicy.Stage { rifePerformance.stage }
    var effectiveAppleFIQuality: String {
        let tier = rifePerformance.effectiveTier("apple_\(appleFIQuality)")
        if tier == "apple_quality" { return "quality" }
        if tier == "apple_normal" { return "normal" }
        return "low_latency"
    }
    var fiNeedsRetry: Bool { fallback || (fi != "off" && rifePerformance.stage == .off) }
    var activePipelineSummary: String {
        guard master && !fallback && loaded && hasMotionVideo && !systemHDRActive else {
            return String(localized: "Source → Display")
        }
        var stages: [String] = []
        if !preScaleActiveLabel.isEmpty { stages.append("↓\(preScaleActiveLabel)") }
        if !preFPSActiveLabel.isEmpty { stages.append("↓\(preFPSActiveLabel)") }
        if fiEffectActive {
            if fi == "rife" {
                let effTier = rifePerformance.effectiveTier(tier).capitalized
                let effFactor = rifePerformance.effectiveFactor(targetFPS == 4 ? 4 : 2)
                stages.append(effFactor == 4 ? "RIFE \(effTier) 4×" : "RIFE \(effTier)")
            } else if fi == "apple" {
                let effFactor = rifePerformance.effectiveFactor(appleFIFactor)
                let effQual = effectiveAppleFIQuality
                let qTag = effQual == "quality" ? " HQ" : (effQual == "normal" ? " FRC" : "")
                stages.append("Apple\(qTag) \(effFactor)×")
            }
        }
        if srEffectActive {
            switch sr {
            case "fsrcnnx_metal8": stages.append("FSRCNNX Fast")
            case "fsrcnnx_metal16": stages.append("FSRCNNX Quality")
            case "apple": stages.append("Apple SR")
            case "metalfx": stages.append(activeMetalFXDisplayLabel)
            case "fsrcnnx8", "fsrcnnx16": stages.append("FSRCNNX GLSL")
            case "anime_neural": stages.append("Anime Neural 2× ANE")
            case "anime_fidelity": stages.append("Anime Fidelity 2×")
            case "anime_restoration", "anime_lineart": stages.append("Anime Restoration 2×")
            default: break
            }
        }
        if isSDREDRBoostActive {
            let usesANE = activeAppliedFilters.contains { $0.contains("iive-color") }
            stages.append(usesANE ? "EDR Boost ANE" : "EDR Boost")
        }
        stages.append(String(localized: "Display"))
        return stages.joined(separator: " → ")
    }
    var effectiveSourceTask: Task<Void, Never>?
    var effectiveSourceKey = ""
    var nextPrewarmTask: Task<Void, Never>?
    var nextPrewarmKey = ""
    var fsrPrewarmTask: Task<Void, Never>?
    var fsrPrewarmKey = ""
    @Published var mainWindowFloatOnTop = UserDefaults.standard.bool(forKey: "mainWindowFloatOnTop") {
        didSet {
            defaults.set(mainWindowFloatOnTop, forKey: "mainWindowFloatOnTop")
            windowModes.updateMainWindowLevel(self)
            menuState.sync(from: self)
        }
    }
    func toggleFloatOnTop() {
        mainWindowFloatOnTop.toggle()
        osd.show(mainWindowFloatOnTop ? "Float on Top On" : "Float on Top Off", symbol: mainWindowFloatOnTop ? "pin.fill" : "pin.slash")
    }
    @Published var pipMode = UserDefaults.standard.string(forKey: "pipMode") ?? "mini" {
        didSet { defaults.set(pipMode, forKey: "pipMode"); broadcastSharedSettings() }
    }
    @Published var miniAlwaysOnTop = UserDefaults.standard.object(forKey: "miniAlwaysOnTop") as? Bool ?? true {
        didSet { defaults.set(miniAlwaysOnTop, forKey: "miniAlwaysOnTop"); windowModes.updatePolicy(self); broadcastSharedSettings() }
    }
    @Published var miniAllSpaces = UserDefaults.standard.object(forKey: "miniAllSpaces") as? Bool ?? true {
        didSet { defaults.set(miniAllSpaces, forKey: "miniAllSpaces"); windowModes.updatePolicy(self); broadcastSharedSettings() }
    }
    private var srScaleEligible = false
    @Published var rememberMediaSelections = UserDefaults.standard.object(forKey: "rememberMediaSelections") as? Bool ?? true {
        didSet { defaults.set(rememberMediaSelections, forKey: "rememberMediaSelections"); broadcastSharedSettings() }
    }
    @Published var resumePlayback = UserDefaults.standard.object(forKey: "resumePlayback") as? Bool ?? true {
        didSet { UserDefaults.standard.set(resumePlayback, forKey: "resumePlayback"); broadcastSharedSettings() }
    }
    @Published var autoHideControls = UserDefaults.standard.object(forKey: "autoHideControls") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoHideControls, forKey: "autoHideControls"); broadcastSharedSettings() }
    }
    @Published var showTimelinePreview = UserDefaults.standard.object(forKey: "showTimelinePreview") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showTimelinePreview, forKey: "showTimelinePreview"); menuState.sync(from: self); broadcastSharedSettings() }
    }
    @Published var repeatMode = UserDefaults.standard.string(forKey: "repeatMode") ?? "off" {
        didSet { UserDefaults.standard.set(repeatMode, forKey: "repeatMode"); applyRepeat(); menuState.sync(from: self); broadcastSharedSettings() }
    }
    @Published var inspector = false {
        didSet {
            updateTelemetryDemand()
            menuState.sync(from: self)
        }
    }
    @Published var sidebarTab = "queue" { didSet { updateTelemetryDemand() } }
    @Published var queuePopover = false
    @Published var quickSettings = false
    @Published var miniPlayer = false { didSet { menuState.sync(from: self); updateTelemetryDemand() } }
    @Published var windowTransition = false
    var liveResizing = false { didSet { updateTelemetryDemand(); if !liveResizing { apply() } } }
    var enhancementPlanResumeAt = 0.0
    let windowModes = PlayerWindowModes()
    lazy var windowLifecycle = PlayerWindowLifecycle(model: self)
    @Published var autoQueueFolder = UserDefaults.standard.bool(forKey: "autoQueueFolder") {
        didSet {
            defaults.set(autoQueueFolder, forKey: "autoQueueFolder")
            cancelFolderScan()
            folderQueueStatus = ""
            if autoQueueFolder { scanCurrentMediaFolder() }
            broadcastSharedSettings()
        }
    }
    @Published var decoder = UserDefaults.standard.string(forKey: "decoder") ?? "no" {
        didSet { UserDefaults.standard.set(decoder, forKey: "decoder"); applyDecoder(); broadcastSharedSettings() }
    }
    // Non-published menu tracking state so opening/closing menus or submenus never invalidates SwiftUI views.
    var menuTracking = false {
        didSet { if !isMenuTracking { flushDeferredSnapshot() } }
    }
    private var menuTrackingDepth = 0 {
        didSet { if !isMenuTracking { flushDeferredSnapshot() } }
    }
    var isMenuTracking: Bool {
        menuTracking || menuTrackingDepth > 0 || RunLoop.current.currentMode == .eventTracking
    }
    private var deferredSnapshot: [String: Any]?

    private var lastFittedVideoKey = ""
    private var lastScrollSeekAt = 0.0

    @Published var rotation = UserDefaults.standard.integer(forKey: "videoRotation") {
        didSet {
            UserDefaults.standard.set(rotation, forKey: "videoRotation")
            command(["set", "video-rotate", String(rotation)])
            windowModes.updateMediaAspect(self)
            broadcastSharedSettings()
        }
    }
    @Published var dolbyVisionMapping = UserDefaults.standard.object(forKey: "dolbyVisionMapping") as? Bool ?? true {
        didSet { UserDefaults.standard.set(dolbyVisionMapping, forKey: "dolbyVisionMapping"); scheduleApply(); broadcastSharedSettings() }
    }
    @Published var brightness = preference("brightness", default: 0, range: -100...100) { didSet { setPictureValue("brightness", brightness); broadcastSharedSettings() } }
    @Published var contrast = preference("contrast", default: 0, range: -100...100) { didSet { setPictureValue("contrast", contrast); broadcastSharedSettings() } }
    @Published var saturation = preference("saturation", default: 0, range: -100...100) { didSet { setPictureValue("saturation", saturation); broadcastSharedSettings() } }
    @Published var gamma = preference("gamma", default: 0, range: -100...100) { didSet { setPictureValue("gamma", gamma); broadcastSharedSettings() } }
    @Published var hue = preference("hue", default: 0, range: -100...100) { didSet { setPictureValue("hue", hue); broadcastSharedSettings() } }
    @Published var colorProfile = UserDefaults.standard.string(forKey: "colorProfile") ?? "auto" {
        didSet { UserDefaults.standard.set(colorProfile, forKey: "colorProfile"); applyColorProfile(); broadcastSharedSettings() }
    }

    @Published var chromeTheme = UserDefaults.standard.string(forKey: "chromeTheme") ?? "dark" {
        didSet {
            UserDefaults.standard.set(chromeTheme, forKey: "chromeTheme")
            syncLuminanceSampling()
            applyMiniWindowAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var adaptiveLightGlass = false {
        didSet {
            if oldValue != adaptiveLightGlass {
                applyMiniWindowAppearance()
            }
        }
    }

    var effectiveChromeColorScheme: ColorScheme? {
        switch chromeTheme {
        case "system":
            return nil
        case "light":
            return .light
        case "adaptive":
            return (loaded && adaptiveLightGlass) ? .light : .dark
        default:
            return .dark
        }
    }

    /// The main SwiftUI Window uses preferredColorScheme. Only the separately
    /// hosted AppKit mini panel needs an explicit native appearance fallback.
    func applyMiniWindowAppearance() {
        let appearance = effectiveChromeColorScheme.flatMap {
            NSAppearance(named: $0 == .light ? .aqua : .darkAqua)
        }
        windowModes.applyAppearance(appearance)
    }

    @Published var colorProfileStatus = "Automatic · source metadata"
    var colorProfileTask: Task<Void, Never>?
    var lastDecoderOption = ""
    var folderTask: Task<Void, Never>?
    var folderScanID = 0
    @Published var folderQueueStatus = ""
    @Published var queueSort = UserDefaults.standard.string(forKey: "queueSort") ?? "custom" {
        didSet { defaults.set(queueSort, forKey: "queueSort"); synchronizeQueueOrder(); broadcastSharedSettings() }
    }
    @Published var queueDetailed = UserDefaults.standard.bool(forKey: "queueDetailed") {
        didSet { defaults.set(queueDetailed, forKey: "queueDetailed"); broadcastSharedSettings() }
    }
    var customQueueOrder: [Int64] = []
    var browserQueuePathOrder: [String] = []
    var pendingPlayNextPaths: [String] = []
    var queueDates: [Int64: Date] = [:]
    var queueDateTask: Task<Void, Never>?
    var queueMembership = ""
    var queueDateMembership = ""
    var queueOrderRequest = ""
    private var volumeAdjustedAt = 0.0

    @Published var fullScreen = false { didSet { menuState.sync(from: self); updateTelemetryDemand() } }
    @Published var showVideoInfo = UserDefaults.standard.object(forKey: "showVideoInfo") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showVideoInfo, forKey: "showVideoInfo")
            updateTelemetryDemand()
            menuState.sync(from: self)
            broadcastSharedSettings()
        }
    }
    @Published var showSummaryCard: Bool = {
        if let saved = UserDefaults.standard.object(forKey: "showSummaryCard") as? Bool {
            return saved
        }
        return UserDefaults.standard.string(forKey: "videoInfoMode") == "full"
    }() {
        didSet {
            UserDefaults.standard.set(showSummaryCard, forKey: "showSummaryCard")
            menuState.sync(from: self)
            broadcastSharedSettings()
        }
    }
    var hasAnyHUDCard: Bool { showVideoInfo || showSummaryCard }
    weak var window: NSWindow?
    weak var mainVideoHost: NSView?
    func toggleFullScreen() { windowModes.toggleFullScreen(self) }

    @Published var srStatus = "Off"
    @Published var fiStatus = "Off"
    @Published var error = ""
    @Published var recent: [String] { didSet { menuState.sync(from: self) } }
    @Published var audioTracks: [MediaTrack] = []
    @Published var subtitles: [MediaTrack] = []
    @Published var audioID = "no"
    let playbackPreferences = PlaybackPreferences()
    let playbackGeometry = PlaybackGeometry()
    @Published var deinterlaceMode: String = {
        let saved = UserDefaults.standard.string(forKey: "deinterlaceMode") ?? "no"
        return ["no", "auto", "yes"].contains(saved) ? saved : "no"
    }() {
        didSet { applyDeinterlace(); broadcastSharedSettings() }
    }
    var lastDeinterlaceMode = ""
    @Published var subtitleID = "no"
    @Published var secondarySubtitleID = "no"
    @Published var liveCaptionPlacement = "off"
    @Published var autoLoadExternalSubtitles = UserDefaults.standard.object(forKey: "autoLoadExternalSubtitles") as? Bool ?? true {
        didSet { defaults.set(autoLoadExternalSubtitles, forKey: "autoLoadExternalSubtitles"); broadcastSharedSettings() }
    }
    @Published var subtitleBorderStyle = UserDefaults.standard.string(forKey: "subtitleBorderStyle") ?? "outline" {
        didSet {
            defaults.set(subtitleBorderStyle, forKey: "subtitleBorderStyle")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var subtitleOutlineSize = UserDefaults.standard.string(forKey: "subtitleOutlineSize") ?? "standard" {
        didSet {
            defaults.set(subtitleOutlineSize, forKey: "subtitleOutlineSize")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var secondarySubtitlePosition = UserDefaults.standard.string(forKey: "secondarySubtitlePosition") ?? "below" {
        didSet {
            defaults.set(secondarySubtitlePosition, forKey: "secondarySubtitlePosition")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var bilingualSubtitleSpacing = UserDefaults.standard.string(forKey: "bilingualSubtitleSpacing") ?? "compact" {
        didSet {
            defaults.set(bilingualSubtitleSpacing, forKey: "bilingualSubtitleSpacing")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var subtitleFontSize = preference("subtitleFontSize", default: 38, range: 18...96) {
        didSet {
            defaults.set(subtitleFontSize, forKey: "subtitleFontSize")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var subtitleColor = UserDefaults.standard.string(forKey: "subtitleColor") ?? "#FFFFFFFF" {
        didSet {
            defaults.set(subtitleColor, forKey: "subtitleColor")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var secondarySubtitleFontSize = preference("secondarySubtitleFontSize", default: 32, range: 18...96) {
        didSet {
            defaults.set(secondarySubtitleFontSize, forKey: "secondarySubtitleFontSize")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var secondarySubtitleColor = UserDefaults.standard.string(forKey: "secondarySubtitleColor") ?? "#FFFFFFFF" {
        didSet {
            defaults.set(secondarySubtitleColor, forKey: "secondarySubtitleColor")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var subtitleFont = UserDefaults.standard.string(forKey: "subtitleFont") ?? "sans-serif" {
        didSet {
            defaults.set(subtitleFont, forKey: "subtitleFont")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var subtitleOverrideASS = UserDefaults.standard.object(forKey: "subtitleOverrideASS") as? Bool ?? true {
        didSet {
            defaults.set(subtitleOverrideASS, forKey: "subtitleOverrideASS")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var subtitleHDRPeakMode = UserDefaults.standard.string(forKey: "subtitleHDRPeakMode") ?? "200" {
        didSet {
            defaults.set(subtitleHDRPeakMode, forKey: "subtitleHDRPeakMode")
            applySubtitleAppearance()
            broadcastSharedSettings()
        }
    }
    @Published var animeClassificationOverride: PlayerEnhancementPlanner.AnimeClassificationOverride = .auto
    @Published private(set) var detectedAnimeResult: PlayerEnhancementPlanner.AnimeDetectionResult = .none
    private var contentTypeAnalysisTask: Task<Void, Never>?
    private var contentTypeAnalysisPath: String = ""
    private var contentTypeNFO: PlayerEnhancementPlanner.NFOAnimeSignals?
    private var contentTypeVisualScore: Double?
    private var visualScoreCache: [String: Double] = [:]

    var sourceBitDepth: Int {
        let pf = ((source["pixelformat"] as? String) ?? "").lowercased()
        let hw = ((source["hw-subformat"] as? String) ?? "").lowercased()
        let combined = pf + " " + hw
        if combined.contains("p012") || combined.contains("12") { return 12 }
        if combined.contains("p010") || combined.contains("p016") || combined.contains("10") || combined.contains("16") || combined.contains("x420") { return 10 }
        return 8
    }

    func animeOverrideScopeKey(for mediaPath: String) -> String {
        guard !mediaPath.isEmpty else { return "" }
        if mediaPath.hasPrefix("/") {
            return URL(fileURLWithPath: mediaPath).deletingLastPathComponent().standardizedFileURL.path
        }
        return mediaPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? mediaPath
    }

    func setAnimeClassificationOverride(_ mode: PlayerEnhancementPlanner.AnimeClassificationOverride) {
        animeClassificationOverride = mode
        if !path.isEmpty {
            playbackMemory.setAnimeOverride(mode.rawValue, forScope: animeOverrideScopeKey(for: path))
        }
        lastAutoProfileKey = ""
        applyAutoEnhancementProfileIfNeeded()
        apply()
    }
    @Published var captionLanguage = UserDefaults.standard.string(forKey: "captionLanguage") ?? "en-US" {
        didSet { defaults.set(captionLanguage, forKey: "captionLanguage"); updateLiveCaptions(); broadcastSharedSettings() }
    }
    @Published var captionTranslationTarget = UserDefaults.standard.string(forKey: "captionTranslationTarget") ?? "off" {
        didSet { defaults.set(captionTranslationTarget, forKey: "captionTranslationTarget"); updateLiveCaptions(); broadcastSharedSettings() }
    }
    func showSystemPlaybackLimitation() {
        osd.show("This feature requires mpv playback. Return to mpv in Picture & Color.", symbol: "info.circle")
    }
    @Published var fallback = false
    @Published var recordingMetrics = false { didSet { menuState.sync(from: self) } }
    let diagnostics = PlayerDiagnosticsState()
    var recordedMetricsSamples: Int {
        get { diagnostics.samples }
        set { if diagnostics.samples != newValue { diagnostics.samples = newValue } }
    }
    @Published var lastMetricsURL: URL? { didSet { menuState.sync(from: self) } }
    var metricsStatus: String {
        get { diagnostics.status }
        set { if diagnostics.status != newValue { diagnostics.status = newValue } }
    }
    @Published var enhancementWarming = false
    weak var videoView: VideoView?
    var onCanvasSingleClick: (() -> Void)?
    var onMiniCanvasSingleClick: (() -> Void)?
    private var openedLaunchInput = false
    var session: MPVSession?
    private var lastPlan = ""
    private var shaderFailed = false
    private var unverifiedSamples = 0
    private var pendingOpen: (URL, Bool)?
    private var pendingQueue: ([URL], Bool)?
    let playbackMemory = PlaybackMemory()
    var localMemoryContext: (path: String, stamp: PlaybackFileStamp)?
    private var pendingRestoredExternalSubtitles: (path: String, primary: String?, secondary: String?)?
    private var localPreparationTask: Task<Void, Never>?
    var subtitleDiscoveryTask: Task<Void, Never>?
    var playbackMemoryGeneration: UInt64 = 0
    private let skipResumeLock = NSLock()
    nonisolated(unsafe) private var _skipResumePath: String?
    private var skipResumePath: String? {
        get { skipResumeLock.lock(); defer { skipResumeLock.unlock() }; return _skipResumePath }
        set { skipResumeLock.lock(); _skipResumePath = newValue; skipResumeLock.unlock() }
    }
    private var badSamples = 0
    private var previousDrops = 0.0
    private var settledSamples = 0
    var rifePerformance = RIFEPerformancePolicy()
    private var lastPerformanceState: [String: String] = [:]
    private var lastSave = 0.0
    private var lastSystemActivityKey = ""
    private var fileEpoch = ""
    private let defaults = UserDefaults.standard
    nonisolated(unsafe) private var menuObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var sharedSettingsObserver: NSObjectProtocol?
    private var isApplyingSyncedSettings = false
    private var configureTask: Task<Void, Never>?
    private var applyTask: Task<Void, Never>?
    nonisolated(unsafe) private var keyMonitor: Any?
    lazy var keyboardFocus = PlayerKeyboardFocus(model: self)

    func broadcastSharedSettings() {
        guard preferencesReady, !isApplyingSyncedSettings else { return }
        NotificationCenter.default.post(name: .lumaSharedSettingsDidChange, object: self)
    }

    private func reloadSharedSettingsFromDefaults() {
        guard preferencesReady, !isApplyingSyncedSettings else { return }
        isApplyingSyncedSettings = true
        defer { isApplyingSyncedSettings = false }

        var enhancementChanged = false
        let nextMaster = defaults.object(forKey: "master") as? Bool ?? true
        if master != nextMaster { master = nextMaster; enhancementChanged = true }
        let nextSR = PlayerEnhancementPlanner.normalizedSRMode(defaults.string(forKey: "sr") ?? "fsrcnnx_metal8")
        if sr != nextSR { sr = nextSR; enhancementChanged = true }
        let nextFI = defaults.string(forKey: "fi") ?? "apple"
        if fi != nextFI { fi = nextFI; enhancementChanged = true }
        let nextTier = defaults.string(forKey: "tier") ?? "fast"
        if tier != nextTier { tier = nextTier; enhancementChanged = true }
        let nextFPS: Int = {
            guard defaults.object(forKey: "fps") != nil else { return 0 }
            let v = defaults.integer(forKey: "fps")
            return [0, 4, 48, 60].contains(v) ? v : 0
        }()
        if targetFPS != nextFPS { targetFPS = nextFPS; enhancementChanged = true }
        let nextAppleFactor: Int = {
            guard defaults.object(forKey: "appleFIFactor") != nil else { return 2 }
            let v = defaults.integer(forKey: "appleFIFactor")
            return [2, 4].contains(v) ? v : 2
        }()
        if appleFIFactor != nextAppleFactor { appleFIFactor = nextAppleFactor; enhancementChanged = true }
        let nextAppleQuality: String = {
            let v = defaults.string(forKey: "appleFIQuality") ?? "normal"
            return ["normal", "quality"].contains(v) ? v : "normal"
        }()
        if appleFIQuality != nextAppleQuality { appleFIQuality = nextAppleQuality; enhancementChanged = true }
        let nextAutomatic = defaults.object(forKey: "automatic") as? Bool ?? true
        if automatic != nextAutomatic { automatic = nextAutomatic; enhancementChanged = true }
        fiManualSelectionPinned = defaults.bool(forKey: "fiManualSelectionPinned")
        let nextAutoProfile = defaults.bool(forKey: "autoEnhancementProfile")
        if autoEnhancementProfile != nextAutoProfile { autoEnhancementProfile = nextAutoProfile }
        let nextSRScale = preference("srMinimumScale", default: 1.3, range: 1.05...2.0)
        if srMinimumScale != nextSRScale { srMinimumScale = nextSRScale; enhancementChanged = true }
        let nextDynamicSR = defaults.object(forKey: "dynamicSRScale") as? Bool ?? true
        if dynamicSRScale != nextDynamicSR { dynamicSRScale = nextDynamicSR; enhancementChanged = true }
        let nextSRMaxH = preference("srMaximumHeight", default: 0, range: 0...4320)
        if srMaximumHeight != nextSRMaxH { srMaximumHeight = nextSRMaxH; enhancementChanged = true }
        let nextFIMaxFPS = preference("fiMaximumFPS", default: 30, range: 24...60)
        if fiMaximumFPS != nextFIMaxFPS { fiMaximumFPS = nextFIMaxFPS; enhancementChanged = true }
        let nextFIMaxH = preference("fiMaximumHeight", default: 0, range: 0...4320)
        if fiMaximumHeight != nextFIMaxH { fiMaximumHeight = nextFIMaxH; enhancementChanged = true }
        let nextAnimeDecimate = defaults.bool(forKey: "animeAdaptiveDecimation")
        if animeAdaptiveDecimation != nextAnimeDecimate { animeAdaptiveDecimation = nextAnimeDecimate; enhancementChanged = true }
        let nextRifeDRBAMode = defaults.string(forKey: "rifeDRBAMode") ?? (defaults.bool(forKey: "rifeAnimeDRBA") ? "on" : "auto")
        if ["auto", "on", "off"].contains(nextRifeDRBAMode), rifeDRBAMode != nextRifeDRBAMode { rifeDRBAMode = nextRifeDRBAMode; enhancementChanged = true }
        let nextAutoDownsample = defaults.bool(forKey: "autoDownsampleLowEffectiveSource")
        if autoDownsampleLowEffectiveSource != nextAutoDownsample { autoDownsampleLowEffectiveSource = nextAutoDownsample; enhancementChanged = true }
        if enhancementChanged { configure() }

        let nextAutoHDR = defaults.object(forKey: "automaticSystemHDR") as? Bool ?? true
        if automaticSystemHDR != nextAutoHDR { automaticSystemHDR = nextAutoHDR }
        let nextEDRScale = preference("mpvEDRHeadroomScale", default: 1.0, range: 0.5...1.0)
        if abs(mpvEDRHeadroomScale - nextEDRScale) > 0.001 { mpvEDRHeadroomScale = nextEDRScale }
        let nextSDREDRBoost = defaults.bool(forKey: "sdrEDRHighlightBoost")
        if sdrEDRHighlightBoost != nextSDREDRBoost { sdrEDRHighlightBoost = nextSDREDRBoost }
        let nextSDREDREngine = defaults.string(forKey: "sdrEDRBoostEngine") ?? "neural"
        if ["neural", "shader"].contains(nextSDREDREngine), sdrEDRBoostEngine != nextSDREDREngine { sdrEDRBoostEngine = nextSDREDREngine }
        let nextSDREDRStrength = preference("sdrEDRBoostStrength", default: 1.0, range: 0.4...1.4)
        if abs(sdrEDRBoostStrength - nextSDREDRStrength) > 0.001 { sdrEDRBoostStrength = nextSDREDRStrength }
        let nextSDREDRRefWhite = preference("sdrEDRReferenceWhiteNits", default: 150.0, range: 100.0...220.0)
        if abs(sdrEDRReferenceWhiteNits - nextSDREDRRefWhite) > 0.5 { sdrEDRReferenceWhiteNits = nextSDREDRRefWhite }
        let nextTone = defaults.string(forKey: "mpvToneMapping") ?? "spline"
        if mpvToneMapping != nextTone { mpvToneMapping = nextTone }
        let nextGamut = defaults.string(forKey: "mpvGamutMapping") ?? "perceptual"
        if mpvGamutMapping != nextGamut { mpvGamutMapping = nextGamut }
        let nextDeband = defaults.bool(forKey: "mpvDebandEnabled")
        if mpvDebandEnabled != nextDeband { mpvDebandEnabled = nextDeband }
        let nextRenderer = defaults.string(forKey: "videoRendererBackend") ?? "gpu-next-metal"
        if ["gpu-next-metal", "opengl"].contains(nextRenderer), videoRendererBackend != nextRenderer { videoRendererBackend = nextRenderer }
        if let nextShortcuts = defaults.dictionary(forKey: "customShortcuts") as? [String: String], customShortcuts != nextShortcuts {
            customShortcuts = nextShortcuts
        }
        let nextRemNet = defaults.object(forKey: "rememberNetworkProgress") as? Bool ?? true
        if rememberNetworkProgress != nextRemNet { rememberNetworkProgress = nextRemNet }
        let nextCache = NetworkCachePolicy(rawValue: defaults.string(forKey: "networkCachePolicy") ?? "") ?? .balanced
        if networkCachePolicy != nextCache { networkCachePolicy = nextCache }
        let nextShot = defaults.string(forKey: "screenshotFolder") ?? ""
        if screenshotFolder != nextShot { screenshotFolder = nextShot }
        let nextSeek = preference("seekSeconds", default: 5, range: 1...120)
        if seekSeconds != nextSeek { seekSeconds = nextSeek }
        let nextLongSeek = preference("longSeekSeconds", default: 30, range: 1...600)
        if longSeekSeconds != nextLongSeek { longSeekSeconds = nextLongSeek }
        let nextHideDelay = preference("controlsHideDelay", default: 3, range: 1...15)
        if controlsHideDelay != nextHideDelay { controlsHideDelay = nextHideDelay }
        let nextVolStep = preference("volumeStep", default: 5, range: 1...20)
        if volumeStep != nextVolStep { volumeStep = nextVolStep }
        let nextDbl = defaults.string(forKey: "doubleClickAction") ?? "fullscreen"
        if doubleClickAction != nextDbl { doubleClickAction = nextDbl }
        let nextPiPMode = defaults.string(forKey: "pipMode") ?? "mini"
        if pipMode != nextPiPMode { pipMode = nextPiPMode }
        let nextMiniTop = defaults.object(forKey: "miniAlwaysOnTop") as? Bool ?? true
        if miniAlwaysOnTop != nextMiniTop { miniAlwaysOnTop = nextMiniTop }
        let nextMiniSpaces = defaults.object(forKey: "miniAllSpaces") as? Bool ?? true
        if miniAllSpaces != nextMiniSpaces { miniAllSpaces = nextMiniSpaces }
        let nextRemSel = defaults.object(forKey: "rememberMediaSelections") as? Bool ?? true
        if rememberMediaSelections != nextRemSel { rememberMediaSelections = nextRemSel }
        let nextResume = defaults.object(forKey: "resumePlayback") as? Bool ?? true
        if resumePlayback != nextResume { resumePlayback = nextResume }
        let nextAutoHide = defaults.object(forKey: "autoHideControls") as? Bool ?? true
        if autoHideControls != nextAutoHide { autoHideControls = nextAutoHide }
        let nextPreview = defaults.object(forKey: "showTimelinePreview") as? Bool ?? true
        if showTimelinePreview != nextPreview { showTimelinePreview = nextPreview }
        let nextRepeat = defaults.string(forKey: "repeatMode") ?? "off"
        if repeatMode != nextRepeat { repeatMode = nextRepeat }
        let nextAutoQueue = defaults.bool(forKey: "autoQueueFolder")
        if autoQueueFolder != nextAutoQueue { autoQueueFolder = nextAutoQueue }
        let nextDecoder = defaults.string(forKey: "decoder") ?? "no"
        if decoder != nextDecoder { decoder = nextDecoder }
        let nextRot = defaults.integer(forKey: "videoRotation")
        if rotation != nextRot { rotation = nextRot }
        let nextDoVi = defaults.object(forKey: "dolbyVisionMapping") as? Bool ?? true
        if dolbyVisionMapping != nextDoVi { dolbyVisionMapping = nextDoVi }
        let nextBright = preference("brightness", default: 0, range: -100...100)
        if brightness != nextBright { brightness = nextBright }
        let nextContrast = preference("contrast", default: 0, range: -100...100)
        if contrast != nextContrast { contrast = nextContrast }
        let nextAudioOn = defaults.object(forKey: "audioEnhanceEnabled") as? Bool ?? true
        var audioChanged = false
        if audioEnhanceEnabled != nextAudioOn { audioEnhanceEnabled = nextAudioOn; audioChanged = true }
        let nextAudioPreset = defaults.string(forKey: "audioPreset") ?? "off"
        if audioPreset != nextAudioPreset { audioPreset = nextAudioPreset; audioChanged = true }
        let nextVoice = preference("audioVoiceClarity", default: 0.0, range: 0.0...1.0)
        if abs(audioVoiceClarity - nextVoice) > 0.001 { audioVoiceClarity = nextVoice; audioChanged = true }
        let nextLoud = defaults.bool(forKey: "audioLoudnessNorm")
        if audioLoudnessNorm != nextLoud { audioLoudnessNorm = nextLoud; audioChanged = true }
        let nextNight = defaults.bool(forKey: "audioNightMode")
        if audioNightMode != nextNight { audioNightMode = nextNight; audioChanged = true }
        let nextDenoise = defaults.bool(forKey: "audioDenoise")
        if audioDenoise != nextDenoise { audioDenoise = nextDenoise; audioChanged = true }
        let nextSpatial = preference("audioSpatialWidth", default: 0.0, range: 0.0...1.0)
        if abs(audioSpatialWidth - nextSpatial) > 0.001 { audioSpatialWidth = nextSpatial; audioChanged = true }
        let nextSpatialMode = defaults.string(forKey: "audioSpatialMode") ?? "auto"
        if audioSpatialMode != nextSpatialMode { audioSpatialMode = nextSpatialMode; audioChanged = true }
        let nextNativeSpatial = defaults.string(forKey: "nativeSpatialAudioMode") ?? "multichannel"
        if nativeSpatialAudioMode != nextNativeSpatial { nativeSpatialAudioMode = nextNativeSpatial; session?.setNativeSpatialAudioMode(nextNativeSpatial); audioChanged = true }
        let nextBass = preference("audioBassBoost", default: 0.0, range: -6.0...6.0)
        if abs(audioBassBoost - nextBass) > 0.05 { audioBassBoost = nextBass; audioChanged = true }
        let nextTreble = preference("audioTrebleBoost", default: 0.0, range: -6.0...6.0)
        if abs(audioTrebleBoost - nextTreble) > 0.05 { audioTrebleBoost = nextTreble; audioChanged = true }
        if audioChanged { applyAudioEnhancement() }
        let nextSat = preference("saturation", default: 0, range: -100...100)
        if saturation != nextSat { saturation = nextSat }
        let nextGamma = preference("gamma", default: 0, range: -100...100)
        if gamma != nextGamma { gamma = nextGamma }
        let nextHue = preference("hue", default: 0, range: -100...100)
        if hue != nextHue { hue = nextHue }
        let nextProfile = defaults.string(forKey: "colorProfile") ?? "auto"
        if colorProfile != nextProfile { colorProfile = nextProfile }
        let nextTheme = defaults.string(forKey: "chromeTheme") ?? "dark"
        if chromeTheme != nextTheme { chromeTheme = nextTheme }
        let nextSort = defaults.string(forKey: "queueSort") ?? "custom"
        if queueSort != nextSort { queueSort = nextSort }
        let nextDetailed = defaults.bool(forKey: "queueDetailed")
        if queueDetailed != nextDetailed { queueDetailed = nextDetailed }
        let nextVideoInfo = defaults.object(forKey: "showVideoInfo") as? Bool ?? true
        if showVideoInfo != nextVideoInfo { showVideoInfo = nextVideoInfo }
        let nextSummary = defaults.object(forKey: "showSummaryCard") as? Bool ?? false
        if showSummaryCard != nextSummary { showSummaryCard = nextSummary }
        let nextDeint = defaults.string(forKey: "deinterlaceMode") ?? "no"
        if deinterlaceMode != nextDeint { deinterlaceMode = nextDeint }
        let nextAutoSub = defaults.object(forKey: "autoLoadExternalSubtitles") as? Bool ?? true
        if autoLoadExternalSubtitles != nextAutoSub { autoLoadExternalSubtitles = nextAutoSub }
        let nextSubBorder = defaults.string(forKey: "subtitleBorderStyle") ?? "outline"
        if subtitleBorderStyle != nextSubBorder { subtitleBorderStyle = nextSubBorder }
        let nextSubOutline = defaults.string(forKey: "subtitleOutlineSize") ?? "standard"
        if subtitleOutlineSize != nextSubOutline { subtitleOutlineSize = nextSubOutline }
        let nextSecPos = defaults.string(forKey: "secondarySubtitlePosition") ?? "below"
        if secondarySubtitlePosition != nextSecPos { secondarySubtitlePosition = nextSecPos }
        let nextBilingual = defaults.string(forKey: "bilingualSubtitleSpacing") ?? "compact"
        if bilingualSubtitleSpacing != nextBilingual { bilingualSubtitleSpacing = nextBilingual }
        let nextSubSize = preference("subtitleFontSize", default: 38, range: 18...96)
        if subtitleFontSize != nextSubSize { subtitleFontSize = nextSubSize }
        let nextSubColor = defaults.string(forKey: "subtitleColor") ?? "#FFFFFFFF"
        if subtitleColor != nextSubColor { subtitleColor = nextSubColor }
        let nextSecSize = preference("secondarySubtitleFontSize", default: 32, range: 18...96)
        if secondarySubtitleFontSize != nextSecSize { secondarySubtitleFontSize = nextSecSize }
        let nextSecColor = defaults.string(forKey: "secondarySubtitleColor") ?? "#FFFFFFFF"
        if secondarySubtitleColor != nextSecColor { secondarySubtitleColor = nextSecColor }
        let nextSubFont = defaults.string(forKey: "subtitleFont") ?? "sans-serif"
        if subtitleFont != nextSubFont { subtitleFont = nextSubFont }
        let nextOverrideASS = defaults.object(forKey: "subtitleOverrideASS") as? Bool ?? true
        if subtitleOverrideASS != nextOverrideASS { subtitleOverrideASS = nextOverrideASS }
        let nextSubHDRPeak = defaults.string(forKey: "subtitleHDRPeakMode") ?? "200"
        if subtitleHDRPeakMode != nextSubHDRPeak { subtitleHDRPeakMode = nextSubHDRPeak }
        let nextCaptionLang = defaults.string(forKey: "captionLanguage") ?? "en-US"
        if captionLanguage != nextCaptionLang { captionLanguage = nextCaptionLang }
        let nextCaptionTrans = defaults.string(forKey: "captionTranslationTarget") ?? "off"
        if captionTranslationTarget != nextCaptionTrans { captionTranslationTarget = nextCaptionTrans }
        let nextDetectIntroOutro = defaults.object(forKey: "detectIntroOutro") as? Bool ?? true
        if detectIntroOutro != nextDetectIntroOutro { detectIntroOutro = nextDetectIntroOutro }
        let nextAutoSkipIntro = defaults.bool(forKey: "autoSkipIntro")
        if autoSkipIntro != nextAutoSkipIntro { autoSkipIntro = nextAutoSkipIntro }
        let nextAutoSkipOutro = defaults.bool(forKey: "autoSkipOutro")
        if autoSkipOutro != nextAutoSkipOutro { autoSkipOutro = nextAutoSkipOutro }
        let nextAutoDetectChapters = defaults.bool(forKey: "autoDetectChapters")
        if autoDetectChapters != nextAutoDetectChapters { autoDetectChapters = nextAutoDetectChapters }
        let nextChapterEngine = defaults.string(forKey: "chapterAnalysisEngine") ?? ChapterAnalysisEngineMode.native.rawValue
        if chapterAnalysisEngine != nextChapterEngine { chapterAnalysisEngine = nextChapterEngine }
        let nextAccuracy = defaults.string(forKey: "analysisAccuracy") ?? AnalysisAccuracyMode.balanced.rawValue
        if analysisAccuracy != nextAccuracy { analysisAccuracy = nextAccuracy }
        let nextOutputLang = defaults.string(forKey: "analysisOutputLanguage") ?? AnalysisOutputLanguage.auto.rawValue
        if analysisOutputLanguage != nextOutputLang { analysisOutputLanguage = nextOutputLang }
        let nextVLMEndpoint = defaults.string(forKey: "chapterVLMEndpoint") ?? LocalVLMClient.defaultEndpoint
        if chapterVLMEndpoint != nextVLMEndpoint { chapterVLMEndpoint = nextVLMEndpoint }
        let nextVLMModelName = defaults.string(forKey: "chapterVLMModelName") ?? LocalVLMClient.defaultModelName
        if chapterVLMModelName != nextVLMModelName { chapterVLMModelName = nextVLMModelName }
        let nextVLMPath = defaults.string(forKey: "chapterVLMModelPath") ?? ChapterAnalysisEngine.defaultVLMModelPath
        if chapterVLMModelPath != nextVLMPath { chapterVLMModelPath = nextVLMPath }
        let nextShowDetected = defaults.object(forKey: "showDetectedChapters") as? Bool ?? true
        if showDetectedChapters != nextShowDetected { showDetectedChapters = nextShowDetected }
        let nextRecent = (defaults.stringArray(forKey: "recent") ?? []).filter { $0.hasPrefix("/") }
        if recent != nextRecent { recent = nextRecent }
        let nextYtdlpMaxH = defaults.integer(forKey: "ytdlpMaxHeight")
        if ytdlpMaxHeight != nextYtdlpMaxH { ytdlpMaxHeight = nextYtdlpMaxH }
        let nextYtdlpCookies = defaults.string(forKey: "ytdlpBrowserCookies") ?? "none"
        if ytdlpBrowserCookies != nextYtdlpCookies { ytdlpBrowserCookies = nextYtdlpCookies }
        let nextRecentStreams = defaults.stringArray(forKey: "recentStreamURLs") ?? []
        if recentStreamURLs != nextRecentStreams { recentStreamURLs = nextRecentStreams }
    }

    init() {
        // Retire the unstable presenter, including previously persisted opt-in.
        // IIVE_EXPERIMENTAL_EDR is deliberately no longer read by the application.
        UserDefaults.standard.removeObject(forKey: "experimentalEDRPresenter")
        sr = PlayerEnhancementPlanner.normalizedSRMode(defaults.string(forKey: "sr") ?? "fsrcnnx_metal8")
        fi = defaults.string(forKey: "fi") ?? "apple"
        tier = defaults.string(forKey: "tier") ?? "fast"
        if defaults.object(forKey: "fps") == nil {
            targetFPS = 0
        } else {
            let savedFPS = defaults.integer(forKey: "fps")
            targetFPS = [0, 4, 48, 60].contains(savedFPS) ? savedFPS : 0
        }
        if defaults.object(forKey: "appleFIFactor") == nil {
            appleFIFactor = 2
        } else {
            let savedFactor = defaults.integer(forKey: "appleFIFactor")
            appleFIFactor = [2, 4].contains(savedFactor) ? savedFactor : 2
        }
        let savedAppleQuality = defaults.string(forKey: "appleFIQuality") ?? "normal"
        let normalizedAppleQuality = ["normal", "quality"].contains(savedAppleQuality) ? savedAppleQuality : "normal"
        appleFIQuality = normalizedAppleQuality
        if savedAppleQuality != normalizedAppleQuality { defaults.set(normalizedAppleQuality, forKey: "appleFIQuality") }
        automatic = defaults.object(forKey: "automatic") as? Bool ?? true
        recent = (defaults.stringArray(forKey: "recent") ?? []).filter { $0.hasPrefix("/") }
        defaults.set(recent, forKey: "recent")
        master = defaults.object(forKey: "master") as? Bool ?? true
        volume = defaults.object(forKey: "volume") as? Double ?? 50
        if let value = argument("--fps") {
            let lower = value.lowercased()
            if lower == "auto" || lower == "2x" { targetFPS = 0 }
            else if lower == "4x" { targetFPS = 4 }
            else if let fps = Int(value), [0, 4, 48, 60].contains(fps) { targetFPS = fps }
        }
        if let value = argument("--apple-fi-factor") {
            let lower = value.lowercased()
            if lower == "4" || lower == "4x" { appleFIFactor = 4 }
            else if lower == "2" || lower == "2x" { appleFIFactor = 2 }
        }
        if let value = argument("--apple-fi-quality") {
            let lower = value.lowercased()
            if lower == "quality" { appleFIQuality = "quality" }
            else if lower == "normal" || lower == "low_latency" { appleFIQuality = "normal" }
        }
        if let value = argument("--tier"), ["fast", "balanced", "hq"].contains(value) { tier = value }
        if let value = argument("--sr"), ["off", "fsrcnnx8", "fsrcnnx16", "fsrcnnx_metal8", "fsrcnnx_metal16", "apple", "metalfx", "anime_neural", "anime_fidelity", "anime_restoration", "anime_lineart"].contains(value) { sr = PlayerEnhancementPlanner.normalizedSRMode(value) }
        if let value = argument("--fi"), ["off", "rife", "apple"].contains(value) { fi = value; fiManualSelectionPinned = true }
        if let value = argument("--renderer"), ["opengl", "gpu-next-metal"].contains(value) { videoRendererBackend = value }
        preferencesReady = true
        menuState.sync(from: self)
        nowPlaying.bind(to: self)
        let center = NotificationCenter.default
        menuObservers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.menuTrackingDepth += 1
                }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.menuTrackingDepth = max(0, self.menuTrackingDepth - 1)
                }
            },
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDisplayOrWakeChange(reason: "screen-params")
                }
            },
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { [weak self] note in
                let senderID = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated {
                    guard let self, let senderID else { return }
                    let matchesMain = self.window.map { ObjectIdentifier($0) == senderID } ?? false
                    let matchesVideo = self.videoView?.window.map { ObjectIdentifier($0) == senderID } ?? false
                    guard matchesMain || matchesVideo else { return }
                    self.handleDisplayOrWakeChange(reason: "window-screen")
                }
            },
            center.addObserver(forName: NSWindow.didChangeBackingPropertiesNotification, object: nil, queue: .main) { [weak self] note in
                let senderID = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated {
                    guard let self, let senderID else { return }
                    let matchesMain = self.window.map { ObjectIdentifier($0) == senderID } ?? false
                    let matchesVideo = self.videoView?.window.map { ObjectIdentifier($0) == senderID } ?? false
                    guard matchesMain || matchesVideo else { return }
                    self.handleDisplayOrWakeChange(reason: "backing-props")
                }
            }
        ]
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.savePosition()
                    self.rifePerformance.suspend()
                }
            },
            wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDisplayOrWakeChange(reason: "system-wake")
                }
            },
            wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDisplayOrWakeChange(reason: "screen-wake")
                }
            }
        ]
        sharedSettingsObserver = center.addObserver(forName: .lumaSharedSettingsDidChange, object: nil, queue: .main) { [weak self] note in
            let senderID = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated {
                guard let self, senderID != ObjectIdentifier(self) else { return }
                self.reloadSharedSettingsFromDefaults()
            }
        }
        _ = keyboardFocus
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                guard let self else { return false }
                if self.handleCustomShortcutEvent(event) { return true }
                return self.keyboardFocus.handle(event)
            }
            return handled ? nil : event
        }
    }

    private func handleDisplayOrWakeChange(reason: String) {
        // Force fresh EDR headroom, ICC/color profile, and ProMotion VRR cadence sync
        // across monitor switches or sleep/wake transitions without tripping AI fallback.
        lastEDRConfigKey = ""
        lastAppliedColorSignature = ""
        lastAppliedBaseColorSignature = ""
        lastAutoProfileKey = ""
        rifePerformance.suspend()
        settledSamples = 0
        badSamples = 0
        applyColorProfile()
        if loaded && hasMotionVideo && !systemHDRActive {
            applyAutoEnhancementProfileIfNeeded()
            apply()
            let effectiveFPS: Double = {
                if let vf = number("estimated-vf-fps"), vf.isFinite, vf >= 10.0, vf <= 240.0 { return vf }
                if let cf = number("container-fps"), cf.isFinite, cf >= 10.0, cf <= 240.0 { return cf * max(0.25, speed) }
                return 0
            }()
            videoView?.setPreferredContentFPS(effectiveFPS, paused: paused)
            videoView?.requestImmediateRedraw()
        }
    }

    deinit {
        for observer in menuObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if let sharedSettingsObserver { NotificationCenter.default.removeObserver(sharedSettingsObserver) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    private func flushDeferredSnapshot() {
        guard !isMenuTracking else { return }
        if let pending = deferredSnapshot {
            deferredSnapshot = nil
            receive(pending)
        } else {
            menuState.sync(from: self)
        }
    }
    func argument(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    func attach(_ view: VideoView) {
        if session != nil {
            if videoView === view { return }
            shutdown()
        }
        videoView = view
        view.contextMenuProvider = { [weak self] in
            // AppKit requests menus on its main thread. Keep the non-Sendable
            // NSMenu inside this synchronous callback, not an actor return value.
            var menu: NSMenu?
            MainActor.assumeIsolated { menu = self?.frameActions.menu() }
            return menu
        }
        view.onSingleClick = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.miniPlayer { self.onMiniCanvasSingleClick?() }
                else { self.onCanvasSingleClick?() }
            }
        }
        view.onDoubleClick = { [weak self] in
            MainActor.assumeIsolated {
                self?.handleDoubleClick()
            }
        }
        view.onScrollVolume = { [weak self] delta in
            MainActor.assumeIsolated {
                guard let self else { return }
                let next = min(100, max(0, self.volume + delta))
                self.setVolume(next, showOSD: true)
            }
        }
        view.onScrollSeek = { [weak self] deltaSeconds in
            MainActor.assumeIsolated {
                guard let self, self.loaded, self.mediaSeekable, self.duration > 0 else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard now - self.lastScrollSeekAt >= 0.04 else { return }
                self.lastScrollSeekAt = now
                let step = max(-30.0, min(30.0, deltaSeconds))
                guard abs(step) >= 0.25 else { return }
                let target = min(self.duration, max(0, self.position + step))
                self.seek(target)
                self.osd.showSkip(delta: step)
            }
        }
        view.onMagnify = { [weak self] magnification in
            MainActor.assumeIsolated {
                guard let self, self.loaded, !self.windowTransition else { return }
                if magnification > 0 {
                    if self.miniPlayer {
                        self.toggleMiniPlayer()
                    } else if !self.fullScreen {
                        self.toggleFullScreen()
                    }
                } else if magnification < 0 {
                    if self.fullScreen {
                        self.toggleFullScreen()
                    } else if !self.miniPlayer, self.hasMotionVideo {
                        self.toggleMiniPlayer()
                    }
                }
            }
        }
        remoteNextRevision = 0
        session = MPVSession(view: view, preferredRenderer: videoRendererBackend)
        guard let session else { error = "Unable to initialize the playback renderer."; return }
        activeRendererBackend = session.activeRendererBackend
        session.onPrepareLocal = { [weak self, weak session] path, hook in
            guard let self, let session else { return }
            self.prepareLocalPlaybackOffMain(path, hook: hook, session: session)
        }
        session.onResolveNetwork = { [weak self, weak session] key, hook in
            MainActor.assumeIsolated { if let session { self?.resolveRemote(key, hook: hook, session: session) } }
        }
        session.onSnapshot = { [weak self] value in
            MainActor.assumeIsolated { self?.receive(value as? [String: Any] ?? [:]) }
        }
        updateTelemetryDemand()
        if let cliMetrics = session.activeMetricsPath(), !cliMetrics.isEmpty {
            let url = URL(fileURLWithPath: cliMetrics)
            lastMetricsURL = url
            recordingMetrics = true
            metricsStatus = "Recording to \(url.lastPathComponent)…"
        }
        command(["set", "volume", String(volume)])
        session.setNativeSpatialAudioMode(nativeSpatialAudioMode)
        session.configureTrackPreferences(playbackPreferences.trackOptions)
        session.selectPreferredAudioDevice(playbackPreferences.audioDevice)
        command(["set", "deinterlace", deinterlaceMode])
        lastDeinterlaceMode = deinterlaceMode
        applyRepeat()
        applyPictureSettings()
        applySubtitleAppearance()
        applyDecoder()
        applyMiniWindowAppearance()
        syncLuminanceSampling()
        if let pending = pendingRemote {
            pendingRemote = nil
            if pending.playNext { playNextRemoteBatch(pending.explicitItems ?? [pending.item], origin: pending.origin) }
            else { openRemote(pending.item, siblings: pending.siblings, origin: pending.origin, append: pending.append, explicitItems: pending.explicitItems) }
        }
        else if let pending = pendingNetwork { pendingNetwork = nil; openNetwork(pending.0, append: pending.1) }
        else if let pending = pendingQueue { pendingQueue = nil; openFiles(pending.0, append: pending.1) }
        else if let pending = pendingOpen { pendingOpen = nil; open(pending.0, resume: pending.1) }
        else if !openedLaunchInput, let input = argument("--input"), PlayerWindowRegistry.shared.consumeLaunchInput() { openedLaunchInput = true; open((try? NetworkMediaRequest.parse(input)) ?? URL(fileURLWithPath: input), resume: false) }
    }
    func reloadRendererInCurrentWindow() {
        guard let view = videoView, !systemHDRActive, !windowTransition else { return }
        guard videoRendererBackend != activeRendererBackend else { return }
        let wasLoaded = loaded
        let currentPath = path
        let currentPos = position
        let wasPaused = paused
        let currentSpeed = speed
        let localQueuePaths = queue.map(\.filename).filter { $0.hasPrefix("/") }
        savePosition()
        colorProfileTask?.cancel(); colorProfileTask = nil
        configureTask?.cancel(); configureTask = nil
        applyTask?.cancel(); applyTask = nil
        session?.shutdown()
        session = nil
        lastDecoderOption = ""
        lastPlan = ""
        fileEpoch = ""
        lastEDRConfigKey = ""
        lastAppliedColorSignature = ""
        lastAppliedBaseColorSignature = ""
        lastAppliedSubtitlePlan = nil
        cachedPlaylist = nil
        cachedChapters = nil
        loaded = false
        attach(view)
        guard session != nil else { return }
        osd.show("Renderer · \(activeRendererDescription)", symbol: activeRendererBackend == "gpu-next-metal" ? "sparkles.tv" : "square.stack.3d.up")
        guard wasLoaded, !currentPath.isEmpty else { return }
        if currentPath.hasPrefix("/") {
            let currentURL = URL(fileURLWithPath: currentPath)
            open(currentURL, resume: false, scanFolder: false)
            for itemPath in localQueuePaths where itemPath != currentPath {
                command(["loadfile", itemPath, "append"])
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for _ in 0..<40 {
                    try? await Task.sleep(for: .milliseconds(75))
                    if self.loaded && self.path == currentPath {
                        if currentPos.isFinite && currentPos > 0.5 {
                            self.command(["seek", String(currentPos), "absolute+exact"])
                        }
                        if abs(currentSpeed - 1.0) > 0.01 {
                            self.command(["set", "speed", String(currentSpeed)])
                        }
                        if wasPaused {
                            self.command(["set", "pause", "yes"])
                        }
                        return
                    }
                }
            }
        }
    }
    func command(_ args: [String]) {
        // A new explicit navigation operation supersedes the held seek target.
        let operation = args.first ?? ""
        if operation == "set", args.count >= 3, args[1] == "pause", args[2] == "no" { frameActions.textSession.close() }
        if systemHDRActive, args.count >= 2 {
            if operation == "set", args.count >= 3 {
                switch args[1] {
                case "pause": systemHDRPlayback.setPaused(args[2] == "yes"); return
                case "speed": systemHDRPlayback.setSpeed(Double(args[2]) ?? 1); return
                case "volume": systemHDRPlayback.setVolume(Double(args[2]) ?? 100); return
                case "mute": systemHDRPlayback.player?.isMuted = args[2] == "yes"; return
                case "aid", "sid", "secondary-sid":
                    if let message = systemHDRPlayback.selectTrack(args[1], id: args[2]) {
                        osd.show("\(message)", symbol: "captions.bubble")
                    }
                    return
                default: break
                }
            } else if operation == "cycle", args[1] == "pause" { systemHDRPlayback.togglePause(); return }
            else if operation == "cycle", args[1] == "mute" { systemHDRPlayback.toggleMute(); return }
            else if operation == "seek", let seconds = Double(args[1]) {
                systemHDRPlayback.seek(seconds, relative: args.count < 3 || !args[2].contains("absolute")); return
            }
        }
        if systemHDRActive, operation == "frame-step" || operation == "frame-back-step" {
            systemHDRPlayback.step(backward: operation == "frame-back-step"); return
        }
        let replacingFile = operation == "loadfile" && (args.count < 3 || args[2] == "replace")
        if systemHDRActive, replacingFile || ["stop", "playlist-next", "playlist-prev", "playlist-play-index"].contains(operation) {
            systemHDRPlayback.close(restoring: false)
        }
        if replacingFile || ["playlist-next", "playlist-prev", "playlist-play-index"].contains(operation) { beginMediaSwitch() }
        if operation == "stop" { stopMediaSwitch() }
        let changesPause = args.count > 1 && args[1] == "pause" && ["set", "cycle"].contains(operation)
        let frameStep = operation == "frame-step" || operation == "frame-back-step"
        if frameStep {
            // The native frame command ends scrubbing without briefly resuming
            // playback. Discard a late thumbnail task for the superseded seek.
            scrubPath = nil
            seekPreviewTask?.cancel(); seekPreviewTask = nil
            timeline.cancelSeek()
            rifePerformance.suspend()
            settledSamples = 0
            prioritizePlaybackIO()
        } else if replacingFile || changesPause || ["seek", "stop", "playlist-next", "playlist-prev"].contains(operation) {
            cancelScrubbing()
            timeline.cancelSeek()
        }
        if replacingFile || ["stop", "playlist-next", "playlist-prev", "playlist-play-index"].contains(operation) { subtitleDiscoveryTask?.cancel() }
        if replacingFile || ["seek", "playlist-next", "playlist-prev"].contains(operation) { prioritizePlaybackIO() }
        session?.command(args)
    }


    func openPanel(subtitle: Bool = false, append: Bool = false, secondary: Bool = false) {
        fileDialogs.importFiles(title: subtitle ? "Load Subtitles" : append ? "Add to Play Queue" : "Open Media",
                                multiple: !subtitle) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                if subtitle {
                    self.loadExternalSubtitle(url, secondary: secondary)
                } else { self.openFiles(urls, append: append) }
            case .failure(let error): self.error = "Could not open file: " + error.localizedDescription
            }
        }
    }

    func openFiles(_ urls: [URL], append: Bool = false) {
        let localURLs = urls.filter(\.isFileURL)
        if localURLs.isEmpty {
            if let remoteURL = urls.first(where: { !$0.isFileURL }) {
                openStreamURL(remoteURL, append: append)
                return
            }
            error = String(localized: "Please choose local media files.")
            return
        }
        let expanded = FolderMedia.expandDroppedURLs(localURLs)
        let media = expanded.media
        let droppedSubs = expanded.subtitles

        if media.isEmpty, !droppedSubs.isEmpty {
            guard loaded || !path.isEmpty else {
                error = String(localized: "Open a video first before loading external subtitles.")
                return
            }
            for (index, subURL) in droppedSubs.prefix(2).enumerated() {
                loadExternalSubtitle(subURL, secondary: index == 1)
            }
            return
        }
        guard !media.isEmpty else {
            error = String(localized: "No supported media files found in the dropped items.")
            return
        }
        pendingRemote = nil
        pendingNetwork = nil
        guard session != nil else { pendingOpen = nil; pendingQueue = (media, append); return }
        cancelFolderScan()
        if append {
            // append+play starts only when nothing is playing; append leaves the
            // current item and its pause state intact.
            for url in media { command(["loadfile", url.path, "append+play"]) }
            if expanded.expandedFolders > 0 || media.count > 1 {
                folderQueueStatus = String(localized: "Added \(media.count) files to the play queue.")
                osd.show("Added \(media.count) to Queue", symbol: "text.badge.plus")
            }
        } else {
            open(media[0], scanFolder: media.count == 1 && expanded.expandedFolders == 0)
            for url in media.dropFirst() { command(["loadfile", url.path, "append"]) }
            if expanded.expandedFolders > 0 && media.count > 1 {
                folderQueueStatus = String(localized: "Added \(media.count) files from folder.")
            }
        }
        if !droppedSubs.isEmpty {
            for (index, subURL) in droppedSubs.prefix(2).enumerated() {
                loadExternalSubtitle(subURL, secondary: index == 1)
            }
        }
    }
    func openStreamURL(_ url: URL, append: Bool = false) {
        recordRecentStreamURL(url.absoluteString)
        remoteResolution?.cancel()
        error = ""
        let resolveLoc: String.LocalizationValue = WebStreamResolver.isKnownVideoPageHost(url)
            ? "Extracting video stream…"
            : "Resolving stream…"
        streamResolving = true
        streamResolveMessage = String(localized: resolveLoc)
        osd.show(resolveLoc, symbol: "network")
        remoteResolution = Task { @MainActor [weak self] in
            do {
                let request = try await NetworkPlaybackResolver.prepare(url)
                guard !Task.isCancelled, let self else { return }
                self.streamResolving = false
                self.streamResolveMessage = ""
                self.openNetwork(request, append: append)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.streamResolving = false
                self.streamResolveMessage = ""
                self.error = NetworkMediaError.message(for: error)
            }
        }
    }
    func cancelStreamResolution() {
        remoteResolution?.cancel()
        remoteResolution = nil
        streamResolving = false
        streamResolveMessage = ""
    }
    @discardableResult
    func pasteAndPlayClipboardURL() -> Bool {
        guard let raw = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = try? NetworkMediaRequest.parse(raw) else { return false }
        openStreamURL(url, append: false)
        return true
    }
    func recordRecentStreamURL(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, mediaServerQueueMetadata[trimmed] == nil else { return }
        if let parsed = URL(string: trimmed), (parsed.user != nil || parsed.password != nil) { return }
        let lower = trimmed.lowercased()
        let sensitiveMarkers = ["token=", "sig=", "signature=", "auth=", "expire=", "expires=", "x-amz-", "x-plex-token", "api_key=", "key=", "secret=", "password=", "pass="]
        guard !sensitiveMarkers.contains(where: { lower.contains($0) }) else { return }
        var updated = recentStreamURLs.filter { $0 != trimmed }
        updated.insert(trimmed, at: 0)
        if updated.count > 10 { updated = Array(updated.prefix(10)) }
        if recentStreamURLs != updated {
            recentStreamURLs = updated
            defaults.set(updated, forKey: "recentStreamURLs")
            broadcastSharedSettings()
        }
    }
    func clearRecentStreamURLs() {
        guard !recentStreamURLs.isEmpty else { return }
        recentStreamURLs = []
        defaults.set([], forKey: "recentStreamURLs")
        broadcastSharedSettings()
    }
    func open(_ url: URL, resume: Bool = true, scanFolder: Bool = true) {
        guard url.isFileURL else {
            openStreamURL(url, append: false)
            return
        }
        pendingNetwork = nil
        guard session != nil else { pendingQueue = nil; pendingOpen = (url, resume); return }
        savePosition(isStopping: true)
        mediaServerQueueMetadata.removeAll()
        onMediaServerProgressUpdate = nil
        cancelFolderScan()
        skipResumePath = resume ? nil : url.path
        fallback = false; lastPlan = ""; settledSamples = 0; error = ""
        var updatedRecent = recent
        updatedRecent.removeAll { $0 == url.path }
        updatedRecent.insert(url.path, at: 0)
        updatedRecent = Array(updatedRecent.prefix(12))
        if recent != updatedRecent {
            recent = updatedRecent
            defaults.set(recent, forKey: "recent")
            broadcastSharedSettings()
        }
        applyDecoder()
        command(["loadfile", url.path, "replace"])
        updateTransportArtwork(for: url.path, allowRead: false)
        if autoQueueFolder && scanFolder { enqueueFolder(around: url) }
    }
    func clearPendingMediaOpen() { pendingOpen = nil; pendingQueue = nil; pendingNetwork = nil; pendingRemote = nil }
    func prepareRemoteReplacement() {
        systemHDRPlayback.close(restoring: false)
        beginMediaSwitch()
        cancelScrubbing(); timeline.cancelSeek(); savePosition(isStopping: true); skipResumePath = nil
        fallback = false; lastPlan = ""; settledSamples = 0
    }
    func openNetwork(_ request: NetworkMediaRequest, append: Bool = false) {
        if !append { systemHDRPlayback.close(restoring: false) }
        pendingRemote = nil
        if !append && !request.initialChapters.isEmpty {
            pendingStreamChapters = (request.url.absoluteString, request.initialChapters.enumerated().map {
                MediaChapter(id: $0.offset, title: $0.element.title, time: $0.element.time)
            })
        }
        if request.options["demuxer"] != "lavf" {
            recordRecentStreamURL(request.url.absoluteString)
        }
        guard let session else { pendingOpen = nil; pendingQueue = nil; pendingNetwork = (request, append); return }
        cancelFolderScan()
        if !append { cancelScrubbing(); timeline.cancelSeek(); savePosition(isStopping: true); skipResumePath = nil; fallback = false; lastPlan = ""; settledSamples = 0 }
        if !append || !loaded { beginMediaSwitch() }
        error = ""; applyDecoder()
        // Remote URLs (including signed queries) and credentials are not persisted.
        session.loadNetworkURL(request.url.absoluteString,
            options: networkCachePolicy.applying(to: request.options, url: request.url), append: append)
    }
    func togglePause() {
        frameActions.textSession.close()
        if systemHDRActive {
            systemHDRPlayback.togglePause()
            let isNowPaused = systemHDRPlayback.isPaused
            if paused != isNowPaused { paused = isNowPaused }
            osd.show(isNowPaused ? "Pause" : "Play", symbol: isNowPaused ? "pause.fill" : "play.fill")
            nowPlaying.sync(from: self, forcePosition: systemHDRPlayback.currentPosition)
            return
        }
        guard loaded || !path.isEmpty else { return }
        let willPlay = paused || (snapshot["eof-reached"] as? Bool == true)
        if snapshot["eof-reached"] as? Bool == true {
            seek(0)
            command(["set", "pause", "no"])
        } else {
            command(["cycle", "pause"])
        }
        osd.show(willPlay ? "Play" : "Pause", symbol: willPlay ? "play.fill" : "pause.fill")
    }
    // Reserve bandwidth immediately; don't wait for the next 250 ms engine poll.
    func prioritizePlaybackIO() {
        _ = metadataContinuity.update(now: ProcessInfo.processInfo.systemUptime, interruption: "interaction")
        if !remoteMetadataDeferred { remoteMetadataDeferred = true }
    }
    func previewScrub(to value: Double, expectedPath: String) {
        if systemHDRActive {
            if path == expectedPath {
                dismissResumeNotice()
                systemHDRPlayback.previewScrub(to: value)
                timeline.setDirectPosition(value, path: path)
            }
            return
        }
        guard snapshot["seekable"] as? Bool != false, loaded, path == expectedPath, value.isFinite, duration > 0, let session else { return }
        prioritizePlaybackIO()
        dismissResumeNotice()
        if scrubPath == nil {
            scrubPath = path
            timeline.cancelSeek()
            seekPreviewTask?.cancel(); seekPreviewTask = nil
        }
        guard scrubPath == path else { return }
        rifePerformance.suspend()
        settledSamples = 0
        session.previewScrub(to: min(duration, max(0, value)), expectedPath: path)
    }
    func cancelScrubbing(for expectedPath: String? = nil) {
        guard let current = scrubPath, expectedPath == nil || expectedPath == current else { return }
        scrubPath = nil
        session?.cancelScrub(forPath: current)
    }
    func seek(_ value: Double, relative: Bool = false) {
        frameActions.textSession.close()
        if systemHDRActive {
            dismissResumeNotice()
            systemHDRPlayback.seek(value, relative: relative)
            let target = systemHDRPlayback.currentPosition
            timeline.setDirectPosition(target, path: path)
            nowPlaying.sync(from: self, forcePosition: target)
            return
        }
        guard value.isFinite, let session, loaded, telemetry.raw["seekable"] as? Bool != false else { return }
        prioritizePlaybackIO()
        dismissResumeNotice()
        rifePerformance.suspend()
        if relative { cancelScrubbing() }
        else { scrubPath = nil } // the final native seek restores the pre-drag play state
        settledSamples = 0
        if !relative, let request = timeline.beginSeek(to: value, path: path) {
            session.seek(toSeconds: request.target, expectedPath: path, requestID: request.id)
            nowPlaying.sync(from: self, forcePosition: request.target)
            seekPreviewTask?.cancel()
            if showTimelinePreview && hasMotionVideo {
                let mediaPath = path, allowSDR = sdr, previews = timelinePreviews
                seekPreviewTask = Task {
                    _ = await previews.thumbnail(for: mediaPath, at: request.target, allowSDRFallback: allowSDR)
                }
            }
        } else {
            timeline.cancelSeek()
            command(["seek", String(value), relative ? "relative" : "absolute+exact"])
            let estimated = relative ? max(0, min(duration, position + value)) : value
            nowPlaying.sync(from: self, forcePosition: estimated)
        }
    }
    func setVolume(_ value: Double, showOSD: Bool = false) {
        let clamped = min(100, max(0, value))
        volumeAdjustedAt = ProcessInfo.processInfo.systemUptime
        if abs(volume - clamped) > 0.001 { volume = clamped }
        defaults.set(clamped, forKey: "volume")
        if muted && clamped > 0 { command(["set", "mute", "no"]) }
        command(["set", "volume", String(clamped)])
        if showOSD {
            let icon = clamped <= 0.5 ? "speaker.slash.fill" : clamped < 35 ? "speaker.wave.1.fill" : clamped < 70 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
            osd.show("Volume \(Int(clamped.rounded()))%", symbol: icon)
        }
    }
    func setSpeed(_ value: Double) {
        if speed != value { speed = value }
        command(["set", "speed", String(value)])
        osd.show("Speed \(value.formatted())×", symbol: "speedometer")
    }
    func selectTrack(_ type: String, _ id: String) { command(["set", type, id]) }
    func retryNetworkPlayback() {
        guard networkRetryAvailable else { return }
        session?.retryNetworkPlayback(forPath: path)
    }
    func retry() {
        rifePerformance.reset()
        fallback = false; badSamples = 0; settledSamples = 0; shaderFailed = false; unverifiedSamples = 0
        session?.applyFilters([], shader: nil); lastPlan = ""; apply()
    }
    func scheduleApply() {
        applyTask?.cancel()
        applyTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.applyTask = nil
            self.apply()
        }
    }
    func configure() {
        rifePerformance.reset()
        for (key, value) in ["sr": sr, "fi": fi, "tier": tier] { defaults.set(value, forKey: key) }
        for (key, value) in ["srMinimumScale": srMinimumScale, "srMaximumHeight": srMaximumHeight,
                             "fiMaximumFPS": fiMaximumFPS, "fiMaximumHeight": fiMaximumHeight] { defaults.set(value, forKey: key) }
        defaults.set(dynamicSRScale, forKey: "dynamicSRScale")
        defaults.set(animeAdaptiveDecimation, forKey: "animeAdaptiveDecimation")
        defaults.set(rifeDRBAMode, forKey: "rifeDRBAMode")
        srScaleEligible = false; lastDynamicMetalFXScale = 0
        defaults.set(master, forKey: "master"); shaderFailed = false; unverifiedSamples = 0
        defaults.set(targetFPS, forKey: "fps"); defaults.set(appleFIFactor, forKey: "appleFIFactor"); defaults.set(appleFIQuality, forKey: "appleFIQuality"); defaults.set(automatic, forKey: "automatic")
        badSamples = 0; settledSamples = 0
        configureTask?.cancel()
        configureTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.configureTask = nil
            if self.fallback { self.fallback = false }
            self.apply()
            self.broadcastSharedSettings()
        }
    }
    func resetActivationLimits() {
        preferencesReady = false
        srMinimumScale = 1.3; dynamicSRScale = true; srMaximumHeight = 0; fiMaximumFPS = 30; fiMaximumHeight = 0; animeAdaptiveDecimation = false; rifeDRBAMode = "auto"
        preferencesReady = true
        configure()
    }
    func number(_ key: String) -> Double? { (telemetry.raw[key] as? NSNumber)?.doubleValue }
    var source: [String: Any] { telemetry.raw["video-params"] as? [String: Any] ?? [:] }
    var nativeSRColorSupported: Bool {
        !isDolbyVision && source["primaries"] as? String == "bt.709" && source["gamma"] as? String == "bt.1886"
    }
    var metalSRColorSupported: Bool {
        guard sdr else { return false }
        let matrix = (source["colormatrix"] as? String)?.lowercased() ?? ""
        return matrix.isEmpty
            ? ["bt.709", "bt.601", "bt.601-525", "bt.601-625", "smpte170m"].contains((source["primaries"] as? String)?.lowercased() ?? "")
            : ["bt.709", "bt.601"].contains(matrix)
    }
    var sdr: Bool {
        if isDolbyVision { return false }
        let prim = (source["primaries"] as? String)?.lowercased() ?? ""
        let gamma = (source["gamma"] as? String)?.lowercased() ?? ""
        let hdrGammas = ["pq", "hlg", "dovi", "smpte2084", "arib-std-b67"]
        if hdrGammas.contains(gamma) { return false }
        let validPrimaries = ["bt.709", "bt.601", "smpte170m", "bt.470bg", "display-p3", "p3", "bt.2020", "bt.601-525", "bt.601-625", "ebu3213"]
        let validGammas = ["bt.1886", "srgb", "bt.709", "gamma2.2", "gamma2.8"]
        return validPrimaries.contains(prim) && validGammas.contains(gamma)
    }
    var isDolbyVisionProfile8: Bool {
        isDolbyVision && dolbyVisionProfile == 8
    }
    var appleFIHDRSupported: Bool {
        guard !isDolbyVision else { return false }
        let prim = (source["primaries"] as? String)?.lowercased() ?? ""
        let gamma = (source["gamma"] as? String)?.lowercased() ?? ""
        let hdrGammas = ["pq", "hlg", "smpte2084", "arib-std-b67"]
        let validPrimaries = ["bt.2020", "display-p3", "p3", "bt.709"]
        return hdrGammas.contains(gamma) && validPrimaries.contains(prim)
    }
    var hdrSRColorSupported: Bool {
        appleFIHDRSupported || isDolbyVisionProfile8
    }
    private var lastAudioDeviceKey = ""
    private func normalizedAudioDeviceKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "auto" { return "auto" }
        if let slash = trimmed.firstIndex(of: "/") {
            let uid = String(trimmed[trimmed.index(after: slash)...])
            return uid.isEmpty ? "auto" : uid
        }
        return trimmed
    }
    private func savedAudioDelayMap() -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: "audioDelayByDevice") as? [String: Double] ?? [:]
    }
    func setAudioDelay(_ seconds: Double) {
        let clamped = max(-10.0, min(10.0, seconds))
        let rounded = (clamped * 100.0).rounded() / 100.0
        command(["set", "audio-delay", String(format: "%.2f", rounded)])
        let rawDev = (telemetry.raw["audio-device"] as? String) ?? "auto"
        let devKey = normalizedAudioDeviceKey(rawDev)
        var map = savedAudioDelayMap()
        if abs(rounded) < 0.005 {
            map.removeValue(forKey: devKey)
        } else {
            map[devKey] = rounded
        }
        UserDefaults.standard.set(map, forKey: "audioDelayByDevice")
        lastAudioDeviceKey = devKey
        telemetry.flush()
    }
    var sourceDescription: String {
        guard let w = source["w"], let h = source["h"] else { return "N/A" }
        return "\(w) × \(h)"
    }
    var renderRate: String { number("render-callback-fps").map { String(format: "%.1f fps", $0) } ?? "N/A" }
    func meta(_ label: String) -> [String: String] { telemetry.raw[label] as? [String: String] ?? [:] }
    /// Speculative thumbnail work yields to playback; direct hover requests do not.
    var canPrewarmTimeline: Bool {
        guard path.hasPrefix("/"), loaded, !enhancementWarming, !windowTransition, !liveResizing,
              scrubPath == nil, timeline.pendingSeek == nil,
              telemetry.raw["seeking"] as? Bool != true else { return false }
        for label in ["iive-rife", "iive-fi", "iive-sr", "iive-color"] {
            let info = meta(label)
            if ["warming", "switching-source"].contains(info["state"] ?? "") || info["tier_switch_pending"] == "yes" { return false }
        }
        let rife = meta("iive-rife")
        if !paused, let p95 = Double(rife["p95_processing_ms"] ?? ""),
           let budget = Double(rife["pair_budget_ms"] ?? ""),
           p95.isFinite, budget.isFinite, budget > 0, p95 >= budget * 0.8 { return false }
        return true
    }
    var latency: String {
        let values = ["iive-rife", "iive-fi", "iive-sr", "iive-color"].compactMap { Double(meta($0)["processing_ms"] ?? "") }
        return values.isEmpty ? "N/A" : String(format: "%.1f ms", values.reduce(0, +))
    }
    // Opacity-hidden sidebar tabs stay mounted to preserve their native scroll views.
    // Only the visible tab/HUD needs presentation telemetry; control logic always
    // receives the raw 4 Hz snapshot, including fallback and reconnect decisions.
    private var telemetryVisible: Bool {
        !liveResizing && !miniPlayer && ((showVideoInfo && loaded) ||
            (inspector && ["enhance", "info"].contains(sidebarTab)))
    }
    private func updateTelemetryDemand() {
        session?.setDetailedTelemetryEnabled(telemetryVisible)
        if telemetryVisible { telemetry.flush() }
    }
    private func receive(_ rawValue: [String: Any]) {
        var value = rawValue
        if systemHDRActive, rawValue["path"] as? String == path,
           rawValue["media-loaded"] as? Bool == true {
            value["time-pos"] = systemHDRPlayback.currentPosition
            value["pause"] = systemHDRPlayback.isPaused
            value["speed"] = systemHDRPlayback.requestedRate
            value["volume"] = Double(systemHDRPlayback.player?.volume ?? 1) * 100
            value["mute"] = systemHDRPlayback.player?.isMuted ?? false
            value["seeking"] = systemHDRPlayback.isSeeking
            value["enhancement-warming"] = false
            value["paused-for-cache"] = systemHDRPlayback.isPreparing
            // These are mpv measurements, not measurements of AVKit output.
            for key in ["avsync", "frame-drop-count", "estimated-vf-fps", "estimated-display-fps", "presentation-luminance"] {
                value.removeValue(forKey: key)
            }
        }
        // Never mutate any @Published state while a menu or submenu is open/tracking.
        guard !isMenuTracking else {
            deferredSnapshot = value
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        var switchState = mediaSwitch
        switchState.update(value, now: now)
        if switchState != mediaSwitch { mediaSwitch = switchState }
        let nextLoaded = value["media-loaded"] as? Bool ?? false
        let nextPath = value["path"] as? String ?? ""
        if systemHDRActive, nextPath != path || !nextLoaded { systemHDRPlayback.close(restoring: false) }
        if nextPath != path || (loaded && value["media-loaded"] as? Bool != true) { frameActions.textSession.close(); savePosition(isStopping: true) }
        telemetry.update(value, visible: telemetryVisible)
        playbackPreferences.update(value)
        if nextLoaded && !systemHDRActive { syncTemporalAdaptiveDeband(from: value) }
        if nextLoaded && !systemHDRActive {
            let rawDev = (value["audio-device"] as? String) ?? "auto"
            let devKey = normalizedAudioDeviceKey(rawDev)
            if devKey != lastAudioDeviceKey {
                lastAudioDeviceKey = devKey
                let saved = savedAudioDelayMap()[devKey] ?? 0.0
                let current = number("audio-delay") ?? 0.0
                if abs(current - saved) > 0.005 {
                    command(["set", "audio-delay", String(format: "%.2f", saved)])
                    if abs(saved) >= 0.005 {
                        osd.show("Audio Delay Restored · \(String(format: "%+.1f s", saved))", symbol: "speaker.wave.2")
                    }
                }
            }
        }
        playbackGeometry.update(value)

        let tracks = value["track-list"] as? [[String: Any]] ?? []
        let motionVideo = tracks.contains { $0["type"] as? String == "video" && $0["albumart"] as? Bool != true && $0["image"] as? Bool != true }
        let isKnownAudioExt = !nextPath.isEmpty && FolderMedia.audioExtensions.contains(URL(fileURLWithPath: nextPath).pathExtension.lowercased())
        let onlyAudio = !motionVideo && (tracks.contains { $0["type"] as? String == "audio" } || (tracks.isEmpty && isKnownAudioExt))
        // When track-list is transiently empty (before FILE_LOADED finishes populating tracks
        // or right before END_FILE tears down tracks) on a non-audio file, keep prior
        // hasMotionVideo/audioOnly instead of briefly clearing vf and rebuilding.
        let tracksPending = tracks.isEmpty && !isKnownAudioExt
        if nextLoaded && !tracksPending && hasMotionVideo != motionVideo { hasMotionVideo = motionVideo }
        if nextLoaded && !tracksPending && audioOnly != onlyAudio {
            audioOnly = onlyAudio
            windowModes.updateMediaAspect(self)
        }
        if nextLoaded && motionVideo {
            let params = value["video-params"] as? [String: Any] ?? [:]
            let w = (params["dw"] as? NSNumber)?.intValue ?? (params["w"] as? NSNumber)?.intValue ?? 0
            let h = (params["dh"] as? NSNumber)?.intValue ?? (params["h"] as? NSNumber)?.intValue ?? 0
            if w > 0 && h > 0 {
                let fitKey = "\(w)x\(h)|\(rotation)|\(playbackGeometry.aspect)|\(playbackGeometry.crop)"
                if fitKey != lastFittedVideoKey {
                    lastFittedVideoKey = fitKey
                    windowModes.updateMediaAspect(self)
                }
            }
        } else if !nextLoaded {
            lastFittedVideoKey = ""
        }
        let reconnecting = value["network-reconnecting"] as? Bool ?? false
        if networkReconnecting != reconnecting { networkReconnecting = reconnecting }
        let retryAvailable = value["network-retry-available"] as? Bool ?? false
        if networkRetryAvailable != retryAvailable { networkRetryAvailable = retryAvailable }
        let retryAttempt = value["network-retry-attempt"] as? Int ?? 0
        if networkRetryAttempt != retryAttempt { networkRetryAttempt = retryAttempt }
        let buffering = value["paused-for-cache"] as? Bool ?? false
        if networkBuffering != buffering { networkBuffering = buffering }
        let seekable = value["seekable"] as? Bool ?? true
        if mediaSeekable != seekable { mediaSeekable = seekable }
        let opening = value["media-opening"] as? Bool ?? false
        if mediaOpening != opening { mediaOpening = opening }
        if loaded != nextLoaded { loaded = nextLoaded }
        let nextMuted = value["mute"] as? Bool ?? false
        if muted != nextMuted { muted = nextMuted }

        let playlist = value["playlist"] as? [[String: Any]] ?? []
        let nextRevision = (value["remote-next-revision"] as? NSNumber)?.uint64Value ?? 0
        let adoptNextOrder = nextRevision != remoteNextRevision && nextRevision > 0
        remoteNextRevision = nextRevision
        if adoptNextOrder || cachedPlaylist == nil || !cachedPlaylist!.isEqual(to: playlist) {
            cachedPlaylist = playlist as NSArray
            let nextQueue = playlist.compactMap { item -> QueueItem? in
                guard let id = item["id"] as? NSNumber, let filename = item["filename"] as? String else { return nil }
                return QueueItem(
                    id: id.int64Value,
                    title: remoteEntries[filename]?.item.name ?? (filename.hasPrefix("/") ? (item["title"] as? String ?? URL(fileURLWithPath: filename).lastPathComponent) : (URL(string: filename).map(NetworkMediaRequest.title) ?? "Network Media")),
                    filename: filename,
                    current: item["current"] as? Bool ?? false
                )
            }
            if adoptNextOrder || queue != nextQueue {
                queue = nextQueue
                if adoptNextOrder {
                    customQueueOrder = nextQueue.map(\.id)
                    if queueSort != "custom" { queueSort = "custom" }
                }
                synchronizeQueueOrder()
            }
        }
        let nextQueueIndex = Int((value["playlist-pos"] as? NSNumber)?.doubleValue ?? -1)
        if queueIndex != nextQueueIndex { queueIndex = nextQueueIndex }

        let isTransientEmptySwitch = mediaSwitch.active && !nextLoaded && nextPath.isEmpty
        let chapterList = value["chapter-list"] as? [[String: Any]] ?? []
        if !isTransientEmptySwitch {
            let fileChangedForChapters = nextPath != fileEpoch
            if fileChangedForChapters || cachedChapters == nil || !cachedChapters!.isEqual(to: chapterList) {
                cachedChapters = chapterList as NSArray
                let rawChapters = chapterList.enumerated().compactMap { index, item -> (title: String, time: Double)? in
                    guard let time = item["time"] as? Double, time.isFinite, time >= 0 else { return nil }
                    return (item["title"] as? String ?? "Chapter \(index + 1)", time)
                }
                let normalized = ChapterAnalysisEngine.normalizeChapters(rawChapters, duration: 0, minGap: 0.5)
                let orderedChapters = normalized.enumerated().map { MediaChapter(id: $0.offset, title: $0.element.title, time: $0.element.time) }
                if chapters != orderedChapters { chapters = orderedChapters }
            }
        }

        let nextTitle = isTransientEmptySwitch ? title : (value["media-title"] as? String ?? PlayerIdentity.displayName)
        if !isTransientEmptySwitch {
            if title != nextTitle { title = nextTitle }
            if path != nextPath { path = nextPath }
            let nextPaused = value["pause"] as? Bool ?? true
            if paused != nextPaused { paused = nextPaused }
        }
        let nextWarming = value["enhancement-warming"] as? Bool ?? false
        if enhancementWarming != nextWarming { enhancementWarming = nextWarming }
        let nextPos = (value["time-pos"] as? NSNumber)?.doubleValue
        let nextDur = (value["duration"] as? NSNumber)?.doubleValue ?? 0
        let seekOutcome = timeline.update(position: nextPos, duration: nextDur, path: nextPath,
                                          seeking: value["seeking"] as? Bool == true,
                                          requestID: value["iive-seek-request-id"] as? String,
                                          commandResult: (value["iive-seek-command-result"] as? NSNumber)?.intValue,
                                          speed: (value["speed"] as? NSNumber)?.doubleValue ?? 1)
        if let seekOutcome {
            osd.show(seekOutcome == .failed ? "Unable to seek to that position" : "Seek not confirmed · showing playback position",
                     symbol: "exclamationmark.triangle")
        }
        if let nextPos {
            handleABLoopPositionUpdate(nextPos)
        }

        let activity = PlaybackActivity.resolve(value, pendingSeek: timeline.pendingSeek != nil,
                                                scrubbing: scrubPath != nil)
        if playbackActivity != activity { playbackActivity = activity }
        if !isTransientEmptySwitch {
            updateTransportArtwork(for: nextPath, allowRead: activity.allowsMediaNotice && !mediaSwitch.active)
        }
        let notice = mediaTitleNotice.update(epoch: (value["media-epoch"] as? NSNumber)?.uint64Value ?? 0,
            ready: playbackActivity.allowsMediaNotice,
            title: nextTitle, now: now, hovering: transportTitleHovered)
        if transportTitle != notice { transportTitle = notice }
        let resumed = resumeNotice.update(epoch: (value["media-epoch"] as? NSNumber)?.uint64Value ?? 0,
            confirmed: (value["resume-position"] as? NSNumber)?.doubleValue,
            ready: playbackActivity.allowsMediaNotice,
            now: now)
        if resumedFrom != resumed { resumedFrom = resumed }
        let remotePlaying = nextPath.hasPrefix("iive-media://") || nextPath.hasPrefix("http")
        let cachedSeconds = (value["demuxer-cache-duration"] as? NSNumber)?.doubleValue
        let cacheLow = remotePlaying && nextLoaded && value["pause"] as? Bool != true &&
            cachedSeconds.map { $0.isFinite && $0 < 2 } == true && value["eof-reached"] as? Bool != true
        let deferMetadata = !metadataContinuity.update(now: now,
            interruption: (playbackActivity.isBusy || cacheLow) ? "playback-priority" : nil)
        if remoteMetadataDeferred != deferMetadata { remoteMetadataDeferred = deferMetadata }

        let nextVol = (value["volume"] as? NSNumber)?.doubleValue ?? 50
        if now - volumeAdjustedAt > 0.45 && abs(volume - nextVol) > 0.01 { volume = nextVol }
        let nextSpeed = (value["speed"] as? NSNumber)?.doubleValue ?? 1
        if abs(speed - nextSpeed) > 0.001 { speed = nextSpeed }
        let nextError = value["error"] as? String ?? ""
        if error != nextError { error = nextError }
        if path != fileEpoch {
            rifePerformance.reset()
            introOutroTask?.cancel(); introOutroTask = nil
            introOutroRequestKey = ""
            chapterAnalysisTask?.cancel(); chapterAnalysisTask = nil
            chapterWriteTask?.cancel(); chapterWriteTask = nil
            chapterAnalysisKey = ""
            if chapterAnalysisBusy { chapterAnalysisBusy = false }
            if chapterWriteBusy { chapterWriteBusy = false }
            if chapterAnalysisProgress != 0 { chapterAnalysisProgress = 0 }
            if chapterAnalysisEngineUsed != .native { chapterAnalysisEngineUsed = .native }
            if chapterAnalysisAccuracyUsed != .balanced { chapterAnalysisAccuracyUsed = .balanced }
            if !chapterAnalysisStatus.isEmpty { chapterAnalysisStatus = "" }
            if !generatedChapters.isEmpty { generatedChapters = [] }
            if !chapterSummaries.isEmpty { chapterSummaries = [:] }
            tagRecommendationTask?.cancel(); tagRecommendationTask = nil
            tagRecommendationKey = ""
            if tagRecommendationBusy { tagRecommendationBusy = false }
            if tagRecommendationProgress != 0 { tagRecommendationProgress = 0 }
            if tagRecommendationEngineUsed != .native { tagRecommendationEngineUsed = .native }
            if !tagRecommendationStatus.isEmpty { tagRecommendationStatus = "" }
            if !recommendedTags.isEmpty { recommendedTags = [] }
            if !recommendedTagOverview.isEmpty { recommendedTagOverview = "" }
            if !selectedRecommendedTags.isEmpty { selectedRecommendedTags = [] }
            if !skipSegments.isEmpty { skipSegments = [] }
            if !dismissedSkipSegmentIDs.isEmpty { dismissedSkipSegmentIDs = [] }
            autoSkippedSegmentIDs = []
            if path.hasPrefix("/") {
                var updatedRecent = recent
                updatedRecent.removeAll { $0 == path }
                updatedRecent.insert(path, at: 0)
                updatedRecent = Array(updatedRecent.prefix(12))
                if recent != updatedRecent { recent = updatedRecent; defaults.set(recent, forKey: "recent"); broadcastSharedSettings() }
                let savedExt = (pendingRestoredExternalSubtitles?.path == path) ? pendingRestoredExternalSubtitles : nil
                pendingRestoredExternalSubtitles = nil
                let primaryExt = savedExt?.primary.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
                let secondaryExt = savedExt?.secondary.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
                if primaryExt != nil || secondaryExt != nil {
                    if let primaryExt { loadExternalSubtitle(URL(fileURLWithPath: primaryExt), secondary: false, showOSD: false) }
                    if let secondaryExt, secondaryExt != primaryExt { loadExternalSubtitle(URL(fileURLWithPath: secondaryExt), secondary: true, showOSD: false) }
                } else {
                    autoLoadMatchingSubtitles(for: URL(fileURLWithPath: path))
                }
            }
            srScaleEligible = false; lastDynamicMetalFXScale = 0
            effectiveSourceTask?.cancel(); effectiveSourceTask = nil
            effectiveSourceKey = ""
            nextPrewarmTask?.cancel(); nextPrewarmTask = nil
            nextPrewarmKey = ""
            fsrPrewarmTask?.cancel(); fsrPrewarmTask = nil
            fsrPrewarmKey = ""
            if effectiveSourceProfile != nil { effectiveSourceProfile = nil }
            if effectiveSourceAnalyzing { effectiveSourceAnalyzing = false }
            lastAutoProfileKey = ""
            lastAutoDebandValue = nil
            lastAppliedDebandAnimeState = nil
            lastAppliedDebandNoiseTier = 1
            lastAppliedShaderAdaptiveKey = ""
            lastAppliedBilateralKey = ""
            contentTypeAnalysisTask?.cancel(); contentTypeAnalysisTask = nil
            contentTypeAnalysisPath = ""
            contentTypeNFO = Self.makeNFOSignals(from: MediaNFOCache.shared.lookup(path).value)
            contentTypeVisualScore = nil
            if !autoProfileSummary.isEmpty { autoProfileSummary = "" }
            let savedOverride = playbackMemory.animeOverride(forScope: animeOverrideScopeKey(for: path))
                .flatMap(PlayerEnhancementPlanner.AnimeClassificationOverride.init(rawValue:)) ?? .auto
            if animeClassificationOverride != savedOverride { animeClassificationOverride = savedOverride }
            if detectedAnimeResult != .none { detectedAnimeResult = .none }
            startupQuietUntil = now + 0.65
            fileEpoch = path; shaderFailed = false; unverifiedSamples = 0; fallback = false; badSamples = 0; settledSamples = 0; lastPlan = ""; lastAppliedRifeDRBA = -1.0
        }
        if !isTransientEmptySwitch, nextLoaded, let queuedMS = mediaServerQueueMetadata[nextPath] {
            if activeMediaServerPlayback?.streamURL != nextPath {
                activeMediaServerPlayback = (kind: queuedMS.kind, streamURL: nextPath, baseURL: queuedMS.baseURL, token: queuedMS.token, itemID: queuedMS.itemID, durationSeconds: queuedMS.durationSeconds)
            }
            if chapters.isEmpty, generatedChapters.isEmpty, !queuedMS.chapters.isEmpty {
                generatedChapters = queuedMS.chapters.enumerated().map { MediaChapter(id: $0.offset, title: $0.element.title, time: $0.element.time) }
            }
        }
        if !isTransientEmptySwitch, nextLoaded, chapters.isEmpty, generatedChapters.isEmpty,
           let pending = pendingStreamChapters, pending.url == nextPath {
            generatedChapters = pending.chapters
            pendingStreamChapters = nil
        }
        refreshIntroOutroDetectionIfNeeded()
        if now >= startupQuietUntil && (value["media-started"] as? Bool == true) {
            restoreOrAutoAnalyzeChaptersIfNeeded()
            restoreCachedTagRecommendationIfNeeded()
        }
        refreshEffectiveSourceIfNeeded()
        prewarmNextPlaylistAppleFIIfNeeded()
        prewarmFSRCNNXIfNeeded()
        evaluateAutoSkipIfNeeded()
        let metadata = value["metadata"] as? [String: String] ?? [:]
        func tag(_ key: String) -> String { metadata.first { $0.key.lowercased() == key }?.value ?? "" }
        let artist = onlyAudio ? tag("artist") : "", album = onlyAudio ? tag("album") : ""
        if audioArtist != artist { audioArtist = artist }
        if audioAlbum != album { audioAlbum = album }
        // Avoid clearing artwork during brief media-loaded=false gaps when rapidly switching between audio files.
        let artworkTargetPath = onlyAudio && (nextLoaded || isKnownAudioExt) ? nextPath : ""
        if nextLoaded || !mediaSwitch.active {
            audioArtwork.update(path: artworkTargetPath,
                                embedded: tracks.contains { $0["type"] as? String == "video" && $0["albumart"] as? Bool == true })
        }
        let selectionTracks = systemHDRActive ? systemHDRPlayback.selectionTracks : tracks
        func list(_ type: String) -> [MediaTrack] {
            selectionTracks.filter { $0["type"] as? String == type }.compactMap { t in
                guard let id = t["id"] as? Int else { return nil }
                return MediaTrack(id: id, title: [t["title"] as? String, t["lang"] as? String, t["codec"] as? String].compactMap { $0 }.joined(separator: " · ").nonempty ?? "Track \(id)")
            }
        }
        let nextAudioTracks = list("audio")
        if audioTracks != nextAudioTracks { audioTracks = nextAudioTracks }
        let nextSubtitles = list("sub")
        if subtitles != nextSubtitles { subtitles = nextSubtitles }
        let nextAudioID = selectionTracks.first { $0["type"] as? String == "audio" && $0["selected"] as? Bool == true }.flatMap { ($0["id"] as? Int).map(String.init) } ?? "no"
        if audioID != nextAudioID { audioID = nextAudioID }
        func selectedSubtitle(_ slot: Int) -> String {
            selectionTracks.first { $0["type"] as? String == "sub" && $0["selected"] as? Bool == true &&
                ($0["main-selection"] as? Int ?? 0) == slot }.flatMap { ($0["id"] as? Int).map(String.init) } ?? "no"
        }
        let nextSubtitleID = selectedSubtitle(0)
        let nextSecondaryID = selectedSubtitle(1)
        let secondaryChanged = secondarySubtitleID != nextSecondaryID
        if secondaryChanged { secondarySubtitleID = nextSecondaryID }
        if subtitleID != nextSubtitleID { subtitleID = nextSubtitleID }
        if secondaryChanged { applySubtitleAppearance() }
        if !systemHDRActive, liveCaptionPlacement == "bottom", nextSubtitleID != "no" { command(["set", "sid", "no"]) }
        if !systemHDRActive, liveCaptionPlacement == "top", nextSecondaryID != "no" { command(["set", "secondary-sid", "no"]) }
        updateLiveCaptions()
        let drops = (value["frame-drop-count"] as? NSNumber)?.doubleValue ?? 0
        let fiMeta = fi == "rife" ? meta("iive-rife") : meta("iive-fi")
        let interruption = playbackActivity.interruptionReason ??
            ((windowTransition || liveResizing) ? "window-transition" : nil)
        let stablePlayback = performanceContinuity.update(now: now, interruption: interruption)
        let fiEligible = !systemHDRActive && automatic && master && !fallback && (fi == "rife" || fi == "apple") && stablePlayback
        let performanceSample = value["performance-sample"] as? Bool ?? true
        // Discrete transport/startup updates can arrive between the 4 Hz samples.
        // Reset interrupted evaluation immediately, but never count those extra
        // updates as additional stable/overloaded samples or split drop deltas.
        if !fiEligible { rifePerformance.suspend() }
        let requestedFactor = (fi == "rife" && targetFPS == 4) || (fi == "apple" && appleFIFactor == 4) ? 4 : 2
        let requestedPolicyTier = fi == "rife" ? tier : "apple_\(appleFIQuality)"
        let observedPolicyTier: String? = fi == "rife"
            ? fiMeta["requested_tier"]
            : (fiMeta.isEmpty ? nil : "apple_\(fiMeta["quality"] ?? appleFIQuality)")
        if performanceSample, let stage = rifePerformance.observe(
            now: now,
            requestedTier: requestedPolicyTier,
            requestedFactor: requestedFactor,
            observedTier: observedPolicyTier,
            generation: fiMeta["generation"], state: fiMeta["state"] ?? "",
            p95: Double(fiMeta["p95_processing_ms"] ?? ""),
            budget: Double(fiMeta["pair_budget_ms"] ?? ""),
            samples: Int(fiMeta["latency_samples"] ?? "") ?? 0,
            drops: number("frame-drop-count"), avsync: number("avsync"),
            thermalState: ProcessInfo.processInfo.thermalState,
            eligible: fiEligible) {
            badSamples = 0; settledSamples = 0
            let isThermal = rifePerformance.isThermalThrottled && stage != .requested
            let msg: String.LocalizationValue
            if isThermal {
                switch stage {
                case .x2: msg = fi == "apple" ? "Thermal Protection · Apple Optical Flow → 2×" : "Thermal Protection · RIFE → 2×"
                case .balanced: msg = fi == "apple" ? "Thermal Protection · Apple Optical Flow → Normal" : "Thermal Protection · RIFE → Balanced"
                case .fast: msg = fi == "apple" ? "Thermal Protection · Apple Optical Flow → Low Latency" : "Thermal Protection · RIFE → Fast"
                case .off: msg = "Thermal Protection · Interpolation Paused"
                case .requested: msg = "Thermal Recovered · Interpolation Restored"
                }
            } else {
                switch stage {
                case .requested:
                    msg = fi == "apple"
                        ? "Dynamic adjustment · restored Apple \(appleFIFactor)×"
                        : (requestedFactor >= 4 ? "Dynamic adjustment · restored RIFE 4×" : "Dynamic adjustment · restored RIFE \(tier.uppercased())")
                case .x2: msg = fi == "apple" ? "Dynamic adjustment · Apple 2×" : "Dynamic adjustment · RIFE 2×"
                case .balanced: msg = fi == "apple" ? "Dynamic adjustment · Apple Normal" : "Dynamic adjustment · RIFE Balanced"
                case .fast: msg = fi == "apple" ? "Dynamic adjustment · Apple Low Latency" : "Dynamic adjustment · RIFE Fast"
                case .off: msg = "Dynamic adjustment · interpolation off"
                }
            }
            osd.show(msg, symbol: isThermal ? "thermometer.high" : "speedometer")
        }
        if stablePlayback && performanceSample {
            settledSamples += 1
            if settledSamples > 25 && !systemHDRActive && automatic && master {
                let avsyncVal = (value["avsync"] as? NSNumber)?.doubleValue ?? 0
                badSamples = (drops - previousDrops > 4 || abs(avsyncVal) > 0.25) ? badSamples + 1 : 0
                // Interpolation has its own staged protection. Preserve SR while reducing FI;
                // the global guard is only the final safety net for remaining effects.
                if badSamples >= 5 && !fallback &&
                    (fi == "off" || rifePerformance.stage == .off || fiMeta.isEmpty) { fallback = true }
            }
        } else if !stablePlayback { settledSamples = 0; badSamples = 0 }
        if performanceSample || !stablePlayback { previousDrops = drops }
        let expectedPass = sr == "fsrcnnx16" ? "IIVE FSRCNNX 16 / aggregation" : "IIVE FSRCNNX 8 / aggregation"
        if lastPlan.contains("FSRCNNX") && !sr.contains("metal") && stablePlayback && !String(describing: value["vo-passes"] ?? "").contains(expectedPass) {
            if performanceSample { unverifiedSamples += 1 }
            if unverifiedSamples > 24 && !shaderFailed { shaderFailed = true }
        } else { unverifiedSamples = 0 }
        if chromeTheme == "adaptive", hasMotionVideo, loaded, !liveResizing,
           let luma = number("presentation-luminance"), luma.isFinite {
            // Approximate brightness of the actual rendered canvas, including bars.
            // Hysteresis keeps borderline scenes from flickering the glass appearance.
            if adaptiveLightGlass {
                if luma < 0.56 { adaptiveLightGlass = false }
            } else if luma > 0.66 { adaptiveLightGlass = true }
        }
        applyAutoEnhancementProfileIfNeeded()
        apply()
        let colorUsesNativeFilter = activeAppliedFilters.contains { $0.contains("iive-color") }
        if (PlayerEnhancementPlanner.isAnimeSRMode(sr) && srEffectActive) || (!supportsSRComparison && isSDREDRBoostActive && !colorUsesNativeFilter) {
            let expectedSplit = srCompare ? srSplitRatio : 0.0
            let reported = number("shader-split-ratio") ?? 0.0
            if (srCompare || reported > 0.0005), abs(reported - expectedSplit) > 0.005 {
                session?.updateSplit(expectedSplit, expectedPath: path)
            }
        } else {
            let splitMeta: [String: String] = {
                if meta("iive-fi")["fused_sr"] == "yes" { return meta("iive-fi") }
                if supportsSRComparison { return meta("iive-sr") }
                if colorUsesNativeFilter { return meta("iive-color") }
                return fi == "rife" ? meta("iive-rife") : meta("iive-fi")
            }()
            if supportsSplitComparison && (srCompare || splitMeta["split_ratio"] != nil) {
                let expectedSplit = srCompare ? srSplitRatio : 0.0
                if let reported = Double(splitMeta["split_ratio"] ?? ""),
                   abs(reported - expectedSplit) > 0.005 {
                    session?.updateSplit(expectedSplit, expectedPath: path)
                }
            }
        }
        if fi == "rife", fiEffectActive, lastAppliedRifeDRBA >= 0,
           let reportedDRBA = Double(meta("iive-rife")["drba"] ?? ""),
           abs(reportedDRBA - lastAppliedRifeDRBA) > 0.01 {
            session?.setRifeDRBA(lastAppliedRifeDRBA)
        }
        if let isRec = value["metrics-recording"] as? Bool {
            if recordingMetrics != isRec { recordingMetrics = isRec }
            let samples = (value["metrics-samples"] as? NSNumber)?.intValue ?? 0
            if recordedMetricsSamples != samples { recordedMetricsSamples = samples }
            if isRec, let url = lastMetricsURL {
                let nextStatus = "Recording · \(samples) samples · \(url.lastPathComponent)"
                if metricsStatus != nextStatus { metricsStatus = nextStatus }
            }
        }
        menuState.sync(from: self)
        nowPlaying.sync(from: self)
        windowModes.syncSystemPiPPlaybackState(self)
        let effectiveOutputFPS: Double = {
            if let vf = number("estimated-vf-fps"), vf.isFinite, vf >= 10.0, vf <= 240.0 { return vf }
            if let cf = number("container-fps"), cf.isFinite, cf >= 10.0, cf <= 240.0 { return cf * max(0.25, speed) }
            return 0
        }()
        videoView?.setPreferredContentFPS(effectiveOutputFPS, paused: paused || !loaded || !hasMotionVideo || systemHDRActive)
        let activityKey = "\(loaded)|\(paused)|\(hasMotionVideo)|\(audioOnly)|\(path)|\(title)"
        if activityKey != lastSystemActivityKey {
            lastSystemActivityKey = activityKey
            PlayerWindowRegistry.shared.syncSleepAssertion()
            if PlayerWindowRegistry.shared.activeModel === self {
                PlayerUserActivityController.shared.update(
                    path: path,
                    title: title,
                    loaded: loaded
                )
            }
        }
        if now - lastSave > 10 { savePosition() }
        let hdrKey = "\(path)|\((value["media-epoch"] as? NSNumber)?.uint64Value ?? 0)"
        let transfer = (source["gamma"] as? String ?? "").lowercased()
        // Key base color/EDR config separately from live headroom so XDR brightness shifts
        // take the zero-rebuild target-peak fast-path without re-applying subtitle configs.
        let edrSyncKey = "\(isHDRSource)|\(isSDREDRBoostActive)|\(sdrEDRHighlightBoost)|\(isDolbyVision)|\(transfer)|\(systemHDRActive)|\(mpvEDREnabled)|\(Int((mpvEDRHeadroomScale * 100).rounded()))|\(mpvToneMapping)|\(mpvGamutMapping)|\(colorProfile)"
        if loaded && edrSyncKey != lastEDRConfigKey {
            lastEDRConfigKey = edrSyncKey
            applyColorProfile()
            applySubtitleAppearance()
        } else if loaded && (isHDRSource || isSDREDRBoostActive) && mpvEDREnabled && !systemHDRActive {
            applyColorProfile()
        }
        if automaticSystemHDR, !systemHDRActive, loaded, hasMotionVideo,
           path.hasPrefix("/"), ["mp4", "mov", "m4v"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()),
           ["pq", "hlg", "smpte2084", "arib-std-b67"].contains(transfer) || isDolbyVision,
           systemHDRAttempt != hdrKey {
            systemHDRAttempt = hdrKey
            // Defer past snapshot application; never re-enter receive/queue mutation.
            Task { @MainActor [weak self] in
                guard let self, self.loaded, self.automaticSystemHDR,
                      "\(self.path)|\((self.snapshot["media-epoch"] as? NSNumber)?.uint64Value ?? 0)" == hdrKey else { return }
                self.openSystemHDRPlayback()
            }
        }
    }
    private static func makeNFOSignals(from metadata: MediaNFOMetadata?) -> PlayerEnhancementPlanner.NFOAnimeSignals? {
        guard let metadata, metadata.hasContent else { return nil }
        return PlayerEnhancementPlanner.NFOAnimeSignals(
            title: metadata.title,
            originalTitle: metadata.originalTitle,
            genres: metadata.genres,
            tags: metadata.tags,
            studio: metadata.studio,
            plot: metadata.plot
        )
    }

    func applyRemoteNFOSignals(_ metadata: MediaNFOMetadata, forKey key: String) {
        guard !key.isEmpty, let signals = Self.makeNFOSignals(from: metadata) else { return }
        MediaNFOCache.shared.store(key, value: metadata)
        guard path == key else { return }
        contentTypeNFO = signals
        lastAutoProfileKey = ""
        applyAutoEnhancementProfileIfNeeded()
        apply()
    }

    private func scheduleContentTypeAnalysisIfNeeded(for targetPath: String, duration targetDuration: Double) {
        guard !targetPath.isEmpty else { return }
        guard contentTypeAnalysisPath != targetPath else { return }
        contentTypeAnalysisTask?.cancel()
        contentTypeAnalysisPath = targetPath

        if let cachedVisual = visualScoreCache[targetPath] {
            contentTypeVisualScore = cachedVisual
        }

        let isLocal = targetPath.hasPrefix("/")
        if !isLocal {
            // Remote streams (WebDAV / Jellyfin / Emby / Plex / HTTP):
            // perform lightweight one-shot visual scoring from the live mpv framebuffer
            // ~2.2s after playback starts, with one fallback retry if the first frame is solid/fade.
            guard visualScoreCache[targetPath] == nil else { return }
            contentTypeAnalysisTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(2200)) } catch { return }
                var visualScore: Double? = nil
                for attempt in 0..<2 {
                    guard !Task.isCancelled, let self,
                          self.path == targetPath, self.loaded, self.hasMotionVideo, !self.systemHDRActive,
                          let activeSession = self.session else {
                        return
                    }
                    visualScore = await withCheckedContinuation { continuation in
                        activeSession.captureAnalysisFrame { image in
                            let score = image.flatMap { AnimeVisualClassifier.score(image: $0) }
                            continuation.resume(returning: score)
                        }
                    }
                    if visualScore != nil || attempt == 1 { break }
                    do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
                }
                guard !Task.isCancelled, let self, self.path == targetPath, let visualScore else { return }
                if self.visualScoreCache.count >= 128 { self.visualScoreCache.removeAll() }
                self.visualScoreCache[targetPath] = visualScore
                if self.contentTypeVisualScore != visualScore {
                    self.contentTypeVisualScore = visualScore
                    let prevSR = self.sr, prevFI = self.fi, prevFactor = self.appleFIFactor
                    let prevAnime = self.detectedAnimeResult.isAnime
                    self.applyAutoEnhancementProfileIfNeeded()
                    if self.sr != prevSR || self.fi != prevFI || self.appleFIFactor != prevFactor || self.detectedAnimeResult.isAnime != prevAnime {
                        self.scheduleApply()
                    }
                }
            }
            return
        }

        let nfoCached = MediaNFOCache.shared.lookup(targetPath)
        if nfoCached.found {
            contentTypeNFO = Self.makeNFOSignals(from: nfoCached.value)
        }
        let needsVisual = visualScoreCache[targetPath] == nil && targetDuration >= 10
        let needsNFO = !nfoCached.found
        guard needsVisual || needsNFO else { return }

        contentTypeAnalysisTask = Task(priority: .utility) { [weak self] in
            // Yield briefly so initial video decode & vo_gpu_next shader startup are never contended.
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            if Task.isCancelled { return }
            var loadedNFO: PlayerEnhancementPlanner.NFOAnimeSignals? = nil
            if needsNFO {
                let snapshot = await MediaNFOCache.shared.localSnapshot(for: targetPath)
                if Task.isCancelled { return }
                MediaNFOCache.shared.store(targetPath, value: snapshot.metadata)
                loadedNFO = Self.makeNFOSignals(from: snapshot.metadata)
            }

            var visualScore: Double? = nil
            if needsVisual {
                visualScore = await Task.detached(priority: .utility) { () -> Double? in
                    let reader = IIVELocalVideoPreview()
                    defer { reader.close() }
                    let fractions: [Double] = [0.16, 0.32, 0.48, 0.64, 0.80]
                    var frameScores: [Double] = []
                    frameScores.reserveCapacity(fractions.count)
                    for frac in fractions {
                        if Task.isCancelled {
                            reader.cancel()
                            return nil
                        }
                        let ts = max(2.0, min(targetDuration - 2.0, targetDuration * frac))
                        if let frame = reader.readKeyframePath(targetPath, seconds: ts),
                           let s = AnimeVisualClassifier.score(image: frame.image) {
                            frameScores.append(s)
                        }
                    }
                    return AnimeVisualClassifier.aggregate(scores: frameScores)
                }.value
            }

            if Task.isCancelled { return }
            await MainActor.run { [weak self] in
                guard let self, self.path == targetPath else { return }
                var updated = false
                if needsNFO, self.contentTypeNFO != loadedNFO {
                    self.contentTypeNFO = loadedNFO
                    updated = true
                }
                if let visualScore {
                    if self.visualScoreCache.count >= 128 { self.visualScoreCache.removeAll() }
                    self.visualScoreCache[targetPath] = visualScore
                    if self.contentTypeVisualScore != visualScore {
                        self.contentTypeVisualScore = visualScore
                        updated = true
                    }
                }
                if updated {
                    let prevSR = self.sr, prevFI = self.fi, prevFactor = self.appleFIFactor
                    let prevAnime = self.detectedAnimeResult.isAnime
                    self.applyAutoEnhancementProfileIfNeeded()
                    if self.sr != prevSR || self.fi != prevFI || self.appleFIFactor != prevFactor || self.detectedAnimeResult.isAnime != prevAnime {
                        self.scheduleApply()
                    }
                }
            }
        }
    }

    func applyAutoEnhancementProfileIfNeeded() {
        guard loaded, hasMotionVideo, !systemHDRActive else { return }
        guard EnhancementInputReadiness.ready(
            source: source, fps: number("container-fps"), started: telemetry.raw["media-started"] as? Bool == true
        ) else { return }
        scheduleContentTypeAnalysisIfNeeded(for: path, duration: duration)
        let rawW = (source["w"] as? NSNumber)?.doubleValue ?? 0
        let rawH = (source["h"] as? NSNumber)?.doubleValue ?? 0
        let metadataDict = telemetry.raw["metadata"] as? [String: String] ?? [:]
        let trackList = telemetry.raw["track-list"] as? [[String: Any]] ?? []
        let chapterTitles = effectiveChapters.map(\.title)
        let fpsValue = number("container-fps") ?? 0
        let effectiveNFO = contentTypeNFO ?? Self.makeNFOSignals(from: MediaNFOCache.shared.lookup(path).value)
        let effectiveVisualScore = contentTypeVisualScore ?? visualScoreCache[path]
        let detected = PlayerEnhancementPlanner.detectAnime(
            path: path,
            metadata: metadataDict,
            tracks: trackList,
            chapters: chapterTitles,
            duration: duration,
            fps: fpsValue,
            rawWidth: rawW,
            rawHeight: rawH,
            override: animeClassificationOverride,
            nfo: effectiveNFO,
            visualAnimeScore: effectiveVisualScore
        )
        if detectedAnimeResult != detected { detectedAnimeResult = detected }
        guard autoEnhancementProfile, master, !fallback else { return }
        let input = PlayerEnhancementPlanner.AutoProfileInput(
            path: path,
            rawWidth: rawW,
            rawHeight: rawH,
            fps: fpsValue,
            isHDR: isHDRSource,
            isDolbyVision: isDolbyVision,
            isDolbyVisionProfile8: isDolbyVisionProfile8,
            sdr: sdr,
            appleFIHDRSupported: appleFIHDRSupported,
            appleFISupported: valueBool("apple-fi-supported"),
            videoBitrate: number("video-bitrate") ?? 0,
            activeRendererBackend: activeRendererBackend,
            metadata: metadataDict,
            tracks: trackList,
            chapters: chapterTitles,
            duration: duration,
            bitDepth: sourceBitDepth,
            animeOverride: animeClassificationOverride,
            nfo: effectiveNFO,
            visualAnimeScore: effectiveVisualScore,
            displayRefreshHz: currentDisplayRefreshHz()
        )
        guard let rec = PlayerEnhancementPlanner.recommendAutoProfile(input), rec.key != lastAutoProfileKey else { return }
        lastAutoProfileKey = rec.key

        var summary = rec.summary
        if fiManualSelectionPinned {
            summary = summary
                .replacingOccurrences(of: " + Apple FI 2×", with: "")
                .replacingOccurrences(of: " + Apple FI 4×", with: "")
            switch fi {
            case "rife": summary += " · RIFE"
            case "apple": summary += " · Apple FI \(appleFIFactor)×"
            case "off": summary += " · FI Off"
            default: break
            }
        }
        let animeDebandMode = rec.animeDetection.isAnime
        let needDebandSync = (lastAutoDebandValue != rec.lowBitrateDeband) || (lastAppliedDebandAnimeState != animeDebandMode)
        if needDebandSync {
            lastAutoDebandValue = rec.lowBitrateDeband
            lastAppliedDebandAnimeState = animeDebandMode
            applyDeband()
        }
        if !mpvDebandEnabled && rec.lowBitrateDeband {
            summary += " · Deband"
        }

        if autoProfileSummary != summary { autoProfileSummary = summary }
        let targetFI = fiManualSelectionPinned ? fi : rec.targetFI
        let targetFactor = fiManualSelectionPinned ? appleFIFactor : rec.targetFactor
        let changed = (sr != rec.targetSR) || (fi != targetFI) || (targetFI == "apple" && appleFIFactor != targetFactor)
        if changed {
            let prevReady = preferencesReady
            preferencesReady = false
            sr = rec.targetSR
            fi = targetFI
            if targetFI == "apple" { appleFIFactor = targetFactor }
            if !supportsSplitComparison && srCompare { srCompare = false }
            preferencesReady = prevReady
            // Commit synchronously so the immediately following apply() builds the final filter chain in a single pass.
            rifePerformance.reset()
            defaults.set(sr, forKey: "sr")
            if !fiManualSelectionPinned {
                defaults.set(fi, forKey: "fi")
                defaults.set(appleFIFactor, forKey: "appleFIFactor")
            }
            srScaleEligible = false
            shaderFailed = false; unverifiedSamples = 0; badSamples = 0; settledSamples = 0
            if fallback { fallback = false }
            configureTask?.cancel(); configureTask = nil
            broadcastSharedSettings()
        }
    }
    func apply() {
        if systemHDRActive {
            let bypass = String(localized: "Unavailable · system HDR playback")
            if srStatus != bypass { srStatus = bypass }
            if fiStatus != bypass { fiStatus = bypass }
            return
        }
        // Loading snapshots have incomplete color/track data. Keep the existing
        // filter configuration until the new file can be evaluated once, rather
        // than sending an empty chain followed by a second rebuild/seek.
        guard loaded else { return }
        guard session != nil, !windowTransition, !liveResizing, ProcessInfo.processInfo.systemUptime >= enhancementPlanResumeAt else { return }
        if deinterlaceMode == "no", lastDeinterlaceMode != "no" {
            command(["set", "deinterlace", "no"]); lastDeinterlaceMode = "no"
        }
        applyDecoder()
        // FILE_LOADED alone is not proof that the current decoder's parameters
        // have arrived. Removing then re-adding the same chain here causes two
        // exact seeks and needless model warmup. Native filters still validate
        // each input frame (including HDR) while this decision is deferred.
        let isKnownAudioPath = !path.isEmpty && FolderMedia.audioExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
        let waitingForInitialParams = !isKnownAudioPath && (telemetry.raw["media-started"] as? Bool != true)
        if master && !fallback && (fi != "off" || sr != "off" || (Self.sdrEDRHighlightBoostAvailable && sdrEDRHighlightBoost)) && (hasMotionVideo || waitingForInitialParams) && !EnhancementInputReadiness.ready(
            source: source, fps: number("container-fps"), started: telemetry.raw["media-started"] as? Bool == true) {
            if fi != "off" { fiStatus = "Waiting for video parameters" }
            if sr != "off" { srStatus = "Waiting for video parameters" }
            return
        }
        let performanceState = ["requested_tier": tier,
                                "effective_tier": rifePerformance.stage == .off ? "off" : rifePerformance.effectiveTier(tier),
                                "stage": rifePerformance.stage.rawValue,
                                "reason": rifePerformance.reason,
                                "evaluation_hold": performanceContinuity.reason,
                                "automatic": automatic ? "yes" : "no"]
        if performanceState != lastPerformanceState {
            session?.setRIFEPerformanceState(performanceState)
            lastPerformanceState = performanceState
        }
        let rawW = (source["w"] as? NSNumber)?.doubleValue ?? 0
        let rawH = (source["h"] as? NSNumber)?.doubleValue ?? 0
        let planInput = PlayerEnhancementPlanner.FilterPlanInput(
            path: path,
            master: master,
            fallback: fallback,
            loaded: loaded,
            hasMotionVideo: hasMotionVideo,
            paused: paused,
            automatic: automatic,
            sr: sr,
            fi: fi,
            tier: tier,
            targetFPS: targetFPS,
            appleFIFactor: appleFIFactor,
            effectiveAppleFIQuality: effectiveAppleFIQuality,
            rifeStage: rifePerformance.stage,
            effectiveRifeTier: rifePerformance.effectiveTier(tier),
            effectiveRifeFactor: rifePerformance.effectiveFactor(targetFPS == 4 ? 4 : 2),
            effectiveAppleFactorRequested: rifePerformance.effectiveFactor(appleFIFactor),
            srMinimumScale: srMinimumScale,
            dynamicSRScale: dynamicSRScale,
            srMaximumHeight: srMaximumHeight,
            fiMaximumFPS: fiMaximumFPS,
            fiMaximumHeight: fiMaximumHeight,
            animeAdaptiveDecimation: animeAdaptiveDecimation,
            isAnimeSource: detectedAnimeResult.isAnime,
            autoEnhancementProfile: autoEnhancementProfile,
            rifeDRBAMode: rifeDRBAMode,
            videoBitrate: number("video-bitrate") ?? 0,
            sourceBitDepth: sourceBitDepth,
            sdrEDRHighlightBoost: isSDREDRBoostActive,
            sdrEDRBoostEngine: Self.sdrEDRHighlightBoostAvailable ? sdrEDRBoostEngine : "neural",
            sdrEDRBoostStrength: isSDREDRBoostActive ? sdrEDRBoostStrength : 1.0,
            sdrEDRBaseNits: sdrEDRBaseNits(),
            sdrEDRPeakNits: Double(mpvEDRPeakNits),
            bilateralModelAvailable: PlayerEnhancementPlanner.isBilateralModelAvailable(),
            autoDownsampleLowEffectiveSource: autoDownsampleLowEffectiveSource,
            effectiveSourceProfile: effectiveSourceProfile,
            deinterlaceMode: deinterlaceMode,
            dolbyVisionMapping: dolbyVisionMapping,
            srCompare: srCompare,
            srSplitRatio: srSplitRatio,
            supportsSRComparison: supportsSRComparison,
            shaderFailed: shaderFailed,
            prevSRScaleEligible: srScaleEligible,
            prevLastDynamicMetalFXScale: lastDynamicMetalFXScale,
            sdr: sdr,
            isHDRSource: isHDRSource,
            isDolbyVision: isDolbyVision,
            isDolbyVisionProfile8: isDolbyVisionProfile8,
            nativeSRColorSupported: nativeSRColorSupported,
            metalSRColorSupported: metalSRColorSupported,
            appleFIHDRSupported: appleFIHDRSupported,
            hdrSRColorSupported: hdrSRColorSupported,
            appleFISupported: valueBool("apple-fi-supported"),
            appleSRScales: telemetry.raw["apple-sr-scales"] as? [Double] ?? [],
            containerFPS: number("container-fps") ?? 0,
            rawWidth: rawW,
            rawHeight: rawH,
            rawDW: (source["dw"] as? NSNumber)?.doubleValue ?? rawW,
            rawDH: (source["dh"] as? NSNumber)?.doubleValue ?? rawH,
            viewportWidth: number("viewport-width"),
            viewportHeight: number("viewport-height"),
            voPassesDescription: String(describing: telemetry.raw["vo-passes"] ?? ""),
            rifeMeta: meta("iive-rife"),
            fiMeta: meta("iive-fi"),
            srMeta: meta("iive-sr")
        )
        let output = PlayerEnhancementPlanner.buildPlan(planInput)
        srScaleEligible = output.nextSRScaleEligible
        lastDynamicMetalFXScale = output.nextLastDynamicMetalFXScale
        if fiStatus != output.fiStatus { fiStatus = output.fiStatus }
        if srStatus != output.srStatus { srStatus = output.srStatus }
        if preScaleActiveLabel != output.preScaleActiveLabel { preScaleActiveLabel = output.preScaleActiveLabel }
        if preFPSActiveLabel != output.preFPSActiveLabel { preFPSActiveLabel = output.preFPSActiveLabel }
        if srEffectActive != output.srEffectActive { srEffectActive = output.srEffectActive }
        if fiEffectActive != output.fiEffectActive { fiEffectActive = output.fiEffectActive }
        if activeFIDisplayTag != output.activeFIDisplayTag { activeFIDisplayTag = output.activeFIDisplayTag }
        activeAppliedFilters = output.filters
        activeAppliedShaders = output.shaders
        let plan = output.filters.joined(separator: ",") + "|" + output.shaders.joined(separator: ";")
        if plan != lastPlan {
            let currentEpoch = (telemetry.raw["media-epoch"] as? NSNumber)?.uint64Value ?? 0
            session?.applyFilters(output.filters, shaders: output.shaders, expectedEpoch: currentEpoch); lastPlan = plan; settledSamples = 0
            lastAppliedRifeDRBA = -1.0
            lastAppliedShaderAdaptiveKey = ""
            lastAppliedBilateralKey = ""
            if srCompare && supportsSplitComparison {
                session?.updateSplit(srSplitRatio, expectedPath: path)
            }
        }
        syncAdaptiveAnimeShaderParams()
        if abs(output.rifeDRBAStrength - lastAppliedRifeDRBA) > 1e-4 {
            session?.setRifeDRBA(output.rifeDRBAStrength)
            lastAppliedRifeDRBA = output.rifeDRBAStrength
        }
        if lastDeinterlaceMode != deinterlaceMode {
            command(["set", "deinterlace", deinterlaceMode]); lastDeinterlaceMode = deinterlaceMode
        }
        applyAudioEnhancement()
    }
    var activeMetalFXDisplayLabel: String {
        let factor = (dynamicSRScale && preScaleActiveLabel.isEmpty && lastDynamicMetalFXScale >= 1.25) ? lastDynamicMetalFXScale : 2.0
        return "MetalFX \(PlayerEnhancementPlanner.formatScaleFactor(factor))"
    }
    private func valueBool(_ key: String) -> Bool { telemetry.raw[key] as? Bool ?? false }
    /// Runs directly on a high-priority background queue so mpv's `on_load` hook never waits on MainActor UI layout.
    nonisolated private func prepareLocalPlaybackOffMain(_ file: String, hook: UInt64, session currentSession: MPVSession) {
        let defaults = UserDefaults.standard
        let wantsResume = defaults.object(forKey: "resumePlayback") as? Bool ?? true
        let wantsSelections = defaults.object(forKey: "rememberMediaSelections") as? Bool ?? true
        skipResumeLock.lock()
        let skipped = (_skipResumePath == file)
        _skipResumePath = nil
        skipResumeLock.unlock()
        let shouldResume = wantsResume && !skipped

        var options: [String: String] = wantsSelections ? ["speed": "1"] : [:]
        var resolvedStamp: PlaybackFileStamp? = nil
        var resolvedRecord: PlaybackMemoryRecord? = nil
        var stampTimedOut = false

        if wantsResume || wantsSelections {
            let legacyPos: Double? = shouldResume ? (defaults.dictionary(forKey: "positions")?[file] as? Double) : nil
            let hasCandidate = playbackMemory.hasCandidateRecord(for: file) || (legacyPos.map { $0.isFinite && $0 > 5 } ?? false)
            if !hasCandidate {
                // Fast path: brand-new file with no saved memory — release mpv's on_load hook immediately
                // without waiting for filesystem stat (avoids SMB/NAS latency on first-play).
                currentSession.finishLocalHook(hook, options: options)
                resolvedStamp = PlaybackFileStamp.read(file)
            } else {
                // Bounded stat budget (120 ms) so local SSDs resume seamlessly while slow/sleeping NAS
                // mounts never stall playback startup.
                final class StampBox: @unchecked Sendable {
                    let lock = NSLock()
                    var value: PlaybackFileStamp?
                }
                let sem = DispatchSemaphore(value: 0)
                let box = StampBox()
                DispatchQueue.global(qos: .userInitiated).async {
                    let s = PlaybackFileStamp.read(file)
                    box.lock.lock()
                    box.value = s
                    box.lock.unlock()
                    sem.signal()
                }
                if sem.wait(timeout: .now() + .milliseconds(120)) == .success {
                    box.lock.lock()
                    resolvedStamp = box.value
                    box.lock.unlock()
                    if let stamp = resolvedStamp, let record = playbackMemory.threadSafeRecord(for: file, stamp: stamp) {
                        resolvedRecord = record
                        options.merge(record.options(resume: shouldResume, selections: wantsSelections)) { _, saved in saved }
                    } else if shouldResume, resolvedStamp != nil, let old = legacyPos, old.isFinite, old > 5 {
                        options["start"] = String(old)
                    }
                } else {
                    stampTimedOut = true
                }
                currentSession.finishLocalHook(hook, options: options)
                if stampTimedOut {
                    resolvedStamp = PlaybackFileStamp.read(file)
                }
            }
        } else {
            currentSession.finishLocalHook(hook, options: [:])
        }

        let stampCopy = resolvedStamp
        let recordCopy = resolvedRecord
        let sessionID = ObjectIdentifier(currentSession)
        Task { @MainActor [weak self] in
            guard let self, self.session.map(ObjectIdentifier.init) == sessionID else { return }
            Task { await OnlineMovieLibrary.shared.validate(file) }
            self.savePosition()
            self.localPreparationTask?.cancel()
            guard wantsResume || wantsSelections else {
                self.localMemoryContext = nil
                return
            }
            self.localMemoryContext = stampCopy.map { (file, $0) }
            if wantsSelections, let record = recordCopy, (record.externalSubtitle != nil || record.externalSecondarySubtitle != nil) {
                self.pendingRestoredExternalSubtitles = (file, record.externalSubtitle, record.externalSecondarySubtitle)
            } else {
                self.pendingRestoredExternalSubtitles = nil
            }
            if stampCopy == nil && shouldResume {
                self.osd.show("Playback memory unavailable · opening without resume", symbol: "info.circle")
            }
        }
    }
    private func prepareLocalPlayback(_ file: String, hook: UInt64, session currentSession: MPVSession) {
        // Cached online fields never block decoder startup or trigger network requests.
        Task { await OnlineMovieLibrary.shared.validate(file) }
        savePosition()
        localPreparationTask?.cancel()
        let shouldResume = resumePlayback && skipResumePath != file
        let memoryGeneration = playbackMemoryGeneration
        skipResumePath = nil
        // No file metadata I/O is needed if both memory features are off.
        guard resumePlayback || rememberMediaSelections else {
            localMemoryContext = nil
            currentSession.finishLocalHook(hook, options: [:])
            return
        }
        localPreparationTask = Task { [weak self, weak currentSession] in
            var options: [String: String] = [:]
            // Even cancellation must release the load hook. MPVSession validates
            // the hook ID, so an obsolete callback cannot release a newer hook.
            defer { currentSession?.finishLocalHook(hook, options: options) }
            let stamp: PlaybackFileStamp? = await mediaReadWithDeadline(seconds: 0.75, cancel: {}) {
                PlaybackFileStamp.read(file)
            }
            guard !Task.isCancelled, let self, let currentSession, self.session === currentSession else { return }
            guard self.playbackMemoryGeneration == memoryGeneration else { return }
            self.localMemoryContext = stamp.map { (file, $0) }
            self.pendingRestoredExternalSubtitles = nil
            options = self.rememberMediaSelections ? ["speed": "1"] : [:]
            if let stamp, let record = self.playbackMemory.record(for: file, stamp: stamp) {
                options.merge(record.options(resume: shouldResume, selections: self.rememberMediaSelections)) { _, saved in saved }
                if self.rememberMediaSelections && (record.externalSubtitle != nil || record.externalSecondarySubtitle != nil) {
                    self.pendingRestoredExternalSubtitles = (file, record.externalSubtitle, record.externalSecondarySubtitle)
                }
            } else if shouldResume, stamp != nil,
                      let old = self.defaults.dictionary(forKey: "positions")?[file] as? Double, old.isFinite, old > 5 {
                options["start"] = String(old)
            }
            if stamp == nil && shouldResume {
                self.osd.show("Playback memory unavailable · opening without resume", symbol: "info.circle")
            }
        }
    }

    func dismissResumeNotice() { resumeNotice.dismiss(); resumedFrom = nil }
    func startOverAfterResume() {
        guard resumedFrom != nil, loaded, mediaSeekable else { return }
        if path.hasPrefix("/") {
            playbackMemory.resetPosition(for: path)
            if var legacy = defaults.dictionary(forKey: "positions"), legacy.removeValue(forKey: path) != nil {
                defaults.set(legacy, forKey: "positions")
            }
        } else if let context = remotePlaybackContext, context.key == path {
            remotePlaybackMemory.resetPosition(for: context.identity)
        }
        seek(0)
        osd.show("Seeking to Beginning", symbol: "backward.end.fill")
    }
    func clearPlaybackMemory() {
        SystemTrackMemory.clear()
        playbackMemoryGeneration &+= 1
        playbackMemory.clear()
        remotePlaybackMemory.clear()
        remotePlaybackContext = nil
        // Do not recreate the current file's cleared record on the next tick.
        localMemoryContext = nil
    }
    func clearRemotePlaybackMemory() {
        playbackMemoryGeneration &+= 1
        remotePlaybackMemory.clear(); remotePlaybackContext = nil
        networkResumeStatus = "Saved network progress cleared. New records begin when you reopen media."
    }
    func saveSystemHDRReturn(_ result: SystemPlaybackReturn, restoring: Bool) {
        savePosition(overridePosition: result.position, overrideSpeed: result.speed)
        // A replacement/close must not overwrite the handoff position with mpv's paused frame.
        if !restoring, localMemoryContext?.path == path { localMemoryContext = nil }
    }
    func savePosition(overridePosition: Double? = nil, overrideSpeed: Double? = nil, isStopping: Bool = false) {
        let position = overridePosition ?? (systemHDRActive ? systemHDRPlayback.currentPosition : self.position)
        let speed = overrideSpeed ?? (systemHDRActive && !systemHDRPlayback.isPaused ? systemHDRPlayback.playbackRate : self.speed)
        lastSave = ProcessInfo.processInfo.systemUptime
        if loaded, let ms = activeMediaServerPlayback, path == ms.streamURL, position.isFinite, position >= 0 {
            let isPausedNow = paused
            let effectiveDuration = (duration.isFinite && duration > 0) ? duration : ms.durationSeconds
            onMediaServerProgressUpdate?(ms.itemID, position)
            if isStopping { activeMediaServerPlayback = nil }
            if position > 0 || isStopping {
                Task.detached(priority: .utility) {
                    if ms.kind == .plex {
                        await MediaServerAPI.reportPlexProgress(
                            baseURL: ms.baseURL,
                            token: ms.token,
                            ratingKey: ms.itemID,
                            positionSeconds: position,
                            durationSeconds: effectiveDuration,
                            isPaused: isPausedNow,
                            isStopped: isStopping
                        )
                    } else {
                        await MediaServerAPI.reportJellyfinProgress(
                            baseURL: ms.baseURL,
                            token: ms.token,
                            itemID: ms.itemID,
                            positionSeconds: position,
                            isPaused: isPausedNow,
                            isStopped: isStopping
                        )
                    }
                }
            }
        }
        if loaded, resumePlayback, rememberNetworkProgress, let context = remotePlaybackContext,
           context.key == path, snapshot["seekable"] as? Bool == true, !networkReconnecting,
           snapshot["media-started"] as? Bool == true, snapshot["seeking"] as? Bool != true, scrubPath == nil, timeline.pendingSeek == nil {
            remotePlaybackMemory.save(identity: context.identity, revision: context.revision,
                                      position: position, duration: duration)
        }
        guard loaded, resumePlayback || rememberMediaSelections, let context = localMemoryContext,
              context.path == path, duration.isFinite, duration > 0, position.isFinite,
              scrubPath == nil, timeline.pendingSeek == nil, snapshot["seeking"] as? Bool != true else { return }
        let tracks = snapshot["track-list"] as? [[String: Any]] ?? []
        func memorySelection(_ id: String, type: String, slot: Int = 0) -> String {
            guard systemHDRActive || (Int(id) ?? 0) <= -1000 else { return id }
            return tracks.first { $0["type"] as? String == type && $0["selected"] as? Bool == true &&
                (type != "sub" || ($0["main-selection"] as? Int ?? 0) == slot) }
                .flatMap { ($0["id"] as? Int).map(String.init) } ?? "no"
        }
        let primarySubSelection = memorySelection(subtitleID, type: "sub")
        let secondarySubSelection = memorySelection(secondarySubtitleID, type: "sub", slot: 1)
        let record = PlaybackMemoryRecord(stamp: context.stamp, updated: Date(),
            position: resumePlayback && position < duration - 10 ? max(0, position) : 0, speed: rememberMediaSelections ? speed : 1,
            audio: rememberMediaSelections ? PlaybackMemoryRecord.embeddedSelection(memorySelection(audioID, type: "audio"), type: "audio", tracks: tracks) : nil,
            subtitle: rememberMediaSelections ? PlaybackMemoryRecord.embeddedSelection(primarySubSelection, type: "sub", tracks: tracks) : nil,
            secondarySubtitle: rememberMediaSelections ? PlaybackMemoryRecord.embeddedSelection(secondarySubSelection, type: "sub", tracks: tracks) : nil,
            externalSubtitle: rememberMediaSelections ? PlaybackMemoryRecord.externalSubtitlePath(primarySubSelection, tracks: tracks) : nil,
            externalSecondarySubtitle: rememberMediaSelections ? PlaybackMemoryRecord.externalSubtitlePath(secondarySubSelection, tracks: tracks) : nil)
        playbackMemory.save(record, for: path)
        // Retire migrated entries so a replaced file cannot resurrect old progress.
        if var legacy = defaults.dictionary(forKey: "positions"), legacy.removeValue(forKey: path) != nil {
            defaults.set(legacy, forKey: "positions")
        }
    }

    private func updateTransportArtwork(for nextPath: String, allowRead: Bool) {
        guard nextPath != transportArtworkPath else { return }
        transportArtworkPath = nextPath
        transportArtworkTask?.cancel()
        transportArtworkTask = nil
        guard nextPath.hasPrefix("/") else {
            if transportArtwork != nil { transportArtwork = nil }
            return
        }
        let cached = QueueMetadataCache.cachedDedicatedArtwork(nextPath)
        if cached.found {
            if transportArtwork !== cached.image { transportArtwork = cached.image }
            return
        }
        if transportArtwork != nil { transportArtwork = nil }
        guard allowRead else {
            // A later ready snapshot retries; no cover probe competes with first-frame I/O.
            transportArtworkPath = ""
            return
        }
        transportArtworkTask = Task.detached(priority: .utility) { [weak self] in
            // Let decoder startup take priority; rapid switches cancel before artwork I/O.
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            let dedicated = QueueMetadataCache.dedicatedArtwork(nextPath, maxPixels: 900)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.transportArtworkPath == nextPath else { return }
                self.transportArtwork = dedicated
                self.transportArtworkTask = nil
            }
        }
    }
    func applyUpdatedCover(_ image: NSImage, for targetPath: String) {
        guard path == targetPath || URL(fileURLWithPath: path).standardizedFileURL == URL(fileURLWithPath: targetPath).standardizedFileURL else { return }
        transportArtworkTask?.cancel()
        transportArtworkTask = nil
        transportArtworkPath = path
        transportArtwork = image
    }

    func shutdown() { configureTask?.cancel(); configureTask = nil; applyTask?.cancel(); applyTask = nil; systemHDRPlayback.close(restoring: false); effectiveSourceTask?.cancel(); effectiveSourceTask = nil; effectiveSourceKey = ""; nextPrewarmTask?.cancel(); nextPrewarmTask = nil; nextPrewarmKey = ""; fsrPrewarmTask?.cancel(); fsrPrewarmTask = nil; fsrPrewarmKey = ""; contentTypeAnalysisTask?.cancel(); contentTypeAnalysisTask = nil; contentTypeAnalysisPath = ""; contentTypeNFO = nil; contentTypeVisualScore = nil; effectiveSourceProfile = nil; effectiveSourceAnalyzing = false; preScaleActiveLabel = ""; preFPSActiveLabel = ""; srEffectActive = false; fiEffectActive = false; activeFIDisplayTag = ""; subtitleDiscoveryTask?.cancel(); subtitleDiscoveryTask = nil; introOutroTask?.cancel(); introOutroTask = nil; introOutroRequestKey = ""; chapterAnalysisTask?.cancel(); chapterAnalysisTask = nil; chapterWriteTask?.cancel(); chapterWriteTask = nil; folderBatchTask?.cancel(); folderBatchTask = nil; folderBatchBusy = false; folderBatchPaused = false; folderBatchETA = ""; folderBatchItems = []; ManagedProcessRunner.terminateAll(); chapterAnalysisKey = ""; chapterAnalysisBusy = false; chapterWriteBusy = false; chapterAnalysisProgress = 0; chapterAnalysisEngineUsed = .native; chapterAnalysisAccuracyUsed = .balanced; chapterAnalysisStatus = ""; generatedChapters = []; chapterSummaries = [:]; tagRecommendationTask?.cancel(); tagRecommendationTask = nil; tagRecommendationKey = ""; tagRecommendationBusy = false; tagRecommendationProgress = 0; tagRecommendationEngineUsed = .native; tagRecommendationStatus = ""; recommendedTags = []; recommendedTagOverview = ""; selectedRecommendedTags = []; skipSegments = []; dismissedSkipSegmentIDs = []; autoSkippedSegmentIDs = []; mediaSwitch = MediaSwitchPresentation(); playbackGeometry.reset(); windowLifecycle.resetTransientState(); savePosition(isStopping: true); playbackActivity = .idle; resumeNotice = PlaybackResumeNotice(); resumedFrom = nil; remotePlaybackContext = nil; activeMediaServerPlayback = nil; mediaServerQueueMetadata.removeAll(); onMediaServerProgressUpdate = nil; networkResumeStatus = ""; localPreparationTask?.cancel(); localPreparationTask = nil; localMemoryContext = nil; networkBuffering = false; networkReconnecting = false; networkRetryAvailable = false; networkRetryAttempt = 0; remoteMetadataDeferred = false; metadataContinuity = PlaybackContinuityGate(); performanceContinuity = PlaybackContinuityGate(); remoteResolution?.cancel(); remoteResolution = nil; remoteEntries.removeAll(); pendingRemote = nil; streamResolving = false; streamResolveMessage = ""; pendingStreamChapters = nil; Task { await remoteMetadata.clear() }; mediaTitleNotice = MediaTitleNotice(); transportTitleHovered = false; transportTitle = ""; transportArtworkTask?.cancel(); transportArtworkTask = nil; transportArtworkPath = ""; transportArtwork = nil; mediaOpening = false; pendingNetwork = nil; showNetworkSheet = false; recordingMetrics = false; recordedMetricsSamples = 0; audioArtwork.clear(); audioOnly = false; hasMotionVideo = false; audioArtist = ""; audioAlbum = ""; cancelScrubbing(); seekPreviewTask?.cancel(); seekPreviewTask = nil; frameActions.close(); liveCaptions.stop(); liveCaptionPlacement = "off"; secondarySubtitleID = "no"; queuePopover = false; quickSettings = false; cancelFolderScan(); queueDateTask?.cancel(); customQueueOrder = []; queueDates = [:]; queueMembership = ""; queueDateMembership = ""; queueOrderRequest = ""; deferredSnapshot = nil; windowModes.prepareForShutdown(self); savePosition(); session?.shutdown(); fileDialogs.shutdown(); windowModes.resetAfterClose(self); session = nil; lastDecoderOption = ""; colorProfileTask?.cancel(); cachedPlaylist = nil; cachedChapters = nil; telemetry.reset(); timeline.reset(); enhancementWarming = false; loaded = false; adaptiveLightGlass = false; muted = false; queue = []; chapters = []; queueIndex = -1; path = ""; title = PlayerIdentity.displayName; paused = true; audioTracks = []; subtitles = []; audioID = "no"; subtitleID = "no"; srStatus = "Off"; fiStatus = "Off"; error = ""; skipResumePath = nil; lastAutoProfileKey = ""; lastAudioDeviceKey = ""; autoProfileSummary = ""; animeClassificationOverride = .auto; detectedAnimeResult = .none; lastPlan = ""; lastAppliedRifeDRBA = -1.0; activeAppliedFilters = []; activeAppliedShaders = []; fileEpoch = ""; menuState.sync(from: self); nowPlaying.clear() }
}
private extension String { var nonempty: String? { isEmpty ? nil : self } }

private func preference(_ key: String, default fallback: Double, range: ClosedRange<Double>) -> Double {
    let value = UserDefaults.standard.object(forKey: key) as? Double ?? fallback
    return value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
}
