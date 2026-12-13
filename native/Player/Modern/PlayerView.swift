// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import Combine

/// Native indeterminate progress, delayed slightly so fast opens do not flash.
/// The video surface stays mounted; no screenshot/readback on the UI thread.
struct MediaLoadingOverlay: View {
    let message: String
    var compact = false
    var onCancel: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showProgress = false

    var body: some View {
        ZStack {
            if showProgress {
                HStack(spacing: 12) {
                    ProgressView().controlSize(compact ? .small : .regular)
                    Text(message).font(compact ? .caption : .callout).lineLimit(2)
                        .contentTransition(.opacity)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: message)
                    if let onCancel {
                        Button("Cancel", action: onCancel)
                            .buttonStyle(.bordered)
                            .controlSize(compact ? .mini : .small)
                    }
                }
                .foregroundStyle(.primary)
                .padding(compact ? 12 : 18)
                .modifier(PlaybackGlass(cornerRadius: compact ? 16 : 22))
                .padding(20)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .allowsHitTesting(onCancel != nil)
        .accessibilityLabel(message)
        .task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { showProgress = true }
        }
    }
}

/// Reference box for last-activity timestamp, manual hide suppression, and lower-half motion detection
/// so high-frequency mouse movement in `.onContinuousHover` never invalidates SwiftUI view state unnecessarily.
@MainActor final class ActivityTracker {
    var last = Date()
    var lastTopHover = Date.distantPast
    var isHoveringCanvas = false
    private var manuallyHiddenAt = Date.distantPast
    private var hiddenLocation: CGPoint?
    private var lastHoverLocation: CGPoint?
    private var tapTask: Task<Void, Never>?

    func shouldRevealOnHover(at location: CGPoint, canvasHeight: CGFloat, controlsVisible: Bool) -> Bool {
        isHoveringCanvas = true
        let previous = lastHoverLocation
        lastHoverLocation = location
        guard let previous else { return false }

        // Require actual cursor movement (not stationary rest).
        let movedDistance = hypot(location.x - previous.x, location.y - previous.y)
        guard movedDistance >= 4.0 else { return false }

        // Require cursor to be in the lower half of the window/canvas (y increases downward in local coordinates).
        guard canvasHeight > 0, location.y >= canvasHeight * 0.5 else { return false }

        if controlsVisible {
            last = Date()
            return false
        }
        let now = Date()
        if now.timeIntervalSince(manuallyHiddenAt) < 0.45 {
            return false
        }
        if let hiddenLocation {
            let distance = hypot(location.x - hiddenLocation.x, location.y - hiddenLocation.y)
            if distance < 16 { return false }
        }
        self.hiddenLocation = nil
        return true
    }

    func resetHover() {
        isHoveringCanvas = false
        lastHoverLocation = nil
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    func isCursorNearTopEdge(of window: NSWindow?, threshold: CGFloat = 80) -> Bool {
        guard let window else { return false }
        let mouseInWindow = window.mouseLocationOutsideOfEventStream
        let distanceFromTop = window.frame.height - mouseInWindow.y
        let aboveWindowAllowance: CGFloat = window.styleMask.contains(.fullScreen) ? 48 : 0
        return distanceFromTop >= -aboveWindowAllowance && distanceFromTop <= threshold &&
               mouseInWindow.x >= 0 && mouseInWindow.x <= window.frame.width
    }

    func updateCursorVisibility(controlsVisible: Bool, canHideCursor: Bool) {
        if !controlsVisible && canHideCursor && isHoveringCanvas {
            NSCursor.setHiddenUntilMouseMoves(true)
        } else {
            NSCursor.setHiddenUntilMouseMoves(false)
        }
    }

    func recordManualToggle(hiding: Bool) {
        if hiding {
            manuallyHiddenAt = Date()
            hiddenLocation = lastHoverLocation
        } else {
            manuallyHiddenAt = .distantPast
            hiddenLocation = nil
            last = Date()
        }
    }

    func handleCanvasTap(onSingleTap: @escaping @MainActor () -> Void, onDoubleTap: @escaping @MainActor () -> Void) {
        if let existing = tapTask {
            existing.cancel()
            tapTask = nil
            onDoubleTap()
            return
        }
        tapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            self?.tapTask = nil
            onSingleTap()
        }
    }
}

struct VideoSurface: NSViewRepresentable {
    let model: PlayerModel
    func makeNSView(context: Context) -> NSView {
        let host = NSView(frame: .zero)
        let view = VideoView(frame: host.bounds)
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        model.mainVideoHost = host
        DispatchQueue.main.async { model.attach(view) }
        return host
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct PlayerView: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var scrubbing = false
    @State private var hoveringControls = false
    @State private var controlsVisible = true
    @State private var topBarVisible = false
    @State private var activity = ActivityTracker()
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    private var showOverlaySidebar: Bool {
        model.inspector && !model.miniPlayer
    }

    private var isAnyChromeVisible: Bool {
        !model.hasActiveMediaSession || controlsVisible || topBarVisible || showOverlaySidebar || model.quickSettings || model.queuePopover || model.miniPlayer
    }

    private var shouldShowToolbar: Bool {
        if model.miniPlayer { return false }
        // Keep native toolbar items installed throughout fullscreen. The system's
        // onHover policy reveals the titlebar; hiding the toolbar itself disables it.
        if model.fullScreen { return true }
        if model.windowTransition { return false }
        return !model.hasActiveMediaSession || controlsVisible || topBarVisible || showOverlaySidebar
    }

    @ViewBuilder private var leadingToolbarButtons: some View {
        Button { model.openPanel() } label: { Label("Open", systemImage: "folder") }.help("Open media (⌘O)")
        Menu {
            if model.recent.isEmpty { Text("No recent videos") }
            ForEach(model.recent, id: \.self) { path in
                Button(URL(fileURLWithPath: path).lastPathComponent) { model.open(URL(fileURLWithPath: path)) }
            }
        } label: { Label("Recent", systemImage: "clock") }.help("Open recent media")
    }
    @ViewBuilder private var trailingToolbarButtons: some View {
        // Keep automatic toolbar styling so all three items share native glass.
        Button { model.master.toggle() } label: {
            Label("Enhancement", systemImage: model.master ? "sparkles" : "sparkle")
        }.help("Toggle all enhancements (⇧⌘E)")
            .accessibilityValue(model.master ? Text("On") : Text("Off"))
        SettingsLink { Label("Settings", systemImage: "gearshape") }.help("Settings (⌘,)")
        Button { if model.inspector { model.inspector = false } else { model.showSidebar("enhance") } } label: {
            Label("Inspector", systemImage: "sidebar.right")
        }.help("Sidebar (⌥⌘I)")
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            ZStack {
                Color.black.ignoresSafeArea()
                VideoSurface(model: model)
                    .ignoresSafeArea()
                if model.audioOnly && (model.loaded || model.mediaSwitch.active) && !model.miniPlayer {
                    AudioArtworkView(artwork: model.audioArtwork, title: model.title,
                                     artist: model.audioArtist, album: model.audioAlbum)
                        .ignoresSafeArea()
                }
                if model.systemHDRActive && !model.miniPlayer, let player = model.systemHDRPlayback.player {
                    SystemHDRSurface(player: player).ignoresSafeArea()
                    SystemHDRSubtitleOverlay(model: model, hdr: model.systemHDRPlayback)
                }
                if model.miniPlayer {
                    ContentUnavailableView {
                        Label("Playing in Mini Player", systemImage: "pip")
                    } description: {
                        Text("Playback continues in the floating window. Queue and settings remain available here.")
                    } actions: {
                        Button("Return Video to This Window") { model.windowModes.restore(model) }
                            .disabled(model.windowTransition)
                    }.foregroundStyle(.white)
                } else if !model.loaded && !model.mediaSwitch.active {
                    ContentUnavailableView {
                        Label(model.playbackActivity.progressMessage(paused: model.paused, retryAttempt: model.networkRetryAttempt) ??
                              (model.playbackActivity == .failed ? "Playback stopped" : model.mediaSwitch.hasOpened ? "No media playing" : "A better view"),
                              systemImage: model.playbackActivity == .reconnecting || model.networkRetryAvailable ? "network" : "play.rectangle")
                    } description: {
                        if model.playbackActivity.isBusy {
                            ProgressView().controlSize(.small)
                            Text(model.playbackActivity == .reconnecting ? String(localized: "Your queue and playback position are kept while reconnecting.") : String(localized: "Preparing the selected media…"))
                        } else if model.networkRetryAvailable {
                            Text("Your queue is kept. Retry when the connection is ready, or reopen the server to update access.")
                        } else { Text("Drop a video, audio file, or link here—or press ⌘V to paste & play.") }
                    } actions: {
                        Button("Open Media…") { model.openPanel() }.buttonStyle(.borderedProminent)
                        Button("Browse Files", systemImage: "folder") {
                            model.showFileBrowser()
                        }
                        Button("Open Network…", systemImage: "network") { model.showNetworkSheet = true }
                    }.foregroundStyle(.white)
                }
                Group {
                    if (model.mediaSwitch.active || model.streamResolving) && !model.miniPlayer {
                        MediaLoadingOverlay(
                            message: model.streamResolving
                                ? (model.streamResolveMessage.isEmpty ? String(localized: "Resolving stream…") : model.streamResolveMessage)
                                : (model.playbackActivity.progressMessage(paused: model.paused, retryAttempt: model.networkRetryAttempt) ?? "Opening media…"),
                            onCancel: model.streamResolving ? { model.cancelStreamResolution() } : nil
                        )
                        .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: model.mediaSwitch.active || model.streamResolving)
                if !model.miniPlayer, !model.systemHDRActive, model.liveCaptionPlacement != "off" {
                    LiveCaptionOverlay(model: model, captions: model.liveCaptions)
                }
                if model.isSplitCompareActive {
                    SRSplitComparisonOverlay(model: model)
                }
                if model.abCompareActive && model.hasActiveMediaSession && !model.miniPlayer {
                    LiveComparisonHUD(model: model)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                }
                VStack {
                    HStack(alignment: .top) {
                        if model.hasAnyHUDCard && model.hasActiveMediaSession && !model.miniPlayer {
                            VideoInformationHUD(model: model)
                                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                        }
                        Spacer(minLength: 0)
                        if model.hasActiveMediaSession && !model.miniPlayer {
                            OSDToastView(osd: model.osd)
                                .padding(.trailing, showOverlaySidebar ? 328 : 0)
                        }
                    }
                    .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: model.showVideoInfo)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: model.showSummaryCard)
                    Spacer()
                    if !model.error.isEmpty && model.playbackActivity.showsError && !model.miniPlayer {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(model.error, systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.primary).textSelection(.enabled)
                            if model.networkRetryAvailable {
                                HStack {
                                    Button("Retry Playback", systemImage: "arrow.clockwise") { model.retryNetworkPlayback() }
                                        .buttonStyle(.borderedProminent)
                                    Button("Open Network…", systemImage: "network") { model.showNetworkSheet = true }
                                }
                            }
                        }
                            .padding(14).modifier(PlaybackGlass(cornerRadius: 16))
                            .frame(maxWidth: 640)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
                    }
                    if let skipSegment = model.activeSkipSegment, !model.miniPlayer, model.hasActiveMediaSession {
                        HStack {
                            Spacer(minLength: 0)
                            SkipSegmentPill(
                                segment: skipSegment,
                                advancesToNext: model.skipSegmentAdvancesToNext(skipSegment),
                                onSkip: { model.skipActiveSegment() },
                                onDismiss: { model.dismissActiveSkipSegment() }
                            )
                            .padding(.trailing, showOverlaySidebar ? 328 : 0)
                        }
                        .padding(.bottom, 6)
                        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: skipSegment.id)
                    }
                    if model.hasActiveMediaSession {
                        FloatingTransport(model: model, scrubbing: $scrubbing, settings: $model.quickSettings)
                            .frame(maxWidth: 780)
                            .onHover {
                                if hoveringControls != $0 { hoveringControls = $0 }
                                if $0 { activity.last = Date() }
                            }
                            .opacity(controlsVisible ? 1 : 0)
                            .offset(y: reduceMotion || controlsVisible ? 0 : 10)
                            .allowsHitTesting(controlsVisible)
                            .accessibilityHidden(!controlsVisible)
                    }
                }
                .padding(model.miniPlayer ? 10 : 20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Floating overlay sidebar above the video canvas: opening/closing never resizes VideoView
            // (avoiding NSOpenGLView reshape stutter) and stays alive in the hierarchy.
            PlayerSidebar(model: model, active: showOverlaySidebar)
                .frame(width: 320)
                .padding(.top, (model.fullScreen && topBarVisible) ? 58 : 10)
                .padding(.bottom, 10)
                .padding(.trailing, 10)
                .offset(x: showOverlaySidebar ? 0 : 336)
                .opacity(showOverlaySidebar ? 1 : 0)
                .allowsHitTesting(showOverlaySidebar)
                .accessibilityHidden(!showOverlaySidebar)
                .animation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0), value: showOverlaySidebar)
                .animation(reduceMotion ? nil : .snappy(duration: 0.2, extraBounce: 0), value: topBarVisible)
        }
        .overlay {
            if !model.miniPlayer, model.frameActions.textSession.capture != nil {
                LiveTextWindow(session: model.frameActions.textSession)
            }
        }
        .frame(minWidth: 580, minHeight: 340)
        .ignoresSafeArea(.container, edges: model.fullScreen ? .all : [])
        .background(PlayerWindowBridge(model: model).frame(width: 0, height: 0))
        .onAppear {
            model.onCanvasSingleClick = { handleSingleClick() }
            model.setChromeVisible(isAnyChromeVisible)
            if !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding"),
               !model.loaded,
               ProcessInfo.processInfo.arguments.count <= 1 {
                model.showOnboarding = true
            }
        }
        .onChange(of: isAnyChromeVisible) { _, visible in
            model.setChromeVisible(visible)
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                if !model.miniPlayer {
                    if location.y <= 56 || activity.isCursorNearTopEdge(of: model.window, threshold: 62) {
                        activity.lastTopHover = Date()
                        NSCursor.setHiddenUntilMouseMoves(false)
                        if !topBarVisible {
                            topBarVisible = true
                        }
                    } else if topBarVisible && location.y > 92 && !model.isMenuTracking && !activity.isCursorNearTopEdge(of: model.window, threshold: 92) && Date().timeIntervalSince(activity.lastTopHover) > 0.35 {
                        topBarVisible = false
                    }
                }
                let height = max(model.videoView?.bounds.height ?? model.mainVideoHost?.bounds.height ?? 600, 1)
                if activity.shouldRevealOnHover(at: location, canvasHeight: height, controlsVisible: controlsVisible) {
                    revealControls()
                }
            case .ended:
                if !model.miniPlayer && activity.isCursorNearTopEdge(of: model.window, threshold: 92) {
                    activity.lastTopHover = Date()
                    NSCursor.setHiddenUntilMouseMoves(false)
                    if !topBarVisible {
                        topBarVisible = true
                    }
                } else {
                    activity.resetHover()
                    if topBarVisible && !model.isMenuTracking && Date().timeIntervalSince(activity.lastTopHover) > 0.35 {
                        topBarVisible = false
                    }
                }
            }
        }
        .onReceive(timer) { now in
            // The native titlebar is outside the canvas hover area. Keep checking
            // its reveal zone even when both transport and toolbar are hidden.
            guard !model.miniPlayer, !model.windowTransition else { return }
            if model.window?.isKeyWindow == true {
                let nearTop = activity.isCursorNearTopEdge(of: model.window, threshold: topBarVisible ? 92 : 54)
                if nearTop {
                    activity.lastTopHover = now
                    if !topBarVisible {
                        NSCursor.setHiddenUntilMouseMoves(false)
                        topBarVisible = true
                    }
                } else if topBarVisible && !model.isMenuTracking && now.timeIntervalSince(activity.lastTopHover) > 0.4 {
                    topBarVisible = false
                }
            }
            if controlsVisible && !model.isMenuTracking && model.autoHideControls && model.transportTitle.isEmpty && model.resumedFrom == nil && model.loaded && !model.playbackActivity.isBusy && !model.paused && model.timeline.pendingSeek == nil && !scrubbing && !model.quickSettings && !model.queuePopover && !hoveringControls && now.timeIntervalSince(activity.last) > model.controlsHideDelay {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { controlsVisible = false }
                activity.updateCursorVisibility(controlsVisible: false, canHideCursor: !showOverlaySidebar && !hoveringControls && !topBarVisible)
            }
        }
        .sheet(isPresented: $model.showNetworkSheet) { NetworkMediaSheet(model: model) }
        .sheet(isPresented: $model.showExportSheet) { EnhancedExportSheet(model: model) }
        .sheet(isPresented: $model.showOnlineSubtitleSheet) { OnlineSubtitleSheet(model: model) }
        .sheet(isPresented: $model.showOnboarding) { WelcomeOnboardingSheet(model: model) }
        .onChange(of: model.miniPlayer) { scrubbing = false; hoveringControls = false; revealControls() }
        .onChange(of: model.autoHideControls) { revealControls() }
        .onChange(of: model.paused) { revealControls() }
        .onChange(of: model.playbackActivity) { _, newValue in
            switch newValue {
            case .opening, .reconnecting, .failed, .buffering, .warming, .ended:
                revealControls()
            case .idle, .starting, .seeking, .paused, .playing:
                break
            }
        }
        .onChange(of: model.path) { revealControls() }
        .onChange(of: model.resumedFrom) { if model.resumedFrom != nil { revealControls() } }
        .onChange(of: model.transportTitle) { if !model.transportTitle.isEmpty { revealControls() } }
        .onChange(of: model.quickSettings) { revealControls() }
        .onChange(of: model.queuePopover) { revealControls() }
        .onChange(of: model.fullScreen) {
            topBarVisible = activity.isCursorNearTopEdge(of: model.window, threshold: 62)
            revealControls()
        }
        .onExitCommand { if model.queuePopover || model.quickSettings { model.queuePopover = false; model.quickSettings = false } else if model.miniPlayer { model.toggleMiniPlayer() } else if model.fullScreen { model.toggleFullScreen() } }
        .navigationTitle(model.title)
        .toolbar {
            ToolbarItemGroup(placement: .automatic) { leadingToolbarButtons }
            ToolbarSpacer(.flexible, placement: .automatic)
            ToolbarItemGroup(placement: .automatic) { trailingToolbarButtons }
        }
        // SwiftUI owns window/toolbar presentation; AppKit only tracks lifecycle
        // and synchronizes renderer transitions.
        .containerBackground(Color.black, for: .window)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbarColorScheme(model.effectiveChromeColorScheme, for: .windowToolbar)
        .preferredColorScheme(model.effectiveChromeColorScheme)
        .toolbarVisibility(shouldShowToolbar ? .visible : .hidden, for: .windowToolbar)
        .windowToolbarFullScreenVisibility(.onHover)
        .onInteractiveResizeChange { isResizing in
            if model.liveResizing != isResizing {
                model.liveResizing = isResizing
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty else { return false }; model.openFiles(urls); return true
        }
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  let url = try? NetworkMediaRequest.parse(raw) else { return false }
            model.openStreamURL(url)
            return true
        }
    }
    private func revealControls() {
        activity.last = Date()
        NSCursor.setHiddenUntilMouseMoves(false)
        if !controlsVisible {
            withAnimation(reduceMotion ? nil : .easeIn(duration: 0.15)) { controlsVisible = true }
        }
    }
    private func handleSingleClick() {
        if model.queuePopover || model.quickSettings {
            model.queuePopover = false
            model.quickSettings = false
            return
        }
        guard model.loaded else { return }
        let nextVisible = !controlsVisible
        activity.recordManualToggle(hiding: controlsVisible)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            controlsVisible = nextVisible
        }
        activity.updateCursorVisibility(controlsVisible: nextVisible, canHideCursor: !showOverlaySidebar && !hoveringControls && !topBarVisible)
    }
}

struct EnhancementInspector: View {
    let model: PlayerModel
    @StateObject private var observation = SidebarModelObservation()
    let telemetry: PlayerTelemetryState
    let active: Bool
    init(model: PlayerModel, active: Bool = true) {
        self.active = active
        self.model = model
        self.telemetry = model.telemetry
    }
    var body: some View {
        let _ = active ? telemetry.revision : 0
        Form {
            Section("Enhancement") {
                EnhancementControls(model: model)
                Button("Retry Enhancements", systemImage: "arrow.clockwise") { model.retry() }
            }
            Section("Audio & Subtitles") {
                Picker("Audio", selection: Binding(get: { model.audioID }, set: { model.selectTrack("aid", $0) })) {
                    Text("None").tag("no")
                    ForEach(model.audioTracks) { Text($0.title).tag(String($0.id)) }
                }
                SubtitleControls(model: model)
            }
            Section("Live Performance") {
                row("Playback activity", model.playbackActivity.rawValue.capitalized)
                row("Engine phase", model.snapshot["playback-phase"] as? String ?? "N/A")
                row("Display / EDR", model.displayEDRInspectorSummary)
                row("Dropped frames", model.number("frame-drop-count").map { String(Int($0)) } ?? "N/A")
                row("Interpolation job", model.jobTime(model.fi == "rife" ? "iive-rife" : "iive-fi"))
                row("Super resolution job", model.jobTime("iive-sr"))
                row("SR job P50 / P95", model.jobPercentiles("iive-sr"))
                row("FI job P50 / P95", model.jobPercentiles(model.fi == "rife" ? "iive-rife" : "iive-fi"))
                row("SR input", model.meta("iive-sr")["input_surface"] ?? "N/A")
                row("Reused SR outputs", model.meta("iive-sr")["reused_outputs"] ?? "N/A")
                row("Shared SR inputs", model.meta("iive-sr")["shared_inputs"] ?? "N/A")
                row("GPU-normalized SR inputs", model.meta("iive-sr")["normalized_inputs"] ?? "N/A")
                row("SR input / model / output", model.stageTimes("iive-sr"))
                row("SR GPU span / CPU wait", model.modelTiming("iive-sr"))
                let fiFilter = model.fi == "rife" ? "iive-rife" : "iive-fi"
                let fiMeta = model.meta(fiFilter)
                row("FI input", fiMeta["input_surface"] ?? "N/A")
                if let cadence = fiMeta["cadence"], !cadence.isEmpty {
                    let ev = fiMeta["scene_event"] ?? "normal"
                    let regional = fiMeta["regional_mixed"] == "yes"
                    let cadenceLabel = [
                        cadence.capitalized,
                        regional ? "Regional Mixed" : nil,
                        ev != "normal" ? ev.replacingOccurrences(of: "-", with: " ").capitalized : nil
                    ].compactMap { $0 }.joined(separator: " · ")
                    row("FI cadence", cadenceLabel)
                    let cuts = fiMeta["scene_cuts"] ?? "0"
                    let flashes = fiMeta["flash_events"] ?? "0"
                    let mixed = fiMeta["mixed_frames"] ?? "0"
                    let decimated = fiMeta["decimated_frames"] ?? "0"
                    row("FI temporal events", "Cuts \(cuts) · Flash \(flashes) · Mixed \(mixed) · Drop \(decimated)")
                    if let nf = fiMeta["noise_floor"] {
                        let debandActive = model.mpvDebandEnabled || (model.lastAutoDebandValue ?? false)
                        let parts = [
                            nf,
                            fiMeta["grad_orient_diff"].map { "Grad Δ \($0)" },
                            debandActive ? "Deband \(model.currentDebandNoiseTierLabel)" : nil
                        ].compactMap { $0 }.joined(separator: " · ")
                        row("FI noise floor", parts)
                    }
                }
                if model.fi == "apple", let dupHolds = fiMeta["duplicate_holds"] {
                    row("FI static holds", dupHolds)
                }
                row("FI input / model / output", model.stageTimes(fiFilter))
                row("FI GPU span / CPU wait", model.modelTiming(fiFilter))
                row("A/V clock offset", model.number("avsync").map { String(format: "%.1f ms", $0 * 1000) } ?? "N/A")
                row("Drag preview seeks", model.number("iive-scrub-seeks").map { String(Int($0)) } ?? "N/A")
                row("Paused comparison seeks", model.number("iive-split-refresh-seeks").map { String(Int($0)) } ?? "N/A")
                Text("Stage times are worker wall time: input conversion, model API call (including GPU wait), and output wrapping/conversion. They exclude queue and display latency; model calls may produce more than one frame. GPU span covers all timesteps and submission gaps, not GPU utilization. CPU wait overlaps it; do not add the two. Cache reuse, warm-up and unavailable timings show N/A.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("P50/P95 use up to 120 recent active jobs, including reused outputs and scene-cut holds. Seeking resets the sample window. Warm-up without output, bypass and canceled jobs are excluded. Seek counters cover this playback session.")
                    .font(.caption).foregroundStyle(.secondary)

            }
            Section("Processing") {
                Text(model.activePipelineSummary).font(.callout).foregroundStyle(.primary)
                Text("Apple effects: VideoToolbox. Native RIFE and FSRCNNX: FP16 Metal / MPSGraph. Compatible native stages share pooled NV12 IOSurfaces directly from VideoToolbox hardware decoding.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.error.isEmpty { Section("Playback Message") { Text(model.error).font(.caption).foregroundStyle(.orange).textSelection(.enabled) } }
        }
        .onChange(of: active, initial: true) { _, value in observation.update(model, active: value) }
        .onAppear { observation.update(model, active: active) }
        .onDisappear { observation.stop() }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .foregroundStyle(.primary)
    }
    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value).foregroundStyle(.primary).monospacedDigit().textSelection(.enabled)
        }
        .font(.caption)
    }
}

/// Interactive split-wipe comparison overlay for Super Resolution (Original on left vs Super-Resolved on right).
/// Maps the normalized split ratio directly to the letterboxed/pillarboxed video canvas rect.
struct SRSplitComparisonOverlay: View {
    @ObservedObject var model: PlayerModel
    @State private var snappedToCenter = false

    private func videoRect(in canvas: CGSize) -> CGRect {
        let w = (model.source["dw"] as? NSNumber)?.doubleValue ?? (model.source["w"] as? NSNumber)?.doubleValue ?? Double(max(canvas.width, 1))
        let h = (model.source["dh"] as? NSNumber)?.doubleValue ?? (model.source["h"] as? NSNumber)?.doubleValue ?? Double(max(canvas.height, 1))
        guard w > 0, h > 0, canvas.width > 0, canvas.height > 0 else {
            return CGRect(origin: .zero, size: canvas)
        }
        let videoAspect = CGFloat(w / h)
        let canvasAspect = canvas.width / canvas.height
        if canvasAspect > videoAspect {
            let videoHeight = canvas.height
            let videoWidth = videoHeight * videoAspect
            return CGRect(x: (canvas.width - videoWidth) * 0.5, y: 0, width: videoWidth, height: videoHeight)
        } else {
            let videoWidth = canvas.width
            let videoHeight = videoWidth / videoAspect
            return CGRect(x: 0, y: (canvas.height - videoHeight) * 0.5, width: videoWidth, height: videoHeight)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let rect = videoRect(in: geometry.size)
            let splitX = rect.minX + rect.width * CGFloat(model.srSplitRatio)
            ZStack(alignment: .topLeading) {
                // Vertical split line inside the active video area
                Rectangle()
                    .fill(Color.white.opacity(0.88))
                    .frame(width: 1.5, height: rect.height)
                    .shadow(color: .black.opacity(0.65), radius: 2, x: 0, y: 0)
                    .position(x: splitX, y: rect.midY)
                    .allowsHitTesting(false)

                // Left / Right comparison labels near top of divider
                let leftLabel: String = {
                    if model.isFISplitActive {
                        return "Source · \(model.liveSourceFPSLabel)"
                    }
                    return model.preScaleActiveLabel.isEmpty ? "Source · Bilinear" : "Original"
                }()
                let rightLabel: String = {
                    if model.isFISplitActive {
                        let engineTag = model.activeFIDisplayTag.isEmpty ? (model.fi == "rife" ? "RIFE" : "Apple FI") : model.activeFIDisplayTag
                        return "\(engineTag) · \(model.liveComparisonFPSLabel)"
                    }
                    let srName: String = {
                        switch model.sr {
                        case "metalfx": return model.activeMetalFXDisplayLabel
                        case "anime_fidelity": return "Anime Fidelity 2×"
                        case "anime_restoration", "anime_lineart": return "Anime Restoration 2×"
                        case "anime_neural": return "Anime Neural 2× ANE"
                        default: return "FSRCNNX 2×"
                        }
                    }()
                    return model.preScaleActiveLabel.isEmpty ? srName : "↓\(model.preScaleActiveLabel) · \(srName)"
                }()
                HStack(spacing: 12) {
                    Text(leftLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .glassEffect(.regular, in: Capsule())
                    Text(rightLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .glassEffect(.regular, in: Capsule())
                }
                .foregroundStyle(.primary)
                .shadow(color: .black.opacity(0.35), radius: 4, x: 0, y: 1)
                .position(x: min(max(splitX, rect.minX + 90), rect.maxX - 90), y: max(rect.minY + 28, 36))
                .allowsHitTesting(false)

                // Draggable touch-friendly handle on the divider line with 50% center snap & haptic feedback
                Image(systemName: "arrow.left.and.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .shadow(color: .black.opacity(0.35), radius: 5, x: 0, y: 2)
                .frame(width: 56, height: max(rect.height, 48))
                .contentShape(Rectangle())
                .position(x: splitX, y: rect.midY)
                .onTapGesture(count: 2) {
                    model.srSplitRatio = 0.5
                    PlayerHaptics.alignment()
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard rect.width > 1 else { return }
                            let raw = min(0.95, max(0.05, Double((value.location.x - rect.minX) / rect.width)))
                            let nearCenter = abs(raw - 0.5) < 0.014
                            if nearCenter {
                                if !snappedToCenter {
                                    snappedToCenter = true
                                    PlayerHaptics.alignment()
                                }
                                model.srSplitRatio = 0.5
                            } else {
                                if snappedToCenter { snappedToCenter = false }
                                model.srSplitRatio = raw
                            }
                        }
                        .onEnded { _ in
                            snappedToCenter = false
                        }
                )
                .help("Drag to compare Bilinear source (left) vs FSRCNNX (right) · Double-click to center")
            }
        }
    }
}

// MARK: - Live A/B & Split Comparison HUD

private struct LiveComparisonHUD: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack {
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Button {
                        if model.master { model.flipABComparison() }
                    } label: {
                        Label("A · Original", systemImage: "eye")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(!model.master ? Color.accentColor.opacity(0.85) : Color.clear, in: Capsule())
                            .foregroundStyle(!model.master ? .white : .primary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        if !model.master { model.flipABComparison() }
                    } label: {
                        Label("B · Enhanced", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(model.master ? Color.accentColor.opacity(0.85) : Color.clear, in: Capsule())
                            .foregroundStyle(model.master ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(2)
                .background(Color.primary.opacity(0.08), in: Capsule())

                HStack(spacing: 5) {
                    Circle()
                        .fill(model.master ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text("\(model.liveSourceFPSLabel)→\(model.liveComparisonFPSLabel)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                    if model.master && !model.activeFIDisplayTag.isEmpty {
                        Text("· \(model.activeFIDisplayTag)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    let drops = model.liveDropFrameCount
                    Text("· Drops \(drops)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(drops > 0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    if model.master, let audioTag = model.activeAudioSummary {
                        Text("· \(audioTag)")
                            .font(.caption2)
                            .foregroundStyle(.cyan)
                    }
                }

                Divider().frame(height: 16)

                if model.supportsSplitComparison {
                    HStack(spacing: 4) {
                        Button {
                            model.srCompare.toggle()
                        } label: {
                            Label("Split", systemImage: "rectangle.split.2x1")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(model.srCompare ? Color.accentColor.opacity(0.25) : Color.clear, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Toggle Split Comparison (⌥S)")
                        if model.srCompare {
                            ForEach([0.25, 0.5, 0.75], id: \.self) { ratio in
                                Button("\(Int(ratio * 100))%") {
                                    model.srSplitRatio = ratio
                                }
                                .font(.caption2.monospacedDigit())
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                }

                HStack(spacing: 4) {
                    Button(model.abLoopStart.map { "A \(FrameActions.timestamp($0))" } ?? "Set A") {
                        model.setABLoopStart()
                    }
                    .font(.caption.monospacedDigit())
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button(model.abLoopEnd.map { "B \(FrameActions.timestamp($0))" } ?? "Set B") {
                        model.setABLoopEnd()
                    }
                    .font(.caption.monospacedDigit())
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    if model.abLoopStart != nil && model.abLoopEnd != nil {
                        Toggle(isOn: $model.abLoopAutoAlternate) {
                            Text("Alternate")
                                .font(.caption)
                        }
                        .toggleStyle(.button)
                        .controlSize(.mini)
                        .help("Automatically alternate Original and Enhanced on each A-B loop")

                        Button {
                            model.openExportSheet(prefillABLoop: true)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("Export current A-B enhanced clip")
                    }

                    if model.abLoopStart != nil || model.abLoopEnd != nil {
                        Button {
                            model.clearABLoop()
                        } label: {
                            Image(systemName: "xmark.circle")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .help("Clear A-B loop")
                    }
                }

                Button {
                    model.abCompareActive = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close A/B Live Compare (⌥B)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .shadow(color: .black.opacity(0.28), radius: 10, x: 0, y: 4)
            .padding(.top, 16)
            Spacer()
        }
    }
}

// MARK: - Enhanced Pipeline Offline Export Sheet

private struct EnhancedExportSheet: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject private var exporter: EnhancedOfflineExporter

    init(model: PlayerModel) {
        self.model = model
        self._exporter = ObservedObject(wrappedValue: model.offlineExport)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Export Enhanced Video / Clip", systemImage: "film.stack")
                    .font(.headline)
                Spacer()
                Button("Close") {
                    if !exporter.isExporting { model.showExportSheet = false }
                }
                .disabled(exporter.isExporting)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Active Enhancement Pipeline")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(Color.accentColor)
                    Text(model.activeExportPipelineSummary)
                        .font(.callout.weight(.medium))
                    Spacer()
                    if model.isHDRSource {
                        Text("HDR10 10-bit")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.2), in: Capsule())
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }

            VStack(alignment: .leading, spacing: 8) {
                Picker("Export Range", selection: $exporter.rangeMode) {
                    ForEach(EnhancedExportRangeMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(exporter.isExporting)

                if exporter.rangeMode == .clip {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Start: \(FrameActions.timestamp(exporter.startTime))")
                                .font(.caption.monospacedDigit())
                            HStack(spacing: 6) {
                                Slider(value: $exporter.startTime, in: 0...max(0.5, model.duration))
                                    .disabled(exporter.isExporting)
                                Button("Current") {
                                    exporter.startTime = min(model.position, max(0, exporter.endTime - 0.5))
                                }
                                .controlSize(.small)
                                .disabled(exporter.isExporting)
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("End: \(FrameActions.timestamp(exporter.endTime))")
                                .font(.caption.monospacedDigit())
                            HStack(spacing: 6) {
                                Slider(value: $exporter.endTime, in: 0...max(0.5, model.duration))
                                    .disabled(exporter.isExporting)
                                Button("Current") {
                                    exporter.endTime = max(model.position, min(model.duration, exporter.startTime + 0.5))
                                }
                                .controlSize(.small)
                                .disabled(exporter.isExporting)
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        Button("±5s Around Current") {
                            let dur = max(0.5, model.duration)
                            exporter.startTime = max(0, model.position - 5)
                            exporter.endTime = min(dur, exporter.startTime + 10)
                        }
                        .controlSize(.small)
                        .disabled(exporter.isExporting)
                        if let a = model.abLoopStart, let b = model.abLoopEnd, b > a + 0.2 {
                            Button("Use A-B Loop (\(FrameActions.timestamp(a))–\(FrameActions.timestamp(b)))") {
                                exporter.startTime = a
                                exporter.endTime = b
                            }
                            .controlSize(.small)
                            .disabled(exporter.isExporting)
                        }
                        Spacer()
                        Text("Duration: \(FrameActions.timestamp(max(0, exporter.endTime - exporter.startTime)))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Form {
                Picker("Video Codec", selection: $exporter.codec) {
                    ForEach(EnhancedExportCodec.allCases) { item in
                        Text(item.label).tag(item)
                    }
                }
                .disabled(exporter.isExporting)

                if exporter.codec != .proresVT {
                    Picker("Target Bitrate", selection: $exporter.quality) {
                        ForEach(EnhancedExportQuality.allCases) { q in
                            Text(q.label).tag(q)
                        }
                    }
                    .disabled(exporter.isExporting)
                }

                Toggle("Keep Audio Track (AAC 192 kbps)", isOn: $exporter.includeAudio)
                    .disabled(exporter.isExporting)
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(height: exporter.codec == .proresVT ? 105 : 145)

            HStack(spacing: 6) {
                Menu("Presets (\(exporter.savedPresets.count))") {
                    if exporter.savedPresets.isEmpty {
                        Text("No saved presets")
                    } else {
                        ForEach(exporter.savedPresets) { preset in
                            Button(preset.name) {
                                exporter.applyPreset(preset)
                            }
                        }
                        Divider()
                        Menu("Delete Preset") {
                            ForEach(exporter.savedPresets) { preset in
                                Button(preset.name, role: .destructive) {
                                    exporter.deletePreset(preset.id)
                                }
                            }
                        }
                    }
                }
                .controlSize(.small)
                .disabled(exporter.isExporting)

                Button("Save Preset") {
                    exporter.saveCurrentPreset(name: "")
                }
                .controlSize(.small)
                .disabled(exporter.isExporting)

                Spacer()
                if !exporter.queueJobs.isEmpty {
                    let doneCount = exporter.queueJobs.filter {
                        if case .completed = $0.status { return true }
                        return false
                    }.count
                    Text("Queue: \(doneCount)/\(exporter.queueJobs.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("Clear Finished") {
                        exporter.clearFinishedJobs()
                    }
                    .controlSize(.small)
                }
            }

            if !exporter.queueJobs.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(exporter.queueJobs) { job in
                            HStack(spacing: 8) {
                                switch job.status {
                                case .pending:
                                    Image(systemName: "clock").foregroundStyle(.secondary)
                                case .running:
                                    ProgressView().controlSize(.mini)
                                case .completed:
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                case .failed:
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                                case .cancelled:
                                    Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                                }
                                Text(job.title)
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer()
                                if case .completed(let sizeStr) = job.status {
                                    Text(sizeStr)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Button("Reveal") {
                                        NSWorkspace.shared.activateFileViewerSelecting([job.destinationURL])
                                    }
                                    .controlSize(.mini)
                                } else if case .failed(let msg) = job.status {
                                    Text(msg)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .frame(maxHeight: 90)
                .padding(8)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }

            if exporter.isExporting || exporter.progress > 0 || !exporter.statusText.isEmpty || !exporter.errorMessage.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if exporter.isExporting || exporter.progress > 0 {
                        ProgressView(value: exporter.progress, total: 1.0)
                            .progressViewStyle(.linear)
                    }
                    HStack {
                        Text(exporter.errorMessage.isEmpty ? exporter.statusText : exporter.errorMessage)
                            .font(.caption)
                            .foregroundStyle(exporter.errorMessage.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                        Spacer()
                        if !exporter.speedText.isEmpty {
                            Text("\(exporter.speedText) · Elapsed \(exporter.elapsedText)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            HStack {
                if let url = exporter.outputURL {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    Button("Open in Player") {
                        model.showExportSheet = false
                        model.open(url)
                    }
                }
                Spacer()
                Button("Add to Queue…") {
                    exporter.enqueueCurrentClipAndChooseDestination(model: model)
                }
                .disabled(!model.loaded || model.path.isEmpty)
                if exporter.isExporting {
                    Button("Cancel Export", role: .destructive) {
                        exporter.cancel()
                    }
                } else {
                    Button("Choose Destination & Export…") {
                        exporter.chooseDestinationAndStart(model: model)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.loaded || model.path.isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}

// MARK: - First-Run Welcome Onboarding Sheet

private struct WelcomeOnboardingSheet: View {
    @ObservedObject var model: PlayerModel
    @State private var defaultFolderName = ""
    @State private var statusMessage = ""
    private let headroom = AppleSiliconHeadroom.current

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "sparkles.tv")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 52, height: 52)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Welcome to Luma Player")
                        .font(.title2.bold())
                    Text("\(headroom.gpuName) · \(headroom.unifiedMemoryGB) GB Unified Memory")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "wand.and.stars")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Auto-Profile AI Enhancement", isOn: $model.autoEnhancementProfile)
                            .font(.callout.weight(.semibold))
                        Text(headroom.recommendationSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider().opacity(0.4)

                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "folder.badge.plus")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Default Media Library Folder")
                            .font(.callout.weight(.semibold))
                        Text("Choose a local or mounted NAS folder to browse posters, NFO metadata, and play queues immediately.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Button("Choose Folder…", systemImage: "folder") {
                                model.fileDialogs.importFiles(title: "Choose Default Media Folder", types: [.folder]) { result in
                                    if case .success(let urls) = result, let picked = urls.first {
                                        do {
                                            try model.fileDialogs.saveDefaultBrowserFolder(picked)
                                            defaultFolderName = picked.lastPathComponent
                                            statusMessage = ""
                                        } catch {
                                            statusMessage = error.localizedDescription
                                        }
                                    }
                                }
                            }
                            .controlSize(.small)
                            if !defaultFolderName.isEmpty {
                                Label(defaultFolderName, systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                }

                Divider().opacity(0.4)

                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "cpu")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Native Apple Silicon Pipeline")
                            .font(.callout.weight(.semibold))
                        Text("Metal / Vulkan gpu-next HDR · VideoToolbox HWDec · Apple Optical Flow · On-Device Speech & Translation")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            if !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Button("Skip") {
                    finish(applyRecommended: false)
                }
                Spacer()
                Button("Get Started") {
                    finish(applyRecommended: true)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 500)
        .onAppear {
            if let existing = try? model.fileDialogs.restoreDefaultBrowserFolder() {
                defaultFolderName = existing.lastPathComponent
            }
        }
    }

    private func finish(applyRecommended: Bool) {
        if applyRecommended {
            model.tier = headroom.recommendedRIFETier
            model.targetFPS = headroom.recommendedTargetFPS
        }
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        model.showOnboarding = false
    }
}

