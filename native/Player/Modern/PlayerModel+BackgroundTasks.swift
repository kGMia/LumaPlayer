// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation

@MainActor extension PlayerModel {
    var activeSkipSegment: MediaSkipSegment? {
        guard detectIntroOutro, loaded, mediaSeekable, duration > 0, !skipSegments.isEmpty else { return nil }
        let pos = timeline.presentationPosition
        return skipSegments.first { $0.contains(pos) && !dismissedSkipSegmentIDs.contains($0.id) }
    }

    func skipSegmentAdvancesToNext(_ segment: MediaSkipSegment) -> Bool {
        segment.kind == .outro && canNext && segment.end >= max(0, duration - 15.0)
    }

    func skipActiveSegment() {
        guard let segment = activeSkipSegment else { return }
        skipSegment(segment, automatic: false)
    }

    func skipSegment(_ segment: MediaSkipSegment, automatic: Bool = false) {
        guard loaded, mediaSeekable, duration > 0 else { return }
        dismissedSkipSegmentIDs.insert(segment.id)
        autoSkippedSegmentIDs.insert(segment.id)
        if !automatic { PlayerHaptics.generic() }
        if skipSegmentAdvancesToNext(segment) {
            osd.show("Next Episode", symbol: "forward.end.fill")
            nextFile()
        } else {
            let target = min(max(0, duration - 1.0), segment.end)
            seek(target)
            osd.show(segment.kind == .intro ? "Skipped Intro" : "Skipped Outro", symbol: "forward.end.fill")
        }
    }

    func dismissActiveSkipSegment() {
        guard let segment = activeSkipSegment else { return }
        dismissedSkipSegmentIDs.insert(segment.id)
    }

    func refreshIntroOutroDetectionIfNeeded() {
        guard detectIntroOutro, loaded, hasMotionVideo, !path.isEmpty, duration >= 60 else { return }
        let chapterInputs = chapters.map { (title: $0.title, time: $0.time) }
        let chapterSig = chapterInputs.map { "\($0.title)@\(Int($0.time))" }.joined(separator: "|")
        let key = "\(path)|\(Int(duration))|\(chapterSig)"
        guard key != introOutroRequestKey else { return }
        introOutroRequestKey = key
        introOutroTask?.cancel()

        // Layer 1: apply instant chapter-based matches synchronously without waiting for background I/O.
        let immediate = IntroOutroDetector.detectFromChapters(chapterInputs, duration: duration)
        if skipSegments != immediate { skipSegments = immediate }
        if immediate.contains(where: { $0.kind == .intro }) && immediate.contains(where: { $0.kind == .outro }) {
            return
        }

        let targetPath = path
        let targetDuration = duration
        let siblings = queue.map(\.filename).filter { $0.hasPrefix("/") && $0 != targetPath }
        introOutroTask = Task.detached(priority: .utility) { [weak self] in
            // Yield briefly so initial video playback startup is never contended.
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard !Task.isCancelled else { return }
            let detected = await IntroOutroDetector.shared.detect(
                path: targetPath,
                duration: targetDuration,
                chapters: chapterInputs,
                siblingPaths: siblings
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath, self.detectIntroOutro else { return }
                if self.skipSegments != detected { self.skipSegments = detected }
            }
        }
    }


    func evaluateAutoSkipIfNeeded() {
        guard detectIntroOutro, loaded, !paused, !mediaSwitch.active,
              scrubPath == nil, timeline.pendingSeek == nil,
              playbackActivity == .playing, mediaSeekable else { return }
        guard let segment = activeSkipSegment, !autoSkippedSegmentIDs.contains(segment.id) else { return }
        if (segment.kind == .intro && autoSkipIntro) || (segment.kind == .outro && autoSkipOutro) {
            skipSegment(segment, automatic: true)
        }
    }

    func refreshEffectiveSourceIfNeeded() {
        guard autoDownsampleLowEffectiveSource, master, loaded, hasMotionVideo, !systemHDRActive,
              path.hasPrefix("/"), duration.isFinite, duration >= 10 else { return }
        let rawW = (source["w"] as? NSNumber)?.intValue ?? 0
        let rawH = (source["h"] as? NSNumber)?.intValue ?? 0
        let fps = number("container-fps") ?? 0
        guard rawW >= 320, rawH >= 320, fps > 0 else { return }
        let targetPath = path
        let targetDuration = duration
        let key = "\(targetPath)|\(rawW)x\(rawH)@\(Int((fps * 100).rounded()))"
        guard key != effectiveSourceKey else { return }
        effectiveSourceKey = key
        effectiveSourceTask?.cancel()
        effectiveSourceAnalyzing = true
        let ffmpegURL = FFmpegPreviewDecoder.executable
        effectiveSourceTask = Task.detached(priority: .utility) { [weak self] in
            if let cached = await EffectiveSourceAnalyzer.shared.cachedProfile(path: targetPath, width: rawW, height: rawH, fps: fps) {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.path == targetPath, self.autoDownsampleLowEffectiveSource else { return }
                    self.effectiveSourceAnalyzing = false
                    if self.effectiveSourceProfile != cached {
                        self.effectiveSourceProfile = cached
                        self.apply()
                    }
                }
                return
            }
            // Brief yield so initial playback startup is never contended.
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard !Task.isCancelled else { return }
            let profile = await EffectiveSourceAnalyzer.shared.analyze(
                path: targetPath,
                width: rawW,
                height: rawH,
                fps: fps,
                duration: targetDuration,
                ffmpegURL: ffmpegURL
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath, self.autoDownsampleLowEffectiveSource else { return }
                self.effectiveSourceAnalyzing = false
                self.effectiveSourceProfile = profile
                if profile.hasAnyReduction {
                    self.apply()
                }
            }
        }
    }

    /// Resource-gated background prewarm for the next local playlist item (all containers via AVURLAsset/libavformat)
    /// when its resolution differs from the current video: prewarms Apple FI, RIFE, FSRCNNXMetal, and/or AnimeSR ANE.
    func prewarmNextPlaylistAppleFIIfNeeded() {
        let wantsAppleFI = (fi == "apple")
        let wantsRIFE = (fi == "rife")
        let wantsFSR = sr.hasPrefix("fsrcnnx_metal")
        let wantsAnimeNeural = (sr == "anime_neural")
        guard (wantsAppleFI || wantsRIFE || wantsFSR || wantsAnimeNeural), master, !fallback, loaded, hasMotionVideo, !systemHDRActive,
              !paused, !windowTransition, !liveResizing, !enhancementWarming,
              scrubPath == nil, timeline.pendingSeek == nil,
              duration.isFinite, duration >= 10.0 else { return }
        // Trigger once playback has stabilized (~3s past startup quiet window) OR near EOF,
        // so both manual "Next Episode" mid-video and seamless auto-advance hit warm caches.
        let now = ProcessInfo.processInfo.systemUptime
        let remaining = duration - position
        let stablePastStartup = now >= startupQuietUntil + 2.35 && (telemetry.raw["media-started"] as? Bool == true)
        guard stablePastStartup || (remaining >= 3.0 && remaining <= 30.0) else { return }
        let nextIdx = queueIndex + 1
        guard nextIdx >= 0 && nextIdx < queue.count else { return }
        let nextPath = queue[nextIdx].filename
        guard nextPath.hasPrefix("/"), nextPath != path else { return }
        if wantsAppleFI || wantsRIFE {
            let fiMeta = meta(wantsRIFE ? "iive-rife" : "iive-fi")
            if let p95 = Double(fiMeta["p95_processing_ms"] ?? ""),
               let budget = Double(fiMeta["pair_budget_ms"] ?? ""),
               p95.isFinite, budget.isFinite, budget > 0, p95 >= budget * 0.70 { return }
        }
        let curW = (source["w"] as? NSNumber)?.intValue ?? 0
        let curH = (source["h"] as? NSNumber)?.intValue ?? 0
        let factor = rifePerformance.effectiveFactor(appleFIFactor)
        let quality = effectiveAppleFIQuality
        let rifeTier = rifePerformance.effectiveTier(tier)
        let fsrTier: Int32 = (sr == "fsrcnnx_metal16") ? 16 : 8
        let fiKeyPart = wantsAppleFI ? "apple-\(factor)-\(quality)" : (wantsRIFE ? "rife-\(rifeTier)" : "no-fi")
        let srKeyPart = wantsAnimeNeural ? "animesr" : (wantsFSR ? "fsr\(fsrTier)" : "no-sr")
        let key = "\(nextPath)|\(fiKeyPart)|\(srKeyPart)"
        guard key != nextPrewarmKey else { return }
        nextPrewarmKey = key
        nextPrewarmTask?.cancel()
        nextPrewarmTask = Task.detached(priority: .background) { [weak self] in
            var nw = 0, nh = 0
            var pw: Int32 = 0, ph: Int32 = 0
            if IIVELocalVideoPreview.probeVideoDimensions(forPath: nextPath, width: &pw, height: &ph), pw > 0, ph > 0 {
                nw = Int(pw); nh = Int(ph)
            } else {
                let url = URL(fileURLWithPath: nextPath)
                let asset = AVURLAsset(url: url)
                if let track = try? await asset.loadTracks(withMediaType: .video).first,
                   let naturalSize = try? await track.load(.naturalSize),
                   let transform = try? await track.load(.preferredTransform) {
                    let transformed = naturalSize.applying(transform)
                    nw = Int(abs(transformed.width).rounded())
                    nh = Int(abs(transformed.height).rounded())
                }
            }
            guard !Task.isCancelled else { return }
            // Same resolution already hits the warm in-memory / disk cache with zero work.
            guard nw >= 64, nh >= 64, (nw & 1) == 0, (nh & 1) == 0, nw <= 3840, nh <= 2160,
                  (nw != curW || nh != curH) else { return }
            let finalW = Int32(nw), finalH = Int32(nh)
            let canPrewarmAnimeSR = wantsAnimeNeural && finalW <= 1920 && finalH <= 1080
            // AnimeSR runs before FI at native FPS, so downstream FI receives 2x dimensions.
            let fiW: Int32 = canPrewarmAnimeSR ? min(3840, finalW * 2) : finalW
            let fiH: Int32 = canPrewarmAnimeSR ? min(2160, finalH * 2) : finalH
            await MainActor.run {
                guard let self, !self.paused, self.nextPrewarmKey == key else { return }
                if canPrewarmAnimeSR && self.sr == "anime_neural" {
                    self.session?.prewarmAnimeSR(withWidth: finalW, height: finalH, is10Bit: self.appleFIHDRSupported)
                }
                if wantsAppleFI && self.fi == "apple" {
                    self.session?.prewarmAppleFI(withWidth: fiW, height: fiH, factor: Int32(factor), quality: quality, is10Bit: self.appleFIHDRSupported)
                }
                if wantsRIFE && self.fi == "rife" {
                    self.session?.prewarmRIFE(withWidth: fiW, height: fiH, tier: rifeTier)
                }
                if wantsFSR && self.sr.hasPrefix("fsrcnnx_metal") && finalW <= 2560 && finalH <= 1440 {
                    self.session?.prewarmFSRCNNX(withWidth: finalW, height: finalH, tier: fsrTier)
                }
            }
        }
    }

    /// Background prewarm for FSRCNNXMetal (MPSGraph) or AnimeSR (Core ML ANE) so enabling SR or toggling tiers avoids first-frame stalls.
    func prewarmFSRCNNXIfNeeded() {
        guard loaded, hasMotionVideo, !systemHDRActive, (metalSRColorSupported || appleFIHDRSupported),
              !windowTransition, !liveResizing, !enhancementWarming else { return }
        let rawW = (source["w"] as? NSNumber)?.intValue ?? 0
        let rawH = (source["h"] as? NSNumber)?.intValue ?? 0
        guard rawW >= 64, rawH >= 64, rawW <= 2560, rawH <= 1440, (rawW & 1) == 0, (rawH & 1) == 0 else { return }
        let wantsAnimeNeural = (rawW <= 1920 && rawH <= 1080) && ((sr == "anime_neural") || (detectedAnimeResult.isAnime && min(rawW, rawH) <= 576))
        let use10Bit = isHDRSource || sourceBitDepth >= 10
        let targetTier: Int32 = (sr == "fsrcnnx_metal16") ? 16 : 8
        let key = wantsAnimeNeural ? "animesr|\(rawW)x\(rawH)|\(use10Bit ? 1 : 0)" : "fsr|\(rawW)x\(rawH)|\(targetTier)"
        guard key != fsrPrewarmKey else { return }
        fsrPrewarmKey = key
        fsrPrewarmTask?.cancel()
        fsrPrewarmTask = Task.detached(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.loaded, self.fsrPrewarmKey == key else { return }
                if wantsAnimeNeural {
                    self.session?.prewarmAnimeSR(withWidth: Int32(rawW), height: Int32(rawH), is10Bit: use10Bit)
                } else {
                    self.session?.prewarmFSRCNNX(withWidth: Int32(rawW), height: Int32(rawH), tier: targetTier)
                }
            }
        }
    }

}
