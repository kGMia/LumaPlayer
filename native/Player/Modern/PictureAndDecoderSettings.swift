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
        let is10Bit = sourceBitDepth >= 10
        let noiseTier = lastAppliedDebandNoiseTier // 0 = Clean, 1 = Normal, 2 = Noisy
        if isAnime {
            // Bit-depth & noise-floor adaptive debanding for anime:
            // - 10-bit anime uses ultra-light 1-pass dark-band smoothing to protect native cel gradients.
            // - 8-bit anime uses 2-pass edge-protected debanding modulated by live temporal noise_floor.
            let iterations: String
            let threshold: String
            let range: String
            let grain: String
            let antiring: String
            if is10Bit {
                iterations = "1"
                range = "12"
                switch noiseTier {
                case 0:  threshold = "16"; grain = "4";  antiring = "0.72"
                case 2:  threshold = "28"; grain = "10"; antiring = "0.60"
                default: threshold = "22"; grain = "6";  antiring = "0.68"
                }
            } else {
                iterations = "2"
                switch noiseTier {
                case 0:  threshold = "26"; range = "14"; grain = "6";  antiring = "0.70"
                case 2:  threshold = "44"; range = "18"; grain = "18"; antiring = "0.55"
                default: threshold = "34"; range = "16"; grain = "12"; antiring = "0.65"
                }
            }
            command(["set", "deband-iterations", iterations])
            command(["set", "deband-threshold", threshold])
            command(["set", "deband-range", range])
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
        syncAdaptiveAnimeShaderParams()
    }

    /// Computes resolution-, bitrate-, bit-depth-, and noise-adaptive strengths for Anime GLSL shaders
    /// (`line_strength`, `color_strength`, `deblock_strength`) and pushes them atomically via
    /// `glsl-shader-opts` (zero shader rebuild, preserves live `split_ratio`).
    func syncAdaptiveAnimeShaderParams() {
        guard let session else { return }
        let srcH = (source["h"] as? NSNumber)?.intValue ?? 0
        let bitrate = number("video-bitrate") ?? 0
        let is10Bit = sourceBitDepth >= 10
        let noiseTier = lastAppliedDebandNoiseTier

        var lineStrength: Double
        var colorStrength: Double
        var deblockStrength: Double
        if srcH > 0 && srcH <= 576 {
            lineStrength = 1.15
            colorStrength = 1.15
            deblockStrength = 1.15
        } else if srcH >= 1080 {
            lineStrength = 0.85
            colorStrength = 0.80
            deblockStrength = 0.65
        } else {
            lineStrength = 1.00
            colorStrength = 1.00
            deblockStrength = 0.90
        }

        if bitrate > 0 && bitrate < 2_000_000 {
            deblockStrength *= 1.15
        } else if bitrate > 0 && bitrate < 4_500_000 {
            deblockStrength *= 1.05
        }

        if is10Bit {
            lineStrength *= 0.92
            colorStrength *= 0.85
            deblockStrength *= 0.70
        }
        switch noiseTier {
        case 0:
            lineStrength *= 1.05
            deblockStrength *= 0.80
        case 2:
            lineStrength *= 0.72
            colorStrength *= 0.85
            deblockStrength *= 1.25
        default:
            break
        }

        // Quantize to 0.05 steps so minor telemetry fluctuations never spam shader opts.
        lineStrength = (min(1.30, max(0.55, lineStrength)) * 20.0).rounded() / 20.0
        colorStrength = (min(1.25, max(0.55, colorStrength)) * 20.0).rounded() / 20.0
        deblockStrength = (min(1.35, max(0.35, deblockStrength)) * 20.0).rounded() / 20.0

        let isMetalGPUNext = (videoView?.isMetalGPUNextActive ?? false) || activeRendererBackend == "gpu-next-metal"
        let edrMode = isMetalGPUNext ? 1.0 : 0.0
        let edrBaseNits = sdrEDRBaseNits()
        let edrHeadroom: Double = {
            guard isSDREDRBoostActive else { return 1.0 }
            let denom = isMetalGPUNext ? max(100.0, edrBaseNits) : 203.0
            let maxCap = isMetalGPUNext ? 4.8 : 3.5
            return min(maxCap, max(1.0, Double(mpvEDRPeakNits) / denom))
        }()
        let edrStrength = isSDREDRBoostActive ? sdrEDRBoostStrength : 0.0

        if activeAppliedFilters.contains(where: { $0.contains("iive-color") }) {
            let bilateralStrength = isSDREDRBoostActive ? sdrEDRBoostStrength : colorStrength
            let bilateralPeak = Double(mpvEDRPeakNits)
            let bilateralKey = String(format: "%.2f|%.1f|%.0f", bilateralStrength, edrBaseNits, bilateralPeak)
            if bilateralKey != lastAppliedBilateralKey {
                lastAppliedBilateralKey = bilateralKey
                session.setBilateralColorParams(strength: bilateralStrength, baseNits: edrBaseNits, peakNits: bilateralPeak)
            }
        }

        let key = String(format: "%.2f|%.2f|%.2f|%.0f|%.0f|%.3f|%.2f", lineStrength, colorStrength, deblockStrength, edrMode, edrBaseNits, edrHeadroom, edrStrength)
        guard key != lastAppliedShaderAdaptiveKey else { return }
        lastAppliedShaderAdaptiveKey = key
        session.setShaderAdaptiveParams([
            "line_strength": NSNumber(value: lineStrength),
            "color_strength": NSNumber(value: colorStrength),
            "deblock_strength": NSNumber(value: deblockStrength),
            "edr_mode": NSNumber(value: edrMode),
            "edr_base_nits": NSNumber(value: edrBaseNits),
            "edr_headroom": NSNumber(value: edrHeadroom),
            "edr_strength": NSNumber(value: edrStrength)
        ])
    }

    /// Reference SDR white in PQ nits for Metal gpu-next HDR10/PQ EDR output.
    /// Defaults to 150 nits (calibrated midpoint for macOS XDR displays) and can be adjusted live
    /// (0 ms via vf-command / shader uniform) to match any macOS screen brightness slider level 1:1.
    func sdrEDRBaseNits() -> Double {
        return min(220.0, max(100.0, sdrEDRReferenceWhiteNits))
    }

    /// Reads the active display's refresh rate (ProMotion / VRR ceiling) for integer cadence snapping.
    func currentDisplayRefreshHz() -> Double {
        let screen = videoView?.window?.screen ?? window?.screen ?? NSApp.keyWindow?.screen ?? NSScreen.main
        if let screenHz = screen?.maximumFramesPerSecond, screenHz > 0 {
            return Double(screenHz)
        }
        if let measured = number("display-fps"), measured.isFinite, measured >= 24.0 {
            return measured
        }
        return 0
    }

    /// Quantizes dynamic EDR peak luminance to 25-nit steps with a +/-20-nit hysteresis deadband
    /// so XDR ambient-light brightness shifts or thermal headroom drift never oscillate target-peak.
    func quantizedEDRPeakNits(effectiveHeadroom: Double, previousPeakNits: Int?) -> Int {
        let raw = min(1600.0, max(250.0, effectiveHeadroom * 203.0))
        if let prev = previousPeakNits, prev >= 250, abs(raw - Double(prev)) < 20.0 {
            return prev
        }
        let stepped = Int((raw / 25.0).rounded()) * 25
        return min(1600, max(250, stepped))
    }

    /// Dynamically adapts mpv deband/antiring uniforms and anime GLSL strengths to live temporal
    /// noise_floor with +/-0.12 hysteresis (zero filter/shader rebuild).
    func syncTemporalAdaptiveDeband(from snapshot: [String: Any]) {
        let activeDeband = mpvDebandEnabled || (lastAutoDebandValue ?? false)
        let usesAdaptiveAnimeShader = (sr == "anime_fidelity" || sr == "anime_restoration")
        guard (activeDeband || usesAdaptiveAnimeShader), fi != "off" else { return }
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
        if activeDeband {
            applyDeband()
        } else {
            syncAdaptiveAnimeShaderParams()
        }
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
                    self.lastAppliedBaseColorSignature = ""
                    self.colorProfile = "custom"
                }
            }
        }
    }

    private static func iccFingerprint(_ data: Data?) -> String {
        guard let data, !data.isEmpty else { return "none" }
        var hash: UInt64 = 14695981039346656037
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "%016llx-%d", hash, data.count)
    }

    func applyColorProfile() {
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
        let wantsHDREDR = !systemHDRActive && isHDRSource && mpvEDREnabled && rawHeadroom > 1.05 && (isMetalGPUNext || view.supportsExtendedDynamicRangeSurface())
        let wantsSDREDR = isSDREDRBoostActive
        let wantsEDR = wantsHDREDR || wantsSDREDR
        let effectiveHeadroomForPeak = wantsSDREDR ? min(3.2, effectiveHeadroom) : effectiveHeadroom
        let activeICCData: Data? = {
            switch mode {
            case "display": return screen?.colorSpace?.iccProfileData
            case "custom": return UserDefaults.standard.data(forKey: "customICCData")
            default: return nil
            }
        }()
        let iccSig = (mode == "display" || mode == "custom") ? Self.iccFingerprint(activeICCData) : ""
        let baseColorSig = "\(isMetalGPUNext)|\(wantsHDREDR)|\(wantsSDREDR)|\(toneMap)|\(gamutMap)|\(mode)|\(screen?.localizedName ?? "")|\(iccSig)"
        let previousPeak: Int? = (wantsEDR && mpvEDRActive && baseColorSig == lastAppliedBaseColorSignature) ? mpvEDRPeakNits : nil
        let peakNits = wantsEDR ? quantizedEDRPeakNits(effectiveHeadroom: effectiveHeadroomForPeak, previousPeakNits: previousPeak) : 203
        let colorSig = "\(baseColorSig)|\(peakNits)"
        if colorSig == lastAppliedColorSignature { return }

        // Fast-path: EDR is already active on the same display/tone-map/gamut and only
        // dynamic headroom shifted past the hysteresis deadband (e.g., XDR brightness slider
        // or thermal drift). Update target-peak directly without rebuilding the color pipeline.
        if wantsEDR && mpvEDRActive && baseColorSig == lastAppliedBaseColorSignature && colorProfileTask == nil {
            lastAppliedColorSignature = colorSig
            if mpvEDRPeakNits != peakNits { mpvEDRPeakNits = peakNits }
            syncAdaptiveAnimeShaderParams()
            if !isMetalGPUNext {
                view.setEDRHeadroom(effectiveHeadroomForPeak, targetPeakNits: Double(peakNits))
            }
            command(["set", "target-peak", String(peakNits)])
            if wantsSDREDR {
                colorProfileStatus = isMetalGPUNext
                    ? String(format: "Metal gpu-next SDR EDR Boost · %d nits (%.1f×)", peakNits, effectiveHeadroomForPeak)
                    : String(format: "Metal SDR EDR Boost · Display P3 Linear · %d nits (%.1f×)", peakNits, effectiveHeadroomForPeak)
            } else {
                let transferRaw = (source["gamma"] as? String ?? "").lowercased()
                let hdrTag = isDolbyVision ? "Dolby Vision" : (["hlg", "arib-std-b67"].contains(transferRaw) ? "HLG" : "HDR10")
                colorProfileStatus = isMetalGPUNext
                    ? String(format: "Metal gpu-next HDR (%@) · %d nits (%.1f×)", hdrTag, peakNits, effectiveHeadroomForPeak)
                    : String(format: "Metal EDR (%@) · Display P3 Linear · %d nits (%.1f×)", hdrTag, peakNits, effectiveHeadroomForPeak)
            }
            return
        }

        colorProfileTask?.cancel()
        lastAppliedColorSignature = colorSig
        lastAppliedBaseColorSignature = baseColorSig
        if wantsEDR {
            let transferRaw = (source["gamma"] as? String ?? "").lowercased()
            let hdrTag = isDolbyVision ? "Dolby Vision" : (["hlg", "arib-std-b67"].contains(transferRaw) ? "HLG" : "HDR10")
            if isMetalGPUNext {
                view.setExtendedDynamicRangeEnabled(false)
                if !mpvEDRActive { mpvEDRActive = true }
                if mpvEDRPeakNits != peakNits { mpvEDRPeakNits = peakNits }
                syncAdaptiveAnimeShaderParams()
                colorProfileStatus = wantsSDREDR ? "Configuring Metal gpu-next SDR EDR output…" : "Configuring Metal gpu-next HDR output…"
                colorProfileTask = Task { [weak self, weak view, weak session] in
                    defer { if !Task.isCancelled { self?.colorProfileTask = nil } }
                    guard let self, let view, let session, !Task.isCancelled else { return }
                    // Use BT.2020 PQ (HDR10 ST.2084) on MoltenVK/gpu-next: libplacebo treats PL_COLOR_TRC_LINEAR
                    // as non-HDR (nominal_peak=1.0), which produces a black swapchain on MoltenVK.
                    // Unboosted SDR [0..0.76] is anchored to sdrEDRBaseNits (default 150 nits, live-adjustable),
                    // while only locally prominent specular highlights (>0.76) expand into XDR headroom.
                    let commands: [[String]] = wantsSDREDR ? [
                        ["set", "icc-profile-auto", "no"],
                        ["set", "icc-profile", ""],
                        ["set", "target-colorspace-hint", "yes"],
                        ["set", "target-prim", "bt.2020"],
                        ["set", "target-trc", "pq"],
                        ["set", "target-peak", String(peakNits)],
                        ["set", "tone-mapping", "clip"],
                        ["set", "hdr-compute-peak", "no"],
                        ["set", "gamut-mapping-mode", gamutMap]
                    ] : [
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
                        self.lastAppliedBaseColorSignature = ""
                        self.syncAdaptiveAnimeShaderParams()
                        self.colorProfileStatus = "Unable to configure Metal gpu-next HDR · falling back to SDR tone mapping"
                        return
                    }
                    self.colorProfileStatus = wantsSDREDR
                        ? String(format: "Metal gpu-next SDR EDR Boost · %d nits (%.1f×)", peakNits, effectiveHeadroomForPeak)
                        : String(format: "Metal gpu-next HDR (%@) · %d nits (%.1f×)", hdrTag, peakNits, effectiveHeadroomForPeak)
                }
                return
            }
            view.setEDRHeadroom(effectiveHeadroomForPeak, targetPeakNits: Double(peakNits))
            view.setExtendedDynamicRangeEnabled(true)
            if !mpvEDRActive { mpvEDRActive = true }
            if mpvEDRPeakNits != peakNits { mpvEDRPeakNits = peakNits }
            syncAdaptiveAnimeShaderParams()
            colorProfileStatus = wantsSDREDR ? "Configuring Metal SDR EDR output…" : "Configuring Metal EDR output…"
            colorProfileTask = Task { [weak self, weak view, weak session] in
                defer { if !Task.isCancelled { self?.colorProfileTask = nil } }
                guard let self, let view, let session, !Task.isCancelled else { return }
                let iccAccepted = await view.setICCProfileData(nil)
                guard !Task.isCancelled, self.videoView === view else { return }
                let commands = [
                    ["set", "icc-profile-auto", "no"],
                    ["set", "target-prim", "display-p3"],
                    ["set", "target-trc", "linear"],
                    ["set", "target-peak", String(peakNits)],
                    ["set", "tone-mapping", wantsSDREDR ? "clip" : toneMap],
                    ["set", "hdr-compute-peak", "no"],
                    ["set", "gamut-mapping-mode", gamutMap]
                ]
                let accepted = await session.configureColorOutput(commands)
                guard !Task.isCancelled, self.videoView === view else { return }
                guard iccAccepted && accepted else {
                    view.setExtendedDynamicRangeEnabled(false)
                    self.mpvEDRActive = false
                    self.mpvEDRPeakNits = 203
                    self.lastAppliedBaseColorSignature = ""
                    self.syncAdaptiveAnimeShaderParams()
                    self.colorProfileStatus = "Unable to configure Metal EDR · falling back to SDR tone mapping"
                    return
                }
                self.colorProfileStatus = wantsSDREDR
                    ? String(format: "Metal SDR EDR Boost · Display P3 Linear · %d nits (%.1f×)", peakNits, effectiveHeadroomForPeak)
                    : String(format: "Metal EDR (%@) · Display P3 Linear · %d nits (%.1f×)", hdrTag, peakNits, effectiveHeadroomForPeak)
            }
            return
        }

        view.setExtendedDynamicRangeEnabled(false)
        if mpvEDRActive { mpvEDRActive = false }
        if mpvEDRPeakNits != 203 { mpvEDRPeakNits = 203 }
        syncAdaptiveAnimeShaderParams()

        // Separate native parametric gamut/transfer targets (zero double ColorSync on macOS)
        // from ICC 3DLUT targets (Current Display ICC & Custom RGB ICC).
        let targetPrim: String
        let targetTRC: String
        let useICC: Bool
        let data: Data?
        let label: String
        switch mode {
        case "display":
            targetPrim = "auto"; targetTRC = "auto"; useICC = true
            data = activeICCData; label = "Current Display ICC"
        case "bt709":
            targetPrim = "bt.709"; targetTRC = "bt.1886"; useICC = false
            data = nil; label = "Rec. 709 (BT.1886)"
        case "srgb":
            targetPrim = "bt.709"; targetTRC = "srgb"; useICC = false
            data = nil; label = "sRGB"
        case "p3":
            targetPrim = "display-p3"; targetTRC = "srgb"; useICC = false
            data = nil; label = "Display P3"
        case "bt2020":
            targetPrim = "bt.2020"; targetTRC = "bt.1886"; useICC = false
            data = nil; label = "BT.2020 (SDR)"
        case "custom":
            targetPrim = "auto"; targetTRC = "auto"; useICC = true
            data = activeICCData; label = UserDefaults.standard.string(forKey: "customICCName") ?? "Custom ICC"
        default:
            targetPrim = "auto"; targetTRC = "auto"; useICC = false
            data = nil; label = "Automatic · source metadata"
        }
        let missingProfile = useICC && data == nil
        colorProfileStatus = "Configuring output color…"
        colorProfileTask = Task { [weak self, weak view, weak session] in
            defer { if !Task.isCancelled { self?.colorProfileTask = nil } }
            guard let self, let view, let session, !Task.isCancelled else { return }
            let iccAccepted = await view.setICCProfileData(useICC ? data : nil)
            guard !Task.isCancelled, self.videoView === view else { return }
            var commands = [
                ["set", "icc-profile-auto", (useICC && data != nil && !isMetalGPUNext) ? "yes" : "no"],
                ["set", "target-prim", targetPrim],
                ["set", "target-trc", targetTRC],
                ["set", "target-peak", "auto"],
                ["set", "tone-mapping", toneMap],
                ["set", "hdr-compute-peak", isMetalGPUNext ? "yes" : "no"],
                ["set", "gamut-mapping-mode", gamutMap]
            ]
            if isMetalGPUNext {
                var iccPath = ""
                // Use a content-fingerprinted filename so switching between Display ICC and
                // Custom ICC (or moving across monitors) always forces mpv/libplacebo to reload.
                if useICC, let data {
                    let tempDir = FileManager.default.temporaryDirectory
                    let fileName = "luma-gpu-next-icc-\(iccSig).icc"
                    let iccURL = tempDir.appendingPathComponent(fileName)
                    if !FileManager.default.fileExists(atPath: iccURL.path) {
                        _ = try? data.write(to: iccURL, options: .atomic)
                    }
                    if FileManager.default.fileExists(atPath: iccURL.path) {
                        iccPath = iccURL.path
                    }
                    // Clean up stale ICC temp files from earlier switches.
                    if let entries = try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil) {
                        for entry in entries where entry.lastPathComponent.hasPrefix("luma-gpu-next-icc") && entry.lastPathComponent != fileName {
                            try? FileManager.default.removeItem(at: entry)
                        }
                    }
                }
                // Keep target-colorspace-hint=yes for Auto and parametric gamut modes so macOS
                // ColorSync tags CAMetalLayer accurately without double conversion; disable it
                // only when libplacebo directly targets an ICC profile.
                let colorspaceHint = iccPath.isEmpty ? "yes" : "no"
                commands.insert(["set", "icc-profile", iccPath], at: 1)
                commands.insert(["set", "target-colorspace-hint", colorspaceHint], at: 2)
            }
            let accepted = await session.configureColorOutput(commands)
            guard !Task.isCancelled, self.videoView === view else { return }
            guard iccAccepted && accepted else {
                self.colorProfileStatus = "Unable to apply output profile · playback continues with available SDR configuration"
                return
            }
            self.colorProfileStatus = missingProfile ? "Unavailable ICC · using automatic source metadata"
                : mode == "auto" ? (isMetalGPUNext ? "Automatic · ColorSync matched" : label) : "Configured · \(label)"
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
            Text("Rec. 709 (BT.1886)").tag("bt709")
            Text("sRGB").tag("srgb")
            Text("Display P3").tag("p3")
            Text("BT.2020 (SDR)").tag("bt2020")
            Text("Current Display ICC").tag("display")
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
            if PlayerModel.sdrEDRHighlightBoostAvailable {
                Toggle("SDR Highlight Boost (EDR · Reference-White Anchor)", isOn: $model.sdrEDRHighlightBoost)
                if model.sdrEDRHighlightBoost {
                    Picker("SDR Highlight Engine", selection: $model.sdrEDRBoostEngine) {
                        Text("Neural Bilateral Grid (ANE · Recommended)").tag("neural")
                        Text("Shader Fallback (GLSL)").tag("shader")
                    }
                    LabeledContent {
                        HStack {
                            Slider(value: $model.sdrEDRBoostStrength, in: 0.4...1.4, step: 0.05)
                            Text(String(format: "%.0f%%", model.sdrEDRBoostStrength * 100))
                                .monospacedDigit()
                                .frame(width: 42)
                        }
                    } label: {
                        Label("SDR Highlight Boost Strength", systemImage: "sparkles")
                    }
                    LabeledContent {
                        HStack {
                            Slider(value: $model.sdrEDRReferenceWhiteNits, in: 100...220, step: 5)
                            Text(String(format: "%.0f nits", model.sdrEDRReferenceWhiteNits))
                                .monospacedDigit()
                                .frame(width: 54, alignment: .trailing)
                            if abs(model.sdrEDRReferenceWhiteNits - 150.0) > 0.5 {
                                Button("Reset") { model.sdrEDRReferenceWhiteNits = 150.0 }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                            }
                        }
                    } label: {
                        Label("SDR Reference White", systemImage: "sun.min")
                    }
                }
                Text("Uses a scene-aware ANE bilateral grid (or GLSL fallback) to expand true specular highlights into 10-bit PQ EDR headroom while keeping midtones, skin tones, flat whites, and subtitles anchored. Supports Split Compare.")
                    .font(.caption).foregroundStyle(.secondary)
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
        Text("Automatic uses native macOS ColorSync tagging without double conversion. Rec. 709, sRGB, Display P3, and BT.2020 switch the parametric output gamut/transfer directly; Display ICC and Custom ICC apply a 3DLUT profile.").font(.caption).foregroundStyle(.secondary)
    }
    private func adjustment(_ title: LocalizedStringKey, _ symbol: String, _ value: Binding<Double>) -> some View {
        LabeledContent { HStack {
            Slider(value: value, in: -100...100, step: 1).accessibilityLabel(title)
            Text(String(format: "%+.0f", value.wrappedValue)).monospacedDigit().frame(width: 40)
        } } label: { Label(title, systemImage: symbol) }
    }
}

