// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation

@MainActor extension PlayerModel {
    var effectiveChapters: [MediaChapter] {
        chapters.isEmpty ? (showDetectedChapters ? generatedChapters : []) : chapters
    }

    var chapterAnalysisStateLabel: String {
        if chapterWriteBusy {
            return String(localized: "Writing Chapters…")
        }
        if chapterAnalysisBusy {
            let pct = Int((min(1, max(0, chapterAnalysisProgress)) * 100).rounded())
            return pct > 0 ? String(localized: "Analyzing… \(pct)%") : String(localized: "Analyzing…")
        }
        if !chapters.isEmpty {
            return chapterSummaries.isEmpty
                ? String(localized: "\(chapters.count) Embedded Chapters")
                : String(localized: "\(chapters.count) Embedded · Summarized")
        }
        if !generatedChapters.isEmpty {
            if !showDetectedChapters {
                return String(localized: "\(generatedChapters.count) Detected (Hidden)")
            }
            if chapterAnalysisEngineUsed == .vlmExperimental {
                return String(localized: "\(generatedChapters.count) Chapters · Local VLM")
            }
            if chapterAnalysisEngineUsed == .appleFoundationModels {
                return String(localized: "\(generatedChapters.count) Chapters · Apple Intelligence")
            }
            return chapterAnalysisAccuracyUsed == .high
                ? String(localized: "\(generatedChapters.count) Chapters · High Quality")
                : String(localized: "\(generatedChapters.count) Chapters Detected")
        }
        return String(localized: "Not Analyzed")
    }

    func chapterSummary(for id: Int) -> String? {
        chapterSummaries[id]
    }

    var canWriteChaptersToVideo: Bool {
        loaded && hasMotionVideo && path.hasPrefix("/") && !effectiveChapters.isEmpty
            && !chapterAnalysisBusy && !chapterWriteBusy && ChapterFileWriter.supports(path: path)
    }

    func cancelChapterAnalysis() {
        chapterAnalysisTask?.cancel()
        chapterAnalysisTask = nil
        chapterAnalysisBusy = false
        chapterAnalysisProgress = 0
        chapterAnalysisStatus = ""
    }

    func writeChaptersToVideoFile() {
        guard loaded, hasMotionVideo, path.hasPrefix("/"), duration.isFinite, duration > 0,
              !chapterWriteBusy, !chapterAnalysisBusy else { return }
        let sourceChapters = effectiveChapters.sorted { $0.time < $1.time }
        guard !sourceChapters.isEmpty else { return }
        let targetPath = path
        let targetDuration = duration
        let engineMode = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let usedEngine = chapterAnalysisEngineUsed
        let usedAccuracy = chapterAnalysisAccuracyUsed
        let outputLang = (AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto).resolved

        var rawEntries: [ChapterFileWriter.ChapterEntry] = []
        for (idx, ch) in sourceChapters.enumerated() {
            let end = idx + 1 < sourceChapters.count ? sourceChapters[idx + 1].time : targetDuration
            let summary = (chapterSummaries[ch.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let embeddedTitle: String
            if !summary.isEmpty && !ch.title.contains(summary) {
                embeddedTitle = "\(ch.title) · \(summary)"
            } else {
                embeddedTitle = ch.title
            }
            rawEntries.append(ChapterFileWriter.ChapterEntry(title: embeddedTitle, start: ch.time, end: max(ch.time + 0.1, end)))
        }
        let entries = ChapterFileWriter.normalizeEntries(rawEntries, minGap: 1.0)
        guard !entries.isEmpty else { return }
        var analyzedForCache: [AnalyzedChapter] = []
        var updatedSummaries: [Int: String] = [:]
        for (idx, entry) in entries.enumerated() {
            let parts = chapterDisplayParts(for: MediaChapter(id: idx, title: entry.title, time: entry.start))
            let summary = parts.summary ?? ""
            analyzedForCache.append(AnalyzedChapter(id: idx, time: entry.start, endTime: entry.end, title: entry.title, summary: summary, isGenerated: false))
            if !summary.isEmpty { updatedSummaries[idx] = summary }
        }

        chapterWriteTask?.cancel()
        chapterWriteBusy = true
        chapterAnalysisStatus = String(localized: "Writing chapters to video file…")
        osd.show("Writing Chapters to Video…", symbol: "square.and.arrow.down")

        let ffmpegURL = FFmpegPreviewDecoder.executable
        chapterWriteTask = Task.detached(priority: .utility) { [weak self] in
            let existingTagCache = await ContentTagRecommender.shared.cachedResult(path: targetPath)
            do {
                try await ChapterFileWriter.write(chapters: entries, toVideoPath: targetPath, ffmpegURL: ffmpegURL)
                let updatedStamp = PlaybackFileStamp.read(targetPath)
                let statusNote = String(localized: "Wrote \(entries.count) chapters into video file (lossless)")
                let cacheResult = ChapterAnalysisResult(
                    chapters: analyzedForCache,
                    engineRequested: engineMode,
                    engineUsed: usedEngine,
                    accuracy: usedAccuracy,
                    outputLanguage: outputLang,
                    note: statusNote,
                    updatedAt: Date().timeIntervalSince1970
                )
                await ChapterAnalysisEngine.shared.storeUpdatedResult(cacheResult, path: targetPath, chapterCount: entries.count)
                if let existingTagCache {
                    await ContentTagRecommender.shared.storeUpdatedResult(existingTagCache, path: targetPath)
                }
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.chapterWriteBusy = false
                    if let updatedStamp { self.localMemoryContext = (targetPath, updatedStamp) }
                    self.chapters = entries.enumerated().map { MediaChapter(id: $0.offset, title: $0.element.title, time: $0.element.start) }
                    self.generatedChapters = []
                    self.chapterSummaries = updatedSummaries
                    self.chapterAnalysisKey = "\(targetPath)|\(Int(targetDuration))|ch=\(entries.count)"
                    self.chapterAnalysisStatus = statusNote
                    self.osd.show("Saved \(entries.count) Chapters to Video", symbol: "checkmark.circle.fill")
                }
            } catch {
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.chapterWriteBusy = false
                    self.chapterAnalysisStatus = error.localizedDescription
                    self.osd.show("Could not write chapters", symbol: "exclamationmark.triangle")
                }
            }
        }
    }

    private nonisolated static func loadAnalysisNFOContext(for path: String) async -> AnalysisNFOContext? {
        guard path.hasPrefix("/") else { return nil }
        async let nfoSnapTask = MediaNFOCache.shared.localSnapshot(for: path)
        let onlineMovie: OnlineMovie? = await MainActor.run {
            OnlineMovieLibrary.shared.movie(for: path)
        }
        let validatedOnline: OnlineMovie?
        if let onlineMovie {
            validatedOnline = onlineMovie
        } else {
            let hasSaved = await MainActor.run { OnlineMovieLibrary.shared.hasSavedMatch(path) }
            if hasSaved {
                await OnlineMovieLibrary.shared.validate(path, prefetchPoster: false)
                validatedOnline = await MainActor.run { OnlineMovieLibrary.shared.movie(for: path) }
            } else {
                validatedOnline = nil
            }
        }

        let snapshot = await nfoSnapTask
        let meta = snapshot.metadata
        let hasLocalNFO = meta?.hasContent == true
        let hasOnline = validatedOnline != nil
        guard hasLocalNFO || hasOnline else { return nil }

        let onlineGenres = (validatedOnline?.genres ?? []).map(\.name).filter { !$0.isEmpty }
        let onlineActors = (validatedOnline?.credits?.cast ?? []).map(\.name).filter { !$0.isEmpty }
        let onlineDirectors = (validatedOnline?.credits?.crew ?? [])
            .filter { ($0.job ?? "").caseInsensitiveCompare("Director") == .orderedSame }
            .map(\.name)
            .filter { !$0.isEmpty }
        let onlineStudio = validatedOnline?.productionCompanies?.first?.name ?? ""
        let onlineOverview = (validatedOnline?.overview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        func mergedList(_ primary: [String], _ secondary: [String]) -> [String] {
            var out = primary
            for item in secondary where !out.contains(where: { $0.caseInsensitiveCompare(item) == .orderedSame }) {
                out.append(item)
            }
            return out
        }

        let title = (meta?.title.isEmpty == false ? meta!.title : (validatedOnline?.title ?? ""))
        let originalTitle = (meta?.originalTitle.isEmpty == false ? meta!.originalTitle : (validatedOnline?.originalTitle ?? ""))
        let year = (meta?.year.isEmpty == false ? meta!.year : (validatedOnline?.year ?? ""))
        let studio = (meta?.studio.isEmpty == false ? meta!.studio : onlineStudio)
        let plot = (meta?.plot.isEmpty == false ? meta!.plot : onlineOverview)

        let ctx = AnalysisNFOContext(
            title: title,
            originalTitle: originalTitle,
            year: year,
            genres: mergedList(meta?.genres ?? [], onlineGenres),
            actors: mergedList(meta?.actors ?? [], onlineActors),
            actorRoles: meta?.actorRoles ?? [:],
            directors: mergedList(meta?.directors ?? [], onlineDirectors),
            studio: studio,
            existingTags: meta?.tags ?? [],
            mpaa: meta?.mpaa ?? "",
            plot: plot,
            hasLocalNFO: hasLocalNFO,
            hasOnlineMetadata: hasOnline
        )
        return ctx.hasUsefulInfo ? ctx : nil
    }

    func clearAnalysisCaches() async {
        await AnalysisDiskCache.clearAll()
        for windowModel in PlayerWindowRegistry.shared.models {
            windowModel.chapterAnalysisTask?.cancel()
            windowModel.chapterAnalysisTask = nil
            windowModel.chapterAnalysisKey = ""
            windowModel.chapterAnalysisBusy = false
            windowModel.chapterAnalysisProgress = 0
            windowModel.chapterAnalysisStatus = ""
            windowModel.generatedChapters = []
            windowModel.chapterSummaries = [:]

            windowModel.tagRecommendationTask?.cancel()
            windowModel.tagRecommendationTask = nil
            windowModel.tagRecommendationKey = ""
            windowModel.tagRecommendationBusy = false
            windowModel.tagRecommendationProgress = 0
            windowModel.tagRecommendationStatus = ""
            windowModel.recommendedTags = []
            windowModel.recommendedTagOverview = ""
            windowModel.selectedRecommendedTags = []

            windowModel.introOutroTask?.cancel()
            windowModel.introOutroTask = nil
            windowModel.introOutroRequestKey = ""
            windowModel.skipSegments = []
            windowModel.dismissedSkipSegmentIDs = []
            windowModel.autoSkippedSegmentIDs = []
        }
    }

    private func currentSubtitleExtractionInputs() -> (externalPaths: [String], hasEmbeddedText: Bool) {
        let tracks = snapshot["track-list"] as? [[String: Any]] ?? []
        var selectedExternal: [String] = []
        var otherExternal: [String] = []
        var hasEmbeddedText = false
        let textCodecs: Set<String> = ["subrip", "srt", "ass", "ssa", "webvtt", "mov_text", "text", "utf8", "tx3g"]
        for t in tracks where t["type"] as? String == "sub" {
            if let ext = t["external-filename"] as? String, ext.hasPrefix("/") {
                if t["selected"] as? Bool == true {
                    selectedExternal.append(ext)
                } else {
                    otherExternal.append(ext)
                }
            } else {
                let codec = (t["codec"] as? String ?? "").lowercased()
                if textCodecs.contains(where: { codec.contains($0) }) || codec.isEmpty {
                    hasEmbeddedText = true
                }
            }
        }
        return (selectedExternal + otherExternal, hasEmbeddedText)
    }

    private nonisolated static func loadAnalysisSubtitleContext(for path: String,
                                                              activeExternalSubPaths: [String],
                                                              hasEmbeddedTextSub: Bool) async -> AnalysisSubtitleContext? {
        guard path.hasPrefix("/") else { return nil }
        var candidates: [URL] = activeExternalSubPaths.map { URL(fileURLWithPath: $0) }
        let matched = FolderMedia.matchingSubtitles(for: URL(fileURLWithPath: path))
        if let primary = matched.primary { candidates.append(primary) }
        if let secondary = matched.secondary { candidates.append(secondary) }

        var tried = Set<String>()
        for url in candidates {
            let std = url.standardizedFileURL.path
            guard tried.insert(std).inserted else { continue }
            if let parsed = AnalysisSubtitleContext.load(from: url), parsed.hasContent {
                return parsed
            }
        }

        // Fall back to extracting the first embedded text subtitle track via ffmpeg when available.
        guard hasEmbeddedTextSub, let ffmpeg = FFmpegPreviewDecoder.executable else { return nil }
        return await extractEmbeddedSubtitleViaFFmpeg(videoPath: path, ffmpegURL: ffmpeg)
    }

    private nonisolated static func extractEmbeddedSubtitleViaFFmpeg(videoPath: String, ffmpegURL: URL) async -> AnalysisSubtitleContext? {
        let res = await ManagedProcessRunner.run(
            executable: ffmpegURL,
            args: ["-v", "error", "-i", videoPath, "-map", "0:s:0", "-f", "srt", "-"],
            timeoutSeconds: 6.0,
            captureStdout: true,
            captureStderr: false
        )
        guard !res.wasCancelled, !res.timedOut, res.exitCode == 0,
              !res.stdout.isEmpty, res.stdout.count <= 8_388_608,
              let text = AnalysisSubtitleContext.decodeText(res.stdout) else { return nil }
        return AnalysisSubtitleContext.parse(text: text, sourceName: "embedded.srt")
    }

    func analyzeChapters(force: Bool = false, preserveCurrentBoundaries: Bool = false) {
        guard loaded, hasMotionVideo, !path.isEmpty, duration >= 30 else { return }
        let targetPath = path
        let targetDuration = duration
        let sourceList: [MediaChapter] = preserveCurrentBoundaries && !effectiveChapters.isEmpty ? effectiveChapters : chapters
        let existing = sourceList.map { (title: $0.title, time: $0.time) }
        let engine = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let accuracy = AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced
        let outputLang = AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto
        let vlmEndpoint = chapterVLMEndpoint
        let vlmModelName = chapterVLMModelName
        let vlmPath = chapterVLMModelPath
        let subInputs = currentSubtitleExtractionInputs()
        if !showDetectedChapters && chapters.isEmpty { showDetectedChapters = true }
        chapterAnalysisTask?.cancel()
        chapterAnalysisBusy = true
        chapterAnalysisProgress = 0.02
        chapterAnalysisStatus = existing.isEmpty ? String(localized: "Scanning scene transitions…") : String(localized: "Summarizing chapters…")
        if force { osd.show(existing.isEmpty ? "Analyzing Chapters…" : "Summarizing Chapters…", symbol: "sparkles") }
        let progressHandler: @Sendable (Double, String) -> Void = { [weak self] progress, message in
            guard let model = self else { return }
            Task { @MainActor in
                guard model.path == targetPath, model.chapterAnalysisBusy else { return }
                model.chapterAnalysisProgress = progress
                if !message.isEmpty { model.chapterAnalysisStatus = message }
            }
        }
        chapterAnalysisTask = Task.detached(priority: .utility) { [weak self] in
            async let nfoTask = Self.loadAnalysisNFOContext(for: targetPath)
            async let subTask = Self.loadAnalysisSubtitleContext(
                for: targetPath,
                activeExternalSubPaths: subInputs.externalPaths,
                hasEmbeddedTextSub: subInputs.hasEmbeddedText
            )
            let (nfoContext, subtitleContext) = await (nfoTask, subTask)
            let result = await ChapterAnalysisEngine.shared.analyze(
                path: targetPath,
                duration: targetDuration,
                existingChapters: existing,
                engine: engine,
                accuracy: accuracy,
                outputLanguage: outputLang,
                nfoContext: nfoContext,
                subtitleContext: subtitleContext,
                vlmEndpoint: vlmEndpoint,
                vlmModelName: vlmModelName,
                vlmModelPath: vlmPath,
                ffmpegURL: FFmpegPreviewDecoder.executable,
                forceRefresh: force,
                onProgress: progressHandler
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath else { return }
                self.applyChapterAnalysisResult(result, showOSD: force)
            }
        }
    }

    func restoreOrAutoAnalyzeChaptersIfNeeded() {
        guard loaded, hasMotionVideo, path.hasPrefix("/"), duration >= 30 else { return }
        let key = "\(path)|\(Int(duration))|ch=\(chapters.count)"
        guard key != chapterAnalysisKey else { return }
        chapterAnalysisKey = key
        let targetPath = path
        let targetDuration = duration
        let existing = chapters.map { (title: $0.title, time: $0.time) }
        let shouldAutoRun = autoDetectChapters && existing.isEmpty
        let engine = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let accuracy = AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced
        let outputLang = AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto
        let vlmEndpoint = chapterVLMEndpoint
        let vlmModelName = chapterVLMModelName
        let vlmPath = chapterVLMModelPath
        let subInputs = currentSubtitleExtractionInputs()
        let progressHandler: @Sendable (Double, String) -> Void = { [weak self] progress, message in
            guard let model = self else { return }
            Task { @MainActor in
                guard model.path == targetPath, model.chapterAnalysisBusy else { return }
                model.chapterAnalysisProgress = progress
                if !message.isEmpty { model.chapterAnalysisStatus = message }
            }
        }
        chapterAnalysisTask?.cancel()
        chapterAnalysisTask = Task.detached(priority: .utility) { [weak self] in
            if let cached = await ChapterAnalysisEngine.shared.cachedResult(path: targetPath, chapterCount: existing.count) {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.applyChapterAnalysisResult(cached, showOSD: false)
                }
                return
            }
            guard shouldAutoRun else { return }
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath else { return }
                self.chapterAnalysisBusy = true
                self.chapterAnalysisProgress = 0.02
                self.chapterAnalysisStatus = String(localized: "Scanning scene transitions…")
            }
            async let nfoTask = Self.loadAnalysisNFOContext(for: targetPath)
            async let subTask = Self.loadAnalysisSubtitleContext(
                for: targetPath,
                activeExternalSubPaths: subInputs.externalPaths,
                hasEmbeddedTextSub: subInputs.hasEmbeddedText
            )
            let (nfoContext, subtitleContext) = await (nfoTask, subTask)
            let result = await ChapterAnalysisEngine.shared.analyze(
                path: targetPath,
                duration: targetDuration,
                existingChapters: existing,
                engine: engine,
                accuracy: accuracy,
                outputLanguage: outputLang,
                nfoContext: nfoContext,
                subtitleContext: subtitleContext,
                vlmEndpoint: vlmEndpoint,
                vlmModelName: vlmModelName,
                vlmModelPath: vlmPath,
                ffmpegURL: FFmpegPreviewDecoder.executable,
                forceRefresh: false,
                onProgress: progressHandler
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath else { return }
                self.applyChapterAnalysisResult(result, showOSD: false)
            }
        }
    }

    private func applyChapterAnalysisResult(_ result: ChapterAnalysisResult, showOSD: Bool) {
        chapterAnalysisBusy = false
        chapterAnalysisProgress = result.chapters.isEmpty ? 0 : 1.0
        chapterAnalysisEngineUsed = result.engineUsed
        chapterAnalysisAccuracyUsed = result.accuracy
        chapterAnalysisStatus = result.note
        var summaries: [Int: String] = [:]
        for item in result.chapters where !item.summary.isEmpty {
            summaries[item.id] = item.summary
        }
        chapterSummaries = summaries
        if chapters.isEmpty {
            generatedChapters = result.chapters.map { MediaChapter(id: $0.id, title: $0.title, time: $0.time) }
        } else {
            if result.chapters.count == chapters.count {
                chapters = result.chapters.map { MediaChapter(id: $0.id, title: $0.title, time: $0.time) }
            }
            generatedChapters = []
        }
        if showOSD {
            if !result.chapters.isEmpty {
                osd.show("Analyzed \(result.chapters.count) Chapters", symbol: "sparkles")
            } else if !result.note.isEmpty {
                osd.show("\(result.note)", symbol: "info.circle")
            }
        }
    }

    /// Inserts a manual chapter split at the current playback position (mirrors Add Time Marker).
    func splitChapterAtCurrentPosition() {
        guard loaded, hasMotionVideo, position.isFinite, duration.isFinite, duration > 1 else { return }
        let splitTime = min(max(0, position), max(0, duration - 0.5))
        var list = effectiveChapters.sorted { $0.time < $1.time }
        if list.isEmpty {
            list = [MediaChapter(id: 0, title: String(localized: "Chapter 1"), time: 0)]
        }
        guard !list.contains(where: { abs($0.time - splitTime) < 1.0 }) else {
            osd.show("A chapter boundary already exists here", symbol: "scissors")
            return
        }
        let oldSummariesByTime: [(time: Double, summary: String)] = list.compactMap { ch in
            guard let s = chapterSummaries[ch.id], !s.isEmpty else { return nil }
            return (ch.time, s)
        }
        list.append(MediaChapter(id: list.count, title: String(localized: "Chapter \(list.count + 1)"), time: splitTime))
        list.sort { $0.time < $1.time }
        applyEditedChapterList(list, previousSummaries: oldSummariesByTime, statusNote: String(localized: "Split chapter at \(FrameActions.timestamp(splitTime))"))
        osd.show("Split Chapter · \(FrameActions.timestamp(splitTime))", symbol: "scissors")
    }

    func updateChapter(id: Int, title: String, summary: String, time: Double) {
        var list = effectiveChapters.sorted { $0.time < $1.time }
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        let clampedTime = idx == 0 ? 0 : min(max(0.5, time), max(0.5, duration - 0.5))
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        var summariesByTime: [(time: Double, summary: String)] = list.compactMap { ch in
            guard ch.id != id, let s = chapterSummaries[ch.id], !s.isEmpty else { return nil }
            return (ch.time, s)
        }
        if !cleanSummary.isEmpty { summariesByTime.append((clampedTime, cleanSummary)) }
        list[idx] = MediaChapter(id: id, title: cleanTitle.isEmpty ? String(localized: "Chapter \(idx + 1)") : cleanTitle, time: clampedTime)
        list.sort { $0.time < $1.time }
        applyEditedChapterList(list, previousSummaries: summariesByTime, statusNote: String(localized: "Updated chapter"))
    }

    func deleteChapter(id: Int) {
        var list = effectiveChapters.sorted { $0.time < $1.time }
        guard list.count > 1, let idx = list.firstIndex(where: { $0.id == id }) else { return }
        let summariesByTime: [(time: Double, summary: String)] = list.compactMap { ch in
            guard ch.id != id, let s = chapterSummaries[ch.id], !s.isEmpty else { return nil }
            return (ch.time, s)
        }
        list.remove(at: idx)
        applyEditedChapterList(list, previousSummaries: summariesByTime, statusNote: String(localized: "Removed chapter"))
    }

    private func applyEditedChapterList(_ sortedList: [MediaChapter], previousSummaries: [(time: Double, summary: String)], statusNote: String) {
        var deduped: [MediaChapter] = []
        for ch in sortedList {
            if let last = deduped.last, abs(ch.time - last.time) < 0.5 { continue }
            deduped.append(MediaChapter(id: deduped.count, title: ch.title, time: ch.time))
        }
        var newSummaries: [Int: String] = [:]
        for ch in deduped {
            if let match = previousSummaries.first(where: { abs($0.time - ch.time) < 0.5 }) {
                newSummaries[ch.id] = match.summary
            }
        }
        chapterSummaries = newSummaries
        if chapters.isEmpty {
            if !showDetectedChapters { showDetectedChapters = true }
            generatedChapters = deduped
        } else {
            chapters = deduped
            generatedChapters = []
        }
        chapterAnalysisStatus = statusNote
        persistEditedChapters(deduped, summaries: newSummaries, note: statusNote)
    }

    private func persistEditedChapters(_ list: [MediaChapter], summaries: [Int: String], note: String) {
        guard path.hasPrefix("/"), duration.isFinite, duration > 0 else { return }
        let targetPath = path
        let targetDuration = duration
        let countKey = chapters.isEmpty ? 0 : list.count
        let engineMode = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let usedEngine = chapterAnalysisEngineUsed
        let usedAccuracy = chapterAnalysisAccuracyUsed
        let outputLang = (AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto).resolved
        let analyzed: [AnalyzedChapter] = list.enumerated().map { idx, ch in
            let end = idx + 1 < list.count ? list[idx + 1].time : targetDuration
            return AnalyzedChapter(id: idx, time: ch.time, endTime: max(ch.time + 0.1, end), title: ch.title, summary: summaries[ch.id] ?? "", isGenerated: chapters.isEmpty)
        }
        let cacheResult = ChapterAnalysisResult(chapters: analyzed, engineRequested: engineMode, engineUsed: usedEngine, accuracy: usedAccuracy, outputLanguage: outputLang, note: note, updatedAt: Date().timeIntervalSince1970)
        Task.detached(priority: .utility) {
            await ChapterAnalysisEngine.shared.storeUpdatedResult(cacheResult, path: targetPath, chapterCount: countKey)
        }
    }

    var tagRecommendationStateLabel: String {
        if tagRecommendationBusy {
            let pct = Int((min(1, max(0, tagRecommendationProgress)) * 100).rounded())
            return pct > 0 ? String(localized: "Analyzing… \(pct)%") : String(localized: "Analyzing…")
        }
        if !recommendedTags.isEmpty {
            switch tagRecommendationEngineUsed {
            case .vlmExperimental:
                return String(localized: "\(recommendedTags.count) Tags · Local VLM")
            case .appleFoundationModels:
                return String(localized: "\(recommendedTags.count) Tags · Apple Intelligence")
            case .native:
                return String(localized: "\(recommendedTags.count) Tags · Cached")
            }
        }
        return String(localized: "Not Analyzed")
    }

    func cancelTagRecommendation() {
        tagRecommendationTask?.cancel()
        tagRecommendationTask = nil
        tagRecommendationBusy = false
        tagRecommendationProgress = 0
        tagRecommendationStatus = ""
    }

    func recommendContentTags(force: Bool = false) {
        guard loaded, hasMotionVideo, !path.isEmpty, duration >= 10 else { return }
        let targetPath = path
        let targetDuration = duration
        let targetTitle = title
        let engine = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let accuracy = AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced
        let outputLang = AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto
        let vlmEndpoint = chapterVLMEndpoint
        let vlmModelName = chapterVLMModelName
        let subInputs = currentSubtitleExtractionInputs()
        tagRecommendationTask?.cancel()
        tagRecommendationBusy = true
        tagRecommendationProgress = 0.05
        tagRecommendationStatus = String(localized: "Sampling representative frames…")
        if force { osd.show("Recommending Tags…", symbol: "tag.fill") }
        let progressHandler: @Sendable (Double, String) -> Void = { [weak self] progress, message in
            guard let model = self else { return }
            Task { @MainActor in
                guard model.path == targetPath, model.tagRecommendationBusy else { return }
                model.tagRecommendationProgress = progress
                if !message.isEmpty { model.tagRecommendationStatus = message }
            }
        }
        tagRecommendationTask = Task.detached(priority: .utility) { [weak self] in
            async let nfoTask = Self.loadAnalysisNFOContext(for: targetPath)
            async let subTask = Self.loadAnalysisSubtitleContext(
                for: targetPath,
                activeExternalSubPaths: subInputs.externalPaths,
                hasEmbeddedTextSub: subInputs.hasEmbeddedText
            )
            let (nfoContext, subtitleContext) = await (nfoTask, subTask)
            let result = await ContentTagRecommender.shared.recommend(
                path: targetPath,
                duration: targetDuration,
                titleHint: targetTitle,
                engine: engine,
                accuracy: accuracy,
                outputLanguage: outputLang,
                nfoContext: nfoContext,
                subtitleContext: subtitleContext,
                vlmEndpoint: vlmEndpoint,
                vlmModelName: vlmModelName,
                forceRefresh: force,
                onProgress: progressHandler
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.path == targetPath else { return }
                self.applyTagRecommendationResult(result, showOSD: force)
            }
        }
    }

    func restoreCachedTagRecommendationIfNeeded() {
        guard loaded, hasMotionVideo, path.hasPrefix("/"), duration >= 10 else { return }
        let key = "\(path)|\(Int(duration))"
        guard key != tagRecommendationKey else { return }
        tagRecommendationKey = key
        let targetPath = path
        tagRecommendationTask?.cancel()
        tagRecommendationTask = Task.detached(priority: .utility) { [weak self] in
            if let cached = await ContentTagRecommender.shared.cachedResult(path: targetPath) {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.applyTagRecommendationResult(cached, showOSD: false)
                }
            }
        }
    }

    private func applyTagRecommendationResult(_ result: TagRecommendationResult, showOSD: Bool) {
        tagRecommendationBusy = false
        tagRecommendationProgress = result.tags.isEmpty ? 0 : 1.0
        tagRecommendationEngineUsed = result.engineUsed
        tagRecommendationStatus = result.note
        recommendedTags = result.tags
        recommendedTagOverview = result.overview
        selectedRecommendedTags = Set(result.tags.filter { $0.confidence >= 0.6 }.map(\.name))
        if selectedRecommendedTags.isEmpty && !result.tags.isEmpty {
            selectedRecommendedTags = Set(result.tags.prefix(5).map(\.name))
        }
        if showOSD {
            if !result.tags.isEmpty {
                osd.show("Recommended \(result.tags.count) Tags", symbol: "tag.fill")
            } else if !result.note.isEmpty {
                osd.show("\(result.note)", symbol: "info.circle")
            }
        }
    }

    func applySelectedRecommendedTagsToNFO() {
        guard path.hasPrefix("/") else {
            osd.show("Tags can only be saved to local files", symbol: "info.circle")
            return
        }
        let chosen = recommendedTags.map(\.name).filter { selectedRecommendedTags.contains($0) }
        guard !chosen.isEmpty else { return }
        let targetPath = path
        let fallbackTitle = title
        let overviewText = recommendedTagOverview
        Task.detached(priority: .utility) { [weak self] in
            let snapshot = await MediaNFOCache.shared.localSnapshot(for: targetPath)
            var metadata = snapshot.metadata ?? MediaNFOMetadata()
            if metadata.title.isEmpty { metadata.title = fallbackTitle }
            if metadata.plot.isEmpty && !overviewText.isEmpty { metadata.plot = overviewText }
            var merged = metadata.tags
            for tag in chosen where !merged.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                merged.append(tag)
            }
            metadata.tags = Array(merged.prefix(36))
            do {
                _ = try await MediaNFOCache.shared.saveLocalMetadata(
                    metadata,
                    forMediaPath: targetPath,
                    preferredNFOURL: snapshot.nfoURL,
                    expectedModification: snapshot.modification,
                    expectedContents: snapshot.contents,
                    expectsMissing: snapshot.nfoURL == nil
                )
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.tagRecommendationStatus = String(localized: "Saved \(chosen.count) tags to local NFO")
                    self.osd.show("Saved \(chosen.count) Tags to NFO", symbol: "checkmark.circle.fill")
                }
            } catch {
                await MainActor.run {
                    guard let self, self.path == targetPath else { return }
                    self.tagRecommendationStatus = String(localized: "Could not save tags to NFO: \(error.localizedDescription)")
                    self.osd.show("Could not save tags to NFO", symbol: "exclamationmark.triangle")
                }
            }
        }
    }

    func addRecommendedTag(_ rawName: String) {
        let clean = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if !recommendedTags.contains(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            recommendedTags.append(RecommendedTag(name: clean, category: .other, confidence: 1.0))
        }
        selectedRecommendedTags.insert(clean)
        persistEditedTagRecommendation()
    }

    func removeRecommendedTag(_ name: String) {
        recommendedTags.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        selectedRecommendedTags.remove(name)
        persistEditedTagRecommendation()
    }

    func updateRecommendedTagOverview(_ overview: String) {
        recommendedTagOverview = overview.trimmingCharacters(in: .whitespacesAndNewlines)
        persistEditedTagRecommendation()
    }

    private func persistEditedTagRecommendation() {
        guard path.hasPrefix("/") else { return }
        let targetPath = path
        let result = TagRecommendationResult(
            tags: recommendedTags,
            overview: recommendedTagOverview,
            engineRequested: ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native,
            engineUsed: tagRecommendationEngineUsed,
            accuracy: AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced,
            outputLanguage: (AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto).resolved,
            note: tagRecommendationStatus,
            updatedAt: Date().timeIntervalSince1970
        )
        Task.detached(priority: .utility) {
            await ContentTagRecommender.shared.storeUpdatedResult(result, path: targetPath)
        }
    }

    nonisolated static func videoFilesInSameFolder(as videoPath: String) -> [URL] {
        guard videoPath.hasPrefix("/") else { return [] }
        let url = URL(fileURLWithPath: videoPath)
        guard let all = try? FolderMedia.files(around: url) else { return [] }
        return all.filter { !FolderMedia.audioExtensions.contains($0.pathExtension.lowercased()) }
    }

    nonisolated static func videoFiles(from urls: [URL]) -> [URL] {
        let expanded = FolderMedia.expandDroppedURLs(urls).media
        var seen = Set<String>()
        var out: [URL] = []
        for url in expanded {
            let std = url.standardizedFileURL
            let ext = std.pathExtension.lowercased()
            guard FolderMedia.extensions.contains(ext), !FolderMedia.audioExtensions.contains(ext), seen.insert(std.path).inserted else { continue }
            out.append(std)
        }
        return out.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    var hasFailedBatchItems: Bool {
        !folderBatchBusy && folderBatchItems.contains { $0.state.isFailed }
    }

    func toggleFolderBatchPause() {
        guard folderBatchBusy else { return }
        folderBatchPaused.toggle()
        if folderBatchPaused {
            folderBatchStatus = String(localized: "Batch analysis paused (will pause after current step)…")
            osd.show("Batch Analysis Paused", symbol: "pause.circle.fill")
        } else {
            folderBatchStatus = String(localized: "Resuming batch analysis…")
            osd.show("Batch Analysis Resumed", symbol: "play.circle.fill")
        }
    }

    func cancelFolderBatchAnalysis() {
        folderBatchTask?.cancel()
        folderBatchTask = nil
        folderBatchBusy = false
        folderBatchPaused = false
        folderBatchETA = ""
        folderBatchStatus = String(localized: "Batch analysis cancelled.")
        ManagedProcessRunner.terminateAll()
    }

    func retryFailedBatchItems() {
        let failedURLs = folderBatchItems.filter { $0.state.isFailed }.map(\.url)
        guard !failedURLs.isEmpty, !folderBatchBusy else { return }
        startFolderBatchAnalysis(
            files: failedURLs,
            scope: folderBatchLastScope,
            skipCached: false,
            writeChaptersToVideo: folderBatchLastWriteChapters,
            saveTagsToNFO: folderBatchLastSaveTags
        )
    }

    private nonisolated static func formatBatchETA(seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 1 else { return "" }
        let totalSec = Int(seconds.rounded())
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 { return String(format: "%dh %02dm", h, m) }
        if m > 0 { return String(format: "%dm %02ds", m, s) }
        return "\(s)s"
    }

    private nonisolated static func waitIfBatchPausedOrYielding(model: PlayerModel?, currentIndex: Int) async {
        var announcedWait = false
        while !Task.isCancelled {
            let (manualPaused, playingYield) = await MainActor.run {
                guard let model else { return (false, false) }
                let yield = model.folderBatchPauseWhilePlaying && model.loaded && !model.paused
                return (model.folderBatchPaused, yield)
            }
            if !manualPaused && !playingYield { break }
            if !announcedWait {
                announcedWait = true
                let waitMsg = manualPaused
                    ? String(localized: "Paused · Waiting to resume…")
                    : String(localized: "Paused while video is playing…")
                await MainActor.run {
                    guard let model else { return }
                    model.folderBatchStatus = waitMsg
                    if currentIndex < model.folderBatchItems.count {
                        model.folderBatchItems[currentIndex].state = .running(waitMsg)
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    func startFolderBatchAnalysis(files selectedFiles: [URL]? = nil,
                                  scope: BatchFolderAnalysisScope,
                                  skipCached: Bool,
                                  writeChaptersToVideo: Bool,
                                  saveTagsToNFO: Bool) {
        guard !folderBatchBusy else { return }
        let anchorPath = path
        guard (selectedFiles?.isEmpty == false) || anchorPath.hasPrefix("/") else { return }
        let activePath = path
        let activeDuration = duration
        let activeChapters = chapters.map { (title: $0.title, time: $0.time) }
        let engine = ChapterAnalysisEngineMode(rawValue: chapterAnalysisEngine) ?? .native
        let accuracy = AnalysisAccuracyMode(rawValue: analysisAccuracy) ?? .balanced
        let outputLang = AnalysisOutputLanguage(rawValue: analysisOutputLanguage) ?? .auto
        let resolvedLang = outputLang.resolved
        let vlmEndpoint = chapterVLMEndpoint
        let vlmModelName = chapterVLMModelName
        let vlmPath = chapterVLMModelPath
        let ffmpegURL = FFmpegPreviewDecoder.executable
        let priority = folderBatchPriority
        folderBatchLastScope = scope
        folderBatchLastWriteChapters = writeChaptersToVideo
        folderBatchLastSaveTags = saveTagsToNFO

        folderBatchTask?.cancel()
        folderBatchBusy = true
        folderBatchPaused = false
        folderBatchProgress = 0
        folderBatchCurrentFile = ""
        folderBatchETA = ""
        folderBatchCompletedCount = 0
        folderBatchTotalCount = 0
        folderBatchSkippedCount = 0
        folderBatchFailedCount = 0
        folderBatchSummary = ""
        folderBatchItems = []
        folderBatchStatus = String(localized: "Preparing batch queue…")
        osd.show("Starting Batch Analysis…", symbol: "square.stack.3d.up")

        folderBatchTask = Task.detached(priority: priority.taskPriority) { [weak self] in
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
                reason: "LumaPlayer Batch Media Analysis"
            )
            defer { ProcessInfo.processInfo.endActivity(activity) }

            let files: [URL]
            if let selectedFiles, !selectedFiles.isEmpty {
                files = Self.videoFiles(from: selectedFiles)
            } else {
                files = Self.videoFilesInSameFolder(as: anchorPath)
            }
            let total = files.count
            let initialItems = files.map { BatchAnalysisItem(url: $0, state: .pending) }
            await MainActor.run {
                guard let self else { return }
                self.folderBatchTotalCount = total
                self.folderBatchItems = initialItems
                if total == 0 {
                    self.folderBatchBusy = false
                    self.folderBatchStatus = String(localized: "No video files selected.")
                }
            }
            guard total > 0 else { return }

            var analyzedCount = 0
            var skippedCount = 0
            var failedCount = 0
            var processedWorkDuration: Double = 0
            var processedWorkCount = 0

            for (index, fileURL) in files.enumerated() {
                if Task.isCancelled { break }
                let filePath = fileURL.standardizedFileURL.path
                let fileName = fileURL.lastPathComponent
                let fileStem = fileURL.deletingPathExtension().lastPathComponent
                await Self.waitIfBatchPausedOrYielding(model: self, currentIndex: index)
                if Task.isCancelled { break }

                let itemStart = ProcessInfo.processInfo.systemUptime
                let baseProgress = Double(index) / Double(total)

                await MainActor.run {
                    guard let self else { return }
                    if self.path.hasPrefix("/"), URL(fileURLWithPath: self.path).standardizedFileURL.path == filePath {
                        if scope.includesChapters && self.chapterAnalysisBusy { self.cancelChapterAnalysis() }
                        if scope.includesTags && self.tagRecommendationBusy { self.cancelTagRecommendation() }
                    }
                    self.folderBatchCurrentFile = fileName
                    self.folderBatchCompletedCount = index
                    self.folderBatchProgress = baseProgress
                    self.folderBatchStatus = String(localized: "Analyzing \(index + 1)/\(total): \(fileName)")
                    if index < self.folderBatchItems.count {
                        self.folderBatchItems[index].state = .running(String(localized: "Probing media…"))
                    }
                }

                let probed: (duration: Double, chapters: [(title: String, time: Double)])
                if activePath.hasPrefix("/"), filePath == URL(fileURLWithPath: activePath).standardizedFileURL.path, activeDuration >= 10 {
                    probed = (activeDuration, ChapterAnalysisEngine.normalizeChapters(activeChapters, duration: activeDuration, minGap: 1.0))
                } else {
                    probed = await ChapterFileWriter.probeMediaInfo(for: filePath, ffmpegURL: ffmpegURL)
                }

                let dur = probed.duration
                let embeddedChapters = probed.chapters
                let minDur = scope.includesChapters ? 30.0 : 10.0
                guard dur.isFinite, dur >= minDur else {
                    skippedCount += 1
                    await MainActor.run {
                        guard let self else { return }
                        self.folderBatchSkippedCount = skippedCount
                        self.folderBatchCompletedCount = index + 1
                        if index < self.folderBatchItems.count { self.folderBatchItems[index].state = .skipped }
                    }
                    continue
                }

                let needChapters = scope.includesChapters
                let needTags = scope.includesTags
                let existingChapterCache = needChapters
                    ? await ChapterAnalysisEngine.shared.cachedResult(path: filePath, chapterCount: embeddedChapters.count)
                    : nil
                let existingTagCache = needTags
                    ? await ContentTagRecommender.shared.cachedResult(path: filePath)
                    : nil

                let chaptersCacheValid = existingChapterCache.map {
                    $0.engineRequested == engine && $0.accuracy == accuracy && $0.outputLanguage == resolvedLang && !$0.chapters.isEmpty
                } ?? false
                let tagsCacheValid = existingTagCache.map {
                    $0.engineRequested == engine && $0.accuracy == accuracy && $0.outputLanguage == resolvedLang && !$0.tags.isEmpty
                } ?? false

                if skipCached && (!needChapters || (chaptersCacheValid && !writeChaptersToVideo)) && (!needTags || (tagsCacheValid && !saveTagsToNFO)) {
                    skippedCount += 1
                    await MainActor.run {
                        guard let self else { return }
                        self.folderBatchSkippedCount = skippedCount
                        self.folderBatchCompletedCount = index + 1
                        if index < self.folderBatchItems.count { self.folderBatchItems[index].state = .skipped }
                    }
                    continue
                }

                async let nfoTask = Self.loadAnalysisNFOContext(for: filePath)
                async let subTask = Self.loadAnalysisSubtitleContext(for: filePath, activeExternalSubPaths: [], hasEmbeddedTextSub: true)
                let (nfoContext, subtitleContext) = await (nfoTask, subTask)
                var itemHadWork = false
                var itemFailed = false
                var itemErrorDetail = ""

                var latestChapterResult: ChapterAnalysisResult? = existingChapterCache
                if needChapters && (!skipCached || !chaptersCacheValid) {
                    let result = await ChapterAnalysisEngine.shared.analyze(
                        path: filePath,
                        duration: dur,
                        existingChapters: embeddedChapters,
                        engine: engine,
                        accuracy: accuracy,
                        outputLanguage: outputLang,
                        nfoContext: nfoContext,
                        subtitleContext: subtitleContext,
                        vlmEndpoint: vlmEndpoint,
                        vlmModelName: vlmModelName,
                        vlmModelPath: vlmPath,
                        ffmpegURL: ffmpegURL,
                        forceRefresh: !skipCached,
                        onProgress: { [weak self] subProg, msg in
                            let combined = (Double(index) + subProg * (needTags ? 0.55 : 0.95)) / Double(total)
                            Task { @MainActor in
                                guard let self, self.folderBatchBusy else { return }
                                self.folderBatchProgress = combined
                                if !msg.isEmpty {
                                    self.folderBatchStatus = "\(index + 1)/\(total) · \(fileName) · \(msg)"
                                    if index < self.folderBatchItems.count {
                                        self.folderBatchItems[index].state = .running(msg)
                                    }
                                }
                            }
                        }
                    )
                    if !result.chapters.isEmpty {
                        latestChapterResult = result
                        itemHadWork = true
                    } else {
                        itemFailed = true
                        itemErrorDetail = result.note.isEmpty ? String(localized: "Chapter analysis returned no results") : result.note
                    }
                }

                var latestTagResult: TagRecommendationResult? = existingTagCache
                if needTags && (!skipCached || !tagsCacheValid) && !Task.isCancelled {
                    let tagResult = await ContentTagRecommender.shared.recommend(
                        path: filePath,
                        duration: dur,
                        titleHint: fileStem,
                        engine: engine,
                        accuracy: accuracy,
                        outputLanguage: outputLang,
                        nfoContext: nfoContext,
                        subtitleContext: subtitleContext,
                        vlmEndpoint: vlmEndpoint,
                        vlmModelName: vlmModelName,
                        forceRefresh: !skipCached,
                        onProgress: { [weak self] subProg, msg in
                            let offset = needChapters ? 0.55 : 0.0
                            let scale = needChapters ? 0.40 : 0.95
                            let combined = (Double(index) + offset + subProg * scale) / Double(total)
                            Task { @MainActor in
                                guard let self, self.folderBatchBusy else { return }
                                self.folderBatchProgress = combined
                                if !msg.isEmpty {
                                    self.folderBatchStatus = "\(index + 1)/\(total) · \(fileName) · \(msg)"
                                    if index < self.folderBatchItems.count {
                                        self.folderBatchItems[index].state = .running(msg)
                                    }
                                }
                            }
                        }
                    )
                    if !tagResult.tags.isEmpty {
                        latestTagResult = tagResult
                        itemHadWork = true
                    } else {
                        itemFailed = true
                        if itemErrorDetail.isEmpty {
                            itemErrorDetail = tagResult.note.isEmpty ? String(localized: "Tag recognition returned no results") : tagResult.note
                        }
                    }
                }

                if needTags && saveTagsToNFO, let tagResult = latestTagResult, !tagResult.tags.isEmpty, !Task.isCancelled {
                    let chosen = tagResult.tags.filter { $0.confidence >= 0.6 }.map(\.name)
                    let tagsToSave = chosen.isEmpty ? Array(tagResult.tags.prefix(5).map(\.name)) : chosen
                    if !tagsToSave.isEmpty {
                        let snapshot = await MediaNFOCache.shared.localSnapshot(for: filePath)
                        var metadata = snapshot.metadata ?? MediaNFOMetadata()
                        if metadata.title.isEmpty { metadata.title = fileStem }
                        if metadata.plot.isEmpty && !tagResult.overview.isEmpty { metadata.plot = tagResult.overview }
                        var merged = metadata.tags
                        for t in tagsToSave where !merged.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) {
                            merged.append(t)
                        }
                        metadata.tags = Array(merged.prefix(36))
                        do {
                            _ = try await MediaNFOCache.shared.saveLocalMetadata(
                                metadata,
                                forMediaPath: filePath,
                                preferredNFOURL: snapshot.nfoURL,
                                expectedModification: snapshot.modification,
                                expectedContents: snapshot.contents,
                                expectsMissing: snapshot.nfoURL == nil
                            )
                            itemHadWork = true
                        } catch {
                            itemFailed = true
                            if itemErrorDetail.isEmpty { itemErrorDetail = error.localizedDescription }
                        }
                    }
                }

                if needChapters && writeChaptersToVideo, let chResult = latestChapterResult, !chResult.chapters.isEmpty,
                   ChapterFileWriter.supports(path: filePath), !Task.isCancelled {
                    await MainActor.run {
                        if let self, index < self.folderBatchItems.count {
                            self.folderBatchItems[index].state = .running(String(localized: "Writing Chapters…"))
                        }
                    }
                    let preWriteTags = await ContentTagRecommender.shared.cachedResult(path: filePath) ?? latestTagResult
                    let cleanSource = ChapterAnalysisEngine.sanitizeAnalyzedChapters(chResult.chapters, duration: dur, minGap: 1.0)
                    var rawEntries: [ChapterFileWriter.ChapterEntry] = []
                    for ch in cleanSource {
                        let summary = ch.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                        let embeddedTitle = (!summary.isEmpty && !ch.title.contains(summary)) ? "\(ch.title) · \(summary)" : ch.title
                        let endTime = max(ch.time + 0.1, ch.endTime)
                        rawEntries.append(ChapterFileWriter.ChapterEntry(title: embeddedTitle, start: ch.time, end: endTime))
                    }
                    let entries = ChapterFileWriter.normalizeEntries(rawEntries, minGap: 1.0)
                    let updatedAnalyzed: [AnalyzedChapter] = entries.enumerated().map { cIdx, entry in
                        let srcSummary = cIdx < cleanSource.count ? cleanSource[cIdx].summary.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                        return AnalyzedChapter(id: cIdx, time: entry.start, endTime: entry.end, title: entry.title, summary: srcSummary, isGenerated: false)
                    }
                    do {
                        try await ChapterFileWriter.write(chapters: entries, toVideoPath: filePath, ffmpegURL: ffmpegURL)
                        let updatedResult = ChapterAnalysisResult(
                            chapters: updatedAnalyzed,
                            engineRequested: chResult.engineRequested,
                            engineUsed: chResult.engineUsed,
                            accuracy: chResult.accuracy,
                            outputLanguage: chResult.outputLanguage,
                            usedNFOContext: chResult.usedNFOContext,
                            usedSubtitleContext: chResult.usedSubtitleContext,
                            note: String(localized: "Wrote \(entries.count) chapters into video file (lossless)"),
                            updatedAt: Date().timeIntervalSince1970
                        )
                        await ChapterAnalysisEngine.shared.storeUpdatedResult(updatedResult, path: filePath, chapterCount: entries.count)
                        if let preWriteTags {
                            await ContentTagRecommender.shared.storeUpdatedResult(preWriteTags, path: filePath)
                        }
                        latestChapterResult = updatedResult
                        itemHadWork = true
                    } catch {
                        itemFailed = true
                        if itemErrorDetail.isEmpty { itemErrorDetail = error.localizedDescription }
                    }
                }

                let finalItemState: BatchAnalysisItemState
                if itemFailed && !itemHadWork {
                    failedCount += 1
                    finalItemState = .failed(itemErrorDetail)
                } else if itemHadWork {
                    analyzedCount += 1
                    finalItemState = .completed
                    let elapsed = ProcessInfo.processInfo.systemUptime - itemStart
                    processedWorkDuration += max(0.5, elapsed)
                    processedWorkCount += 1
                } else {
                    skippedCount += 1
                    finalItemState = .skipped
                }

                let remaining = max(0, total - (index + 1))
                let etaText: String
                if remaining > 0 && processedWorkCount > 0 {
                    let avg = processedWorkDuration / Double(processedWorkCount)
                    etaText = Self.formatBatchETA(seconds: avg * Double(remaining))
                } else {
                    etaText = ""
                }

                let finalChResult = latestChapterResult
                let finalTagResult = latestTagResult
                await MainActor.run {
                    guard let self else { return }
                    self.folderBatchCompletedCount = index + 1
                    self.folderBatchSkippedCount = skippedCount
                    self.folderBatchFailedCount = failedCount
                    self.folderBatchETA = etaText
                    if index < self.folderBatchItems.count {
                        self.folderBatchItems[index].state = finalItemState
                    }
                    if self.path.hasPrefix("/"), URL(fileURLWithPath: self.path).standardizedFileURL.path == filePath {
                        if let finalChResult, !finalChResult.chapters.isEmpty {
                            if writeChaptersToVideo && ChapterFileWriter.supports(path: filePath) {
                                self.chapters = finalChResult.chapters.map { MediaChapter(id: $0.id, title: $0.title, time: $0.time) }
                                self.generatedChapters = []
                                if let stamp = PlaybackFileStamp.read(filePath) { self.localMemoryContext = (filePath, stamp) }
                            }
                            self.applyChapterAnalysisResult(finalChResult, showOSD: false)
                        }
                        if let finalTagResult, !finalTagResult.tags.isEmpty {
                            self.applyTagRecommendationResult(finalTagResult, showOSD: false)
                        }
                    }
                }

                if priority == .background && !Task.isCancelled && index + 1 < total {
                    try? await Task.sleep(for: .milliseconds(350))
                }
            }

            let wasCancelled = Task.isCancelled
            await MainActor.run {
                guard let self else { return }
                self.folderBatchBusy = false
                self.folderBatchPaused = false
                self.folderBatchETA = ""
                if !wasCancelled {
                    self.folderBatchProgress = 1.0
                    let summary = String(localized: "Batch complete: \(analyzedCount) analyzed · \(skippedCount) skipped · \(failedCount) failed")
                    self.folderBatchSummary = summary
                    self.folderBatchStatus = summary
                    self.osd.show("Batch Analysis Complete (\(analyzedCount)/\(total))", symbol: "checkmark.circle.fill")
                }
            }
        }
    }

}
