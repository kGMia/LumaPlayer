// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation
import QuickLook

/// The anchor crosses native List row boundaries; reflection is drawn once behind
/// the whole list, where individual row hosting views cannot crop its falloff.
private struct QueueArtworkReflection {
    let itemID: Int64
    let bounds: Anchor<CGRect>
    let image: NSImage
}

private struct QueueArtworkReflectionKey: PreferenceKey {
    static let defaultValue: QueueArtworkReflection? = nil
    static func reduce(value: inout QueueArtworkReflection?, nextValue: () -> QueueArtworkReflection?) {
        value = nextValue() ?? value
    }
}

/// Samples only the outer border band of the center-cropped (76:44) thumbnail image,
/// converting edge sectors into natural-saturation colors whose opacity scales with grayscale luminance.
@MainActor private struct ArtworkEdgePalette {
    let topLeft: Color
    let top: Color
    let topRight: Color
    let left: Color
    let ambient: Color
    let right: Color
    let bottomLeft: Color
    let bottom: Color
    let bottomRight: Color

    private static var cache: [ObjectIdentifier: (NSImage, ArtworkEdgePalette)] = [:]
    private static var cacheOrder: [ObjectIdentifier] = []

    static func resolve(for image: NSImage) -> ArtworkEdgePalette {
        let key = ObjectIdentifier(image)
        if let cached = cache[key] { return cached.1 }
        let computed = extract(from: image)
        cache[key] = (image, computed)
        cacheOrder.append(key)
        if cacheOrder.count > 128 {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        return computed
    }

    private static func extract(from image: NSImage) -> ArtworkEdgePalette {
        let w = 24, h = 14
        let borderX = 4, borderY = 3 // Outer ~18-20% perimeter ring of the cropped thumbnail
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let rawCG = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return .clear
        }
        // Crop source CGImage to the exact 76:44 (.scaledToFill) aspect ratio displayed by QueueArtwork
        // so edge sampling strictly reads the visible cropped edges rather than clipped letterbox/pillarbox regions.
        let srcW = Double(rawCG.width), srcH = Double(rawCG.height)
        let targetAspect = 76.0 / 44.0
        let srcAspect = srcW / max(1.0, srcH)
        let cropRect: CGRect
        if srcAspect > targetAspect {
            let cropW = srcH * targetAspect
            cropRect = CGRect(x: (srcW - cropW) * 0.5, y: 0, width: cropW, height: srcH)
        } else {
            let cropH = srcW / targetAspect
            cropRect = CGRect(x: 0, y: (srcH - cropH) * 0.5, width: srcW, height: cropH)
        }
        let cgImage = rawCG.cropping(to: cropRect.integral) ?? rawCG

        guard let ctx = CGContext(
                  data: &pixels,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: w * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return .clear
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        struct Accumulator {
            var r = 0.0, g = 0.0, b = 0.0, lumaSum = 0.0, weight = 0.0, count = 0.0
            mutating func add(r pr: Double, g pg: Double, b pb: Double) {
                let luma = 0.2126 * pr + 0.7152 * pg + 0.0722 * pb
                let maxC = max(pr, pg, pb), minC = min(pr, pg, pb)
                let w = 1.0 + (maxC - minC) * 0.65
                r += pr * w; g += pg * w; b += pb * w
                weight += w
                lumaSum += luma
                count += 1.0
            }
            func pigment() -> Color {
                guard weight > 0, count > 0 else { return .clear }
                let nr = min(1, max(0, r / weight))
                let ng = min(1, max(0, g / weight))
                let nb = min(1, max(0, b / weight))
                let avgLuma = min(1, max(0, lumaSum / count))
                // Grayscale-driven transparency: black/near-black edges (avgLuma -> 0) become
                // highly transparent (opacity -> 0), while mid/bright edges diffuse with higher opacity.
                guard avgLuma > 0.025 else { return .clear }
                let nsColor = NSColor(srgbRed: nr, green: ng, blue: nb, alpha: 1.0)
                var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0
                nsColor.getHue(&hue, saturation: &sat, brightness: &bri, alpha: nil)
                // Keep saturation natural (slight 6% lift, capped at 0.84) and tame peak brightness.
                let tunedSat = sat < 0.05 ? sat : min(0.84, sat * 1.06)
                let tunedBri = min(0.68, max(0.08, bri * 0.82))
                let lumaOpacity = pow(min(1.0, max(0.0, (avgLuma - 0.025) / 0.78)), 0.88)
                let alpha = min(0.86, lumaOpacity * (0.72 + Double(tunedSat) * 0.16))
                return Color(hue: Double(hue), saturation: Double(tunedSat), brightness: Double(tunedBri), opacity: alpha)
            }
        }

        var tl = Accumulator(), tc = Accumulator(), tr = Accumulator()
        var ml = Accumulator(), mr = Accumulator()
        var bl = Accumulator(), bc = Accumulator(), br = Accumulator()
        var all = Accumulator()

        for y in 0..<h {
            for x in 0..<w {
                let isTop = y < borderY
                let isBottom = y >= h - borderY
                let isLeft = x < borderX
                let isRight = x >= w - borderX
                guard isTop || isBottom || isLeft || isRight else { continue }
                let idx = (y * w + x) * 4
                let r = Double(pixels[idx]) / 255.0
                let g = Double(pixels[idx + 1]) / 255.0
                let b = Double(pixels[idx + 2]) / 255.0
                all.add(r: r, g: g, b: b)
                if isTop && isLeft { tl.add(r: r, g: g, b: b) }
                if isTop && !isLeft && !isRight { tc.add(r: r, g: g, b: b) }
                if isTop && isRight { tr.add(r: r, g: g, b: b) }
                if !isTop && !isBottom && isLeft { ml.add(r: r, g: g, b: b) }
                if !isTop && !isBottom && isRight { mr.add(r: r, g: g, b: b) }
                if isBottom && isLeft { bl.add(r: r, g: g, b: b) }
                if isBottom && !isLeft && !isRight { bc.add(r: r, g: g, b: b) }
                if isBottom && isRight { br.add(r: r, g: g, b: b) }
            }
        }

        return ArtworkEdgePalette(
            topLeft: tl.pigment(),
            top: tc.pigment(),
            topRight: tr.pigment(),
            left: ml.pigment(),
            ambient: all.pigment(),
            right: mr.pigment(),
            bottomLeft: bl.pigment(),
            bottom: bc.pigment(),
            bottomRight: br.pigment()
        )
    }

    private static var clear: ArtworkEdgePalette {
        ArtworkEdgePalette(topLeft: .clear, top: .clear, topRight: .clear,
                           left: .clear, ambient: .clear, right: .clear,
                           bottomLeft: .clear, bottom: .clear, bottomRight: .clear)
    }
}

private struct QueueArtworkReflectionView: View {
    let image: NSImage
    let size: CGSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if !reduceTransparency && contrast != .increased {
            let palette = ArtworkEdgePalette.resolve(for: image)
            let meshPoints: [SIMD2<Float>] = [
                SIMD2(0.0, 0.0), SIMD2(0.5, 0.0), SIMD2(1.0, 0.0),
                SIMD2(0.0, 0.5), SIMD2(0.5, 0.5), SIMD2(1.0, 0.5),
                SIMD2(0.0, 1.0), SIMD2(0.5, 1.0), SIMD2(1.0, 1.0)
            ]
            let meshColors: [Color] = [
                palette.topLeft, palette.top, palette.topRight,
                palette.left, palette.ambient, palette.right,
                palette.bottomLeft, palette.bottom, palette.bottomRight
            ]
            ZStack {
                // Wide outward color fusion field sampled from the cropped perimeter ring
                MeshGradient(width: 3, height: 3, points: meshPoints, colors: meshColors)
                    .frame(width: size.width * 2.10, height: size.height * 2.00)
                    .mask(
                        RadialGradient(
                            colors: [.white, .white.opacity(0.84), .white.opacity(0.36), .clear],
                            center: .center,
                            startRadius: 4,
                            endRadius: max(size.width * 1.06, size.height * 1.04)
                        )
                    )
                    .clipShape(Ellipse())
                    .blur(radius: 19)

                // Near-edge directional color bleed hugging the cropped thumbnail perimeter
                MeshGradient(width: 3, height: 3, points: meshPoints, colors: meshColors)
                    .frame(width: size.width * 1.38, height: size.height * 1.38)
                    .clipShape(Ellipse())
                    .blur(radius: 9)
            }
        }
    }
}

private struct QueueArtwork: View {
    let itemID: Int64
    let image: NSImage?
    let current: Bool
    let visible: Bool
    var artworkSize: CGSize = CGSize(width: 76, height: 44)
    var originalAspect = false
    @Environment(\.queueArtworkPressed) private var pressed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(.quaternary)
                .overlay { Image(systemName: "play.rectangle").foregroundStyle(.secondary) }
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: originalAspect ? .fit : .fill)
                    .frame(width: artworkSize.width, height: artworkSize.height).clipped()
                    .id(ObjectIdentifier(image)).transition(.opacity)
            }
        }
        .frame(width: artworkSize.width, height: artworkSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: 0.5)
        }
        .anchorPreference(key: QueueArtworkReflectionKey.self, value: .bounds) { bounds in
            guard current && visible, let image else { return nil }
            return QueueArtworkReflection(itemID: itemID, bounds: bounds, image: image)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: current && visible && image != nil)
        .scaleEffect(pressed && image != nil && !reduceMotion ? 0.91 : 1)
        .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.35), value: pressed)
        .accessibilityHidden(true)
    }
}

/// All list artwork uses the same local-cover / online-poster / frame precedence as summaries.
struct ResolvedQueueArtwork: View {
    let path: String
    let itemID: Int64
    let image: NSImage?
    let current: Bool
    let visible: Bool
    var artworkSize: CGSize = CGSize(width: 88, height: 50)
    var originalAspect = false
    var preferVideoFrame = false
    @ObservedObject private var library = OnlineMovieLibrary.shared
    @StateObject private var online = OnlineSummaryArtwork()
    var body: some View {
        let useOnlinePoster = !(preferVideoFrame && !originalAspect)
        let url = useOnlinePoster ? library.movie(for: path)?.posterURL : nil
        let poster = useOnlinePoster ? online.image(for: path, url: url) : nil
        let waiting = useOnlinePoster ? online.awaitingImage(path: path, url: url) : false
        let resolved = poster ?? (waiting ? nil : image)
        let ratio = resolved.map { max(0.05, $0.size.width / max(1, $0.size.height)) } ?? 1
        let size = originalAspect && poster != nil ? CGSize(width: min(120, 180 * ratio), height: min(180, 120 / ratio)) : artworkSize
        QueueArtwork(itemID: itemID, image: resolved, current: current, visible: visible,
                     artworkSize: size, originalAspect: originalAspect || poster != nil)
            .task(id: "\(path)|\(visible)|\(useOnlinePoster)|\(library.searchRevision)") {
                guard visible, useOnlinePoster, path.hasPrefix("/") else { return }
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                await library.validate(path, prefetchPoster: false)
                guard !Task.isCancelled else { return }
                await online.load(path: path, url: library.movie(for: path)?.posterURL)
            }
            .onReceive(NotificationCenter.default.publisher(for: .mediaCoverDidChange)) { note in
                guard useOnlinePoster, let changed = note.object as? String, changed == path, visible else { return }
                Task { await online.load(path: path, url: library.movie(for: path)?.posterURL) }
            }
    }
}

struct OnlineSearchHint: View {
    let path: String
    let query: String
    @ObservedObject private var library = OnlineMovieLibrary.shared
    var body: some View {
        Group {
            if let hint = library.movie(for: path)?.searchHint(query) {
                Text(hint).font(.caption2).foregroundStyle(.secondary).lineLimit(1).help(hint)
            }
        }.task(id: "\(path)|\(query.isEmpty)|\(library.searchRevision)") {
            guard !query.isEmpty else { return }
            await library.validate(path, prefetchPoster: false)
        }
    }
}

private struct QueueRowPresentation: Equatable {
    let detailed: Bool
    let paused: Bool
    let duration: Double
    let canPlayNext: Bool
    let remote: Bool
    let remoteDeferred: Bool
    let remoteRevision: UInt64
}

private struct QueueRow: View, @MainActor Equatable {
    @Environment(\.displayScale) private var displayScale
    let model: PlayerModel
    let presentation: QueueRowPresentation
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.item == rhs.item &&
        lhs.metadataActive == rhs.metadataActive && lhs.presentation == rhs.presentation && lhs.searchQuery == rhs.searchQuery
    }
    let item: QueueItem
    let metadataActive: Bool
    var searchQuery = ""
    var onRequestDelete: (QueueItem) -> Void
    @State private var metadata = QueueMetadata()
    @State private var coverImage: NSImage? = nil
    @State private var metadataPath = ""
    @State private var rowVisible = false
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 10) {
            Button { model.playQueueItem(item.id) } label: {
                HStack(spacing: 10) {
                    if presentation.detailed {
                        ResolvedQueueArtwork(path: item.filename, itemID: item.id, image: coverImage, current: item.current,
                                     visible: metadataActive && rowVisible)
                            .padding(.vertical, 2)
                            .transition(.opacity)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).lineLimit(2)
                            .fontWeight(item.current ? .semibold : .regular)
                            .shadow(color: .primary.opacity(hovered ? 0.35 : 0), radius: 2)
                        HStack(spacing: 4) {
                            Text(durationText).monospacedDigit()
                            if presentation.detailed {
                                Text("·")
                                Text(metadata.size.map(SharedByteCountFormatter.format) ?? "N/A")
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                        if !searchQuery.isEmpty { OnlineSearchHint(path: item.filename, query: searchQuery) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }.buttonStyle(QueuePressStyle()).help(item.title)
                .onHover { hovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovered)
            ZStack {
                if item.current {
                    PlayerSymbol(name: presentation.paused ? "pause.fill" : "play.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                } else {
                    Button { model.removeQueueItem(item.id) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(item.title) from queue")
                }
            }
            .frame(width: 22, height: 22)
        }
        .padding(.vertical, 9)
        .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: item.current)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: presentation.detailed)
        .accessibilityValue(item.current ? (presentation.paused ? String(localized: "Current item, paused") : String(localized: "Now playing")) : "")
        .contextMenu {
            Button {
                model.playQueueItem(item.id)
            } label: {
                Label("Play", systemImage: "play.fill")
            }
            Button {
                model.playNextQueueItem(item.id)
            } label: {
                Label("Play Next", systemImage: "text.insert")
            }
            .disabled(!presentation.canPlayNext)
            Divider()
            Button {
                model.revealInFileBrowser(path: item.filename)
            } label: {
                Label("Show in File Browser", systemImage: "sidebar.leading")
            }.disabled(!model.canRevealInFileBrowser(path: item.filename))
            Button {
                model.showInFinder(path: item.filename)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }.disabled(!item.filename.hasPrefix("/"))
            if item.filename.hasPrefix("/") {
                ShareLink(item: URL(fileURLWithPath: item.filename),
                          preview: SharePreview(item.title)) {
                    Label("Share File…", systemImage: "square.and.arrow.up")
                }
            }
            Divider()
            Button {
                model.removeQueueItem(item.id)
            } label: {
                Label("Remove from Queue", systemImage: "minus.circle")
            }
            Button(role: .destructive) {
                onRequestDelete(item)
            } label: {
                Label("Delete File…", systemImage: "trash")
            }.disabled(!item.filename.hasPrefix("/"))
        }
        .onScrollVisibilityChange(threshold: 0.01) { rowVisible = $0 }
        .onDisappear { rowVisible = false }
        .task(id: metadataTaskKey) {
            await loadQueueItemMetadata()
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaCoverDidChange)) { note in
            handleCoverDidChange(note)
        }
    }

    private var metadataTaskKey: String {
        let remotePart = presentation.remote ? "\(presentation.remoteDeferred)|\(presentation.remoteRevision)" : ""
        return "\(item.filename)|\(presentation.detailed)|\(metadataActive && rowVisible)|\(remotePart)"
    }

    private func handleCoverDidChange(_ note: Notification) {
        guard let changedPath = note.object as? String else { return }
        let isMatch = changedPath == item.filename ||
            URL(fileURLWithPath: changedPath).standardizedFileURL.path == URL(fileURLWithPath: item.filename).standardizedFileURL.path
        guard isMatch, presentation.detailed,
              let cached = ThumbnailImageCache.shared.lookup(item.filename),
              let img = cached.image else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            coverImage = img
        }
    }

    private func loadQueueItemMetadata() async {
        let detailed = presentation.detailed
        if metadataPath != item.filename {
            metadataPath = item.filename
            if let cached = ThumbnailImageCache.shared.lookup(item.filename) {
                metadata = QueueMetadata(duration: cached.duration, size: cached.size ?? model.remoteEntries[item.filename]?.item.size)
                coverImage = detailed ? cached.image : nil
            } else {
                metadata = QueueMetadata(size: model.remoteEntries[item.filename]?.item.size)
                coverImage = nil
            }
        } else if !detailed && coverImage != nil {
            coverImage = nil
        } else if detailed && coverImage == nil, let cached = ThumbnailImageCache.shared.lookup(item.filename), let img = cached.image {
            coverImage = img
        }
        if metadata.duration != nil && (!detailed || coverImage != nil) { return }
        guard metadataActive && rowVisible else { return }
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        for attempt in 0..<3 {
            if attempt > 0 {
                do { try await Task.sleep(for: .seconds(31)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let result: QueueMetadata
            if let remote = model.remoteEntries[item.filename] {
                result = await model.remoteMetadata.read(remote, cover: detailed, allowLoad: !model.remoteMetadataDeferred,
                                                         priorityRevision: model.metadataPriorityRevision)
            } else { result = await QueueMetadataCache.shared.read(item.filename, cover: detailed) }
            guard !Task.isCancelled else { return }
            let nextCover = result.cover ?? metadata.cover
            var decodedImage: NSImage? = coverImage
            if detailed, decodedImage == nil, let data = nextCover {
                decodedImage = await ThumbnailDecoder.shared.decode(data, maxPixels: 512, pixelSize: CGSize(width: 76 * displayScale, height: 44 * displayScale))
            }
            guard !Task.isCancelled else { return }
            metadata = QueueMetadata(duration: result.duration ?? metadata.duration,
                size: result.size ?? metadata.size, cover: nextCover)
            ThumbnailImageCache.shared.store(key: item.filename, image: decodedImage, duration: metadata.duration, size: metadata.size)
            if detailed {
                if coverImage !== decodedImage {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { coverImage = decodedImage }
                }
            } else if coverImage != nil {
                coverImage = nil
            }
            if metadata.duration != nil && (!detailed || coverImage != nil) { return }
            if model.remoteEntries[item.filename] != nil && model.remoteMetadataDeferred { return }
        }
    }
    private var durationText: String {
        guard let value = item.current && presentation.duration > 0 ? presentation.duration : metadata.duration,
              value.isFinite, value >= 0 else { return "N/A" }
        let seconds = Int(min(value, Double(Int32.max)))
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

struct QueueView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var onlineLibrary = OnlineMovieLibrary.shared
    @State private var onlineSearchLoading = false
    @State private var onlineSearchIndex: [String: String] = [:]
    @State private var onlineSearchRevision: UInt64 = 0
    @ObservedObject var model: PlayerModel
    var metadataActive = true
    @State private var pendingDeleteItem: QueueItem? = nil
    @State private var query = ""
    @State private var showSearch = false
    @State private var selection: Set<Int64> = []
    @State private var scrollToCurrentToken = 0
    @FocusState private var searchFocused: Bool

    private var visibleQueue: [QueueItem] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return model.queue }
        return model.queue.filter { item in
            words.allSatisfy { item.title.localizedStandardContains($0) || item.filename.localizedStandardContains($0) || (onlineLibrary.enabled && onlineSearchRevision == onlineLibrary.searchRevision && onlineSearchIndex[item.filename]?.localizedStandardContains($0) == true) }
        }
    }

    private var preferredPopoverHeight: CGFloat {
        let windowHeight = model.window?.contentLayoutRect.height
            ?? model.window?.frame.height
            ?? (NSScreen.main?.visibleFrame.height ?? 820)
        let maxAvailableHeight = max(360, min(680, windowHeight - 110))

        var chromeHeight: CGFloat = 68
        if showSearch || !query.isEmpty { chromeHeight += 40 }
        if selection.count > 1 { chromeHeight += 36 }
        if !model.folderQueueStatus.isEmpty { chromeHeight += 28 }

        let filteredCount = visibleQueue.count
        if model.queue.isEmpty || filteredCount == 0 {
            return min(maxAvailableHeight, max(240, chromeHeight + 166))
        }
        // Match actual row height (50pt artwork + vertical padding + List row insets) so short queues
        // fit cleanly without unnecessary scrolling, while never forcing unused empty height.
        let rowHeight: CGFloat = model.queueDetailed ? 84 : 60
        let contentHeight = chromeHeight + CGFloat(filteredCount) * rowHeight + 28
        return min(maxAvailableHeight, max(240, contentHeight))
    }

    var body: some View {
        // Resolve the insertion neighbour once, rather than scanning the queue
        // twice per row whenever a player property changes.
        let currentIndex = model.queue.firstIndex(where: \.current)
        let nextIndex = currentIndex.map { $0 + 1 } ?? 0
        let nextID = model.queue.indices.contains(nextIndex) ? model.queue[nextIndex].id : nil
        let filtered = visibleQueue
        let hasInactive = model.queue.contains(where: { !$0.current })
        VStack(spacing: 0) {
            HStack {
                Text("Play Queue").font(.headline)
                Text("\(model.queue.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.queue.count)
                    .accessibilityLabel("\(model.queue.count) queued items")
                Spacer()
                if model.queue.count > 1 && currentIndex != nil {
                    Button {
                        if !query.isEmpty { query = "" }
                        scrollToCurrentToken &+= 1
                    } label: {
                        Image(systemName: "scope")
                    }
                    .buttonStyle(.borderless)
                    .help("Jump to Current Item")
                }
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        showSearch.toggle()
                        if showSearch { searchFocused = true }
                        else { query = "" }
                    }
                } label: {
                    Image(systemName: showSearch || !query.isEmpty ? "magnifyingglass.circle.fill" : "magnifyingglass")
                }
                .buttonStyle(.borderless)
                .disabled(model.queue.isEmpty && query.isEmpty)
                .help("Search Play Queue")
                Menu {
                    Picker("Sort", selection: $model.queueSort) {
                        Label("Custom / Added Order", systemImage: "line.3.horizontal").tag("custom")
                        Label("Filename", systemImage: "textformat.abc").tag("name")
                        Label("Date Created · Oldest First", systemImage: "calendar").tag("created")
                    }
                    Picker("Display", selection: $model.queueDetailed) {
                        Label("Title & Duration", systemImage: "list.bullet").tag(false)
                        Label("Cover, Title, Duration & Size", systemImage: "photo.on.rectangle").tag(true)
                    }
                    Divider()
                    Toggle(isOn: $model.autoQueueFolder) {
                        Label("Add Media from the Same Folder", systemImage: "folder.badge.plus")
                    }
                    Button {
                        model.scanCurrentMediaFolder()
                    } label: {
                        Label("Scan Current Folder", systemImage: "arrow.clockwise")
                    }
                    .disabled(!model.autoQueueFolder || (!model.path.hasPrefix("/") && model.remoteEntries[model.path] == nil))
                    Divider()
                    Button {
                        model.clearInactiveQueueItems()
                        selection.removeAll()
                    } label: {
                        Label("Remove Other Items", systemImage: "minus.circle")
                    }
                    .disabled(!hasInactive)
                    Button(role: .destructive) {
                        model.clearPlayQueue()
                        selection.removeAll()
                    } label: {
                        Label("Clear Play Queue", systemImage: "trash")
                    }
                    .disabled(model.queue.isEmpty)
                } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 28, height: 24)
                .help("Queue sorting and appearance")
                Button { model.queuePopover = false; openWindow(id: "player"); model.openPanel(append: true) } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("Add Files…")
            }.padding()
            if showSearch || !query.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                    TextField("Search Play Queue", text: $query)
                        .compatibleTextInputBorder(capsule: true)
                        .controlSize(.small)
                        .focused($searchFocused)
                        .onKeyPress(.escape) {
                            if !query.isEmpty { query = ""; return .handled }
                            showSearch = false; return .handled
                        }
                    if !query.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") {
                            query = ""; searchFocused = true
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            if selection.count > 1 {
                HStack(spacing: 8) {
                    Text("\(selection.count) selected")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Play Next", systemImage: "text.insert") {
                        model.playNextQueueItems(Array(selection))
                        selection.removeAll()
                    }
                    .controlSize(.small)
                    Button("Remove", systemImage: "minus.circle") {
                        model.removeQueueItems(selection)
                        selection.removeAll()
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            if !model.folderQueueStatus.isEmpty { Text(model.folderQueueStatus).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.bottom, 6) }
            if model.queue.isEmpty {
                ContentUnavailableView("No Media Queued", systemImage: "list.bullet", description: Text("Open video or audio files to build your queue."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filtered.isEmpty && onlineSearchLoading {
                ProgressView("Searching local information…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filtered.isEmpty {
                ContentUnavailableView("No matching files", systemImage: "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                List(selection: $selection) {
                    ForEach(filtered) { item in
                        QueueRow(model: model, presentation: QueueRowPresentation(
                            detailed: model.queueDetailed, paused: item.current && model.paused,
                            duration: item.current ? model.duration : 0,
                            canPlayNext: !item.current && item.id != nextID,
                            remote: model.remoteEntries[item.filename] != nil,
                            remoteDeferred: model.remoteEntries[item.filename] != nil && model.remoteMetadataDeferred,
                            remoteRevision: model.remoteEntries[item.filename] != nil ? model.metadataPriorityRevision : 0),
                            item: item, metadataActive: metadataActive, searchQuery: query) { target in
                            pendingDeleteItem = target
                        }
                        .equatable()
                        .id(item.id)
                        .tag(item.id)
                        .listRowBackground(Color.clear)
                        .moveDisabled(model.queueSort != "custom" || !query.isEmpty)
                    }.onMove { model.moveQueueItems(from: $0, to: $1) }
                }
                .listStyle(.sidebar).scrollContentBackground(.hidden)
                .modifier(ArtworkReflectionLayer())
                .task(id: metadataActive) {
                    guard metadataActive, query.isEmpty, let id = model.queue.first(where: \.current)?.id else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(id, anchor: .center)
                }
                .onChange(of: scrollToCurrentToken) { _, _ in
                    guard let id = model.queue.first(where: \.current)?.id else { return }
                    Task { @MainActor in
                        await Task.yield()
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }
                .onChange(of: model.queue.map(\.id)) { _, liveIDs in
                    selection.formIntersection(Set(liveIDs))
                }
                }
            }
        }
                .task(id: "online-search|\(metadataActive)|\(query.isEmpty)|\(onlineLibrary.searchRevision)|\(model.queue.map(\.filename).joined(separator: "|"))") {
                    guard metadataActive, !query.isEmpty, onlineLibrary.enabled else { onlineSearchIndex = [:]; onlineSearchLoading = false; return }
                    onlineSearchLoading = true
                    defer { if !Task.isCancelled { onlineSearchLoading = false } }
                    do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                    let index = await onlineLibrary.searchIndex(paths: model.queue.map(\.filename))
                    guard !Task.isCancelled else { return }
                    onlineSearchIndex = index
                    onlineSearchRevision = onlineLibrary.searchRevision
                }
        .frame(width: 360, height: preferredPopoverHeight, alignment: .top)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: preferredPopoverHeight)
        .confirmationDialog(
            "Delete \"\(pendingDeleteItem?.title ?? "File")\"?",
            isPresented: Binding(get: { pendingDeleteItem != nil }, set: { if !$0 { pendingDeleteItem = nil } }),
            titleVisibility: .visible,
            presenting: pendingDeleteItem
        ) { item in
            Button("Move to Trash", role: .destructive) {
                pendingDeleteItem = nil
                model.deleteQueueFile(item)
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteItem = nil
            }
        } message: { item in
            Text("The file \"\(URL(fileURLWithPath: item.filename).lastPathComponent)\" will be removed from the play queue and moved to the Trash.")
        }
    }
}


private struct QueueArtworkPressedKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var queueArtworkPressed: Bool {
        get { self[QueueArtworkPressedKey.self] }
        set { self[QueueArtworkPressedKey.self] = newValue }
    }
}
struct QueuePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.environment(\.queueArtworkPressed, configuration.isPressed)
    }
}

// MARK: - NFO Metadata Parser & Cache (Kodi / Jellyfin / Emby / Plex Compatible)


struct ArtworkReflectionLayer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.backgroundPreferenceValue(QueueArtworkReflectionKey.self) { reflection in
            GeometryReader { geometry in
                if let reflection {
                    let bounds = geometry[reflection.bounds]
                    QueueArtworkReflectionView(image: reflection.image, size: bounds.size)
                        .frame(width: bounds.width, height: bounds.height)
                        .position(x: bounds.midX, y: bounds.midY)
                        .transaction { tx in
                            // Keep glow 1:1 locked to artwork scroll coordinates without clipping blur falloff.
                            tx.animation = nil
                        }
                        .id(reflection.itemID)
                        .transition(.opacity)
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: reflection?.itemID)
        }
    }
}
