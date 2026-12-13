// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

extension PlayerModel {
    var effectiveDecoderOption: String {
        switch decoder {
        case "auto": return "auto"
        case "videotoolbox-copy": return "videotoolbox-copy"
        default: return "no"
        }
    }
    var decoderExplanation: String {
        let active = snapshot["hwdec-current"] as? String ?? "N/A"
        return "Requested: \(effectiveDecoderOption) · Active: \(active)"
    }
    func applyDecoder() {
        guard session != nil, lastDecoderOption != effectiveDecoderOption else { return }
        lastDecoderOption = effectiveDecoderOption
        command(["set", "hwdec", lastDecoderOption])
    }
    func setPictureValue(_ key: String, _ value: Double) {
        UserDefaults.standard.set(value, forKey: key)
        command(["set", key, String(value)])
    }
    func applyDeband() {
        let activeDeband = mpvDebandEnabled || (lastAutoDebandValue ?? false)
        let isAnime = detectedAnimeResult.isAnime
        let noiseTier = lastAppliedDebandNoiseTier // 0 = Clean, 1 = Normal, 2 = Noisy
        if isAnime {
            // Edge-protected low-threshold debanding for 8-bit anime, modulated by live temporal noise_floor:
            // Clean sources preserve fine cel grain; noisy/low-bitrate sources step up threshold gently.
            let threshold: String
            let grain: String
            let antiring: String
            switch noiseTier {
            case 0:  threshold = "26"; grain = "6";  antiring = "0.70"
            case 2:  threshold = "44"; grain = "18"; antiring = "0.55"
            default: threshold = "34"; grain = "12"; antiring = "0.65"
            }
            command(["set", "deband-iterations", "2"])
            command(["set", "deband-threshold", threshold])
            command(["set", "deband-range", "16"])
            command(["set", "deband-grain", grain])
            command(["set", "scale-antiring", antiring])
            command(["set", "sigmoid-upscaling", sdr ? "yes" : "no"])
        } else {
            let threshold: String
            let grain: String
            let antiring: String
            switch noiseTier {
            case 0:  threshold = "36"; grain = "16"; antiring = "0.55"
            case 2:  threshold = "60"; grain = "36"; antiring = "0.42"
            default: threshold = "48"; grain = "32"; antiring = "0.50"
            }
            command(["set", "deband-iterations", "1"])
            command(["set", "deband-threshold", threshold])
            command(["set", "deband-range", "16"])
            command(["set", "deband-grain", grain])
            command(["set", "scale-antiring", antiring])
            command(["set", "sigmoid-upscaling", "no"])
        }
        command(["set", "deband", activeDeband ? "yes" : "no"])
    }

    /// Reads the active display's refresh rate (ProMotion / VRR ceiling) for integer cadence snapping.
    func currentDisplayRefreshHz() -> Double {
        if let screenHz = NSApp.keyWindow?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond,
           screenHz > 0 {
            return Double(screenHz)
        }
        if let measured = number("display-fps"), measured.isFinite, measured >= 24.0 {
            return measured
        }
        return 0
    }

    /// Dynamically adapts mpv deband/antiring uniforms to live temporal noise_floor with +/-0.12 hysteresis.
    /// Runs only when debanding is active and the quantized noise tier actually changes (zero filter rebuild).
    func syncTemporalAdaptiveDeband(from snapshot: [String: Any]) {
        let activeDeband = mpvDebandEnabled || (lastAutoDebandValue ?? false)
        guard activeDeband, fi != "off" else { return }
        let fiLabel = fi == "rife" ? "iive-rife" : "iive-fi"
        guard let meta = snapshot[fiLabel] as? [String: Any],
              let raw = meta["noise_floor"] as? String,
              let nf = Double(raw), nf.isFinite, nf >= 0 else { return }

        let current = lastAppliedDebandNoiseTier
        let next: Int
        switch current {
        case 0:
            if nf >= 1.27 { next = 2 }
            else if nf >= 0.57 { next = 1 }
            else { next = 0 }
        case 2:
            if nf < 0.33 { next = 0 }
            else if nf < 1.03 { next = 1 }
            else { next = 2 }
        default:
            if nf < 0.45 { next = 0 }
            else if nf >= 1.15 { next = 2 }
            else { next = 1 }
        }
        guard next != current else { return }
        lastAppliedDebandNoiseTier = next
        applyDeband()
    }
    func applyPictureSettings() {
        command(["set", "video-rotate", String(rotation)])
        for (key, value) in [("brightness", brightness), ("contrast", contrast), ("saturation", saturation), ("gamma", gamma), ("hue", hue)] { command(["set", key, String(value)]) }
        applyDeband()
        applyColorProfile()
    }
    func applyLook(_ name: String) {
        brightness = 0; contrast = 0; saturation = 0; gamma = 0; hue = 0
        switch name {
        case "vivid": contrast = 8; saturation = 12
        case "soft": contrast = -8; saturation = -5
        case "mono": saturation = -100
        default: break
        }
    }
    func chooseColorProfile() {
        fileDialogs.importFiles(title: "Choose RGB ICC Profile") { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): self.colorProfileStatus = "Could not open profile: " + error.localizedDescription
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { @MainActor [weak self] in
                    let data = await Task.detached(priority: .utility) { () -> Data? in
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024 * 1024 else { return nil }
                        return try? Data(contentsOf: url)
                    }.value
                    guard let self else { return }
                    guard let data, NSColorSpace(iccProfileData: data)?.colorSpaceModel == .rgb else {
                        self.colorProfileStatus = "Invalid or unsupported RGB ICC profile (maximum 16 MB)."; return
                    }
                    // Keep a validated copy independent of the original file's lifetime.
                    UserDefaults.standard.set(data, forKey: "customICCData")
                    UserDefaults.standard.set(url.lastPathComponent, forKey: "customICCName")
                    self.lastAppliedColorSignature = ""
                    self.colorProfile = "custom"
                }
            }
        }
    }

    func applyColorProfile() {
        colorProfileTask?.cancel()
        guard let view = videoView, let session else { return }
        let mode = colorProfile
        let screen = view.window?.screen ?? window?.screen ?? NSScreen.main
        let rawHeadroom = displayEDRHeadroom
        let effectiveHeadroom = max(1.05, 1.0 + (rawHeadroom - 1.0) * mpvEDRHeadroomScale)
        let isMetalGPUNext = view.isMetalGPUNextActive || activeRendererBackend == "gpu-next-metal"
        let validTones = isMetalGPUNext ? ["spline", "bt.2390", "mobius", "hable", "reinhard"] : ["bt.2390", "mobius", "hable", "reinhard"]
        let toneMap = validTones.contains(mpvToneMapping) ? mpvToneMapping : (isMetalGPUNext ? "spline" : "bt.2390")
        let validGamuts = isMetalGPUNext ? ["perceptual", "desaturate", "clip"] : ["desaturate", "clip"]
        let gamutMap = validGamuts.contains(mpvGamutMapping) ? mpvGamutMapping : (isMetalGPUNext ? "perceptual" : "desaturate")
        let wantsEDR = !systemHDRActive && isHDRSource && mpvEDREnabled && rawHeadroom > 1.05 && (isMetalGPUNext || view.supportsExtendedDynamicRangeSurface())
        let peakNitsForSig = wantsEDR ? Int(min(1600.0, max(250.0, (effectiveHeadroom * 203.0).rounded()))) : 203
        let colorSig = "\(isMetalGPUNext)|\(wantsEDR)|\(peakNitsForSig)|\(toneMap)|\(gamutMap)|\(mode)|\(screen?.localizedName ?? "")"
        if colorSig == lastAppliedColorSignature { return }
        lastAppliedColorSignature = colorSig
        if wantsEDR {
            let peakNits = Int(min(1600.0, max(250.0, (effectiveHeadroom * 203.0).rounded())))
            let transferRaw = (source["gamma"] as? String ?? "").lowercased()
            let hdrTag = isDolbyVision ? "Dolby Vision" : (["hlg", "arib-std-b67"].contains(transferRaw) ? "HLG" : "HDR10")
            if isMetalGPUNext {
                view.setExtendedDynamicRangeEnabled(false)
                if !mpvEDRActive { mpvEDRActive = true }
                if mpvEDRPeakNits != peakNits { mpvEDRPeakNits = peakNits }
                colorProfileStatus = "Configuring Metal gpu-next HDR output…"
                colorProfileTask = Task { [weak self, weak view, weak session] in
                    guard let self, let view, let session, !Task.isCancelled else { return }
                    let commands = [
                        ["set", "icc-profile-auto", "no"],
                        ["set", "icc-profile", ""],
                        ["set", "target-colorspace-hint", "yes"],
                        ["set", "target-prim", "auto"],
                        ["set", "target-trc", "auto"],
                        ["set", "target-peak", String(peakNits)],
                        ["set", "tone-mapping", toneMap],
                        ["set", "hdr-compute-peak", "yes"],
                        ["set", "hdr-peak-percentile", "99.995"],
                        ["set", "gamut-mapping-mode", gamutMap]
                    ]
                    let accepted = await session.configureColorOutput(commands)
                    guard !Task.isCancelled, self.videoView === view else { return }
                    guard accepted else {
                        self.mpvEDRActive = false
                        self.mpvEDRPeakNits = 203
                        self.colorProfileStatus = "Unable to configure Metal gpu-next HDR · falling back to SDR tone mapping"
                        return
                    }
                    self.colorProfileStatus = String(format: "Metal gpu-next HDR (%@) · %d nits (%.1f×)", hdrTag, peakNits, effectiveHeadroom)
                }
                return
            }
            view.setEDRHeadroom(effectiveHeadroom, targetPeakNits: Double(peakNits))
            view.setExtendedDynamicRangeEnabled(true)
            if !mpvEDRActive { mpvEDRActive = true }
            if mpvEDRPeakNits != peakNits { mpvEDRPeakNits = peakNits }
            colorProfileStatus = "Configuring Metal EDR output…"
            colorProfileTask = Task { [weak self, weak view, weak session] in
                guard let self, let view, let session, !Task.isCancelled else { return }
                let iccAccepted = await view.setICCProfileData(nil)
                guard !Task.isCancelled, self.videoView === view else { return }
                let commands = [
                    ["set", "icc-profile-auto", "no"],
                    ["set", "target-prim", "display-p3"],
                    ["set", "target-trc", "linear"],
                    ["set", "target-peak", String(peakNits)],
                    ["set", "tone-mapping", toneMap],
                    ["set", "hdr-compute-peak", "no"],
                    ["set", "gamut-mapping-mode", gamutMap]
                ]
                let accepted = await session.configureColorOutput(commands)
                guard !Task.isCancelled, self.videoView === view else { return }
                guard iccAccepted && accepted else {
                    view.setExtendedDynamicRangeEnabled(false)
                    self.mpvEDRActive = false
                    self.mpvEDRPeakNits = 203
                    self.colorProfileStatus = "Unable to configure Metal EDR · falling back to SDR tone mapping"
                    return
                }
                self.colorProfileStatus = String(format: "Metal EDR (%@) · Display P3 Linear · %d nits (%.1f×)", hdrTag, peakNits, effectiveHeadroom)
            }
            return
        }

        view.setExtendedDynamicRangeEnabled(false)
        if mpvEDRActive { mpvEDRActive = false }
        if mpvEDRPeakNits != 203 { mpvEDRPeakNits = 203 }

        let data: Data?
        let label: String
        switch mode {
        case "display": data = screen?.colorSpace?.iccProfileData; label = "Current Display ICC"
        case "srgb": data = NSColorSpace.sRGB.iccProfileData; label = "sRGB ICC"
        case "p3": data = NSColorSpace.displayP3.iccProfileData; label = "Display P3 ICC"
        case "custom": data = UserDefaults.standard.data(forKey: "customICCData"); label = UserDefaults.standard.string(forKey: "customICCName") ?? "Custom ICC"
        default: data = nil; label = "Automatic · source metadata"
        }
        let missingProfile = mode != "auto" && data == nil
        colorProfileStatus = "Configuring output color…"
        colorProfileTask = Task { [weak self, weak view, weak session] in
            guard let self, let view, let session, !Task.isCancelled else { return }
            let iccAccepted = await view.setICCProfileData(data)
            guard !Task.isCancelled, self.videoView === view else { return }
            var commands = [
                ["set", "icc-profile-auto", (data != nil && !isMetalGPUNext) ? "yes" : "no"],
                ["set", "target-prim", "auto"],
                ["set", "target-trc", "auto"],
                ["set", "target-peak", "auto"],
                ["set", "tone-mapping", toneMap],
                ["set", "hdr-compute-peak", isMetalGPUNext ? "yes" : "no"],
                ["set", "gamut-mapping-mode", gamutMap]
            ]
            if isMetalGPUNext {
                var iccPath = ""
                if let data {
                    let iccURL = FileManager.default.temporaryDirectory.appendingPathComponent("luma-gpu-next-icc.icc")
                    if (try? data.write(to: iccURL, options: .atomic)) != nil {
                        iccPath = iccURL.path
                    }
                }
                commands.insert(["set", "icc-profile", iccPath], at: 1)
                commands.insert(["set", "target-colorspace-hint", "no"], at: 2)
            }
            let accepted = await session.configureColorOutput(commands)
            guard !Task.isCancelled, self.videoView === view else { return }
            guard iccAccepted && accepted else {
                self.colorProfileStatus = "Unable to apply output profile · playback continues with available SDR configuration"
                return
            }
            self.colorProfileStatus = missingProfile ? "Unavailable ICC · using automatic source metadata"
                : mode == "auto" ? label : "Configured · \(label)"
        }
    }
    var processCPU: String {
        number("process-cpu-percent").map { String(format: "%.1f%%", $0) } ?? "N/A"
    }
    func memoryDescription(_ key: String) -> String {
        guard let value = number(key), value.isFinite, value >= 0 else { return "N/A" }
        return ByteCountFormatter.string(fromByteCount: Int64(min(value, Double(Int64.max / 2))), countStyle: .memory)
    }
}

struct DecoderSettings: View {
    @ObservedObject var model: PlayerModel
    var body: some View {
        SystemPlaybackNotice(model: model)
        Picker("Decoder", selection: $model.decoder) {
            Label("Software", systemImage: "cpu").tag("no")
            Label("Auto · Hardware Enabled", systemImage: "bolt.circle").tag("auto")
            Label("Hardware · Copy", systemImage: "square.on.square").tag("videotoolbox-copy")
        }
        .disabled(model.systemHDRActive)
        Text(model.decoderExplanation).font(.caption).foregroundStyle(.secondary)
        Text("Changes apply to the current video and are saved. Auto shares VideoToolbox IOSurfaces only when color metadata and centered chroma match the model input; other supported frames are converted. Unsupported hardware formats fall back automatically; changing modes may briefly interrupt decoding.")
            .font(.caption).foregroundStyle(.secondary)
        Picker("Video Renderer", selection: $model.videoRendererBackend) {
            Label("Metal / Vulkan gpu-next (Default)", systemImage: "sparkles.tv").tag("gpu-next-metal")
            Label("OpenGL + Metal EDR (Compatibility)", systemImage: "square.stack.3d.up").tag("opengl")
        }
        .disabled(model.systemHDRActive)
        Text("Active: \(model.activeRendererDescription) · Switching renderer applies to new windows or after restarting Luma Player.")
            .font(.caption).foregroundStyle(.secondary)
        if model.videoRendererBackend != model.activeRendererBackend {
            HStack(spacing: 8) {
                Label("Apply now in this window or restart Luma Player.", systemImage: "arrow.clockwise.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Spacer(minLength: 4)
                Button("Apply & Reload Window") {
                    model.reloadRendererInCurrentWindow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.systemHDRActive || model.windowTransition)
            }
        }
    }
}
struct PictureSettings: View {
    @ObservedObject var model: PlayerModel
    var body: some View {
        SystemPlaybackNotice(model: model)
        Group {
        Toggle("Dolby Vision RPU Mapping · Experimental", isOn: $model.dolbyVisionMapping)
        Text("Applies available per-frame Dolby Vision metadata before SDR tone mapping. No EDR output or full enhancement-layer reconstruction. Turn off only to compare a compatible base layer; Profile 5 requires RPU mapping for correct colors.")
            .font(.caption).foregroundStyle(.secondary)
        Picker("Rotation · Added to File Orientation", selection: $model.rotation) {
            Text("0°").tag(0); Text("90° Clockwise").tag(90); Text("180°").tag(180); Text("270° Clockwise").tag(270)
        }
        VideoGeometryControls(model: model)
        Text("Aspect ratio stretches the picture; center crop removes edges at the display stage. Both reset when opening media and leave the original file untouched. Crop uses the final frame size, including super resolution.")
            .font(.caption).foregroundStyle(.secondary)
        Text("Deinterlacing runs before enhancement and is saved. Auto follows source frame flags, which can be incorrect. Auto/On bypasses AI interpolation to avoid processing doubled field cadence; SR remains available. VideoToolbox NV12/P010 frames use Metal YADIF when available. Other inputs use CPU BWDIF and may require a hardware-frame transfer.")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Text("Looks")
            Spacer()
            Button("Neutral") { model.applyLook("neutral") }
            Button("Vivid") { model.applyLook("vivid") }
            Button("Soft") { model.applyLook("soft") }
            Button("Mono") { model.applyLook("mono") }
        }
        adjustment("Brightness", "sun.max", $model.brightness)
        adjustment("Contrast", "circle.lefthalf.filled", $model.contrast)
        adjustment("Saturation", "drop.halffull", $model.saturation)
        adjustment("Gamma", "circle.righthalf.filled", $model.gamma)
        adjustment("Hue", "paintpalette", $model.hue)
        Text("Display adjustments are non-destructive and saved. Looks replace these five adjustments. Rotation may bypass native enhancement on unsupported orientations.").font(.caption).foregroundStyle(.secondary)
        Picker("Output Color Profile", selection: $model.colorProfile) {
            Text("Automatic · Source Metadata").tag("auto")
            Text("Current Display ICC").tag("display")
            Text("sRGB ICC").tag("srgb")
            Text("Display P3 ICC").tag("p3")
            if UserDefaults.standard.data(forKey: "customICCData") != nil { Text("Custom ICC").tag("custom") }
        }
        Button("Load RGB ICC Profile…", systemImage: "doc.badge.plus") { model.chooseColorProfile() }
        }.disabled(model.systemHDRActive)
        LabeledContent("HDR Output", value: model.systemHDRActive
                       ? model.systemHDRPlayback.status
                       : (model.mpvEDRActive ? String(localized: "mpv EDR · \(model.mpvEDRPeakNits) nits") : String(localized: "SDR Tone Mapping")))
        Toggle("Enable mpv EDR output on HDR displays", isOn: $model.mpvEDREnabled)
            .disabled(model.systemHDRActive)
        if model.mpvEDREnabled && !model.systemHDRActive {
            LabeledContent {
                HStack {
                    Slider(value: $model.mpvEDRHeadroomScale, in: 0.5...1.0, step: 0.05)
                    Text(String(format: "%.0f%%", model.mpvEDRHeadroomScale * 100))
                        .monospacedDigit()
                        .frame(width: 42)
                }
            } label: {
                Label("EDR Highlight Headroom Cap", systemImage: "sun.max.trianglebadge.exclamationmark")
            }
        }
        Picker("HDR Tone Mapping", selection: $model.mpvToneMapping) {
            Text("Spline (gpu-next Recommended)").tag("spline")
            Text("BT.2390").tag("bt.2390")
            Text("Mobius").tag("mobius")
            Text("Hable").tag("hable")
            Text("Reinhard").tag("reinhard")
        }
        .disabled(model.systemHDRActive)
        Picker("Gamut Mapping", selection: $model.mpvGamutMapping) {
            Text("Perceptual (gpu-next Recommended)").tag("perceptual")
            Text("Desaturate").tag("desaturate")
            Text("Clip").tag("clip")
        }
        .disabled(model.systemHDRActive)
        Toggle("Debanding Filter (Reduce Color Banding)", isOn: $model.mpvDebandEnabled)
            .disabled(model.systemHDRActive)
        Text("Spline tone mapping and Perceptual gamut mapping use libplacebo under Metal / Vulkan gpu-next and automatically fall back to BT.2390 / Desaturate in OpenGL compatibility mode.")
            .font(.caption).foregroundStyle(.secondary)
        Toggle("Use system HDR playback automatically", isOn: $model.automaticSystemHDR)
        if model.systemHDRActive {
            Button("Return to mpv playback", systemImage: "arrow.uturn.backward") { model.systemHDRPlayback.close() }
        } else {
            Button("Use system HDR playback", systemImage: "play.rectangle") { model.openSystemHDRPlayback() }
                .disabled(!model.loaded || !model.hasMotionVideo || !model.path.hasPrefix("/"))
        }
        Text("Supported local HDR MP4 and MOV files play in this window using AVKit. Other HDR containers (such as MKV/WebM) use mpv 16-bit float EDR output on HDR displays with dynamic peak matching.")
            .font(.caption).foregroundStyle(.secondary)
        Text(model.colorProfileStatus).font(.caption).foregroundStyle(.secondary)
        Text("ICC describes the output display, not the source. Choose a profile matching your display; sRGB/P3 are manual overrides, not HDR upgrades. Existing HDR enhancement restrictions still apply.").font(.caption).foregroundStyle(.secondary)
    }
    private func adjustment(_ title: LocalizedStringKey, _ symbol: String, _ value: Binding<Double>) -> some View {
        LabeledContent { HStack {
            Slider(value: value, in: -100...100, step: 1).accessibilityLabel(title)
            Text(String(format: "%+.0f", value.wrappedValue)).monospacedDigit().frame(width: 40)
        } } label: { Label(title, systemImage: symbol) }
    }
}

