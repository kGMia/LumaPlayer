// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation
import QuickLook

enum SharedByteCountFormatter {
    private static let lock = NSLock()
    private nonisolated(unsafe) static let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()
    nonisolated static func format(_ bytes: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(fromByteCount: bytes)
    }
}

/// Directory membership cache with kernel-level bulk URL resource property prefetch.
enum BrowserDirectoryIndex {
    private struct Snapshot { let modified: Date?; let expires: Date; let files: [URL] }
    private static let lock = NSLock()
    private static let prefetchKeys: [URLResourceKey] = [
        .isDirectoryKey, .isRegularFileKey, .fileSizeKey,
        .contentModificationDateKey, .isSymbolicLinkKey, .isPackageKey
    ]
    nonisolated(unsafe) private static var cache: [URL: Snapshot] = [:]
    nonisolated static func files(_ directory: URL) -> [URL] {
        let modified = (try? directory.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            ?? ((try? FileManager.default.attributesOfItem(atPath: directory.path)[.modificationDate]) as? Date)
        lock.lock()
        let old = cache[directory]
        lock.unlock()
        if let old, old.modified == modified, old.expires > Date() { return old.files }
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: prefetchKeys,
            options: [.skipsHiddenFiles]) else { return [] }
        lock.lock()
        // Bound both directory count and retained URL count.
        if cache.count >= 128 || cache.values.reduce(0, { $0 + $1.files.count }) + files.count > 20_000 { cache.removeAll() }
        if files.count <= 20_000 { cache[directory] = Snapshot(modified: modified, expires: Date().addingTimeInterval(30), files: files) }
        lock.unlock()
        return files
    }
    nonisolated static func clear() { lock.lock(); cache.removeAll(); lock.unlock() }
}

private actor BrowserFolderSummary {
    static let shared = BrowserFolderSummary()
    private struct Cached { let modified: Date?; let expires: Date; let text: String }
    private var cache: [URL: Cached] = [:]
    func count(_ url: URL) -> String? {
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        if let old = cache[url], old.modified == modified, old.expires > Date() { return old.text }
        guard let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]) else { return nil }
        var count = 0, visited = 0
        for case let item as URL in items {
            guard !Task.isCancelled else { return nil }
            visited += 1
            if visited > 10_000 { break }
            if FolderMedia.extensions.contains(item.pathExtension.lowercased()),
               (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { count += 1 }
        }
        let text = visited > 10_000 ? String(localized: "At least \(count) media files") : String(localized: "\(count) media files")
        if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
        cache[url] = Cached(modified: modified, expires: Date().addingTimeInterval(30), text: text)
        return text
    }
}

struct BrowserEntry: Identifiable, Equatable, Sendable {
    let id: String
    let url: URL
    let name: String
    let folder: Bool
    let size: Int64?
    let webDAVItem: WebDAVItem?
    var nfoURL: URL? = nil
    var relativeFolder: String? = nil
    var created: Date? = nil
    var modified: Date? = nil
    var cachedDuration: Double? = nil
    var cachedHDRBadge: String? = nil
    var cachedResumePos: Double? = nil
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.url == rhs.url && lhs.name == rhs.name &&
        lhs.folder == rhs.folder && lhs.size == rhs.size &&
        lhs.nfoURL == rhs.nfoURL && lhs.relativeFolder == rhs.relativeFolder &&
        lhs.created == rhs.created && lhs.modified == rhs.modified &&
        lhs.cachedDuration == rhs.cachedDuration &&
        lhs.cachedHDRBadge == rhs.cachedHDRBadge &&
        lhs.cachedResumePos == rhs.cachedResumePos
    }
}

struct BrowserStack: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let entries: [BrowserEntry]

    nonisolated static func build(_ entries: [BrowserEntry], enabled: Bool) -> [BrowserStack] {
        guard enabled else { return entries.map { BrowserStack(id: $0.id, title: $0.name, entries: [$0]) } }
        let patterns = [#"(?i)^(.+?)[ ._-]+((?:s[0-9]{1,2})?(?:episode|ep|e)[ ._-]*[0-9]{1,3})(.*)$"#,
                        #"^(.+?)[ ._-]+([0-9]{1,3})([ ._-]+[^0-9].*)?$"#]
        let regexes = patterns.compactMap { try? NSRegularExpression(pattern: $0) }
        var keys: [String] = [], buckets: [String: [BrowserEntry]] = [:], titles: [String: String] = [:]
        for entry in entries {
            var key = entry.id, title = entry.name
            if !entry.folder {
                let stem = entry.url.deletingPathExtension().lastPathComponent
                let ns = stem as NSString
                if let episode = MovieFilenameQuery.episode(entry.url.lastPathComponent) {
                    let year = MovieFilenameQuery.parse(entry.url.lastPathComponent).year ?? ""
                    let prefix = episode.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                    key = "series:" + entry.url.deletingLastPathComponent().absoluteString + "|" + prefix + "|" + year
                    title = episode.title
                }
                for regex in regexes where key == entry.id {
                    guard let match = regex.firstMatch(in: stem, range: NSRange(location: 0, length: ns.length)) else { continue }
                    let prefix = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
                    guard prefix.count >= 2 else { continue }
                    let suffix = match.range(at: 3).location == NSNotFound ? "" : ns.substring(with: match.range(at: 3))
                    key = "series:" + entry.url.deletingLastPathComponent().absoluteString + "|" + prefix.lowercased() + "|" + suffix.lowercased() + "|" + entry.url.pathExtension.lowercased()
                    title = prefix
                    break
                }
            }
            if buckets[key] == nil { keys.append(key); titles[key] = title }
            buckets[key, default: []].append(entry)
        }
        return keys.map { key in
            let items = buckets[key]!
            return BrowserStack(id: items.count > 1 ? key : items[0].id,
                                title: items.count > 1 ? titles[key]! : items[0].name, entries: items)
        }
    }
}

struct BrowserMediaSection: Identifiable, Equatable, Sendable {
    let id: String
    let folderName: String?
    let folderEntry: BrowserEntry?
    let stacks: [BrowserStack]
    let mediaEntries: [BrowserEntry]
}

struct BrowserSubfolderSectionHeader: View {
    let title: String
    let itemCount: Int
    let isCollapsed: Bool
    let isPlayingInSection: Bool
    let isPaused: Bool
    let canShowInFinder: Bool
    var isPinned: Bool = false
    let onToggleCollapse: () -> Void
    let onCollapseAll: (() -> Void)?
    let onExpandAll: (() -> Void)?
    let onOpenFolder: (() -> Void)?
    let onPlaySection: () -> Void
    let onEnqueueSection: (Bool) -> Void
    var onTogglePin: (() -> Void)? = nil
    let onShowInFinder: (() -> Void)?
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleCollapse) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .frame(width: 10, height: 10)
                    Image(systemName: "folder.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tint)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(itemCount)")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(.primary.opacity(0.08), in: Capsule())
                    if isPlayingInSection {
                        Image(systemName: isPaused ? "pause.fill" : "play.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isCollapsed ? String(localized: "Expand Section") : String(localized: "Collapse Section"))

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Button(action: onPlaySection) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Play Folder")

                Button {
                    onEnqueueSection(false)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Add Folder to Queue")

                if let onOpenFolder {
                    Button(action: onOpenFolder) {
                        Image(systemName: "arrow.right.circle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Open Folder")
                }
            }
            .opacity(hovered ? 1.0 : 0.65)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isPlayingInSection ? Color.accentColor.opacity(hovered ? 0.13 : 0.09) : Color.primary.opacity(hovered ? 0.07 : 0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(isPlayingInSection ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        )
        .padding(.top, 6)
        .padding(.bottom, 2)
        .onHover { value in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                hovered = value
            }
        }
        .contextMenu {
            Button(action: onToggleCollapse) {
                Label(isCollapsed ? "Expand Section" : "Collapse Section", systemImage: isCollapsed ? "chevron.down" : "chevron.up")
            }
            if let onCollapseAll, let onExpandAll {
                Button(action: onCollapseAll) {
                    Label("Collapse All Subfolders", systemImage: "rectangle.compress.vertical")
                }
                Button(action: onExpandAll) {
                    Label("Expand All Subfolders", systemImage: "rectangle.expand.vertical")
                }
            }
            Divider()
            Button(action: onPlaySection) {
                Label("Play Folder", systemImage: "play.fill")
            }
            Button {
                onEnqueueSection(true)
            } label: {
                Label("Play Next", systemImage: "text.insert")
            }
            Button {
                onEnqueueSection(false)
            } label: {
                Label("Add Folder to Queue", systemImage: "plus")
            }
            if let onTogglePin {
                Divider()
                Button(action: onTogglePin) {
                    Label(isPinned ? "Unpin Folder" : "Pin Folder", systemImage: isPinned ? "pin.slash" : "pin")
                }
            }
            if let onOpenFolder {
                Divider()
                Button(action: onOpenFolder) {
                    Label("Open Folder", systemImage: "folder")
                }
            }
            if canShowInFinder, let onShowInFinder {
                Button(action: onShowInFinder) {
                    Label("Show in Finder", systemImage: "folder.badge.gearshape")
                }
            }
        }
    }
}

private struct BrowserScrollingKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var browserScrolling: Bool {
        get { self[BrowserScrollingKey.self] }
        set { self[BrowserScrollingKey.self] = newValue }
    }
}

private struct StackArtworkNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}
extension EnvironmentValues {
    var stackArtworkNamespace: Namespace.ID? {
        get { self[StackArtworkNamespaceKey.self] }
        set { self[StackArtworkNamespaceKey.self] = newValue }
    }
}
private struct StackArtworkMatch: ViewModifier {
    let id: String
    @Environment(\.stackArtworkNamespace) private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewBuilder func body(content: Content) -> some View {
        if let namespace, !reduceMotion {
            content.matchedGeometryEffect(id: id, in: namespace)
        } else { content }
    }
}

struct BrowserStackRow<Rows: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.browserScrolling) private var scrolling
    let stack: BrowserStack
    @Binding var expanded: Bool
    let detailed: Bool
    let active: Bool
    let model: PlayerModel
    let credentials: NetworkServerCredentials?
    let remoteDeferred: Bool
    let remoteRevision: UInt64
    @ViewBuilder let rows: () -> Rows
    @Namespace private var artworkNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var rowsMounted = false
    @State private var images: [String: NSImage] = [:]
    @State private var durations: [String: Double] = [:]
    @State private var finished = false
    @State private var contentStamps: [String: String] = [:]
    private func contentStamp(_ entry: BrowserEntry) -> String {
        "\(entry.size ?? -1)|\(entry.modified?.timeIntervalSince1970 ?? -1)"
    }
    private var stackContentIdentity: String {
        stack.entries.map { $0.id + "|" + contentStamp($0) }.joined(separator: "|")
    }
    @ObservedObject private var onlineLibrary = OnlineMovieLibrary.shared
    private var seriesSummary: OnlineSeriesSummary? {
        OnlineSeriesSummary.resolve(stack.entries.prefix(128).compactMap {
            $0.url.isFileURL ? onlineLibrary.movie(for: $0.url.path) : nil
        })
    }

    private var totalText: String {
        guard !durations.isEmpty else { return finished ? "N/A" : String(localized: "Reading duration…") }
        let total = durations.values.reduce(0, +)
        let seconds = Int(min(total, Double(Int32.max)))
        let text = String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        return durations.count == stack.entries.count ? text : String(localized: "\(text) · Partial \(durations.count)/\(stack.entries.count)")
    }

    var body: some View {
        let series = seriesSummary
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.08)) { expanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        if !expanded, detailed, let poster = series?.posterURL {
                            ZStack {
                                RoundedRectangle(cornerRadius: 7).fill(.quaternary)
                                    .frame(width: 32, height: 44).rotationEffect(.degrees(-8)).offset(x: -6, y: -2)
                                OnlineMoviePoster(url: poster).frame(width: 34, height: 50)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }.frame(width: 84, height: 50)
                        } else if expanded {
                            Image(systemName: "rectangle.stack").foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(stack.entries.prefix(3).enumerated().reversed()), id: \.element.id) { index, entry in
                                ZStack {
                                    RoundedRectangle(cornerRadius: 7).fill(.quaternary)
                                    if let image = images[entry.id] {
                                        Image(nsImage: image).resizable().scaledToFill()
                                    } else {
                                        Image(systemName: "play.rectangle").foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: detailed ? 76 : 22, height: detailed ? 44 : 18)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5) }
                                .modifier(StackArtworkMatch(id: entry.id))
                                .scaleEffect(1 - Double(index) * 0.055)
                                .rotationEffect(.degrees(Double(index) * -3))
                                .offset(x: Double(index) * 3, y: Double(index) * -2)
                                .zIndex(Double(3 - index))
                            }
                        }
                    }
                    .frame(width: detailed ? 84 : 22, height: detailed ? 50 : 22)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(series?.title ?? stack.title).fontWeight(.medium).lineLimit(1).help(series?.title ?? stack.title)
                        HStack(spacing: 5) {
                            Text("\(stack.entries.count) items")
                                .contentTransition(.numericText())
                            Text("·")
                            Text(totalText).monospacedDigit().lineLimit(1)
                                .contentTransition(.numericText())
                        }.font(.caption).foregroundStyle(.secondary)
                        if let series, !series.details.isEmpty {
                            Text(series.details).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1).help(series.details)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 12, height: 12)
                        .foregroundStyle(.secondary)
                }
                .frame(height: detailed ? 60 : 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
            if expanded || rowsMounted {
            ExpandableDrawerLayout(progress: expanded ? 1.0 : 0.0) {
                VStack(alignment: .leading, spacing: 4) {
                    rows()
                }
                .padding(.top, 2)
                .opacity(expanded ? 1.0 : 0.0)
            }
            .clipped()
            .allowsHitTesting(expanded)
            .accessibilityHidden(!expanded)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(expanded ? Color.primary.opacity(0.05) : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(expanded ? Color.primary.opacity(0.08) : Color.clear, lineWidth: 0.5)
                )
        )
        .environment(\.stackArtworkNamespace, reduceMotion || !detailed ? nil : artworkNamespace)
        .task(id: expanded) {
            if expanded { rowsMounted = true; return }
            if !reduceMotion {
                do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            rowsMounted = false
        }
        .task(id: "online-stack|\(active && visible && !scrolling)|\(onlineLibrary.enabled)|\(stackContentIdentity)") {
            guard active, visible, !scrolling, onlineLibrary.enabled else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            for entry in stack.entries.prefix(128) where entry.url.isFileURL {
                guard !Task.isCancelled else { return }
                await onlineLibrary.validate(entry.url.path, prefetchPoster: false)
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .onDisappear { visible = false }
        .task(id: "\(active && visible && !scrolling)|\(expanded)|\(detailed)|\(series?.posterURL?.absoluteString ?? "")|\(remoteDeferred)|\(remoteRevision)|\(stackContentIdentity)") {
            guard active, visible, !scrolling else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            finished = false
            let nextStamps = Dictionary(uniqueKeysWithValues: stack.entries.map { ($0.id, contentStamp($0)) })
            let unchanged = Set(nextStamps.keys.filter { contentStamps[$0] == nextStamps[$0] })
            let changed = Set(nextStamps.keys.filter { contentStamps[$0] != nil && contentStamps[$0] != nextStamps[$0] })
            durations = durations.filter { unchanged.contains($0.key) }
            images = images.filter { unchanged.contains($0.key) }
            contentStamps = nextStamps
            for entry in stack.entries.prefix(3) where !changed.contains(entry.id) {
                if let cached = ThumbnailImageCache.shared.lookup(entry.id) { images[entry.id] = cached.image }
            }
            var collectedDurations = durations
            var lastPublication = ContinuousClock.now
            // Reuse completed work after scroll cancellation. Expanded stacks let
            // their child rows request artwork; an online series poster needs none.
            for (index, entry) in stack.entries.prefix(128).enumerated() {
                guard !Task.isCancelled else { return }
                let cover = detailed && !expanded && series?.posterURL == nil && index < 3 && images[entry.id] == nil
                if collectedDurations[entry.id] != nil && !cover { continue }
                // Give visible artwork a head start before long stack duration scans.
                if index == 3 {
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                }
                let metadata: QueueMetadata
                if let item = entry.webDAVItem, let credentials {
                    let remote = RemoteQueueEntry(key: "browser-dav://" + item.id, item: item, origin: .webDAV(credentials))
                    metadata = await model.remoteMetadata.read(remote, cover: cover, allowLoad: !remoteDeferred, priorityRevision: remoteRevision, priority: cover ? .visible : .background)
                } else if entry.url.isFileURL {
                    metadata = await QueueMetadataCache.shared.read(entry.url.path, cover: cover, priority: cover ? .visible : .background, preferFrameThumbnail: cover && series?.posterURL == nil, stackGroupID: stack.id)
                } else { continue }
                guard !Task.isCancelled else { return }
                if let duration = metadata.duration, duration.isFinite, duration >= 0 {
                    collectedDurations[entry.id] = duration
                }
                if index < 3 || lastPublication.duration(to: .now) >= .milliseconds(200) {
                    if durations != collectedDurations { durations = collectedDurations }
                    lastPublication = .now
                }
                if cover, let data = metadata.cover {
                    let image = await ThumbnailDecoder.shared.decode(data, maxPixels: 512, pixelSize: CGSize(width: 76 * displayScale, height: 44 * displayScale))
                    guard !Task.isCancelled else { return }
                    images[entry.id] = image
                    ThumbnailImageCache.shared.store(key: entry.id, image: image, duration: metadata.duration, size: metadata.size)
                }
            }
            if durations != collectedDurations { durations = collectedDurations }
            finished = true
        }
    }
}

struct BrowserTagSummary: Identifiable, Equatable, Sendable {
    var id: String { key }
    let key: String
    let display: String
    let count: Int
}

/// Preserve artwork aspect ratio, with a bounded height for tall posters.
struct MediaDetailCover: View {
    let image: NSImage
    var maximumHeight: CGFloat = 420
    var cornerRadius: CGFloat = 10
    var body: some View {
        MediaCoverLayout(ratio: max(0.01, image.size.width / max(1, image.size.height)), maximumHeight: maximumHeight) {
            Image(nsImage: image).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityLabel("Media artwork")
    }
}
private struct MediaCoverLayout: Layout {
    let ratio: CGFloat
    let maximumHeight: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = max(0, proposal.width ?? 320)
        return CGSize(width: width, height: min(maximumHeight, width / ratio))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                             proposal: ProposedViewSize(bounds.size))
    }
}

private struct BrowserEntryDetailCard: View {
    let entry: BrowserEntry
    let nfo: MediaNFOMetadata?
    let loadingNFO: Bool
    let durationText: String
    let sizeText: String?
    let subtitleSummary: String
    let onPlay: () -> Void
    let onEnqueue: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()

            if let nfo, nfo.hasContent {
                VStack(alignment: .leading, spacing: 3) {
                    if !nfo.title.isEmpty {
                        Text(nfo.title)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !nfo.originalTitle.isEmpty && nfo.originalTitle != nfo.title {
                        Text(nfo.originalTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 6) {
                    if !nfo.year.isEmpty {
                        badge(nfo.year, icon: "calendar")
                    }
                    if let rating = nfo.rating {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.yellow)
                            Text(String(format: "%.1f", rating))
                                .font(.caption2.monospacedDigit().weight(.semibold))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.yellow.opacity(0.16), in: Capsule())
                    }
                    if !nfo.mpaa.isEmpty {
                        badge(nfo.mpaa, icon: nil)
                    }
                    if let mins = nfo.runtimeMinutes {
                        badge(String(localized: "\(mins) min"), icon: "clock")
                    }
                }

                let combinedChips = (nfo.genres.map { ("genre", $0) } + nfo.tags.map { ("tag", $0) }).prefix(8)
                if !combinedChips.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(Array(combinedChips.enumerated()), id: \.offset) { _, chip in
                                Text(chip.1)
                                    .font(.caption2)
                                    .foregroundStyle(chip.0 == "genre" ? .primary : .secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(
                                        chip.0 == "genre"
                                            ? Color.accentColor.opacity(0.22)
                                            : Color.primary.opacity(0.08),
                                        in: Capsule()
                                    )
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    if !nfo.directors.isEmpty {
                        detailField(label: String(localized: "Director"), value: nfo.directors.joined(separator: " / "))
                    }
                    if !nfo.actors.isEmpty {
                        detailField(label: String(localized: "Cast"), value: nfo.actors.prefix(8).joined(separator: " · "))
                    }
                    if !nfo.studio.isEmpty {
                        detailField(label: String(localized: "Studio"), value: nfo.studio)
                    }
                }

                if !nfo.plot.isEmpty {
                    Text(nfo.plot)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            } else if loadingNFO {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Reading metadata…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        if durationText != "N/A" {
                            badge(durationText, icon: "clock")
                        }
                        if let sizeText {
                            badge(sizeText, icon: "internaldrive")
                        }
                        badge(entry.url.pathExtension.uppercased(), icon: nil)
                    }
                }
            }

            if !entry.folder {
                Label(subtitleSummary, systemImage: "captions.bubble")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button(action: onPlay) {
                        Label("Play", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button { onEnqueue(true) } label: {
                        Label("Play Next", systemImage: "text.insert")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button { onEnqueue(false) } label: {
                        Label("Queue", systemImage: "plus")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 4)
    }

    private func badge(_ text: String, icon: String?) -> some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9))
            }
            Text(text)
                .font(.caption2.monospacedDigit())
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(.primary.opacity(0.08), in: Capsule())
    }

    private func detailField(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
            Text(value)
                .font(.caption2)
                .foregroundStyle(.primary.opacity(0.9))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ExpandableDrawerLayout: Layout {
    struct Cache {
        var width: CGFloat?
        var natural: CGSize?
    }
    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }
    private func naturalSize(width: CGFloat?, subview: LayoutSubview, cache: inout Cache) -> CGSize {
        if cache.width == width, let size = cache.natural { return size }
        let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
        cache.width = width
        cache.natural = size
        return size
    }
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let clamped = min(1.0, max(0.0, progress))
        guard clamped > 0.0001 else {
            return CGSize(width: proposal.width ?? 0, height: 0)
        }
        let natural = naturalSize(width: proposal.width, subview: subview, cache: &cache)
        return CGSize(width: proposal.width ?? natural.width, height: natural.height * clamped)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard let subview = subviews.first else { return }
        let natural = naturalSize(width: bounds.width, subview: subview, cache: &cache)
        subview.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: natural.height)
        )
    }
}

struct BrowserEntryRow: View, @MainActor Equatable {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.browserScrolling) private var scrolling
    @State private var detailMounted = false
    let duration: Double
    let remoteDeferred: Bool
    let remoteRevision: UInt64
    let browserRevision: Int
    var searchQuery = ""
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.entry == rhs.entry && lhs.detailed == rhs.detailed &&
        lhs.active == rhs.active && lhs.isCurrent == rhs.isCurrent &&
        lhs.isQueued == rhs.isQueued && lhs.isHighlighted == rhs.isHighlighted &&
        lhs.showsRelativeFolder == rhs.showsRelativeFolder && lhs.isExpanded == rhs.isExpanded &&
        lhs.webDAVCredentials == rhs.webDAVCredentials && lhs.duration == rhs.duration &&
        lhs.remoteDeferred == rhs.remoteDeferred && lhs.remoteRevision == rhs.remoteRevision &&
        lhs.browserRevision == rhs.browserRevision && lhs.searchQuery == rhs.searchQuery &&
        lhs.savedPosition == rhs.savedPosition && lhs.isPinnedFolder == rhs.isPinnedFolder &&
        lhs.inStackedSeries == rhs.inStackedSeries && lhs.stackGroupID == rhs.stackGroupID
    }
    let model: PlayerModel
    let entry: BrowserEntry
    let detailed: Bool
    let active: Bool
    let isCurrent: Bool
    var isQueued: Bool = false
    var isHighlighted: Bool = false
    var showsRelativeFolder: Bool = true
    var isExpanded: Bool = false
    var inStackedSeries: Bool = false
    var stackGroupID: String? = nil
    var savedPosition: Double? = nil
    var isPinnedFolder: Bool = false
    let webDAVCredentials: NetworkServerCredentials?
    var onSingleClick: (() -> Void)? = nil
    let onOpen: () -> Void
    var onPlayFromBeginning: (() -> Void)? = nil
    let onPreview: () -> Void
    let onEnqueue: (Bool) -> Void
    var onPlayFolder: (() -> Void)? = nil
    var onEnqueueFolder: ((Bool) -> Void)? = nil
    var onTogglePinFolder: (() -> Void)? = nil
    var onRemoveFromQueue: (() -> Void)? = nil
    var onRename: (() -> Void)? = nil
    var onTrash: (() -> Void)? = nil

    @State private var subtitleSummary = String(localized: "Subtitles: Not checked")
    @State private var folderCount: String? = nil
    @State private var metadata = QueueMetadata()
    @State private var coverImage: NSImage? = nil
    @State private var detailArtwork: NSImage? = nil
    @State private var nfo: MediaNFOMetadata? = nil
    @State private var loadingNFO = false
    @State private var loadedKey = ""
    @State private var rowVisible = false
    @State private var hovered = false
    @State private var artworkHovered = false
    @State private var tapBounce = false
    @Environment(\.queueArtworkPressed) private var pressed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var metadataIdentity: String {
        "\(entry.id)|\(entry.modified?.timeIntervalSince1970 ?? 0)|\(entry.size ?? -1)|\(entry.nfoURL?.absoluteString ?? "")"
    }
    private var isCompressed: Bool { pressed || tapBounce }

    private func triggerTap(_ action: () -> Void) {
        if !reduceMotion && entry.folder {
            tapBounce = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(140))
                tapBounce = false
            }
        }
        action()
    }

    private var effectiveNFO: MediaNFOMetadata? {
        if let nfo { return nfo }
        let cached = MediaNFOCache.shared.lookup(entry.id)
        return cached.found ? cached.value : nil
    }

    private var displayTitle: String {
        if let info = effectiveNFO, !info.title.isEmpty {
            if !info.year.isEmpty && !info.title.contains(info.year) {
                return "\(info.title) (\(info.year))"
            }
            return info.title
        }
        return entry.name
    }

    private var rowArtworkSize: CGSize {
        guard isExpanded, let image = detailArtwork ?? coverImage else { return CGSize(width: 76, height: 44) }
        let ratio = max(0.05, image.size.width / max(1, image.size.height))
        let width = min(120, 180 * ratio)
        return CGSize(width: width, height: min(180, width / ratio))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                triggerTap(entry.folder ? onOpen : (onSingleClick ?? onOpen))
            } label: {
                HStack(spacing: 10) {
                    if detailed {
                        if entry.folder {
                            ZStack {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(LinearGradient(colors: [.primary.opacity(0.085), .primary.opacity(0.045)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                Image(systemName: isPinnedFolder ? "folder.fill.badge.plus" : "folder.fill")
                                    .font(.system(size: 18, weight: .medium))
                                    .foregroundStyle(.tint)
                            }
                            .frame(width: 76, height: 44)
                            .overlay {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(.white.opacity(0.11), lineWidth: 0.5)
                            }
                            .scaleEffect(isCompressed && !reduceMotion ? 0.94 : 1.0)
                            .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.16), value: isCompressed)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                        } else {
                            ResolvedQueueArtwork(
                                path: entry.url.isFileURL ? entry.url.path : entry.id,
                                itemID: Int64(bitPattern: UInt64(truncatingIfNeeded: entry.id.hashValue)),
                                image: isExpanded ? (detailArtwork ?? coverImage) : coverImage,
                                current: isCurrent,
                                visible: active && rowVisible && !scrolling,
                                artworkSize: rowArtworkSize, originalAspect: isExpanded,
                                preferVideoFrame: inStackedSeries && !isExpanded
                            )
                            .overlay(alignment: .bottom) {
                                if let ratio = resumeProgressRatio, !isCurrent, !isExpanded {
                                    let barWidth = max(12, rowArtworkSize.width - 10)
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.black.opacity(0.45))
                                        Capsule().fill(Color.white.opacity(0.92))
                                            .frame(width: max(4, barWidth * ratio))
                                    }
                                    .frame(width: barWidth, height: 2.5)
                                    .padding(.bottom, 4)
                                    .allowsHitTesting(false)
                                }
                            }
                            .modifier(StackArtworkMatch(id: entry.id))
                            .scaleEffect(pressed && !reduceMotion ? 0.95 : 1.0)
                            .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.16), value: pressed)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                        }
                    } else {
                        let isAudio = !entry.folder && FolderMedia.audioExtensions.contains(entry.url.pathExtension.lowercased())
                        Image(systemName: entry.folder ? "folder.fill" : (isCurrent ? "play.fill" : (isQueued ? "text.badge.checkmark" : (isAudio ? "music.note" : "play.rectangle"))))
                            .foregroundStyle(entry.folder || isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            .frame(width: 18)
                            .scaleEffect(pressed && !reduceMotion ? 0.92 : 1.0)
                            .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.14), value: pressed)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(displayTitle)
                                .lineLimit(2)
                                .fontWeight(isCurrent ? .semibold : .regular)
                                .shadow(color: .primary.opacity(hovered ? 0.35 : 0), radius: 2)
                            Spacer(minLength: 2)
                            if !entry.folder {
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                    .frame(width: 12, height: 12)
                            }
                        }
                        if !searchQuery.isEmpty { OnlineSearchHint(path: entry.url.isFileURL ? entry.url.path : entry.id, query: searchQuery) }
                        if detailed {
                            HStack(spacing: 4) {
                                if entry.folder {
                                    Text(folderCount ?? String(localized: "Folder"))
                                        .help("Media files directly inside this folder")
                                } else {
                                    if showsRelativeFolder, let rel = entry.relativeFolder, !rel.isEmpty {
                                        Image(systemName: "folder")
                                            .font(.system(size: 9))
                                        Text(rel)
                                            .lineLimit(1)
                                        Text("·")
                                    }
                                    if let rating = effectiveNFO?.rating {
                                        Text(String(format: "★ %.1f", rating))
                                            .foregroundStyle(.yellow.opacity(0.9))
                                        Text("·")
                                    }
                                    Text(durationText).monospacedDigit()
                                    if let resumeText = resumeTimeText, !isCurrent {
                                        Text("·")
                                        Text(resumeText)
                                            .monospacedDigit()
                                            .foregroundStyle(.tint)
                                    }
                                    if let sizeText {
                                        Text("·")
                                        Text(sizeText)
                                    }
                                    if isQueued && !isCurrent {
                                        Text("·")
                                        Image(systemName: "text.badge.checkmark")
                                            .font(.system(size: 9))
                                            .foregroundStyle(.tint)
                                            .help("In Play Queue")
                                    }
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        } else if !entry.folder {
                            HStack(spacing: 4) {
                                if showsRelativeFolder, let rel = entry.relativeFolder, !rel.isEmpty {
                                    Text(rel).lineLimit(1)
                                }
                                if let resumeText = resumeTimeText, !isCurrent {
                                    if showsRelativeFolder, let rel = entry.relativeFolder, !rel.isEmpty { Text("·") }
                                    Text(resumeText).monospacedDigit().foregroundStyle(.tint)
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, detailed ? 5 : 4)
                .opacity(pressed ? 0.88 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: pressed)
                .contentShape(Rectangle())
            }
            .buttonStyle(QueuePressStyle())
            .overlay(alignment: .topLeading) {
                if detailed && !entry.folder {
                    ZStack {
                        Color.clear.contentShape(Rectangle()).onTapGesture { (onSingleClick ?? onOpen)() }
                        if artworkHovered {
                            Button(action: onOpen) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .frame(width: 36, height: 36)
                                    .glassEffect(.regular.interactive(), in: Circle())
                            }
                            .buttonStyle(.plain).help("Play")
                            .accessibilityLabel("Play")
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        }
                    }
                    .frame(width: rowArtworkSize.width + 8, height: rowArtworkSize.height + 16)
                    .onHover { value in
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { artworkHovered = value }
                    }
                }
            }
            .help(entry.name)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovered)

            if !entry.folder && (isExpanded || detailMounted) {
                ExpandableDrawerLayout(progress: isExpanded ? 1.0 : 0.0) {
                    BrowserEntryDetailCard(
                        entry: entry,
                        nfo: effectiveNFO,
                        loadingNFO: loadingNFO && effectiveNFO == nil,
                        durationText: durationText,
                        sizeText: sizeText,
                        subtitleSummary: subtitleSummary,
                        onPlay: onOpen,
                        onEnqueue: onEnqueue
                    )
                    .padding(.horizontal, 4)
                    .opacity(isExpanded ? 1.0 : 0.0)
                    .offset(y: isExpanded ? 0 : -6)
                }
                .clipped()
                .allowsHitTesting(isExpanded)
                .accessibilityHidden(!isExpanded)
            }
        }
        // Keep outer padding invariant between collapsed and expanded states so the row header never jumps,
        // and never clip the outer row so the thumbnail glow radiates freely.
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(
                    isHighlighted
                        ? Color.accentColor.opacity(0.14)
                        : (isCurrent ? Color.accentColor.opacity(0.09) : (isExpanded ? Color.primary.opacity(0.06) : (hovered ? Color.primary.opacity(0.035) : Color.clear)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isHighlighted
                                ? Color.accentColor.opacity(0.45)
                                : (isCurrent ? Color.accentColor.opacity(0.28) : (isExpanded ? Color.primary.opacity(0.08) : Color.clear)),
                            lineWidth: isHighlighted ? 1.0 : 0.5
                        )
                )
                .overlay(alignment: .leading) {
                    if isCurrent {
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: 2.5)
                            .padding(.vertical, 8)
                            .padding(.leading, 2)
                    }
                }
        )
        .animation(reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.04), value: isExpanded)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: isHighlighted)
        .task(id: isExpanded) {
            if isExpanded { detailMounted = true; return }
            // Keep the outgoing content only for the collapse animation.
            if !reduceMotion {
                do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            detailMounted = false
        }
        .task(id: "\(metadataIdentity)|\(active && rowVisible && !scrolling)|\(isExpanded)|\(metadata.subtitleCount ?? -1)") {
            guard active, !scrolling, rowVisible || isExpanded else { return }
            if !entry.url.isFileURL {
                if let count = metadata.subtitleCount {
                    subtitleSummary = String(localized: "Embedded subtitles: \(count) · External: Not checked")
                }
                return
            }
            if entry.folder {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                folderCount = await BrowserFolderSummary.shared.count(entry.url)
            } else if isExpanded {
                let url = entry.url
                let sidecars = await Task.detached(priority: .utility) { FolderMedia.matchingSubtitles(for: url).all.count }.value
                guard !Task.isCancelled else { return }
                let asset = AVURLAsset(url: url)
                let unsupported = ["mkv", "webm", "avi", "ts", "m2ts"].contains(url.pathExtension.lowercased())
                let tracks = unsupported ? nil : try? await asset.loadTracks(withMediaType: .subtitle)
                guard !Task.isCancelled else { return }
                if let embedded = metadata.subtitleCount {
                    subtitleSummary = String(localized: "Embedded subtitles: \(embedded) · External: \(sidecars)")
                } else if let tracks {
                    subtitleSummary = String(localized: "Embedded subtitles: \(tracks.count) · External: \(sidecars)")
                } else {
                    subtitleSummary = String(localized: "External subtitles: \(sidecars) · Embedded: Not checked")
                }
            }
        }
        .task(id: "poster|\(metadataIdentity)|\(active && isExpanded && !scrolling)") {
            guard active, isExpanded, entry.url.isFileURL else { detailArtwork = nil; return }
            guard !scrolling else { return }
            let path = entry.url.path
            let image = await Task.detached(priority: .utility) { QueueMetadataCache.detailArtwork(path) }.value
            guard !Task.isCancelled else { return }
            detailArtwork = image
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaNFODidChange)) { note in
            handleBrowserNFODidChange(note)
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaCoverDidChange)) { note in
            handleBrowserCoverDidChange(note)
        }
        .contextMenu {
            if let onRename { Button("Rename…", action: onRename) }
            if let onTrash { Button("Move to Trash", role: .destructive, action: onTrash) }
            if entry.folder {
                Button(action: onOpen) {
                    Label("Open Folder", systemImage: "folder")
                }
                if let onPlayFolder {
                    Button(action: onPlayFolder) {
                        Label("Play Folder", systemImage: "play.fill")
                    }
                }
                if let onEnqueueFolder {
                    Divider()
                    Button { onEnqueueFolder(true) } label: {
                        Label("Play Next", systemImage: "text.insert")
                    }
                    Button { onEnqueueFolder(false) } label: {
                        Label("Add Folder to Queue", systemImage: "plus")
                    }
                }
                if let onTogglePinFolder {
                    Divider()
                    Button(action: onTogglePinFolder) {
                        Label(isPinnedFolder ? "Unpin Folder" : "Pin Folder", systemImage: isPinnedFolder ? "pin.slash" : "pin")
                    }
                }
                if entry.webDAVItem == nil && entry.url.isFileURL {
                    Divider()
                    Button { model.showInFinder(path: entry.url.path) } label: {
                        Label("Show in Finder", systemImage: "folder.badge.gearshape")
                    }
                }
            } else {
                Button(action: onOpen) {
                    Label(savedPosition != nil ? "Resume Playback" : "Play", systemImage: "play.fill")
                }
                if savedPosition != nil, let onPlayFromBeginning {
                    Button(action: onPlayFromBeginning) {
                        Label("Play from Beginning", systemImage: "backward.end.fill")
                    }
                }
                if let onSingleClick {
                    Button(action: onSingleClick) {
                        Label(isExpanded ? "Hide Details" : "Show Details", systemImage: "info.circle")
                    }
                }
                Divider()
                Button { onEnqueue(true) } label: {
                    Label("Play Next", systemImage: "text.insert")
                }
                Button { onEnqueue(false) } label: {
                    Label("Add to Play Queue", systemImage: "plus")
                }
                if isQueued && !isCurrent, let onRemoveFromQueue {
                    Button(action: onRemoveFromQueue) {
                        Label("Remove from Queue", systemImage: "minus.circle")
                    }
                }
                if entry.webDAVItem == nil && entry.url.isFileURL {
                    Divider()
                    Button("Quick Look", systemImage: "eye", action: onPreview)
                    ShareLink(item: entry.url, preview: SharePreview(entry.name)) {
                        Label("Share File…", systemImage: "square.and.arrow.up")
                    }
                    Button { model.showInFinder(path: entry.url.path) } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                }
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { rowVisible = $0 }
        .onDisappear { rowVisible = false }
        .task(id: "\(metadataIdentity)|\(isExpanded)|\(active && rowVisible && !scrolling)") {
            await loadBrowserRowNFO()
        }
        .task(id: "\(metadataIdentity)|\(detailed)|\(isExpanded)|\(active && rowVisible && !scrolling)|\(remoteDeferred)|\(remoteRevision)") {
            await loadRowMetadata()
        }
    }

    private func handleBrowserNFODidChange(_ note: Notification) {
        guard let changedPath = note.object as? String,
              changedPath == entry.id || changedPath == entry.url.path else { return }
        let cached = MediaNFOCache.shared.lookup(entry.id)
        if cached.found { nfo = cached.value }
    }

    private func handleBrowserCoverDidChange(_ note: Notification) {
        guard let changedPath = note.object as? String else { return }
        let isMatch = changedPath == entry.id ||
            changedPath == entry.url.path ||
            URL(fileURLWithPath: changedPath).standardizedFileURL == entry.url.standardizedFileURL
        guard isMatch else { return }
        let thumbKey = inStackedSeries ? "\(entry.id)#frame" : entry.id
        if let cached = ThumbnailImageCache.shared.lookup(thumbKey), let img = cached.image {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                coverImage = img
            }
        }
        if isExpanded, entry.url.isFileURL {
            let path = entry.url.path
            Task {
                let updatedPoster = await Task.detached(priority: .userInitiated) { QueueMetadataCache.detailArtwork(path) }.value
                await MainActor.run {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                        detailArtwork = updatedPoster
                    }
                }
            }
        }
    }

    private func loadBrowserRowNFO() async {
        guard !entry.folder, active, !scrolling, (rowVisible || isExpanded) else { return }
        let cached = MediaNFOCache.shared.lookup(entry.id)
        if cached.found {
            if nfo != cached.value { nfo = cached.value }
            loadingNFO = false
            return
        }
        if nfo == nil {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            loadingNFO = true
            let loaded = await MediaNFOCache.shared.metadata(
                for: entry.id,
                localMediaURL: entry.url.isFileURL ? entry.url : nil,
                nfoURL: entry.nfoURL,
                isFolder: entry.folder,
                credentials: webDAVCredentials
            )
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.04)) {
                nfo = loaded
                loadingNFO = false
            }
        }
    }

    private func loadRowMetadata() async {
            guard !entry.folder else { return }
            let wantsCover = detailed || isExpanded
            let preferFrame = inStackedSeries && !isExpanded
            let thumbKey = preferFrame ? "\(entry.id)#frame" : entry.id
            let targetKey = "\(metadataIdentity)|frame=\(preferFrame)"
            if loadedKey != targetKey {
                loadedKey = targetKey
                let cachedNFO = MediaNFOCache.shared.lookup(entry.id)
                nfo = cachedNFO.found ? cachedNFO.value : nil
                if let cached = ThumbnailImageCache.shared.lookup(thumbKey) {
                    metadata = QueueMetadata(duration: cached.duration ?? entry.cachedDuration, size: cached.size ?? entry.size)
                    coverImage = detailed ? cached.image : nil
                } else {
                    metadata = QueueMetadata(duration: entry.cachedDuration, size: entry.size)
                    coverImage = nil
                }
            } else if !wantsCover && coverImage != nil {
                coverImage = nil
            } else if detailed && coverImage == nil, let cached = ThumbnailImageCache.shared.lookup(thumbKey), let img = cached.image {
                coverImage = img
            }
            let wantsMetadata = detailed || isExpanded
            if metadata.duration != nil && (!wantsCover || coverImage != nil) && (!isExpanded || metadata.subtitleCount != nil) { return }
            guard wantsMetadata, active, !scrolling, (rowVisible || isExpanded) else { return }
            // Visibility tasks are cancelled as rows leave the viewport. Avoid starting
            // disk probes and decoder jobs for rows merely crossed during a fast scroll.
            do { try await Task.sleep(for: .milliseconds(isExpanded ? 0 : 120)) } catch { return }
            let result: QueueMetadata
            if let davItem = entry.webDAVItem, let creds = webDAVCredentials {
                let remoteEntry = RemoteQueueEntry(
                    key: "browser-dav://" + davItem.id,
                    item: davItem,
                    origin: .webDAV(creds)
                )
                result = await model.remoteMetadata.read(
                    remoteEntry,
                    cover: wantsCover,
                    allowLoad: !model.remoteMetadataDeferred,
                    priorityRevision: model.metadataPriorityRevision
                )
            } else if entry.url.isFileURL {
                result = await QueueMetadataCache.shared.read(entry.url.path, cover: wantsCover, priority: isExpanded ? .detail : .visible, preferFrameThumbnail: preferFrame, stackGroupID: inStackedSeries ? stackGroupID : nil)
            } else {
                return
            }
            guard !Task.isCancelled else { return }
            let nextCover = result.cover ?? metadata.cover
            var decodedImage: NSImage? = coverImage
            if wantsCover, decodedImage == nil, let data = nextCover {
                decodedImage = await ThumbnailDecoder.shared.decode(data, maxPixels: 512, pixelSize: CGSize(width: rowArtworkSize.width * displayScale, height: rowArtworkSize.height * displayScale), priority: isExpanded ? .detail : .visible)
            }
            guard !Task.isCancelled else { return }
            let updatedDuration: Double? = result.duration ?? metadata.duration
            let cachedSize: Int64? = metadata.size ?? entry.size
            let updatedSize: Int64? = result.size ?? cachedSize
            metadata = QueueMetadata(duration: updatedDuration, size: updatedSize, cover: nextCover, subtitleCount: result.subtitleCount ?? metadata.subtitleCount)
            ThumbnailImageCache.shared.store(key: thumbKey, image: decodedImage, duration: metadata.duration, size: metadata.size)
            if entry.url.isFileURL, let probedDur = result.duration, probedDur.isFinite, probedDur > 0 {
                let entryID = entry.id
                let fileSize = updatedSize
                Task.detached(priority: .utility) {
                    await MediaLibraryFTSIndex.shared.updateDisplayMetadata(
                        entryID: entryID,
                        duration: probedDur,
                        fileSize: fileSize
                    )
                }
            }
            if wantsCover, coverImage !== decodedImage {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    coverImage = decodedImage
                }
            }
    }

    private var sizeText: String? {
        guard let bytes = metadata.size ?? entry.size else { return nil }
        return SharedByteCountFormatter.format(bytes)
    }

    private var effectiveDuration: Double? {
        let value = (isCurrent && duration > 0) ? duration : (metadata.duration ?? entry.cachedDuration)
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    private var effectiveSavedPosition: Double? {
        savedPosition ?? entry.cachedResumePos
    }

    private var resumeProgressRatio: CGFloat? {
        guard let pos = effectiveSavedPosition, pos > 5, let total = effectiveDuration, total > 10 else { return nil }
        let ratio = pos / total
        guard ratio > 0.01 && ratio < 0.98 else { return nil }
        return CGFloat(ratio)
    }

    private var resumeTimeText: String? {
        guard let pos = effectiveSavedPosition, pos > 5 else { return nil }
        let s = Int(min(pos, Double(Int32.max)))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    private var durationText: String {
        guard let value = (isCurrent && duration > 0) ? duration : (metadata.duration ?? entry.cachedDuration),
              value.isFinite, value >= 0 else { return "N/A" }
        let seconds = Int(min(value, Double(Int32.max)))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Poster wall grid card for LocalMediaBrowser when viewMode == "grid".
struct BrowserPosterCard: View, @MainActor Equatable {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.browserScrolling) private var scrolling
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let model: PlayerModel
    let entry: BrowserEntry
    let active: Bool
    let isCurrent: Bool
    var isQueued: Bool = false
    var isHighlighted: Bool = false
    var savedPosition: Double? = nil
    var duration: Double = 0
    var isPinnedFolder: Bool = false
    let webDAVCredentials: NetworkServerCredentials?
    let remoteDeferred: Bool
    let remoteRevision: UInt64
    let onOpen: () -> Void
    var onPlayFromBeginning: (() -> Void)? = nil
    let onPreview: () -> Void
    let onEnqueue: (Bool) -> Void
    var onPlayFolder: (() -> Void)? = nil
    var onEnqueueFolder: ((Bool) -> Void)? = nil
    var onTogglePinFolder: (() -> Void)? = nil
    var onRemoveFromQueue: (() -> Void)? = nil
    var onRename: (() -> Void)? = nil
    var onTrash: (() -> Void)? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.entry == rhs.entry && lhs.active == rhs.active &&
        lhs.isCurrent == rhs.isCurrent && lhs.isQueued == rhs.isQueued &&
        lhs.isHighlighted == rhs.isHighlighted && lhs.savedPosition == rhs.savedPosition &&
        lhs.duration == rhs.duration && lhs.isPinnedFolder == rhs.isPinnedFolder &&
        lhs.webDAVCredentials == rhs.webDAVCredentials && lhs.remoteDeferred == rhs.remoteDeferred &&
        lhs.remoteRevision == rhs.remoteRevision
    }

    @State private var metadata = QueueMetadata()
    @State private var coverImage: NSImage? = nil
    @State private var nfo: MediaNFOMetadata? = nil
    @State private var folderCount: String? = nil
    @State private var visible = false
    @State private var hovered = false
    @State private var loadedKey = ""

    private var metadataIdentity: String {
        "\(entry.id)|\(entry.modified?.timeIntervalSince1970 ?? 0)|\(entry.size ?? -1)|\(entry.nfoURL?.absoluteString ?? "")"
    }

    private var effectiveNFO: MediaNFOMetadata? {
        if let nfo { return nfo }
        let cached = MediaNFOCache.shared.lookup(entry.id)
        return cached.found ? cached.value : nil
    }

    private var displayTitle: String {
        if let info = effectiveNFO, !info.title.isEmpty { return info.title }
        return entry.url.deletingPathExtension().lastPathComponent
    }

    private var badgeTag: String? {
        guard !entry.folder else { return nil }
        if let cached = entry.cachedHDRBadge, !cached.isEmpty { return cached }
        let hay = entry.name.lowercased()
        if hay.contains("dovi") || hay.contains("dolby") || hay.contains(".dv.") { return "DV" }
        if hay.contains("hdr") || hay.contains("hlg") || hay.contains("pq10") { return "HDR" }
        if hay.contains("2160p") || hay.contains("4k") || hay.contains("uhd") { return "4K" }
        return nil
    }

    private var effectiveDuration: Double? {
        let value = (isCurrent && duration > 0) ? duration : (metadata.duration ?? entry.cachedDuration)
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    private var durationText: String? {
        guard let value = effectiveDuration else { return nil }
        let s = Int(min(value, Double(Int32.max)))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    private var resumeRatio: CGFloat? {
        guard let pos = savedPosition ?? entry.cachedResumePos, pos > 5, let total = effectiveDuration, total > 10 else { return nil }
        let ratio = pos / total
        guard ratio > 0.01 && ratio < 0.98 else { return nil }
        return CGFloat(ratio)
    }

    private var subtitleLine: String {
        if entry.folder {
            return folderCount ?? String(localized: "Folder")
        }
        var parts: [String] = []
        if let year = effectiveNFO?.year, !year.isEmpty { parts.append(year) }
        if let bytes = metadata.size ?? entry.size { parts.append(SharedByteCountFormatter.format(bytes)) }
        if parts.isEmpty { parts.append(entry.url.pathExtension.uppercased()) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(
                        colors: [.primary.opacity(0.09), .primary.opacity(0.045)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .aspectRatio(entry.folder ? 4.0 / 3.0 : 2.0 / 3.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .overlay {
                        if entry.folder {
                            VStack(spacing: 6) {
                                Image(systemName: isPinnedFolder ? "folder.fill.badge.plus" : "folder.fill")
                                    .font(.system(size: 32, weight: .medium))
                                    .foregroundStyle(.tint)
                                if let folderCount {
                                    Text(folderCount)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(8)
                        } else if let coverImage {
                            Image(nsImage: coverImage)
                                .resizable()
                                .scaledToFill()
                        } else {
                            let isAudio = FolderMedia.audioExtensions.contains(entry.url.pathExtension.lowercased())
                            Image(systemName: isAudio ? "music.note" : "film")
                                .font(.system(size: 26, weight: .regular))
                                .foregroundStyle(.secondary.opacity(0.65))
                        }
                    }
                    .overlay {
                        // Hover play scrim for media items
                        if !entry.folder && hovered {
                            ZStack {
                                Color.black.opacity(0.22)
                                Image(systemName: "play.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 38, height: 38)
                                    .glassEffect(.regular.interactive(), in: Circle())
                            }
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                        }
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        if isCurrent {
                            Label("Playing", systemImage: "play.fill")
                                .labelStyle(.iconOnly)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(Color.accentColor, in: Capsule())
                                .padding(6)
                        } else if let tag = badgeTag {
                            Text(tag)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .padding(6)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let rating = effectiveNFO?.rating {
                            HStack(spacing: 2) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 8))
                                    .foregroundStyle(.yellow)
                                Text(String(format: "%.1f", rating))
                                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2.5)
                            .background(.black.opacity(0.64), in: Capsule())
                            .padding(6)
                        }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if !entry.folder, let durationText {
                            Text(durationText)
                                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .padding(6)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let ratio = resumeRatio, !isCurrent {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(.black.opacity(0.45))
                                    Capsule().fill(Color.accentColor)
                                        .frame(width: max(6, geo.size.width * ratio))
                                }
                            }
                            .frame(height: 3)
                            .padding(.horizontal, 6)
                            .padding(.bottom, 4)
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isHighlighted ? Color.accentColor.opacity(0.85) : (isCurrent ? Color.accentColor.opacity(0.65) : Color.primary.opacity(hovered ? 0.22 : 0.10)),
                                lineWidth: (isHighlighted || isCurrent) ? 1.5 : 0.5
                            )
                    }
                    .shadow(color: .black.opacity(hovered ? 0.22 : 0.08), radius: hovered ? 8 : 3, y: hovered ? 3 : 1)
                    .scaleEffect(hovered && !reduceMotion ? 1.015 : 1.0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovered)

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.caption.weight(isCurrent ? .semibold : .medium))
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(subtitleLine)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 2)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .zIndex(hovered ? 1 : 0)
        .help(entry.name)
        .onHover { hovered = $0 }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .onDisappear { visible = false }
        .task(id: "\(metadataIdentity)|\(active && visible && !scrolling)|\(remoteDeferred)|\(remoteRevision)") {
            await loadPosterCard()
        }
        .contextMenu {
            if let onRename { Button("Rename…", action: onRename) }
            if let onTrash { Button("Move to Trash", role: .destructive, action: onTrash) }
            if entry.folder {
                Button(action: onOpen) { Label("Open Folder", systemImage: "folder") }
                if let onPlayFolder { Button(action: onPlayFolder) { Label("Play Folder", systemImage: "play.fill") } }
                if let onEnqueueFolder {
                    Divider()
                    Button { onEnqueueFolder(true) } label: { Label("Play Next", systemImage: "text.insert") }
                    Button { onEnqueueFolder(false) } label: { Label("Add Folder to Queue", systemImage: "plus") }
                }
                if let onTogglePinFolder {
                    Divider()
                    Button(action: onTogglePinFolder) { Label(isPinnedFolder ? "Unpin Folder" : "Pin Folder", systemImage: isPinnedFolder ? "pin.slash" : "pin") }
                }
                if entry.webDAVItem == nil && entry.url.isFileURL {
                    Divider()
                    Button { model.showInFinder(path: entry.url.path) } label: { Label("Show in Finder", systemImage: "folder.badge.gearshape") }
                }
            } else {
                Button(action: onOpen) { Label(savedPosition != nil ? "Resume Playback" : "Play", systemImage: "play.fill") }
                if savedPosition != nil, let onPlayFromBeginning {
                    Button(action: onPlayFromBeginning) { Label("Play from Beginning", systemImage: "backward.end.fill") }
                }
                Divider()
                Button { onEnqueue(true) } label: { Label("Play Next", systemImage: "text.insert") }
                Button { onEnqueue(false) } label: { Label("Add to Play Queue", systemImage: "plus") }
                if isQueued && !isCurrent, let onRemoveFromQueue {
                    Button(action: onRemoveFromQueue) { Label("Remove from Queue", systemImage: "minus.circle") }
                }
                if entry.webDAVItem == nil && entry.url.isFileURL {
                    Divider()
                    Button("Quick Look", systemImage: "eye", action: onPreview)
                    ShareLink(item: entry.url, preview: SharePreview(entry.name)) {
                        Label("Share File…", systemImage: "square.and.arrow.up")
                    }
                    Button { model.showInFinder(path: entry.url.path) } label: { Label("Show in Finder", systemImage: "folder") }
                }
            }
        }
    }

    private func loadPosterCard() async {
        guard active, visible, !scrolling else { return }
        if entry.folder {
            if entry.url.isFileURL, folderCount == nil {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                folderCount = await BrowserFolderSummary.shared.count(entry.url)
            }
            return
        }
        let targetKey = metadataIdentity
        if loadedKey != targetKey {
            loadedKey = targetKey
            let cachedNFO = MediaNFOCache.shared.lookup(entry.id)
            nfo = cachedNFO.found ? cachedNFO.value : nil
            if let cached = ThumbnailImageCache.shared.lookup(entry.id) {
                metadata = QueueMetadata(duration: cached.duration ?? entry.cachedDuration, size: cached.size ?? entry.size)
                coverImage = cached.image
            } else {
                metadata = QueueMetadata(duration: entry.cachedDuration, size: entry.size)
                coverImage = nil
            }
        }
        if nfo == nil {
            let loadedNFO = await MediaNFOCache.shared.metadata(
                for: entry.id,
                localMediaURL: entry.url.isFileURL ? entry.url : nil,
                nfoURL: entry.nfoURL,
                isFolder: false,
                credentials: webDAVCredentials
            )
            if !Task.isCancelled { nfo = loadedNFO }
        }
        if coverImage != nil && metadata.duration != nil { return }
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        guard !Task.isCancelled else { return }
        let result: QueueMetadata
        if let davItem = entry.webDAVItem, let creds = webDAVCredentials {
            let remoteEntry = RemoteQueueEntry(key: "browser-dav://" + davItem.id, item: davItem, origin: .webDAV(creds))
            result = await model.remoteMetadata.read(
                remoteEntry,
                cover: true,
                allowLoad: !remoteDeferred,
                priorityRevision: remoteRevision
            )
        } else if entry.url.isFileURL {
            result = await QueueMetadataCache.shared.read(entry.url.path, cover: true, priority: .visible)
        } else {
            return
        }
        guard !Task.isCancelled else { return }
        var decoded = coverImage
        if decoded == nil, let data = result.cover {
            decoded = await ThumbnailDecoder.shared.decode(
                data,
                maxPixels: 640,
                pixelSize: CGSize(width: 200 * displayScale, height: 300 * displayScale),
                priority: .visible
            )
        }
        guard !Task.isCancelled else { return }
        metadata = QueueMetadata(
            duration: result.duration ?? metadata.duration,
            size: result.size ?? metadata.size ?? entry.size,
            cover: result.cover ?? metadata.cover,
            subtitleCount: result.subtitleCount ?? metadata.subtitleCount
        )
        ThumbnailImageCache.shared.store(key: entry.id, image: decoded, duration: metadata.duration, size: metadata.size)
        if entry.url.isFileURL, let probedDur = result.duration, probedDur.isFinite, probedDur > 0 {
            let entryID = entry.id
            let badge = badgeTag
            let fileSize = metadata.size
            Task.detached(priority: .utility) {
                await MediaLibraryFTSIndex.shared.updateDisplayMetadata(
                    entryID: entryID,
                    duration: probedDur,
                    hdrBadge: badge,
                    fileSize: fileSize
                )
            }
        }
        if coverImage !== decoded {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                coverImage = decoded
            }
        }
    }
}

/// Sidebar file browser supporting both Local Folders and WebDAV servers, with Compact List, Thumbnail, and Poster Wall Grid view modes, plus recursive NFO Tag Capsule filtering.
