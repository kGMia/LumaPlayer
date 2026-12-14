// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVKit

/// Subtle macOS haptic feedback for timeline chapter/marker snapping and split-wipe alignment.
enum PlayerHaptics {
    @MainActor static func alignment() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
    }
    @MainActor static func generic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
    }
}

/// Native macOS AirPlay & system audio output route picker.
struct AirPlayRoutePicker: NSViewRepresentable {
    var player: AVPlayer?
    @Environment(\.colorScheme) private var colorScheme
    private func applyAppearance(to view: AVRoutePickerView) {
        let isLight = (colorScheme == .light)
        view.appearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
        let normalColor: NSColor = isLight ? NSColor.black.withAlphaComponent(0.85) : NSColor.white.withAlphaComponent(0.92)
        let activeColor: NSColor = NSColor.controlAccentColor
        view.setRoutePickerButtonColor(normalColor, for: .normal)
        view.setRoutePickerButtonColor(normalColor, for: .normalHighlighted)
        view.setRoutePickerButtonColor(activeColor, for: .active)
        view.setRoutePickerButtonColor(activeColor, for: .activeHighlighted)
    }
    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.isRoutePickerButtonBordered = false
        view.player = player
        applyAppearance(to: view)
        return view
    }
    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        if nsView.player !== player { nsView.player = player }
        applyAppearance(to: nsView)
    }
}

/// Local transitions only: video geometry and telemetry polling must never animate.
struct PlayerSymbol: View {
    let name: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        if reduceMotion { Image(systemName: name) }
        else {
            Image(systemName: name)
                .contentTransition(.symbolEffect(.replace))
        }
    }
}

/// Use the system glass renderer; respect the system's transparency preference.
/// Do not attach `.interactive()` to the container background itself, otherwise clicking the
/// transport panel or dragging sliders triggers a container-wide press state that recolors child controls.
struct PlaybackGlass: ViewModifier {
    var cornerRadius: CGFloat = 24
    var scrimStrength: Double = 1
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if opaque || contrast == .increased {
            content.background(Color(nsColor: .windowBackgroundColor), in: shape)
        } else {
            let scrim = colorScheme == .light ? Color.white.opacity(0.18 * scrimStrength) : Color.black.opacity(0.28 * scrimStrength)
            content.background {
                shape
                    .fill(scrim)
                    .glassEffect(.regular, in: shape)
            }
        }
    }
}

/// Top-right transient Liquid Glass OSD toast for volume, speed, mute, frame step, and enhancement changes.
struct OSDToastView: View {
    let osd: PlayerOSDState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 8) {
            if !osd.symbol.isEmpty {
                PlayerSymbol(name: osd.symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            Text(osd.text)
                .contentTransition(.numericText())
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .modifier(PlaybackGlass(cornerRadius: 18))
        .opacity(osd.visible && !osd.text.isEmpty ? 1 : 0)
        .scaleEffect(reduceMotion || (osd.visible && !osd.text.isEmpty) ? 1.0 : 0.94)
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: osd.visible)
        .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: osd.text)
        .allowsHitTesting(false)
        .accessibilityHidden(!osd.visible)
    }
}

/// Floating Liquid Glass action pill shown when playback enters a detected intro or outro segment.
struct SkipSegmentPill: View {
    let segment: MediaSkipSegment
    let advancesToNext: Bool
    let onSkip: () -> Void
    let onDismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var actionTitle: LocalizedStringKey {
        if segment.kind == .intro { return "Skip Intro" }
        return advancesToNext ? "Next Episode" : "Skip Outro"
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onSkip) {
                HStack(spacing: 7) {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 12, weight: .semibold))
                    Text(actionTitle)
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.primary)
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider()
                .frame(height: 14)
                .opacity(0.3)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .accessibilityLabel("Dismiss")
        }
        .modifier(PlaybackGlass(cornerRadius: 18))
        .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .trailing)))
    }
}

/// Adaptive semantic icon/label button style with touch-friendly hit target.
private struct TransportButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: 32, minHeight: 34)
            .foregroundStyle(.primary)
            .opacity(configuration.isPressed ? 0.65 : 1.0)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.92 : 1)
            .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

/// Minimalist QuickTime-style clean white capsule slider used for volume control.
struct CleanWhiteVolumeBar: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    @State private var isHovering = false
    @State private var isDragging = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var normalized: CGFloat {
        let span = max(0.0001, range.upperBound - range.lowerBound)
        return CGFloat(min(1, max(0, (value - range.lowerBound) / span)))
    }

    var body: some View {
        GeometryReader { proxy in
            let w = max(1, proxy.size.width)
            let h = proxy.size.height
            let barH: CGFloat = (isHovering || isDragging) ? 6 : 4
            let fillW = max(barH, w * normalized)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(.primary.opacity(0.20))
                    .frame(height: barH)
                Capsule(style: .continuous)
                    .fill(.primary.opacity(0.9))
                    .frame(width: normalized > 0.001 ? fillW : 0, height: barH)
                if isHovering || isDragging {
                    Circle()
                        .fill(.primary)
                        .frame(width: 10, height: 10)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .offset(x: min(max(0, w * normalized - 5), max(0, w - 10)))
                }
            }
            .frame(width: w, height: h)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    if !isHovering { isHovering = true }
                case .ended:
                    if isHovering { isHovering = false }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging { isDragging = true }
                        let ratio = min(1, max(0, Double(gesture.location.x / w)))
                        value = range.lowerBound + ratio * (range.upperBound - range.lowerBound)
                    }
                    .onEnded { _ in
                        isDragging = false
                    }
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering || isDragging)
            .accessibilityElement()
            .accessibilityValue("\(Int(value.rounded())) percent")
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 5.0 : -5.0
                value = min(range.upperBound, max(range.lowerBound, value + step))
            }
        }
        .frame(width: 76, height: 28)
    }
}

private struct PlaybackSpeedMenu: View {
    @ObservedObject var model: PlayerModel
    static let presets: [Double] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
    var body: some View {
        Menu {
            if abs(model.speed - 1.0) >= 0.01 {
                Button {
                    model.setSpeed(1.0)
                } label: {
                    Label("Normal Speed (1×)", systemImage: "arrow.counterclockwise")
                }
                Divider()
            }
            ForEach(Self.presets, id: \.self) { value in
                Button {
                    model.setSpeed(value)
                } label: {
                    if abs(model.speed - value) < 0.01 {
                        Label("\(value.formatted())×", systemImage: "checkmark")
                    } else {
                        Text("\(value.formatted())×")
                    }
                }
            }
        } label: {
            Text("\(model.speed.formatted())×")
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .frame(width: 52, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("Playback speed")
    }
}

/// Shared navigation content keeps chapters and user bookmarks together.
struct TimelineNavigationMenu: View {
    @ObservedObject var model: PlayerModel
    var body: some View {
        Menu {
            let chapterList = model.effectiveChapters
            if !model.skipSegments.isEmpty {
                Section("Intro & Outro") {
                    ForEach(model.skipSegments) { seg in
                        Button {
                            model.seek(seg.end)
                        } label: {
                            let label = seg.kind == .intro ? String(localized: "Skip Intro") : String(localized: "Skip Outro")
                            Label("\(label) (\(FrameActions.timestamp(seg.start))–\(FrameActions.timestamp(seg.end)))", systemImage: "forward.end.fill")
                        }
                    }
                }
            }
            Section(model.chapters.isEmpty && !model.generatedChapters.isEmpty ? "Detected Chapters" : "Chapters") {
                Button(model.chapterAnalysisBusy ? "Analyzing Chapters…" : (model.chapterSummaries.isEmpty ? "Detect Chapters & Summarize" : "Re-analyze Chapters & Themes"),
                       systemImage: "sparkles") {
                    model.analyzeChapters(force: true, preserveCurrentBoundaries: !chapterList.isEmpty)
                }
                .disabled(!model.loaded || !model.hasMotionVideo || model.chapterAnalysisBusy || !model.path.hasPrefix("/"))
                Button("Split Chapter Here", systemImage: "scissors") { model.splitChapterAtCurrentPosition() }
                    .disabled(!model.loaded || !model.hasMotionVideo || model.chapterAnalysisBusy)
                if !model.chapterAnalysisStatus.isEmpty {
                    Text(model.chapterAnalysisStatus)
                }
                ForEach(chapterList) { chapter in
                    Button { model.seek(chapter.time) } label: {
                        let summary = model.chapterSummary(for: chapter.id)
                        let displayTitle = (summary != nil && !summary!.isEmpty && !chapter.title.contains(summary!))
                            ? "\(chapter.title) · \(summary!)"
                            : chapter.title
                        Label("\(FrameActions.timestamp(chapter.time)) · \(displayTitle)", systemImage: "text.book.closed")
                    }
                }
            }
            Section("Markers") {
                Button("Add Marker Here", systemImage: "bookmark.badge.plus") { model.frameActions.addMarker() }
                    .disabled(!model.loaded)
                ForEach(model.markers) { marker in
                    Button { model.seek(marker.time) } label: {
                        Label("\(FrameActions.timestamp(marker.time)) · \(marker.title)", systemImage: "bookmark.fill")
                    }
                }
            }
            if chapterList.isEmpty && model.markers.isEmpty && model.skipSegments.isEmpty { Text("No chapters or markers") }
        } label: { Label("Chapters & Markers", systemImage: "bookmark") }
    }
}

/// Streamlined playback options menu; omits controls that already have dedicated buttons on the transport bar.
private struct PlaybackOptionsMenu: View {
    var compact = false
    @Environment(\.openSettings) private var openSettings
    @ObservedObject var model: PlayerModel
    private var currentAudioDelay: Double { model.number("audio-delay") ?? 0 }
    private var currentSubDelay: Double { model.number("sub-delay") ?? 0 }
    var body: some View {
        Menu {
            TimelineNavigationMenu(model: model)
            ABLoopMenu(model: model)
            if compact {
                Menu {
                    if abs(model.speed - 1.0) >= 0.01 {
                        Button("Normal Speed (1×)", systemImage: "arrow.counterclockwise") {
                            model.setSpeed(1.0)
                        }
                        Divider()
                    }
                    ForEach(PlaybackSpeedMenu.presets, id: \.self) { speed in
                        Button("\(speed.formatted())×", systemImage: abs(model.speed - speed) < 0.01 ? "checkmark" : "speedometer") {
                            model.setSpeed(speed)
                        }
                    }
                } label: { Label("Playback Speed", systemImage: "speedometer") }
                Menu {
                    Toggle("Summary Card", isOn: $model.showSummaryCard)
                    Toggle("Video Information", isOn: $model.showVideoInfo)
                } label: { Label("Video Information", systemImage: model.hasAnyHUDCard ? "info.circle.fill" : "info.circle") }
                Button("Mini Player", systemImage: "pip.enter") { model.toggleMiniPlayer() }
                    .disabled(model.windowTransition)
                Menu {
                    ForEach([0, 25, 50, 75, 100], id: \.self) { volume in
                        Button("\(volume)%") { model.setVolume(Double(volume), showOSD: true) }
                    }
                } label: { Label("Volume", systemImage: "speaker.wave.2") }
            }

            Picker(selection: $model.repeatMode) {
                Text("Off").tag("off")
                Text("Current Video").tag("file")
                Text("Play Queue").tag("queue")
            } label: {
                Label("Repeat", systemImage: "repeat")
            }

            Divider()

            Menu {
                Picker("Audio Track", selection: Binding(get: { model.audioID }, set: { model.selectTrack("aid", $0) })) {
                    Text("None").tag("no")
                    ForEach(model.audioTracks) { Text($0.title).tag(String($0.id)) }
                }
                Menu {
                    Text(String(format: "%+.0f ms", currentAudioDelay * 1000))
                    Divider()
                    Button("−100 ms") { model.setAudioDelay(currentAudioDelay - 0.1) }
                    Button("−50 ms") { model.setAudioDelay(currentAudioDelay - 0.05) }
                    Button("Reset (0 ms)") { model.setAudioDelay(0) }
                        .disabled(abs(currentAudioDelay) < 0.001)
                    Button("+50 ms") { model.setAudioDelay(currentAudioDelay + 0.05) }
                    Button("+100 ms") { model.setAudioDelay(currentAudioDelay + 0.1) }
                } label: {
                    Label("Audio Delay", systemImage: "metronome")
                }
                .disabled(!model.loaded)
                if !model.systemHDRActive {
                    Divider()
                    Picker("Audio Preset", selection: Binding(
                        get: { model.audioPreset },
                        set: { model.applyAudioPreset($0) }
                    )) {
                        Text("Off").tag("off")
                        Text("Cinema").tag("cinema")
                        Text("Dialogue").tag("dialogue")
                        Text("Night").tag("night")
                        Text("Music").tag("music")
                        Text("Custom").tag("custom")
                    }
                    Picker("Native Spatial Audio", selection: $model.nativeSpatialAudioMode) {
                        Text("Multichannel").tag("multichannel")
                        Text("All Audio").tag("all")
                        Text("Off").tag("off")
                    }
                }
            } label: {
                Label("Audio", systemImage: "speaker.wave.3")
            }

            Menu {
                Picker("Primary Subtitles", selection: Binding(get: { !model.systemHDRActive && model.liveCaptionPlacement == "bottom" ? "live" : model.subtitleID }, set: { model.selectSubtitle($0, secondary: false) })) {
                    Text("Off").tag("no")
                    Label("Live Captions · Apple Speech", systemImage: "waveform").tag("live").disabled(model.systemHDRActive)
                    ForEach(model.subtitles) { Text($0.title).tag(String($0.id)) }
                }
                Picker(model.secondarySubtitlePosition == "below" ? String(localized: "Second Subtitles · Below") : String(localized: "Second Subtitles · Top"), selection: Binding(get: { !model.systemHDRActive && model.liveCaptionPlacement == "top" ? "live" : model.secondarySubtitleID }, set: { model.selectSubtitle($0, secondary: true) })) {
                    Text("Off").tag("no")
                    Label("Live Captions · Apple Speech", systemImage: "waveform").tag("live").disabled(model.systemHDRActive)
                    ForEach(model.subtitles) { Text($0.title).tag(String($0.id)) }
                }
                Picker("Second Subtitle Position", selection: $model.secondarySubtitlePosition) {
                    Text("Below Primary Subtitles").tag("below")
                    Text("Top of Video").tag("top")
                }
                if model.secondarySubtitlePosition == "below" {
                    Picker("Bilingual Subtitle Spacing", selection: $model.bilingualSubtitleSpacing) {
                        Text("Compact").tag("compact")
                        Text("Standard").tag("standard")
                    }
                }
                Divider()
                Menu {
                    Text(String(format: "%+.1f s", currentSubDelay))
                    Divider()
                    Button("Earlier −0.1 s (Z)") { model.stepSubtitleDelay(later: false) }
                    Button("Later +0.1 s (X)") { model.stepSubtitleDelay(later: true) }
                    Button("Reset Delay (0 s)") {
                        model.command(["set", "sub-delay", "0"])
                        model.osd.show(String(localized: "Subtitle Delay 0.0 s"), symbol: "captions.bubble")
                    }
                    .disabled(abs(currentSubDelay) < 0.01)
                } label: {
                    Label("Subtitle Delay", systemImage: "clock.arrow.2.circlepath")
                }
                .disabled(!model.loaded)
                Menu("Subtitle Style") {
                    Picker("Subtitle Font", selection: $model.subtitleFont) {
                        ForEach(SubtitleAppearance.fontPresets) { preset in
                            Text(preset.title).tag(preset.id)
                        }
                    }
                    Picker("Primary Subtitle Size", selection: Binding(
                        get: { Int(model.subtitleFontSize.rounded()) },
                        set: { model.subtitleFontSize = Double($0) }
                    )) {
                        ForEach(SubtitleAppearance.sizePresets, id: \.self) { pt in
                            Text("\(pt) pt").tag(pt)
                        }
                    }
                    Picker("Primary Subtitle Color", selection: $model.subtitleColor) {
                        ForEach(SubtitleAppearance.colorPresets) { preset in
                            Text(preset.title).tag(preset.id)
                        }
                    }
                    Divider()
                    Picker("Second Subtitle Size", selection: Binding(
                        get: { Int(model.secondarySubtitleFontSize.rounded()) },
                        set: { model.secondarySubtitleFontSize = Double($0) }
                    )) {
                        ForEach(SubtitleAppearance.sizePresets, id: \.self) { pt in
                            Text("\(pt) pt").tag(pt)
                        }
                    }
                    Picker("Second Subtitle Color", selection: $model.secondarySubtitleColor) {
                        ForEach(SubtitleAppearance.colorPresets) { preset in
                            Text(preset.title).tag(preset.id)
                        }
                    }
                    Divider()
                    Toggle("Apply Style to ASS / Styled Subtitles", isOn: $model.subtitleOverrideASS)
                }
                Divider()
                Button("Copy Current Subtitle", systemImage: "doc.on.doc") { model.copyCurrentSubtitle() }
                    .disabled(!model.hasActiveSubtitleText)
                Button("Load Subtitles…", systemImage: "doc.badge.plus") { model.openPanel(subtitle: true) }
                Button("Load Second Subtitles…", systemImage: "captions.bubble") { model.openPanel(subtitle: true, secondary: true) }
                Button("Search Online Subtitles…", systemImage: "magnifyingglass") { model.showOnlineSubtitleSheet = true }
                    .disabled(!model.loaded && model.path.isEmpty)
            } label: { Label("Subtitles", systemImage: "captions.bubble") }

            Menu {
                Picker(selection: $model.rotation) {
                    Text("0°").tag(0)
                    Text("90°").tag(90)
                    Text("180°").tag(180)
                    Text("270°").tag(270)
                } label: {
                    Label("Rotation", systemImage: "rotate.right")
                }
                VideoGeometryControls(model: model)
                Divider()
                Toggle("Debanding Filter", isOn: $model.mpvDebandEnabled)
                    .disabled(model.systemHDRActive)
                Menu {
                    Button("Neutral") { model.applyLook("neutral") }
                    Button("Vivid") { model.applyLook("vivid") }
                    Button("Soft") { model.applyLook("soft") }
                    Button("Monochrome") { model.applyLook("mono") }
                } label: {
                    Label("Video Looks", systemImage: "camera.filters")
                }
                Picker(selection: $model.colorProfile) {
                    Text("Automatic · Source Metadata").tag("auto")
                    Text("Rec. 709 (BT.1886)").tag("bt709")
                    Text("sRGB").tag("srgb")
                    Text("Display P3").tag("p3")
                    Text("BT.2020 (SDR)").tag("bt2020")
                    Text("Current Display ICC").tag("display")
                    if UserDefaults.standard.data(forKey: "customICCData") != nil {
                        Text("Custom ICC").tag("custom")
                    }
                } label: {
                    Label("Output Color Gamut", systemImage: "paintpalette")
                }
                .disabled(model.systemHDRActive)
            } label: {
                Label("Picture", systemImage: "aspectratio")
            }

            Menu {
                Toggle(isOn: $model.master) {
                    Label("AI Enhancement", systemImage: "sparkles")
                }
                .disabled(model.systemHDRActive)
                Picker("Content Type", selection: Binding(
                    get: { model.animeClassificationOverride },
                    set: { model.setAnimeClassificationOverride($0) }
                )) {
                    Text("Auto").tag(PlayerEnhancementPlanner.AnimeClassificationOverride.auto)
                    Text("Anime").tag(PlayerEnhancementPlanner.AnimeClassificationOverride.anime)
                    Text("Live-Action").tag(PlayerEnhancementPlanner.AnimeClassificationOverride.liveAction)
                }
                .disabled(model.systemHDRActive)
                Divider()
                Toggle(isOn: $model.srCompare) {
                    Label("Split-Screen Compare", systemImage: "rectangle.split.2x1")
                }
                .disabled(model.systemHDRActive || (!model.supportsSRComparison && model.fi == "off"))
                Toggle(isOn: Binding(get: { model.abCompareActive }, set: { _ in model.toggleABCompare() })) {
                    Label("A/B Live Compare", systemImage: "rectangle.2.swap")
                }
                .disabled(!model.loaded || !model.hasMotionVideo)
            } label: {
                Label("Enhancement & Compare", systemImage: "sparkles")
            }

            Divider()

            Menu {
                Button {
                    model.stepFrame(backward: true)
                } label: {
                    Label("Step Backward One Frame", systemImage: "backward.frame")
                }
                .disabled(!model.loaded)
                Button {
                    model.stepFrame()
                } label: {
                    Label("Step Forward One Frame", systemImage: "forward.frame")
                }
                .disabled(!model.loaded)
                Divider()
                Button {
                    model.saveScreenshot()
                } label: {
                    Label("Save Screenshot", systemImage: "camera")
                }
                .disabled(!model.loaded)
                Button {
                    model.frameActions.copyFrame()
                } label: {
                    Label("Copy Frame", systemImage: "doc.on.clipboard")
                }
                .disabled(!model.loaded)
                Divider()
                Button {
                    model.openExportSheet()
                } label: {
                    Label("Export Enhanced Video / Clip…", systemImage: "film.stack")
                }
                .disabled(!model.loaded || model.path.isEmpty)
            } label: {
                Label("Frame & Capture", systemImage: "camera")
            }

            Toggle(isOn: $model.mainWindowFloatOnTop) {
                Label("Float on Top", systemImage: "pin")
            }

            if model.path.hasPrefix("/") {
                Button {
                    model.showInFinder()
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }

            Divider()

            Button {
                openSettings()
            } label: {
                Label("Settings…", systemImage: "gearshape")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.primary)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("Playback options")
    }
}

struct TransportMediaTitle: View {
    let title: String
    var artwork: NSImage? = nil
    var compact = false
    var body: some View {
        HStack(spacing: compact ? 8 : 10) {
            if let artwork {
                Image(nsImage: artwork)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 5 : 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: compact ? 5 : 6, style: .continuous)
                            .strokeBorder(.primary.opacity(0.14), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
                    .frame(maxWidth: compact ? 42 : 56, maxHeight: compact ? 24 : 34)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
            Text(title)
                .font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
                .foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Now Playing: \(title)"))
    }
}

/// Scope activity transitions to the message, never to the playback clock/slider.
private struct PlaybackProgressNotice: View {
    let message: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var delayedMessage: String?
    var body: some View {
        Group {
            if let delayedMessage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(delayedMessage).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }.transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: delayedMessage)
        .task(id: message) {
            guard let message else {
                delayedMessage = nil
                return
            }
            if delayedMessage != nil {
                delayedMessage = message
                return
            }
            do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
            guard !Task.isCancelled else { return }
            delayedMessage = message
        }
    }
}

struct FloatingTransport: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: PlayerModel
    @Binding var scrubbing: Bool
    @Binding var settings: Bool
    @State private var transportWidth: CGFloat = 0
    var body: some View {
        VStack(spacing: 12) {
            if !model.transportTitle.isEmpty {
                TransportMediaTitle(title: model.transportTitle, artwork: model.transportArtwork)
                    .onHover { model.transportTitleHovered = $0 }
                    .onDisappear { model.transportTitleHovered = false }
                    .transition(.opacity)
            }
            if let position = model.resumedFrom {
                HStack(spacing: 10) {
                    Label("Resumed from \(Duration.seconds(position).formatted(.time(pattern: position >= 3600 ? .hourMinuteSecond : .minuteSecond)))", systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("Start Over", systemImage: "backward.end.fill") { model.startOverAfterResume() }
                        .buttonStyle(.bordered).controlSize(.small).disabled(!model.mediaSeekable)
                    Button { model.dismissResumeNotice() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel("Dismiss resume message")
                }.transition(.opacity)
            }
            PlaybackProgressNotice(message: model.playbackActivity.progressMessage(
                paused: model.paused,
                retryAttempt: model.networkRetryAttempt,
                bufferingPercent: model.number("cache-buffering-state"),
                cachedSeconds: model.number("demuxer-cache-duration")
            ))
            PlaybackTimeline(model: model, timeline: model.timeline, scrubbing: $scrubbing)
                .zIndex(20)
            // Keep a single set of popover anchors across width changes.
            transportControls(compact: transportWidth < 680)
                .zIndex(1)
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(transportWidth - width) > 1 { transportWidth = width }
        }
        .modifier(PlaybackGlass(cornerRadius: 24))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.transportTitle.isEmpty)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.transportArtwork != nil)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.resumedFrom != nil)
    }
    private func transportControls(compact: Bool) -> some View {
        let queueActive = model.queuePopover
        let settingsActive = settings || (model.inspector && !model.fullScreen && model.sidebarTab == "enhance")
        return HStack(spacing: compact ? 8 : 12) {
            Button { model.previousOrRestart() } label: { Image(systemName: "backward.end.fill").font(.callout) }
                .disabled(!model.hasActiveMediaSession && !model.canPrevious)
                .accessibilityLabel("Previous or Restart").help("Previous during the first 10 seconds or first quarter; otherwise restart (⌥⌘←)")
            Button { model.skip(-1) } label: { Image(systemName: "gobackward") }
                .disabled(!model.hasActiveMediaSession)
                .accessibilityLabel("Back \(Int(model.seekSeconds)) seconds").help("Back \(Int(model.seekSeconds)) seconds (←)")
            Button { model.togglePause() } label: { PlayerSymbol(name: model.paused ? "play.fill" : "pause.fill").font(.system(size: 21, weight: .semibold)).frame(width: 32) }
                .accessibilityLabel(model.paused ? "Play" : "Pause").help("Play / Pause (Space)")
            Button { model.skip(1) } label: { Image(systemName: "goforward") }
                .disabled(!model.hasActiveMediaSession)
                .accessibilityLabel("Forward \(Int(model.seekSeconds)) seconds").help("Forward \(Int(model.seekSeconds)) seconds (→)")
            Button { model.nextFile() } label: { Image(systemName: "forward.end.fill").font(.callout) }
                .disabled(!model.canNext)
                .accessibilityLabel("Next Item").help("Next video (⌥⌘→)")
            if !compact { PlaybackSpeedMenu(model: model) }
            PlaybackOptionsMenu(compact: compact, model: model)
            Spacer(minLength: 0)
            Button { model.toggleMute() } label: {
                PlayerSymbol(name: model.muted || model.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2").font(.callout)
            }.accessibilityLabel(model.muted ? "Unmute" : "Mute").help("Mute (M)")
            if !compact {
            CleanWhiteVolumeBar(
                value: Binding(get: { model.volume }, set: { model.setVolume($0, showOSD: true) }),
                range: 0...100
            )
            .accessibilityLabel("Volume")
            AirPlayRoutePicker(player: model.systemHDRActive ? model.systemHDRPlayback.player : nil)
                .frame(width: 28, height: 28)
                .help("AirPlay & Audio Output")
                .accessibilityLabel("AirPlay and audio output")
            }
            Button { model.quickSettings = false; model.queuePopover.toggle() } label: {
                Image(systemName: "list.bullet")
                    .opacity(queueActive ? 1.0 : 0.78)
            }
            .accessibilityLabel("Play Queue").help("Play Queue (⇧⌘P)")
            .popover(isPresented: $model.queuePopover, arrowEdge: .top) {
                QueueView(model: model, metadataActive: model.queuePopover)
                    .preferredColorScheme(model.effectiveChromeColorScheme)
            }
            if !compact {
            Menu {
                Toggle("Summary Card", isOn: $model.showSummaryCard)
                Toggle("Video Information", isOn: $model.showVideoInfo)
            } label: {
                PlayerSymbol(name: model.hasAnyHUDCard ? "info.circle.fill" : "info.circle")
                    .font(.title3)
                    .foregroundStyle(.primary)
                    .opacity(model.hasAnyHUDCard ? 1.0 : 0.78)
                    .frame(width: 28, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel("Video information")
            .help("Video information (⌘I)")
            }
            Button { model.queuePopover = false; settings.toggle() } label: {
                Image(systemName: "slider.horizontal.3")
                    .opacity(settingsActive ? 1.0 : 0.78)
            }
            .accessibilityLabel("Quick settings").help("Enhancement settings")
            .popover(isPresented: $settings, arrowEdge: .top) {
                QuickEnhancementSettings(model: model)
                    .preferredColorScheme(model.effectiveChromeColorScheme)
            }
            if !compact {
            Button { model.toggleMiniPlayer() } label: { Image(systemName: model.miniPlayer ? "pip.exit" : "pip.enter") }
                .accessibilityLabel(model.pipMode == "system" ? "Picture-in-Picture" : "Mini Player")
                .help(model.pipMode == "system" ? "Picture-in-Picture (⌥⌘P)" : "Mini Player (⌥⌘P)")
                .disabled(model.windowTransition)
            }
            Button { model.toggleFullScreen() } label: { Image(systemName: model.fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") }
                .accessibilityLabel(model.fullScreen ? "Exit Full Screen" : "Enter Full Screen").help("Full screen (⌃⌘F)")
        }
        .font(.title3)
        .buttonStyle(TransportButtonStyle())
        .focusEffectDisabled()
    }

}

/// Update real playback frames while dragging, with one final exact seek on release.
/// Uses a clean QuickTime-style minimalist white capsule bar and observes `PlayerTimelineState` independently.
struct PlaybackTimeline: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: PlayerModel
    let timeline: PlayerTimelineState
    @Binding var scrubbing: Bool
    var compact = false
    @AppStorage("timelineShowsRemaining") private var showsRemaining = false
    @State private var delayedSeekID: String?
    @State private var dragPath: String?
    @State private var preview: Double?
    @State private var hoverTime: Double?
    @State private var hoverRatio = CGFloat(0)
    @State private var sliderWidth = CGFloat(0)
    @State private var isHoveringTrack = false
    @State private var previewImage: CGImage?
    @State private var previewImageTime: Double?
    @State private var previewStatus: String?
    @State private var stalePreviewSince: Double?
    @State private var lastShownPreviewTime: Double = 0
    @State private var lastShownPreviewRatio: CGFloat = 0
    @State private var lastSnappedAnchorKey: String? = nil
    private var limit: Double { timeline.duration.isFinite ? max(0.001, timeline.duration) : 1 }
    private func bounded(_ value: Double) -> Double { value.isFinite ? min(limit, max(0, value)) : 0 }
    private var activeValue: Double { bounded(preview ?? timeline.presentationPosition) }
    private var timeLabelWidth: CGFloat { timeline.duration >= 3600 ? (compact ? 64 : 76) : (compact ? 40 : 56) }
    private var showSeeking: Bool { delayedSeekID != nil && delayedSeekID == timeline.pendingSeek?.id && !scrubbing && model.playbackActivity == .seeking }
    private var progressRatio: CGFloat { CGFloat(min(1, max(0, activeValue / limit))) }
    private var activePreviewTime: Double? {
        guard !model.mediaSwitch.active, model.path.hasPrefix("/"), model.showTimelinePreview, model.hasMotionVideo, model.loaded, timeline.duration > 0 else { return nil }
        return preview ?? hoverTime
    }
    private var requestedPreviewTime: Double? {
        guard let target = activePreviewTime else { return nil }
        // Avoid requesting subpixel time differences on long movies.
        let step = max(0.5, min(4, timeline.duration / max(120, Double(sliderWidth))))
        return min(max(0, timeline.duration - 0.05), (target / step).rounded() * step)
    }
    private var previewBucketKey: String {
        guard let target = requestedPreviewTime, !model.path.isEmpty else { return "" }
        return "\(model.path)#\(Int((target * 2).rounded()))#sdr=\(model.sdr)"
    }
    var body: some View {
        let interactive = model.loaded && model.mediaSeekable && timeline.duration > 0
        let knobSize: CGFloat = compact ? 9 : 11
        let isShowingPreview = activePreviewTime != nil && sliderWidth > 16
        let displayTime = activePreviewTime ?? lastShownPreviewTime
        let displayRatio = activePreviewTime != nil ? (preview != nil ? CGFloat(bounded(displayTime) / limit) : hoverRatio) : lastShownPreviewRatio
        HStack(spacing: compact ? 6 : 10) {
            Text(time(activeValue))
                .frame(width: timeLabelWidth, alignment: .trailing)
                .accessibilityLabel("Playback time")

            GeometryReader { geometry in
                let trackWidth = max(0, geometry.size.width)
                let bubbleW: CGFloat = compact ? 136 : 184
                let rawX = displayRatio * trackWidth - bubbleW * 0.5
                let clampedX = min(max(0, rawX), max(0, trackWidth - bubbleW))
                ZStack(alignment: .leading) {
                    ChapterTrack(chapters: model.effectiveChapters, markers: model.markers,
                                 skipSegments: model.skipSegments,
                                 duration: limit, position: activeValue,
                                 hover: scrubbing ? activeValue : (isHoveringTrack ? Double(hoverRatio) * limit : nil),
                                 width: trackWidth, compact: compact)
                    ABLoopOverlay(loop: model.playbackGeometry, duration: limit, width: trackWidth)

                    if (isHoveringTrack || scrubbing || timeline.pendingSeek != nil) && interactive {
                        Circle()
                            .fill(.primary)
                            .frame(width: knobSize, height: knobSize)
                            .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                            .offset(x: min(max(0, trackWidth * progressRatio - knobSize * 0.5), max(0, trackWidth - knobSize)))
                    }
                }
                .frame(width: trackWidth, height: compact ? 26 : 32, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityElement()
                .accessibilityLabel("Playback position")
                .accessibilityValue("\(time(activeValue)) of \(time(timeline.duration))" + (timeline.pendingSeek == nil ? "" : ", seeking") + (model.playbackGeometry.hasLoopPoints ? ", " + model.playbackGeometry.loopDescription : ""))
                .accessibilityAdjustableAction { direction in
                    guard interactive else { return }
                    model.seek(bounded(timeline.presentationPosition + (direction == .increment ? model.seekSeconds : -model.seekSeconds)))
                }
                .onGeometryChange(for: CGFloat.self) { proxy in proxy.size.width } action: { width in
                    if abs(sliderWidth - width) > 0.5 { sliderWidth = width }
                }
                .onContinuousHover { phase in
                    guard interactive, trackWidth > 8 else {
                        if isHoveringTrack { isHoveringTrack = false }
                        if hoverTime != nil { hoverTime = nil }
                        return
                    }
                    switch phase {
                    case .active(let location):
                        if !isHoveringTrack { isHoveringTrack = true }
                        let ratio = min(1, max(0, location.x / max(1, trackWidth)))
                        hoverRatio = ratio
                        lastShownPreviewRatio = ratio
                        if model.showTimelinePreview {
                            let target = bounded(Double(ratio) * limit)
                            hoverTime = target
                            lastShownPreviewTime = target
                        } else {
                            hoverTime = nil
                        }
                    case .ended:
                        isHoveringTrack = false
                        hoverTime = nil
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            guard interactive, trackWidth > 8 else { return }
                            if dragPath == nil { dragPath = model.path }
                            guard dragPath == model.path else { return }
                            if !scrubbing { scrubbing = true }
                            let ratio = min(1, max(0, gesture.location.x / max(1, trackWidth)))
                            let rawTarget = bounded(Double(ratio) * limit)
                            let snapped = snappedTime(for: rawTarget, trackWidth: trackWidth)
                            let effectiveTarget = snapped.time
                            let effectiveRatio = CGFloat(min(1, max(0, effectiveTarget / limit)))
                            if snapped.anchorKey != lastSnappedAnchorKey {
                                lastSnappedAnchorKey = snapped.anchorKey
                                if snapped.anchorKey != nil { PlayerHaptics.alignment() }
                            }
                            hoverRatio = effectiveRatio
                            lastShownPreviewRatio = effectiveRatio
                            preview = effectiveTarget
                            lastShownPreviewTime = effectiveTarget
                            model.previewScrub(to: effectiveTarget, expectedPath: model.path)
                        }
                        .onEnded { gesture in
                            defer { dragPath = nil; lastSnappedAnchorKey = nil }
                            guard interactive, dragPath == model.path else {
                                if let dragPath { model.cancelScrubbing(for: dragPath) }
                                scrubbing = false; preview = nil; return
                            }
                            let ratio = min(1, max(0, gesture.location.x / max(1, trackWidth)))
                            let rawFinal = bounded(Double(ratio) * limit)
                            let finalTime = snappedTime(for: rawFinal, trackWidth: trackWidth).time
                            // Establish the pending target before dropping the local
                            // drag preview, so no old decoder clock can flash through.
                            model.seek(bounded(finalTime))
                            scrubbing = false
                            preview = nil
                        }
                )
                .overlay(alignment: .topLeading) {
                    if trackWidth > 16 && (isShowingPreview || lastShownPreviewTime > 0) {
                        let chapterInfo = model.chapterPreview(at: displayTime)
                        TimelinePreviewAboveTrack(x: clampedX) {
                            TimelinePreviewBubble(
                                image: previewImage,
                                timestamp: time(displayTime),
                                imageTimestamp: previewImageTime.map(time),
                                chapter: chapterInfo?.title,
                                chapterSummary: chapterInfo?.summary,
                                status: previewStatus,
                                compact: compact,
                                active: isShowingPreview
                            )
                            .frame(width: bubbleW)
                            .fixedSize(horizontal: false, vertical: true)
                            .opacity(isShowingPreview ? 1 : 0)
                            .scaleEffect(reduceMotion || isShowingPreview ? 1.0 : 0.90, anchor: .bottom)
                            .offset(y: reduceMotion || isShowingPreview ? 0 : 7)
                        }
                        .frame(width: trackWidth, height: 0, alignment: .topLeading)
                        .allowsHitTesting(false)
                        .zIndex(50)
                        .animation(reduceMotion ? nil : .snappy(duration: 0.18, extraBounce: 0), value: isShowingPreview)
                        // Follow the pointer directly; animate only bubble appearance, not every mouse event.
                    }
                }
            }
            .frame(height: compact ? 26 : 32)

            if !compact {
                Button { showsRemaining.toggle() } label: {
                    Text(showsRemaining ? "−" + time(max(0, timeline.duration - activeValue)) : time(timeline.duration))
                        .frame(width: timeLabelWidth, height: 24, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(showsRemaining ? "Remaining time · Click to show duration" : "Duration · Click to show remaining time")
                .accessibilityLabel(showsRemaining ? "Remaining time" : "Duration")
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .overlay(alignment: .topLeading) {
            if showSeeking {
                Label("Seeking…", systemImage: "clock")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .glassEffect(.regular, in: Capsule())
                    .offset(y: -25)
                    .allowsHitTesting(false)
            }
        }
        .task(id: timeline.pendingSeek?.id) {
            delayedSeekID = nil
            guard let request = timeline.pendingSeek else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, timeline.pendingSeek?.id == request.id else { return }
            delayedSeekID = request.id
        }
        .task(id: "\(model.path)|\(model.showTimelinePreview)|\(model.hasMotionVideo)|\(model.loaded)|\(model.sdr)") {
            guard model.showTimelinePreview, model.hasMotionVideo, model.loaded, model.path.hasPrefix("/") else { return }
            let path = model.path
            // Low-rate warming shares the same bounded thumbnail decode lane.
            var index = 0
            while !Task.isCancelled, path == model.path {
                // Do not launch speculative decoding during seek/model startup
                // or near the RIFE budget. Hover still uses the interactive lane.
                guard model.canPrewarmTimeline else {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                let candidate = index == 0 ? timeline.position : timeline.duration * Double(index % 12) / 12
                await model.timelinePreviews.prewarm(for: path, at: max(0, candidate), allowSDRFallback: model.sdr)
                index += 1
                if index > 12 { break }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task(id: previewBucketKey) {
            guard let target = requestedPreviewTime, !model.path.isEmpty else { return }
            let path = model.path
            await model.timelinePreviews.noteInteraction()
            // The independent presentation task shows nearby cached frames
            // immediately. Only new decode requests wait for a stable bucket;
            // SwiftUI cancels this delay when the pointer moves or leaves.
            do { try await Task.sleep(for: .milliseconds(75)) }
            catch { return }
            guard !Task.isCancelled, path == model.path else { return }
            // Keep the previous image while decoding; the actual timestamp remains hidden.
            let result = await model.timelinePreviews.thumbnail(for: path, at: target, allowSDRFallback: model.sdr)
            guard !Task.isCancelled, path == model.path else { return }
            if let result {
                previewImage = result.image; previewImageTime = result.seconds
                stalePreviewSince = nil; previewStatus = nil
            }
        }
        .task(id: previewBucketKey + "|presentation") {
            guard let target = requestedPreviewTime, !model.path.isEmpty else { return }
            let path = model.path
            // Key presentation to the same target as decoding. Only nearby cache
            // frames are usable; unrelated old images get a short transition grace.
            while !Task.isCancelled {
                let hit = await model.timelinePreviews.cached(for: path, at: target)
                let status = hit == nil ? await model.timelinePreviews.status(for: path, at: target) : nil
                guard !Task.isCancelled, path == model.path else { return }
                if let hit {
                    if previewImage !== hit.image || previewImageTime != hit.seconds {
                        previewImage = hit.image; previewImageTime = hit.seconds
                    }
                    if stalePreviewSince != nil { stalePreviewSince = nil }
                    if previewStatus != nil { previewStatus = nil }
                } else {
                    let now = ProcessInfo.processInfo.systemUptime
                    if previewImage != nil {
                        if stalePreviewSince == nil { stalePreviewSince = now }
                        if status != nil || now - (stalePreviewSince ?? now) >= 0.35 {
                            previewImage = nil; previewImageTime = nil
                        }
                    }
                    let message = status ?? (previewImage == nil ? "Preparing preview…" : "Updating preview…")
                    if previewStatus != message { previewStatus = message }
                }
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
        .onChange(of: model.path) {
            scrubbing = false
            preview = nil
            hoverTime = nil
            isHoveringTrack = false
            previewImage = nil; previewImageTime = nil; previewStatus = nil; stalePreviewSince = nil
            lastShownPreviewTime = 0; lastShownPreviewRatio = 0
        }
        .onDisappear {
            if let dragPath { model.cancelScrubbing(for: dragPath) }
            dragPath = nil
            scrubbing = false
            preview = nil
            hoverTime = nil
            isHoveringTrack = false
        }
        .contextMenu { TimelineNavigationMenu(model: model) }
        .help("\(time(timeline.position)) / \(time(timeline.duration)) · Click or drag to seek")
    }
    private func snappedTime(for rawTime: Double, trackWidth: CGFloat) -> (time: Double, anchorKey: String?) {
        guard trackWidth > 16, limit > 0 else { return (rawTime, nil) }
        let snapWindow = max(0.35, limit * Double(6.0 / trackWidth))
        var bestTime = rawTime
        var bestDelta = snapWindow
        var bestKey: String? = nil
        for chapter in model.effectiveChapters where chapter.time > 0 {
            let delta = abs(chapter.time - rawTime)
            if delta <= bestDelta {
                bestDelta = delta; bestTime = chapter.time; bestKey = "c:\(chapter.id)"
            }
        }
        for marker in model.markers {
            let delta = abs(marker.time - rawTime)
            if delta <= bestDelta {
                bestDelta = delta; bestTime = marker.time; bestKey = "m:\(marker.id.uuidString)"
            }
        }
        return (bestTime, bestKey)
    }
    private func time(_ value: Double) -> String {
        guard value.isFinite, value >= 0 else { return "--:--" }
        let seconds = Int(min(value, Double(Int32.max)))
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

struct EnhancementControls: View {
    @ObservedObject var model: PlayerModel
    var body: some View {
        SystemPlaybackNotice(model: model)
        Group {
            Toggle("Enhancement", isOn: $model.master)
            Toggle("Smart Auto-Profile", isOn: $model.autoEnhancementProfile)
            if model.autoEnhancementProfile {
                Text(model.autoProfileSummary.isEmpty
                     ? String(localized: "Automatically selects optimal Super Resolution and Frame Interpolation presets based on source resolution, frame rate, and HDR format.")
                     : String(localized: "Active Auto-Profile: \(model.autoProfileSummary)"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Content Type", selection: Binding(
                get: { model.animeClassificationOverride },
                set: { model.setAnimeClassificationOverride($0) }
            )) {
                Text("Auto").tag(PlayerEnhancementPlanner.AnimeClassificationOverride.auto)
                Text("Anime").tag(PlayerEnhancementPlanner.AnimeClassificationOverride.anime)
                Text("Live-Action").tag(PlayerEnhancementPlanner.AnimeClassificationOverride.liveAction)
            }
            if model.loaded && model.hasMotionVideo {
                let detection = model.detectedAnimeResult
                let statusText: String = {
                    switch detection.overrideApplied {
                    case .anime:
                        return String(localized: "Manual override: Anime (remembered for this folder)")
                    case .liveAction:
                        return String(localized: "Manual override: Live-Action (remembered for this folder)")
                    case .auto:
                        return detection.isAnime
                            ? String(localized: "Detected: Anime (score \(detection.score))")
                            : String(localized: "Detected: Live-Action")
                    }
                }()
                Text(statusText)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Super Resolution", selection: $model.sr) {
                Text("Off").tag("off")
                Text("FSRCNNX Metal · Fast").tag("fsrcnnx_metal8")
                Text("FSRCNNX Metal · Quality").tag("fsrcnnx_metal16")
                Text("Apple MetalFX · 2× (SDR/HDR)").tag("metalfx")
                Text("Anime Neural · 2× ANE (Quality)").tag("anime_neural")
                Text("Anime Fidelity · 2× + CfL (SDR/HDR)").tag("anime_fidelity")
                Text("Anime Restoration · 2× + CfL (SDR/HDR)").tag("anime_restoration")
            }
            if model.sr != "off" {
                Toggle("Split-Screen SR Compare", isOn: $model.srCompare)
                    .disabled(!model.supportsSRComparison)
                Text("Compare bilinear source scaling with FSRCNNX Metal, Apple MetalFX, or Anime 2× output. Both sides retain the current interpolation.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.srCompare {
                    HStack(spacing: 8) {
                        Text("Split").font(.caption).foregroundStyle(.secondary)
                        Slider(value: $model.srSplitRatio, in: 0.05...0.95)
                        Text("\(Int((model.srSplitRatio * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }
            }
            Picker("Interpolation", selection: $model.fi) {
                Text("Off").tag("off")
                Text("RIFE Metal").tag("rife")
                Text("Apple Optical Flow").tag("apple")
            }
            if model.fi == "rife" {
                Picker("Model", selection: $model.tier) {
                    Text("Fast").tag("fast")
                    Text("Balanced · Heavy").tag("balanced")
                    Text("HQ · Experimental").tag("hq")
                }
                Picker("Target FPS", selection: $model.targetFPS) {
                    Text("Auto 2×").tag(0)
                    Text("Auto 4×").tag(4)
                    Text("48").tag(48)
                    Text("60").tag(60)
                }.pickerStyle(.segmented)
            } else if model.fi == "apple" {
                Picker("Quality", selection: $model.appleFIQuality) {
                    Text("Normal · FRC").tag("normal")
                    Text("Quality · FRC").tag("quality")
                }
                Picker("Target Cadence", selection: $model.appleFIFactor) {
                    Text("2×").tag(2)
                    Text("4×").tag(4)
                }.pickerStyle(.segmented)
            }
            if model.fi != "off" && !model.supportsSRComparison {
                Toggle("Split-Screen FI Compare", isOn: $model.srCompare)
                Text("Compare original source cadence (left) with interpolated frames (right).")
                    .font(.caption).foregroundStyle(.secondary)
                if model.srCompare {
                    HStack(spacing: 8) {
                        Text("Split").font(.caption).foregroundStyle(.secondary)
                        Slider(value: $model.srSplitRatio, in: 0.05...0.95)
                        Text("\(Int((model.srSplitRatio * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }
            }
            LabeledContent("Super Resolution") {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusDotColor(active: model.srEffectActive, status: model.srStatus, dynamic: false))
                        .frame(width: 6, height: 6)
                    Text(model.srStatus).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
            }.font(.caption).foregroundStyle(.secondary)
            LabeledContent("Interpolation") {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusDotColor(active: model.fiEffectActive, status: model.fiStatus, dynamic: model.fiDynamicStage == .x2 || model.fiDynamicStage == .balanced || model.fiDynamicStage == .fast))
                        .frame(width: 6, height: 6)
                    Text(model.fiStatus).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
            }.font(.caption).foregroundStyle(.secondary)
            if model.autoDownsampleLowEffectiveSource {
                LabeledContent("Effective Source") {
                    if model.effectiveSourceAnalyzing {
                        Text("Analyzing…")
                    } else if let profile = model.effectiveSourceProfile {
                        Text(profile.summaryDescription)
                    } else {
                        Text("Waiting for video")
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Dynamic Performance Adjustment", isOn: $model.automatic)
            Text("Steps down RIFE quality (HQ → Balanced → Fast → Off) or pauses interpolation under sustained GPU load, and recovers automatically when headroom returns.")
                .font(.caption).foregroundStyle(.secondary)
            if model.fiNeedsRetry {
                Button("Restore Enhancement", systemImage: "arrow.clockwise") {
                    model.retry()
                }
                .controlSize(.small)
            }
            let headroom = AppleSiliconHeadroom.current
            Text(headroom.recommendationSummary)
                .font(.caption).foregroundStyle(.secondary)
            if model.fi == "rife",
               (model.tier != headroom.recommendedRIFETier || model.targetFPS != headroom.recommendedTargetFPS || !model.automatic) {
                Button("Apply Recommended Preset", systemImage: "wand.and.stars") {
                    model.tier = headroom.recommendedRIFETier
                    model.targetFPS = headroom.recommendedTargetFPS
                    model.automatic = true
                }
                .controlSize(.small)
            }
        }.disabled(model.systemHDRActive)
    }
    private func statusDotColor(active: Bool, status: String, dynamic: Bool) -> Color {
        if status.hasPrefix("Error") || status.hasPrefix("Degraded") { return .red }
        if dynamic || status.hasPrefix("Warming") || status.hasPrefix("Switching") || status.hasPrefix("Dynamic") { return .orange }
        if active && (status.hasPrefix("Active") || status.hasPrefix("Paused") || status.hasPrefix("Scene cut")) { return .green }
        return .secondary.opacity(0.45)
    }
}
struct QuickEnhancementSettings: View {
    @ObservedObject var model: PlayerModel
    private var preferredPopoverHeight: CGFloat {
        let windowHeight = model.window?.contentLayoutRect.height
            ?? model.window?.frame.height
            ?? (NSScreen.main?.visibleFrame.height ?? 820)
        return max(360, min(680, windowHeight - 110))
    }
    private var audioChannelSummary: String {
        if model.systemHDRActive { return String(localized: "System Audio · Spatial / AirPlay Ready") }
        let outParams = model.snapshot["audio-out-params"] as? [String: Any] ?? [:]
        let inParams = model.snapshot["audio-params"] as? [String: Any] ?? [:]
        let channels = (outParams["channels"] as? String) ?? (inParams["channels"] as? String) ?? ""
        let rate = (outParams["samplerate"] as? NSNumber)?.intValue ?? (inParams["samplerate"] as? NSNumber)?.intValue ?? 0
        let currentAO = (model.snapshot["current-ao"] as? String) ?? ""
        let spatialBadge = (currentAO == "avfoundation" && model.nativeSpatialAudioMode != "off") ? " · Spatial" : ""
        let chLabel = channels.isEmpty ? String(localized: "System Default") : channels
        return rate > 0 ? "\(chLabel) · \(rate / 1000) kHz\(spatialBadge)" : "\(chLabel)\(spatialBadge)"
    }
    var body: some View {
        Form {
            Section("Enhancement") { EnhancementControls(model: model) }
            Section("Audio & AirPlay") {
                LabeledContent("Output Route") {
                    HStack(spacing: 8) {
                        Text(audioChannelSummary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        AirPlayRoutePicker(player: model.systemHDRActive ? model.systemHDRPlayback.player : nil)
                            .frame(width: 24, height: 24)
                            .help("AirPlay & Audio Output")
                    }
                }
                if !model.systemHDRActive {
                    Picker("Native Spatial Audio", selection: $model.nativeSpatialAudioMode) {
                        Text("Multichannel").tag("multichannel")
                        Text("All Audio").tag("all")
                        Text("Off").tag("off")
                    }
                    .pickerStyle(.segmented)
                    Picker("Audio Preset", selection: Binding(
                        get: { model.audioPreset },
                        set: { model.applyAudioPreset($0) }
                    )) {
                        Text("Off").tag("off")
                        Text("Cinema").tag("cinema")
                        Text("Dialogue").tag("dialogue")
                        Text("Night").tag("night")
                        Text("Music").tag("music")
                        Text("Custom").tag("custom")
                    }
                    Picker("Spatial Output", selection: $model.audioSpatialMode) {
                        Text("Auto (\(model.resolvedSpatialTarget == "headphone" ? "Headphones" : "Speakers"))").tag("auto")
                        Text("Headphones").tag("headphone")
                        Text("Speakers").tag("speaker")
                    }
                    .pickerStyle(.segmented)
                    HStack(spacing: 12) {
                        Toggle("Loudness Norm", isOn: Binding(
                            get: { model.audioLoudnessNorm },
                            set: { model.audioLoudnessNorm = $0; if model.audioPreset != "custom" { model.audioPreset = "custom" } }
                        ))
                        Toggle("Night DRC", isOn: Binding(
                            get: { model.audioNightMode },
                            set: { model.audioNightMode = $0; if model.audioPreset != "custom" { model.audioPreset = "custom" } }
                        ))
                    }
                    .font(.caption)
                }
            }
            Section("Decoder") { DecoderSettings(model: model) }
            Section("Appearance") {
                Picker("Controls Theme", selection: $model.chromeTheme) {
                    Text("Dark Glass").tag("dark")
                    Text("Adaptive to Video").tag("adaptive")
                    Text("System Theme").tag("system")
                }
                Toggle("Show Live Video Information", isOn: $model.showVideoInfo)
                Toggle("Show Timeline Hover Preview", isOn: $model.showTimelinePreview)
                SettingsLink { Label("Open Settings…", systemImage: "gearshape") }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .frame(width: 370, height: preferredPopoverHeight)
    }
}

/// The remaining AppKit bridge supplies the renderer's owning window and restores
/// its normal frame. Appearance, toolbar visibility and window roles belong to SwiftUI.
struct PlayerWindowBridge: NSViewRepresentable {
    let model: PlayerModel
    final class Probe: NSView {
        weak var model: PlayerModel?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // Publish only after attachment. A probe can be detached/replaced before
            // this runs; never let that delayed callback bind the old window again.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window,
                      let model = self.model, model.window !== window else { return }
                if !window.styleMask.contains(.fullScreen) {
                    if PlayerWindowRegistry.shared.models.count <= 1 {
                        // Retain existing saved positions and AppKit's screen-aware restore for the primary window.
                        window.setFrameUsingName("IIVE.MainWindow")
                        window.setFrameAutosaveName("IIVE.MainWindow")
                    } else if let anchor = PlayerWindowRegistry.shared.activeModel?.window, anchor !== window,
                              let screen = anchor.screen?.visibleFrame ?? window.screen?.visibleFrame {
                        var cascaded = anchor.frame
                        cascaded.origin.x = min(screen.maxX - cascaded.width, anchor.frame.origin.x + 28)
                        cascaded.origin.y = max(screen.minY, anchor.frame.origin.y - 28)
                        window.setFrame(cascaded, display: true)
                    }
                }
                model.window = window
                model.windowLifecycle.bind(to: window)
                model.fullScreen = window.styleMask.contains(.fullScreen)
                if window.isKeyWindow || PlayerWindowRegistry.shared.activeModel == nil {
                    PlayerWindowRegistry.shared.setActive(model)
                }
            }
        }
    }
    func makeNSView(context: Context) -> Probe { let probe = Probe(); probe.model = model; return probe }
    func updateNSView(_ nsView: Probe, context: Context) { nsView.model = model }
    static func dismantleNSView(_ nsView: Probe, coordinator: ()) {
        // Invalidate any queued attachment without interfering with window-close cleanup.
        nsView.model = nil
    }
}
