// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

extension PlayerModel {
    var audioFormatDescription: String {
        let parameters = snapshot["audio-params"] as? [String: Any] ?? [:]
        let rate = (parameters["samplerate"] as? NSNumber).map { String(format: "%.1f kHz", $0.doubleValue / 1000) } ?? "N/A"
        let channels = parameters["channels"] as? String ?? "N/A"
        let format = parameters["format"] as? String ?? "N/A"
        return "\(rate) · \(channels) · \(format)"
    }

    var outputDescription: String {
        let output = snapshot["video-out-params"] as? [String: Any] ?? [:]
        guard let w = output["w"] as? NSNumber, let h = output["h"] as? NSNumber else { return "N/A" }
        let outW = w.intValue
        let outH = h.intValue
        let isGLSL2xSR = PlayerEnhancementPlanner.isAnimeSRMode(sr) || sr == "fsrcnnx8" || sr == "fsrcnnx16"
        if srEffectActive && isGLSL2xSR && outW > 0 && outH > 0 {
            let vpW = number("viewport-width") ?? 0
            let vpH = number("viewport-height") ?? 0
            let upscaled2x = srCompare || (vpW > Double(outW) * 1.005) || (vpH > Double(outH) * 1.005)
            let prePrefix = !preScaleActiveLabel.isEmpty ? "↓\(preScaleActiveLabel) → " : ""
            if upscaled2x {
                return "\(prePrefix)\(outW * 2) × \(outH * 2)"
            }
            if PlayerEnhancementPlanner.isAnimeSRMode(sr) {
                return "\(prePrefix)\(outW) × \(outH) (1× AA)"
            }
        }
        return "\(outW) × \(outH)"
    }
    func fps(_ key: String) -> String {
        guard let value = number(key), value.isFinite, value > 0 else { return "N/A" }
        return String(format: "%.3f fps", value)
    }
    var viewportDescription: String {
        guard let w = number("viewport-width"), let h = number("viewport-height"), w > 0, h > 0 else { return "N/A" }
        return "\(Int(w)) × \(Int(h)) px"
    }
    var pictureDescription: String {
        guard let dims = snapshot["osd-dimensions"] as? [String: NSNumber],
              let w = dims["w"], let h = dims["h"], let ml = dims["ml"], let mr = dims["mr"],
              let mt = dims["mt"], let mb = dims["mb"], w.doubleValue > 0, h.doubleValue > 0 else { return "N/A" }
        let width = w.doubleValue - ml.doubleValue - mr.doubleValue
        let height = h.doubleValue - mt.doubleValue - mb.doubleValue
        guard width > 0, height > 0 else { return "N/A" }
        return "\(Int(width.rounded())) × \(Int(height.rounded())) px"
    }
    func selectedTrack(_ type: String) -> [String: Any] {
        let tracks = snapshot["track-list"] as? [[String: Any]] ?? []
        return tracks.first { $0["type"] as? String == type && $0["selected"] as? Bool == true } ?? [:]
    }
    var sourceCodec: String {
        let video = selectedTrack("video")
        return [video["codec"] as? String, video["codec-profile"] as? String].compactMap { $0 }.joined(separator: " · ").nilIfEmpty ?? "N/A"
    }
    var audioCodec: String { selectedTrack("audio")["codec"] as? String ?? "N/A" }
    func bitrate(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "N/A" }
        return value >= 1_000_000 ? String(format: "%.2f Mbps", value / 1_000_000) : String(format: "%.0f kbps", value / 1_000)
    }
    var videoBitrate: String { bitrate(number("video-bitrate")) }
    var declaredVideoBitrate: String { bitrate((selectedTrack("video")["demux-bitrate"] as? NSNumber)?.doubleValue) }
    var sourceColor: String {
        ["primaries", "gamma", "colormatrix", "colorlevels"].map { source[$0] as? String ?? "N/A" }.joined(separator: " · ")
    }
    var dolbyVisionProfile: Int? { (selectedTrack("video")["dolby-vision-profile"] as? NSNumber)?.intValue }
    var isDolbyVision: Bool { dolbyVisionProfile != nil || source["colormatrix"] as? String == "dolbyvision" }
    var dolbyVisionStatus: String {
        let profile = dolbyVisionProfile.map { "Profile \($0) · " } ?? ""
        if !dolbyVisionMapping { return profile + "RPU mapping disabled · base layer only (Profile 5 colors may be incorrect)" }
        if activeRendererBackend == "gpu-next-metal" {
            return profile + (mpvEDRActive ? "Native libplacebo RPU → Metal HDR" : "Native libplacebo RPU → SDR")
        }
        let mapped = (snapshot["vo-passes"] as? [String] ?? []).contains { $0.contains("IIVE Dolby Vision RPU mapping") }
        if mapped { return profile + "RPU mapping → SDR · experimental" }
        if dolbyVisionProfile == 5 { return profile + "RPU mapping unavailable · colors may be incorrect; try Software decoding" }
        return profile + "Base layer only · RPU mapping not confirmed; try Software decoding"
    }
    var hudDecoderDescription: String {
        let raw = (snapshot["hwdec-current"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let active: String
        switch raw {
        case "", "no": active = "Software"
        case "videotoolbox": active = "VideoToolbox (HW)"
        case "videotoolbox-copy": active = "VideoToolbox Copy"
        default: active = raw
        }
        return "\(active) · req \(effectiveDecoderOption)"
    }
    func jobTime(_ label: String) -> String {
        guard let value = Double(meta(label)["processing_ms"] ?? ""), value.isFinite else { return "N/A" }
        return String(format: "%.2f ms", value)
    }
    func jobPercentiles(_ label: String) -> String {
        let metadata = meta(label)
        guard let count = Int(metadata["latency_samples"] ?? ""), count > 0,
              let p50 = Double(metadata["p50_processing_ms"] ?? ""),
              let p95 = Double(metadata["p95_processing_ms"] ?? ""),
              p50.isFinite, p95.isFinite, p50 >= 0, p95 >= p50 else { return "N/A" }
        return String(format: "%.2f / %.2f ms · %d samples", p50, p95, count)
    }
    func queueTimes(_ label: String) -> String {
        let values = ["p95_dispatch_ms", "p95_ready_ms", "p95_backpressure_ms"].compactMap { Double(meta(label)[$0] ?? "") }
        guard values.count == 3 else { return "N/A" }
        return values.map { String(format: "%.2f", $0) }.joined(separator: " / ") + " ms"
    }
    func queueBudget(_ label: String) -> String {
        let values = meta(label)
        guard let queued = Int(values["queued"] ?? ""),
              let limit = Int(values["prefetch_limit"] ?? ""),
              let bytes = Double(values["queue_frame_estimate_bytes"] ?? ""), bytes.isFinite, bytes > 0,
              let target = Double(values["queue_surface_target_bytes"] ?? ""), target.isFinite, target > 0 else { return "N/A" }
        return String(format: "%d queued · prefetch ≤%d · %.1f MiB/frame · %.0f MiB target",
                      queued, limit, bytes / 1_048_576, target / 1_048_576)
    }
    func renderTiming(_ key: String) -> String {
        guard let value = (snapshot["render-timing"] as? [String: Any])?[key] as? NSNumber else { return "N/A" }
        return String(format: "%.2f ms", value.doubleValue)
    }
    func modelTiming(_ label: String) -> String {
        let metadata = meta(label)
        guard let gpu = Double(metadata["gpu_span_ms"] ?? ""),
              let wait = Double(metadata["cpu_wait_ms"] ?? ""),
              gpu.isFinite, wait.isFinite, gpu >= 0, wait >= 0 else { return "N/A" }
        return String(format: "%.2f / %.2f ms", gpu, wait)
    }
    func stageTimes(_ label: String) -> String {
        let metadata = meta(label)
        let values = ["input_ms", "model_call_ms", "output_ms"].compactMap { Double(metadata[$0] ?? "") }
        guard values.count == 3, values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return "N/A" }
        return values.map { String(format: "%.2f", $0) }.joined(separator: " / ") + " ms"
    }
}

/// Liquid Glass card background with adaptive artwork gradient tinting and higher translucency.
struct TintedLiquidGlass: ViewModifier {
    var cornerRadius: CGFloat = 24
    var theme: MediaArtworkTheme?
    var tintOpacity: Double = 0.28
    var scrimStrength: Double = 0.72
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if opaque || contrast == .increased {
            content.background {
                shape.fill(Color(nsColor: .windowBackgroundColor))
                if let theme {
                    LinearGradient(
                        colors: theme.colors(dark: dark),
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .opacity(0.85)
                    .clipShape(shape)
                }
                shape.strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
            }
        } else {
            let baseScrim = dark ? Color.black.opacity(0.20 * scrimStrength) : Color.white.opacity(0.14 * scrimStrength)
            content.background {
                shape
                    .fill(baseScrim)
                    .glassEffect(.regular, in: shape)
                    .overlay {
                        LinearGradient(
                            colors: theme?.colors(dark: dark) ?? [.clear, .clear, .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .opacity(theme == nil ? 0 : (dark ? tintOpacity + 0.04 : tintOpacity))
                        .clipShape(shape)
                        .allowsHitTesting(false)
                    }
            }
        }
    }
}

struct VideoInformationHUD: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let alignedCardWidth: CGFloat = 316
    init(model: PlayerModel) {
        self.model = model
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.showSummaryCard {
                VideoHUDMetadataSummaryCard(model: model)
                    .frame(width: Self.alignedCardWidth, alignment: .leading)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)).combined(with: .offset(y: -6))
                    )
            }
            if model.showVideoInfo {
                VideoHUDTechnicalCard(model: model, fullMode: true)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)).combined(with: .offset(y: -6))
                    )
            }
        }
        .frame(width: Self.alignedCardWidth, alignment: .leading)
        .animation(reduceMotion ? nil : .snappy(duration: 0.26, extraBounce: 0.04), value: model.showSummaryCard)
        .animation(reduceMotion ? nil : .snappy(duration: 0.26, extraBounce: 0.04), value: model.showVideoInfo)
    }
}

/// Isolates 4 Hz telemetry observation so `VideoHUDMetadataSummaryCard` is never re-evaluated on telemetry ticks.
private struct VideoHUDTechnicalCard: View {
    private struct StatusBadge: Identifiable {
        let id: String
        let text: String
        let tint: Color?
    }

    @ObservedObject var model: PlayerModel
    let telemetry: PlayerTelemetryState
    let fullMode: Bool
    init(model: PlayerModel, fullMode: Bool) {
        self.model = model
        self.telemetry = model.telemetry
        self.fullMode = fullMode
    }

    private var statusBadges: [StatusBadge] {
        guard !model.audioOnly, !model.systemHDRActive else { return [] }
        var badges: [StatusBadge] = []

        if model.mpvEDRActive {
            let hdrText = model.activeRendererBackend == "gpu-next-metal"
                ? "Metal HDR \(model.mpvEDRPeakNits) nits"
                : "EDR \(model.mpvEDRPeakNits) nits"
            badges.append(StatusBadge(id: "hdr-\(hdrText)", text: hdrText, tint: .cyan))
        } else if model.activeRendererBackend == "gpu-next-metal" {
            badges.append(StatusBadge(id: "renderer-metal", text: "Metal", tint: .cyan))
        }

        if !model.preScaleActiveLabel.isEmpty || !model.preFPSActiveLabel.isEmpty {
            let tag = [model.preScaleActiveLabel, model.preFPSActiveLabel].filter { !$0.isEmpty }.joined(separator: "/")
            badges.append(StatusBadge(id: "eff-\(tag)", text: "↓\(tag)", tint: .cyan))
        } else if model.autoDownsampleLowEffectiveSource {
            if model.effectiveSourceAnalyzing {
                badges.append(StatusBadge(id: "eff-checking", text: String(localized: "Checking"), tint: nil))
            } else if model.effectiveSourceProfile != nil {
                badges.append(StatusBadge(id: "eff-native", text: String(localized: "Native"), tint: nil))
            }
        }

        let srTag: String = {
            switch PlayerEnhancementPlanner.normalizedSRMode(model.sr) {
            case "metalfx": return "MFX"
            case "apple": return "AppleSR"
            case "fsrcnnx_metal8": return "FSR8M"
            case "fsrcnnx_metal16": return "FSR16M"
            case "fsrcnnx8": return "FSR8"
            case "fsrcnnx16": return "FSR16"
            case "anime_fidelity": return "AFid"
            case "anime_restoration": return "ARes"
            case "anime_neural": return "ANE"
            default: return "SR"
            }
        }()
        let fiTag = model.fiEffectActive ? (model.activeFIDisplayTag.isEmpty ? "FI" : model.activeFIDisplayTag) : ""
        let isDynamicStep = model.fiEffectActive && (model.fiDynamicStage == .x2 || model.fiDynamicStage == .balanced || model.fiDynamicStage == .fast)
        if model.srEffectActive && !fiTag.isEmpty {
            badges.append(StatusBadge(id: "enh-\(srTag)-\(fiTag)", text: "\(srTag)+\(fiTag)", tint: isDynamicStep ? .orange : .green))
        } else if model.srEffectActive {
            badges.append(StatusBadge(id: "enh-\(srTag)", text: srTag, tint: .green))
        } else if !fiTag.isEmpty {
            badges.append(StatusBadge(id: "enh-\(fiTag)", text: fiTag, tint: isDynamicStep ? .orange : .green))
        } else if model.autoDownsampleLowEffectiveSource {
            badges.append(StatusBadge(id: "enh-none", text: String(localized: "Unenhanced"), tint: nil))
        }

        if let audioSummary = model.activeAudioSummary {
            let label = "\(String(localized: "Audio")) \(audioSummary)"
            badges.append(StatusBadge(id: "aud-\(audioSummary)", text: label, tint: .cyan))
        }

        return badges
    }

    private var hudSourceFormatSuffix: String {
        var parts: [String] = []
        if let pixfmt = (model.source["pixelformat"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !pixfmt.isEmpty {
            parts.append(pixfmt)
        }
        let primariesRaw = (model.source["primaries"] as? String)?.lowercased() ?? ""
        let gammaRaw = (model.source["gamma"] as? String)?.lowercased() ?? ""
        let primaries: String = {
            switch primariesRaw {
            case "bt.709": return "BT.709"
            case "bt.2020": return "BT.2020"
            case "display-p3", "dci-p3": return "P3"
            case "bt.601-525", "bt.601-625": return "BT.601"
            default: return ""
            }
        }()
        let transfer: String = {
            switch gammaRaw {
            case "pq": return "PQ"
            case "hlg": return "HLG"
            default: return ""
            }
        }()
        let color = [primaries, transfer].filter { !$0.isEmpty }.joined(separator: "/")
        if !color.isEmpty {
            parts.append(color)
        }
        return parts.joined(separator: " · ")
    }

    private var hudDisplayRefreshSuffix: String {
        guard let displayFPS = model.number("display-fps"), displayFPS.isFinite, displayFPS > 0 else { return "" }
        return String(format: "%.0fHz", displayFPS.rounded())
    }

    private var hudAudioStreamSummary: String {
        let params = model.snapshot["audio-params"] as? [String: Any] ?? [:]
        var parts: [String] = []
        let codec = model.audioCodec
        if codec != "N/A", !codec.isEmpty { parts.append(codec) }
        if let ch = (params["channels"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !ch.isEmpty {
            parts.append(ch)
        }
        if let rate = (params["samplerate"] as? NSNumber)?.doubleValue, rate.isFinite, rate > 0 {
            parts.append(String(format: "%.1fkHz", rate / 1000.0))
        }
        let br = model.bitrate(model.number("audio-bitrate"))
        if br != "N/A" { parts.append(br) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func hudMetricRow<ValueContent: View>(
        icon: String,
        label: LocalizedStringKey,
        @ViewBuilder value: () -> ValueContent
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 13, alignment: .center)
            Text(label)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            value()
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        let _ = telemetry.revision
        let badges = statusBadges
        VStack(alignment: .leading, spacing: 5) {
            if model.audioOnly {
                hudMetricRow(icon: "waveform", label: "Audio") {
                    Text("\(model.audioCodec) · \(Text(model.bitrate(model.number("audio-bitrate"))).foregroundStyle(.secondary))")
                }
                Text(model.audioFormatDescription)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                let srcFormat = hudSourceFormatSuffix
                hudMetricRow(icon: "film", label: "Source") {
                    let tail = srcFormat.isEmpty
                        ? model.fps("container-fps")
                        : "\(model.fps("container-fps")) · \(srcFormat)"
                    Text("\(model.sourceDescription) · \(Text(tail).foregroundStyle(.secondary))")
                }

                let refresh = hudDisplayRefreshSuffix
                hudMetricRow(icon: "display", label: "Output") {
                    if model.systemHDRActive {
                        Text(model.systemHDRHUDOutputDescription)
                    } else {
                        let tail = refresh.isEmpty
                            ? model.fps("estimated-vf-fps")
                            : "\(model.fps("estimated-vf-fps")) · \(refresh)"
                        Text("\(model.outputDescription) · \(Text(tail).foregroundStyle(.secondary))")
                    }
                }

                if !badges.isEmpty {
                    let badgeSignature = badges.map(\.id).joined(separator: "|")
                    MetadataFlowLayout(spacing: 5, lineSpacing: 4) {
                        ForEach(badges) { badge in
                            Text(badge.text)
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(badge.tint ?? .secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    (badge.tint ?? .primary).opacity(badge.tint == nil ? 0.08 : 0.14),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder((badge.tint ?? .primary).opacity(badge.tint == nil ? 0.12 : 0.28), lineWidth: 0.5)
                                )
                        }
                    }
                    .id(badgeSignature)
                    .padding(.vertical, 1)
                }

                hudMetricRow(icon: "cpu", label: "Decoder") {
                    Text(model.systemHDRActive ? "VideoToolbox (AVKit)" : model.hudDecoderDescription)
                }

                Divider().opacity(0.28)

                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "play.rectangle")
                        .foregroundStyle(.secondary)
                        .frame(width: 13, alignment: .center)
                    Text("\(model.sourceCodec) · \(Text(model.videoBitrate).foregroundStyle(.secondary))")
                        .fixedSize(horizontal: false, vertical: true)
                }

                let audioLine = hudAudioStreamSummary
                if !audioLine.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "waveform")
                            .foregroundStyle(.secondary)
                            .frame(width: 13, alignment: .center)
                        Text(audioLine)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if model.isDolbyVision && !model.systemHDRActive {
                    Text("Dolby Vision · \(model.dolbyVisionStatus)")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().opacity(0.22)

            let thermal = ProcessInfo.processInfo.thermalState
            let thermalText: String = {
                switch thermal {
                case .nominal: return "Nominal"
                case .fair: return "Fair"
                case .serious: return "Serious"
                case .critical: return "Critical"
                @unknown default: return "Nominal"
                }
            }()
            let isHot = thermal == .serious || thermal == .critical
            if !model.audioOnly && !model.systemHDRActive {
                Text("CPU \(model.processCPU) · Mem \(model.memoryDescription("process-memory-bytes")) · \(Text(thermalText).foregroundStyle(isHot ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)))")
                    .fixedSize(horizontal: false, vertical: true)

                let fiMeta = model.fi == "rife" ? model.meta("iive-rife") : model.meta("iive-fi")
                let timingParts: [String] = {
                    var parts: [String] = []
                    if let fiP95 = Double(fiMeta["p95_processing_ms"] ?? ""), fiP95.isFinite {
                        parts.append(String(format: "FI %.1fms", fiP95))
                    }
                    if let srP95 = Double(model.meta("iive-sr")["p95_processing_ms"] ?? ""), srP95.isFinite {
                        parts.append(String(format: "SR %.1fms", srP95))
                    }
                    if let drawP95 = (model.snapshot["render-timing"] as? [String: Any])?["draw_p95_ms"] as? NSNumber,
                       drawP95.doubleValue.isFinite, drawP95.doubleValue > 0 {
                        parts.append(String(format: "Draw %.1fms", drawP95.doubleValue))
                    }
                    let syncMS = (model.number("avsync") ?? 0) * 1000.0
                    if syncMS.isFinite {
                        parts.append(String(format: "A/V %+.0fms", syncMS))
                    }
                    return parts
                }()
                if !timingParts.isEmpty {
                    Text(timingParts.joined(separator: " · "))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("CPU \(model.processCPU) · Mem \(model.memoryDescription("process-memory-bytes"))")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption.monospacedDigit())
        .frame(maxWidth: fullMode ? .infinity : nil, alignment: .leading)
        .padding(11)
        .modifier(PlaybackGlass(cornerRadius: 22))
        .allowsHitTesting(false)
    }
}

private struct VideoHUDMetadataSummaryCard: View {
    @ObservedObject private var onlineMovies = OnlineMovieLibrary.shared
    @StateObject private var onlineArtwork = OnlineSummaryArtwork()
    @ObservedObject var model: PlayerModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false
    @State private var nfo: MediaNFOMetadata? = nil
    @State private var resolvedNFOURL: URL? = nil
    @State private var nfoModification: Date? = nil
    @State private var nfoContents: Data? = nil
    @State private var savingNFO = false
    @State private var coverImage: NSImage? = nil
    @State private var artworkTheme: MediaArtworkTheme? = nil
    @State private var loadedCoverPath = ""

    init(model: PlayerModel) {
        self.model = model
        let path = model.path
        if !path.isEmpty {
            let dedicatedHit = QueueMetadataCache.cachedDedicatedArtwork(path)
            let immediateCover = dedicatedHit.image ?? ThumbnailImageCache.shared.lookup(path)?.image
            let immediateTheme = immediateCover.flatMap { MediaArtworkTheme.resolve(for: path, image: $0) } ?? MediaArtworkTheme.cached(for: path)
            let cachedNFO = MediaNFOCache.shared.lookup(path)
            _coverImage = State(initialValue: immediateCover)
            _artworkTheme = State(initialValue: immediateTheme)
            _loadedCoverPath = State(initialValue: (dedicatedHit.found && dedicatedHit.image != nil) ? path : "")
            _nfo = State(initialValue: cachedNFO.found ? cachedNFO.value : nil)
        }
    }

    private var canEditLocalNFO: Bool {
        model.path.hasPrefix("/")
    }

    private func splitList(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: "/,，、·;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var displayMetadata: MediaNFOMetadata {
        CurrentMediaMetadataResolver.resolve(nfo: nfo,
            raw: model.snapshot["metadata"] as? [String: String] ?? [:],
            fallbackTitle: model.path.isEmpty ? "" : model.title, online: onlineMovies.movie(for: model.path))
    }

    private var metadataDuration: String {
        if let minutes = displayMetadata.runtimeMinutes { return String(localized: "\(minutes) min") }
        guard model.duration.isFinite, model.duration > 0 else { return "N/A" }
        let seconds = Int(min(model.duration, Double(Int32.max)))
        return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    private func toggleExpanded() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.26, extraBounce: 0.04)) {
            isExpanded.toggle()
        }
    }

    @ViewBuilder
    private func searchableLink(_ text: String) -> some View {
        Button {
            model.searchInCurrentFolder(text)
        } label: {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }

    private func resolvedCoverSize(for image: NSImage, expanded: Bool) -> CGSize {
        let w = max(1, image.size.width)
        let h = max(1, image.size.height)
        let isLandscape = (w / h) > 1.05
        let maxW: CGFloat = expanded ? (isLandscape ? 116 : 64) : (isLandscape ? 176 : 94)
        let maxH: CGFloat = expanded ? (isLandscape ? 76 : 86) : (isLandscape ? 116 : 128)
        let scale = min(maxW / w, maxH / h)
        return CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
    }

    var body: some View {
        let info = displayMetadata
        let dark = colorScheme == .dark
        let onlineImage = onlineArtwork.image(for: model.path, url: onlineMovies.movie(for: model.path)?.posterURL)
        let awaitingOnline = onlineArtwork.awaitingImage(path: model.path, url: onlineMovies.movie(for: model.path)?.posterURL)
        let coverImage = onlineImage ?? (awaitingOnline ? nil : self.coverImage)
        let artworkTheme = onlineImage != nil ? onlineArtwork.theme(for: model.path, url: onlineMovies.movie(for: model.path)?.posterURL) : (awaitingOnline ? nil : self.artworkTheme)
        let chip = artworkTheme?.chip(dark: dark) ?? Color.primary
        let titleText = info.title.isEmpty ? model.title : info.title
        let collapsedDirectors = info.directors.joined(separator: " / ")

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                if awaitingOnline {
                    ProgressView().frame(width: 60, height: 84)
                } else if let coverImage {
                    let coverSize = resolvedCoverSize(for: coverImage, expanded: isExpanded)
                    Image(nsImage: coverImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: coverSize.width, height: coverSize.height)
                        .fixedSize()
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(.primary.opacity(0.14), lineWidth: 0.5)
                        )
                        .shadow(color: .black.opacity(0.28), radius: 4, y: 2)
                        .transition(.opacity)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(titleText)
                        .font(.system(size: isExpanded ? 15 : 13, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if !collapsedDirectors.isEmpty {
                        Text(collapsedDirectors)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(isExpanded ? 1 : 2)
                            .multilineTextAlignment(.leading)
                    }

                    if !info.year.isEmpty {
                        Text(info.year)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? -180 : 0))
                    .padding(2)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: toggleExpanded)

            if isExpanded {
                Divider().opacity(0.35)
                expandedDetails(info: info, dark: dark, chip: chip)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .scale(scale: 0.98, anchor: .top))
                    )
            }
        }
        .labeledContentStyle(InformationValueStyle())
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(TintedLiquidGlass(cornerRadius: 22, theme: artworkTheme, tintOpacity: 0.28, scrimStrength: 0.65))
        .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: coverImage != nil)
        .animation(reduceMotion ? nil : .smooth(duration: 0.30), value: artworkTheme)
        .task(id: "online-hud|\(model.path)|\(onlineMovies.movie(for: model.path)?.posterURL?.absoluteString ?? "")") {
            await onlineArtwork.load(path: model.path, url: onlineMovies.movie(for: model.path)?.posterURL)
        }
        .task(id: "hud-cover|\(model.path)|\(model.path.hasPrefix("/") ? false : model.remoteMetadataDeferred)") {
            await loadCoverAndTheme(for: model.path)
        }
        .task(id: "hud-nfo|\(model.path)") {
            isExpanded = false
            await loadNFO(for: model.path)
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaCoverDidChange)) { note in
            handleCoverDidChange(note)
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaNFODidChange)) { note in
            handleNFODidChange(note)
        }
    }

    @ViewBuilder
    private func expandedDetails(info: MediaNFOMetadata, dark: Bool, chip: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if info.rating != nil || canEditLocalNFO {
                NFOStarRatingPicker(ratingOutOfTen: info.rating, editable: canEditLocalNFO) { newRating in
                    updateStarRatingDirectly(newRating)
                }
            }

            if !info.originalTitle.isEmpty && info.originalTitle != info.title {
                Text(info.originalTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Label(metadataDuration, systemImage: "clock")
                    .monospacedDigit()
                Spacer()
                if !info.mpaa.isEmpty {
                    Text(info.mpaa)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .overlay {
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(.secondary.opacity(0.45), lineWidth: 0.5)
                        }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
            .onTapGesture(perform: toggleExpanded)

            if !info.directors.isEmpty {
                LabeledContent("Director") {
                    MetadataFlowLayout(alignment: .trailing, spacing: 5, lineSpacing: 3) {
                        ForEach(Array(info.directors.enumerated()), id: \.offset) { index, director in
                            HStack(spacing: 3) {
                                searchableLink(director)
                                if index < info.directors.count - 1 {
                                    Text("/").font(.caption2).foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }
                .font(.caption)
            }

            if !info.actors.isEmpty {
                let castList = Array(info.actors.prefix(8))
                LabeledContent(model.audioOnly ? "Artist" : "Cast") {
                    MetadataFlowLayout(alignment: .trailing, spacing: 5, lineSpacing: 3) {
                        ForEach(Array(castList.enumerated()), id: \.offset) { index, actor in
                            HStack(spacing: 3) {
                                searchableLink(actor)
                                if index < castList.count - 1 {
                                    Text("·").font(.caption2).foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }
                .font(.caption)
            }

            if !info.studio.isEmpty {
                LabeledContent("Studio") {
                    searchableLink(info.studio)
                }
                .font(.caption)
            }

            if !info.genres.isEmpty || !info.tags.isEmpty {
                MetadataFlowLayout(spacing: 5, lineSpacing: 5) {
                    ForEach(Array((info.genres + info.tags).prefix(10).enumerated()), id: \.offset) { _, tag in
                        Button {
                            model.searchInCurrentFolder(tag)
                        } label: {
                            Text(tag)
                                .font(.caption2)
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(chip.opacity(dark ? 0.25 : 0.15), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !info.plot.isEmpty {
                Text(info.plot)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleExpanded)
            }
        }
    }

    private func updateStarRatingDirectly(_ newRating: Double?) {
        guard canEditLocalNFO && !savingNFO else { return }
        var updated = displayMetadata
        if updated.title.isEmpty {
            updated.title = URL(fileURLWithPath: model.path).deletingPathExtension().lastPathComponent
        }
        updated.rating = newRating
        let path = model.path
        let target = resolvedNFOURL
        let revision = nfoModification
        let contents = nfoContents
        let expectsMissing = target == nil
        savingNFO = true
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
            nfo = updated
        }
        MediaNFOCache.shared.store(path, value: updated)
        Task {
            defer { savingNFO = false }
            guard let savedURL = try? await MediaNFOCache.shared.saveLocalMetadata(
                updated,
                forMediaPath: path,
                preferredNFOURL: target,
                expectedModification: revision,
                expectedContents: contents,
                expectsMissing: expectsMissing
            ) else { return }
            guard model.path == path else { return }
            resolvedNFOURL = savedURL
            let freshContents = await Task.detached(priority: .utility) { MediaNFOCache.readLocalNFO(savedURL) }.value
            guard model.path == path else { return }
            nfoContents = freshContents
            if let freshContents, let fresh = NFOParser.parse(freshContents) {
                nfo = fresh
                MediaNFOCache.shared.store(path, value: fresh)
            }
            nfoModification = (try? savedURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? ((try? FileManager.default.attributesOfItem(atPath: savedURL.path)[.modificationDate]) as? Date)
        }
    }

    private func loadCoverAndTheme(for path: String) async {
        guard !path.isEmpty else {
            loadedCoverPath = ""
            coverImage = nil
            artworkTheme = nil
            return
        }
        if loadedCoverPath == path, coverImage != nil { return }
        var hasImmediateForPath = false
        if loadedCoverPath != path {
            loadedCoverPath = path
            let dedicatedHit = QueueMetadataCache.cachedDedicatedArtwork(path)
            if let immediateImage = dedicatedHit.image ?? ThumbnailImageCache.shared.lookup(path)?.image {
                hasImmediateForPath = true
                coverImage = immediateImage
                artworkTheme = MediaArtworkTheme.resolve(for: path, image: immediateImage)
                if dedicatedHit.found && dedicatedHit.image != nil {
                    return
                }
            } else if let cachedTheme = MediaArtworkTheme.cached(for: path) {
                artworkTheme = cachedTheme
            }
        }

        if path.hasPrefix("/") {
            let posterAndTheme: (NSImage, MediaArtworkTheme?)? = await Task.detached(priority: .userInitiated) {
                guard let poster = QueueMetadataCache.detailArtwork(path) else { return nil }
                let theme = MediaArtworkTheme.resolve(for: path, image: poster)
                return (poster, theme)
            }.value
            guard !Task.isCancelled, model.path == path else { return }
            if let (poster, theme) = posterAndTheme {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                    coverImage = poster
                    artworkTheme = theme
                }
                return
            }
            if hasImmediateForPath { return }
            let metadata = await QueueMetadataCache.shared.read(path, cover: true, priority: .detail)
            guard !Task.isCancelled, model.path == path else { return }
            guard let data = metadata.cover else {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.20)) {
                    coverImage = nil
                    artworkTheme = nil
                }
                return
            }
            let decodedAndTheme: (NSImage, MediaArtworkTheme?)? = await Task.detached(priority: .userInitiated) {
                guard let image = ThumbnailImageCache.decodeImage(from: data, maxPixels: 900) else { return nil }
                let theme = MediaArtworkTheme.resolve(for: path, image: image)
                return (image, theme)
            }.value
            guard !Task.isCancelled, model.path == path, let (image, theme) = decodedAndTheme else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                coverImage = image
                artworkTheme = theme
            }
        } else if let entry = model.remoteEntries[path] {
            let metadata = await model.remoteMetadata.read(entry, cover: true,
                allowLoad: !model.remoteMetadataDeferred, priorityRevision: model.metadataPriorityRevision)
            guard !Task.isCancelled, model.path == path else { return }
            guard let data = metadata.cover else {
                if !hasImmediateForPath {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.20)) {
                        coverImage = nil
                        artworkTheme = nil
                    }
                }
                return
            }
            let decodedAndTheme: (NSImage, MediaArtworkTheme?)? = await Task.detached(priority: .userInitiated) {
                guard let image = ThumbnailImageCache.decodeImage(from: data, maxPixels: 900) else { return nil }
                let theme = MediaArtworkTheme.resolve(for: path, image: image)
                return (image, theme)
            }.value
            guard !Task.isCancelled, model.path == path, let (image, theme) = decodedAndTheme else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                coverImage = image
                artworkTheme = theme
            }
        }
    }

    private func loadNFO(for path: String) async {
        guard !path.isEmpty else {
            nfo = nil
            resolvedNFOURL = nil
            nfoModification = nil
            nfoContents = nil
            return
        }
        let cached = MediaNFOCache.shared.lookup(path)
        if cached.found, nfo == nil {
            nfo = cached.value
        }
        if path.hasPrefix("/") {
            let discovered = await MediaNFOCache.shared.localSnapshot(for: path)
            guard !Task.isCancelled, model.path == path else { return }
            let primaryMeta = discovered.metadata
            MediaNFOCache.shared.store(path, value: primaryMeta)
            nfo = primaryMeta
            resolvedNFOURL = discovered.nfoURL
            nfoModification = discovered.modification
            nfoContents = discovered.contents
        } else if let remote = model.remoteEntries[path], case .webDAV(let creds) = remote.origin {
            resolvedNFOURL = nil
            nfoModification = nil
            nfoContents = nil
            let nfoCandidate = remote.item.url.deletingPathExtension().appendingPathExtension("nfo")
            let loaded = await MediaNFOCache.shared.metadata(
                for: remote.item.id,
                localMediaURL: nil,
                nfoURL: nfoCandidate,
                isFolder: false,
                credentials: creds
            )
            guard !Task.isCancelled, model.path == path else { return }
            MediaNFOCache.shared.store(path, value: loaded)
            nfo = loaded
        } else {
            nfo = nil
            resolvedNFOURL = nil
            nfoModification = nil
            nfoContents = nil
        }
    }

    private func handleCoverDidChange(_ note: Notification) {
        guard let changedPath = note.object as? String,
              !model.path.isEmpty,
              changedPath == model.path || URL(fileURLWithPath: changedPath).standardizedFileURL == URL(fileURLWithPath: model.path).standardizedFileURL else { return }
        let path = model.path
        Task { await onlineArtwork.load(path: path, url: onlineMovies.movie(for: path)?.posterURL) }
        let updatedCover = QueueMetadataCache.cachedDedicatedArtwork(path).image ?? ThumbnailImageCache.shared.lookup(path)?.image
        let updatedTheme = updatedCover.flatMap { MediaArtworkTheme.resolve(for: path, image: $0) } ?? MediaArtworkTheme.cached(for: path)
        loadedCoverPath = path
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
            if let updatedCover { coverImage = updatedCover }
            if let updatedTheme { artworkTheme = updatedTheme }
        }
    }

    private func handleNFODidChange(_ note: Notification) {
        guard let changedPath = note.object as? String,
              !model.path.isEmpty,
              changedPath == model.path || URL(fileURLWithPath: changedPath).standardizedFileURL == URL(fileURLWithPath: model.path).standardizedFileURL else { return }
        Task {
            await loadNFO(for: model.path)
        }
    }
}

private struct NFOStarRatingPicker: View {
    let ratingOutOfTen: Double?
    let editable: Bool
    var onSelectRating: (Double?) -> Void
    @State private var hoverStar: Double? = nil
    private static let totalStripWidth: CGFloat = 5 * 22 + 4 * 3

    private var activeStarsOutOfFive: Double {
        if let hoverStar { return hoverStar }
        guard let ratingOutOfTen, ratingOutOfTen > 0 else { return 0 }
        return min(5.0, max(0.0, ratingOutOfTen / 2.0))
    }

    private func pointsForX(_ x: CGFloat) -> Int {
        let clamped = min(max(0, x), Self.totalStripWidth - 0.01)
        let slot = Int((clamped / Self.totalStripWidth) * 10.0)
        return min(10, max(1, slot + 1))
    }

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 3) {
                ForEach(1...5, id: \.self) { star in
                    let fillLevel = activeStarsOutOfFive - Double(star - 1)
                    let symbol: String = {
                        if fillLevel >= 0.75 { return "star.fill" }
                        if fillLevel >= 0.25 { return "star.leadinghalf.filled" }
                        return "star"
                    }()
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(fillLevel >= 0.25 ? Color.yellow : Color.secondary.opacity(0.45))
                        .frame(width: 22, height: 24)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard editable else { return }
                switch phase {
                case .active(let location):
                    let nextHover = Double(pointsForX(location.x)) * 0.5
                    if hoverStar != nextHover { hoverStar = nextHover }
                case .ended:
                    if hoverStar != nil { hoverStar = nil }
                }
            }
            .onTapGesture { location in
                guard editable else { return }
                onSelectRating(Double(pointsForX(location.x)))
            }

            if let ratingOutOfTen, ratingOutOfTen > 0 {
                Text(String(format: "%.1f / 10", ratingOutOfTen))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                if editable {
                    Button {
                        onSelectRating(nil)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text("Unrated")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

struct InformationValueStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            configuration.label.foregroundStyle(.primary)
            Spacer(minLength: 4)
            configuration.content.foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MetadataFlowLayout: Layout {
    var alignment: HorizontalAlignment = .leading
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    struct RowItem {
        let index: Int
        let size: CGSize
    }

    struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    struct CacheData {
        var lastMaxWidth: CGFloat = -1
        var subviewCount: Int = -1
        var rows: [Row] = []
        var maxRowWidth: CGFloat = 0
        var totalHeight: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> CacheData {
        CacheData()
    }

    private func resolveLayout(maxWidth: CGFloat, subviews: Subviews, cache: inout CacheData) {
        let normalizedWidth = maxWidth.isFinite ? maxWidth.rounded(.toNearestOrAwayFromZero) : .infinity
        if cache.subviewCount == subviews.count && cache.lastMaxWidth == normalizedWidth {
            return
        }
        var rows: [Row] = []
        var currentRow = Row()

        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil))
            let nextWidth = currentRow.items.isEmpty ? size.width : currentRow.width + spacing + size.width
            if !currentRow.items.isEmpty && nextWidth > maxWidth {
                rows.append(currentRow)
                currentRow = Row(items: [RowItem(index: index, size: size)], width: size.width, height: size.height)
            } else {
                currentRow.items.append(RowItem(index: index, size: size))
                currentRow.width = nextWidth
                currentRow.height = max(currentRow.height, size.height)
            }
        }
        if !currentRow.items.isEmpty {
            rows.append(currentRow)
        }

        let maxRowWidth = rows.reduce(CGFloat(0)) { max($0, $1.width) }
        let totalHeight = rows.enumerated().reduce(CGFloat(0)) { partial, pair in
            partial + pair.element.height + (pair.offset > 0 ? lineSpacing : 0)
        }
        cache.lastMaxWidth = normalizedWidth
        cache.subviewCount = subviews.count
        cache.rows = rows
        cache.maxRowWidth = maxRowWidth
        cache.totalHeight = totalHeight
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        resolveLayout(maxWidth: maxWidth, subviews: subviews, cache: &cache)
        let fittedWidth = maxWidth.isFinite ? min(maxWidth, cache.maxRowWidth) : cache.maxRowWidth
        return CGSize(width: fittedWidth, height: cache.totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        resolveLayout(maxWidth: bounds.width, subviews: subviews, cache: &cache)
        var currentY = bounds.minY

        for row in cache.rows {
            let startX: CGFloat
            switch alignment {
            case .trailing:
                startX = bounds.maxX - row.width
            case .center:
                startX = bounds.minX + (bounds.width - row.width) * 0.5
            default:
                startX = bounds.minX
            }

            var currentX = startX
            for item in row.items {
                guard item.index < subviews.count else { continue }
                subviews[item.index].place(
                    at: CGPoint(x: currentX, y: currentY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                currentX += item.size.width + spacing
            }
            currentY += row.height + lineSpacing
        }
    }
}

extension PlayerModel {
    func searchInCurrentFolder(_ rawTerm: String) {
        let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        if miniPlayer {
            windowModes.restore(self) { [weak self] in
                self?.searchInCurrentFolder(term)
            }
            return
        }
        let folderURL: URL? = path.hasPrefix("/") ? URL(fileURLWithPath: path).deletingLastPathComponent() : nil
        withAnimation(.spring(duration: 0.34, bounce: 0.14)) {
            sidebarTab = "queue"
            quickSettings = false
            queuePopover = false
            inspector = true
        }
        NotificationCenter.default.post(
            name: .browserSearchCurrentFolder,
            object: self,
            userInfo: ["query": term, "folderURL": folderURL as Any]
        )
    }

    func canRevealInFileBrowser(path targetPath: String? = nil) -> Bool {
        let resolved = targetPath ?? path
        guard !resolved.isEmpty else { return false }
        if resolved.hasPrefix("/") { return true }
        if let remote = remoteEntries[resolved], case .webDAV = remote.origin {
            return true
        }
        return false
    }

    func revealInFileBrowser(path targetPath: String? = nil) {
        let resolved = targetPath ?? path
        guard canRevealInFileBrowser(path: resolved) else { return }
        if miniPlayer {
            windowModes.restore(self) { [weak self] in
                self?.revealInFileBrowser(path: resolved)
            }
            return
        }
        var info: [String: Any] = [:]
        if resolved.hasPrefix("/") {
            let fileURL = URL(fileURLWithPath: resolved).standardizedFileURL
            info["fileURL"] = fileURL
            info["folderURL"] = fileURL.deletingLastPathComponent()
            info["entryID"] = fileURL.path
        } else if let remote = remoteEntries[resolved], case .webDAV(let credentials) = remote.origin {
            var folderURL = remote.item.url.deletingLastPathComponent()
            if !folderURL.path.hasSuffix("/") { folderURL.appendPathComponent("") }
            info["davItem"] = remote.item
            info["davCredentials"] = credentials
            info["davFolderURL"] = folderURL
            info["entryID"] = remote.item.id
        } else {
            return
        }
        withAnimation(.spring(duration: 0.34, bounce: 0.14)) {
            sidebarTab = "queue"
            quickSettings = false
            queuePopover = false
            inspector = true
        }
        NotificationCenter.default.post(
            name: .browserRevealMediaItem,
            object: self,
            userInfo: info
        )
    }
}

struct InformationSectionCard<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content
    init(_ title: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.content = content
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            VStack(alignment: .leading, spacing: 10) { content() }
                .font(.callout)
                .labeledContentStyle(InformationValueStyle())
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.quaternary.opacity(0.35))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
        )
    }
}


struct VideoInformationMetadataSections: View {
    @ObservedObject private var onlineMovies = OnlineMovieLibrary.shared
    @StateObject private var onlineArtwork = OnlineSummaryArtwork()
    @ObservedObject var model: PlayerModel
    let telemetry: PlayerTelemetryState
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var nfo: MediaNFOMetadata? = nil
    @State private var resolvedNFOURL: URL? = nil
    @State private var nfoModification: Date? = nil
    @State private var nfoContents: Data? = nil
    @State private var editingMediaPath = ""
    @State private var savingNFO = false
    @State private var nfoSourceName: String = ""
    @State private var sidecarSubtitles: [URL] = []
    @State private var informationCover: NSImage? = nil
    @State private var artworkTheme: MediaArtworkTheme? = nil
    @State private var loadedCoverPath: String = ""
    @Environment(\.colorScheme) private var informationColorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var isEditingNFO = false
    @State private var saveError: String = ""
    @State private var draftTitle = ""
    @State private var draftOriginalTitle = ""
    @State private var draftYear = ""
    @State private var draftRating: Double? = nil
    @State private var draftMPAA = ""
    @State private var draftRuntime = ""
    @State private var draftDirectors = ""
    @State private var draftActors = ""
    @State private var draftStudio = ""
    @State private var draftGenres = ""
    @State private var draftTags = ""
    @State private var draftPlot = ""

    init(model: PlayerModel, active: Bool = true) {
        self.model = model
        self.telemetry = model.telemetry
        self.active = active
        let path = model.path
        if !path.isEmpty {
            let dedicatedHit = QueueMetadataCache.cachedDedicatedArtwork(path)
            let immediateCover = dedicatedHit.image ?? ThumbnailImageCache.shared.lookup(path)?.image
            let immediateTheme = immediateCover.flatMap { MediaArtworkTheme.resolve(for: path, image: $0) } ?? MediaArtworkTheme.cached(for: path)
            let cachedNFO = MediaNFOCache.shared.lookup(path)
            _informationCover = State(initialValue: immediateCover)
            _artworkTheme = State(initialValue: immediateTheme)
            _loadedCoverPath = State(initialValue: (dedicatedHit.found && dedicatedHit.image != nil) ? path : "")
            _nfo = State(initialValue: cachedNFO.found ? cachedNFO.value : nil)
        }
    }

    private var canEditLocalNFO: Bool {
        model.path.hasPrefix("/")
    }

    private struct SubtitleTrackDetail: Identifiable {
        let id: Int
        let label: String
        let codec: String
        let lang: String
        let isExternal: Bool
        let externalFilename: String
        let isPrimary: Bool
        let isSecondary: Bool
    }

    private var subtitleTrackDetails: [SubtitleTrackDetail] {
        let _ = active ? telemetry.revision : 0
        let rawTracks = model.snapshot["track-list"] as? [[String: Any]] ?? []
        let subDicts = rawTracks.filter { $0["type"] as? String == "sub" }
        if !subDicts.isEmpty {
            return subDicts.compactMap { t -> SubtitleTrackDetail? in
                guard let id = t["id"] as? Int else { return nil }
                let idString = String(id)
                let title = (t["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let lang = (t["lang"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let codec = (t["codec"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
                let isExternal = (t["external"] as? Bool) == true
                let extFile = (t["external-filename"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
                let displayLabel = !title.isEmpty ? title : (!extFile.isEmpty ? extFile : (!lang.isEmpty ? lang.uppercased() : "Track \(id)"))
                return SubtitleTrackDetail(
                    id: id,
                    label: displayLabel,
                    codec: codec,
                    lang: lang,
                    isExternal: isExternal,
                    externalFilename: extFile,
                    isPrimary: model.subtitleID == idString,
                    isSecondary: model.secondarySubtitleID == idString
                )
            }
        }
        return model.subtitles.map { track in
            let idString = String(track.id)
            return SubtitleTrackDetail(
                id: track.id,
                label: track.title,
                codec: "",
                lang: "",
                isExternal: false,
                externalFilename: "",
                isPrimary: model.subtitleID == idString,
                isSecondary: model.secondarySubtitleID == idString
            )
        }
    }

    private var hasSubtitleInfo: Bool {
        !model.subtitles.isEmpty || !sidecarSubtitles.isEmpty || model.liveCaptionPlacement != "off"
    }

    var body: some View {
        OnlineMovieControls(model: model)
        Group {
            metadataCard

            if hasSubtitleInfo {
                let details = subtitleTrackDetails
                InformationSectionCard("Subtitles") {
                    let primaryTrack = details.first(where: \.isPrimary)
                    LabeledContent("Primary subtitle", value: formattedTrackSummary(primaryTrack, fallbackID: model.subtitleID))

                    if model.secondarySubtitleID != "no" || details.count > 1 {
                        let secondaryTrack = details.first(where: \.isSecondary)
                        LabeledContent(
                            "Secondary subtitle",
                            value: formattedTrackSummary(secondaryTrack, fallbackID: model.secondarySubtitleID)
                        )
                    }

                    if model.liveCaptionPlacement != "off" {
                        LabeledContent("Live captions", value: model.liveCaptionPlacement.capitalized)
                    }

                    DisclosureGroup("Track Details") {
                    if !details.isEmpty {
                        LabeledContent("Loaded tracks", value: "\(details.count)")
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(details) { track in
                                HStack(spacing: 6) {
                                    Text("#\(track.id)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 22, alignment: .leading)
                                    Text(track.label)
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if !track.lang.isEmpty {
                                        Text(track.lang.uppercased())
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if !track.codec.isEmpty {
                                        Text(track.codec)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.primary.opacity(0.08), in: Capsule())
                                    }
                                    Text(track.isExternal ? String(localized: "External") : String(localized: "Embedded"))
                                        .font(.caption2)
                                        .foregroundStyle(track.isExternal ? Color.accentColor : Color.secondary)
                                }
                            }
                        }
                    }

                    if !sidecarSubtitles.isEmpty {
                        LabeledContent(
                            "Sidecar subtitle files",
                            value: sidecarSubtitles.map(\.lastPathComponent).joined(separator: " · ")
                        )
                    }
                }
            }
            }
        }
        .task(id: "online-info|\(model.path)|\(active)|\(onlineMovies.movie(for: model.path)?.posterURL?.absoluteString ?? "")") {
            guard active else { return }
            await onlineArtwork.load(path: model.path, url: onlineMovies.movie(for: model.path)?.posterURL)
        }
        .task(id: "cover|\(model.path)|\(active)|\(model.path.hasPrefix("/") ? false : model.remoteMetadataDeferred)") {
            guard active else { return }
            let path = model.path
            guard !path.isEmpty else {
                loadedCoverPath = ""
                informationCover = nil
                artworkTheme = nil
                return
            }
            // Do not wipe or reload when the cover for this path is already displayed.
            if loadedCoverPath == path, informationCover != nil {
                return
            }
            var hasImmediateForPath = false
            if loadedCoverPath != path {
                loadedCoverPath = path
                // Synchronously seed from in-memory caches so opening a file with a cached
                // cover or browser thumbnail shows its cover and theme on the very first frame.
                let dedicatedHit = QueueMetadataCache.cachedDedicatedArtwork(path)
                if let immediateImage = dedicatedHit.image ?? ThumbnailImageCache.shared.lookup(path)?.image {
                    hasImmediateForPath = true
                    informationCover = immediateImage
                    artworkTheme = MediaArtworkTheme.resolve(for: path, image: immediateImage)
                    if dedicatedHit.found && dedicatedHit.image != nil {
                        return
                    }
                } else if let cachedTheme = MediaArtworkTheme.cached(for: path) {
                    artworkTheme = cachedTheme
                }
            }

            if path.hasPrefix("/") {
                let posterAndTheme: (NSImage, MediaArtworkTheme?)? = await Task.detached(priority: .userInitiated) {
                    guard let poster = QueueMetadataCache.detailArtwork(path) else { return nil }
                    let theme = MediaArtworkTheme.resolve(for: path, image: poster)
                    return (poster, theme)
                }.value
                guard !Task.isCancelled, model.path == path else { return }
                if let (poster, theme) = posterAndTheme {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                        informationCover = poster
                        artworkTheme = theme
                    }
                    return
                }
                if hasImmediateForPath { return }
                let metadata = await QueueMetadataCache.shared.read(path, cover: true, priority: .detail)
                guard !Task.isCancelled, model.path == path else { return }
                guard let data = metadata.cover else {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.20)) {
                        informationCover = nil
                        artworkTheme = nil
                    }
                    return
                }
                let decodedAndTheme: (NSImage, MediaArtworkTheme?)? = await Task.detached(priority: .userInitiated) {
                    guard let image = ThumbnailImageCache.decodeImage(from: data, maxPixels: 900) else { return nil }
                    let theme = MediaArtworkTheme.resolve(for: path, image: image)
                    return (image, theme)
                }.value
                guard !Task.isCancelled, model.path == path, let (image, theme) = decodedAndTheme else { return }
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                    informationCover = image
                    artworkTheme = theme
                }
            } else if let entry = model.remoteEntries[path] {
                let metadata = await model.remoteMetadata.read(entry, cover: true,
                    allowLoad: !model.remoteMetadataDeferred, priorityRevision: model.metadataPriorityRevision)
                guard !Task.isCancelled, model.path == path else { return }
                guard let data = metadata.cover else {
                    if !hasImmediateForPath {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.20)) {
                            informationCover = nil
                            artworkTheme = nil
                        }
                    }
                    return
                }
                let decodedAndTheme: (NSImage, MediaArtworkTheme?)? = await Task.detached(priority: .userInitiated) {
                    guard let image = ThumbnailImageCache.decodeImage(from: data, maxPixels: 900) else { return nil }
                    let theme = MediaArtworkTheme.resolve(for: path, image: image)
                    return (image, theme)
                }.value
                guard !Task.isCancelled, model.path == path, let (image, theme) = decodedAndTheme else { return }
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                    informationCover = image
                    artworkTheme = theme
                }
            }
        }
        .task(id: "\(model.path)|\(active)") {
            // Tab switches must not discard a draft or replace its conflict baseline.
            if isEditingNFO && editingMediaPath == model.path { return }
            isEditingNFO = false
            saveError = ""
            guard active, !model.path.isEmpty else {
                if model.path.isEmpty {
                    nfo = nil
                    resolvedNFOURL = nil
                    nfoModification = nil
                    nfoContents = nil
                    nfoSourceName = ""
                    sidecarSubtitles = []
                }
                return
            }
            await loadCurrentMediaNFOAndSubtitles(for: model.path)
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaCoverDidChange)) { note in
            guard let changedPath = note.object as? String,
                  !model.path.isEmpty,
                  changedPath == model.path || URL(fileURLWithPath: changedPath).standardizedFileURL == URL(fileURLWithPath: model.path).standardizedFileURL else { return }
            let path = model.path
            Task { await onlineArtwork.load(path: path, url: onlineMovies.movie(for: path)?.posterURL) }
            let updatedCover = QueueMetadataCache.cachedDedicatedArtwork(path).image ?? ThumbnailImageCache.shared.lookup(path)?.image
            let updatedTheme = updatedCover.flatMap { MediaArtworkTheme.resolve(for: path, image: $0) } ?? MediaArtworkTheme.cached(for: path)
            loadedCoverPath = path
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) {
                if let updatedCover { informationCover = updatedCover }
                if let updatedTheme { artworkTheme = updatedTheme }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaNFODidChange)) { note in
            guard let changedPath = note.object as? String,
                  !model.path.isEmpty,
                  changedPath == model.path || URL(fileURLWithPath: changedPath).standardizedFileURL == URL(fileURLWithPath: model.path).standardizedFileURL else { return }
            Task {
                await loadCurrentMediaNFOAndSubtitles(for: model.path)
            }
        }
    }

    private var displayMetadata: MediaNFOMetadata {
        CurrentMediaMetadataResolver.resolve(nfo: nfo,
            raw: model.snapshot["metadata"] as? [String: String] ?? [:],
            fallbackTitle: model.path.isEmpty ? "" : model.title, online: onlineMovies.movie(for: model.path))
    }

    private var metadataDuration: String {
        if let minutes = displayMetadata.runtimeMinutes { return String(localized: "\(minutes) min") }
        guard model.duration.isFinite, model.duration > 0 else { return "N/A" }
        let seconds = Int(min(model.duration, Double(Int32.max)))
        return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    @ViewBuilder
    private func searchableMetadataLink(_ text: String) -> some View {
        Button {
            model.searchInCurrentFolder(text)
        } label: {
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Search in current folder"))
    }

    private var metadataCard: some View {
        let info = displayMetadata
        let dark = informationColorScheme == .dark
        let onlineImage = onlineArtwork.image(for: model.path, url: onlineMovies.movie(for: model.path)?.posterURL)
        let awaitingOnline = onlineArtwork.awaitingImage(path: model.path, url: onlineMovies.movie(for: model.path)?.posterURL)
        let informationCover = onlineImage ?? (awaitingOnline ? nil : self.informationCover)
        let artworkTheme = onlineImage != nil ? onlineArtwork.theme(for: model.path, url: onlineMovies.movie(for: model.path)?.posterURL) : (awaitingOnline ? nil : self.artworkTheme)
        let chip = artworkTheme?.chip(dark: dark) ?? Color.primary
        return VStack(alignment: .leading, spacing: 10) {
            if awaitingOnline {
                ProgressView().frame(maxWidth: .infinity).frame(height: 180)
            } else if let informationCover {
                MediaDetailCover(image: informationCover, maximumHeight: 460, cornerRadius: 12)
                    .transition(.opacity)
            }
            if !info.title.isEmpty {
                Text(info.title).font(.title3.weight(.bold))
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            if !info.originalTitle.isEmpty && info.originalTitle != info.title {
                Text(info.originalTitle).font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Label(metadataDuration, systemImage: "clock").monospacedDigit()
                Spacer()
                HStack(spacing: 7) {
                    if !info.mpaa.isEmpty {
                        Text(info.mpaa).font(.caption2.weight(.medium))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.secondary.opacity(0.45), lineWidth: 0.5) }
                    }
                    if !info.year.isEmpty {
                        Button {
                            model.searchInCurrentFolder(info.year)
                        } label: {
                            Text(info.year)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Search in current folder"))
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }.font(.caption).foregroundStyle(.secondary)
            if isEditingNFO {
                NFOStarRatingPicker(ratingOutOfTen: draftRating, editable: true) { draftRating = $0 }
                nfoEditorFields
            } else {
                if info.rating != nil || canEditLocalNFO {
                    NFOStarRatingPicker(ratingOutOfTen: info.rating, editable: canEditLocalNFO) { updateStarRatingDirectly($0) }
                }
                if !info.directors.isEmpty {
                    LabeledContent("Director") {
                        MetadataFlowLayout(alignment: .trailing, spacing: 6, lineSpacing: 4) {
                            ForEach(Array(info.directors.enumerated()), id: \.offset) { index, director in
                                HStack(spacing: 4) {
                                    searchableMetadataLink(director)
                                    if index < info.directors.count - 1 {
                                        Text("/").font(.caption).foregroundStyle(.tertiary)
                                    }
                                }
                            }
                        }
                    }
                }
                if !info.actors.isEmpty {
                    let castList = Array(info.actors.prefix(10))
                    LabeledContent(model.audioOnly ? "Artist" : "Cast") {
                        MetadataFlowLayout(alignment: .trailing, spacing: 6, lineSpacing: 4) {
                            ForEach(Array(castList.enumerated()), id: \.offset) { index, actor in
                                HStack(spacing: 4) {
                                    searchableMetadataLink(actor)
                                    if index < castList.count - 1 {
                                        Text("·").font(.caption).foregroundStyle(.tertiary)
                                    }
                                }
                            }
                        }
                    }
                }
                if !info.studio.isEmpty {
                    LabeledContent("Studio") {
                        searchableMetadataLink(info.studio)
                    }
                }
                if !info.genres.isEmpty || !info.tags.isEmpty {
                    MetadataFlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(Array((info.genres + info.tags).enumerated()), id: \.offset) { _, tag in
                            Button {
                                model.searchInCurrentFolder(tag)
                            } label: {
                                Text(tag)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(chip.opacity(dark ? 0.25 : 0.15), in: Capsule())
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                                    )
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .help(String(localized: "Search in current folder"))
                        }
                    }
                }
                if !info.plot.isEmpty { Text(info.plot).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                HStack(alignment: .center, spacing: 8) {
                    if !nfoSourceName.isEmpty {
                        Text(nfoSourceName).font(.caption2).foregroundStyle(.tertiary)
                            .lineLimit(1).truncationMode(.middle).help(nfoSourceName)
                    }
                    Spacer(minLength: 0)
                    if canEditLocalNFO {
                        Button("Edit Metadata…", systemImage: "square.and.pencil", action: beginEditingNFO)
                            .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.small)
                            .help("Edit Metadata…").accessibilityLabel("Edit Metadata…")
                    }
                }
            }
        }
        .labeledContentStyle(InformationValueStyle())
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
            if reduceTransparency {
                shape.fill(Color(nsColor: .windowBackgroundColor))
            } else {
                shape
                    .fill(dark ? Color.black.opacity(0.18) : Color.white.opacity(0.14))
                    .glassEffect(.regular, in: shape)
            }
            LinearGradient(
                colors: artworkTheme?.colors(dark: dark) ?? [.clear, .clear, .clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .opacity(artworkTheme == nil ? 0 : (reduceTransparency ? 1 : 0.34))
            .clipShape(shape)
            shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: informationCover != nil)
        .animation(reduceMotion ? nil : .smooth(duration: 0.36), value: artworkTheme)
        .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.06), value: isEditingNFO)
    }

    @ViewBuilder
    private var nfoEditorFields: some View {
        Group {
            TextField("Title", text: $draftTitle)
            TextField("Original title", text: $draftOriginalTitle)
            TextField("Year", text: $draftYear)
            TextField("Director (separate with / or ,)", text: $draftDirectors)
            TextField("Cast (separate with / or ,)", text: $draftActors)
            TextField("Genre (separate with / or ,)", text: $draftGenres)
            TextField("Tags (separate with / or ,)", text: $draftTags)
            TextField("Studio", text: $draftStudio)
            TextField("Content rating (MPAA)", text: $draftMPAA)
            TextField("Runtime (minutes)", text: $draftRuntime)
            TextField("Plot", text: $draftPlot, axis: .vertical)
                .lineLimit(3...6)
        }
        .compatibleTextInputBorder()
        if !saveError.isEmpty {
            Text(saveError)
                .font(.caption)
                .foregroundStyle(.red)
        }
        HStack(spacing: 8) {
            Spacer()
            Button("Cancel") {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.05)) {
                    isEditingNFO = false
                    saveError = ""
                }
            }
            .controlSize(.small)

            Button("Save") {
                saveEditedNFO()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }

    private func beginEditingNFO() {
        editingMediaPath = model.path
        let current = displayMetadata
        let fallbackTitle = URL(fileURLWithPath: model.path).deletingPathExtension().lastPathComponent
        draftTitle = current.title.isEmpty ? fallbackTitle : current.title
        draftOriginalTitle = current.originalTitle
        draftYear = current.year
        draftRating = current.rating
        draftMPAA = current.mpaa
        draftRuntime = current.runtimeMinutes.map(String.init) ?? ""
        draftDirectors = current.directors.joined(separator: " / ")
        draftActors = current.actors.joined(separator: " / ")
        draftStudio = current.studio
        draftGenres = current.genres.joined(separator: " / ")
        draftTags = current.tags.joined(separator: " / ")
        draftPlot = current.plot
        saveError = ""
        withAnimation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.06)) {
            isEditingNFO = true
        }
    }

    private func splitListInput(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: "/,，、·;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func updateStarRatingDirectly(_ newRating: Double?) {
        guard canEditLocalNFO && !savingNFO else { return }
        var updated = displayMetadata
        if updated.title.isEmpty {
            updated.title = URL(fileURLWithPath: model.path).deletingPathExtension().lastPathComponent
        }
        updated.rating = newRating
        persistNFO(updated, closeEditor: false)
    }

    private func saveEditedNFO() {
        guard canEditLocalNFO && !savingNFO else { return }
        var updated = MediaNFOMetadata()
        let fallbackTitle = URL(fileURLWithPath: model.path).deletingPathExtension().lastPathComponent
        updated.title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if updated.title.isEmpty { updated.title = fallbackTitle }
        updated.originalTitle = draftOriginalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.year = draftYear.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.rating = draftRating
        updated.mpaa = draftMPAA.trimmingCharacters(in: .whitespacesAndNewlines)
        let runtimeTrimmed = draftRuntime.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.runtimeMinutes = Int(runtimeTrimmed)
        updated.directors = splitListInput(draftDirectors)
        updated.actors = splitListInput(draftActors)
        updated.studio = draftStudio.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.genres = splitListInput(draftGenres)
        updated.tags = splitListInput(draftTags)
        updated.plot = draftPlot.trimmingCharacters(in: .whitespacesAndNewlines)

        persistNFO(updated, closeEditor: true)
    }

    private func persistNFO(_ updated: MediaNFOMetadata, closeEditor: Bool) {
        let path = model.path
        let target = resolvedNFOURL
        let revision = nfoModification
        let contents = nfoContents
        let expectsMissing = target == nil
        savingNFO = true
        Task {
            defer { savingNFO = false }
            do {
                let savedURL = try await MediaNFOCache.shared.saveLocalMetadata(updated,
                    forMediaPath: path, preferredNFOURL: target, expectedModification: revision,
                    expectedContents: contents, expectsMissing: expectsMissing)
                guard model.path == path else { return }
                nfo = updated; resolvedNFOURL = savedURL
                let contents = await Task.detached(priority: .utility) { MediaNFOCache.readLocalNFO(savedURL) }.value
                guard model.path == path else { return }
                nfoContents = contents
                if let contents, let fresh = NFOParser.parse(contents) { nfo = fresh }
                nfoModification = (try? FileManager.default.attributesOfItem(atPath: savedURL.path)[.modificationDate]) as? Date
                nfoSourceName = savedURL.lastPathComponent
                if closeEditor { isEditingNFO = false }
                saveError = ""
            } catch {
                guard model.path == path else { return }
                saveError = error.localizedDescription
            }
        }
    }

    private func formattedTrackSummary(_ track: SubtitleTrackDetail?, fallbackID: String) -> String {
        guard fallbackID != "no" else { return String(localized: "Off") }
        guard let track else { return "Track \(fallbackID)" }
        var parts: [String] = [track.label]
        if !track.lang.isEmpty && !track.label.localizedCaseInsensitiveContains(track.lang) {
            parts.append(track.lang.uppercased())
        }
        if !track.codec.isEmpty {
            parts.append(track.codec)
        }
        parts.append(track.isExternal ? String(localized: "External") : String(localized: "Embedded"))
        return parts.joined(separator: " · ")
    }

    private func loadCurrentMediaNFOAndSubtitles(for path: String) async {
        if path.hasPrefix("/") {
            let discovered = await MediaNFOCache.shared.localSnapshot(for: path)
            guard !Task.isCancelled, model.path == path else { return }
            let subs = await Task.detached(priority: .utility) {
                FolderMedia.matchingSubtitles(for: URL(fileURLWithPath: path)).all
            }.value
            guard !Task.isCancelled, model.path == path else { return }
            sidecarSubtitles = subs
            let primaryMeta = discovered.metadata
            MediaNFOCache.shared.store(path, value: primaryMeta)
            nfo = primaryMeta
            resolvedNFOURL = discovered.nfoURL
            nfoModification = discovered.modification
            nfoContents = discovered.contents
            nfoSourceName = (discovered.nfoURL ?? discovered.showNFOURL)?.lastPathComponent ?? ""
        } else if let remote = model.remoteEntries[path], case .webDAV(let creds) = remote.origin {
            sidecarSubtitles = []
            resolvedNFOURL = nil
            let remoteURL = remote.item.url
            let nfoCandidate = remoteURL.deletingPathExtension().appendingPathExtension("nfo")
            let loaded = await MediaNFOCache.shared.metadata(
                for: remote.item.id,
                localMediaURL: nil,
                nfoURL: nfoCandidate,
                isFolder: false,
                credentials: creds
            )
            guard !Task.isCancelled, model.path == path else { return }
            MediaNFOCache.shared.store(path, value: loaded)
            nfo = loaded
            nfoSourceName = loaded != nil ? nfoCandidate.lastPathComponent : ""
        } else {
            nfo = nil
            resolvedNFOURL = nil
            nfoSourceName = ""
            sidecarSubtitles = []
        }
    }
}

struct VideoInformationRows: View {
    @ObservedObject var model: PlayerModel
    let telemetry: PlayerTelemetryState
    let active: Bool
    init(model: PlayerModel, active: Bool = true) {
        self.active = active
        self.model = model
        self.telemetry = model.telemetry
    }
    var body: some View {
        let _ = active ? telemetry.revision : 0
        if model.audioOnly {
            LabeledContent("Media", value: String(localized: "Audio"))
            LabeledContent("Audio codec", value: model.audioCodec)
            LabeledContent("Decoded audio", value: model.audioFormatDescription)
            LabeledContent("Audio bitrate", value: model.bitrate(model.number("audio-bitrate")))
            LabeledContent("Artist", value: model.audioArtist.isEmpty ? "N/A" : model.audioArtist)
            LabeledContent("Album", value: model.audioAlbum.isEmpty ? "N/A" : model.audioAlbum)
        } else {
        LabeledContent("Source", value: model.sourceDescription)
        LabeledContent("Source FPS (container)", value: model.fps("container-fps"))
        LabeledContent("Video codec / profile", value: model.sourceCodec)
        LabeledContent("Active hardware decoder", value: model.systemHDRActive ? "AVKit · N/A" : model.snapshot["hwdec-current"] as? String ?? "N/A")
        LabeledContent("Requested decoder", value: model.systemHDRActive ? "AVKit" : model.effectiveDecoderOption)
        LabeledContent("Video bitrate (packet estimate)", value: model.videoBitrate)
        LabeledContent("Declared video bitrate", value: model.declaredVideoBitrate)
        LabeledContent("Audio codec", value: model.audioCodec)
        LabeledContent("Audio bitrate (packet estimate)", value: model.bitrate(model.number("audio-bitrate")))
        Text("Packet bitrate is estimated between keyframes and may update slowly. It is not network speed or total file bitrate.").font(.caption).foregroundStyle(.secondary)
        LabeledContent("Source pixel format", value: model.source["pixelformat"] as? String ?? "N/A")
        Text(model.sourceColor).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        if model.isDolbyVision && !model.systemHDRActive {
            LabeledContent("Dolby Vision", value: model.dolbyVisionStatus)
            Text(model.activeRendererBackend == "gpu-next-metal"
                 ? "Metal / Vulkan gpu-next maps per-frame Dolby Vision RPU natively via libplacebo (with Metal HDR output when EDR is active). Full dual-layer enhancement reconstruction and SDR-only neural effects are bypassed."
                 : "The OpenGL presentation surface is SDR. Supported per-frame RPU is mapped on the GPU before BT.2390 tone mapping. No native Dolby Vision / EDR output or full enhancement-layer reconstruction. SDR-only neural effects are bypassed.")
                .font(.caption).foregroundStyle(.secondary)
        }
        LabeledContent("Filter output", value: model.systemHDRActive ? "AVKit · N/A" : model.outputDescription)
        LabeledContent("Output FPS (estimated)", value: model.fps("estimated-vf-fps"))
        LabeledContent("Picture area", value: model.systemHDRActive ? "N/A" : model.pictureDescription)
        LabeledContent("Render viewport", value: model.systemHDRActive ? "N/A" : model.viewportDescription)
        DisclosureGroup("Rendering & Enhancement Diagnostics") {
        LabeledContent("Video renderer", value: model.activeRendererDescription)
        LabeledContent("Render callbacks", value: model.renderRate)
        LabeledContent("Measured display FPS", value: model.fps("display-fps"))
        LabeledContent("Render call P95", value: model.renderTiming("draw_p95_ms"))
        LabeledContent("Buffer swap call P95", value: model.renderTiming("swap_p95_ms"))
        LabeledContent("FI queue P95 · dispatch / ready / backpressure", value: model.queueTimes(model.fi == "rife" ? "iive-rife" : "iive-fi"))
        LabeledContent("SR queue P95 · dispatch / ready / backpressure", value: model.queueTimes("iive-sr"))
        LabeledContent("FI queue surface estimate", value: model.queueBudget(model.fi == "rife" ? "iive-rife" : "iive-fi"))
        LabeledContent("SR queue surface estimate", value: model.queueBudget("iive-sr"))
        Text("Per-stage surface estimates constrain optional prefetch. Model workspace, decoder buffers and idle pool caches are excluded; a required batch can exceed the target. These are not measured memory usage.").font(.caption).foregroundStyle(.secondary)
        Text("Queue and render percentiles cover recent samples. Model calls include CPU scheduling and GPU waits; buffer swaps are not measured display latency.").font(.caption).foregroundStyle(.secondary)
        }
        }
        if !model.path.isEmpty && !model.path.hasPrefix("/") {
            LabeledContent("Network playback", value: model.playbackActivity.rawValue.capitalized)
            LabeledContent("Background metadata", value: model.remoteMetadataDeferred ? String(localized: "Deferred · cached information only") : String(localized: "Available · one request at a time"))
            LabeledContent("Seekable", value: model.mediaSeekable ? String(localized: "Yes") : String(localized: "No / Live"))
            LabeledContent("Media buffered", value: (model.snapshot["demuxer-cache-duration"] as? NSNumber).map { String(format: "%.1f s", $0.doubleValue) } ?? "N/A")
        }
        LabeledContent("Player CPU", value: model.processCPU)
        LabeledContent("Player memory footprint", value: model.memoryDescription("process-memory-bytes"))
        LabeledContent("Peak sampled footprint", value: model.memoryDescription("process-peak-sampled-footprint-bytes"))
        LabeledContent("Resident memory", value: model.memoryDescription("process-resident-bytes"))
        Text("CPU samples this process once per second; 100% equals one CPU core. Memory is this process, not system usage.").font(.caption).foregroundStyle(.secondary)
        LabeledContent("Performance Recording") {
            HStack(spacing: 8) {
                Button(model.recordingMetrics ? String(localized: "Stop Recording") : String(localized: "Start Recording")) {
                    model.toggleMetricsRecording()
                }
                Button("Export JSONL…") {
                    model.exportMetricsRecording()
                }.disabled(!model.recordingMetrics && model.lastMetricsURL == nil)
                Button("Diagnostic Report…") {
                    model.exportDiagnosticReport()
                }
                if model.lastMetricsURL != nil && !model.recordingMetrics {
                    Button("Show in Finder") {
                        model.revealMetricsRecording()
                    }
                }
            }
        }
        Text(active ? model.metricsStatus + String(localized: " · Summarize with: python3 benchmarks/pipeline_profile.py --summarize-player <file.jsonl>") : String(localized: ""))
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        if !model.audioOnly {
        LabeledContent("Added rotation", value: "\(Int(model.number("video-rotate") ?? Double(model.rotation)))°")
        Text(model.colorProfileStatus).font(.caption).foregroundStyle(.secondary)
        Text("Output FPS uses recent frame timestamps, not physical display measurements; it may fluctuate after seeks and does not include playback speed. Filter output precedes any display shader. Picture area includes final display scaling.")
            .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
