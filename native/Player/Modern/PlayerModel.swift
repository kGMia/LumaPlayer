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
        if supportsSRComparison != model.supportsSRComparison { supportsSRComparison = model.supportsSRComparison }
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
                videoView?.setLuminanceSamplingEnabled(!systemHDRActive && chromeTheme == "adaptive" && hasMotionVideo)
                applyColorProfile()
            }
        }
    }
    @Published var automaticSystemHDR = UserDefaults.standard.object(forKey: "automaticSystemHDR") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automaticSystemHDR, forKey: "automaticSystemHDR"); broadcastSharedSettings() }
    }
    @Published var mpvEDREnabled = UserDefaults.standard.object(forKey: "mpvEDREnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(mpvEDREnabled, forKey: "mpvEDREnabled"); applyColorProfile(); broadcastSharedSettings() }
    }
    @Published var mpvEDRHeadroomScale = preference("mpvEDRHeadroomScale", default: 1.0, range: 0.5...1.0) {
        didSet { defaults.set(mpvEDRHeadroomScale, forKey: "mpvEDRHeadroomScale"); applyColorProfile(); broadcastSharedSettings() }
    }
    @Published var mpvToneMapping = UserDefaults.standard.string(forKey: "mpvToneMapping") ?? "bt.2390" {
        didSet { UserDefaults.standard.set(mpvToneMapping, forKey: "mpvToneMapping"); applyColorProfile(); broadcastSharedSettings() }
    }
    @Published var customShortcuts: [String: String] = (UserDefaults.standard.dictionary(forKey: "customShortcuts") as? [String: String]) ?? CustomShortcutAction.defaultMap {
        didSet { defaults.set(customShortcuts, forKey: "customShortcuts"); broadcastSharedSettings() }
    }
    @Published var mpvEDRActive = false
    @Published var mpvEDRPeakNits = 203
    var lastEDRConfigKey = ""
    private var systemHDRAttempt = ""
    func markSystemHDRAttempt() {
        systemHDRAttempt = "\(path)|\((snapshot["media-epoch"] as? NSNumber)?.uint64Value ?? 0)"
    }
    var isHDRSource: Bool {
        guard loaded, hasMotionVideo else { return false }
        let transfer = (source["gamma"] as? String ?? "").lowercased()
        return ["pq", "hlg", "dovi", "smpte2084", "arib-std-b67"].contains(transfer) || isDolbyVision
    }
    var displayEDRHeadroom: Double {
        let screen = videoView?.window?.screen ?? window?.screen ?? NSScreen.main
        let val = Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        return val.isFinite ? max(1.0, val) : 1.0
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
            videoView?.setLuminanceSamplingEnabled(!systemHDRActive && chromeTheme == "adaptive" && hasMotionVideo)
            if !hasMotionVideo { adaptiveLightGlass = false }
        }
    }
    @Published var audioArtist = ""
    @Published var audioAlbum = ""
    private var seekPreviewTask: Task<Void, Never>?
    private var scrubPath: String?
    let telemetry = PlayerTelemetryState()
    let osd = PlayerOSDState()
    let liveCaptions = LiveCaptionController()

    @Published var title = PlayerIdentity.displayName
    @Published var showNetworkSheet = false
    @Published var showExportSheet = false
    @Published var showOnlineSubtitleSheet = false
    let offlineExport = EnhancedOfflineExporter()
    var activeAppliedFilters: [String] = []
    @Published var networkBuffering = false
    @Published var networkReconnecting = false
    @Published var networkRetryAvailable = false
    @Published var networkRetryAttempt = 0
    @Published var rememberNetworkProgress = UserDefaults.standard.object(forKey: "rememberNetworkProgress") as? Bool ?? true {
        didSet { defaults.set(rememberNetworkProgress, forKey: "rememberNetworkProgress"); broadcastSharedSettings() }
    }
    @Published var networkResumeStatus = ""
    let remotePlaybackMemory = RemotePlaybackMemory()
    var remotePlaybackContext: (key: String, identity: String, revision: String)?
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
    @Published private(set) var skipSegments: [MediaSkipSegment] = []
    @Published private(set) var dismissedSkipSegmentIDs: Set<String> = []
    private var autoSkippedSegmentIDs: Set<String> = []
    private var introOutroTask: Task<Void, Never>?
    private var introOutroRequestKey = ""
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
    @Published private(set) var generatedChapters: [MediaChapter] = [] { didSet { menuState.sync(from: self) } }
    @Published private(set) var chapterSummaries: [Int: String] = [:]
    @Published private(set) var chapterAnalysisBusy = false
    @Published private(set) var chapterWriteBusy = false
    @Published private(set) var chapterAnalysisProgress: Double = 0
    @Published private(set) var chapterAnalysisEngineUsed: ChapterAnalysisEngineMode = .native
    @Published private(set) var chapterAnalysisAccuracyUsed: AnalysisAccuracyMode = .balanced
    @Published private(set) var chapterAnalysisStatus = ""
    private var chapterAnalysisTask: Task<Void, Never>?
    private var chapterWriteTask: Task<Void, Never>?
    private var chapterAnalysisKey = ""
    @Published private(set) var recommendedTags: [RecommendedTag] = []
    @Published private(set) var recommendedTagOverview = ""
    @Published var selectedRecommendedTags: Set<String> = []
    @Published private(set) var tagRecommendationBusy = false
    @Published private(set) var tagRecommendationProgress: Double = 0
    @Published private(set) var tagRecommendationEngineUsed: ChapterAnalysisEngineMode = .native
    @Published private(set) var tagRecommendationStatus = ""
    private var tagRecommendationTask: Task<Void, Never>?
    private var tagRecommendationKey = ""
    @Published private(set) var folderBatchBusy = false
    @Published private(set) var folderBatchPaused = false
    @Published private(set) var folderBatchProgress: Double = 0
    @Published private(set) var folderBatchStatus = ""
    @Published private(set) var folderBatchSummary = ""
    @Published private(set) var folderBatchCurrentFile = ""
    @Published private(set) var folderBatchETA = ""
    @Published private(set) var folderBatchCompletedCount = 0
    @Published private(set) var folderBatchTotalCount = 0
    @Published private(set) var folderBatchSkippedCount = 0
    @Published private(set) var folderBatchFailedCount = 0
    @Published private(set) var folderBatchItems: [BatchAnalysisItem] = []
    @Published var folderBatchPauseWhilePlaying = UserDefaults.standard.bool(forKey: "folderBatchPauseWhilePlaying") {
        didSet { defaults.set(folderBatchPauseWhilePlaying, forKey: "folderBatchPauseWhilePlaying") }
    }
    @Published var folderBatchPriority: BatchAnalysisPriority = BatchAnalysisPriority(rawValue: UserDefaults.standard.string(forKey: "folderBatchPriority") ?? "") ?? .balanced {
        didSet { defaults.set(folderBatchPriority.rawValue, forKey: "folderBatchPriority") }
    }
    private var folderBatchLastScope: BatchFolderAnalysisScope = .both
    private var folderBatchLastWriteChapters = false
    private var folderBatchLastSaveTags = false
    private var folderBatchTask: Task<Void, Never>?
    @Published var queueIndex = -1 { didSet { menuState.sync(from: self) } }
    @Published var volume = 50.0
    @Published var speed = 1.0
    @Published var master = true { didSet { if preferencesReady { configure(); applyAudioEnhancement(); menuState.sync(from: self); if !isApplyingSyncedSettings { osd.show(master ? "Enhancement On" : "Enhancement Off", symbol: "sparkles") } } } }
    @Published var sr: String {
        didSet {
            if preferencesReady {
                if !supportsSRComparison && srCompare { srCompare = false }
                configure()
            }
        }
    }
    @Published var fi: String { didSet { if preferencesReady { configure() } } }
    @Published var tier: String { didSet { if preferencesReady { configure() } } }
    @Published var targetFPS: Int { didSet { if preferencesReady { configure() } } }
    @Published var appleFIFactor: Int { didSet { if preferencesReady { configure() } } }
    @Published var appleFIQuality: String { didSet { if preferencesReady { configure() } } }
    @Published var automatic: Bool { didSet { if preferencesReady { configure() } } }
    @Published var srCompare = false {
        didSet {
            guard oldValue != srCompare else { return }
            let ratio = srCompare ? srSplitRatio : 0.0
            scheduleApply()
            if supportsSRComparison {
                session?.updateSplit(ratio, expectedPath: path)
            }
            osd.show(srCompare ? "SR Split Compare On" : "SR Split Compare Off", symbol: "rectangle.split.2x1")
        }
    }
    @Published var srSplitRatio = 0.5 {
        didSet {
            let clamped = min(0.95, max(0.05, srSplitRatio))
            if abs(clamped - srSplitRatio) > 0.0001 {
                srSplitRatio = clamped
                return
            }
            if srCompare && supportsSRComparison {
                session?.updateSplit(srSplitRatio, expectedPath: path)
            }
        }
    }
    var supportsSRComparison: Bool { ["fsrcnnx_metal8", "fsrcnnx_metal16", "metalfx"].contains(sr) }
    var isSRSplitActive: Bool {
        let metadata = meta("iive-sr")
        let colorOK = sr == "metalfx" ? (sdr || appleFIHDRSupported) : metalSRColorSupported
        let backendOK: Bool = {
            if sr == "metalfx" { return ["apple-metalfx", "apple-metalfx-hdr"].contains(metadata["backend"] ?? "") }
            let expected = sr == "fsrcnnx_metal16" ? "fsrcnnx16-mpsgraph" : "fsrcnnx8-mpsgraph"
            return metadata["backend"] == expected
        }()
        return srCompare && supportsSRComparison && master && !fallback && loaded && !miniPlayer && colorOK &&
            backendOK && ["active", "finished"].contains(metadata["state"] ?? "") &&
            (Double(metadata["split_ratio"] ?? "") ?? 0) > 0
    }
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
    @Published var srMaximumHeight = preference("srMaximumHeight", default: 0, range: 0...4320) {
        didSet { if preferencesReady { configure() } }
    }
    @Published var fiMaximumFPS = preference("fiMaximumFPS", default: 30, range: 24...60) {
        didSet { if preferencesReady { configure() } }
    }
    @Published var fiMaximumHeight = preference("fiMaximumHeight", default: 0, range: 0...4320) {
        didSet { if preferencesReady { configure() } }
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
    @Published private(set) var effectiveSourceProfile: EffectiveSourceProfile? = nil
    @Published private(set) var effectiveSourceAnalyzing = false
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
            case "metalfx": stages.append("MetalFX 2×")
            case "fsrcnnx8", "fsrcnnx16": stages.append("FSRCNNX GLSL")
            case "anime_lineart": stages.append("Anime Line-Art 2×")
            default: break
            }
        }
        stages.append(String(localized: "Display"))
        return stages.joined(separator: " → ")
    }
    private var effectiveSourceTask: Task<Void, Never>?
    private var effectiveSourceKey = ""
    private var nextPrewarmTask: Task<Void, Never>?
    private var nextPrewarmKey = ""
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
    var liveResizing = false { didSet { updateTelemetryDemand() } }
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
            videoView?.setLuminanceSamplingEnabled(!systemHDRActive && chromeTheme == "adaptive" && hasMotionVideo)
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
    @Published var captionLanguage = UserDefaults.standard.string(forKey: "captionLanguage") ?? "en-US" {
        didSet { defaults.set(captionLanguage, forKey: "captionLanguage"); updateLiveCaptions(); broadcastSharedSettings() }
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
    private var localMemoryContext: (path: String, stamp: PlaybackFileStamp)?
    private var pendingRestoredExternalSubtitles: (path: String, primary: String?, secondary: String?)?
    private var localPreparationTask: Task<Void, Never>?
    var subtitleDiscoveryTask: Task<Void, Never>?
    var playbackMemoryGeneration: UInt64 = 0
    private var skipResumePath: String?
    private var badSamples = 0
    private var previousDrops = 0.0
    private var settledSamples = 0
    private var rifePerformance = RIFEPerformancePolicy()
    private var lastPerformanceState: [String: String] = [:]
    private var lastSave = 0.0
    private var lastSystemActivityKey = ""
    private var fileEpoch = ""
    private let defaults = UserDefaults.standard
    nonisolated(unsafe) private var menuObservers: [NSObjectProtocol] = []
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
        let nextSR = defaults.string(forKey: "sr") ?? "fsrcnnx_metal8"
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
            let v = defaults.string(forKey: "appleFIQuality") ?? "low_latency"
            return ["low_latency", "normal", "quality"].contains(v) ? v : "low_latency"
        }()
        if appleFIQuality != nextAppleQuality { appleFIQuality = nextAppleQuality; enhancementChanged = true }
        let nextAutomatic = defaults.object(forKey: "automatic") as? Bool ?? true
        if automatic != nextAutomatic { automatic = nextAutomatic; enhancementChanged = true }
        let nextSRScale = preference("srMinimumScale", default: 1.3, range: 1.05...2.0)
        if srMinimumScale != nextSRScale { srMinimumScale = nextSRScale; enhancementChanged = true }
        let nextSRMaxH = preference("srMaximumHeight", default: 0, range: 0...4320)
        if srMaximumHeight != nextSRMaxH { srMaximumHeight = nextSRMaxH; enhancementChanged = true }
        let nextFIMaxFPS = preference("fiMaximumFPS", default: 30, range: 24...60)
        if fiMaximumFPS != nextFIMaxFPS { fiMaximumFPS = nextFIMaxFPS; enhancementChanged = true }
        let nextFIMaxH = preference("fiMaximumHeight", default: 0, range: 0...4320)
        if fiMaximumHeight != nextFIMaxH { fiMaximumHeight = nextFIMaxH; enhancementChanged = true }
        let nextAutoDownsample = defaults.bool(forKey: "autoDownsampleLowEffectiveSource")
        if autoDownsampleLowEffectiveSource != nextAutoDownsample { autoDownsampleLowEffectiveSource = nextAutoDownsample; enhancementChanged = true }
        if enhancementChanged { configure() }

        let nextAutoHDR = defaults.object(forKey: "automaticSystemHDR") as? Bool ?? true
        if automaticSystemHDR != nextAutoHDR { automaticSystemHDR = nextAutoHDR }
        let nextEDRScale = preference("mpvEDRHeadroomScale", default: 1.0, range: 0.5...1.0)
        if abs(mpvEDRHeadroomScale - nextEDRScale) > 0.001 { mpvEDRHeadroomScale = nextEDRScale }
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
        let nextCaptionLang = defaults.string(forKey: "captionLanguage") ?? "en-US"
        if captionLanguage != nextCaptionLang { captionLanguage = nextCaptionLang }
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
    }

    init() {
        // Retire the unstable presenter, including previously persisted opt-in.
        // IIVE_EXPERIMENTAL_EDR is deliberately no longer read by the application.
        UserDefaults.standard.removeObject(forKey: "experimentalEDRPresenter")
        sr = defaults.string(forKey: "sr") ?? "fsrcnnx_metal8"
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
        let savedAppleQuality = defaults.string(forKey: "appleFIQuality") ?? "low_latency"
        appleFIQuality = ["low_latency", "normal", "quality"].contains(savedAppleQuality) ? savedAppleQuality : "low_latency"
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
        if let value = argument("--apple-fi-quality"), ["low_latency", "normal", "quality"].contains(value.lowercased()) {
            appleFIQuality = value.lowercased()
        }
        if let value = argument("--tier"), ["fast", "balanced", "hq"].contains(value) { tier = value }
        if let value = argument("--sr"), ["off", "fsrcnnx8", "fsrcnnx16", "fsrcnnx_metal8", "fsrcnnx_metal16", "apple", "metalfx", "anime_lineart"].contains(value) { sr = value }
        if let value = argument("--fi"), ["off", "rife", "apple"].contains(value) { fi = value }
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
                    self?.applyColorProfile()
                }
            },
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { [weak self] note in
                let senderID = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated {
                    guard let self, let senderID else { return }
                    let matchesMain = self.window.map { ObjectIdentifier($0) == senderID } ?? false
                    let matchesVideo = self.videoView?.window.map { ObjectIdentifier($0) == senderID } ?? false
                    guard matchesMain || matchesVideo else { return }
                    self.applyColorProfile()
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

    deinit {
        for observer in menuObservers { NotificationCenter.default.removeObserver(observer) }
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
        session = MPVSession(view: view)
        guard let session else { error = "Unable to initialize the playback renderer."; return }
        session.onPrepareLocal = { [weak self, weak session] path, hook in
            MainActor.assumeIsolated { if let session { self?.prepareLocalPlayback(path, hook: hook, session: session) } }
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
        view.setLuminanceSamplingEnabled(!systemHDRActive && chromeTheme == "adaptive" && hasMotionVideo)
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
        remoteResolution?.cancel()
        error = ""
        osd.show("Resolving stream…", symbol: "network")
        remoteResolution = Task { @MainActor [weak self] in
            do {
                let request = try await NetworkPlaybackResolver.prepare(url)
                guard !Task.isCancelled, let self else { return }
                self.openNetwork(request, append: append)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.error = NetworkMediaError.message(for: error)
            }
        }
    }
    func open(_ url: URL, resume: Bool = true, scanFolder: Bool = true) {
        guard url.isFileURL else {
            openStreamURL(url, append: false)
            return
        }
        pendingNetwork = nil
        guard session != nil else { pendingQueue = nil; pendingOpen = (url, resume); return }
        savePosition()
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
        cancelScrubbing(); timeline.cancelSeek(); savePosition(); skipResumePath = nil
        fallback = false; lastPlan = ""; settledSamples = 0
    }
    func openNetwork(_ request: NetworkMediaRequest, append: Bool = false) {
        if !append { systemHDRPlayback.close(restoring: false) }
        pendingRemote = nil
        guard let session else { pendingOpen = nil; pendingQueue = nil; pendingNetwork = (request, append); return }
        cancelFolderScan()
        if !append { cancelScrubbing(); timeline.cancelSeek(); savePosition(); skipResumePath = nil; fallback = false; lastPlan = ""; settledSamples = 0 }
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
        srScaleEligible = false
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
        srMinimumScale = 1.3; srMaximumHeight = 0; fiMaximumFPS = 30; fiMaximumHeight = 0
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
    var appleFIHDRSupported: Bool {
        guard !isDolbyVision else { return false }
        let prim = (source["primaries"] as? String)?.lowercased() ?? ""
        let gamma = (source["gamma"] as? String)?.lowercased() ?? ""
        let hdrGammas = ["pq", "hlg", "smpte2084", "arib-std-b67"]
        let validPrimaries = ["bt.2020", "display-p3", "p3", "bt.709"]
        return hdrGammas.contains(gamma) && validPrimaries.contains(prim)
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
        for label in ["iive-rife", "iive-fi", "iive-sr"] {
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
        let values = ["iive-rife", "iive-fi", "iive-sr"].compactMap { Double(meta($0)["processing_ms"] ?? "") }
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
        if nextPath != path || (loaded && value["media-loaded"] as? Bool != true) { frameActions.textSession.close(); savePosition() }
        telemetry.update(value, visible: telemetryVisible)
        playbackPreferences.update(value)
        playbackGeometry.update(value)

        let tracks = value["track-list"] as? [[String: Any]] ?? []
        let motionVideo = tracks.contains { $0["type"] as? String == "video" && $0["albumart"] as? Bool != true && $0["image"] as? Bool != true }
        let isKnownAudioExt = !nextPath.isEmpty && FolderMedia.audioExtensions.contains(URL(fileURLWithPath: nextPath).pathExtension.lowercased())
        let onlyAudio = !motionVideo && (tracks.contains { $0["type"] as? String == "audio" } || (tracks.isEmpty && isKnownAudioExt))
        if nextLoaded && hasMotionVideo != motionVideo { hasMotionVideo = motionVideo }
        if nextLoaded && audioOnly != onlyAudio {
            audioOnly = onlyAudio
            windowModes.updateMediaAspect(self)
        }
        if nextLoaded && motionVideo {
            let params = value["video-params"] as? [String: Any] ?? [:]
            let w = (params["dw"] as? NSNumber)?.intValue ?? (params["w"] as? NSNumber)?.intValue ?? 0
            let h = (params["dh"] as? NSNumber)?.intValue ?? (params["h"] as? NSNumber)?.intValue ?? 0
            if w > 0 && h > 0 {
                let fitKey = "\(nextPath)|\(w)x\(h)|\(rotation)|\(playbackGeometry.aspect)|\(playbackGeometry.crop)"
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
            srScaleEligible = false
            effectiveSourceTask?.cancel(); effectiveSourceTask = nil
            effectiveSourceKey = ""
            nextPrewarmTask?.cancel(); nextPrewarmTask = nil
            nextPrewarmKey = ""
            if effectiveSourceProfile != nil { effectiveSourceProfile = nil }
            if effectiveSourceAnalyzing { effectiveSourceAnalyzing = false }
            fileEpoch = path; shaderFailed = false; unverifiedSamples = 0; fallback = false; badSamples = 0; settledSamples = 0; lastPlan = ""
        }
        refreshIntroOutroDetectionIfNeeded()
        restoreOrAutoAnalyzeChaptersIfNeeded()
        restoreCachedTagRecommendationIfNeeded()
        refreshEffectiveSourceIfNeeded()
        prewarmNextPlaylistAppleFIIfNeeded()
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
        apply()
        if supportsSRComparison && (srCompare || meta("iive-sr")["split_ratio"] != nil) {
            let expectedSplit = srCompare ? srSplitRatio : 0.0
            if let reported = Double(meta("iive-sr")["split_ratio"] ?? ""),
               abs(reported - expectedSplit) > 0.005 {
                session?.updateSplit(expectedSplit, expectedPath: path)
            }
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
        let edrSyncKey = "\(hdrKey)|\(isHDRSource)|\(systemHDRActive)|\(mpvEDREnabled)|\(Int((mpvEDRHeadroomScale * 100).rounded()))|\(mpvToneMapping)|\(Int((displayEDRHeadroom * 10).rounded()))"
        if loaded && edrSyncKey != lastEDRConfigKey {
            lastEDRConfigKey = edrSyncKey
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
        if master && !fallback && (fi != "off" || sr != "off") && hasMotionVideo && !EnhancementInputReadiness.ready(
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
        var filters: [String] = []; var shader: String?
        if isDolbyVision && !dolbyVisionMapping {
            filters.append("@iive-dovi-base:format=dolbyvision=no")
        }
        let disabled = !master || fallback
        let allowAppleHDRFI = !sdr && fi == "apple" && appleFIHDRSupported
        let allowRIFEHDRFI = !sdr && fi == "rife" && appleFIHDRSupported
        let allowHDRSR = !sdr && ((sr == "metalfx" && appleFIHDRSupported) || (isHDRSource && ["fsrcnnx8", "fsrcnnx16", "anime_lineart"].contains(sr)))
        let base = disabled ? (fallback ? "Degraded · Retry to restore" : "Off") : !loaded ? "Waiting for video" : !hasMotionVideo ? "Not applicable · no video" : (!sdr && !allowAppleHDRFI && !allowRIFEHDRFI && !allowHDRSR) ? "Bypassed · HDR or unknown color metadata" : nil
        var nextFiStatus = fi == "off" ? "Off" : (!sdr && !allowAppleHDRFI && !allowRIFEHDRFI ? "Bypassed · HDR or unknown color metadata" : (base ?? "Warming"))
        var nextSrStatus = sr == "off" ? "Off" : (!sdr && !allowHDRSR ? "Bypassed · HDR or unknown color metadata" : (base ?? "Warming"))
        var nextPreScaleLabel = ""
        var nextPreFPSLabel = ""
        var nextSRActive = false
        var nextFIActive = false
        var nextFIDisplayTag = ""
        let fallbackOption = automatic ? "yes" : "no"
        if base == nil {
            let containerFPS = number("container-fps") ?? 0
            let rawW = (source["w"] as? NSNumber)?.doubleValue ?? 0
            let rawH = (source["h"] as? NSNumber)?.doubleValue ?? 0
            let sourceRotate = (source["rotate"] as? NSNumber)?.intValue ?? 0
            let containerShortSide = (rawW > 0 && rawH > 0) ? min(rawW, rawH) : rawH
            let canonicalPath = path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL.path : ""
            let matchedProfile: EffectiveSourceProfile? = {
                guard autoDownsampleLowEffectiveSource,
                      let prof = effectiveSourceProfile,
                      !canonicalPath.isEmpty,
                      prof.path == canonicalPath,
                      prof.containerWidth == Int(rawW.rounded()),
                      prof.containerHeight == Int(rawH.rounded()) else { return nil }
                return prof
            }()

            let preScaleDims: (width: Int, height: Int)? = (sr != "off") ? matchedProfile?.downsampledDimensions : nil
            let effectiveW = preScaleDims.map { Double($0.width) } ?? rawW
            let effectiveH = preScaleDims.map { Double($0.height) } ?? rawH
            let sourceHeight = (effectiveW > 0 && effectiveH > 0) ? min(effectiveW, effectiveH) : containerShortSide
            let sourcePixels = effectiveW * effectiveH

            // Zero-copy native pre-decimation inside vf_iive_apple / vf_iive_rife supports both 8-bit SDR and 10-bit HDR10 P010.
            let preFPSExpr: String? = (fi != "off" && deinterlaceMode == "no" && sourceRotate == 0) ? matchedProfile?.fpsFilterExpression : nil
            let preDecimateMode: Int = (preFPSExpr != nil) ? ((matchedProfile?.hasLargeOverlayMotion == true) ? 2 : 1) : 0
            let preMaxDrop: Int = {
                guard preFPSExpr != nil, let eff = matchedProfile?.effectiveFPS, containerFPS > 0 else { return 4 }
                return min(14, max(4, Int(ceil((containerFPS / max(5.0, eff)) * 1.6))))
            }()
            let fps = (preFPSExpr != nil ? matchedProfile?.effectiveFPS : nil) ?? containerFPS
            let preScaleTag: String? = preScaleDims.map { dims in
                let effShort = min(dims.width, dims.height)
                return "Pre-downscaled \(Int(containerShortSide.rounded()))p→\(effShort)p (2× → \(effShort * 2)p)"
            }
            let preFPSTag: String? = (preFPSExpr != nil && matchedProfile?.effectiveFPS != nil)
                ? String(format: "Pre-decimated %.3g→%.3g fps", containerFPS, fps)
                : nil

            // Auto 2× (targetFPS == 0) and Auto 4× (targetFPS == 4) pick exact integer cadences
            // (e.g. 15→30/60, 24→48/96, 25→50/100, 30→60/120), avoiding fractional judder.
            // Explicit Auto 4× honors 4× even after FPS pre-decimation; fixed targets (48/60)
            // stay capped at 2× on pre-decimated sources to prevent unintended high multipliers.
            let effectiveRifeFactor = rifePerformance.effectiveFactor(targetFPS == 4 ? 4 : 2)
            let effectiveRifeTargetFPS: Int = {
                if targetFPS == 4 {
                    guard fps > 0 else { return effectiveRifeFactor == 4 ? 96 : 48 }
                    return min(120, max(16, Int((fps * Double(effectiveRifeFactor)).rounded())))
                }
                if targetFPS == 0 {
                    guard fps > 0 else { return 48 }
                    let cap = min(120, max(60, Int((fiMaximumFPS * 2.0).rounded())))
                    return min(cap, max(16, Int((fps * 2.0).rounded())))
                }
                if preFPSExpr != nil, fps > 0 {
                    return min(targetFPS, max(16, Int((fps * 2.0).rounded())))
                }
                return targetFPS
            }()

            let fiWithinFPS = fps <= fiMaximumFPS + 0.01
            let fiWithinHeight = fiMaximumHeight == 0 || sourceHeight <= fiMaximumHeight
            let fiWithinLimits = fiWithinFPS && fiWithinHeight
            var rifeScheduled = false
            var fiScheduled = false
            var fiFilterToInsert: String? = nil

            if fi != "off" && deinterlaceMode != "no" {
                nextFiStatus = "Bypassed · deinterlacing active"
            } else if fi != "off" && sourceRotate != 0 {
                nextFiStatus = "Bypassed · rotated video"
            } else if fi != "off" && rifePerformance.stage == .off {
                nextFiStatus = "Dynamic protection · interpolation off · Retry to restore"
            } else if fi != "off" && !fiWithinLimits {
                nextFiStatus = !fiWithinFPS
                    ? "Bypassed · source exceeds \(Int(fiMaximumFPS)) fps limit"
                    : "Bypassed · source exceeds \(Int(fiMaximumHeight))p limit"
            } else if fi == "rife", fps > 0, fps >= Double(effectiveRifeTargetFPS) - 0.05 {
                nextFiStatus = String(format: "Bypassed · already %.3g fps", fps)
            } else if fi == "rife" && !sdr && !allowRIFEHDRFI {
                nextFiStatus = "Bypassed · RIFE requires SDR or HDR10"
            } else if fi == "rife", fps > 0, fps < Double(effectiveRifeTargetFPS) {
                rifeScheduled = true
                fiScheduled = true
                let effectiveTier = rifePerformance.effectiveTier(tier)
                let rifeFactorArg: String = {
                    if targetFPS == 4 { return effectiveRifeFactor == 4 ? "4x" : "2x" }
                    if targetFPS == 0 || preFPSExpr != nil { return "2x" }
                    return "auto"
                }()
                let decimateArg = preDecimateMode > 0 ? ":pre_decimate=\(preDecimateMode):max_drop=\(preMaxDrop)" : ""
                fiFilterToInsert = "@iive-rife:iive-rife=fps=\(effectiveRifeTargetFPS):factor=\(rifeFactorArg):tier=\(effectiveTier)\(decimateArg):fallback=\(fallbackOption)"
                let is4x = (targetFPS == 4 && effectiveRifeFactor == 4 && abs(Double(effectiveRifeTargetFPS) - fps * 4.0) < 1.2)
                let is2x = !is4x && (targetFPS == 0 || targetFPS == 4 || preFPSExpr != nil || abs(Double(effectiveRifeTargetFPS) - fps * 2.0) < 0.6)
                let cadenceSuffix = is4x ? " (4×)" : (is2x ? " (2×)" : "")
                let hdrSuffix = allowRIFEHDRFI ? " · HDR10 P010" : ""
                let rifeBase = meta("iive-rife")["state"] == "switching-source" ? state("iive-rife") :
                    meta("iive-rife")["requested_tier"] == effectiveTier ? state("iive-rife") : "Warming model"
                nextFiStatus = rifeBase + String(format: " · %.3g → %d fps%@%@", fps, effectiveRifeTargetFPS, cadenceSuffix, hdrSuffix)
                if rifePerformance.stage == .x2 {
                    nextFiStatus += " · Dynamic → 2×"
                    nextFIDisplayTag = allowRIFEHDRFI ? "RIFE HDR↓2×" : "RIFE↓2×"
                } else if rifePerformance.stage == .balanced {
                    nextFiStatus += " · Dynamic → Balanced"
                    nextFIDisplayTag = allowRIFEHDRFI ? "RIFE HDR↓Bal" : "RIFE↓Bal"
                } else if rifePerformance.stage == .fast {
                    nextFiStatus += " · Dynamic → Fast"
                    nextFIDisplayTag = allowRIFEHDRFI ? "RIFE HDR↓Fast" : "RIFE↓Fast"
                } else {
                    let prefix = allowRIFEHDRFI ? "RIFE HDR" : "RIFE"
                    nextFIDisplayTag = is4x ? "\(prefix) 4×" : (is2x ? "\(prefix) 2×" : "\(prefix) \(effectiveRifeTargetFPS)")
                }
                if meta("iive-rife")["state"] == "active", let input = meta("iive-rife")["input_path"] {
                    nextFiStatus += allowRIFEHDRFI ? " · Metal P010" : (input == "nv12-metal" ? (meta("iive-rife")["output_path"] == "nv12-metal" ? " · Metal NV12" : " · NV12 → Metal") : " · BGRA")
                }
            } else if fi == "apple", valueBool("apple-fi-supported"), fps > 0, fps <= 60.01 {
                fiScheduled = true
                let effectiveAppleFactor = (fps > 30.01) ? 2 : rifePerformance.effectiveFactor(appleFIFactor)
                let baseQuality = effectiveAppleFIQuality
                let effectiveQuality = (allowAppleHDRFI && baseQuality == "low_latency") ? "normal" : baseQuality
                let appleMaxFPS = preFPSExpr != nil ? Int((fps * Double(effectiveAppleFactor)).rounded()) : 0
                let maxFPSArg = appleMaxFPS > 0 ? ":max_fps=\(appleMaxFPS)" : ""
                let decimateArg = preDecimateMode > 0 ? ":pre_decimate=\(preDecimateMode):max_drop=\(preMaxDrop)" : ""
                fiFilterToInsert = "@iive-fi:iive-apple=mode=fi:factor=\(effectiveAppleFactor)x:quality=\(effectiveQuality)\(maxFPSArg)\(decimateArg):fallback=\(fallbackOption)"
                let qualityLabel = effectiveQuality == "quality" ? " · FRC Quality" : (effectiveQuality == "normal" ? " · FRC Normal" : "")
                let hdrSuffix = allowAppleHDRFI ? " · HDR10 P010" : ""
                nextFiStatus = state("iive-fi") + String(format: " · %.3g → %.3g fps (%d×)%@%@", fps, fps * Double(effectiveAppleFactor), effectiveAppleFactor, qualityLabel, hdrSuffix)
                if rifePerformance.stage == .x2 {
                    nextFiStatus += " · Dynamic → 2×"
                    nextFIDisplayTag = allowAppleHDRFI ? "Apple HDR↓2×" : "Apple↓2×"
                } else if rifePerformance.stage == .fast {
                    nextFiStatus += allowAppleHDRFI ? " · Dynamic → FRC Normal" : " · Dynamic → Low Latency"
                    nextFIDisplayTag = allowAppleHDRFI ? "Apple HDR↓N" : "Apple↓LL"
                } else if allowAppleHDRFI {
                    let qShort = effectiveQuality == "quality" ? " HQ" : ""
                    nextFIDisplayTag = "Apple HDR\(qShort) \(effectiveAppleFactor)×"
                } else {
                    let qShort = effectiveQuality == "quality" ? " HQ" : (effectiveQuality == "normal" ? " FRC" : "")
                    nextFIDisplayTag = "Apple\(qShort) \(effectiveAppleFactor)×"
                }
            } else if fi != "off" { nextFiStatus = "Unavailable for this source / target" }

            let rawDW = (source["dw"] as? NSNumber)?.doubleValue ?? (source["w"] as? NSNumber)?.doubleValue ?? 1
            let rawDH = (source["dh"] as? NSNumber)?.doubleValue ?? (source["h"] as? NSNumber)?.doubleValue ?? 1
            let scaleFactorForPreDown = (preScaleDims != nil && containerShortSide > 0) ? (sourceHeight / containerShortSide) : 1.0
            let w = max(1, rawDW * scaleFactorForPreDown)
            let h = max(1, rawDH * scaleFactorForPreDown)
            let scale = min((number("viewport-width") ?? w) / w, (number("viewport-height") ?? h) / h)
            // GLSL's own WHEN guard still requires >1.3×; native models use the chosen threshold.
            // When Split-Screen SR Compare or pre-downscaling is enabled, always allow 2x SR on the downsampled input.
            let minimumScale = sr.hasPrefix("fsrcnnx") && !sr.contains("metal") ? max(1.3, srMinimumScale) : srMinimumScale
            srScaleEligible = (srCompare && supportsSRComparison) || preScaleDims != nil || (scale > (srScaleEligible ? max(sr.hasPrefix("fsrcnnx") && !sr.contains("metal") ? 1.3 : 1.01, minimumScale - 0.1) : minimumScale))
            let srWithinLimits = srMaximumHeight == 0 || sourceHeight <= srMaximumHeight
            var srScheduled = false
            var srFilterToInsert: String? = nil
            var usesInternalFSRPreScale = false
            let isHDRCapableSR = (sr == "metalfx" && appleFIHDRSupported) || (isHDRSource && (sr == "fsrcnnx8" || sr == "fsrcnnx16" || sr == "anime_lineart"))

            if sr != "off" && !sdr && !isHDRCapableSR { nextSrStatus = "Bypassed · HDR requires MetalFX/GLSL/Anime SR" }
            else if sr != "off" && !srWithinLimits { nextSrStatus = "Bypassed · source exceeds super resolution limit" }
            else if sr != "off" && !srScaleEligible { nextSrStatus = "Bypassed · below upscaling threshold" }
            else if sr == "apple" && !nativeSRColorSupported {
                nextSrStatus = "Bypassed · Apple SR requires BT.709 / BT.1886 SDR"
            }
            else if sr.hasPrefix("fsrcnnx_metal") && !metalSRColorSupported {
                nextSrStatus = "Bypassed · Metal SR requires BT.709 / BT.601 SDR"
            }
            else if automatic && rifeScheduled && sr.hasPrefix("fsrcnnx_metal") && !srCompare && sourcePixels >= 1920 * 1080 &&
                !(AppleSiliconHeadroom.current.supportsConcurrent1080pFastRIFEAndSR && sr == "fsrcnnx_metal8" && rifePerformance.effectiveTier(tier) == "fast" && effectiveRifeTargetFPS <= 60 && sourcePixels <= 1920 * 1080) {
                nextSrStatus = "Bypassed · 1080p+ RIFE \(effectiveRifeTargetFPS)fps budget guard"
            }
            else if sr.hasPrefix("fsrcnnx_metal") {
                srScheduled = true
                let is16 = sr == "fsrcnnx_metal16"
                let model = is16 ? "quality" : "fast"
                let initialSplit = srCompare ? "0.5" : "0.0"
                if let dims = preScaleDims {
                    // Downscale inside iive-fsrcnnx so Split Compare left side always shows the
                    // original non-downsampled video while right side shows downsampled -> 2x SR.
                    usesInternalFSRPreScale = true
                    srFilterToInsert = "@iive-sr:iive-fsrcnnx=tier=\(model):split=\(initialSplit):pre_w=\(dims.width):pre_h=\(dims.height):fallback=\(fallbackOption)"
                } else {
                    srFilterToInsert = "@iive-sr:iive-fsrcnnx=tier=\(model):split=\(initialSplit):fallback=\(fallbackOption)"
                }
                let backend = is16 ? "fsrcnnx16-mpsgraph" : "fsrcnnx8-mpsgraph"
                let baseStatus = meta("iive-sr")["backend"] == backend ? state("iive-sr") + " · MPSGraph 2×" : "Warming native FSRCNNX"
                nextSrStatus = srCompare ? baseStatus + " · Split Compare" : baseStatus
            }
            else if shaderFailed && sr.hasPrefix("fsrcnnx") && !sr.contains("metal") { nextSrStatus = "Disabled · shader execution not confirmed; Retry" }
            else if sr == "apple" {
                let scales = telemetry.raw["apple-sr-scales"] as? [Double] ?? []
                let supported = scales.filter { $0 > 1 }.sorted()
                let chosenFactor: Double?
                if preScaleDims != nil {
                    // Always scale 2× on top of the pre-downsampled resolution (e.g. 480p -> 960p, 720p -> 1440p).
                    chosenFactor = supported.first(where: { abs($0 - 2.0) < 0.05 }) ?? 2.0
                } else {
                    chosenFactor = supported.first(where: { $0 >= scale }) ?? supported.last
                }
                if let factor = chosenFactor {
                    srScheduled = true
                    srFilterToInsert = "@iive-sr:iive-apple=mode=sr:scale=\(factor):fallback=\(fallbackOption)"
                    nextSrStatus = state("iive-sr") + " · \(factor)×"
                } else { nextSrStatus = "Unavailable · no supported scale for source" }
            } else if sr == "metalfx" {
                srScheduled = true
                let initialSplit = srCompare ? String(format: "%.3f", srSplitRatio) : "0.0"
                srFilterToInsert = "@iive-sr:iive-apple=mode=metalfx:scale=2.0:split=\(initialSplit):fallback=\(fallbackOption)"
                let hdrTag = appleFIHDRSupported ? " · HDR10 P010" : ""
                let splitTag = srCompare ? " · Split Compare" : ""
                nextSrStatus = state("iive-sr") + " · MetalFX 2×\(hdrTag)\(splitTag)"
            } else if sr == "anime_lineart" {
                let bundled = Bundle.main.url(forResource: "IIVE_Anime_LineArt_x2", withExtension: "glsl", subdirectory: "Shaders")?.path
                let devFallback = "/Users/august/Project/video enhancer/plugin/shaders/IIVE_Anime_LineArt_x2.glsl"
                shader = bundled ?? (FileManager.default.fileExists(atPath: devFallback) ? devFallback : nil)
                srScheduled = shader != nil
                let hdrTag = isHDRSource ? " · 16-bit HDR" : ""
                nextSrStatus = shader == nil ? "Error · Anime Line-Art shader missing" : "Active · Anime Line-Art 2×\(hdrTag)"
            } else if sr.hasPrefix("fsrcnnx") {
                if sr.contains("metal") {
                    nextSrStatus = "Bypassed · no upscaling needed"
                } else {
                    let name = sr == "fsrcnnx16" ? "FSRCNNX_x2_16-0-4-1" : "FSRCNNX_x2_8-0-4-1"
                    shader = Bundle.main.url(forResource: name, withExtension: "glsl", subdirectory: "Shaders")?.path
                    srScheduled = shader != nil
                    let passes = String(describing: telemetry.raw["vo-passes"] ?? "")
                    let hdrTag = isHDRSource ? " · 16-bit HDR" : ""
                    nextSrStatus = shader == nil ? "Error · shader resource missing" : passes.contains(sr == "fsrcnnx16" ? "IIVE FSRCNNX 16 / aggregation" : "IIVE FSRCNNX 8 / aggregation") ? "Active · GPU pass confirmed\(hdrTag)" : "Verifying GPU shader execution\(hdrTag)"
                }
            }

            // Assemble filter chain in optimal quality order:
            // 1) Pre-downscale (external for non-Metal SR; internal inside iive-fsrcnnx for Metal SR so Split Compare keeps original left side)
            // 2) Zero-copy native pre-decimation inside FI filter (supports both SDR & 10-bit HDR10) -> 3) FI -> 4) SR.
            let fiLabel = rifeScheduled ? "iive-rife" : "iive-fi"
            let fiHealthy = fiScheduled && !isFilterFailedOrBypassed(fiLabel)
            let srHealthy = srScheduled && (srFilterToInsert == nil || !isFilterFailedOrBypassed("iive-sr"))
            nextSRActive = srHealthy
            nextFIActive = fiHealthy
            if !fiHealthy { nextFIDisplayTag = "" }
            if srScheduled, let dims = preScaleDims {
                if !usesInternalFSRPreScale {
                    filters.append("@iive-pre-scale:format=w=\(dims.width):h=\(dims.height):convert=yes")
                }
                nextPreScaleLabel = "\(min(dims.width, dims.height))p"
                if let preScaleTag { nextSrStatus += " · \(preScaleTag)" }
            }
            if fiScheduled, preDecimateMode > 0 {
                nextPreFPSLabel = String(format: "%.3gfps", fps)
                if let preFPSTag { nextFiStatus += " · \(preFPSTag) (Zero-Copy)" }
            }
            if let fiFilterToInsert { filters.append(fiFilterToInsert) }
            if let srFilterToInsert { filters.append(srFilterToInsert) }
        }
        if fiStatus != nextFiStatus { fiStatus = nextFiStatus }
        if srStatus != nextSrStatus { srStatus = nextSrStatus }
        if preScaleActiveLabel != nextPreScaleLabel { preScaleActiveLabel = nextPreScaleLabel }
        if preFPSActiveLabel != nextPreFPSLabel { preFPSActiveLabel = nextPreFPSLabel }
        if srEffectActive != nextSRActive { srEffectActive = nextSRActive }
        if fiEffectActive != nextFIActive { fiEffectActive = nextFIActive }
        if activeFIDisplayTag != nextFIDisplayTag { activeFIDisplayTag = nextFIDisplayTag }
        activeAppliedFilters = filters
        let plan = filters.joined(separator: ",") + "|" + (shader ?? "")
        if plan != lastPlan {
            session?.applyFilters(filters, shader: shader); lastPlan = plan; settledSamples = 0
            if srCompare && supportsSRComparison {
                session?.updateSplit(srSplitRatio, expectedPath: path)
            }
        }
        if lastDeinterlaceMode != deinterlaceMode {
            command(["set", "deinterlace", deinterlaceMode]); lastDeinterlaceMode = deinterlaceMode
        }
        applyAudioEnhancement()
    }
    private func valueBool(_ key: String) -> Bool { telemetry.raw[key] as? Bool ?? false }
    private func isFilterFailedOrBypassed(_ label: String) -> Bool {
        guard let st = meta(label)["state"], !st.isEmpty else { return false }
        return st == "unsupported-or-model-unavailable"
            || st == "error-bypass"
            || st == "degraded"
            || st == "degraded-finished"
            || st.hasPrefix("bypassed")
    }
    private func state(_ label: String) -> String {
        switch meta(label)["state"] ?? "warming" {
        case "active": return paused ? "Paused · ready" : "Active"
        case "duplicate-hold": return paused ? "Paused · ready" : "Active · static hold"
        case "warming": return "Warming model"
        case "seek-preroll": return "Seeking · preparing source frames"
        case "backstep-preroll": return "Stepping · holding source"
        case "switching-source": return "Switching model · source playback"
        case "finished": return "Finished"
        case "scene-cut-hold": return "Scene cut · holding source"
        case "degraded", "degraded-finished": return "Degraded · processing too slow"
        case "unsupported-or-model-unavailable": return "Unavailable · dimensions or system model"
        case "error-bypass":
            let details = meta(label)
            let code = details["error_code"] ?? "?"
            let stage = details["error_stage"] ?? "unknown"
            let reason = details["error_reason"] ?? "unknown"
            return "Error · \(stage) / \(reason) [\(code)] · source playback restored"
        default: return "Bypassed · unsupported input"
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
    func savePosition(overridePosition: Double? = nil, overrideSpeed: Double? = nil) {
        let position = overridePosition ?? (systemHDRActive ? systemHDRPlayback.currentPosition : self.position)
        let speed = overrideSpeed ?? (systemHDRActive && !systemHDRPlayback.isPaused ? systemHDRPlayback.playbackRate : self.speed)
        lastSave = ProcessInfo.processInfo.systemUptime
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

    var activeSkipSegment: MediaSkipSegment? {
        guard detectIntroOutro, loaded, mediaSeekable, duration > 0, !skipSegments.isEmpty else { return nil }
        let pos = timeline.presentationPosition
        return skipSegments.first { $0.contains(pos) && !dismissedSkipSegmentIDs.contains($0.id) }
    }

    func skipSegmentAdvancesToNext(_ segment: MediaSkipSegment) -> Bool {
        segment.kind == .outro && canNext && segment.end >= max(0, duration - 15.0)
    }

    func skipActiveSegment() {
        guard let segment = activeSkipSegment else { return }
        skipSegment(segment, automatic: false)
    }

    func skipSegment(_ segment: MediaSkipSegment, automatic: Bool = false) {
        guard loaded, mediaSeekable, duration > 0 else { return }
        dismissedSkipSegmentIDs.insert(segment.id)
        autoSkippedSegmentIDs.insert(segment.id)
        if !automatic { PlayerHaptics.generic() }
        if skipSegmentAdvancesToNext(segment) {
            osd.show("Next Episode", symbol: "forward.end.fill")
            nextFile()
        } else {
            let target = min(max(0, duration - 1.0), segment.end)
            seek(target)
            osd.show(segment.kind == .intro ? "Skipped Intro" : "Skipped Outro", symbol: "forward.end.fill")
        }
    }

    func dismissActiveSkipSegment() {
        guard let segment = activeSkipSegment else { return }
        dismissedSkipSegmentIDs.insert(segment.id)
    }

    private func refreshIntroOutroDetectionIfNeeded() {
        guard detectIntroOutro, loaded, hasMotionVideo, !path.isEmpty, duration >= 60 else { return }
        let chapterInputs = chapters.map { (title: $0.title, time: $0.time) }
        let chapterSig = chapterInputs.map { "\($0.title)@\(Int($0.time))" }.joined(separator: "|")
        let key = "\(path)|\(Int(duration))|\(chapterSig)"
        guard key != introOutroRequestKey else { return }
        introOutroRequestKey = key
        introOutroTask?.cancel()

        // Layer 1: apply instant chapter-based matches synchronously without waiting for background I/O.
        let immediate = IntroOutroDetector.detectFromChapters(chapterInputs, duration: duration)
        if skipSegments != immediate { skipSegments = immediate }
        if immediate.contains(where: { $0.kind == .intro }) && immediate.contains(where: { $0.kind == .outro }) {
            return
        }

        let targetPath = path
        let targetDuration = duration
        let siblings = queue.map(\.filename).filter { $0.hasPrefix("/") && $0 != targetPath }
        introOutroTask = Task.detached(priority: .utility) { [weak self] in
            // Yield briefly so initial video playback startup is never contended.
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard !Task.isCancelled else { return }
            let detected = await IntroOutroDetector.shared.detect(
                path: targetPath,
                duration: targetDuration,
                chapters: chapterInputs,
                siblingPaths: siblings
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath, self.detectIntroOutro else { return }
                if self.skipSegments != detected { self.skipSegments = detected }
            }
        }
    }

    var effectiveChapters: [MediaChapter] {
        chapters.isEmpty ? (showDetectedChapters ? generatedChapters : []) : chapters
    }

    var chapterAnalysisStateLabel: String {
        if chapterWriteBusy {
            return String(localized: "Writing Chapters…")
        }
        if chapterAnalysisBusy {
            let pct = Int((min(1, max(0, chapterAnalysisProgress)) * 100).rounded())
            return pct > 0 ? String(localized: "Analyzing… \(pct)%") : String(localized: "Analyzing…")
        }
        if !chapters.isEmpty {
            return chapterSummaries.isEmpty
                ? String(localized: "\(chapters.count) Embedded Chapters")
                : String(localized: "\(chapters.count) Embedded · Summarized")
        }
        if !generatedChapters.isEmpty {
            if !showDetectedChapters {
                return String(localized: "\(generatedChapters.count) Detected (Hidden)")
            }
            if chapterAnalysisEngineUsed == .vlmExperimental {
                return String(localized: "\(generatedChapters.count) Chapters · Local VLM")
            }
            return chapterAnalysisAccuracyUsed == .high
                ? String(localized: "\(generatedChapters.count) Chapters · High Quality")
                : String(localized: "\(generatedChapters.count) Chapters Detected")
        }
        return String(localized: "Not Analyzed")
    }

    func chapterSummary(for id: Int) -> String? {
        chapterSummaries[id]
    }

    var canWriteChaptersToVideo: Bool {
        loaded && hasMotionVideo && path.hasPrefix("/") && !effectiveChapters.isEmpty
            && !chapterAnalysisBusy && !chapterWriteBusy && ChapterFileWriter.supports(path: path)
    }

    func cancelChapterAnalysis() {
        chapterAnalysisTask?.cancel()
        chapterAnalysisTask = nil
        chapterAnalysisBusy = false
        chapterAnalysisProgress = 0
        chapterAnalysisStatus = ""
    }

    func writeChaptersToVideoFile() {
        guard loaded, hasMotionVideo, path.hasPrefix("/"), duration.isFinite, duration > 0,
              !chapterWriteBusy, !chapterAnalysisBusy else { return }
        let sourceChapters = effectiveChapters.sorted { $0.time < $1.time }
        guard !sourceChapters.isEmpty else { return }
        let targetPath = path
        let targetDuration = duration
        let engineMode = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let usedEngine = chapterAnalysisEngineUsed
        let usedAccuracy = chapterAnalysisAccuracyUsed
        let outputLang = (AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto).resolved

        var rawEntries: [ChapterFileWriter.ChapterEntry] = []
        for (idx, ch) in sourceChapters.enumerated() {
            let end = idx + 1 < sourceChapters.count ? sourceChapters[idx + 1].time : targetDuration
            let summary = (chapterSummaries[ch.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let embeddedTitle: String
            if !summary.isEmpty && !ch.title.contains(summary) {
                embeddedTitle = "\(ch.title) · \(summary)"
            } else {
                embeddedTitle = ch.title
            }
            rawEntries.append(ChapterFileWriter.ChapterEntry(title: embeddedTitle, start: ch.time, end: max(ch.time + 0.1, end)))
        }
        let entries = ChapterFileWriter.normalizeEntries(rawEntries, minGap: 1.0)
        guard !entries.isEmpty else { return }
        var analyzedForCache: [AnalyzedChapter] = []
        var updatedSummaries: [Int: String] = [:]
        for (idx, entry) in entries.enumerated() {
            let parts = chapterDisplayParts(for: MediaChapter(id: idx, title: entry.title, time: entry.start))
            let summary = parts.summary ?? ""
            analyzedForCache.append(AnalyzedChapter(id: idx, time: entry.start, endTime: entry.end, title: entry.title, summary: summary, isGenerated: false))
            if !summary.isEmpty { updatedSummaries[idx] = summary }
        }

        chapterWriteTask?.cancel()
        chapterWriteBusy = true
        chapterAnalysisStatus = String(localized: "Writing chapters to video file…")
        osd.show("Writing Chapters to Video…", symbol: "square.and.arrow.down")

        let ffmpegURL = FFmpegPreviewDecoder.executable
        chapterWriteTask = Task.detached(priority: .utility) { [weak self] in
            let existingTagCache = await ContentTagRecommender.shared.cachedResult(path: targetPath)
            do {
                try await ChapterFileWriter.write(chapters: entries, toVideoPath: targetPath, ffmpegURL: ffmpegURL)
                let updatedStamp = PlaybackFileStamp.read(targetPath)
                let statusNote = String(localized: "Wrote \(entries.count) chapters into video file (lossless)")
                let cacheResult = ChapterAnalysisResult(
                    chapters: analyzedForCache,
                    engineRequested: engineMode,
                    engineUsed: usedEngine,
                    accuracy: usedAccuracy,
                    outputLanguage: outputLang,
                    note: statusNote,
                    updatedAt: Date().timeIntervalSince1970
                )
                await ChapterAnalysisEngine.shared.storeUpdatedResult(cacheResult, path: targetPath, chapterCount: entries.count)
                if let existingTagCache {
                    await ContentTagRecommender.shared.storeUpdatedResult(existingTagCache, path: targetPath)
                }
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.chapterWriteBusy = false
                    if let updatedStamp { self.localMemoryContext = (targetPath, updatedStamp) }
                    self.chapters = entries.enumerated().map { MediaChapter(id: $0.offset, title: $0.element.title, time: $0.element.start) }
                    self.generatedChapters = []
                    self.chapterSummaries = updatedSummaries
                    self.chapterAnalysisKey = "\(targetPath)|\(Int(targetDuration))|ch=\(entries.count)"
                    self.chapterAnalysisStatus = statusNote
                    self.osd.show("Saved \(entries.count) Chapters to Video", symbol: "checkmark.circle.fill")
                }
            } catch {
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.chapterWriteBusy = false
                    self.chapterAnalysisStatus = error.localizedDescription
                    self.osd.show("Could not write chapters", symbol: "exclamationmark.triangle")
                }
            }
        }
    }

    private nonisolated static func loadAnalysisNFOContext(for path: String) async -> AnalysisNFOContext? {
        guard path.hasPrefix("/") else { return nil }
        async let nfoSnapTask = MediaNFOCache.shared.localSnapshot(for: path)
        let onlineMovie: OnlineMovie? = await MainActor.run {
            OnlineMovieLibrary.shared.movie(for: path)
        }
        let validatedOnline: OnlineMovie?
        if let onlineMovie {
            validatedOnline = onlineMovie
        } else {
            let hasSaved = await MainActor.run { OnlineMovieLibrary.shared.hasSavedMatch(path) }
            if hasSaved {
                await OnlineMovieLibrary.shared.validate(path, prefetchPoster: false)
                validatedOnline = await MainActor.run { OnlineMovieLibrary.shared.movie(for: path) }
            } else {
                validatedOnline = nil
            }
        }

        let snapshot = await nfoSnapTask
        let meta = snapshot.metadata
        let hasLocalNFO = meta?.hasContent == true
        let hasOnline = validatedOnline != nil
        guard hasLocalNFO || hasOnline else { return nil }

        let onlineGenres = (validatedOnline?.genres ?? []).map(\.name).filter { !$0.isEmpty }
        let onlineActors = (validatedOnline?.credits?.cast ?? []).map(\.name).filter { !$0.isEmpty }
        let onlineDirectors = (validatedOnline?.credits?.crew ?? [])
            .filter { ($0.job ?? "").caseInsensitiveCompare("Director") == .orderedSame }
            .map(\.name)
            .filter { !$0.isEmpty }
        let onlineStudio = validatedOnline?.productionCompanies?.first?.name ?? ""
        let onlineOverview = (validatedOnline?.overview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        func mergedList(_ primary: [String], _ secondary: [String]) -> [String] {
            var out = primary
            for item in secondary where !out.contains(where: { $0.caseInsensitiveCompare(item) == .orderedSame }) {
                out.append(item)
            }
            return out
        }

        let title = (meta?.title.isEmpty == false ? meta!.title : (validatedOnline?.title ?? ""))
        let originalTitle = (meta?.originalTitle.isEmpty == false ? meta!.originalTitle : (validatedOnline?.originalTitle ?? ""))
        let year = (meta?.year.isEmpty == false ? meta!.year : (validatedOnline?.year ?? ""))
        let studio = (meta?.studio.isEmpty == false ? meta!.studio : onlineStudio)
        let plot = (meta?.plot.isEmpty == false ? meta!.plot : onlineOverview)

        let ctx = AnalysisNFOContext(
            title: title,
            originalTitle: originalTitle,
            year: year,
            genres: mergedList(meta?.genres ?? [], onlineGenres),
            actors: mergedList(meta?.actors ?? [], onlineActors),
            actorRoles: meta?.actorRoles ?? [:],
            directors: mergedList(meta?.directors ?? [], onlineDirectors),
            studio: studio,
            existingTags: meta?.tags ?? [],
            mpaa: meta?.mpaa ?? "",
            plot: plot,
            hasLocalNFO: hasLocalNFO,
            hasOnlineMetadata: hasOnline
        )
        return ctx.hasUsefulInfo ? ctx : nil
    }

    func clearAnalysisCaches() async {
        await AnalysisDiskCache.clearAll()
        for windowModel in PlayerWindowRegistry.shared.models {
            windowModel.chapterAnalysisTask?.cancel()
            windowModel.chapterAnalysisTask = nil
            windowModel.chapterAnalysisKey = ""
            windowModel.chapterAnalysisBusy = false
            windowModel.chapterAnalysisProgress = 0
            windowModel.chapterAnalysisStatus = ""
            windowModel.generatedChapters = []
            windowModel.chapterSummaries = [:]

            windowModel.tagRecommendationTask?.cancel()
            windowModel.tagRecommendationTask = nil
            windowModel.tagRecommendationKey = ""
            windowModel.tagRecommendationBusy = false
            windowModel.tagRecommendationProgress = 0
            windowModel.tagRecommendationStatus = ""
            windowModel.recommendedTags = []
            windowModel.recommendedTagOverview = ""
            windowModel.selectedRecommendedTags = []

            windowModel.introOutroTask?.cancel()
            windowModel.introOutroTask = nil
            windowModel.introOutroRequestKey = ""
            windowModel.skipSegments = []
            windowModel.dismissedSkipSegmentIDs = []
            windowModel.autoSkippedSegmentIDs = []
        }
    }

    private func currentSubtitleExtractionInputs() -> (externalPaths: [String], hasEmbeddedText: Bool) {
        let tracks = snapshot["track-list"] as? [[String: Any]] ?? []
        var selectedExternal: [String] = []
        var otherExternal: [String] = []
        var hasEmbeddedText = false
        let textCodecs: Set<String> = ["subrip", "srt", "ass", "ssa", "webvtt", "mov_text", "text", "utf8", "tx3g"]
        for t in tracks where t["type"] as? String == "sub" {
            if let ext = t["external-filename"] as? String, ext.hasPrefix("/") {
                if t["selected"] as? Bool == true {
                    selectedExternal.append(ext)
                } else {
                    otherExternal.append(ext)
                }
            } else {
                let codec = (t["codec"] as? String ?? "").lowercased()
                if textCodecs.contains(where: { codec.contains($0) }) || codec.isEmpty {
                    hasEmbeddedText = true
                }
            }
        }
        return (selectedExternal + otherExternal, hasEmbeddedText)
    }

    private nonisolated static func loadAnalysisSubtitleContext(for path: String,
                                                              activeExternalSubPaths: [String],
                                                              hasEmbeddedTextSub: Bool) async -> AnalysisSubtitleContext? {
        guard path.hasPrefix("/") else { return nil }
        var candidates: [URL] = activeExternalSubPaths.map { URL(fileURLWithPath: $0) }
        let matched = FolderMedia.matchingSubtitles(for: URL(fileURLWithPath: path))
        if let primary = matched.primary { candidates.append(primary) }
        if let secondary = matched.secondary { candidates.append(secondary) }

        var tried = Set<String>()
        for url in candidates {
            let std = url.standardizedFileURL.path
            guard tried.insert(std).inserted else { continue }
            if let parsed = AnalysisSubtitleContext.load(from: url), parsed.hasContent {
                return parsed
            }
        }

        // Fall back to extracting the first embedded text subtitle track via ffmpeg when available.
        guard hasEmbeddedTextSub, let ffmpeg = FFmpegPreviewDecoder.executable else { return nil }
        return await extractEmbeddedSubtitleViaFFmpeg(videoPath: path, ffmpegURL: ffmpeg)
    }

    private nonisolated static func extractEmbeddedSubtitleViaFFmpeg(videoPath: String, ffmpegURL: URL) async -> AnalysisSubtitleContext? {
        let res = await ManagedProcessRunner.run(
            executable: ffmpegURL,
            args: ["-v", "error", "-i", videoPath, "-map", "0:s:0", "-f", "srt", "-"],
            timeoutSeconds: 6.0,
            captureStdout: true,
            captureStderr: false
        )
        guard !res.wasCancelled, !res.timedOut, res.exitCode == 0,
              !res.stdout.isEmpty, res.stdout.count <= 8_388_608,
              let text = AnalysisSubtitleContext.decodeText(res.stdout) else { return nil }
        return AnalysisSubtitleContext.parse(text: text, sourceName: "embedded.srt")
    }

    func analyzeChapters(force: Bool = false, preserveCurrentBoundaries: Bool = false) {
        guard loaded, hasMotionVideo, !path.isEmpty, duration >= 30 else { return }
        let targetPath = path
        let targetDuration = duration
        let sourceList: [MediaChapter] = preserveCurrentBoundaries && !effectiveChapters.isEmpty ? effectiveChapters : chapters
        let existing = sourceList.map { (title: $0.title, time: $0.time) }
        let engine = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let accuracy = AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced
        let outputLang = AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto
        let vlmEndpoint = chapterVLMEndpoint
        let vlmModelName = chapterVLMModelName
        let vlmPath = chapterVLMModelPath
        let subInputs = currentSubtitleExtractionInputs()
        if !showDetectedChapters && chapters.isEmpty { showDetectedChapters = true }
        chapterAnalysisTask?.cancel()
        chapterAnalysisBusy = true
        chapterAnalysisProgress = 0.02
        chapterAnalysisStatus = existing.isEmpty ? String(localized: "Scanning scene transitions…") : String(localized: "Summarizing chapters…")
        if force { osd.show(existing.isEmpty ? "Analyzing Chapters…" : "Summarizing Chapters…", symbol: "sparkles") }
        let progressHandler: @Sendable (Double, String) -> Void = { [weak self] progress, message in
            guard let model = self else { return }
            Task { @MainActor in
                guard model.path == targetPath, model.chapterAnalysisBusy else { return }
                model.chapterAnalysisProgress = progress
                if !message.isEmpty { model.chapterAnalysisStatus = message }
            }
        }
        chapterAnalysisTask = Task.detached(priority: .utility) { [weak self] in
            async let nfoTask = Self.loadAnalysisNFOContext(for: targetPath)
            async let subTask = Self.loadAnalysisSubtitleContext(
                for: targetPath,
                activeExternalSubPaths: subInputs.externalPaths,
                hasEmbeddedTextSub: subInputs.hasEmbeddedText
            )
            let (nfoContext, subtitleContext) = await (nfoTask, subTask)
            let result = await ChapterAnalysisEngine.shared.analyze(
                path: targetPath,
                duration: targetDuration,
                existingChapters: existing,
                engine: engine,
                accuracy: accuracy,
                outputLanguage: outputLang,
                nfoContext: nfoContext,
                subtitleContext: subtitleContext,
                vlmEndpoint: vlmEndpoint,
                vlmModelName: vlmModelName,
                vlmModelPath: vlmPath,
                ffmpegURL: FFmpegPreviewDecoder.executable,
                forceRefresh: force,
                onProgress: progressHandler
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath else { return }
                self.applyChapterAnalysisResult(result, showOSD: force)
            }
        }
    }

    private func restoreOrAutoAnalyzeChaptersIfNeeded() {
        guard loaded, hasMotionVideo, path.hasPrefix("/"), duration >= 30 else { return }
        let key = "\(path)|\(Int(duration))|ch=\(chapters.count)"
        guard key != chapterAnalysisKey else { return }
        chapterAnalysisKey = key
        let targetPath = path
        let targetDuration = duration
        let existing = chapters.map { (title: $0.title, time: $0.time) }
        let shouldAutoRun = autoDetectChapters && existing.isEmpty
        let engine = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let accuracy = AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced
        let outputLang = AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto
        let vlmEndpoint = chapterVLMEndpoint
        let vlmModelName = chapterVLMModelName
        let vlmPath = chapterVLMModelPath
        let subInputs = currentSubtitleExtractionInputs()
        let progressHandler: @Sendable (Double, String) -> Void = { [weak self] progress, message in
            guard let model = self else { return }
            Task { @MainActor in
                guard model.path == targetPath, model.chapterAnalysisBusy else { return }
                model.chapterAnalysisProgress = progress
                if !message.isEmpty { model.chapterAnalysisStatus = message }
            }
        }
        chapterAnalysisTask?.cancel()
        chapterAnalysisTask = Task.detached(priority: .utility) { [weak self] in
            if let cached = await ChapterAnalysisEngine.shared.cachedResult(path: targetPath, chapterCount: existing.count) {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.applyChapterAnalysisResult(cached, showOSD: false)
                }
                return
            }
            guard shouldAutoRun else { return }
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath else { return }
                self.chapterAnalysisBusy = true
                self.chapterAnalysisProgress = 0.02
                self.chapterAnalysisStatus = String(localized: "Scanning scene transitions…")
            }
            async let nfoTask = Self.loadAnalysisNFOContext(for: targetPath)
            async let subTask = Self.loadAnalysisSubtitleContext(
                for: targetPath,
                activeExternalSubPaths: subInputs.externalPaths,
                hasEmbeddedTextSub: subInputs.hasEmbeddedText
            )
            let (nfoContext, subtitleContext) = await (nfoTask, subTask)
            let result = await ChapterAnalysisEngine.shared.analyze(
                path: targetPath,
                duration: targetDuration,
                existingChapters: existing,
                engine: engine,
                accuracy: accuracy,
                outputLanguage: outputLang,
                nfoContext: nfoContext,
                subtitleContext: subtitleContext,
                vlmEndpoint: vlmEndpoint,
                vlmModelName: vlmModelName,
                vlmModelPath: vlmPath,
                ffmpegURL: FFmpegPreviewDecoder.executable,
                forceRefresh: false,
                onProgress: progressHandler
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath else { return }
                self.applyChapterAnalysisResult(result, showOSD: false)
            }
        }
    }

    private func applyChapterAnalysisResult(_ result: ChapterAnalysisResult, showOSD: Bool) {
        chapterAnalysisBusy = false
        chapterAnalysisProgress = result.chapters.isEmpty ? 0 : 1.0
        chapterAnalysisEngineUsed = result.engineUsed
        chapterAnalysisAccuracyUsed = result.accuracy
        chapterAnalysisStatus = result.note
        var summaries: [Int: String] = [:]
        for item in result.chapters where !item.summary.isEmpty {
            summaries[item.id] = item.summary
        }
        chapterSummaries = summaries
        if chapters.isEmpty {
            generatedChapters = result.chapters.map { MediaChapter(id: $0.id, title: $0.title, time: $0.time) }
        } else {
            if result.chapters.count == chapters.count {
                chapters = result.chapters.map { MediaChapter(id: $0.id, title: $0.title, time: $0.time) }
            }
            generatedChapters = []
        }
        if showOSD {
            if !result.chapters.isEmpty {
                osd.show("Analyzed \(result.chapters.count) Chapters", symbol: "sparkles")
            } else if !result.note.isEmpty {
                osd.show("\(result.note)", symbol: "info.circle")
            }
        }
    }

    /// Inserts a manual chapter split at the current playback position (mirrors Add Time Marker).
    func splitChapterAtCurrentPosition() {
        guard loaded, hasMotionVideo, position.isFinite, duration.isFinite, duration > 1 else { return }
        let splitTime = min(max(0, position), max(0, duration - 0.5))
        var list = effectiveChapters.sorted { $0.time < $1.time }
        if list.isEmpty {
            list = [MediaChapter(id: 0, title: String(localized: "Chapter 1"), time: 0)]
        }
        guard !list.contains(where: { abs($0.time - splitTime) < 1.0 }) else {
            osd.show("A chapter boundary already exists here", symbol: "scissors")
            return
        }
        let oldSummariesByTime: [(time: Double, summary: String)] = list.compactMap { ch in
            guard let s = chapterSummaries[ch.id], !s.isEmpty else { return nil }
            return (ch.time, s)
        }
        list.append(MediaChapter(id: list.count, title: String(localized: "Chapter \(list.count + 1)"), time: splitTime))
        list.sort { $0.time < $1.time }
        applyEditedChapterList(list, previousSummaries: oldSummariesByTime, statusNote: String(localized: "Split chapter at \(FrameActions.timestamp(splitTime))"))
        osd.show("Split Chapter · \(FrameActions.timestamp(splitTime))", symbol: "scissors")
    }

    func updateChapter(id: Int, title: String, summary: String, time: Double) {
        var list = effectiveChapters.sorted { $0.time < $1.time }
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        let clampedTime = idx == 0 ? 0 : min(max(0.5, time), max(0.5, duration - 0.5))
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        var summariesByTime: [(time: Double, summary: String)] = list.compactMap { ch in
            guard ch.id != id, let s = chapterSummaries[ch.id], !s.isEmpty else { return nil }
            return (ch.time, s)
        }
        if !cleanSummary.isEmpty { summariesByTime.append((clampedTime, cleanSummary)) }
        list[idx] = MediaChapter(id: id, title: cleanTitle.isEmpty ? String(localized: "Chapter \(idx + 1)") : cleanTitle, time: clampedTime)
        list.sort { $0.time < $1.time }
        applyEditedChapterList(list, previousSummaries: summariesByTime, statusNote: String(localized: "Updated chapter"))
    }

    func deleteChapter(id: Int) {
        var list = effectiveChapters.sorted { $0.time < $1.time }
        guard list.count > 1, let idx = list.firstIndex(where: { $0.id == id }) else { return }
        let summariesByTime: [(time: Double, summary: String)] = list.compactMap { ch in
            guard ch.id != id, let s = chapterSummaries[ch.id], !s.isEmpty else { return nil }
            return (ch.time, s)
        }
        list.remove(at: idx)
        applyEditedChapterList(list, previousSummaries: summariesByTime, statusNote: String(localized: "Removed chapter"))
    }

    private func applyEditedChapterList(_ sortedList: [MediaChapter], previousSummaries: [(time: Double, summary: String)], statusNote: String) {
        var deduped: [MediaChapter] = []
        for ch in sortedList {
            if let last = deduped.last, abs(ch.time - last.time) < 0.5 { continue }
            deduped.append(MediaChapter(id: deduped.count, title: ch.title, time: ch.time))
        }
        var newSummaries: [Int: String] = [:]
        for ch in deduped {
            if let match = previousSummaries.first(where: { abs($0.time - ch.time) < 0.5 }) {
                newSummaries[ch.id] = match.summary
            }
        }
        chapterSummaries = newSummaries
        if chapters.isEmpty {
            if !showDetectedChapters { showDetectedChapters = true }
            generatedChapters = deduped
        } else {
            chapters = deduped
            generatedChapters = []
        }
        chapterAnalysisStatus = statusNote
        persistEditedChapters(deduped, summaries: newSummaries, note: statusNote)
    }

    private func persistEditedChapters(_ list: [MediaChapter], summaries: [Int: String], note: String) {
        guard path.hasPrefix("/"), duration.isFinite, duration > 0 else { return }
        let targetPath = path
        let targetDuration = duration
        let countKey = chapters.isEmpty ? 0 : list.count
        let engineMode = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let usedEngine = chapterAnalysisEngineUsed
        let usedAccuracy = chapterAnalysisAccuracyUsed
        let outputLang = (AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto).resolved
        let analyzed: [AnalyzedChapter] = list.enumerated().map { idx, ch in
            let end = idx + 1 < list.count ? list[idx + 1].time : targetDuration
            return AnalyzedChapter(id: idx, time: ch.time, endTime: max(ch.time + 0.1, end), title: ch.title, summary: summaries[ch.id] ?? "", isGenerated: chapters.isEmpty)
        }
        let cacheResult = ChapterAnalysisResult(chapters: analyzed, engineRequested: engineMode, engineUsed: usedEngine, accuracy: usedAccuracy, outputLanguage: outputLang, note: note, updatedAt: Date().timeIntervalSince1970)
        Task.detached(priority: .utility) {
            await ChapterAnalysisEngine.shared.storeUpdatedResult(cacheResult, path: targetPath, chapterCount: countKey)
        }
    }

    var tagRecommendationStateLabel: String {
        if tagRecommendationBusy {
            let pct = Int((min(1, max(0, tagRecommendationProgress)) * 100).rounded())
            return pct > 0 ? String(localized: "Analyzing… \(pct)%") : String(localized: "Analyzing…")
        }
        if !recommendedTags.isEmpty {
            return tagRecommendationEngineUsed == .vlmExperimental
                ? String(localized: "\(recommendedTags.count) Tags · Local VLM")
                : String(localized: "\(recommendedTags.count) Tags · Cached")
        }
        return String(localized: "Not Analyzed")
    }

    func cancelTagRecommendation() {
        tagRecommendationTask?.cancel()
        tagRecommendationTask = nil
        tagRecommendationBusy = false
        tagRecommendationProgress = 0
        tagRecommendationStatus = ""
    }

    func recommendContentTags(force: Bool = false) {
        guard loaded, hasMotionVideo, !path.isEmpty, duration >= 10 else { return }
        let targetPath = path
        let targetDuration = duration
        let targetTitle = title
        let engine = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let accuracy = AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced
        let outputLang = AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto
        let vlmEndpoint = chapterVLMEndpoint
        let vlmModelName = chapterVLMModelName
        let subInputs = currentSubtitleExtractionInputs()
        tagRecommendationTask?.cancel()
        tagRecommendationBusy = true
        tagRecommendationProgress = 0.05
        tagRecommendationStatus = String(localized: "Sampling representative frames…")
        if force { osd.show("Recommending Tags…", symbol: "tag.fill") }
        let progressHandler: @Sendable (Double, String) -> Void = { [weak self] progress, message in
            guard let model = self else { return }
            Task { @MainActor in
                guard model.path == targetPath, model.tagRecommendationBusy else { return }
                model.tagRecommendationProgress = progress
                if !message.isEmpty { model.tagRecommendationStatus = message }
            }
        }
        tagRecommendationTask = Task.detached(priority: .utility) { [weak self] in
            async let nfoTask = Self.loadAnalysisNFOContext(for: targetPath)
            async let subTask = Self.loadAnalysisSubtitleContext(
                for: targetPath,
                activeExternalSubPaths: subInputs.externalPaths,
                hasEmbeddedTextSub: subInputs.hasEmbeddedText
            )
            let (nfoContext, subtitleContext) = await (nfoTask, subTask)
            let result = await ContentTagRecommender.shared.recommend(
                path: targetPath,
                duration: targetDuration,
                titleHint: targetTitle,
                engine: engine,
                accuracy: accuracy,
                outputLanguage: outputLang,
                nfoContext: nfoContext,
                subtitleContext: subtitleContext,
                vlmEndpoint: vlmEndpoint,
                vlmModelName: vlmModelName,
                forceRefresh: force,
                onProgress: progressHandler
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath else { return }
                self.applyTagRecommendationResult(result, showOSD: force)
            }
        }
    }

    private func restoreCachedTagRecommendationIfNeeded() {
        guard loaded, hasMotionVideo, path.hasPrefix("/"), duration >= 10 else { return }
        let key = "\(path)|\(Int(duration))"
        guard key != tagRecommendationKey else { return }
        tagRecommendationKey = key
        let targetPath = path
        tagRecommendationTask?.cancel()
        tagRecommendationTask = Task.detached(priority: .utility) { [weak self] in
            if let cached = await ContentTagRecommender.shared.cachedResult(path: targetPath) {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.applyTagRecommendationResult(cached, showOSD: false)
                }
            }
        }
    }

    private func applyTagRecommendationResult(_ result: TagRecommendationResult, showOSD: Bool) {
        tagRecommendationBusy = false
        tagRecommendationProgress = result.tags.isEmpty ? 0 : 1.0
        tagRecommendationEngineUsed = result.engineUsed
        tagRecommendationStatus = result.note
        recommendedTags = result.tags
        recommendedTagOverview = result.overview
        selectedRecommendedTags = Set(result.tags.filter { $0.confidence >= 0.6 }.map(\.name))
        if selectedRecommendedTags.isEmpty && !result.tags.isEmpty {
            selectedRecommendedTags = Set(result.tags.prefix(5).map(\.name))
        }
        if showOSD {
            if !result.tags.isEmpty {
                osd.show("Recommended \(result.tags.count) Tags", symbol: "tag.fill")
            } else if !result.note.isEmpty {
                osd.show("\(result.note)", symbol: "info.circle")
            }
        }
    }

    func applySelectedRecommendedTagsToNFO() {
        guard path.hasPrefix("/") else {
            osd.show("Tags can only be saved to local files", symbol: "info.circle")
            return
        }
        let chosen = recommendedTags.map(\.name).filter { selectedRecommendedTags.contains($0) }
        guard !chosen.isEmpty else { return }
        let targetPath = path
        let fallbackTitle = title
        let overviewText = recommendedTagOverview
        Task.detached(priority: .utility) { [weak self] in
            let snapshot = await MediaNFOCache.shared.localSnapshot(for: targetPath)
            var metadata = snapshot.metadata ?? MediaNFOMetadata()
            if metadata.title.isEmpty { metadata.title = fallbackTitle }
            if metadata.plot.isEmpty && !overviewText.isEmpty { metadata.plot = overviewText }
            var merged = metadata.tags
            for tag in chosen where !merged.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                merged.append(tag)
            }
            metadata.tags = Array(merged.prefix(36))
            do {
                _ = try await MediaNFOCache.shared.saveLocalMetadata(
                    metadata,
                    forMediaPath: targetPath,
                    preferredNFOURL: snapshot.nfoURL,
                    expectedModification: snapshot.modification,
                    expectedContents: snapshot.contents,
                    expectsMissing: snapshot.nfoURL == nil
                )
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.tagRecommendationStatus = String(localized: "Saved \(chosen.count) tags to local NFO")
                    self.osd.show("Saved \(chosen.count) Tags to NFO", symbol: "checkmark.circle.fill")
                }
            } catch {
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.tagRecommendationStatus = String(localized: "Could not save tags to NFO: \(error.localizedDescription)")
                    self.osd.show("Could not save tags to NFO", symbol: "exclamationmark.triangle")
                }
            }
        }
    }

    func addRecommendedTag(_ rawName: String) {
        let clean = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if !recommendedTags.contains(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            recommendedTags.append(RecommendedTag(name: clean, category: .other, confidence: 1.0))
        }
        selectedRecommendedTags.insert(clean)
        persistEditedTagRecommendation()
    }

    func removeRecommendedTag(_ name: String) {
        recommendedTags.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        selectedRecommendedTags.remove(name)
        persistEditedTagRecommendation()
    }

    func updateRecommendedTagOverview(_ overview: String) {
        recommendedTagOverview = overview.trimmingCharacters(in: .whitespacesAndNewlines)
        persistEditedTagRecommendation()
    }

    private func persistEditedTagRecommendation() {
        guard path.hasPrefix("/") else { return }
        let targetPath = path
        let result = TagRecommendationResult(
            tags: recommendedTags,
            overview: recommendedTagOverview,
            engineRequested: ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native,
            engineUsed: tagRecommendationEngineUsed,
            accuracy: AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced,
            outputLanguage: (AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto).resolved,
            note: tagRecommendationStatus,
            updatedAt: Date().timeIntervalSince1970
        )
        Task.detached(priority: .utility) {
            await ContentTagRecommender.shared.storeUpdatedResult(result, path: targetPath)
        }
    }

    nonisolated static func videoFilesInSameFolder(as videoPath: String) -> [URL] {
        guard videoPath.hasPrefix("/") else { return [] }
        let url = URL(fileURLWithPath: videoPath)
        guard let all = try? FolderMedia.files(around: url) else { return [] }
        return all.filter { !FolderMedia.audioExtensions.contains($0.pathExtension.lowercased()) }
    }

    nonisolated static func videoFiles(from urls: [URL]) -> [URL] {
        let expanded = FolderMedia.expandDroppedURLs(urls).media
        var seen = Set<String>()
        var out: [URL] = []
        for url in expanded {
            let std = url.standardizedFileURL
            let ext = std.pathExtension.lowercased()
            guard FolderMedia.extensions.contains(ext), !FolderMedia.audioExtensions.contains(ext), seen.insert(std.path).inserted else { continue }
            out.append(std)
        }
        return out.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    var hasFailedBatchItems: Bool {
        !folderBatchBusy && folderBatchItems.contains { $0.state.isFailed }
    }

    func toggleFolderBatchPause() {
        guard folderBatchBusy else { return }
        folderBatchPaused.toggle()
        if folderBatchPaused {
            folderBatchStatus = String(localized: "Batch analysis paused (will pause after current step)…")
            osd.show("Batch Analysis Paused", symbol: "pause.circle.fill")
        } else {
            folderBatchStatus = String(localized: "Resuming batch analysis…")
            osd.show("Batch Analysis Resumed", symbol: "play.circle.fill")
        }
    }

    func cancelFolderBatchAnalysis() {
        folderBatchTask?.cancel()
        folderBatchTask = nil
        folderBatchBusy = false
        folderBatchPaused = false
        folderBatchETA = ""
        folderBatchStatus = String(localized: "Batch analysis cancelled.")
        ManagedProcessRunner.terminateAll()
    }

    func retryFailedBatchItems() {
        let failedURLs = folderBatchItems.filter { $0.state.isFailed }.map(\.url)
        guard !failedURLs.isEmpty, !folderBatchBusy else { return }
        startFolderBatchAnalysis(
            files: failedURLs,
            scope: folderBatchLastScope,
            skipCached: false,
            writeChaptersToVideo: folderBatchLastWriteChapters,
            saveTagsToNFO: folderBatchLastSaveTags
        )
    }

    private nonisolated static func formatBatchETA(seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 1 else { return "" }
        let totalSec = Int(seconds.rounded())
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 { return String(format: "%dh %02dm", h, m) }
        if m > 0 { return String(format: "%dm %02ds", m, s) }
        return "\(s)s"
    }

    private nonisolated static func waitIfBatchPausedOrYielding(model: PlayerModel?, currentIndex: Int) async {
        var announcedWait = false
        while !Task.isCancelled {
            let (manualPaused, playingYield) = await MainActor.run {
                guard let model else { return (false, false) }
                let yield = model.folderBatchPauseWhilePlaying && model.loaded && !model.paused
                return (model.folderBatchPaused, yield)
            }
            if !manualPaused && !playingYield { break }
            if !announcedWait {
                announcedWait = true
                let waitMsg = manualPaused
                    ? String(localized: "Paused · Waiting to resume…")
                    : String(localized: "Paused while video is playing…")
                await MainActor.run {
                    guard let model else { return }
                    model.folderBatchStatus = waitMsg
                    if currentIndex < model.folderBatchItems.count {
                        model.folderBatchItems[currentIndex].state = .running(waitMsg)
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    func startFolderBatchAnalysis(files selectedFiles: [URL]? = nil,
                                  scope: BatchFolderAnalysisScope,
                                  skipCached: Bool,
                                  writeChaptersToVideo: Bool,
                                  saveTagsToNFO: Bool) {
        guard !folderBatchBusy else { return }
        let anchorPath = path
        guard (selectedFiles?.isEmpty == false) || anchorPath.hasPrefix("/") else { return }
        let activePath = path
        let activeDuration = duration
        let activeChapters = chapters.map { (title: $0.title, time: $0.time) }
        let engine = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let accuracy = AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced
        let outputLang = AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto
        let resolvedLang = outputLang.resolved
        let vlmEndpoint = chapterVLMEndpoint
        let vlmModelName = chapterVLMModelName
        let vlmPath = chapterVLMModelPath
        let ffmpegURL = FFmpegPreviewDecoder.executable
        let priority = folderBatchPriority
        folderBatchLastScope = scope
        folderBatchLastWriteChapters = writeChaptersToVideo
        folderBatchLastSaveTags = saveTagsToNFO

        folderBatchTask?.cancel()
        folderBatchBusy = true
        folderBatchPaused = false
        folderBatchProgress = 0
        folderBatchCurrentFile = ""
        folderBatchETA = ""
        folderBatchCompletedCount = 0
        folderBatchTotalCount = 0
        folderBatchSkippedCount = 0
        folderBatchFailedCount = 0
        folderBatchSummary = ""
        folderBatchItems = []
        folderBatchStatus = String(localized: "Preparing batch queue…")
        osd.show("Starting Batch Analysis…", symbol: "square.stack.3d.up")

        folderBatchTask = Task.detached(priority: priority.taskPriority) { [weak self] in
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
                reason: "LumaPlayer Batch Media Analysis"
            )
            defer { ProcessInfo.processInfo.endActivity(activity) }

            let files: [URL]
            if let selectedFiles, !selectedFiles.isEmpty {
                files = Self.videoFiles(from: selectedFiles)
            } else {
                files = Self.videoFilesInSameFolder(as: anchorPath)
            }
            let total = files.count
            let initialItems = files.map { BatchAnalysisItem(url: $0, state: .pending) }
            await MainActor.run {
                guard let self else { return }
                self.folderBatchTotalCount = total
                self.folderBatchItems = initialItems
                if total == 0 {
                    self.folderBatchBusy = false
                    self.folderBatchStatus = String(localized: "No video files selected.")
                }
            }
            guard total > 0 else { return }

            var analyzedCount = 0
            var skippedCount = 0
            var failedCount = 0
            var processedWorkDuration: Double = 0
            var processedWorkCount = 0

            for (index, fileURL) in files.enumerated() {
                if Task.isCancelled { break }
                let filePath = fileURL.standardizedFileURL.path
                let fileName = fileURL.lastPathComponent
                let fileStem = fileURL.deletingPathExtension().lastPathComponent
                await Self.waitIfBatchPausedOrYielding(model: self, currentIndex: index)
                if Task.isCancelled { break }

                let itemStart = ProcessInfo.processInfo.systemUptime
                let baseProgress = Double(index) / Double(total)

                await MainActor.run {
                    guard let self else { return }
                    if self.path.hasPrefix("/"), URL(fileURLWithPath: self.path).standardizedFileURL.path == filePath {
                        if scope.includesChapters && self.chapterAnalysisBusy { self.cancelChapterAnalysis() }
                        if scope.includesTags && self.tagRecommendationBusy { self.cancelTagRecommendation() }
                    }
                    self.folderBatchCurrentFile = fileName
                    self.folderBatchCompletedCount = index
                    self.folderBatchProgress = baseProgress
                    self.folderBatchStatus = String(localized: "Analyzing \(index + 1)/\(total): \(fileName)")
                    if index < self.folderBatchItems.count {
                        self.folderBatchItems[index].state = .running(String(localized: "Probing media…"))
                    }
                }

                let probed: (duration: Double, chapters: [(title: String, time: Double)])
                if activePath.hasPrefix("/"), filePath == URL(fileURLWithPath: activePath).standardizedFileURL.path, activeDuration >= 10 {
                    probed = (activeDuration, ChapterAnalysisEngine.normalizeChapters(activeChapters, duration: activeDuration, minGap: 1.0))
                } else {
                    probed = await ChapterFileWriter.probeMediaInfo(for: filePath, ffmpegURL: ffmpegURL)
                }

                let dur = probed.duration
                let embeddedChapters = probed.chapters
                let minDur = scope.includesChapters ? 30.0 : 10.0
                guard dur.isFinite, dur >= minDur else {
                    skippedCount += 1
                    await MainActor.run {
                        guard let self else { return }
                        self.folderBatchSkippedCount = skippedCount
                        self.folderBatchCompletedCount = index + 1
                        if index < self.folderBatchItems.count { self.folderBatchItems[index].state = .skipped }
                    }
                    continue
                }

                let needChapters = scope.includesChapters
                let needTags = scope.includesTags
                let existingChapterCache = needChapters
                    ? await ChapterAnalysisEngine.shared.cachedResult(path: filePath, chapterCount: embeddedChapters.count)
                    : nil
                let existingTagCache = needTags
                    ? await ContentTagRecommender.shared.cachedResult(path: filePath)
                    : nil

                let chaptersCacheValid = existingChapterCache.map {
                    $0.engineRequested == engine && $0.accuracy == accuracy && $0.outputLanguage == resolvedLang && !$0.chapters.isEmpty
                } ?? false
                let tagsCacheValid = existingTagCache.map {
                    $0.engineRequested == engine && $0.accuracy == accuracy && $0.outputLanguage == resolvedLang && !$0.tags.isEmpty
                } ?? false

                if skipCached && (!needChapters || (chaptersCacheValid && !writeChaptersToVideo)) && (!needTags || (tagsCacheValid && !saveTagsToNFO)) {
                    skippedCount += 1
                    await MainActor.run {
                        guard let self else { return }
                        self.folderBatchSkippedCount = skippedCount
                        self.folderBatchCompletedCount = index + 1
                        if index < self.folderBatchItems.count { self.folderBatchItems[index].state = .skipped }
                    }
                    continue
                }

                async let nfoTask = Self.loadAnalysisNFOContext(for: filePath)
                async let subTask = Self.loadAnalysisSubtitleContext(for: filePath, activeExternalSubPaths: [], hasEmbeddedTextSub: true)
                let (nfoContext, subtitleContext) = await (nfoTask, subTask)
                var itemHadWork = false
                var itemFailed = false
                var itemErrorDetail = ""

                var latestChapterResult: ChapterAnalysisResult? = existingChapterCache
                if needChapters && (!skipCached || !chaptersCacheValid) {
                    let result = await ChapterAnalysisEngine.shared.analyze(
                        path: filePath,
                        duration: dur,
                        existingChapters: embeddedChapters,
                        engine: engine,
                        accuracy: accuracy,
                        outputLanguage: outputLang,
                        nfoContext: nfoContext,
                        subtitleContext: subtitleContext,
                        vlmEndpoint: vlmEndpoint,
                        vlmModelName: vlmModelName,
                        vlmModelPath: vlmPath,
                        ffmpegURL: ffmpegURL,
                        forceRefresh: !skipCached,
                        onProgress: { [weak self] subProg, msg in
                            let combined = (Double(index) + subProg * (needTags ? 0.55 : 0.95)) / Double(total)
                            Task { @MainActor in
                                guard let self, self.folderBatchBusy else { return }
                                self.folderBatchProgress = combined
                                if !msg.isEmpty {
                                    self.folderBatchStatus = "\(index + 1)/\(total) · \(fileName) · \(msg)"
                                    if index < self.folderBatchItems.count {
                                        self.folderBatchItems[index].state = .running(msg)
                                    }
                                }
                            }
                        }
                    )
                    if !result.chapters.isEmpty {
                        latestChapterResult = result
                        itemHadWork = true
                    } else {
                        itemFailed = true
                        itemErrorDetail = result.note.isEmpty ? String(localized: "Chapter analysis returned no results") : result.note
                    }
                }

                var latestTagResult: TagRecommendationResult? = existingTagCache
                if needTags && (!skipCached || !tagsCacheValid) && !Task.isCancelled {
                    let tagResult = await ContentTagRecommender.shared.recommend(
                        path: filePath,
                        duration: dur,
                        titleHint: fileStem,
                        engine: engine,
                        accuracy: accuracy,
                        outputLanguage: outputLang,
                        nfoContext: nfoContext,
                        subtitleContext: subtitleContext,
                        vlmEndpoint: vlmEndpoint,
                        vlmModelName: vlmModelName,
                        forceRefresh: !skipCached,
                        onProgress: { [weak self] subProg, msg in
                            let offset = needChapters ? 0.55 : 0.0
                            let scale = needChapters ? 0.40 : 0.95
                            let combined = (Double(index) + offset + subProg * scale) / Double(total)
                            Task { @MainActor in
                                guard let self, self.folderBatchBusy else { return }
                                self.folderBatchProgress = combined
                                if !msg.isEmpty {
                                    self.folderBatchStatus = "\(index + 1)/\(total) · \(fileName) · \(msg)"
                                    if index < self.folderBatchItems.count {
                                        self.folderBatchItems[index].state = .running(msg)
                                    }
                                }
                            }
                        }
                    )
                    if !tagResult.tags.isEmpty {
                        latestTagResult = tagResult
                        itemHadWork = true
                    } else {
                        itemFailed = true
                        if itemErrorDetail.isEmpty {
                            itemErrorDetail = tagResult.note.isEmpty ? String(localized: "Tag recognition returned no results") : tagResult.note
                        }
                    }
                }

                if needTags && saveTagsToNFO, let tagResult = latestTagResult, !tagResult.tags.isEmpty, !Task.isCancelled {
                    let chosen = tagResult.tags.filter { $0.confidence >= 0.6 }.map(\.name)
                    let tagsToSave = chosen.isEmpty ? Array(tagResult.tags.prefix(5).map(\.name)) : chosen
                    if !tagsToSave.isEmpty {
                        let snapshot = await MediaNFOCache.shared.localSnapshot(for: filePath)
                        var metadata = snapshot.metadata ?? MediaNFOMetadata()
                        if metadata.title.isEmpty { metadata.title = fileStem }
                        if metadata.plot.isEmpty && !tagResult.overview.isEmpty { metadata.plot = tagResult.overview }
                        var merged = metadata.tags
                        for t in tagsToSave where !merged.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) {
                            merged.append(t)
                        }
                        metadata.tags = Array(merged.prefix(36))
                        do {
                            _ = try await MediaNFOCache.shared.saveLocalMetadata(
                                metadata,
                                forMediaPath: filePath,
                                preferredNFOURL: snapshot.nfoURL,
                                expectedModification: snapshot.modification,
                                expectedContents: snapshot.contents,
                                expectsMissing: snapshot.nfoURL == nil
                            )
                            itemHadWork = true
                        } catch {
                            itemFailed = true
                            if itemErrorDetail.isEmpty { itemErrorDetail = error.localizedDescription }
                        }
                    }
                }

                if needChapters && writeChaptersToVideo, let chResult = latestChapterResult, !chResult.chapters.isEmpty,
                   ChapterFileWriter.supports(path: filePath), !Task.isCancelled {
                    await MainActor.run {
                        if let self, index < self.folderBatchItems.count {
                            self.folderBatchItems[index].state = .running(String(localized: "Writing Chapters…"))
                        }
                    }
                    let preWriteTags = await ContentTagRecommender.shared.cachedResult(path: filePath) ?? latestTagResult
                    let cleanSource = ChapterAnalysisEngine.sanitizeAnalyzedChapters(chResult.chapters, duration: dur, minGap: 1.0)
                    var rawEntries: [ChapterFileWriter.ChapterEntry] = []
                    for ch in cleanSource {
                        let summary = ch.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                        let embeddedTitle = (!summary.isEmpty && !ch.title.contains(summary)) ? "\(ch.title) · \(summary)" : ch.title
                        let endTime = max(ch.time + 0.1, ch.endTime)
                        rawEntries.append(ChapterFileWriter.ChapterEntry(title: embeddedTitle, start: ch.time, end: endTime))
                    }
                    let entries = ChapterFileWriter.normalizeEntries(rawEntries, minGap: 1.0)
                    let updatedAnalyzed: [AnalyzedChapter] = entries.enumerated().map { cIdx, entry in
                        let srcSummary = cIdx < cleanSource.count ? cleanSource[cIdx].summary.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                        return AnalyzedChapter(id: cIdx, time: entry.start, endTime: entry.end, title: entry.title, summary: srcSummary, isGenerated: false)
                    }
                    do {
                        try await ChapterFileWriter.write(chapters: entries, toVideoPath: filePath, ffmpegURL: ffmpegURL)
                        let updatedResult = ChapterAnalysisResult(
                            chapters: updatedAnalyzed,
                            engineRequested: chResult.engineRequested,
                            engineUsed: chResult.engineUsed,
                            accuracy: chResult.accuracy,
                            outputLanguage: chResult.outputLanguage,
                            usedNFOContext: chResult.usedNFOContext,
                            usedSubtitleContext: chResult.usedSubtitleContext,
                            note: String(localized: "Wrote \(entries.count) chapters into video file (lossless)"),
                            updatedAt: Date().timeIntervalSince1970
                        )
                        await ChapterAnalysisEngine.shared.storeUpdatedResult(updatedResult, path: filePath, chapterCount: entries.count)
                        if let preWriteTags {
                            await ContentTagRecommender.shared.storeUpdatedResult(preWriteTags, path: filePath)
                        }
                        latestChapterResult = updatedResult
                        itemHadWork = true
                    } catch {
                        itemFailed = true
                        if itemErrorDetail.isEmpty { itemErrorDetail = error.localizedDescription }
                    }
                }

                let finalItemState: BatchAnalysisItemState
                if itemFailed && !itemHadWork {
                    failedCount += 1
                    finalItemState = .failed(itemErrorDetail)
                } else if itemHadWork {
                    analyzedCount += 1
                    finalItemState = .completed
                    let elapsed = ProcessInfo.processInfo.systemUptime - itemStart
                    processedWorkDuration += max(0.5, elapsed)
                    processedWorkCount += 1
                } else {
                    skippedCount += 1
                    finalItemState = .skipped
                }

                let remaining = max(0, total - (index + 1))
                let etaText: String
                if remaining > 0 && processedWorkCount > 0 {
                    let avg = processedWorkDuration / Double(processedWorkCount)
                    etaText = Self.formatBatchETA(seconds: avg * Double(remaining))
                } else {
                    etaText = ""
                }

                let finalChResult = latestChapterResult
                let finalTagResult = latestTagResult
                await MainActor.run {
                    guard let self else { return }
                    self.folderBatchCompletedCount = index + 1
                    self.folderBatchSkippedCount = skippedCount
                    self.folderBatchFailedCount = failedCount
                    self.folderBatchETA = etaText
                    if index < self.folderBatchItems.count {
                        self.folderBatchItems[index].state = finalItemState
                    }
                    if self.path.hasPrefix("/"), URL(fileURLWithPath: self.path).standardizedFileURL.path == filePath {
                        if let finalChResult, !finalChResult.chapters.isEmpty {
                            if writeChaptersToVideo && ChapterFileWriter.supports(path: filePath) {
                                self.chapters = finalChResult.chapters.map { MediaChapter(id: $0.id, title: $0.title, time: $0.time) }
                                self.generatedChapters = []
                                if let stamp = PlaybackFileStamp.read(filePath) { self.localMemoryContext = (filePath, stamp) }
                            }
                            self.applyChapterAnalysisResult(finalChResult, showOSD: false)
                        }
                        if let finalTagResult, !finalTagResult.tags.isEmpty {
                            self.applyTagRecommendationResult(finalTagResult, showOSD: false)
                        }
                    }
                }

                if priority == .background && !Task.isCancelled && index + 1 < total {
                    try? await Task.sleep(for: .milliseconds(350))
                }
            }

            let wasCancelled = Task.isCancelled
            await MainActor.run {
                guard let self else { return }
                self.folderBatchBusy = false
                self.folderBatchPaused = false
                self.folderBatchETA = ""
                if !wasCancelled {
                    self.folderBatchProgress = 1.0
                    let summary = String(localized: "Batch complete: \(analyzedCount) analyzed · \(skippedCount) skipped · \(failedCount) failed")
                    self.folderBatchSummary = summary
                    self.folderBatchStatus = summary
                    self.osd.show("Batch Analysis Complete (\(analyzedCount)/\(total))", symbol: "checkmark.circle.fill")
                }
            }
        }
    }

    private func evaluateAutoSkipIfNeeded() {
        guard detectIntroOutro, loaded, !paused, !mediaSwitch.active,
              scrubPath == nil, timeline.pendingSeek == nil,
              playbackActivity == .playing, mediaSeekable else { return }
        guard let segment = activeSkipSegment, !autoSkippedSegmentIDs.contains(segment.id) else { return }
        if (segment.kind == .intro && autoSkipIntro) || (segment.kind == .outro && autoSkipOutro) {
            skipSegment(segment, automatic: true)
        }
    }

    private func refreshEffectiveSourceIfNeeded() {
        guard autoDownsampleLowEffectiveSource, master, loaded, hasMotionVideo, !systemHDRActive,
              path.hasPrefix("/"), duration.isFinite, duration >= 10 else { return }
        let rawW = (source["w"] as? NSNumber)?.intValue ?? 0
        let rawH = (source["h"] as? NSNumber)?.intValue ?? 0
        let fps = number("container-fps") ?? 0
        guard rawW >= 320, rawH >= 320, fps > 0 else { return }
        let targetPath = path
        let targetDuration = duration
        let key = "\(targetPath)|\(rawW)x\(rawH)@\(Int((fps * 100).rounded()))"
        guard key != effectiveSourceKey else { return }
        effectiveSourceKey = key
        effectiveSourceTask?.cancel()
        effectiveSourceAnalyzing = true
        let ffmpegURL = FFmpegPreviewDecoder.executable
        effectiveSourceTask = Task.detached(priority: .utility) { [weak self] in
            if let cached = await EffectiveSourceAnalyzer.shared.cachedProfile(path: targetPath, width: rawW, height: rawH, fps: fps) {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.path == targetPath, self.autoDownsampleLowEffectiveSource else { return }
                    self.effectiveSourceAnalyzing = false
                    if self.effectiveSourceProfile != cached {
                        self.effectiveSourceProfile = cached
                        self.apply()
                    }
                }
                return
            }
            // Brief yield so initial playback startup is never contended.
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard !Task.isCancelled else { return }
            let profile = await EffectiveSourceAnalyzer.shared.analyze(
                path: targetPath,
                width: rawW,
                height: rawH,
                fps: fps,
                duration: targetDuration,
                ffmpegURL: ffmpegURL
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath, self.autoDownsampleLowEffectiveSource else { return }
                self.effectiveSourceAnalyzing = false
                self.effectiveSourceProfile = profile
                if profile.hasAnyReduction {
                    self.apply()
                }
            }
        }
    }

    /// Resource-gated background prewarm for the next local playlist item when its resolution differs
    /// from the current video (same-resolution items already hit the <0.1ms warm session cache with 0 cost).
    private func prewarmNextPlaylistAppleFIIfNeeded() {
        guard fi == "apple", master, !fallback, loaded, hasMotionVideo, !systemHDRActive,
              !paused, !windowTransition, !liveResizing, !enhancementWarming,
              scrubPath == nil, timeline.pendingSeek == nil,
              duration.isFinite, duration >= 30.0 else { return }
        let remaining = duration - position
        guard remaining >= 3.0 && remaining <= 25.0 else { return }
        let nextIdx = queueIndex + 1
        guard nextIdx >= 0 && nextIdx < queue.count else { return }
        let nextPath = queue[nextIdx].filename
        guard nextPath.hasPrefix("/"), nextPath != path else { return }
        // Only prewarm when current Apple FI is active and GPU has >=35% spare frame budget.
        let fiMeta = meta("iive-fi")
        guard fiMeta["state"] == "active" else { return }
        if let p95 = Double(fiMeta["p95_processing_ms"] ?? ""),
           let budget = Double(fiMeta["pair_budget_ms"] ?? ""),
           p95.isFinite, budget.isFinite, budget > 0, p95 >= budget * 0.65 { return }
        let curW = (source["w"] as? NSNumber)?.intValue ?? 0
        let curH = (source["h"] as? NSNumber)?.intValue ?? 0
        let factor = rifePerformance.effectiveFactor(appleFIFactor)
        let quality = effectiveAppleFIQuality
        let key = "\(nextPath)|\(factor)|\(quality)"
        guard key != nextPrewarmKey else { return }
        nextPrewarmKey = key
        nextPrewarmTask?.cancel()
        nextPrewarmTask = Task.detached(priority: .background) { [weak self] in
            let url = URL(fileURLWithPath: nextPath)
            let ext = url.pathExtension.lowercased()
            guard ["mp4", "mov", "m4v"].contains(ext) else { return }
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let naturalSize = try? await track.load(.naturalSize),
                  let transform = try? await track.load(.preferredTransform) else { return }
            guard !Task.isCancelled else { return }
            let transformed = naturalSize.applying(transform)
            let nw = Int(abs(transformed.width).rounded())
            let nh = Int(abs(transformed.height).rounded())
            // Same resolution already reuses the live warm session with zero work.
            guard nw >= 64, nh >= 64, (nw & 1) == 0, (nh & 1) == 0, nw <= 3840, nh <= 2160,
                  (nw != curW || nh != curH) else { return }
            await MainActor.run {
                guard let self, !self.paused, self.fi == "apple", self.nextPrewarmKey == key else { return }
                self.session?.prewarmAppleFI(withWidth: Int32(nw), height: Int32(nh), factor: Int32(factor), quality: quality, is10Bit: self.appleFIHDRSupported)
            }
        }
    }

    func shutdown() { configureTask?.cancel(); configureTask = nil; applyTask?.cancel(); applyTask = nil; systemHDRPlayback.close(restoring: false); effectiveSourceTask?.cancel(); effectiveSourceTask = nil; effectiveSourceKey = ""; nextPrewarmTask?.cancel(); nextPrewarmTask = nil; nextPrewarmKey = ""; effectiveSourceProfile = nil; effectiveSourceAnalyzing = false; preScaleActiveLabel = ""; preFPSActiveLabel = ""; srEffectActive = false; fiEffectActive = false; activeFIDisplayTag = ""; subtitleDiscoveryTask?.cancel(); subtitleDiscoveryTask = nil; introOutroTask?.cancel(); introOutroTask = nil; introOutroRequestKey = ""; chapterAnalysisTask?.cancel(); chapterAnalysisTask = nil; chapterWriteTask?.cancel(); chapterWriteTask = nil; folderBatchTask?.cancel(); folderBatchTask = nil; folderBatchBusy = false; folderBatchPaused = false; folderBatchETA = ""; folderBatchItems = []; ManagedProcessRunner.terminateAll(); chapterAnalysisKey = ""; chapterAnalysisBusy = false; chapterWriteBusy = false; chapterAnalysisProgress = 0; chapterAnalysisEngineUsed = .native; chapterAnalysisAccuracyUsed = .balanced; chapterAnalysisStatus = ""; generatedChapters = []; chapterSummaries = [:]; tagRecommendationTask?.cancel(); tagRecommendationTask = nil; tagRecommendationKey = ""; tagRecommendationBusy = false; tagRecommendationProgress = 0; tagRecommendationEngineUsed = .native; tagRecommendationStatus = ""; recommendedTags = []; recommendedTagOverview = ""; selectedRecommendedTags = []; skipSegments = []; dismissedSkipSegmentIDs = []; autoSkippedSegmentIDs = []; mediaSwitch = MediaSwitchPresentation(); playbackGeometry.reset(); windowLifecycle.resetTransientState(); savePosition(); playbackActivity = .idle; resumeNotice = PlaybackResumeNotice(); resumedFrom = nil; remotePlaybackContext = nil; networkResumeStatus = ""; localPreparationTask?.cancel(); localPreparationTask = nil; localMemoryContext = nil; networkBuffering = false; networkReconnecting = false; networkRetryAvailable = false; networkRetryAttempt = 0; remoteMetadataDeferred = false; metadataContinuity = PlaybackContinuityGate(); performanceContinuity = PlaybackContinuityGate(); remoteResolution?.cancel(); remoteResolution = nil; remoteEntries.removeAll(); pendingRemote = nil; Task { await remoteMetadata.clear() }; mediaTitleNotice = MediaTitleNotice(); transportTitleHovered = false; transportTitle = ""; transportArtworkTask?.cancel(); transportArtworkTask = nil; transportArtworkPath = ""; transportArtwork = nil; mediaOpening = false; pendingNetwork = nil; showNetworkSheet = false; recordingMetrics = false; recordedMetricsSamples = 0; audioArtwork.clear(); audioOnly = false; hasMotionVideo = false; audioArtist = ""; audioAlbum = ""; cancelScrubbing(); seekPreviewTask?.cancel(); seekPreviewTask = nil; frameActions.close(); liveCaptions.stop(); liveCaptionPlacement = "off"; secondarySubtitleID = "no"; queuePopover = false; quickSettings = false; cancelFolderScan(); queueDateTask?.cancel(); customQueueOrder = []; queueDates = [:]; queueMembership = ""; queueDateMembership = ""; queueOrderRequest = ""; deferredSnapshot = nil; windowModes.prepareForShutdown(self); savePosition(); session?.shutdown(); fileDialogs.shutdown(); windowModes.resetAfterClose(self); session = nil; lastDecoderOption = ""; colorProfileTask?.cancel(); cachedPlaylist = nil; cachedChapters = nil; telemetry.reset(); timeline.reset(); enhancementWarming = false; loaded = false; adaptiveLightGlass = false; muted = false; queue = []; chapters = []; queueIndex = -1; path = ""; title = PlayerIdentity.displayName; paused = true; audioTracks = []; subtitles = []; audioID = "no"; subtitleID = "no"; srStatus = "Off"; fiStatus = "Off"; error = ""; skipResumePath = nil; lastPlan = ""; fileEpoch = ""; menuState.sync(from: self); nowPlaying.clear() }
}
private extension String { var nonempty: String? { isEmpty ? nil : self } }

private func preference(_ key: String, default fallback: Double, range: ClosedRange<Double>) -> Double {
    let value = UserDefaults.standard.object(forKey: key) as? Double ?? fallback
    return value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
}
