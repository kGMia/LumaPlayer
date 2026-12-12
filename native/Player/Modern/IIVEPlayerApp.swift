// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AppIntents
import CoreSpotlight

@MainActor final class PlayerAppDelegate: NSObject, NSApplicationDelegate {
    static var sharedModel: PlayerModel? {
        PlayerWindowRegistry.shared.activeModel ?? PlayerWindowRegistry.shared.models.first
    }
    private static var pendingExternalURLs: [URL] = []
    private static var recentExternalOpenStamps: [String: TimeInterval] = [:]

    override init() {
        PlayerIdentity.migratePreferences()
        super.init()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        PlayerEnergyPolicy.shared.start()
        PlayerSpotlightLibrary.shared.start()
        PlayerAudioRouteMonitor.shared.start {
            PlayerWindowRegistry.shared.pauseAllForAudioRouteChange()
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        Self.routeExternalURLs(urls)
    }
    static func consumePendingExternalURLs(into model: PlayerModel) {
        guard !pendingExternalURLs.isEmpty else { return }
        let batch = pendingExternalURLs
        pendingExternalURLs.removeAll()
        deliverExternalURLs(batch, to: model)
    }
    static func routeExternalURLs(_ urls: [URL]) {
        let now = ProcessInfo.processInfo.systemUptime
        recentExternalOpenStamps = recentExternalOpenStamps.filter { now - $0.value < 0.5 }
        let deduplicated = urls.filter { url in
            let key = url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
            if let prev = recentExternalOpenStamps[key], now - prev < 0.25 {
                return false
            }
            recentExternalOpenStamps[key] = now
            return true
        }
        guard !deduplicated.isEmpty else { return }
        if let model = sharedModel {
            deliverExternalURLs(deduplicated, to: model)
        } else {
            pendingExternalURLs.append(contentsOf: deduplicated)
        }
    }
    private static func deliverExternalURLs(_ urls: [URL], to model: PlayerModel) {
        var fileURLs: [URL] = []
        var streamRequests: [(url: URL, append: Bool)] = []
        for raw in urls {
            if raw.isFileURL {
                fileURLs.append(raw)
            } else if raw.scheme?.lowercased() == "lumaplayer" {
                if let parsed = parseLumaSchemeURL(raw) {
                    if parsed.url.isFileURL {
                        fileURLs.append(parsed.url)
                    } else {
                        streamRequests.append(parsed)
                    }
                }
            } else {
                streamRequests.append((raw, false))
            }
        }
        if !fileURLs.isEmpty {
            model.openFiles(fileURLs, append: false)
        }
        for (index, req) in streamRequests.enumerated() {
            let shouldAppend = req.append || !fileURLs.isEmpty || index > 0
            model.openStreamURL(req.url, append: shouldAppend)
        }
    }
    private static func parseLumaSchemeURL(_ url: URL) -> (url: URL, append: Bool)? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let appendFlag = comps.queryItems?.first(where: { $0.name == "append" })?.value == "1"
            || comps.queryItems?.first(where: { $0.name == "append" })?.value?.lowercased() == "true"
        if let target = comps.queryItems?.first(where: { $0.name == "url" || $0.name == "path" })?.value,
           !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("/") {
                return (URL(fileURLWithPath: trimmed), appendFlag)
            }
            if let resolved = URL(string: trimmed), resolved.scheme != nil {
                return (resolved, appendFlag)
            }
        }
        return nil
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Hiding a main window can invoke this callback even while a mini
        // NSPanel is visible. It is a presentation change, not the end of playback.
        !PlayerWindowRegistry.shared.hasAnyMiniPlayerOrTransition
    }
    func applicationWillTerminate(_ notification: Notification) {
        PlayerEnergyPolicy.shared.stop()
        PlayerSpotlightLibrary.shared.stop()
        PlayerAudioRouteMonitor.shared.stop()
        PlayerSleepAssertionManager.shared.releaseAssertion()
        PlayerUserActivityController.shared.clear()
        PlayerWindowRegistry.shared.shutdownAll()
    }
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let newWin = NSMenuItem(
            title: String(localized: "New Window"),
            action: #selector(dockNewWindow),
            keyEquivalent: ""
        )
        newWin.target = self
        menu.addItem(newWin)
        menu.addItem(.separator())

        guard let model = Self.sharedModel else { return menu }
        if model.loaded && !model.title.isEmpty {
            let header = NSMenuItem(title: model.title, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
        }
        let playPause = NSMenuItem(
            title: model.paused ? String(localized: "Play") : String(localized: "Pause"),
            action: #selector(dockTogglePlayPause),
            keyEquivalent: ""
        )
        playPause.target = self
        playPause.isEnabled = model.loaded || !model.path.isEmpty
        menu.addItem(playPause)

        let prevItem = NSMenuItem(
            title: String(localized: "Previous Item"),
            action: #selector(dockPreviousItem),
            keyEquivalent: ""
        )
        prevItem.target = self
        prevItem.isEnabled = model.loaded || model.canPrevious
        menu.addItem(prevItem)

        let nextItem = NSMenuItem(
            title: String(localized: "Next Item"),
            action: #selector(dockNextItem),
            keyEquivalent: ""
        )
        nextItem.target = self
        nextItem.isEnabled = model.canNext
        menu.addItem(nextItem)

        menu.addItem(.separator())

        let enhanceItem = NSMenuItem(
            title: String(localized: "Enable Enhancements"),
            action: #selector(dockToggleEnhancements),
            keyEquivalent: ""
        )
        enhanceItem.target = self
        enhanceItem.state = model.master ? .on : .off
        menu.addItem(enhanceItem)

        let miniItem = NSMenuItem(
            title: model.miniPlayer ? String(localized: "Restore Player") : String(localized: "Mini Player"),
            action: #selector(dockToggleMiniPlayer),
            keyEquivalent: ""
        )
        miniItem.target = self
        miniItem.isEnabled = !model.windowTransition
        menu.addItem(miniItem)

        if !model.recent.isEmpty {
            menu.addItem(.separator())
            let recentMenu = NSMenu()
            recentMenu.autoenablesItems = false
            for path in model.recent.prefix(8) {
                let entry = NSMenuItem(
                    title: URL(fileURLWithPath: path).lastPathComponent,
                    action: #selector(dockOpenRecent(_:)),
                    keyEquivalent: ""
                )
                entry.target = self
                entry.representedObject = path
                recentMenu.addItem(entry)
            }
            let recentRoot = NSMenuItem(title: String(localized: "Open Recent"), action: nil, keyEquivalent: "")
            recentRoot.submenu = recentMenu
            menu.addItem(recentRoot)
        }
        return menu
    }
    @objc private func dockNewWindow() {
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .lumaOpenNewWindowRequest, object: nil)
    }
    @objc private func dockTogglePlayPause() { Self.sharedModel?.togglePause() }
    @objc private func dockPreviousItem() { Self.sharedModel?.previousOrRestart() }
    @objc private func dockNextItem() { Self.sharedModel?.nextFile() }
    @objc private func dockToggleEnhancements() { Self.sharedModel?.master.toggle() }
    @objc private func dockToggleMiniPlayer() { Self.sharedModel?.toggleMiniPlayer() }
    @objc private func dockOpenRecent(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSApp.activate(ignoringOtherApps: true)
        Self.sharedModel?.open(URL(fileURLWithPath: path))
    }
}

private extension Notification.Name {
    static let lumaOpenNewWindowRequest = Notification.Name("LumaOpenNewWindowRequest")
}

private struct PlayerWindowSceneHost: View {
    @StateObject private var model = PlayerModel()
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        PlayerView(model: model)
            .playerFileDialogs(model.fileDialogs, host: .player)
            .onAppear {
                PlayerWindowRegistry.shared.register(model)
                PlayerAppDelegate.consumePendingExternalURLs(into: model)
            }
            .onDisappear {
                // Only unregister when the window is actually closing (not when hidden by Mini Player).
                if !model.miniPlayer && !model.windowTransition && !model.windowModes.hasMiniPlayerWindow {
                    model.shutdown()
                    PlayerWindowRegistry.shared.unregister(model)
                }
            }
            .onOpenURL { url in
                PlayerAppDelegate.routeExternalURLs([url])
            }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                NSApp.activate(ignoringOtherApps: true)
                PlayerSpotlightLibrary.shared.open(activity, model: model)
            }
            .onContinueUserActivity(PlayerUserActivityController.playbackActivityType) { activity in
                NSApp.activate(ignoringOtherApps: true)
                if let url = activity.webpageURL {
                    model.open(url)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .lumaOpenNewWindowRequest)) { _ in
                if PlayerWindowRegistry.shared.activeModel === model {
                    openWindow(id: "player")
                }
            }
    }
}

@MainActor private final class LazyFallbackPlayerModel: ObservableObject {
    private var cached: PlayerModel?

    func resolve(active: PlayerModel?, first: PlayerModel?) -> PlayerModel {
        if let existing = active ?? first {
            return existing
        }
        if let cached {
            return cached
        }
        let created = PlayerModel()
        cached = created
        return created
    }
}

private struct PlayerSettingsSceneHost: View {
    @ObservedObject private var registry = PlayerWindowRegistry.shared
    @StateObject private var fallbackHolder = LazyFallbackPlayerModel()

    var body: some View {
        let target = fallbackHolder.resolve(active: registry.activeModel, first: registry.models.first)
        PlayerSettings(model: target)
            .playerFileDialogs(target.fileDialogs, host: .settings)
    }
}

private struct LiveTextWindowSceneHost: View {
    @ObservedObject private var registry = PlayerWindowRegistry.shared
    @StateObject private var fallbackHolder = LazyFallbackPlayerModel()

    var body: some View {
        let target = fallbackHolder.resolve(active: registry.activeModel, first: registry.models.first)
        LiveTextWindow(session: target.frameActions.textSession)
    }
}

@main struct LumaPlayerApp: App {
    @NSApplicationDelegateAdaptor(PlayerAppDelegate.self) private var delegate
    var body: some Scene {
        let menu = PlayerWindowRegistry.shared.activeMenuState
        WindowGroup(PlayerIdentity.displayName, id: "player") {
            PlayerWindowSceneHost()
        }
        .handlesExternalEvents(matching: ["*"])
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .windowManagerRole(.principal)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1180, height: 760)
        .defaultLaunchBehavior(.presented)
        .commands {
            PlayerWindowCommands()
            PlayerFileCommands(menu: menu)
            PlayerViewCommands(menu: menu)
            PlayerPlaybackCommands(menu: menu)
        }
        Window("Live Text", id: LiveTextSession.windowID) {
            LiveTextWindowSceneHost()
        }
        .defaultSize(width: 640, height: 480)
        .windowResizability(.contentMinSize)
        .windowManagerRole(.associated)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        Settings { PlayerSettingsSceneHost() }
    }
}

struct PlayerWindowCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    private var activeModel: PlayerModel? { PlayerAppDelegate.sharedModel }
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                PlayerAppUpdater.shared.checkForUpdates()
            }
            Button("Welcome Guide…") {
                activeModel?.showOnboarding = true
            }
        }
        CommandGroup(after: .windowArrangement) {
            Button("New Window") { openWindow(id: "player") }
            Toggle("Float on Top", isOn: Binding(
                get: { PlayerWindowRegistry.shared.activeMenuState.floatOnTop },
                set: { _ in activeModel?.toggleFloatOnTop() }
            ))
            .keyboardShortcut("t", modifiers: [.command, .option])
            .disabled(PlayerWindowRegistry.shared.activeMenuState.fullScreen || PlayerWindowRegistry.shared.activeMenuState.miniPlayer)
            Button("Play Queue") {
                if activeModel == nil { openWindow(id: "player") }
                activeModel?.showSidebar("queue")
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
        }
    }
}

struct PlayerFileCommands: Commands {
    @ObservedObject var menu: PlayerMenuState
    @Environment(\.openWindow) private var openWindow
    private var activeModel: PlayerModel? { PlayerAppDelegate.sharedModel }
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Window") { openWindow(id: "player") }
                .keyboardShortcut("n")
            Divider()
            Button("Open Media…") {
                if let model = activeModel { model.openPanel() } else { openWindow(id: "player") }
            }
            .keyboardShortcut("o")
            Button("Add to Play Queue…") {
                if let model = activeModel { model.openPanel(append: true) } else { openWindow(id: "player") }
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("Open Network…") {
                if let model = activeModel { model.showNetworkSheet = true } else { openWindow(id: "player") }
            }
            .keyboardShortcut("l")
            Button("Paste and Play URL") {
                if let model = activeModel { _ = model.pasteAndPlayClipboardURL() } else { openWindow(id: "player") }
            }
            Button("Use system HDR playback") { activeModel?.openSystemHDRPlayback() }
                .keyboardShortcut("h", modifiers: [.command, .option])
            Divider()
            Button("Export Enhanced Video / Clip…") { activeModel?.openExportSheet() }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(!menu.loaded || !menu.hasPath)
            Menu("Open Recent") {
                if menu.recent.isEmpty { Text("No recent media") }
                ForEach(menu.recent, id: \.self) { path in
                    Button(URL(fileURLWithPath: path).lastPathComponent) {
                        if let model = activeModel {
                            model.open(URL(fileURLWithPath: path))
                        } else {
                            openWindow(id: "player")
                        }
                    }
                }
            }
        }
    }
}

struct PlayerViewCommands: Commands {
    @ObservedObject var menu: PlayerMenuState
    private var activeModel: PlayerModel? { PlayerAppDelegate.sharedModel }
    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Group {
                Button(menu.fullScreen ? String(localized: "Exit Full Screen") : String(localized: "Enter Full Screen")) { activeModel?.toggleFullScreen() }
                    .keyboardShortcut("f", modifiers: [.control, .command])
                Button(menu.miniPlayer ? String(localized: "Restore Player") : String(localized: "Mini Player")) { activeModel?.toggleMiniPlayer() }
                    .keyboardShortcut("p", modifiers: [.option, .command])
                Toggle("Enable Enhancements", isOn: Binding(get: { menu.master }, set: { activeModel?.master = $0 }))
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Toggle("A/B Live Compare", isOn: Binding(get: { menu.abCompareActive }, set: { _ in activeModel?.toggleABCompare() }))
                    .keyboardShortcut("b", modifiers: [.option])
                    .disabled(!menu.loaded || !menu.hasVideo)
                Button("Switch A / B (Original ↔ Enhanced)") { activeModel?.flipABComparison() }
                    .keyboardShortcut("b", modifiers: [.shift])
                    .disabled(!menu.loaded || !menu.hasVideo)
                Toggle("Split-Screen SR Compare", isOn: Binding(get: { menu.srCompare }, set: { activeModel?.srCompare = $0 }))
                    .keyboardShortcut("s", modifiers: [.option])
                    .disabled(!menu.loaded || !menu.supportsSRComparison)
                Button(menu.abLoopActive ? String(localized: "Next / Clear A-B Loop Point") : String(localized: "Set A-B Loop Point")) { activeModel?.cycleABLoopPoint() }
                    .keyboardShortcut("l", modifiers: [.option])
                    .disabled(!menu.loaded || !menu.hasVideo)
                Toggle("Summary Card", isOn: Binding(get: { menu.showSummaryCard }, set: { activeModel?.showSummaryCard = $0 }))
                Toggle("Video Information", isOn: Binding(get: { menu.showVideoInfo }, set: { activeModel?.showVideoInfo = $0 }))
                    .keyboardShortcut("i")
                Toggle("Timeline Hover Preview", isOn: Binding(get: { menu.showTimelinePreview }, set: { activeModel?.showTimelinePreview = $0 }))
                Button(menu.fullScreen ? String(localized: "Enhancement Settings") : String(localized: "Sidebar")) {
                    guard let model = activeModel else { return }
                    if menu.inspector && !menu.fullScreen { model.inspector = false }
                    else { model.showSidebar("enhance") }
                }.keyboardShortcut("i", modifiers: [.option, .command])
                Divider()
                Button(menu.recordingMetrics ? String(localized: "Stop Performance Recording") : String(localized: "Start Performance Recording")) {
                    activeModel?.toggleMetricsRecording()
                }.keyboardShortcut("r", modifiers: [.option, .command])
                Button("Export Performance Recording…") {
                    activeModel?.exportMetricsRecording()
                }.disabled(!menu.recordingMetrics && !menu.hasMetricsRecording)
                Button("Export Diagnostic Report…") {
                    activeModel?.exportDiagnosticReport()
                }
            }.disabled(!menu.playerWindowCommandsEnabled)
        }
    }
}

struct PlayerPlaybackCommands: Commands {
    @ObservedObject var menu: PlayerMenuState
    private var activeModel: PlayerModel? { PlayerAppDelegate.sharedModel }
    var body: some Commands {
        let singleKeyDisabled = !menu.playerWindowCommandsEnabled
        CommandMenu("Playback") {
            Group {
                Button(menu.paused ? String(localized: "Play") : String(localized: "Pause")) { activeModel?.performPlaybackShortcut(.pause) }
                    .playbackShortcut(.space, modifiers: [], enabled: menu.playbackShortcutsEnabled)
                    .disabled(singleKeyDisabled)
                Button("Back \(Int(menu.seekSeconds)) Seconds") { activeModel?.performPlaybackShortcut(.seek(backward: true, long: false)) }
                    .playbackShortcut(.leftArrow, modifiers: [], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.loaded || singleKeyDisabled)
                Button("Forward \(Int(menu.seekSeconds)) Seconds") { activeModel?.performPlaybackShortcut(.seek(backward: false, long: false)) }
                    .playbackShortcut(.rightArrow, modifiers: [], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.loaded || singleKeyDisabled)
                Button("Back \(Int(menu.longSeekSeconds)) Seconds") { activeModel?.performPlaybackShortcut(.seek(backward: true, long: true)) }
                    .playbackShortcut(.leftArrow, modifiers: [.shift], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.loaded || singleKeyDisabled)
                Button("Forward \(Int(menu.longSeekSeconds)) Seconds") { activeModel?.performPlaybackShortcut(.seek(backward: false, long: true)) }
                    .playbackShortcut(.rightArrow, modifiers: [.shift], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.loaded || singleKeyDisabled)
                Button("Previous Frame") { activeModel?.performPlaybackShortcut(.frame(backward: true)) }
                    .playbackShortcut(.leftArrow, modifiers: [.command], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.hasVideo || singleKeyDisabled)
                Button("Next Frame") { activeModel?.performPlaybackShortcut(.frame(backward: false)) }
                    .playbackShortcut(.rightArrow, modifiers: [.command], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.hasVideo || singleKeyDisabled)
                Button("Previous Item") { activeModel?.performPlaybackShortcut(.previousItem) }
                    .playbackShortcut(.leftArrow, modifiers: [.option, .command], enabled: menu.playbackShortcutsEnabled)
                    .disabled((!menu.canPrevious && !menu.loaded) || singleKeyDisabled)
                Button("Next Item") { activeModel?.performPlaybackShortcut(.nextItem) }
                    .playbackShortcut(.rightArrow, modifiers: [.option, .command], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.canNext || singleKeyDisabled)
                Button("Step Forward One Frame") { activeModel?.performPlaybackShortcut(.frame(backward: false)) }
                    .playbackShortcut(".", modifiers: [], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.hasVideo || singleKeyDisabled)
                Button("Step Back One Frame") { activeModel?.performPlaybackShortcut(.frame(backward: true)) }
                    .playbackShortcut(",", modifiers: [], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.hasVideo || singleKeyDisabled)
                Button("Volume Up") { activeModel?.performPlaybackShortcut(.volume(up: true)) }
                    .playbackShortcut(.upArrow, modifiers: [], enabled: menu.playbackShortcutsEnabled)
                    .disabled(singleKeyDisabled)
                Button("Volume Down") { activeModel?.performPlaybackShortcut(.volume(up: false)) }
                    .playbackShortcut(.downArrow, modifiers: [], enabled: menu.playbackShortcutsEnabled)
                    .disabled(singleKeyDisabled)
                Divider()
                Menu("Chapters") {
                    if menu.chapters.isEmpty { Text("No chapters available") }
                    ForEach(menu.chapters) { chapter in Button(chapter.title) { activeModel?.seek(chapter.time) } }
                }
                Picker("Repeat", selection: Binding(get: { menu.repeatMode }, set: { activeModel?.repeatMode = $0 })) {
                    Text("Off").tag("off"); Text("Current Video").tag("file"); Text("Play Queue").tag("queue")
                }
                if let model = activeModel {
                    ABLoopMenu(model: model)
                }
                Button(menu.muted ? String(localized: "Unmute") : String(localized: "Mute")) { activeModel?.performPlaybackShortcut(.mute) }
                    .playbackShortcut("m", modifiers: [], enabled: menu.playbackShortcutsEnabled)
                    .disabled(singleKeyDisabled)
                Button("Stop") { activeModel?.stop() }
                    .disabled(!menu.hasPath)
                Divider()
                Button("Save Screenshot") { activeModel?.saveScreenshot() }
                    .playbackShortcut("s", modifiers: [.command, .option], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.loaded)
                Button("Save Screenshot As…") { activeModel?.saveScreenshotAs() }
                    .playbackShortcut("s", modifiers: [.command, .option, .shift], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.loaded)
                Button("Copy Frame") { activeModel?.frameActions.copyFrame() }
                    .disabled(!menu.loaded || !menu.hasVideo)
                Button("Add Time Marker") { activeModel?.frameActions.addMarker() }
                    .playbackShortcut("b", modifiers: [.command], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.loaded)
                Button("Split Chapter Here") { activeModel?.splitChapterAtCurrentPosition() }
                    .playbackShortcut("b", modifiers: [.command, .shift], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.loaded || !menu.hasVideo)
                Button("Show in Finder") { activeModel?.showInFinder() }
                    .disabled(!menu.hasPath)
                Button("Normal Speed") { activeModel?.setSpeed(1) }
                    .playbackShortcut("0", enabled: menu.playbackShortcutsEnabled)
                Button("Load Subtitles…") { activeModel?.openPanel(subtitle: true) }
                    .playbackShortcut("s", modifiers: [.command, .shift], enabled: menu.playbackShortcutsEnabled)
                Button("Copy Current Subtitle") { activeModel?.copyCurrentSubtitle() }
                    .playbackShortcut("c", modifiers: [.command, .shift], enabled: menu.playbackShortcutsEnabled)
                    .disabled(!menu.loaded)
            }.disabled(!menu.playerWindowCommandsEnabled)
        }
    }
}

private extension View {
    func playbackShortcut(_ key: KeyEquivalent, modifiers: EventModifiers = .command, enabled: Bool) -> some View {
        keyboardShortcut(enabled ? KeyboardShortcut(key, modifiers: modifiers) : nil)
    }
}

// MARK: - Native macOS App Intents (Spotlight, Siri & Shortcuts Integration)

struct LumaPlayPauseIntent: AppIntent {
    static let title: LocalizedStringResource = "Play / Pause Video"
    static let description = IntentDescription("Toggle playback in Luma Player.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        if let model = PlayerAppDelegate.sharedModel, model.loaded || !model.path.isEmpty {
            model.togglePause()
        }
        return .result()
    }
}

struct LumaNextVideoIntent: AppIntent {
    static let title: LocalizedStringResource = "Next Video"
    static let description = IntentDescription("Skip to the next video in Luma Player's play queue.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        if let model = PlayerAppDelegate.sharedModel, model.canNext {
            model.nextFile()
        }
        return .result()
    }
}

struct LumaPreviousVideoIntent: AppIntent {
    static let title: LocalizedStringResource = "Previous Video"
    static let description = IntentDescription("Return to the previous video or restart in Luma Player.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        if let model = PlayerAppDelegate.sharedModel, model.loaded || model.canPrevious {
            model.previousOrRestart()
        }
        return .result()
    }
}

struct LumaToggleEnhancementsIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Video Enhancements"
    static let description = IntentDescription("Enable or disable AI Super Resolution and Frame Interpolation in Luma Player.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        if let model = PlayerAppDelegate.sharedModel {
            model.master.toggle()
        }
        return .result()
    }
}

struct LumaSaveScreenshotIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Video Screenshot"
    static let description = IntentDescription("Capture and save the current video frame in Luma Player.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        if let model = PlayerAppDelegate.sharedModel, model.loaded {
            model.saveScreenshot()
        }
        return .result()
    }
}

struct LumaToggleMiniPlayerIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Mini Player"
    static let description = IntentDescription("Switch Luma Player between the main window and floating Mini Player.")
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        if let model = PlayerAppDelegate.sharedModel {
            model.toggleMiniPlayer()
        }
        return .result()
    }
}

struct LumaStreamURLIntent: AppIntent {
    static let title: LocalizedStringResource = "Stream URL"
    static let description = IntentDescription("Open and stream a media, playlist, or video web page URL in Luma Player.")
    static let openAppWhenRun = true

    @Parameter(title: "URL")
    var url: URL

    @MainActor func perform() async throws -> some IntentResult {
        NSApp.activate(ignoringOtherApps: true)
        if let model = PlayerAppDelegate.sharedModel {
            model.openStreamURL(url, append: false)
        }
        return .result()
    }
}

struct LumaAddMarkerIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Time Marker"
    static let description = IntentDescription("Add a bookmark marker at the current playback position in Luma Player.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        if let model = PlayerAppDelegate.sharedModel, model.loaded {
            model.frameActions.addMarker()
        }
        return .result()
    }
}

struct LumaToggleMuteIntent: AppIntent {
    static let title: LocalizedStringResource = "Mute or Unmute"
    static let description = IntentDescription("Toggle audio mute in Luma Player.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        if let model = PlayerAppDelegate.sharedModel, model.loaded || !model.path.isEmpty {
            model.toggleMute()
        }
        return .result()
    }
}

struct LumaAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: LumaPlayPauseIntent(),
            phrases: ["Play or pause in \(.applicationName)", "Toggle playback in \(.applicationName)"],
            shortTitle: "Play / Pause",
            systemImageName: "playpause.fill"
        )
        AppShortcut(
            intent: LumaNextVideoIntent(),
            phrases: ["Next video in \(.applicationName)", "Skip video in \(.applicationName)"],
            shortTitle: "Next Video",
            systemImageName: "forward.end.fill"
        )
        AppShortcut(
            intent: LumaPreviousVideoIntent(),
            phrases: ["Previous video in \(.applicationName)"],
            shortTitle: "Previous Video",
            systemImageName: "backward.end.fill"
        )
        AppShortcut(
            intent: LumaToggleEnhancementsIntent(),
            phrases: ["Toggle enhancements in \(.applicationName)", "Enhance video in \(.applicationName)"],
            shortTitle: "Toggle Enhancements",
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: LumaSaveScreenshotIntent(),
            phrases: ["Save screenshot in \(.applicationName)", "Capture frame in \(.applicationName)"],
            shortTitle: "Save Screenshot",
            systemImageName: "camera.fill"
        )
        AppShortcut(
            intent: LumaToggleMiniPlayerIntent(),
            phrases: ["Toggle Mini Player in \(.applicationName)"],
            shortTitle: "Mini Player",
            systemImageName: "pip.enter"
        )
        AppShortcut(
            intent: LumaAddMarkerIntent(),
            phrases: ["Add time marker in \(.applicationName)", "Bookmark moment in \(.applicationName)"],
            shortTitle: "Add Marker",
            systemImageName: "bookmark.fill"
        )
        AppShortcut(
            intent: LumaToggleMuteIntent(),
            phrases: ["Mute \(.applicationName)", "Unmute \(.applicationName)"],
            shortTitle: "Mute / Unmute",
            systemImageName: "speaker.slash.fill"
        )
    }
}
