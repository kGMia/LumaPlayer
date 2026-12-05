// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation
import UniformTypeIdentifiers

extension PlayerModel {
    func toggleMetricsRecording() {
        if recordingMetrics {
            stopMetricsRecording()
        } else {
            startMetricsRecording()
        }
    }

    func startMetricsRecording() {
        guard let session else {
            metricsStatus = "Unable to start recording · renderer not initialized"
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iive-diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "")
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        let url = dir.appendingPathComponent("iive-window-profile-\(stamp)-\(suffix).jsonl")
        metricsStatus = "Starting performance recording…"
        session.startMetricsRecording(to: url.path) { [weak self] err in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let err {
                    self.recordingMetrics = false
                    self.metricsStatus = err
                    return
                }
                self.lastMetricsURL = url
                self.recordedMetricsSamples = 1
                self.recordingMetrics = true
                self.metricsStatus = "Recording · 1 sample · \(url.lastPathComponent)"
                self.osd.show("Recording Performance", symbol: "record.circle")
            }
        }
    }

    func stopMetricsRecording(afterStop: (@MainActor (URL?) -> Void)? = nil) {
        guard let session else {
            recordingMetrics = false
            afterStop?(lastMetricsURL)
            return
        }
        session.stopMetricsRecording { [weak self] samples, savedPath in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recordingMetrics = false
                self.recordedMetricsSamples = samples
                if let savedPath, !savedPath.isEmpty {
                    let url = URL(fileURLWithPath: savedPath)
                    self.lastMetricsURL = url
                    self.metricsStatus = "Saved \(samples) samples · \(url.lastPathComponent) (paths redacted)"
                } else {
                    self.metricsStatus = "Recording stopped"
                }
                self.osd.show("Performance Saved", symbol: "checkmark.circle")
                afterStop?(self.lastMetricsURL)
            }
        }
    }

    func exportMetricsRecording() {
        if recordingMetrics {
            stopMetricsRecording { [weak self] _ in
                self?.presentMetricsExportPanel()
            }
        } else {
            presentMetricsExportPanel()
        }
    }

    private func presentMetricsExportPanel() {
        guard let sourceURL = lastMetricsURL, FileManager.default.fileExists(atPath: sourceURL.path) else {
            metricsStatus = "No recorded performance file available to export."
            return
        }
        let samples = recordedMetricsSamples
        fileDialogs.export(title: "Export Performance Recording", filename: sourceURL.lastPathComponent,
                           type: UTType(filenameExtension: "jsonl") ?? .plainText,
                           load: {
            try await Task.detached(priority: .utility) {
                try Data(contentsOf: sourceURL, options: .mappedIfSafe)
            }.value
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let destination):
                self.lastMetricsURL = destination
                self.metricsStatus = "Exported \(samples) samples · \(destination.lastPathComponent)"
                self.osd.show("Exported Performance Log", symbol: "square.and.arrow.up")
            case .failure(let error): self.metricsStatus = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    func revealMetricsRecording() {
        guard let url = lastMetricsURL, FileManager.default.fileExists(atPath: url.path) else {
            metricsStatus = "No recorded performance file found on disk."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func exportLiveCaptionsSRT(bilingual: Bool = true) {
        let srtText = liveCaptions.makeSRTContent(bilingual: bilingual)
        guard !srtText.isEmpty, let srtData = srtText.data(using: .utf8) else {
            osd.show("No live captions recorded yet", symbol: "captions.bubble")
            return
        }
        let baseName: String = {
            if !path.isEmpty {
                let raw = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                if !raw.isEmpty { return raw }
            }
            return "live-captions"
        }()
        let filename = "\(baseName).srt"
        fileDialogs.export(
            title: "Export Live Captions (.srt)",
            filename: filename,
            type: UTType(filenameExtension: "srt") ?? .plainText,
            load: { srtData }
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let destination):
                self.osd.show("Exported \(destination.lastPathComponent)", symbol: "captions.bubble")
            case .failure(let error):
                self.error = "Subtitle export failed: \(error.localizedDescription)"
            }
        }
    }

    func exportDiagnosticReport() {
        let reportData: Data
        do {
            let payload = buildRedactedDiagnosticReport()
            reportData = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        } catch {
            metricsStatus = "Unable to build diagnostic report: \(error.localizedDescription)"
            return
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "")
        let filename = "luma-diagnostics-\(stamp).json"
        fileDialogs.export(
            title: "Export Diagnostic Report",
            filename: filename,
            type: .json,
            load: { reportData }
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let destination):
                self.metricsStatus = "Diagnostic report exported · \(destination.lastPathComponent) (paths & URLs redacted)"
                self.osd.show("Exported Diagnostic Report", symbol: "doc.text.magnifyingglass")
            case .failure(let error):
                self.metricsStatus = "Diagnostic export failed: \(error.localizedDescription)"
            }
        }
    }

    private func buildRedactedDiagnosticReport() -> [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info["CFBundleVersion"] as? String ?? "unknown"
        let bundleID = Bundle.main.bundleIdentifier ?? "com.august.lumaplayer"

        let screen = videoView?.window?.screen ?? window?.screen ?? NSScreen.main
        let refreshHz = screen?.maximumFramesPerSecond ?? 0
        let thermal: String = {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: return "nominal"
            case .fair: return "fair"
            case .serious: return "serious"
            case .critical: return "critical"
            @unknown default: return "unknown"
            }
        }()

        let mediaKind: String = {
            if path.isEmpty { return "none" }
            if path.hasPrefix("/") { return "local" }
            if path.hasPrefix("iive-media://") { return "managed-remote" }
            return "network-stream"
        }()

        let sanitizedFilters = activeAppliedFilters.map { filter -> String in
            Self.redactSensitiveStrings(in: filter)
        }

        let formatter = ISO8601DateFormatter()
        var report: [String: Any] = [
            "schema": 1,
            "generatedAtUTC": formatter.string(from: Date()),
            "privacy": "File paths, filenames, remote URLs, and credentials are redacted.",
            "app": [
                "version": version,
                "build": build,
                "bundleIdentifier": bundleID,
                "architecture": "arm64"
            ],
            "system": [
                "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
                "physicalMemoryGB": Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0,
                "activeProcessorCount": ProcessInfo.processInfo.activeProcessorCount,
                "thermalState": thermal,
                "displayMaxRefreshHz": refreshHz,
                "displayEDRHeadroom": displayEDRHeadroom
            ],
            "renderer": [
                "configuredBackend": videoRendererBackend,
                "activeBackend": activeRendererBackend,
                "systemHDRActive": systemHDRActive,
                "mpvEDREnabled": mpvEDREnabled,
                "mpvEDRActive": mpvEDRActive,
                "mpvEDRPeakNits": mpvEDRPeakNits,
                "toneMapping": mpvToneMapping,
                "gamutMapping": mpvGamutMapping,
                "debandEnabled": mpvDebandEnabled
            ],
            "enhancement": [
                "master": master,
                "automaticProtection": automatic,
                "autoProfile": autoEnhancementProfile,
                "autoProfileSummary": autoProfileSummary,
                "sr": sr,
                "fi": fi,
                "rifeTier": tier,
                "appleFIFactor": appleFIFactor,
                "appleFIQuality": appleFIQuality,
                "srStatus": srStatus,
                "fiStatus": fiStatus,
                "pipelineSummary": activePipelineSummary,
                "fallbackActive": fallback,
                "dynamicStage": rifePerformance.stage.rawValue,
                "activeFilters": sanitizedFilters,
                "iiveRife": meta("iive-rife"),
                "iiveFI": meta("iive-fi"),
                "iiveSR": meta("iive-sr")
            ],
            "playback": [
                "loaded": loaded,
                "paused": paused,
                "audioOnly": audioOnly,
                "hasMotionVideo": hasMotionVideo,
                "mediaSourceKind": mediaKind,
                "mediaID": Self.anonymizedPathHash(path),
                "sourceResolution": sourceDescription,
                "sourceCodec": sourceCodec,
                "sourceColor": sourceColor,
                "isDolbyVision": isDolbyVision,
                "containerFPS": number("container-fps") ?? 0,
                "estimatedVFFPS": number("estimated-vf-fps") ?? 0,
                "displayFPS": number("display-fps") ?? 0,
                "hwdecCurrent": snapshot["hwdec-current"] as? String ?? "none",
                "requestedDecoder": decoder,
                "frameDrops": number("frame-drop-count") ?? 0,
                "decoderFrameDrops": number("decoder-frame-drop-count") ?? 0,
                "avsyncMS": (number("avsync") ?? 0) * 1000.0,
                "processCPU": processCPU,
                "processMemory": memoryDescription("process-memory-bytes"),
                "peakMemory": memoryDescription("process-peak-sampled-footprint-bytes"),
                "recentError": Self.redactSensitiveStrings(in: error)
            ]
        ]
        if let switches = snapshot["media-switch-timing"] as? [[String: Any]], !switches.isEmpty {
            report["mediaSwitchTiming"] = switches
        }
        return report
    }

    private static func anonymizedPathHash(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var hash: UInt64 = 1469598103934665603
        for b in raw.utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return String(format: "media-%016llx", hash)
    }

    private static func redactSensitiveStrings(in text: String) -> String {
        guard !text.isEmpty else { return "" }
        var output = text
        let patterns = [
            "https?://[^\\s\"'<>]+",
            "davs?://[^\\s\"'<>]+",
            "rtsp://[^\\s\"'<>]+",
            "/Users/[^\\s\"':,;)\\]]+",
            "/Volumes/[^\\s\"':,;)\\]]+"
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: "<redacted>")
            }
        }
        return output
    }
}
