// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct PlayerSettings: View {
    @ObservedObject var model: PlayerModel
    let telemetry: PlayerTelemetryState
    @AppStorage("browser.defaultFolderPath") private var defaultFolderPath = ""
    @AppStorage("library.spotlightEnabled") private var spotlightEnabled = false
    @State private var defaultFolderError = ""
    @State private var confirmClearHistory = false
    @State private var confirmClearAnalysisCache = false
    @State private var analysisCacheSummary = ""
    @State private var analysisCacheHasEntries = false
    @State private var selectedDestination: String? = "general"
    @State private var activeSectionID: String? = nil
    @State private var scrollRequestTarget: String? = nil
    @State private var scrollRequestNonce = 0
    @State private var vlmProbeStatus = ""
    @State private var vlmProbeReachable: Bool? = nil
    @State private var vlmProbeBusy = false
    @State private var vlmAvailableModels: [String] = []
    @State private var localLMStudioModels: [(name: String, path: String)] = []
    @State private var searchText = ""

    private var selectedPage: PlayerSettingsPage {
        PlayerSettingsDestination.find(selectedDestination)?.page ?? .general
    }
    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var searchResults: [PlayerSettingsDestination] {
        PlayerSettingsDestination.results(for: searchText)
    }
    private var jumpBarSections: [PlayerSettingsDestination] {
        PlayerSettingsDestination.sections(for: selectedPage).filter { dest in
            if dest.page == .analysis && dest.section == "Local VLM" {
                return model.chapterAnalysisEngine == "vlm_experimental"
            }
            return true
        }
    }

    init(model: PlayerModel) {
        self.model = model
        self.telemetry = model.telemetry
    }

    var body: some View {
        let _ = telemetry.revision
        NavigationSplitView {
            List(selection: $selectedDestination) {
                if isSearching {
                    ForEach(searchResults) { destination in
                        HStack(spacing: 9) {
                            settingsIconBadge(symbol: destination.page.symbol, tint: destination.page.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(destination.title)
                                    .lineLimit(1)
                                if destination.section != nil {
                                    Text(destination.page.title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .tag(destination.id)
                    }
                } else {
                    ForEach(PlayerSettingsGroup.allCases) { group in
                        Section(group.title) {
                            ForEach(group.pages) { page in
                                HStack(spacing: 9) {
                                    settingsIconBadge(symbol: page.symbol, tint: page.tint)
                                    Text(page.title)
                                        .lineLimit(1)
                                }
                                .tag(page.rawValue)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationSplitViewColumnWidth(min: 195, ideal: 215, max: 260)
            .searchable(text: $searchText, prompt: "Find Settings")
            .overlay {
                if isSearching && searchResults.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .allowsHitTesting(false)
                }
            }
        } detail: {
            VStack(spacing: 0) {
                let sections = jumpBarSections
                if sections.count > 1 {
                    sectionJumpBar(sections: sections)
                    Divider()
                }
                // Keep ScrollViewReader scoped strictly to the Form so the horizontal jump bar's
                // ScrollView cannot hijack proxy.scrollTo(_:anchor:).
                ScrollViewReader { proxy in
                    settingsContent(selectedPage)
                        .scrollEdgeEffectStyle(.soft, for: .top)
                        .onChange(of: scrollRequestNonce) { _, _ in
                            guard let target = scrollRequestTarget else { return }
                            withAnimation(.easeInOut(duration: 0.22)) {
                                proxy.scrollTo(target, anchor: .top)
                            }
                        }
                        .task(id: selectedDestination) {
                            // Let the newly selected Form mount before resolving its section anchor.
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            if let destination = PlayerSettingsDestination.find(selectedDestination),
                               destination.section != nil {
                                activeSectionID = destination.id
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    proxy.scrollTo(destination.id, anchor: .top)
                                }
                            } else {
                                activeSectionID = jumpBarSections.first?.id
                            }
                        }
                }
                .id(selectedPage)
            }
            .navigationTitle(selectedPage.title)
            .frame(minWidth: 480)
        }
        .frame(minWidth: 740, idealWidth: 860, minHeight: 580, idealHeight: 680)
        .confirmationDialog("Clear Recent Videos & Saved Positions?", isPresented: $confirmClearHistory,
                            titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { model.clearRecent() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Local playback history and saved positions will be removed. Your media files will not be changed.")
        }
        .confirmationDialog("Clear Chapter & Tag Analysis Cache?", isPresented: $confirmClearAnalysisCache,
                            titleVisibility: .visible) {
            Button("Clear Analysis Cache", role: .destructive) {
                Task {
                    await model.clearAnalysisCaches()
                    await refreshAnalysisCacheStats()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saved chapter summaries, recommended tags, and intro/outro detection caches will be deleted. Your video and NFO files will not be changed.")
        }
    }

    private func settingsIconBadge(symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
    }

    private func sectionJumpBar(sections: [PlayerSettingsDestination]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(sections) { section in
                    let isSelected = activeSectionID == section.id || (activeSectionID == nil && section.id == sections.first?.id)
                    Button {
                        activeSectionID = section.id
                        scrollRequestTarget = section.id
                        scrollRequestNonce &+= 1
                    } label: {
                        Text(section.title)
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    @ViewBuilder
    private func settingsContent(_ page: PlayerSettingsPage) -> some View {
        switch page {
        case .general:
            Form {
                Section("Appearance & HUD") {
                    Picker("Controls Theme", selection: $model.chromeTheme) {
                        Text("Dark Glass").tag("dark")
                        Text("Adaptive to Video").tag("adaptive")
                        Text("System Theme").tag("system")
                    }
                    .compatibleTabsPickerStyle()
                    .buttonBorderShape(.capsule)
                    Text("Synchronizes the Liquid Glass appearance across the top window buttons, transport bar, sidebar, and fullscreen popovers.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Show Live Video Information", isOn: $model.showVideoInfo)
                    Text("Resolution, cadence, decoder, video codec and packet bitrate. Toggle at any time with ⌘I or the information button in the playback bar.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Show Timeline Hover Preview", isOn: $model.showTimelinePreview)
                    Text("Displays a video frame thumbnail, chapter title, and timestamp bubble when hovering or dragging across the progress bar.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Automatically Hide Playback Controls", isOn: $model.autoHideControls)
                    Stepper(value: $model.controlsHideDelay, in: 1...15, step: 1) {
                        LabeledContent("Hide controls after", value: String(localized: "\(Int(model.controlsHideDelay)) seconds"))
                    }.disabled(!model.autoHideControls)
                }.id("general.Appearance & HUD")
                Section("Window & Mini Player") {
                    Toggle("Float on Top", isOn: $model.mainWindowFloatOnTop)
                    Picker("Picture-in-Picture Mode", selection: $model.pipMode) {
                        Text("Floating Mini Player").tag("mini")
                        Text("macOS System Picture-in-Picture").tag("system")
                    }
                    .pickerStyle(.segmented)
                    Toggle("Always on Top", isOn: $model.miniAlwaysOnTop)
                        .disabled(model.pipMode == "system")
                    Toggle("Show on All Desktops", isOn: $model.miniAllSpaces)
                        .disabled(model.pipMode == "system")
                    if model.pipMode == "system" {
                        Text("Uses native macOS Picture-in-Picture with full AI enhancement support (RIFE, Apple Optical Flow, MetalFX, FSRCNNX, and HDR). Audio-only files still open in the floating mini player.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("The main window hides while video plays in the floating window. Close the mini window or press Esc to restore it. Switching uses a short fade and respects Reduce Motion.").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Use ⌥⌘P to enter or restore. Double-click or Esc restores the normal player.").font(.caption).foregroundStyle(.secondary)
                }.id("general.Window & Mini Player")
            }
            .formStyle(.grouped)
            .scrollEdgeEffectStyle(.soft, for: .top)

        case .playback:
            Form {
                Section("Resume & Behavior") {
                    Toggle("Resume Videos Where You Left Off", isOn: $model.resumePlayback)
                    Toggle("Remember Speed, Audio & Subtitles per File", isOn: $model.rememberMediaSelections)
                    Text("Remembers up to 100 local files. Restores embedded tracks before playback; external subtitles and live captions are not reopened automatically. Clear Recent also clears these records.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Add Media from the Same Folder", isOn: $model.autoQueueFolder)
                    Text("Enabling this also scans the current folder immediately. Adds missing local or supported WebDAV media; subfolders and hidden files are excluded. Choose playback order in the queue menu.").font(.caption).foregroundStyle(.secondary)
                    Picker("Repeat", selection: $model.repeatMode) {
                        Text("Off").tag("off"); Text("Current Video").tag("file"); Text("Play Queue").tag("queue")
                    }
                    .compatibleTabsPickerStyle()
                    .buttonBorderShape(.capsule)
                    ABLoopMenu(model: model)
                    Text(model.playbackGeometry.loopDescription).font(.caption).foregroundStyle(.secondary)
                    Text("Set A, move forward, then set B to repeat the interval. Loop points reset when opening media. Seeking beyond B leaves the loop until playback crosses B again.")
                        .font(.caption).foregroundStyle(.secondary)
                }.id("playback.Resume & Behavior")
                Section("Play Queue") {
                    Picker("Sort", selection: $model.queueSort) {
                        Text("Custom / Added Order").tag("custom")
                        Text("Filename").tag("name")
                        Text("Date Created · Oldest First").tag("created")
                    }
                    Toggle("Show Covers and File Sizes", isOn: $model.queueDetailed)
                    Text("Title and duration are always shown. Drag rows to reorder in Custom mode. Unavailable metadata is shown as N/A.").font(.caption).foregroundStyle(.secondary)
                    if !model.folderQueueStatus.isEmpty { Text(model.folderQueueStatus).font(.caption).foregroundStyle(.secondary) }
                }.id("playback.Play Queue")
                PreferredTrackLanguagesSection(model: model)
                    .id("playback.Preferred Track Languages")
            }
            .formStyle(.grouped)
            .scrollEdgeEffectStyle(.soft, for: .top)

        case .video:
            Form {
                Section("Decoder & Renderer") { DecoderSettings(model: model) }.id("video.Decoder & Renderer")
                Section("Picture & Color") { PictureSettings(model: model) }.id("video.Picture & Color")
            }
            .formStyle(.grouped)
            .scrollEdgeEffectStyle(.soft, for: .top)

        case .audio:
            Form {
                Section("Track & AV Sync") {
                    Picker("Audio", selection: Binding(get: { model.audioID }, set: { model.selectTrack("aid", $0) })) {
                        Text("None").tag("no")
                        ForEach(model.audioTracks) { Text($0.title).tag(String($0.id)) }
                    }
                    Stepper(value: Binding(
                        get: { model.number("audio-delay") ?? 0 },
                        set: { model.setAudioDelay($0) }
                    ), in: -10...10, step: 0.1) {
                        LabeledContent("Audio delay", value: String(format: "%+.2f s", model.number("audio-delay") ?? 0))
                    }
                    AudioSyncCalibratorTrigger(model: model)
                }.id("audio.Track & AV Sync")
                AudioOutputSettingsSection(model: model)
                    .id("audio.Audio Output")
                Section("Audio Enhancement") {
                    AudioEnhancementSettings(model: model)
                }.id("audio.Audio Enhancement")
            }
            .formStyle(.grouped)
            .scrollEdgeEffectStyle(.soft, for: .top)

        case .subtitles:
            Form {
                Section("Tracks & Bilingual") {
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
                    Toggle("Automatically Load Matching External Subtitles", isOn: $model.autoLoadExternalSubtitles)
                    Text("Automatically discovers matching subtitle files in the video folder (or Subs / Subtitles subfolders) and pairs Chinese + English/foreign tracks for bilingual viewing.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("Load Subtitles…", systemImage: "doc.badge.plus") { model.openPanel(subtitle: true) }
                        Button("Load Second Subtitles…", systemImage: "captions.bubble") { model.openPanel(subtitle: true, secondary: true) }
                        Button("Search Online…", systemImage: "magnifyingglass") { model.showOnlineSubtitleSheet = true }
                            .disabled(!model.loaded && model.path.isEmpty)
                        Spacer()
                        Button("Copy Current Subtitle", systemImage: "doc.on.doc") { model.copyCurrentSubtitle() }
                            .disabled(!model.hasActiveSubtitleText)
                    }
                }.id("subtitles.Tracks & Bilingual")
                Section("Layout & Appearance") {
                    SubtitleStyleControls(model: model)
                }.id("subtitles.Layout & Appearance")
                Section("Timing & Live Captions") {
                    Stepper(value: numberBinding("sub-delay", default: 0), in: -60...60, step: 0.1) {
                        LabeledContent("Subtitle delay", value: String(format: "%+.1f s", model.number("sub-delay") ?? 0))
                    }
                    Stepper(value: numberBinding("secondary-sub-delay", default: 0), in: -60...60, step: 0.1) {
                        LabeledContent("Second subtitle delay", value: String(format: "%+.1f s", model.number("secondary-sub-delay") ?? 0))
                    }
                    LabeledContent("Subtitle scale") {
                        Slider(value: numberBinding("sub-scale", default: 1), in: 0.5...2.5, step: 0.1)
                            .frame(width: 170).accessibilityLabel("Subtitle scale")
                        Text(String(format: "%.0f%%", (model.number("sub-scale") ?? 1) * 100)).monospacedDigit()
                    }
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
                        Label(model.liveCaptions.status, systemImage: "waveform")
                            .font(.caption).foregroundStyle(.secondary)
                        if !model.liveCaptions.translationStatus.isEmpty {
                            Label(model.liveCaptions.translationStatus, systemImage: "translate")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if model.liveCaptions.needsDownload {
                            Button("Download Apple Speech Model", systemImage: "arrow.down.circle") { model.updateLiveCaptions(download: true) }
                        } else {
                            Button("Restart Live Captions", systemImage: "arrow.clockwise") { model.liveCaptions.stop(); model.updateLiveCaptions() }
                        }
                    }
                    Button("Reset Timing & Subtitle Style") {
                        model.resetSubtitleAppearanceAndTiming()
                    }
                    Text("Positive delay presents subtitles later (use Z / X or ⇧Z / ⇧X during playback). Live captions use the selected audio track on this Mac; no microphone is recorded.")
                        .font(.caption).foregroundStyle(.secondary)
                }.id("subtitles.Timing & Live Captions")
            }
            .formStyle(.grouped)
            .scrollEdgeEffectStyle(.soft, for: .top)

        case .enhancement:
            Form {
                Section("Enhancement") { EnhancementControls(model: model) }.id("enhancement.Enhancement")
                Section("Automatic Activation Limits") {
                    Toggle("Dynamic Upscaling Factor (Fit Output Size)", isOn: $model.dynamicSRScale)
                    Stepper(value: $model.srMinimumScale, in: 1.05...2, step: 0.05) {
                        LabeledContent("Start SR above display scale", value: String(format: "%.2f×", model.srMinimumScale))
                    }
                    heightPicker("SR maximum source height", selection: $model.srMaximumHeight)
                    Stepper(value: $model.fiMaximumFPS, in: 24...60, step: 1) {
                        LabeledContent("Interpolate sources up to", value: "\(Int(model.fiMaximumFPS)) fps")
                    }
                    heightPicker("Interpolation maximum source height", selection: $model.fiMaximumHeight)
                    Toggle("Auto-Downsample Low Effective Resolution / FPS", isOn: $model.autoDownsampleLowEffectiveSource)
                    if model.autoDownsampleLowEffectiveSource {
                        if model.effectiveSourceAnalyzing {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Analyzing effective resolution & frame rate…")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } else if let profile = model.effectiveSourceProfile {
                            LabeledContent("Detected Source", value: profile.summaryDescription)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("Detects upscaled video or duplicated frames (e.g. 720p-in-1080p or 30fps-in-60fps) and downsamples before SR or interpolation for cleaner results. Conservative multi-frame checks prevent false triggers.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Anime Adaptive Decimation (Variable 1s/2s/3s Cadence)", isOn: $model.animeAdaptiveDecimation)
                    Text("Dynamically drops held duplicate frames per shot in 24–30fps anime (on 1s, 2s, or 3s) while protecting mouth/eye movement, hard subtitles, and 24fps camera pans, then interpolates smoothly across each true motion span.")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Anime DRBA Mode (RIFE)", selection: $model.rifeDRBAMode) {
                        Text("Auto (Anime)").tag("auto")
                        Text("On").tag("on")
                        Text("Off").tag("off")
                    }
                    Text("Uses bidirectional flow-linearity and residual checks inside RIFE to preserve crisp anime cel transitions during nonlinear jumps while keeping linear camera pans smooth. Switches live without rebuilding the filter.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Limits use the source video's resolution and container frame rate. Super resolution also compares the current viewport scale against the source display size.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("A limit bypasses the selected effect and explains why in its status. It does not lower inference resolution or change your chosen model.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Reset Activation Limits") { model.resetActivationLimits() }
                }.id("enhancement.Automatic Activation Limits")
                Section {
                    Text("Changes apply immediately and are saved. Auto 2× matches exact 2× integer cadence (e.g. 24→48, 25→50, 30→60 fps) with zero fractional judder.")
                    Text("Native effects require supported SDR input (BT.709, BT.601, sRGB, Display P3, BT.2020 SDR). Unsupported or rotated sources are bypassed cleanly and reported in the status.")
                }.font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .scrollEdgeEffectStyle(.soft, for: .top)

        case .analysis:
            Form {
                Section("Intro & Outro") {
                    Toggle("Detect Intro & Outro", isOn: $model.detectIntroOutro)
                    Toggle("Automatically Skip Intro", isOn: $model.autoSkipIntro)
                        .disabled(!model.detectIntroOutro)
                    Toggle("Automatically Skip Outro", isOn: $model.autoSkipOutro)
                        .disabled(!model.detectIntroOutro)
                    Text("Detects intro and outro ranges from embedded chapters immediately, and caches cross-episode visual matches or end-credits for local videos without affecting playback smoothness.")
                        .font(.caption).foregroundStyle(.secondary)
                }.id("analysis.Intro & Outro")
                Section("Chapters & Tags") {
                    Toggle("Automatically Detect Missing Chapters", isOn: $model.autoDetectChapters)
                    Picker("Analysis Accuracy", selection: $model.analysisAccuracy) {
                        Text("Fast").tag("fast")
                        Text("Balanced").tag("balanced")
                        Text("High").tag("high")
                    }
                    .compatibleTabsPickerStyle()
                    .buttonBorderShape(.capsule)
                    Picker("Output Language", selection: $model.analysisOutputLanguage) {
                        Text("Follow App Language").tag("auto")
                        Text("简体中文").tag("zh-Hans")
                        Text("繁體中文").tag("zh-Hant")
                        Text("English").tag("en")
                        Text("日本語").tag("ja")
                    }
                    Picker("Analysis Engine", selection: $model.chapterAnalysisEngine) {
                        Text("Native · Apple Vision & Language").tag("native")
                        Text("Apple Intelligence · Foundation Models").tag("foundation_models")
                        Text("Local VLM · OpenAI-Compatible").tag("vlm_experimental")
                    }
                    if model.chapterAnalysisEngine == "foundation_models" {
                        HStack(spacing: 6) {
                            Image(systemName: AppleFoundationModelClient.isAvailable ? "apple.intelligence" : "info.circle")
                                .foregroundStyle(AppleFoundationModelClient.isAvailable ? .purple : .secondary)
                                .font(.caption)
                            Text(AppleFoundationModelClient.availabilityDescription)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("Controls chapter segmentation, chapter theme summarization, and manual content tag recommendation. Higher accuracy samples more keyframes and higher resolution; results are cached locally.")
                        .font(.caption).foregroundStyle(.secondary)
                }.id("analysis.Chapters & Tags")
                if model.chapterAnalysisEngine == "vlm_experimental" {
                    Section("Local VLM") {
                        TextField("Local VLM API URL", text: $model.chapterVLMEndpoint)
                            .textFieldStyle(.roundedBorder)
                        HStack(spacing: 6) {
                            Button("LM Studio") { model.chapterVLMEndpoint = "http://localhost:1234/v1/chat/completions" }
                            Button("Ollama") { model.chapterVLMEndpoint = "http://localhost:11434/v1/chat/completions" }
                            Button("llama-server") { model.chapterVLMEndpoint = "http://localhost:8080/v1/chat/completions" }
                            Spacer(minLength: 0)
                            Button(vlmProbeBusy ? "Testing…" : "Test Connection") {
                                vlmProbeBusy = true
                                let endpoint = model.chapterVLMEndpoint
                                Task {
                                    let res = await LocalVLMClient.probeEndpoint(endpoint)
                                    await MainActor.run {
                                        vlmProbeBusy = false
                                        vlmProbeReachable = res.reachable
                                        vlmProbeStatus = res.message
                                        vlmAvailableModels = res.models
                                        if res.reachable, let first = res.models.first,
                                           model.chapterVLMModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            model.chapterVLMModelName = first
                                        }
                                    }
                                }
                            }
                            .disabled(vlmProbeBusy)
                        }
                        .controlSize(.small)
                        TextField("VLM Model Name", text: $model.chapterVLMModelName)
                            .textFieldStyle(.roundedBorder)
                        if !vlmAvailableModels.isEmpty {
                            Picker("Loaded Server Model", selection: $model.chapterVLMModelName) {
                                if !vlmAvailableModels.contains(model.chapterVLMModelName) {
                                    Text(model.chapterVLMModelName).tag(model.chapterVLMModelName)
                                }
                                ForEach(vlmAvailableModels, id: \.self) { modelID in
                                    Text(modelID).tag(modelID)
                                }
                            }
                        }
                        if !vlmProbeStatus.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: vlmProbeReachable == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(vlmProbeReachable == true ? .green : .orange)
                                    .font(.caption)
                                Text(vlmProbeStatus)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        let vlmInfo = ChapterAnalysisEngine.inspectVLMModel(at: model.chapterVLMModelPath)
                        LabeledContent("Local Model") {
                            Text(model.chapterVLMModelPath.isEmpty ? String(localized: "Not Set") : ChapterAnalysisEngine.inferVLMModelName(fromPath: model.chapterVLMModelPath))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(model.chapterVLMModelPath)
                        }
                        if !localLMStudioModels.isEmpty {
                            Picker("LM Studio Models", selection: Binding(
                                get: { model.chapterVLMModelPath },
                                set: { newPath in
                                    model.chapterVLMModelPath = newPath
                                    model.chapterVLMModelName = ChapterAnalysisEngine.inferVLMModelName(fromPath: newPath)
                                }
                            )) {
                                if !localLMStudioModels.contains(where: { $0.path == model.chapterVLMModelPath }) {
                                    Text(ChapterAnalysisEngine.inferVLMModelName(fromPath: model.chapterVLMModelPath))
                                        .tag(model.chapterVLMModelPath)
                                }
                                ForEach(localLMStudioModels, id: \.path) { entry in
                                    Text(entry.name).tag(entry.path)
                                }
                            }
                        }
                        HStack(spacing: 8) {
                            Image(systemName: vlmInfo.exists ? "checkmark.circle.fill" : "info.circle")
                                .foregroundStyle(vlmInfo.exists ? .green : .secondary)
                                .font(.caption)
                            Text(vlmInfo.exists ? String(localized: "Model found (\(vlmInfo.sizeText)) · Load in LM Studio / Ollama / llama-server to enable VLM") : String(localized: "Run any local OpenAI-compatible VLM server; falls back to Apple Vision when offline"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            Button("Choose Model Folder / File…", systemImage: "folder.badge.gearshape") {
                                chooseLocalVLMModel()
                            }
                            .controlSize(.small)
                            if model.chapterVLMModelPath != ChapterAnalysisEngine.defaultVLMModelPath || model.chapterVLMModelName != LocalVLMClient.defaultModelName {
                                Button("Reset Default") {
                                    model.chapterVLMModelPath = ChapterAnalysisEngine.defaultVLMModelPath
                                    model.chapterVLMModelName = LocalVLMClient.defaultModelName
                                }
                                .controlSize(.small)
                            }
                        }
                        .onAppear {
                            localLMStudioModels = ChapterAnalysisEngine.discoverLocalLMStudioModels()
                        }
                    }.id("analysis.Local VLM")
                }
                OnlineMovieSettings()
                    .id("analysis.Online Movie Information")
                Section("Analysis Cache") {
                    LabeledContent("Analysis Cache", value: analysisCacheSummary.isEmpty ? String(localized: "Empty") : analysisCacheSummary)
                        .task { await refreshAnalysisCacheStats() }
                    Button("Clear Analysis Cache", role: .destructive) {
                        confirmClearAnalysisCache = true
                    }
                    .disabled(!analysisCacheHasEntries)
                }.id("analysis.Analysis Cache")
            }
            .formStyle(.grouped)
            .scrollEdgeEffectStyle(.soft, for: .top)

        case .controls:
            Form {
                Section("Mouse & Seek") {
                    Picker("Double-click video", selection: $model.doubleClickAction) {
                        Text("Toggle Full Screen").tag("fullscreen")
                        Text("Play / Pause").tag("pause")
                        Text("Do Nothing").tag("none")
                    }
                    Stepper(value: $model.seekSeconds, in: 1...120, step: 1) {
                        LabeledContent("← / → and transport buttons", value: "\(Int(model.seekSeconds)) seconds")
                    }
                    Stepper(value: $model.longSeekSeconds, in: 1...600, step: 5) {
                        LabeledContent("⇧← / ⇧→", value: "\(Int(model.longSeekSeconds)) seconds")
                    }
                    Stepper(value: $model.volumeStep, in: 1...20, step: 1) {
                        LabeledContent("↑ / ↓ volume step", value: "\(Int(model.volumeStep))%")
                    }
                }.id("controls.Mouse & Seek")
                Section("Custom Quick Shortcuts") {
                    ForEach(CustomShortcutAction.allCases) { action in
                        Picker(action.title, selection: Binding(
                            get: { model.customShortcuts[action.rawValue] ?? action.defaultCombo },
                            set: { model.setCustomShortcut(action, combo: $0) }
                        )) {
                            ForEach(action.choices, id: \.self) { choice in
                                Text(choice).tag(choice)
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Reset Shortcuts") {
                            model.resetCustomShortcuts()
                        }
                        .controlSize(.small)
                    }
                }.id("controls.Custom Quick Shortcuts")
                Section("Keyboard Shortcuts") {
                    LabeledContent("New Window", value: "⌘N")
                    LabeledContent("Open Network…", value: "⌘L")
                    LabeledContent("Play / Pause", value: "Space")
                    LabeledContent("Previous / Next Frame", value: "⌘← / ⌘→ · , / .")
                    LabeledContent("Previous / Next Video", value: "⌥⌘← / ⌥⌘→")
                    LabeledContent("Full Screen", value: "⌃⌘F")
                    LabeledContent("Mini Player / Restore", value: "⌥⌘P · Esc to restore")
                    LabeledContent("Float on Top", value: "⌥⌘T")
                    LabeledContent("Play Queue", value: "⇧⌘P")
                    LabeledContent("Enhancement Panel", value: "⌥⌘I")
                    LabeledContent("Toggle Enhancements", value: "⇧⌘E")
                    LabeledContent("Video Information", value: "⌘I")
                    LabeledContent("Mute / Normal Speed", value: "M / ⌘0")
                    LabeledContent("Subtitle Delay", value: "Z / X · ⇧Z / ⇧X")
                    LabeledContent("Copy Current Subtitle", value: "⇧⌘C")
                    LabeledContent("Screenshot / Subtitles", value: "⌥⌘S / ⇧⌘S")
                    LabeledContent("Save Image", value: "⌥⌘S")
                    LabeledContent("Save Image As", value: "⇧⌥⌘S")
                    LabeledContent("Add Time Marker", value: "⌘B")
                    LabeledContent("Settings", value: "⌘,")
                    Text("Frame stepping pauses playback. Backward stepping seeks and decodes again; speed and precision depend on the media and active interpolation filters.")
                        .font(.caption).foregroundStyle(.secondary)
                }.id("controls.Keyboard Shortcuts")
            }
            .formStyle(.grouped)
            .scrollEdgeEffectStyle(.soft, for: .top)

        case .storage:
            Form {
                Section("File Browser") {
                    LabeledContent("Default Folder", value: defaultFolderPath.isEmpty ? String(localized: "Not Set") : defaultFolderPath)
                    Button("Choose Default Folder…", systemImage: "folder.badge.plus") {
                        model.fileDialogs.importFiles(title: "Choose Default Folder", types: [.folder]) { result in
                            if case .success(let urls) = result, let url = urls.first {
                                do { try model.fileDialogs.saveDefaultBrowserFolder(url); defaultFolderError = "" }
                                catch { defaultFolderError = error.localizedDescription }
                            }
                        }
                    }
                    Button("Clear Default Folder", role: .destructive) { model.fileDialogs.clearDefaultBrowserFolder() }
                        .disabled(defaultFolderPath.isEmpty)
                    Text("Folder access is remembered across launches. If macOS revokes access or the folder moves, choose it again.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !defaultFolderError.isEmpty { Text(defaultFolderError).foregroundStyle(.red) }
                    Toggle("Include Default Folder in Spotlight", isOn: $spotlightEnabled)
                        .disabled(defaultFolderPath.isEmpty && !spotlightEnabled)
                        .onChange(of: spotlightEnabled) { _, value in PlayerSpotlightLibrary.shared.setEnabled(value) }
                    Text("Indexes up to 10,000 local media files and NFO titles, actors and tags. Network media is excluded. Refresh after external file changes.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Refresh Spotlight Index", systemImage: "arrow.clockwise") { PlayerSpotlightLibrary.shared.refresh() }
                            .disabled(!spotlightEnabled || defaultFolderPath.isEmpty || PlayerSpotlightLibrary.shared.busy)
                        if PlayerSpotlightLibrary.shared.busy { ProgressView().controlSize(.small) }
                    }
                    if spotlightEnabled {
                        Text("Indexed media: \(PlayerSpotlightLibrary.shared.count)").font(.caption).foregroundStyle(.secondary)
                    }
                    if !PlayerSpotlightLibrary.shared.error.isEmpty {
                        Text(PlayerSpotlightLibrary.shared.error).font(.caption).foregroundStyle(.red)
                    }
                }.id("storage.File Browser")
                Section("Screenshots") {
                    LabeledContent("Save images to") {
                        Text(model.frameActions.folder.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    }
                    Button("Choose Screenshot Folder…", systemImage: "folder") { model.frameActions.chooseFolder() }
                    Text("Save Image writes a tone-mapped Display P3 PNG immediately (matching SDR/HDR playback). Use Image → Export HDR Image… to save an unclipped 10-bit BT.2100 PQ/HLG HEIC (or 16-bit HDR PNG) frame directly from HDR video.").font(.caption).foregroundStyle(.secondary)
                }.id("storage.Screenshots")
                Section("History & Caches") {
                    LabeledContent("Recent videos", value: "\(model.recent.count)")
                    Button("Clear Recent Videos & Saved Positions", role: .destructive) { confirmClearHistory = true }
                    Text("Only local playback history is cleared. Media files are untouched.").font(.caption).foregroundStyle(.secondary)
                    Divider()
                    HStack {
                        Text("Thumbnail Cache: \(ThumbnailImageCache.shared.cacheStatsSummary)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear Cache") {
                            ThumbnailImageCache.shared.clear()
                            model.osd.show("Thumbnail Cache Cleared", symbol: "trash")
                        }
                        .controlSize(.small)
                    }
                    Divider()
                    LabeledContent("Background Performance", value: PlayerEnergyPolicy.shared.constrained ? String(localized: "Energy Saving · 1 Background Task") : String(localized: "Normal · 2 Background Tasks"))
                    Text("Low Power Mode or high temperature reduces background concurrency. Playback and timeline seeking keep their own resources.")
                        .font(.caption).foregroundStyle(.secondary)
                }.id("storage.History & Caches")
            }
            .formStyle(.grouped)
            .scrollEdgeEffectStyle(.soft, for: .top)

        case .network:
            NetworkServerSettings(model: model)
        }
    }

    private func heightPicker(_ title: LocalizedStringKey, selection: Binding<Double>) -> some View {
        Picker(title, selection: selection) {
            Text("No Limit").tag(0.0)
            Text("720p").tag(720.0)
            Text("1080p").tag(1080.0)
            Text("1440p").tag(1440.0)
            Text("2160p (4K)").tag(2160.0)
        }
    }

    private func chooseLocalVLMModel() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Local VLM Model")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        let currentURL = URL(fileURLWithPath: model.chapterVLMModelPath)
        let lmRoot = ChapterAnalysisEngine.defaultLMStudioModelsDirectory
        if FileManager.default.fileExists(atPath: currentURL.deletingLastPathComponent().path) {
            panel.directoryURL = currentURL.deletingLastPathComponent()
        } else if FileManager.default.fileExists(atPath: lmRoot.path) {
            panel.directoryURL = lmRoot
        }
        if panel.runModal() == .OK, let selected = panel.url {
            model.chapterVLMModelPath = selected.path
            model.chapterVLMModelName = ChapterAnalysisEngine.inferVLMModelName(fromPath: selected.path)
            localLMStudioModels = ChapterAnalysisEngine.discoverLocalLMStudioModels()
        }
    }

    private func refreshAnalysisCacheStats() async {
        let stats = await AnalysisDiskCache.summaryStats()
        let totalItems = stats.chapters + stats.tags + stats.introOutro
        let sizeText = ByteCountFormatter.string(fromByteCount: stats.bytes, countStyle: .file)
        await MainActor.run {
            analysisCacheHasEntries = totalItems > 0 || stats.bytes > 0
            analysisCacheSummary = totalItems > 0
                ? String(localized: "\(totalItems) cached items · \(sizeText)")
                : String(localized: "Empty")
        }
    }

    private func numberBinding(_ key: String, default value: Double) -> Binding<Double> {
        Binding(get: { model.number(key) ?? value }, set: {
            model.command(["set", key, String($0)])
            if key == "sub-scale" { model.applySubtitleAppearance() }
            model.telemetry.flush()
        })
    }
}

/// Top-level sidebar groups for semantic settings navigation.
enum PlayerSettingsGroup: String, CaseIterable, Identifiable {
    case playbackAndMedia
    case aiAndIntelligence
    case systemAndFiles

    var id: Self { self }

    var title: String {
        switch self {
        case .playbackAndMedia: String(localized: "Playback & Media")
        case .aiAndIntelligence: String(localized: "AI & Intelligence")
        case .systemAndFiles: String(localized: "System & Files")
        }
    }

    var pages: [PlayerSettingsPage] {
        switch self {
        case .playbackAndMedia: [.general, .playback, .video, .audio, .subtitles]
        case .aiAndIntelligence: [.enhancement, .analysis]
        case .systemAndFiles: [.controls, .storage, .network]
        }
    }
}

/// Search is category navigation; terms cover localized labels and common aliases.
enum PlayerSettingsPage: String, CaseIterable, Identifiable {
    case general, playback, video, audio, subtitles, enhancement, analysis, controls, storage, network
    var id: Self { self }
    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .playback: String(localized: "Playback")
        case .video: String(localized: "Video & Picture")
        case .audio: String(localized: "Audio")
        case .subtitles: String(localized: "Subtitles")
        case .enhancement: String(localized: "AI Enhancement")
        case .analysis: String(localized: "Smart Analysis")
        case .controls: String(localized: "Controls")
        case .storage: String(localized: "Library & Storage")
        case .network: String(localized: "Network")
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .playback: "play.rectangle"
        case .video: "tv"
        case .audio: "speaker.wave.3"
        case .subtitles: "captions.bubble"
        case .enhancement: "sparkles"
        case .analysis: "wand.and.stars"
        case .controls: "keyboard"
        case .storage: "folder.badge.gearshape"
        case .network: "network"
        }
    }
    var tint: Color {
        switch self {
        case .general: .blue
        case .playback: .indigo
        case .video: .purple
        case .audio: .pink
        case .subtitles: .teal
        case .enhancement: .orange
        case .analysis: .mint
        case .controls: .cyan
        case .storage: .gray
        case .network: .blue
        }
    }
    func matches(_ query: String) -> Bool {
        PlayerSettingsDestination.results(for: query).contains { $0.page == self }
    }
}

struct PlayerSettingsDestination: Identifiable {
    let page: PlayerSettingsPage
    let section: String?
    var terms: [String] = []
    var id: String { section.map { page.rawValue + "." + $0 } ?? page.rawValue }
    var title: String { section.map { String(localized: String.LocalizationValue($0)) } ?? page.title }

    static let sections: [Self] = [
        // General
        .init(page: .general, section: "Appearance & HUD", terms: [
            "Controls Theme", "Dark Glass", "Adaptive to Video", "System Theme",
            "Show Live Video Information", "Show Timeline Hover Preview",
            "Automatically Hide Playback Controls", "Hide controls after",
            "appearance theme hud glass 外观 外觀 主题 主題 预览 預覽 自动隐藏 自動隱藏 信息 資訊"
        ]),
        .init(page: .general, section: "Window & Mini Player", terms: [
            "Float on Top", "Picture-in-Picture & Mini Player", "Picture-in-Picture Mode",
            "Floating Mini Player", "macOS System Picture-in-Picture", "Always on Top",
            "Show on All Desktops", "PiP",
            "window 窗口 視窗 置顶 置頂 mini 迷你 小窗 floating 悬浮 浮動 画中画 畫中畫"
        ]),

        // Playback
        .init(page: .playback, section: "Resume & Behavior", terms: [
            "Resume Videos Where You Left Off", "Remember Speed, Audio & Subtitles per File",
            "Add Media from the Same Folder", "Repeat", "Current Video", "Play Queue", "A-B Loop",
            "resume 续播 續播 记忆 記憶 轨道 軌道 循环 循環 播放 自动添加 自動加入"
        ]),
        .init(page: .playback, section: "Play Queue", terms: [
            "Sort", "Custom / Added Order", "Filename", "Date Created · Oldest First",
            "Show Covers and File Sizes",
            "playlist queue 播放列表 播放清單 队列 佇列 sort 排序 封面"
        ]),
        .init(page: .playback, section: "Preferred Track Languages", terms: [
            "Preferred Audio Languages", "Preferred Subtitle Languages",
            "language track 语言 語言 音轨 音軌 字幕 首选 偏好"
        ]),

        // Video & Picture
        .init(page: .video, section: "Decoder & Renderer", terms: [
            "Hardware Decoding", "VideoToolbox", "Debanding", "HDR", "EDR",
            "hardware software decoder renderer 解码 解碼 软解 軟解 硬解 渲染 去色带 去色帶"
        ]),
        .init(page: .video, section: "Picture & Color", terms: [
            "HDR", "EDR", "ICC", "Color Profile", "Output Color Gamut", "Display P3", "Rec. 709", "BT.2020",
            "Rotation", "Aspect Ratio", "Zoom", "Crop", "Video Looks",
            "rotation 旋转 旋轉 色彩 颜色 顏色 色域 color aspect ratio 画面 畫面 比例 滤镜 濾鏡"
        ]),

        // Audio
        .init(page: .audio, section: "Track & AV Sync", terms: [
            "Audio", "Audio Track", "Audio delay", "AV Sync Calibrator", "Bluetooth", "Metronome",
            "audio sound 音频 音訊 音轨 音軌 delay 延迟 延遲 同步 校准 校準 蓝牙 藍牙"
        ]),
        .init(page: .audio, section: "Audio Output", terms: [
            "Audio Device", "Exclusive Mode", "Passthrough", "SPDIF", "HDMI", "AC3", "DTS", "EAC3", "TrueHD",
            "output device passthrough 输出 輸出 设备 裝置 源码 直通 透传 透傳"
        ]),
        .init(page: .audio, section: "Audio Enhancement", terms: [
            "Audio Enhancement", "Native Spatial Audio", "AVFoundation", "5.1", "7.1", "Atmos",
            "Cinema", "Dialogue", "Night Mode", "Loudness", "Denoise", "Spatial", "Bass", "Treble", "Equalizer",
            "音频增强 音訊增強 空间音频 空間音訊 多声道 多聲道 人声 人聲 响度 響度 夜间 夜間 降噪 声场 聲場 低音 高音 均衡器"
        ]),

        // Subtitles
        .init(page: .subtitles, section: "Tracks & Bilingual", terms: [
            "Primary Subtitles", "Second Subtitles", "Automatically Load Matching External Subtitles",
            "Load Subtitles…", "Load Second Subtitles…", "Search Online…", "Copy Current Subtitle",
            "subtitle 字幕 双语 雙語 external 外挂 外掛 在线 線上 搜索 搜尋 复制 複製"
        ]),
        .init(page: .subtitles, section: "Layout & Appearance", terms: [
            "Subtitle Font", "Subtitle Size", "Subtitle Color", "ASS", "Bilingual Subtitle Spacing",
            "font 字体 字型 大小 颜色 顏色 样式 樣式 间距 間距 位置"
        ]),
        .init(page: .subtitles, section: "Timing & Live Captions", terms: [
            "Subtitle delay", "Second subtitle delay", "Subtitle scale", "Speech Language",
            "Live Translation", "Apple Speech", "Download Apple Speech Model", "Restart Live Captions",
            "Reset Timing & Subtitle Style",
            "speech 语音 語音 live 实时 即時 翻译 翻譯 delay 延迟 延遲 缩放 縮放"
        ]),

        // AI Enhancement
        .init(page: .enhancement, section: "Enhancement", terms: [
            "Super Resolution", "Interpolation", "Smart Auto-Profile", "Content Type", "Anime", "Live-Action",
            "FSRCNNX", "MetalFX", "Anime Neural", "RIFE", "Apple Optical Flow", "Target FPS", "Auto 2×",
            "Dynamic Performance Adjustment", "Split-Screen",
            "超分 超解析度 插帧 超帧 補幀 补帧 动态调节 動態調節 分屏 对比 對比 动漫 動畫 实拍 實拍"
        ]),
        .init(page: .enhancement, section: "Automatic Activation Limits", terms: [
            "Dynamic Upscaling Factor", "Start SR above display scale", "SR maximum source height",
            "Interpolate sources up to", "Interpolation maximum source height",
            "Auto-Downsample Low Effective Resolution / FPS", "Anime Adaptive Decimation",
            "Anime DRBA Mode", "DRBA", "Reset Activation Limits",
            "动画抽帧 動畫抽幀 律表 threshold 阈值 門檻 分辨率 解析度 降采样 降取樣"
        ]),

        // Smart Analysis
        .init(page: .analysis, section: "Intro & Outro", terms: [
            "Detect Intro & Outro", "Automatically Skip Intro", "Automatically Skip Outro",
            "intro outro skip 片头 片尾 跳过 片頭 跳過"
        ]),
        .init(page: .analysis, section: "Chapters & Tags", terms: [
            "Automatically Detect Missing Chapters", "Analysis Accuracy", "Output Language",
            "Analysis Engine", "Apple Intelligence", "Foundation Models", "Recommended Tags",
            "chapter summary tag accuracy language 章节 识别 主题 概括 标签 推荐 精确度 语言 章節 識別 主題 標籤 推薦 精確度 語言"
        ]),
        .init(page: .analysis, section: "Local VLM", terms: [
            "Local VLM API URL", "VLM Model Name", "LM Studio", "Ollama", "llama-server",
            "Choose Model Folder / File…",
            "vlm model 模型 本地"
        ]),
        .init(page: .analysis, section: "Online Movie Information", terms: [
            "TMDB", "API Key", "Online Movie Information", "Poster", "Metadata", "NFO",
            "movie 电影 電影 海报 海報 元数据 中繼資料 刮削 在线 線上"
        ]),
        .init(page: .analysis, section: "Analysis Cache", terms: [
            "Analysis Cache", "Clear Analysis Cache",
            "cache 缓存 快取 清理 清除"
        ]),

        // Controls
        .init(page: .controls, section: "Mouse & Seek", terms: [
            "Double-click video", "Toggle Full Screen", "Play / Pause",
            "← / → and transport buttons", "⇧← / ⇧→", "↑ / ↓ volume step",
            "mouse double click seek 鼠标 滑鼠 双击 雙擊 快进 快退 快進 快轉 音量 volume"
        ]),
        .init(page: .controls, section: "Custom Quick Shortcuts", terms: [
            "Custom Quick Shortcuts", "Reset Shortcuts",
            "custom shortcut 自定义 自訂 快捷键 快捷鍵"
        ]),
        .init(page: .controls, section: "Keyboard Shortcuts", terms: [
            "Play / Pause", "Previous / Next Frame", "Previous / Next Video", "Full Screen",
            "Mini Player / Restore", "Float on Top", "Play Queue", "Enhancement Panel",
            "Toggle Enhancements", "Video Information", "Mute / Normal Speed", "Subtitle Delay",
            "Copy Current Subtitle", "Screenshot / Subtitles", "Save Image", "Save Image As",
            "Add Time Marker", "Settings",
            "快捷键 快捷鍵 keyboard shortcut frame 逐帧 逐格"
        ]),

        // Library & Storage
        .init(page: .storage, section: "File Browser", terms: [
            "Default Folder", "Choose Default Folder…", "Clear Default Folder",
            "Include Default Folder in Spotlight", "Refresh Spotlight Index",
            "folder 目录 目錄 默认 預設 聚焦 Spotlight 文件 檔案 媒体库 媒體庫"
        ]),
        .init(page: .storage, section: "Screenshots", terms: [
            "Save images to", "Choose Screenshot Folder…", "Export HDR Image", "10-bit HEIC", "16-bit PNG", "BT.2100",
            "screenshot 截图 截圖 image 图片 圖片 hdr 保存 儲存"
        ]),
        .init(page: .storage, section: "History & Caches", terms: [
            "Recent videos", "Clear Recent Videos & Saved Positions",
            "Thumbnail Cache", "Clear Cache", "Background Performance", "Energy Saving",
            "history 历史 歷史 记录 紀錄 缩略图 縮圖 缓存 快取 清理 后台 背景 性能 效能 节能 節能"
        ]),

        // Network
        .init(page: .network, section: nil, terms: [
            "WebDAV", "OneDrive", "SMB", "Server", "Account", "Cache",
            "network 网络 網路 服务器 伺服器 网盘 雲端 账号 帳號 缓存 快取"
        ])
    ]

    static func sections(for page: PlayerSettingsPage) -> [Self] {
        sections.filter { $0.page == page && $0.section != nil }
    }

    static func find(_ id: String?) -> Self? {
        guard let id else { return nil }
        if let section = sections.first(where: { $0.id == id }) { return section }
        return PlayerSettingsPage(rawValue: id).map { Self(page: $0, section: nil) }
    }

    static func results(for query: String) -> [Self] {
        let tokens = query.split(whereSeparator: { $0.isWhitespace })
        guard !tokens.isEmpty else { return PlayerSettingsPage.allCases.map { Self(page: $0, section: nil) } }
        return sections.filter { destination in
            let labels = destination.terms.flatMap { [$0, String(localized: String.LocalizationValue($0))] }
            let haystack = ([destination.page.rawValue, destination.page.title, destination.section ?? "", destination.title] + labels).joined(separator: " ")
            return tokens.allSatisfy { haystack.localizedStandardContains(String($0)) }
        }
    }
}

struct AudioEnhancementSettings: View {
    @ObservedObject var model: PlayerModel

    private var presetBinding: Binding<String> {
        Binding(
            get: { model.audioPreset },
            set: { model.applyAudioPreset($0) }
        )
    }

    var body: some View {
        Picker("Native Spatial Audio", selection: $model.nativeSpatialAudioMode) {
            Text("Multichannel (5.1 / 7.1 / Atmos)").tag("multichannel")
            Text("All Audio (Stereo + Multichannel)").tag("all")
            Text("Off (CoreAudio)").tag("off")
        }
        .disabled(model.systemHDRActive)
        Text("Uses macOS AVFoundation Spatial Audio to pass discrete 5.1 / 7.1 / Atmos channels directly to AirPods Head Tracking and MacBook speakers without stereo downmixing.")
            .font(.caption).foregroundStyle(.secondary)

        Toggle("Enable Audio Enhancement", isOn: $model.audioEnhanceEnabled)
            .disabled(!model.master || model.systemHDRActive)

        Picker("Audio Preset", selection: presetBinding) {
            Text("Off").tag("off")
            Text("Cinema").tag("cinema")
            Text("Dialogue").tag("dialogue")
            Text("Night").tag("night")
            Text("Music").tag("music")
            Text("Custom").tag("custom")
        }
        .pickerStyle(.segmented)
        .disabled(!model.master || !model.audioEnhanceEnabled || model.systemHDRActive)

        Group {
            Toggle("Dynamic Loudness Normalization", isOn: Binding(
                get: { model.audioLoudnessNorm },
                set: { model.audioLoudnessNorm = $0; if model.audioPreset != "custom" { model.audioPreset = "custom" } }
            ))
            Toggle("Night Mode Compression (DRC)", isOn: Binding(
                get: { model.audioNightMode },
                set: { model.audioNightMode = $0; if model.audioPreset != "custom" { model.audioPreset = "custom" } }
            ))
            Toggle("FFT Background Denoise", isOn: Binding(
                get: { model.audioDenoise },
                set: { model.audioDenoise = $0; if model.audioPreset != "custom" { model.audioPreset = "custom" } }
            ))

            LabeledContent("Voice Clarity", value: String(format: "%.0f%%", model.audioVoiceClarity * 100))
            Slider(value: Binding(
                get: { model.audioVoiceClarity },
                set: { model.audioVoiceClarity = $0; if model.audioPreset != "custom" { model.audioPreset = "custom" } }
            ), in: 0...1, step: 0.05)

            LabeledContent("Spatial Soundstage Width", value: String(format: "%.0f%%", model.audioSpatialWidth * 100))
            Slider(value: Binding(
                get: { model.audioSpatialWidth },
                set: { model.audioSpatialWidth = $0; if model.audioPreset != "custom" { model.audioPreset = "custom" } }
            ), in: 0...1, step: 0.05)

            Picker("Spatial Output Adaptation", selection: $model.audioSpatialMode) {
                Text("Auto (\(model.resolvedSpatialTarget == "headphone" ? "Headphones" : "Speakers"))").tag("auto")
                Text("Headphones (Crossfeed)").tag("headphone")
                Text("Speakers").tag("speaker")
            }

            LabeledContent("Bass Boost", value: String(format: "%+.1f dB", model.audioBassBoost))
            Slider(value: Binding(
                get: { model.audioBassBoost },
                set: { model.audioBassBoost = $0; if model.audioPreset != "custom" { model.audioPreset = "custom" } }
            ), in: -6...6, step: 0.5)

            LabeledContent("Treble Clarity", value: String(format: "%+.1f dB", model.audioTrebleBoost))
            Slider(value: Binding(
                get: { model.audioTrebleBoost },
                set: { model.audioTrebleBoost = $0; if model.audioPreset != "custom" { model.audioPreset = "custom" } }
            ), in: -6...6, step: 0.5)
        }
        .disabled(!model.master || !model.audioEnhanceEnabled || model.systemHDRActive)

        HStack {
            Text("Status: \(model.audioEnhanceStatus)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Reset Audio Enhancement") {
                model.resetAudioEnhancement()
            }
            .controlSize(.small)
        }
    }
}

private struct AudioSyncCalibratorTrigger: View {
    @ObservedObject var model: PlayerModel
    @State private var showCalibrator = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button("AV Sync Calibrator…", systemImage: "metronome") {
                showCalibrator = true
            }
            Text("Flash-and-click beat tool for Bluetooth headphones and speakers. Saved automatically per audio output device.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .sheet(isPresented: $showCalibrator) {
            AudioSyncCalibratorSheet(model: model)
        }
    }
}

@MainActor
private final class BeatClickSynthesizer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let clickBuffer: AVAudioPCMBuffer?
    private var running = false

    init() {
        let sampleRate = 48_000.0
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)
        let frameCount = AVAudioFrameCount(sampleRate * 0.022)
        if let format, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) {
            buffer.frameLength = frameCount
            if let data = buffer.floatChannelData?[0] {
                let freq = 1000.0
                let count = Int(frameCount)
                let fade = max(1, count / 8)
                for i in 0..<count {
                    let t = Double(i) / sampleRate
                    var env = 1.0
                    if i < fade {
                        env = Double(i) / Double(fade)
                    } else if i > count - fade {
                        env = Double(count - i) / Double(fade)
                    }
                    data[i] = Float(sin(2.0 * .pi * freq * t) * env * 0.45)
                }
            }
            self.clickBuffer = buffer
        } else {
            self.clickBuffer = nil
        }
        engine.attach(player)
        if let format = clickBuffer?.format {
            engine.connect(player, to: engine.mainMixerNode, format: format)
        }
    }

    func start() {
        guard !running else { return }
        do {
            try engine.start()
            player.play()
            running = true
        } catch {
            running = false
        }
    }

    func playClick() {
        guard running, let clickBuffer else { return }
        player.scheduleBuffer(clickBuffer, at: nil, options: .interrupts, completionHandler: nil)
    }

    func stop() {
        guard running else { return }
        player.stop()
        engine.stop()
        running = false
    }
}

private struct AudioSyncCalibratorSheet: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @State private var delaySeconds: Double = 0
    @State private var running = true
    @State private var epoch = ProcessInfo.processInfo.systemUptime
    @State private var synthesizer = BeatClickSynthesizer()

    private let period: Double = 1.0

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Label("AV Sync Calibrator", systemImage: "metronome")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

            Text("Adjust until the click sound lines up with the center flash. Negative values compensate for Bluetooth headphone latency.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            TimelineView(.animation(paused: !running)) { context in
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = max(0, now - epoch)
                let phase = elapsed.truncatingRemainder(dividingBy: period) / period
                let distanceToBeat = min(phase, 1.0 - phase)
                let flashIntensity = running ? max(0.0, 1.0 - distanceToBeat / 0.07) : 0.0
                let sweep = sin(phase * 2.0 * .pi) // crosses 0 at phase = 0 (and 0.5)

                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(0.14 + 0.78 * flashIntensity))
                            .frame(width: 64, height: 64)
                            .scaleEffect(1.0 + 0.18 * flashIntensity)
                        Circle()
                            .strokeBorder(Color.accentColor.opacity(0.45 + 0.55 * flashIntensity), lineWidth: 2)
                            .frame(width: 64, height: 64)
                        Image(systemName: "bolt.fill")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(flashIntensity > 0.35 ? .white : .accentColor)
                    }

                    GeometryReader { geo in
                        let width = geo.size.width
                        let centerX = width / 2
                        let xPos = centerX + CGFloat(sweep) * (width * 0.42)
                        ZStack {
                            Capsule()
                                .fill(Color.secondary.opacity(0.2))
                                .frame(height: 6)
                            Rectangle()
                                .fill(Color.accentColor.opacity(0.8))
                                .frame(width: 2, height: 18)
                                .position(x: centerX, y: geo.size.height / 2)
                            Circle()
                                .fill(flashIntensity > 0.25 ? Color.accentColor : Color.primary)
                                .frame(width: 14, height: 14)
                                .position(x: xPos, y: geo.size.height / 2)
                        }
                    }
                    .frame(height: 24)
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 14)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            VStack(spacing: 8) {
                HStack {
                    Text("Audio Delay")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text(String(format: "%+.0f ms (%+.2f s)", delaySeconds * 1000, delaySeconds))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.primary)
                }

                Slider(
                    value: Binding(
                        get: { delaySeconds },
                        set: { applyDelay($0) }
                    ),
                    in: -1.5...1.5,
                    step: 0.01
                )

                HStack(spacing: 8) {
                    Button("-50 ms") { applyDelay(delaySeconds - 0.05) }
                    Button("-10 ms") { applyDelay(delaySeconds - 0.01) }
                    Button("Reset 0") { applyDelay(0) }
                    Button("+10 ms") { applyDelay(delaySeconds + 0.01) }
                    Button("+50 ms") { applyDelay(delaySeconds + 0.05) }
                }
                .controlSize(.small)
            }

            HStack {
                Toggle("Play Beat Click", isOn: $running)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Spacer()
                Text("Saved for current output device")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            delaySeconds = model.number("audio-delay") ?? 0
            epoch = ProcessInfo.processInfo.systemUptime
            synthesizer.start()
        }
        .onDisappear {
            synthesizer.stop()
        }
        .task(id: running) {
            guard running else { return }
            synthesizer.start()
            while !Task.isCancelled && running {
                let now = ProcessInfo.processInfo.systemUptime
                let currentDelay = delaySeconds
                // Next beat index k where epoch + k * period + currentDelay > now
                let k = floor((now - epoch - currentDelay) / period) + 1.0
                let targetTime = epoch + k * period + currentDelay
                let waitSeconds = max(0.002, targetTime - now)
                let waitNs = UInt64(waitSeconds * 1_000_000_000)
                try? await Task.sleep(nanoseconds: waitNs)
                guard !Task.isCancelled && running else { break }
                synthesizer.playClick()
            }
        }
    }

    private func applyDelay(_ raw: Double) {
        let clamped = min(1.5, max(-1.5, (raw * 1000).rounded() / 1000))
        delaySeconds = clamped
        model.setAudioDelay(clamped)
    }
}
