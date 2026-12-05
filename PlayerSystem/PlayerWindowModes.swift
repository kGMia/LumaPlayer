// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import Combine
import AppKit
import UniformTypeIdentifiers

/// Hidden sidebar pages retain their SwiftUI state without subscribing to player broadcasts.
@MainActor final class SidebarModelObservation: ObservableObject {
    @Published private var revision: UInt64 = 0
    private var subscription: AnyCancellable?

    func update(_ model: PlayerModel, active: Bool) {
        subscription = nil
        guard active else { return }
        subscription = model.objectWillChange.sink { [weak self] _ in
            self?.revision &+= 1
        }
    }
    func stop() { subscription = nil }
}

/// Hosts LumaPlayer's live VideoView inside macOS's native System PiP window (PIP.framework).
private final class PiPContentViewController: NSViewController {
    weak var videoView: VideoView?
    var isPausedProvider: (() -> Bool)?
    var initialSize = NSSize(width: 400, height: 225)

    override func loadView() {
        let container = NSView(frame: NSRect(origin: .zero, size: initialSize))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        container.autoresizingMask = [.width, .height]
        self.view = container
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard let videoView, videoView.superview === view else { return }
        if videoView.frame != view.bounds {
            videoView.frame = view.bounds
        }
        // Only force a redraw when paused so live playback animations never queue redundant draws.
        if isPausedProvider?() == true {
            videoView.requestImmediateRedraw()
        }
    }
}

/// Bridges LumaPlayer's live VideoView (including OpenGL + Metal EDR + RIFE/MetalFX/FSRCNNX enhancements)
/// directly into macOS's native System Picture-in-Picture window via PIP.framework.
@MainActor final class SystemPictureInPictureBridge {
    private var pipController: IIVESystemPiPController?
    private var contentVC: PiPContentViewController?
    private weak var owner: PlayerModel?
    private var stopCompletion: (() -> Void)?
    private var isActive = false
    private var isClosing = false
    private var lastSyncedPaused: Bool? = nil
    private var lastSyncedDuration: Double = -1
    private var lastSyncUptime: TimeInterval = 0

    var isActiveOrStarting: Bool { isActive || isClosing }

    func start(for model: PlayerModel, fallbackToMini: @escaping () -> Void) {
        guard !isActiveOrStarting else { return }
        guard IIVESystemPiPController.isSupported(),
              let videoView = model.videoView,
              let mainWindow = model.window,
              model.hasMotionVideo, !model.audioOnly, !model.systemHDRActive else {
            fallbackToMini()
            return
        }

        owner = model
        isActive = true
        isClosing = false
        lastSyncedPaused = model.paused
        lastSyncedDuration = model.duration
        lastSyncUptime = 0
        // Pause enhancement re-planning across the PiP enter animation to avoid mid-transition GPU stalls.
        model.enhancementPlanResumeAt = ProcessInfo.processInfo.systemUptime + 0.45

        let (vw, vh) = model.windowModes.effectiveVideoDimensions(model)
        let aspect = NSSize(width: max(1, vw.rounded()), height: max(1, vh.rounded()))
        let initWidth: CGFloat = 400
        let initHeight = max(140, (initWidth * aspect.height / max(1, aspect.width)).rounded())

        let vc = PiPContentViewController()
        vc.initialSize = NSSize(width: initWidth, height: initHeight)
        vc.videoView = videoView
        vc.isPausedProvider = { [weak model] in model?.paused ?? true }
        _ = vc.view
        contentVC = vc

        let pip = IIVESystemPiPController()
        pip.onPlay = { [weak self] in
            Task { @MainActor in
                guard let self, let model = self.owner else { return }
                if model.paused { model.togglePause() }
                self.syncPlaybackState(from: model, force: true)
            }
        }
        pip.onPause = { [weak self] in
            Task { @MainActor in
                guard let self, let model = self.owner else { return }
                if !model.paused { model.togglePause() }
                self.syncPlaybackState(from: model, force: true)
            }
        }
        pip.onStop = { [weak self] in
            Task { @MainActor in
                guard let self, let model = self.owner else { return }
                if !model.paused { model.togglePause() }
            }
        }
        pip.onSkipInterval = { [weak self] interval in
            Task { @MainActor in
                guard let self, let model = self.owner, interval.isFinite else { return }
                model.seek(interval, relative: true)
                self.syncPlaybackState(from: model, force: true)
            }
        }
        pip.onWillClose = { [weak self] in
            Task { @MainActor in
                self?.handleWillClose()
            }
        }
        pip.onDidClose = { [weak self] in
            Task { @MainActor in
                self?.handleDidClose()
            }
        }
        pipController = pip

        model.queuePopover = false
        model.quickSettings = false
        model.windowTransition = true
        videoView.prepare(forWindowTransition: { [weak self, weak model, weak videoView, weak mainWindow] in
            guard let self, let model, let videoView, let mainWindow, self.isActive, let vc = self.contentVC, let pip = self.pipController else {
                model?.windowTransition = false
                return
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoView.removeFromSuperview()
            videoView.frame = vc.view.bounds
            videoView.autoresizingMask = [.width, .height]
            vc.view.addSubview(videoView)
            vc.view.layoutSubtreeIfNeeded()
            CATransaction.commit()

            let presented = pip.present(
                vc,
                aspectRatio: aspect,
                playing: !model.paused,
                title: model.title.isEmpty ? nil : model.title,
                replacementWindow: mainWindow,
                replacementRect: mainWindow.contentLayoutRect
            )
            guard presented else {
                if let host = model.mainVideoHost {
                    videoView.removeFromSuperview()
                    videoView.frame = host.bounds
                    videoView.autoresizingMask = [.width, .height]
                    host.addSubview(videoView)
                    host.layoutSubtreeIfNeeded()
                }
                videoView.finishWindowTransition()
                model.windowTransition = false
                self.resetState()
                fallbackToMini()
                return
            }

            videoView.finishWindowTransition()
            model.miniPlayer = true
            model.windowTransition = false
            model.enhancementPlanResumeAt = ProcessInfo.processInfo.systemUptime + 0.35
            mainWindow.orderOut(nil)
            self.syncPlaybackState(from: model, force: true)
        })
    }

    func stop(restoringMainWindow: Bool = true, completion: (() -> Void)? = nil) {
        guard isActiveOrStarting else {
            completion?()
            return
        }
        if let completion {
            let prev = stopCompletion
            stopCompletion = { prev?(); completion() }
        }
        if !restoringMainWindow {
            if let pip = pipController, let vc = contentVC {
                pip.setReplacementWindow(nil, rect: .zero)
                pip.dismiss(vc)
            }
            finishRestore(showMainWindow: false)
            return
        }
        guard !isClosing else { return }
        handleWillClose()
        if let pip = pipController, let vc = contentVC {
            pip.dismiss(vc)
        } else {
            finishRestore(showMainWindow: true)
        }
    }

    func updateAspectRatio(for model: PlayerModel) {
        guard isActive, let pip = pipController else { return }
        let (vw, vh) = model.windowModes.effectiveVideoDimensions(model)
        pip.setAspectRatio(NSSize(width: max(1, vw.rounded()), height: max(1, vh.rounded())))
    }

    func syncPlaybackState(from model: PlayerModel, force: Bool = false) {
        guard isActive, let pip = pipController else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let pausedChanged = (lastSyncedPaused != model.paused)
        let durationChanged = abs(lastSyncedDuration - model.duration) > 0.5
        guard force || pausedChanged || durationChanged || (now - lastSyncUptime >= 1.0) else { return }
        lastSyncedPaused = model.paused
        lastSyncedDuration = model.duration
        lastSyncUptime = now
        pip.updatePlaybackStatePlaying(
            !model.paused,
            rate: model.paused ? 0 : model.speed,
            elapsedTime: max(0, model.position),
            duration: max(0, model.duration)
        )
    }

    private func handleWillClose() {
        guard isActive, !isClosing else { return }
        isClosing = true
        if let model = owner, let main = model.window {
            model.enhancementPlanResumeAt = ProcessInfo.processInfo.systemUptime + 0.45
            pipController?.setReplacementWindow(main, rect: main.contentLayoutRect)
            NSApp.activate(ignoringOtherApps: true)
            main.deminiaturize(nil)
        }
    }

    private func handleDidClose() {
        finishRestore(showMainWindow: true)
    }

    private func finishRestore(showMainWindow: Bool) {
        guard isActive || isClosing || contentVC != nil else { return }
        let model = owner
        resetState()
        guard let model else { return }
        let done = stopCompletion
        stopCompletion = nil

        let restoreView: @MainActor () -> Void = {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let view = model.videoView, let host = model.mainVideoHost, view.superview !== host {
                view.removeFromSuperview()
                view.frame = host.bounds
                view.autoresizingMask = [.width, .height]
                host.addSubview(view)
                host.layoutSubtreeIfNeeded()
            }
            CATransaction.commit()
            if showMainWindow, let main = model.window {
                main.makeKeyAndOrderFront(nil)
                main.contentView?.layoutSubtreeIfNeeded()
            }
            model.videoView?.finishWindowTransition()
            model.miniPlayer = false
            model.windowModes.updateMainWindowLevel(model)
            model.enhancementPlanResumeAt = ProcessInfo.processInfo.systemUptime + 0.35
            model.windowTransition = false
            done?()
        }

        if let view = model.videoView, showMainWindow {
            model.windowTransition = true
            view.prepare(forWindowTransition: {
                restoreView()
            })
        } else {
            restoreView()
        }
    }

    private func resetState() {
        isActive = false
        isClosing = false
        pipController?.onPlay = nil
        pipController?.onPause = nil
        pipController?.onStop = nil
        pipController?.onSkipInterval = nil
        pipController?.onWillClose = nil
        pipController?.onDidClose = nil
        pipController = nil
        contentVC = nil
        owner = nil
        lastSyncedPaused = nil
        lastSyncedDuration = -1
        lastSyncUptime = 0
    }
}

/// A public AppKit panel hosting the existing renderer (Floating Mini Player) plus optional macOS System PiP.
@MainActor final class PlayerWindowModes: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let systemPiP = SystemPictureInPictureBridge()
    // AppKit's last-window termination check does not count floating panels or system PiP.
    // Keep this true through restore animation, even after miniPlayer becomes false.
    var hasMiniPlayerWindow: Bool { panel != nil || systemPiP.isActiveOrStarting }
    private weak var owner: PlayerModel?
    private var generation = 0
    private var fullScreenTransition = false
    private var fullScreenCompletion: (() -> Void)?
    private var inspectorBeforeFullScreen: Bool?
    private var snapTask: Task<Void, Never>?
    private var isProgrammaticMove = false

    private func savedMiniFrame(for model: PlayerModel, on screen: NSRect) -> NSRect {
        let defaults = UserDefaults.standard
        let defaultWidth = model.audioOnly ? 280.0 : 360.0
        let storedWidth = defaults.object(forKey: "miniPlayerWidth") as? Double
        let width = min(screen.width - 36, max(model.audioOnly ? 220 : 260, storedWidth ?? defaultWidth))
        let (w, h) = effectiveVideoDimensions(model)
        let height = min(screen.height - 36, max(model.audioOnly ? 240 : 150, (width * h / max(1, w)).rounded()))
        let margin = 18.0
        let x: Double
        let y: Double
        if let savedX = defaults.object(forKey: "miniPlayerOriginX") as? Double,
           let savedY = defaults.object(forKey: "miniPlayerOriginY") as? Double,
           savedX.isFinite, savedY.isFinite {
            x = min(max(screen.minX + margin, savedX), max(screen.minX + margin, screen.maxX - width - margin))
            y = min(max(screen.minY + margin, savedY), max(screen.minY + margin, screen.maxY - height - margin))
        } else {
            x = screen.maxX - width - margin
            y = screen.minY + margin
        }
        return NSRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    private func persistMiniGeometry(_ window: NSWindow) {
        let defaults = UserDefaults.standard
        defaults.set(Double(window.frame.origin.x), forKey: "miniPlayerOriginX")
        defaults.set(Double(window.frame.origin.y), forKey: "miniPlayerOriginY")
        defaults.set(Double(window.frame.size.width), forKey: "miniPlayerWidth")
    }

    func syncSystemPiPPlaybackState(_ model: PlayerModel) {
        systemPiP.syncPlaybackState(from: model)
    }

    func toggle(_ model: PlayerModel) {
        guard !model.windowTransition else { return }
        if systemPiP.isActiveOrStarting {
            systemPiP.stop(restoringMainWindow: true)
            return
        }
        if model.miniPlayer { restore(model); return }
        if model.window?.styleMask.contains(.fullScreen) == true {
            toggleFullScreen(model) { [weak self, weak model] in
                guard let self, let model, model.window?.styleMask.contains(.fullScreen) == false else { return }
                self.toggle(model)
            }
            return
        }
        if model.pipMode == "system", model.hasMotionVideo, !model.audioOnly, !model.systemHDRActive,
           IIVESystemPiPController.isSupported() {
            systemPiP.start(for: model) { [weak self, weak model] in
                guard let self, let model else { return }
                self.openFloatingMiniPlayer(model)
            }
            return
        }
        openFloatingMiniPlayer(model)
    }

    private func openFloatingMiniPlayer(_ model: PlayerModel) {
        guard let main = model.window, model.videoView != nil, model.mainVideoHost != nil else { return }
        owner = model
        let screen = main.screen?.visibleFrame ?? main.frame
        let targetFrame = savedMiniFrame(for: model, on: screen)
        let (w, h) = effectiveVideoDimensions(model)
        let startFrame = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? targetFrame
            : NSRect(x: targetFrame.origin.x, y: targetFrame.origin.y - 10, width: targetFrame.width, height: targetFrame.height)
        let floating = NSPanel(contentRect: startFrame, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        floating.title = "Mini Player"
        floating.titleVisibility = .hidden
        floating.titlebarAppearsTransparent = true
        floating.titlebarSeparatorStyle = .none
        floating.backgroundColor = .black
        floating.isFloatingPanel = true
        floating.hidesOnDeactivate = false
        floating.isReleasedWhenClosed = false
        floating.isMovableByWindowBackground = true
        floating.minSize = model.audioOnly ? NSSize(width: 220, height: 220) : NSSize(width: 240, height: 135)
        if !model.audioOnly && model.hasMotionVideo {
            floating.contentAspectRatio = NSSize(width: max(1, w.rounded()), height: max(1, h.rounded()))
        }
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            floating.standardWindowButton(button)?.isHidden = true
        }
        let host = NSView(frame: NSRect(origin: .zero, size: startFrame.size))
        floating.contentView = NSHostingView(rootView: MiniPlayerContent(model: model, host: host)
            .playerFileDialogs(model.fileDialogs, host: .mini))
        floating.delegate = self
        panel = floating
        updatePolicy(model)
        transition(model, completion: { [weak self] in
            self?.fade(model, showing: floating, hiding: main, targetFrame: targetFrame) { main.orderOut(nil); main.alphaValue = 1 }
        }) { [weak self] in
            guard let self, let view = model.videoView else { return }
            floating.contentView?.layoutSubtreeIfNeeded()
            self.move(view, to: host)
            model.queuePopover = false; model.quickSettings = false
            model.miniPlayer = true
            floating.alphaValue = 0
            floating.makeKeyAndOrderFront(nil)
        }
    }
    /// Drain any in-flight GL draw asynchronously before changing its AppKit drawable.
    private func transition(_ model: PlayerModel, completion: (() -> Void)? = nil, change: @escaping () -> Void) {
        guard !model.windowTransition else { return }
        generation += 1
        let ticket = generation
        model.windowTransition = true
        let changeWindow = { [weak self, weak model] in
            guard let self, let model, self.generation == ticket else { return }
            change()
            model.videoView?.finishWindowTransition()
            if model.colorProfile == "display" { model.applyColorProfile() }
            model.enhancementPlanResumeAt = ProcessInfo.processInfo.systemUptime + 0.35
            model.windowTransition = false
            completion?()
        }
        if let view = model.videoView { view.prepare(forWindowTransition: changeWindow) }
        else { changeWindow() }
    }
    private func move(_ view: VideoView, to host: NSView) {
        view.removeFromSuperview()
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        host.layoutSubtreeIfNeeded()
    }
    func updatePolicy(_ model: PlayerModel) {
        updateMainWindowLevel(model)
        guard let panel else { return }
        panel.level = model.miniAlwaysOnTop ? .floating : .normal
        panel.collectionBehavior = model.miniAllSpaces ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.fullScreenAuxiliary]
        model.applyMiniWindowAppearance()
    }
    func updateMainWindowLevel(_ model: PlayerModel) {
        guard let window = model.window else { return }
        let shouldFloat = model.mainWindowFloatOnTop && !model.fullScreen && !model.miniPlayer
        let desiredLevel: NSWindow.Level = shouldFloat ? .floating : .normal
        if window.level != desiredLevel {
            window.level = desiredLevel
        }
    }
    /// Smoothly adapts the mini player geometry to the current video's aspect ratio.
    func updateMediaAspect(_ model: PlayerModel) {
        if systemPiP.isActiveOrStarting {
            systemPiP.updateAspectRatio(for: model)
            return
        }
        guard let panel, model.miniPlayer, !model.windowTransition else { return }
        let screen = panel.screen?.visibleFrame ?? panel.frame
        let current = panel.frame
        let baseWidth = model.audioOnly ? 280.0 : max(240.0, min(current.width, screen.width * 0.85))
        let targetWidth = min(baseWidth, screen.width)
        let (w, h) = effectiveVideoDimensions(model)
        let targetHeight = min(screen.height, max(model.audioOnly ? 260.0 : 150.0, (targetWidth * h / max(1, w)).rounded()))
        panel.minSize = model.audioOnly ? NSSize(width: 220, height: 220) : NSSize(width: 240, height: 135)
        if !model.audioOnly && model.hasMotionVideo {
            panel.contentAspectRatio = NSSize(width: max(1, w.rounded()), height: max(1, h.rounded()))
        } else {
            panel.resizeIncrements = NSSize(width: 1, height: 1)
        }
        if abs(current.width - targetWidth) > 4 || abs(current.height - targetHeight) > 4 {
            let newOriginX = min(max(screen.minX, current.maxX - targetWidth), screen.maxX - targetWidth)
            let newOriginY = min(max(screen.minY, current.minY), screen.maxY - targetHeight)
            panel.setFrame(NSRect(x: newOriginX, y: newOriginY, width: targetWidth, height: targetHeight), display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
    }
    func effectiveVideoDimensions(_ model: PlayerModel) -> (Double, Double) {
        if model.audioOnly || !model.hasMotionVideo { return (1.0, 1.0) }
        var w = (model.source["dw"] as? NSNumber)?.doubleValue ?? (model.source["w"] as? NSNumber)?.doubleValue ?? 16.0
        var h = (model.source["dh"] as? NSNumber)?.doubleValue ?? (model.source["h"] as? NSNumber)?.doubleValue ?? 9.0
        if w <= 0 || h <= 0 || !w.isFinite || !h.isFinite { w = 16.0; h = 9.0 }
        let rot = ((model.rotation % 360) + 360) % 360
        if rot == 90 || rot == 270 { swap(&w, &h) }
        if !model.playbackGeometry.crop.isEmpty, let ratio = VideoRatio.number(model.playbackGeometry.crop), ratio.isFinite, ratio > 0 {
            return (ratio * 1000.0, 1000.0)
        }
        if model.playbackGeometry.aspect != "no", let ratio = VideoRatio.number(model.playbackGeometry.aspect), ratio.isFinite, ratio > 0 {
            return (ratio * 1000.0, 1000.0)
        }
        return (w, h)
    }
    func applyAppearance(_ appearance: NSAppearance?) {
        panel?.appearance = appearance
    }
    /// Smooth ease-in-out crossfade (with optional gentle position settle, never resizing the drawable per frame).
    private func fade(_ model: PlayerModel, showing: NSWindow, hiding: NSWindow, targetFrame: NSRect? = nil, completion: @escaping () -> Void) {
        let ticket = generation
        model.windowTransition = true
        let finish: @MainActor () -> Void = { [weak self, weak model] in
            guard let self, let model, self.generation == ticket else { return }
            showing.alphaValue = 1
            self.isProgrammaticMove = false
            completion()
            model.enhancementPlanResumeAt = ProcessInfo.processInfo.systemUptime + 0.25
            model.windowTransition = false
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            if let targetFrame { showing.setFrame(targetFrame, display: true) }
            hiding.alphaValue = 0; finish(); return
        }
        isProgrammaticMove = targetFrame != nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            showing.animator().alphaValue = 1
            hiding.animator().alphaValue = 0
            if let targetFrame { showing.animator().setFrame(targetFrame, display: true) }
        } completionHandler: { Task { @MainActor in finish() } }
    }
    func restore(_ model: PlayerModel, completion: (() -> Void)? = nil) {
        if systemPiP.isActiveOrStarting {
            systemPiP.stop(restoringMainWindow: true, completion: completion)
            return
        }
        guard let floating = panel, let main = model.window, !model.windowTransition else { return }
        snapTask?.cancel(); snapTask = nil
        persistMiniGeometry(floating)
        transition(model, completion: { [weak self] in
            self?.fade(model, showing: main, hiding: floating) { [weak self] in
                self?.dismissPanel()
                // A follow-on fullscreen action must see the finished transition state.
                DispatchQueue.main.async { completion?() }
            }
        }) { [weak self] in
            guard let self else { return }
            main.alphaValue = 0
            main.makeKeyAndOrderFront(nil)
            main.contentView?.layoutSubtreeIfNeeded()
            if let view = model.videoView, let host = model.mainVideoHost { self.move(view, to: host) }
            model.miniPlayer = false
            self.updateMainWindowLevel(model)
        }
    }
    func toggleFullScreen(_ model: PlayerModel, completion: (() -> Void)? = nil) {
        guard !model.windowTransition, let window = model.window else { return }
        if model.miniPlayer {
            restore(model) { [weak self, weak model] in
                guard let self, let model else { return }; self.toggleFullScreen(model, completion: completion)
            }
            return
        }
        beginFullScreen(model)
        fullScreenCompletion = completion
        let ticket = generation
        let toggle = { [weak self, weak model, weak window] in
            guard let self, let model, let window, self.generation == ticket, self.fullScreenTransition else { return }
            model.queuePopover = false; model.quickSettings = false
            window.toggleFullScreen(nil)
        }
        if let view = model.videoView { view.prepare(forWindowTransition: toggle) } else { toggle() }
    }
    /// Also covers the system green titlebar button without replacing SwiftUI's window delegate.
    func beginFullScreen(_ model: PlayerModel) {
        guard !fullScreenTransition else { return }
        generation += 1
        let ticket = generation
        fullScreenTransition = true
        // Keep the pre-fullscreen sidebar preference through success, cancellation
        // and the timeout fallback, without depending on SwiftUI view-local state.
        if model.window?.styleMask.contains(.fullScreen) == false, inspectorBeforeFullScreen == nil {
            inspectorBeforeFullScreen = model.inspector
        }
        model.queuePopover = false; model.quickSettings = false
        model.windowTransition = true
        model.videoView?.prepare(forWindowTransition: {})
        // Recover if AppKit rejects/cancels a fullscreen request and sends no did notification.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak model] in
            guard let self, let model, self.generation == ticket, self.fullScreenTransition else { return }
            self.finishFullScreen(model)
        }
    }
    func finishFullScreen(_ model: PlayerModel) {
        guard fullScreenTransition else { return }
        fullScreenTransition = false
        let isFS = model.window?.styleMask.contains(.fullScreen) == true
        model.fullScreen = isFS
        updateMainWindowLevel(model)
        if !isFS { restoreInspector(model) }
        model.videoView?.finishWindowTransition()
        model.enhancementPlanResumeAt = ProcessInfo.processInfo.systemUptime + 0.5
        model.windowTransition = false
        let completion = fullScreenCompletion; fullScreenCompletion = nil
        completion?()
    }
    private func restoreInspector(_ model: PlayerModel) {
        guard let previous = inspectorBeforeFullScreen else { return }
        inspectorBeforeFullScreen = nil
        if model.inspector != previous { model.inspector = previous }
    }
    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel, let owner else { return }
        PlayerWindowRegistry.shared.setActive(owner)
    }
    func windowDidMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel, !isProgrammaticMove else { return }
        persistMiniGeometry(window)
        snapTask?.cancel()
        snapTask = Task { @MainActor [weak self, weak window] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, let window, window === self.panel, !self.isProgrammaticMove else { return }
            self.snapPanelToScreenEdgesIfClose(window)
        }
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        persistMiniGeometry(window)
    }
    private func snapPanelToScreenEdgesIfClose(_ window: NSWindow) {
        guard let screen = window.screen?.visibleFrame else { return }
        let margin: CGFloat = 18
        let threshold: CGFloat = 26
        var frame = window.frame
        var snapped = false
        if abs(frame.minX - (screen.minX + margin)) <= threshold {
            frame.origin.x = screen.minX + margin; snapped = true
        } else if abs(frame.maxX - (screen.maxX - margin)) <= threshold {
            frame.origin.x = screen.maxX - margin - frame.width; snapped = true
        }
        if abs(frame.minY - (screen.minY + margin)) <= threshold {
            frame.origin.y = screen.minY + margin; snapped = true
        } else if abs(frame.maxY - (screen.maxY - margin)) <= threshold {
            frame.origin.y = screen.maxY - margin - frame.height; snapped = true
        }
        guard snapped, abs(frame.origin.x - window.frame.origin.x) > 0.5 || abs(frame.origin.y - window.frame.origin.y) > 0.5 else { return }
        isProgrammaticMove = true
        persistMiniGeometry(window)
        PlayerHaptics.alignment()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            window.setFrame(frame, display: true)
            isProgrammaticMove = false
            persistMiniGeometry(window)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                window.animator().setFrame(frame, display: true)
            } completionHandler: { [weak self, weak window] in
                Task { @MainActor in
                    self?.isProgrammaticMove = false
                    if let window { self?.persistMiniGeometry(window) }
                }
            }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === panel, let owner else { return true }
        restore(owner)
        return false
    }
    private func dismissPanel() {
        snapTask?.cancel(); snapTask = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        owner = nil
    }
    /// Resume render callbacks before draining mpv commands during shutdown.
    func prepareForShutdown(_ model: PlayerModel) {
        generation += 1
        systemPiP.stop(restoringMainWindow: false)
        fullScreenTransition = false; fullScreenCompletion = nil
        restoreInspector(model)
        model.window?.alphaValue = 1
        if model.windowTransition { model.videoView?.finishWindowTransition() }
        model.windowTransition = false
    }
    /// Called after the renderer stops, so teardown never reparents a drawing context.
    func resetAfterClose(_ model: PlayerModel) {
        generation += 1
        systemPiP.stop(restoringMainWindow: false)
        if let view = model.videoView, let host = model.mainVideoHost, view.superview !== host { move(view, to: host) }
        dismissPanel()
        model.miniPlayer = false; model.windowTransition = false
    }
}

private struct MiniVideoSurface: NSViewRepresentable {
    let host: NSView
    func makeNSView(context: Context) -> NSView { host }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
private struct MiniPlayerContent: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let host: NSView
    @State private var scrubbing = false
    @State private var controlsVisible = true
    @State private var hoveringWindow = false
    @State private var hideTask: Task<Void, Never>? = nil
    var body: some View {
        ZStack {
            Color.black
            MiniVideoSurface(host: host)
            if model.systemHDRActive && model.miniPlayer, let player = model.systemHDRPlayback.player {
                SystemHDRSurface(player: player)
                SystemHDRSubtitleOverlay(model: model, hdr: model.systemHDRPlayback, compact: true)
            }
            if model.audioOnly && (model.loaded || model.mediaSwitch.active) {
                AudioArtworkView(artwork: model.audioArtwork, title: model.title,
                                 artist: model.audioArtist, album: model.audioAlbum, compact: true)
            }
            Group {
                if model.mediaSwitch.active {
                    MediaLoadingOverlay(message: "Loading…", compact: true).transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: model.mediaSwitch.active)
            if !model.systemHDRActive && model.liveCaptionPlacement != "off" {
                LiveCaptionOverlay(model: model, captions: model.liveCaptions, compact: true)
            }
            // Subtle edge scrim while controls are visible so top/bottom buttons stay legible over bright scenes.
            if controlsVisible {
                LinearGradient(
                    colors: [.black.opacity(0.36), .clear, .clear, .black.opacity(0.42)],
                    startPoint: .top, endPoint: .bottom
                )
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            MiniTransport(model: model, scrubbing: $scrubbing)
                .opacity(controlsVisible ? 1 : 0)
                .scaleEffect(reduceMotion || controlsVisible ? 1 : 0.985)
                .allowsHitTesting(controlsVisible)
                .accessibilityHidden(!controlsVisible)
            VStack {
                OSDToastView(osd: model.osd)
                    .padding(.top, 8)
                Spacer(minLength: 0)
            }
        }
        .overlay {
            if model.frameActions.textSession.capture != nil {
                LiveTextWindow(session: model.frameActions.textSession)
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(model.effectiveChromeColorScheme)
        .onAppear {
            model.onMiniCanvasSingleClick = { toggleControls() }
            scheduleAutoHide(after: 1.6)
        }
        .onDisappear {
            hideTask?.cancel(); hideTask = nil
        }
        .onHover { inside in
            hoveringWindow = inside
            if inside {
                reveal()
            } else {
                scheduleAutoHide(after: 0.45)
            }
        }
        .onChange(of: model.paused) { _, paused in
            if paused { reveal() } else if !hoveringWindow { scheduleAutoHide(after: 0.8) }
        }
        .onChange(of: scrubbing) { _, active in
            if active { reveal() } else if !hoveringWindow { scheduleAutoHide(after: 0.6) }
        }
        .onChange(of: model.enhancementWarming) { reveal() }
        .onChange(of: model.path) { reveal() }
        .onChange(of: model.transportTitle) { if !model.transportTitle.isEmpty { reveal() } }
        .onChange(of: model.autoHideControls) { reveal() }
        .onExitCommand { model.windowModes.restore(model) }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty else { return false }; model.openFiles(urls); return true
        }
    }
    private func reveal() {
        hideTask?.cancel(); hideTask = nil
        NSCursor.setHiddenUntilMouseMoves(false)
        if !controlsVisible {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { controlsVisible = true }
        }
    }
    private func scheduleAutoHide(after delay: Double) {
        hideTask?.cancel(); hideTask = nil
        guard model.autoHideControls, model.loaded, !model.paused, !scrubbing else { return }
        hideTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(Int((delay * 1000).rounded()))) } catch { return }
            guard !Task.isCancelled, !hoveringWindow, model.autoHideControls, model.loaded, !model.paused, !scrubbing, !model.isMenuTracking, !model.enhancementWarming, model.timeline.pendingSeek == nil else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { controlsVisible = false }
        }
    }
    private func toggleControls() {
        hideTask?.cancel(); hideTask = nil
        let nextVisible = !controlsVisible
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            controlsVisible = nextVisible
        }
        if nextVisible && !hoveringWindow {
            scheduleAutoHide(after: 2.0)
        }
    }
}

extension PlayerModel {
    func toggleMiniPlayer() { windowModes.toggle(self) }
    func showFileBrowser() {
        if miniPlayer {
            windowModes.restore(self) { [weak self] in self?.showFileBrowser() }
            return
        }
        sidebarTab = "queue"
        quickSettings = false
        queuePopover = false
        inspector = true
    }
    func showSidebar(_ tab: String) {
        if miniPlayer {
            windowModes.restore(self) { [weak self] in self?.showSidebar(tab) }
            return
        }
        if tab == "queue" {
            quickSettings = false; queuePopover.toggle()
            return
        }
        sidebarTab = tab
        quickSettings = false
        queuePopover = false
        inspector = true
    }
}

struct MiniGlassButton: View {
    let symbol: String
    let title: LocalizedStringKey
    var diameter: CGFloat = 30
    var symbolSize: CGFloat = 13
    var highlighted: Bool = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            PlayerSymbol(name: symbol).font(.system(size: symbolSize, weight: .semibold))
                .foregroundStyle(highlighted ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .frame(width: diameter, height: diameter).contentShape(Circle())
        }.buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Circle())
            .accessibilityLabel(title).help(title)
    }
}
struct MiniTransport: View {
    @ObservedObject var model: PlayerModel
    @Binding var scrubbing: Bool
    @State private var panelWidth: CGFloat = 340
    var body: some View {
        let showQueueStepButtons = panelWidth >= 310 && (model.canPrevious || model.canNext)
        ZStack {
            VStack {
                HStack {
                    MiniGlassButton(symbol: "pip.exit", title: "Return to Main Window (Esc)", diameter: 28, symbolSize: 12) {
                        model.windowModes.restore(model)
                    }
                    .disabled(model.windowTransition)
                    Spacer()
                    MiniGlassButton(
                        symbol: model.miniAlwaysOnTop ? "pin.fill" : "pin",
                        title: model.miniAlwaysOnTop ? "Disable Always on Top" : "Keep Mini Player on Top",
                        diameter: 28, symbolSize: 12, highlighted: model.miniAlwaysOnTop
                    ) {
                        model.miniAlwaysOnTop.toggle()
                        model.osd.show(model.miniAlwaysOnTop ? "Always on Top On" : "Always on Top Off",
                                       symbol: model.miniAlwaysOnTop ? "pin.fill" : "pin.slash")
                    }
                }
                Spacer()
                VStack(spacing: 4) {
                    if !model.transportTitle.isEmpty {
                        TransportMediaTitle(title: model.transportTitle, artwork: model.transportArtwork, compact: true)
                            .onHover { model.transportTitleHovered = $0 }
                            .onDisappear { model.transportTitleHovered = false }
                    }
                    HStack(spacing: 8) {
                        PlaybackTimeline(model: model, timeline: model.timeline, scrubbing: $scrubbing, compact: true)
                        MiniGlassButton(symbol: model.muted ? "speaker.slash.fill" : "speaker.wave.2",
                                        title: model.muted ? "Unmute" : "Mute", diameter: 26, symbolSize: 11) { model.toggleMute() }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .modifier(PlaybackGlass(cornerRadius: 16))
            }
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: showQueueStepButtons ? 8 : 12) {
                    if showQueueStepButtons {
                        MiniGlassButton(symbol: "backward.end.fill", title: "Restart or Previous Item (⌥⌘←)",
                                        diameter: 28, symbolSize: 11) { model.previousOrRestart() }
                            .disabled(!model.hasActiveMediaSession && !model.canPrevious)
                    }
                    MiniGlassButton(symbol: "gobackward", title: "Back \(Int(model.seekSeconds)) seconds",
                                    diameter: 34, symbolSize: 13) { model.skip(-1) }
                        .disabled(!model.hasActiveMediaSession)
                    MiniGlassButton(symbol: model.paused ? "play.fill" : "pause.fill", title: model.paused ? "Play" : "Pause",
                                    diameter: 46, symbolSize: 19) { model.togglePause() }
                    MiniGlassButton(symbol: "goforward", title: "Forward \(Int(model.seekSeconds)) seconds",
                                    diameter: 34, symbolSize: 13) { model.skip(1) }
                        .disabled(!model.hasActiveMediaSession)
                    if showQueueStepButtons {
                        MiniGlassButton(symbol: "forward.end.fill", title: "Next Item (⌥⌘→)",
                                        diameter: 28, symbolSize: 11) { model.nextFile() }
                            .disabled(!model.canNext)
                    }
                }
            }
        }
        .padding(10)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(panelWidth - width) > 2 { panelWidth = width }
        }
    }
}

struct SidebarTabs: View {
    @ObservedObject var model: PlayerModel
    private let tabs: [(id: String, title: String, symbol: String)] = [
        ("queue", String(localized: "Files"), "folder"),
        ("enhance", String(localized: "Enhancement"), "slider.horizontal.3"),
        ("info", String(localized: "Information"), "info.circle")
    ]
    var body: some View {
        Picker("Sidebar Section", selection: $model.sidebarTab) {
            ForEach(tabs, id: \.id) { tab in
                Label(tab.title, systemImage: tab.symbol).tag(tab.id)
            }
        }
            .labelsHidden()
            .compatibleTabsPickerStyle()
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
    }
}

struct PlayerSidebar: View {
    @ObservedObject var model: PlayerModel
    var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 0) {
            SidebarTabs(model: model)
            Divider()
            // Keep all 3 tab views alive in a persistent ZStack so switching tabs never
            // tears down or recreates AppKit NSScrollView/NSTableView instances (eliminating white/black flashes).
            ZStack {
                LocalMediaBrowser(model: model, active: active && model.sidebarTab == "queue")
                    .opacity(model.sidebarTab == "queue" ? 1 : 0)
                    .allowsHitTesting(model.sidebarTab == "queue")
                    .accessibilityHidden(model.sidebarTab != "queue")

                EnhancementInspector(model: model, active: active && model.sidebarTab == "enhance")
                    .opacity(model.sidebarTab == "enhance" ? 1 : 0)
                    .allowsHitTesting(model.sidebarTab == "enhance")
                    .accessibilityHidden(model.sidebarTab != "enhance")

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VideoInformationMetadataSections(model: model, active: active && model.sidebarTab == "info")
                        ChapterAnalysisInfoCard(model: model)
                        ContentTagRecommendationCard(model: model)
                        InformationSectionCard("Video Information") {
                            VStack(alignment: .leading, spacing: 8) {
                                VideoInformationRows(model: model, active: active && model.sidebarTab == "info")
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(12)
                }
                .opacity(model.sidebarTab == "info" ? 1 : 0)
                .allowsHitTesting(model.sidebarTab == "info")
                .accessibilityHidden(model.sidebarTab != "info")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: model.sidebarTab)
        }
        .modifier(PlaybackGlass(cornerRadius: 20, scrimStrength: 0.45))
        // Clip once at the panel boundary, never at individual file rows.
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.38), radius: 18, x: -4, y: 6)
        .preferredColorScheme(model.effectiveChromeColorScheme)
    }
}

/// Interactive status indicator, manual toggle, and clickable chapter list in the Information sidebar tab.
private struct ChapterAnalysisInfoCard: View {
    @ObservedObject var model: PlayerModel
    @State private var confirmWriteChapters = false
    @State private var showBatchSheet = false
    @State private var editingChapterID: Int? = nil

    private var statusColor: Color {
        if model.chapterAnalysisBusy || model.chapterWriteBusy { return .accentColor }
        if !model.effectiveChapters.isEmpty { return .green }
        return .secondary
    }

    var body: some View {
        InformationSectionCard("Chapters & Themes") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    if model.chapterAnalysisBusy || model.chapterWriteBusy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: !model.effectiveChapters.isEmpty ? "checkmark.circle.fill" : "circle.dashed")
                            .font(.caption)
                            .foregroundStyle(statusColor)
                    }
                    Text(model.chapterAnalysisStateLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button {
                        showBatchSheet = true
                    } label: {
                        if model.folderBatchBusy {
                            HStack(spacing: 4) {
                                if model.folderBatchPaused {
                                    Image(systemName: "pause.circle.fill")
                                        .font(.caption2)
                                } else {
                                    ProgressView().controlSize(.mini)
                                }
                                Text("\(model.folderBatchCompletedCount)/\(max(1, model.folderBatchTotalCount))")
                                    .font(.caption2.monospacedDigit())
                            }
                        } else {
                            Label("Batch…", systemImage: "square.stack.3d.up")
                                .font(.caption2)
                        }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(model.folderBatchBusy ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .help("Batch analyze selected videos or folder")
                }

                if model.chapterAnalysisBusy {
                    ProgressView(value: model.chapterAnalysisProgress, total: 1.0)
                        .progressViewStyle(.linear)
                    if !model.chapterAnalysisStatus.isEmpty {
                        Text(model.chapterAnalysisStatus)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if !model.chapterAnalysisStatus.isEmpty {
                    Text(model.chapterAnalysisStatus)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if model.chapters.isEmpty {
                    Toggle("Show Detected Chapters", isOn: $model.showDetectedChapters)
                        .font(.caption)
                        .controlSize(.small)
                }

                let displayed = model.effectiveChapters
                HStack(spacing: 6) {
                    if model.chapterAnalysisBusy {
                        Button("Cancel", role: .cancel) { model.cancelChapterAnalysis() }
                            .controlSize(.small)
                    } else {
                        Button(displayed.isEmpty ? "Detect & Summarize" : "Summarize Themes",
                               systemImage: "sparkles") {
                            model.analyzeChapters(force: true, preserveCurrentBoundaries: !displayed.isEmpty)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!model.loaded || !model.hasMotionVideo || !model.path.hasPrefix("/") || model.chapterWriteBusy)

                        Button("Split Here", systemImage: "scissors") {
                            model.splitChapterAtCurrentPosition()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!model.loaded || !model.hasMotionVideo || model.chapterWriteBusy)
                        .help("Split chapter at current playback position (⇧⌘B)")

                        if !displayed.isEmpty {
                            Button {
                                confirmWriteChapters = true
                            } label: {
                                Image(systemName: "square.and.arrow.down")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!model.canWriteChaptersToVideo)
                            .help(ChapterFileWriter.supports(path: model.path)
                                  ? String(localized: "Write chapters into video file (lossless)")
                                  : String(localized: "Supported containers: MP4, M4V, MOV, MKV, WebM, M4A"))

                            if model.chapters.isEmpty {
                                Button {
                                    model.analyzeChapters(force: true, preserveCurrentBoundaries: false)
                                } label: {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!model.loaded || !model.hasMotionVideo || !model.path.hasPrefix("/") || model.chapterWriteBusy)
                                .help("Re-detect chapter boundaries automatically")
                            }
                        }
                    }
                }
                .confirmationDialog("Write Chapters to Video File?", isPresented: $confirmWriteChapters, titleVisibility: .visible) {
                    Button("Write Chapters") {
                        model.writeChaptersToVideoFile()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This will embed \(model.effectiveChapters.count) chapters directly into the video file using lossless stream copy (no re-encoding). Other media players will also recognize these chapters.")
                }

                if !displayed.isEmpty {
                    Divider()
                    let chapterRows = VStack(alignment: .leading, spacing: 6) {
                        ForEach(displayed) { chapter in
                            HStack(alignment: .top, spacing: 4) {
                                Button {
                                    model.seek(chapter.time)
                                } label: {
                                    HStack(alignment: .top, spacing: 6) {
                                        Text(FrameActions.timestamp(chapter.time))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .frame(width: 52, alignment: .leading)
                                            .padding(.top, 1)
                                        let parts = model.chapterDisplayParts(for: chapter)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(parts.title)
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .fixedSize(horizontal: false, vertical: true)
                                            if let summary = parts.summary, !summary.isEmpty {
                                                Text(summary)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    editingChapterID = chapter.id
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .padding(4)
                                }
                                .buttonStyle(.plain)
                                .help("Edit chapter")
                                .popover(isPresented: Binding(
                                    get: { editingChapterID == chapter.id },
                                    set: { if !$0 { editingChapterID = nil } }
                                ), arrowEdge: .leading) {
                                    ChapterInlineEditorPopover(
                                        model: model,
                                        chapter: chapter,
                                        canDelete: displayed.count > 1,
                                        onClose: { editingChapterID = nil }
                                    )
                                }
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 4)
                        }
                    }
                    ViewThatFits(in: .vertical) {
                        chapterRows
                        ScrollView {
                            chapterRows
                        }
                        .frame(height: 260)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $showBatchSheet) {
            BatchFolderAnalysisSheet(model: model)
        }
    }
}

/// Modal sheet for batch-analyzing manually selected videos or all videos in the current folder,
/// with per-file queue status, pause/resume, worker priority, and retry-failed controls.
private struct BatchFolderAnalysisSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PlayerModel
    @State private var scope: BatchFolderAnalysisScope = .both
    @State private var skipCached = true
    @State private var writeChaptersToVideo = false
    @State private var saveTagsToNFO = false
    @State private var candidateFiles: [URL] = []
    @State private var selectedPaths: Set<String> = []
    @State private var hasLoadedInitialFolder = false

    private var selectedURLs: [URL] {
        candidateFiles.filter { selectedPaths.contains($0.standardizedFileURL.path) }
    }

    private var hasMultipleFolders: Bool {
        let folders = Set(candidateFiles.map { $0.deletingLastPathComponent().standardizedFileURL.path })
        return folders.count > 1
    }

    private var subtitleText: String {
        if model.folderBatchBusy {
            let base = String(localized: "Processing \(model.folderBatchCompletedCount)/\(max(1, model.folderBatchTotalCount)) videos")
            return model.folderBatchETA.isEmpty ? base : "\(base) · ETA \(model.folderBatchETA)"
        }
        if candidateFiles.isEmpty {
            return String(localized: "Choose video files or load the current folder")
        }
        return String(localized: "Selected \(selectedURLs.count) of \(candidateFiles.count) videos")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.title3)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Batch Media Analysis")
                        .font(.headline)
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            Divider()

            if !model.folderBatchBusy {
                HStack(spacing: 6) {
                    Button("Add Files…", systemImage: "plus") {
                        pickFilesOrFolders()
                    }
                    .controlSize(.small)
                    if model.path.hasPrefix("/") {
                        Button("Current Folder", systemImage: "folder") {
                            loadCurrentFolder(replace: false)
                        }
                        .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                    if !candidateFiles.isEmpty {
                        let allSelected = selectedURLs.count == candidateFiles.count
                        Button(allSelected ? "Deselect All" : "Select All") {
                            if allSelected {
                                selectedPaths.removeAll()
                            } else {
                                selectedPaths = Set(candidateFiles.map { $0.standardizedFileURL.path })
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        Button("Clear") {
                            candidateFiles.removeAll()
                            selectedPaths.removeAll()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            Group {
                if model.folderBatchBusy || (!model.folderBatchItems.isEmpty && candidateFiles.isEmpty) {
                    liveQueueList
                } else {
                    selectableFileList
                }
            }
            .frame(height: 170)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Picker("Analysis Scope", selection: $scope) {
                Text("Chapters & Tags").tag(BatchFolderAnalysisScope.both)
                Text("Chapters Only").tag(BatchFolderAnalysisScope.chapters)
                Text("Tags Only").tag(BatchFolderAnalysisScope.tags)
            }
            .pickerStyle(.segmented)
            .disabled(model.folderBatchBusy)

            VStack(alignment: .leading, spacing: 7) {
                Toggle("Skip already analyzed videos", isOn: $skipCached)
                    .disabled(model.folderBatchBusy)
                if scope.includesChapters {
                    Toggle("Write chapters into video files (lossless)", isOn: $writeChaptersToVideo)
                        .disabled(model.folderBatchBusy)
                }
                if scope.includesTags {
                    Toggle("Save recommended tags to local NFO", isOn: $saveTagsToNFO)
                        .disabled(model.folderBatchBusy)
                }
                Divider().padding(.vertical, 2)
                HStack(spacing: 10) {
                    Text("Worker Priority")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Worker Priority", selection: $model.folderBatchPriority) {
                        Text("Balanced").tag(BatchAnalysisPriority.balanced)
                        Text("Low Impact").tag(BatchAnalysisPriority.background)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(maxWidth: 190)
                    .disabled(model.folderBatchBusy)
                    Spacer(minLength: 0)
                }
                Toggle("Pause batch while video is playing", isOn: $model.folderBatchPauseWhilePlaying)
            }
            .font(.callout)

            if model.folderBatchBusy || !model.folderBatchStatus.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if model.folderBatchBusy {
                        ProgressView(value: model.folderBatchProgress, total: 1.0)
                            .progressViewStyle(.linear)
                    }
                    Text(model.folderBatchStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    if model.folderBatchTotalCount > 0 {
                        HStack(spacing: 6) {
                            Text("Processed \(model.folderBatchCompletedCount)/\(model.folderBatchTotalCount) · Skipped \(model.folderBatchSkippedCount) · Failed \(model.folderBatchFailedCount)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            if !model.folderBatchETA.isEmpty {
                                Spacer(minLength: 0)
                                Text("ETA \(model.folderBatchETA)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(spacing: 8) {
                if model.folderBatchBusy {
                    Button("Cancel", role: .destructive) {
                        model.cancelFolderBatchAnalysis()
                    }
                    Button(model.folderBatchPaused ? "Resume" : "Pause", systemImage: model.folderBatchPaused ? "play.fill" : "pause.fill") {
                        model.toggleFolderBatchPause()
                    }
                    Spacer()
                    Button("Run in Background") {
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Close") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                    if model.hasFailedBatchItems {
                        let failCount = model.folderBatchItems.filter { $0.state.isFailed }.count
                        Button("Retry Failed (\(failCount))", systemImage: "arrow.clockwise") {
                            model.retryFailedBatchItems()
                        }
                    }
                    Button("Start Batch Analysis", systemImage: "sparkles") {
                        model.startFolderBatchAnalysis(
                            files: selectedURLs,
                            scope: scope,
                            skipCached: skipCached,
                            writeChaptersToVideo: writeChaptersToVideo,
                            saveTagsToNFO: saveTagsToNFO
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedURLs.isEmpty)
                }
            }
        }
        .padding(18)
        .frame(width: 500)
        .onAppear {
            if !hasLoadedInitialFolder {
                hasLoadedInitialFolder = true
                if !model.folderBatchItems.isEmpty {
                    candidateFiles = model.folderBatchItems.map(\.url)
                    selectedPaths = Set(candidateFiles.map { $0.standardizedFileURL.path })
                } else if model.path.hasPrefix("/") {
                    loadCurrentFolder(replace: true)
                }
            }
        }
    }

    @ViewBuilder
    private var selectableFileList: some View {
        if candidateFiles.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "film.stack")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text("No videos selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Click \"Add Files…\" to pick specific videos or folders.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let statusByPath = Dictionary(uniqueKeysWithValues: model.folderBatchItems.map { ($0.id, $0.state) })
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(candidateFiles, id: \.self) { url in
                        let key = url.standardizedFileURL.path
                        let isSelected = selectedPaths.contains(key)
                        HStack(spacing: 8) {
                            Toggle(isOn: Binding(
                                get: { isSelected },
                                set: { checked in
                                    if checked { selectedPaths.insert(key) }
                                    else { selectedPaths.remove(key) }
                                }
                            )) {
                                EmptyView()
                            }
                            .toggleStyle(.checkbox)
                            .labelsHidden()

                            VStack(alignment: .leading, spacing: 1) {
                                Text(url.lastPathComponent)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if hasMultipleFolders {
                                    Text(url.deletingLastPathComponent().lastPathComponent)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)
                            if let state = statusByPath[key] {
                                batchStateBadge(state)
                            }
                            Button {
                                candidateFiles.removeAll { $0.standardizedFileURL.path == key }
                                selectedPaths.remove(key)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    private var liveQueueList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(model.folderBatchItems) { item in
                    HStack(spacing: 8) {
                        batchStateIcon(item.state)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.fileName)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if case .running(let step) = item.state, !step.isEmpty {
                                Text(step)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else if case .failed(let reason) = item.state, !reason.isEmpty {
                                Text(reason)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                }
            }
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private func batchStateIcon(_ state: BatchAnalysisItemState) -> some View {
        switch state {
        case .pending:
            Image(systemName: "circle")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        case .running:
            if model.folderBatchPaused {
                Image(systemName: "pause.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.green)
        case .skipped:
            Image(systemName: "forward.circle.fill")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .failed(let reason):
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.red)
                .help(reason)
        }
    }

    @ViewBuilder
    private func batchStateBadge(_ state: BatchAnalysisItemState) -> some View {
        switch state {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.green)
        case .skipped:
            Image(systemName: "forward.circle")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .failed(let reason):
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.red)
                .help(reason)
        case .pending, .running:
            EmptyView()
        }
    }

    private func loadCurrentFolder(replace: Bool) {
        let current = model.path
        guard current.hasPrefix("/") else { return }
        Task.detached(priority: .utility) {
            let found = PlayerModel.videoFilesInSameFolder(as: current)
            await MainActor.run {
                mergeCandidateFiles(found, replace: replace)
            }
        }
    }

    private func pickFilesOrFolders() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Videos or Folders")
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.movie, .video, .folder]
        if model.path.hasPrefix("/") {
            panel.directoryURL = URL(fileURLWithPath: model.path).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let picked = panel.urls
        Task.detached(priority: .utility) {
            let expanded = PlayerModel.videoFiles(from: picked)
            await MainActor.run {
                mergeCandidateFiles(expanded, replace: false)
            }
        }
    }

    private func mergeCandidateFiles(_ incoming: [URL], replace: Bool) {
        var byPath: [String: URL] = [:]
        if !replace {
            for u in candidateFiles { byPath[u.standardizedFileURL.path] = u }
        }
        var newlyAdded: [String] = []
        for u in incoming {
            let key = u.standardizedFileURL.path
            if byPath[key] == nil {
                byPath[key] = u
                newlyAdded.append(key)
            }
        }
        candidateFiles = byPath.values.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        if replace {
            selectedPaths = Set(candidateFiles.map { $0.standardizedFileURL.path })
        } else {
            for key in newlyAdded { selectedPaths.insert(key) }
        }
    }
}

/// Manually-triggered, cached video content recognition & NFO tag recommender card in the Information sidebar tab.
private struct ChapterInlineEditorPopover: View {
    @ObservedObject var model: PlayerModel
    let chapter: MediaChapter
    let canDelete: Bool
    let onClose: () -> Void

    @State private var titleText = ""
    @State private var summaryText = ""
    @State private var timeText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Edit Chapter")
                .font(.caption.weight(.semibold))
            TextField("Title", text: $titleText)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
            TextField("Summary", text: $summaryText)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
            if chapter.id > 0 {
                HStack(spacing: 6) {
                    Text("Start")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("MM:SS", text: $timeText)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospacedDigit())
                        .frame(width: 82)
                    Button("Now") {
                        timeText = FrameActions.timestamp(model.position)
                    }
                    .controlSize(.mini)
                }
            }
            HStack(spacing: 8) {
                if canDelete && chapter.id > 0 {
                    Button(role: .destructive) {
                        model.deleteChapter(id: chapter.id)
                        onClose()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                }
                Spacer()
                Button("Cancel") { onClose() }
                    .controlSize(.small)
                Button("Save") {
                    let parsedTime = Self.parseTimestamp(timeText) ?? chapter.time
                    model.updateChapter(id: chapter.id, title: titleText, summary: summaryText, time: parsedTime)
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 260)
        .onAppear {
            let parts = model.chapterDisplayParts(for: chapter)
            titleText = parts.title
            summaryText = parts.summary ?? ""
            timeText = FrameActions.timestamp(chapter.time)
        }
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").compactMap { Double($0) }
        switch parts.count {
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        case 2: return parts[0] * 60 + parts[1]
        case 1: return parts[0]
        default: return nil
        }
    }
}

private struct ContentTagRecommendationCard: View {
    @ObservedObject var model: PlayerModel
    @State private var isEditing = false
    @State private var newTagText = ""
    @State private var overviewDraft = ""

    var body: some View {
        InformationSectionCard("Recommended Tags") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    if model.tagRecommendationBusy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: !model.recommendedTags.isEmpty ? "tag.fill" : "tag")
                            .font(.caption)
                            .foregroundStyle(!model.recommendedTags.isEmpty ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    }
                    Text(model.tagRecommendationStateLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if !model.tagRecommendationBusy && (!model.recommendedTags.isEmpty || !model.recommendedTagOverview.isEmpty || model.path.hasPrefix("/")) {
                        Button(isEditing ? "Done" : "Edit") {
                            if isEditing {
                                if overviewDraft != model.recommendedTagOverview {
                                    model.updateRecommendedTagOverview(overviewDraft)
                                }
                                isEditing = false
                            } else {
                                overviewDraft = model.recommendedTagOverview
                                isEditing = true
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                        .foregroundStyle(isEditing ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    }
                }

                if model.tagRecommendationBusy {
                    ProgressView(value: model.tagRecommendationProgress, total: 1.0)
                        .progressViewStyle(.linear)
                    if !model.tagRecommendationStatus.isEmpty {
                        Text(model.tagRecommendationStatus)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if !model.tagRecommendationStatus.isEmpty {
                    Text(model.tagRecommendationStatus)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if isEditing {
                    TextField("Overview", text: $overviewDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit {
                            model.updateRecommendedTagOverview(overviewDraft)
                        }
                    HStack(spacing: 6) {
                        TextField("Add tag…", text: $newTagText)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .onSubmit { commitNewTag() }
                        Button {
                            commitNewTag()
                        } label: {
                            Image(systemName: "plus")
                        }
                        .controlSize(.small)
                        .disabled(newTagText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } else if !model.recommendedTagOverview.isEmpty {
                    let overviewText = Text(model.recommendedTagOverview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ViewThatFits(in: .vertical) {
                        overviewText
                        ScrollView {
                            overviewText
                        }
                        .frame(height: 84)
                    }
                }

                if !model.recommendedTags.isEmpty {
                    let tagGridContent = tagCapsuleGrid(model.recommendedTags)
                    ViewThatFits(in: .vertical) {
                        tagGridContent
                        ScrollView {
                            tagGridContent
                        }
                        .frame(height: 240)
                    }
                }

                HStack(spacing: 8) {
                    if model.tagRecommendationBusy {
                        Button("Cancel", role: .cancel) { model.cancelTagRecommendation() }
                            .controlSize(.small)
                    } else {
                        Button(model.recommendedTags.isEmpty ? "Recommend Tags" : "Re-analyze Tags",
                               systemImage: "sparkles") {
                            model.recommendContentTags(force: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!model.loaded || !model.hasMotionVideo || !model.path.hasPrefix("/"))

                        if !model.recommendedTags.isEmpty {
                            Button("Apply to NFO", systemImage: "square.and.arrow.down") {
                                model.applySelectedRecommendedTagsToNFO()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(model.selectedRecommendedTags.isEmpty)

                            Spacer(minLength: 0)
                            let allSelected = model.selectedRecommendedTags.count >= model.recommendedTags.count
                            Button(allSelected ? "Deselect All" : "Select All") {
                                if allSelected {
                                    model.selectedRecommendedTags.removeAll()
                                } else {
                                    model.selectedRecommendedTags = Set(model.recommendedTags.map(\.name))
                                }
                            }
                            .buttonStyle(.borderless)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func commitNewTag() {
        let trimmed = newTagText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        model.addRecommendedTag(trimmed)
        newTagText = ""
    }

    @ViewBuilder
    private func tagCapsuleGrid(_ tags: [RecommendedTag]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(tags) { tag in
                let selected = model.selectedRecommendedTags.contains(tag.name)
                Button {
                    if isEditing {
                        model.removeRecommendedTag(tag.name)
                    } else if selected {
                        model.selectedRecommendedTags.remove(tag.name)
                    } else {
                        model.selectedRecommendedTags.insert(tag.name)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isEditing ? "xmark" : (selected ? "checkmark" : "plus"))
                            .font(.system(size: 9, weight: .semibold))
                        Text(tag.name)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(isEditing ? Color.primary : (selected ? Color.white : Color.primary))
                    .background(isEditing ? Color.red.opacity(0.14) : (selected ? Color.accentColor : Color.primary.opacity(0.09)), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
