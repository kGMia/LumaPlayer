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
}
