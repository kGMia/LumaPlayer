// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation
import AVFoundation
import ImageIO

/// Main-actor decoded thumbnail & metadata LRU cache with byte-budget eviction and
/// macOS system memory-pressure handling so scrolling rows never re-decode JPEG Data
/// or flash empty placeholders when revisiting visible items.
@MainActor final class ThumbnailImageCache {
    static let shared = ThumbnailImageCache()

    private struct Entry {
        var image: NSImage?
        var duration: Double?
        var size: Int64?
        var byteCost: Int
        var generation: UInt64
    }

    private var entries: [String: Entry] = [:]
    private var accessCounter: UInt64 = 0
    private var totalBytes = 0
    private let maxEntries = 180
    private let maxBytes = 24 * 1024 * 1024 // 24 MiB decoded pixel budget
    private let pressureSource: DispatchSourceMemoryPressure

    private init() {
        pressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        pressureSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let event = self.pressureSource.data
                if event.contains(.critical) {
                    self.clear()
                } else if event.contains(.warning) {
                    self.trim(toBytes: self.maxBytes / 3, maxCount: self.maxEntries / 2)
                }
            }
        }
        pressureSource.resume()
    }

    func lookup(_ key: String) -> (image: NSImage?, duration: Double?, size: Int64?)? {
        guard var entry = entries[key] else { return nil }
        accessCounter &+= 1
        entry.generation = accessCounter
        entries[key] = entry
        return (entry.image, entry.duration, entry.size)
    }

    func store(key: String, image: NSImage?, duration: Double?, size: Int64?) {
        let existing = entries[key]
        let mergedImage = image ?? existing?.image
        let mergedDuration = duration ?? existing?.duration
        let mergedSize = size ?? existing?.size
        let cost = Self.pixelByteCost(of: mergedImage)
        if let old = existing {
            totalBytes = max(0, totalBytes - old.byteCost)
        }
        accessCounter &+= 1
        entries[key] = Entry(
            image: mergedImage,
            duration: mergedDuration,
            size: mergedSize,
            byteCost: cost,
            generation: accessCounter
        )
        totalBytes += cost
        if entries.count > maxEntries || totalBytes > maxBytes {
            trim(toBytes: maxBytes, maxCount: maxEntries)
        }
    }

    func remove(_ key: String) {
        if let removed = entries.removeValue(forKey: key) {
            totalBytes = max(0, totalBytes - removed.byteCost)
        }
    }

    func clear() {
        entries.removeAll()
        totalBytes = 0
    }

    /// Evicts decoded images not belonging to the active queue/browser window when the cache grows large.
    func pruneKeeping(keys activeKeys: Set<String>, maxRetainedBytes: Int = 12 * 1024 * 1024) {
        guard totalBytes > maxRetainedBytes || entries.count > maxEntries / 2 else { return }
        let staleKeys = entries.keys.filter { !activeKeys.contains($0) }
        for key in staleKeys {
            remove(key)
        }
        if entries.count > maxEntries || totalBytes > maxBytes {
            trim(toBytes: maxBytes, maxCount: maxEntries)
        }
    }

    var cacheStatsSummary: String {
        let mb = Double(totalBytes) / (1024.0 * 1024.0)
        return String(format: "%d items · %.1f MB", entries.count, mb)
    }

    private func trim(toBytes byteBudget: Int, maxCount: Int) {
        guard entries.count > maxCount || totalBytes > byteBudget else { return }
        let sortedKeys = entries.sorted { $0.value.generation < $1.value.generation }.map(\.key)
        for key in sortedKeys {
            guard entries.count > maxCount || totalBytes > byteBudget else { break }
            remove(key)
        }
    }

    private static func pixelByteCost(of image: NSImage?) -> Int {
        guard let image else { return 0 }
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return max(256, cg.bytesPerRow * cg.height)
        }
        let w = max(1, Int(image.size.width))
        let h = max(1, Int(image.size.height))
        return w * h * 4
    }

    /// Decodes compressed thumbnail bytes off the main actor into a pre-rasterized CGImage-backed NSImage.
    nonisolated static func decodeImage(from data: Data, maxPixels: Int = 256, pixelSize: CGSize? = nil) -> NSImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var limit = max(1, maxPixels)
        if let pixelSize, let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
           let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
           width.doubleValue > 0, height.doubleValue > 0 {
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let rotated = (5...8).contains(orientation)
            let w = rotated ? height.doubleValue : width.doubleValue
            let h = rotated ? width.doubleValue : height.doubleValue
            let scale = min(1, max(pixelSize.width / w, pixelSize.height / h))
            limit = min(limit, max(1, Int(ceil(max(w, h) * scale))))
        }
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: limit,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

/// Coalesces identical encoded images and sizes across browser/queue rows.
/// Source bytes are part of the key, so replaced artwork cannot reuse a stale decode.
actor ThumbnailDecoder {
    static let shared = ThumbnailDecoder()
    private struct Key: Hashable { let data: Data; let maxPixels: Int; let width: Int; let height: Int }
    private struct Work {
        let id: UUID
        let task: Task<NSImage?, Never>
        var readers: Set<UUID>
    }
    private var pending: [Key: Work] = [:]

    func decode(_ data: Data, maxPixels: Int = 256, pixelSize: CGSize? = nil,
                priority: MediaReadPriority = .visible) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        let key = Key(data: data, maxPixels: maxPixels, width: Int(ceil(pixelSize?.width ?? 0)),
                      height: Int(ceil(pixelSize?.height ?? 0))), reader = UUID()
        let work: Work
        if var existing = pending[key] {
            existing.readers.insert(reader)
            pending[key] = existing
            work = existing
            await QueueReadSlots.shared.promote(existing.id, to: priority)
        } else {
            let ticket = UUID()
            let task = Task.detached(priority: .utility) {
                guard await QueueReadSlots.shared.acquire(priority: priority, ticket: ticket) else { return nil as NSImage? }
                defer {
                    await withTaskCancellationShield { await QueueReadSlots.shared.release() }
                }
                guard !Task.isCancelled else { return nil }
                return ThumbnailImageCache.decodeImage(from: data, maxPixels: maxPixels, pixelSize: pixelSize)
            }
            work = Work(id: ticket, task: task, readers: [reader])
            pending[key] = work
        }
        return await withTaskCancellationHandler {
            let image = await work.task.value
            unsubscribe(key, id: work.id, reader: reader)
            return Task.isCancelled ? nil : image
        } onCancel: {
            Task { await self.unsubscribe(key, id: work.id, reader: reader) }
        }
    }

    private func unsubscribe(_ key: Key, id: UUID, reader: UUID) {
        guard var work = pending[key], work.id == id else { return }
        work.readers.remove(reader)
        if work.readers.isEmpty { work.task.cancel(); pending[key] = nil }
        else { pending[key] = work }
    }
}

// The blocking native read owns its FFmpeg state; only cancel touches an atomic.
private final class LocalQueueProbe: @unchecked Sendable {
    private let probe = RemoteMediaProbe()
    func cancel() { probe.cancel() }
    func read(_ path: String, cover: Bool, minSeconds: Double = 0) -> QueueMetadata {
        let raw = minSeconds > 0 ? probe.readFile(path, cover: cover, minSeconds: minSeconds) : probe.readFile(path, cover: cover)
        return QueueMetadata(duration: (raw["duration"] as? NSNumber)?.doubleValue, cover: raw["cover"] as? Data, subtitleCount: (raw["subtitleCount"] as? NSNumber)?.intValue)
    }
}

actor QueueMetadataCache {
    static let shared = QueueMetadataCache()
    struct FileStamp: Hashable, Sendable {
        let modified: Date?
        let size: Int?
        static func read(_ filename: String) -> FileStamp? {
            guard filename.hasPrefix("/"), let info = try? URL(fileURLWithPath: filename).resourceValues(
                forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]), info.isRegularFile == true else { return nil }
            return FileStamp(modified: info.contentModificationDate, size: info.fileSize)
        }
    }
    private struct Key: Hashable { let filename: String; let cover: Bool; let stamp: FileStamp }
    private struct Entry {
        let id: UUID
        let task: Task<QueueMetadata, Never>
        var subscribers: Set<UUID>
    }
    private struct FrameFingerprint: Sendable {
        let dHash: UInt64
        let lumaGrid: [UInt8]

        nonisolated func isSimilar(to other: FrameFingerprint) -> Bool {
            let hamming = (dHash ^ other.dHash).nonzeroBitCount
            let count = min(lumaGrid.count, other.lumaGrid.count)
            var diffSum = 0
            for i in 0..<count { diffSum += abs(Int(lumaGrid[i]) - Int(other.lumaGrid[i])) }
            let meanDiff = count > 0 ? Double(diffSum) / Double(count) : 255.0
            return (hamming <= 8 && meanDiff < 18.0) || (hamming <= 4 && meanDiff < 28.0)
        }
    }
    private struct Cached {
        let stamp: FileStamp
        var value: QueueMetadata
        var coverChecked: Bool
        let retryAfter: Date
        var stackChecked: String? = nil
    }
    private var cache: [String: Cached] = [:]
    private var recency: [String] = []
    private var pending: [Key: Entry] = [:]
    private var coverBytes = 0
    private var stackFingerprints: [String: [String: FrameFingerprint]] = [:]
    private var stackOrder: [String] = []

    private func remove(_ key: String) {
        coverBytes = max(0, coverBytes - (cache.removeValue(forKey: key)?.value.cover?.count ?? 0))
        recency.removeAll { $0 == key }
    }

    private func touch(_ key: String) {
        recency.removeAll { $0 == key }; recency.append(key)
        // First strip heavy cover bytes from oldest entries while retaining duration & size
        // so revisiting a row never has to re-probe duration/size from disk.
        if coverBytes > 16 * 1024 * 1024 {
            for candidate in recency where coverBytes > 12 * 1024 * 1024 {
                if var entry = cache[candidate], let bytes = entry.value.cover?.count {
                    coverBytes = max(0, coverBytes - bytes)
                    entry.value.cover = nil
                    entry.coverChecked = false
                    cache[candidate] = entry
                }
            }
        }
        while recency.count > 256 || coverBytes > 16 * 1024 * 1024 {
            guard let oldest = recency.first else { break }
            remove(oldest)
        }
    }

    private func unsubscribe(_ key: Key, id: UUID, subscriber: UUID) {
        guard var entry = pending[key], entry.id == id else { return }
        entry.subscribers.remove(subscriber)
        if entry.subscribers.isEmpty { entry.task.cancel(); pending[key] = nil }
        else { pending[key] = entry }
    }

    nonisolated private static func coverThumbnail(_ image: CGImage) -> CGImage? {
        let scale = min(1, min(320.0 / Double(image.width), 180.0 / Double(image.height)))
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }

    private struct DedicatedCoverEntry {
        let stamp: FileStamp?
        let image: NSImage?
        let byteCost: Int
    }
    private static let dedicatedCoverLock = NSLock()
    private nonisolated(unsafe) static var dedicatedCoverCache: [String: DedicatedCoverEntry] = [:]
    private nonisolated(unsafe) static var dedicatedCoverOrder: [String] = []
    private nonisolated(unsafe) static var dedicatedCoverBytes = 0

    nonisolated static func cachedDedicatedArtwork(_ filename: String) -> (found: Bool, image: NSImage?) {
        guard filename.hasPrefix("/") else { return (false, nil) }
        dedicatedCoverLock.lock()
        defer { dedicatedCoverLock.unlock() }
        if let entry = dedicatedCoverCache[filename] {
            return (true, entry.image)
        }
        return (false, nil)
    }

    nonisolated private static func storeDedicatedArtwork(_ image: NSImage?, for filename: String, stamp: FileStamp?) {
        dedicatedCoverLock.lock()
        defer { dedicatedCoverLock.unlock() }
        // Count decoded representations, not compressed JPEG/PNG file sizes.
        let cost = image?.representations.reduce(0) { total, rep in
            total + min(32768, max(0, rep.pixelsWide)) * min(32768, max(0, rep.pixelsHigh)) * 4
        } ?? 0
        dedicatedCoverBytes -= dedicatedCoverCache[filename]?.byteCost ?? 0
        dedicatedCoverCache[filename] = DedicatedCoverEntry(stamp: stamp, image: image, byteCost: cost)
        dedicatedCoverBytes += cost
        dedicatedCoverOrder.removeAll { $0 == filename }
        dedicatedCoverOrder.append(filename)
        while dedicatedCoverOrder.count > 96 || dedicatedCoverBytes > 64 * 1024 * 1024 {
            let oldest = dedicatedCoverOrder.removeFirst()
            dedicatedCoverBytes -= dedicatedCoverCache.removeValue(forKey: oldest)?.byteCost ?? 0
        }
    }

    nonisolated static func dedicatedArtwork(_ filename: String, maxPixels: Int = 900) -> NSImage? {
        guard filename.hasPrefix("/") else { return nil }
        let stamp = FileStamp.read(filename)
        dedicatedCoverLock.lock()
        if let existing = dedicatedCoverCache[filename], existing.stamp == stamp {
            let cachedImage = existing.image
            dedicatedCoverLock.unlock()
            return cachedImage
        }
        dedicatedCoverLock.unlock()

        if let sidecar = sidecarCoverImage(filename, maxPixels: maxPixels) {
            storeDedicatedArtwork(sidecar, for: filename, stamp: stamp)
            return sidecar
        }
        if let attachedData = RemoteMediaProbe().readAttachedCover(filename),
           let source = CGImageSourceCreateWithData(attachedData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: maxPixels,
               kCGImageSourceShouldCacheImmediately: true
           ] as CFDictionary) {
            let embedded = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            storeDedicatedArtwork(embedded, for: filename, stamp: stamp)
            return embedded
        }
        storeDedicatedArtwork(nil, for: filename, stamp: stamp)
        return nil
    }

    func updateCoverCache(for filename: String, detailImage: NSImage, thumbData: Data?) {
        let stamp = FileStamp.read(filename)
        Self.storeDedicatedArtwork(detailImage, for: filename, stamp: stamp)
        if let stamp {
            let oldDuration = cache[filename]?.value.duration
            let oldSubCount = cache[filename]?.value.subtitleCount
            remove(filename)
            if let thumbData {
                let updated = QueueMetadata(
                    duration: oldDuration,
                    size: stamp.size.map(Int64.init),
                    cover: thumbData,
                    subtitleCount: oldSubCount
                )
                cache[filename] = Cached(
                    stamp: stamp,
                    value: updated,
                    coverChecked: true,
                    retryAfter: Date().addingTimeInterval(300)
                )
                coverBytes += thumbData.count
                touch(filename)
            }
        }
    }

    nonisolated static func detailArtwork(_ filename: String) -> NSImage? {
        dedicatedArtwork(filename, maxPixels: 900)
    }

    nonisolated private static func sidecarCoverImage(_ filename: String, maxPixels: Int = 900) -> NSImage? {
        let media = URL(fileURLWithPath: filename), folder = media.deletingLastPathComponent()
        let base = media.deletingPathExtension().lastPathComponent
        for stem in [base + "-poster", base + "-cover", base + "-thumb", base, "poster", "folder", "cover", "front"] {
            for ext in ["jpg", "jpeg", "png", "heic", "webp"] {
                let url = folder.appendingPathComponent(stem).appendingPathExtension(ext)
                guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                        kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { continue }
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
        }
        return nil
    }

    nonisolated private static func sidecarCover(_ filename: String, maxPixels: Int = 320, includeFolderCover: Bool = true) -> Data? {
        let media = URL(fileURLWithPath: filename), folder = URL(fileURLWithPath: filename).deletingLastPathComponent()
        let base = media.deletingPathExtension().lastPathComponent
        let stems = includeFolderCover
            ? [base + "-poster", base + "-cover", base + "-thumb", base, "poster", "folder", "cover", "front"]
            : [base + "-poster", base + "-cover", base + "-thumb", base]
        for stem in stems {
            for ext in ["jpg", "jpeg", "png", "heic", "webp"] {
                let url = folder.appendingPathComponent(stem).appendingPathExtension(ext)
                guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixels] as CFDictionary) else { continue }
                let data = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
                if CGImageDestinationFinalize(dest) { return data as Data }
            }
        }
        return nil
    }

    nonisolated private static func frameInformativenessScore(_ image: CGImage) -> (score: Double, informative: Bool) {
        let w = 32, h = 18
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return (0, true) }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let count = Double(w * h)
        var lumaSum = 0.0, lumaSqSum = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let luma = (0.2126 * Double(pixels[i]) + 0.7152 * Double(pixels[i + 1]) + 0.0722 * Double(pixels[i + 2])) / 255.0
            lumaSum += luma
            lumaSqSum += luma * luma
        }
        let mean = lumaSum / count
        let std = sqrt(max(0.0, (lumaSqSum / count) - mean * mean))
        let informative = !((mean < 0.075 && std < 0.065) || (mean > 0.94 && std < 0.055) || std < 0.042)
        let brightnessWeight = 1.0 - min(1.0, abs(mean - 0.45) / 0.55)
        return (std * (0.45 + 0.55 * brightnessWeight), informative)
    }

    nonisolated private static func frameFingerprint(for image: CGImage) -> FrameFingerprint? {
        let w = 9, h = 8
        var gray = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var dHash: UInt64 = 0
        var bit: UInt64 = 0
        for y in 0..<8 {
            for x in 0..<8 {
                if gray[y * w + x] > gray[y * w + x + 1] {
                    dHash |= (1 << bit)
                }
                bit += 1
            }
        }
        var grid = [UInt8](repeating: 0, count: 16)
        for gy in 0..<4 {
            for gx in 0..<4 {
                let y0 = gy * 2, x0 = gx * 2
                let sum = Int(gray[y0 * w + x0]) + Int(gray[y0 * w + x0 + 1]) +
                          Int(gray[(y0 + 1) * w + x0]) + Int(gray[(y0 + 1) * w + x0 + 1])
                grid[gy * 4 + gx] = UInt8(sum / 4)
            }
        }
        return FrameFingerprint(dHash: dHash, lumaGrid: grid)
    }

    nonisolated private static func frameFingerprint(from data: Data) -> FrameFingerprint? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 64
              ] as CFDictionary) else { return nil }
        return frameFingerprint(for: image)
    }

    private func recordStackFingerprint(_ fingerprint: FrameFingerprint, for filename: String, stackGroupID: String) {
        var group = stackFingerprints[stackGroupID] ?? [:]
        group[filename] = fingerprint
        stackFingerprints[stackGroupID] = group
        stackOrder.removeAll { $0 == stackGroupID }
        stackOrder.append(stackGroupID)
        while stackOrder.count > 64 {
            let oldest = stackOrder.removeFirst()
            stackFingerprints.removeValue(forKey: oldest)
        }
    }

    private func peerFingerprints(for filename: String, stackGroupID: String) -> [FrameFingerprint] {
        guard let group = stackFingerprints[stackGroupID] else { return [] }
        return group.compactMap { key, value in key == filename ? nil : value }
    }

    nonisolated private static func extractInformativeFrame(generator: AssetImageReader, duration: Double?, avoidFingerprints: [FrameFingerprint] = []) async -> CGImage? {
        let dur = (duration ?? 0).isFinite ? max(0, duration ?? 0) : 0
        let primary: [Double]
        let extended: [Double]
        if dur > 20 {
            primary = [
                min(5.0, dur * 0.04),
                min(12.0, dur * 0.08),
                min(25.0, dur * 0.14),
                min(45.0, dur * 0.22),
                min(75.0, dur * 0.35)
            ]
            extended = [
                min(105.0, dur * 0.42),
                min(145.0, dur * 0.50),
                min(195.0, dur * 0.60),
                min(260.0, dur * 0.72),
                min(360.0, dur * 0.82)
            ]
        } else if dur > 2 {
            primary = [dur * 0.08, dur * 0.22, dur * 0.42]
            extended = [dur * 0.58, dur * 0.74, dur * 0.88]
        } else {
            primary = [min(0.3, dur * 0.2)]
            extended = []
        }
        let candidates = avoidFingerprints.isEmpty ? primary : (primary + extended)
        var defaultInformative: CGImage?
        var bestImage: CGImage?
        var bestScore = -1.0
        var lastTried: Double?
        for seconds in candidates {
            guard !Task.isCancelled else { return defaultInformative ?? bestImage }
            let clamped = dur > 0.5 ? min(max(0.2, seconds), max(0.2, dur - 0.2)) : max(0, seconds)
            if let lastTried, abs(clamped - lastTried) < 0.25 { continue }
            lastTried = clamped
            guard let frame = try? await generator.image(at: CMTime(seconds: clamped, preferredTimescale: 600)).image else { continue }
            let metrics = frameInformativenessScore(frame)
            if metrics.score > bestScore {
                bestScore = metrics.score
                bestImage = frame
            }
            if metrics.informative {
                if defaultInformative == nil { defaultInformative = frame }
                if avoidFingerprints.isEmpty { return frame }
                if let fp = frameFingerprint(for: frame),
                   !avoidFingerprints.contains(where: { $0.isSimilar(to: fp) }) {
                    return frame
                }
            }
        }
        // If every candidate inside the stack remained identical, fall back to the default informative frame.
        return defaultInformative ?? bestImage
    }

    nonisolated private static func probeDistinctFFmpegFrame(
        probe: LocalQueueProbe,
        filename: String,
        cover: Bool,
        avoidFingerprints: [FrameFingerprint]
    ) async -> QueueMetadata {
        let initial = await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { probe.read(filename, cover: cover) }.value
        } onCancel: { probe.cancel() }
        guard cover, !avoidFingerprints.isEmpty, let initialCover = initial.cover,
              let initialFP = frameFingerprint(from: initialCover),
              avoidFingerprints.contains(where: { $0.isSimilar(to: initialFP) }) else {
            return initial
        }
        let dur = (initial.duration ?? 0).isFinite ? max(0, initial.duration ?? 0) : 0
        guard dur > 4 else { return initial }
        let retryStarts: [Double] = dur > 20
            ? [min(30.0, dur * 0.16), min(85.0, dur * 0.36), min(145.0, dur * 0.52), min(220.0, dur * 0.68)]
            : [dur * 0.55, dur * 0.78]
        var lastOffset = 0.0
        for offset in retryStarts {
            guard !Task.isCancelled else { break }
            let clamped = min(max(1.0, offset), max(1.0, dur - 1.5))
            if abs(clamped - lastOffset) < 1.0 { continue }
            lastOffset = clamped
            let alt = await withTaskCancellationHandler {
                await Task.detached(priority: .utility) { probe.read(filename, cover: true, minSeconds: clamped) }.value
            } onCancel: { probe.cancel() }
            if let altCover = alt.cover, let altFP = frameFingerprint(from: altCover),
               !avoidFingerprints.contains(where: { $0.isSimilar(to: altFP) }) {
                return QueueMetadata(
                    duration: initial.duration ?? alt.duration,
                    size: initial.size,
                    cover: altCover,
                    subtitleCount: initial.subtitleCount ?? alt.subtitleCount
                )
            }
        }
        return initial
    }

    func read(_ filename: String, cover: Bool, priority: MediaReadPriority = .visible, preferFrameThumbnail: Bool = false, stackGroupID: String? = nil) async -> QueueMetadata {
        guard !Task.isCancelled else { return QueueMetadata() }
        let cacheKey = preferFrameThumbnail ? "\(filename)#frame" : filename
        guard let stamp = FileStamp.read(filename) else {
            remove(cacheKey)
            await MainActor.run { ThumbnailImageCache.shared.remove(cacheKey) }
            return QueueMetadata()
        }
        if let cached = cache[cacheKey], cached.stamp != stamp {
            remove(cacheKey)
            await MainActor.run { ThumbnailImageCache.shared.remove(cacheKey) }
        }
        let initialPeers = (cover && stackGroupID != nil) ? peerFingerprints(for: filename, stackGroupID: stackGroupID!) : []
        if let cached = cache[cacheKey], (!cover || cached.coverChecked),
           (cached.value.duration != nil && (!cover || cached.value.cover != nil)) || cached.retryAfter > Date() {
            var needsStackRetry = false
            if cover, let stackGroupID, cached.stackChecked != stackGroupID, let coverData = cached.value.cover,
               let fp = Self.frameFingerprint(from: coverData) {
                if initialPeers.contains(where: { $0.isSimilar(to: fp) }) {
                    needsStackRetry = true
                } else {
                    recordStackFingerprint(fp, for: filename, stackGroupID: stackGroupID)
                    var updated = cached
                    updated.stackChecked = stackGroupID
                    cache[cacheKey] = updated
                }
            }
            if !needsStackRetry {
                touch(cacheKey); return cached.value
            }
        }
        let requested = Key(filename: cacheKey, cover: cover, stamp: stamp)
        let full = Key(filename: cacheKey, cover: true, stamp: stamp)
        let basic = Key(filename: cacheKey, cover: false, stamp: stamp)
        // Basic subscribers can share a detailed read. A detailed upgrade waits
        // for the existing basic read, then reuses its duration instead of probing twice.
        let key = !cover && pending[full] != nil ? full : requested
        if cover, pending[key] == nil, pending[basic] != nil, cache[cacheKey] == nil {
            _ = await read(filename, cover: false, priority: priority, preferFrameThumbnail: preferFrameThumbnail, stackGroupID: stackGroupID)
            guard !Task.isCancelled else { return QueueMetadata() }
            return await read(filename, cover: true, priority: priority, preferFrameThumbnail: preferFrameThumbnail, stackGroupID: stackGroupID)
        }
        let subscriber = UUID()
        let entry: Entry
        if var existing = pending[key] {
            existing.subscribers.insert(subscriber); pending[key] = existing; entry = existing
            await QueueReadSlots.shared.promote(existing.id, to: priority)
        } else {
            let seed = cache[cacheKey]?.value ?? (preferFrameThumbnail ? cache[filename].map { QueueMetadata(duration: $0.value.duration, size: $0.value.size, cover: nil, subtitleCount: $0.value.subtitleCount) } : nil)
            let avoidFingerprints = initialPeers
            let ticket = UUID()
            let task = Task.detached(priority: .utility) {
                guard await QueueReadSlots.shared.acquire(priority: priority, ticket: ticket) else { return QueueMetadata() }
                defer {
                    await withTaskCancellationShield {
                        await QueueReadSlots.shared.release()
                    }
                }
                let artwork = cover ? (Self.sidecarCover(filename, includeFolderCover: !preferFrameThumbnail) ?? (avoidFingerprints.isEmpty ? seed?.cover : nil)) : seed?.cover
                // Use the existing bounded FFmpeg probe directly for non-AVFoundation containers.
                if ["mkv", "webm", "avi", "ts", "m2ts"].contains(URL(fileURLWithPath: filename).pathExtension.lowercased()) {
                    let probe = LocalQueueProbe()
                    var native = await Self.probeDistinctFFmpegFrame(probe: probe, filename: filename, cover: cover && artwork == nil, avoidFingerprints: avoidFingerprints)
                    native.cover = artwork ?? native.cover
                    native.size = stamp.size.map(Int64.init)
                    return native
                }
                let asset = AVURLAsset(url: URL(fileURLWithPath: filename))
                let generator = AssetImageReader(asset: asset, maximumSize: CGSize(width: 320, height: 180), tolerance: .positiveInfinity)
                let result: QueueMetadata? = await mediaReadWithDeadline(seconds: avoidFingerprints.isEmpty ? 6 : 9, cancel: {
                    asset.cancelLoading(); generator.cancelAllCGImageGeneration()
                }) {
                    let attributes = try? URL(fileURLWithPath: filename).resourceValues(forKeys: [.fileSizeKey])
                    var result = QueueMetadata(duration: seed?.duration, size: attributes?.fileSize.map(Int64.init), cover: artwork)
                    if result.duration == nil, let time = try? await asset.load(.duration), time.seconds.isFinite, time.seconds > 0 { result.duration = time.seconds }
                    guard !Task.isCancelled else { return nil }
                    var coverImage: CGImage?
                    if cover && result.cover == nil {
                        if FolderMedia.audioExtensions.contains(URL(fileURLWithPath: filename).pathExtension.lowercased()) {
                            coverImage = await AudioArtworkReader.read(path: filename, embedded: false)
                        } else {
                            coverImage = await Self.extractInformativeFrame(generator: generator, duration: result.duration, avoidFingerprints: avoidFingerprints)
                        }
                    }
                    if let image = coverImage {
                        let data = NSMutableData()
                        if let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) {
                            let scaled = Self.coverThumbnail(image) ?? image
                            CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
                            if CGImageDestinationFinalize(destination) { result.cover = data as Data }
                        }
                    }
                    return result
                }
                var merged = result ?? QueueMetadata(duration: seed?.duration, size: stamp.size.map(Int64.init), cover: artwork)
                if !Task.isCancelled && (merged.duration == nil || (cover && merged.cover == nil)) {
                    let probe = LocalQueueProbe(), needsCover = cover && merged.cover == nil
                    // Keep the slot until the native reader has actually exited.
                    let native = await Self.probeDistinctFFmpegFrame(probe: probe, filename: filename, cover: needsCover, avoidFingerprints: avoidFingerprints)
                    merged.duration = merged.duration ?? native.duration
                    merged.cover = merged.cover ?? native.cover
                    merged.subtitleCount = merged.subtitleCount ?? native.subtitleCount
                }
                return merged
            }
            entry = Entry(id: ticket, task: task, subscribers: [subscriber]); pending[key] = entry
        }
        return await withTaskCancellationHandler {
            let result = await entry.task.value
            let valid = !Task.isCancelled && FileStamp.read(filename) == stamp
            if valid, pending[key]?.id == entry.id {
                // Partial/missing metadata expires, rather than caching a failed
                // duration/cover read forever merely because file size was available.
                remove(cacheKey)
                cache[cacheKey] = Cached(stamp: stamp, value: result, coverChecked: key.cover || result.cover != nil,
                                         retryAfter: Date().addingTimeInterval(30), stackChecked: stackGroupID)
                coverBytes += result.cover?.count ?? 0; touch(cacheKey)
                if let stackGroupID, let coverData = result.cover, let fp = Self.frameFingerprint(from: coverData) {
                    recordStackFingerprint(fp, for: filename, stackGroupID: stackGroupID)
                }
            }
            unsubscribe(key, id: entry.id, subscriber: subscriber)
            return valid ? result : QueueMetadata()
        } onCancel: { Task { await self.unsubscribe(key, id: entry.id, subscriber: subscriber) } }
    }
}
