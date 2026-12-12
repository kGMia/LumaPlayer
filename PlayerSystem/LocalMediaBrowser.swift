// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation
import QuickLook

struct LocalMediaBrowser: View {
    @ObservedObject private var onlineLibrary = OnlineMovieLibrary.shared
    let model: PlayerModel
    @StateObject private var observation = SidebarModelObservation()
    var active: Bool
    private let servers = NetworkServerStore.shared
    private let savedMediaServers = MediaServerStore.shared
    @State private var mediaServerStore = MediaServerSidebarStore()
    @AppStorage("fileBrowserDetailed") private var detailedView = true
    @AppStorage("browserViewMode") private var viewMode = "list"
    @State private var selectedServerID: UUID? = nil // nil == Local Files
    @State private var directory: URL? = nil
    @State private var davFolder: URL? = nil
    @State private var davRootPath = "/"
    @State private var davCredentials: NetworkServerCredentials? = nil
    @State private var entries: [BrowserEntry] = []
    @State private var secondLevelMediaEntries: [BrowserEntry] = []
    @State private var subtreeMediaEntries: [BrowserEntry] = []
    @State private var availableTags: [BrowserTagSummary] = []
    @State private var entryTagsByID: [String: Set<String>] = [:]
    @State private var entrySearchIndexByID: [String: String] = [:]
    @State private var onlineSearchLoading = false
    @State private var onlineSearchIndex: [String: String] = [:]
    @State private var onlineSearchRevision: UInt64 = 0
    @State private var onlinePoolRevision = 0
    @State private var indexedPoolRevision = -1
    @State private var selectedTags: Set<String> = []
    @State private var expandedEntryID: String? = nil
    @State private var query = ""
    @State private var settledQuery = ""
    @State private var globalSearchScope = false
    @State private var globalSearchHits: [MediaLibraryFTSIndex.GlobalSearchHit] = []
    @State private var remoteContinueWatching: [MediaLibraryFTSIndex.GlobalSearchHit] = []
    @State private var pendingSearchQuery: String? = nil
    @State private var pendingRevealEntryID: String? = nil
    @State private var highlightedEntryID: String? = nil
    @State private var highlightDismissTask: Task<Void, Never>? = nil
    @State private var showSearch = false
    @State private var failure = ""
    @State private var loading = false
    @State private var reloadToken = UUID()
    @State private var directoryWatcher = BrowserDirectoryWatcher()
    @State private var directoryRefreshPending = false
    @State private var loadedLocation = ""
    @State private var refreshing = false
    @AppStorage("browserSort") private var sortOrder = "name"
    @AppStorage("browserStackEpisodes") private var stackEpisodes = false
    @AppStorage("browserExpandSubfolders") private var expandSubfolders = false
    @AppStorage("browserHideEmptyFolders") private var hideEmptyFolders = true
    @State private var displayedStacks: [BrowserStack] = []
    @State private var displayedSections: [BrowserMediaSection] = []
    @State private var quickLookURL: URL?
    @State private var browserScrolling = false
    @State private var expandedStacks: Set<String> = []
    @State private var collapsedSections: Set<String> = []
    @State private var editingFile: URL? = nil
    @State private var newFilename = ""
    @State private var trashFile: URL? = nil
    @State private var fileBusy = false
    @State private var tagRefresh = 0
    @State private var displayedEntries: [BrowserEntry] = []
    @State private var browserRevision = 0
    @State private var historyBack: [BrowserLocation] = []
    @State private var historyForward: [BrowserLocation] = []
    @State private var folderReturnAnchorByLocation: [BrowserLocation: String] = [:]
    @State private var pendingReturnScrollID: String? = nil
    @State private var pendingReturnFolderURL: URL? = nil
    @State private var pinnedFolders: [String] = UserDefaults.standard.stringArray(forKey: "browserPinnedFolders") ?? []
    @State private var mediaTypeFilter = "all" // "all", "video", "audio"
    @State private var showMediaServerSheet = false
    @State private var showSMBConnectAlert = false
    @State private var smbAddress = "smb://"
    @State private var mountedNetworkVolumes: [MountedNetworkVolume] = MountedNetworkVolume.discover()
    @State private var smbDiscovery = LocalSMBDiscovery()
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum BrowserLocation: Equatable, Hashable {
        case local(URL)
        case webDAV(UUID, URL)
    }

    private var currentLocation: BrowserLocation? {
        if let id = selectedServerID, let davFolder {
            return .webDAV(id, davFolder)
        }
        if let directory {
            return .local(directory.standardizedFileURL)
        }
        return nil
    }

    private var isCurrentFolderPinned: Bool {
        guard !isWebDAV, let path = directory?.standardizedFileURL.path else { return false }
        return pinnedFolders.contains(path)
    }

    private func isFolderPinned(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return pinnedFolders.contains(url.standardizedFileURL.path)
    }

    private func togglePinFolder(_ url: URL) {
        guard url.isFileURL else { return }
        let path = url.standardizedFileURL.path
        if let idx = pinnedFolders.firstIndex(of: path) {
            pinnedFolders.remove(at: idx)
        } else {
            pinnedFolders.insert(path, at: 0)
            if pinnedFolders.count > 12 { pinnedFolders = Array(pinnedFolders.prefix(12)) }
        }
        UserDefaults.standard.set(pinnedFolders, forKey: "browserPinnedFolders")
    }

    private func togglePinCurrentFolder() {
        guard !isWebDAV, let directory else { return }
        togglePinFolder(directory)
    }

    private var hasMixedMediaTypes: Bool {
        let pool = entries + secondLevelMediaEntries
        var hasAudio = false
        var hasVideo = false
        for item in pool where !item.folder {
            if FolderMedia.audioExtensions.contains(item.url.pathExtension.lowercased()) {
                hasAudio = true
            } else {
                hasVideo = true
            }
            if hasAudio && hasVideo { return true }
        }
        return false
    }

    private func navigate(to target: BrowserLocation, recordHistory: Bool = true, restoreReturnAnchor: Bool = false, departingFolderURL: URL? = nil) {
        if recordHistory, let current = currentLocation, current != target {
            if historyBack.last != current {
                historyBack.append(current)
                if historyBack.count > 30 { historyBack.removeFirst() }
            }
            historyForward.removeAll()
        }
        if restoreReturnAnchor {
            pendingReturnScrollID = folderReturnAnchorByLocation[target]
            pendingReturnFolderURL = departingFolderURL
        } else {
            pendingReturnScrollID = nil
            pendingReturnFolderURL = nil
        }
        let activeKeys = Set(displayedEntries.map(\.url.path))
        ThumbnailImageCache.shared.pruneKeeping(keys: activeKeys)
        switch target {
        case .local(let url):
            selectedServerID = nil
            directory = url
        case .webDAV(let serverID, let url):
            if selectedServerID != serverID {
                selectWebDAVServer(serverID, initialFolder: url)
            } else {
                davFolder = url
            }
        }
    }

    private func goBack() {
        guard let previous = historyBack.popLast() else { return }
        let departingURL: URL?
        if let current = currentLocation {
            historyForward.append(current)
            if historyForward.count > 30 { historyForward.removeFirst() }
            switch current {
            case .local(let u): departingURL = u
            case .webDAV(_, let u): departingURL = u
            }
        } else {
            departingURL = nil
        }
        query = ""
        navigate(to: previous, recordHistory: false, restoreReturnAnchor: true, departingFolderURL: departingURL)
    }

    private func goForward() {
        guard let next = historyForward.popLast() else { return }
        if let current = currentLocation {
            historyBack.append(current)
            if historyBack.count > 30 { historyBack.removeFirst() }
        }
        query = ""
        navigate(to: next, recordHistory: false)
    }

    private func formatResumeTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private func refreshDisplayedEntries() {
        // Coalesce changes into a cancellable SwiftUI task; never sort in body.
        browserRevision &+= 1
    }

    private var activeMediaMetadataText: (path: String, text: String)? {
        guard !model.path.isEmpty, let raw = model.snapshot["metadata"] as? [String: String], !raw.isEmpty else { return nil }
        return (model.path, raw.values.joined(separator: "\n"))
    }

    private func updateDisplayedEntries() async {
        guard active else { return }
        let entries = entries
        let secondLevel = secondLevelMediaEntries
        let subtree = subtreeMediaEntries
        let tags = entryTagsByID
        var searchIndex = entrySearchIndexByID
        if !settledQuery.isEmpty, onlineLibrary.enabled,
           onlineSearchRevision == onlineLibrary.searchRevision, indexedPoolRevision == onlinePoolRevision {
            let pool = entries + secondLevel + subtree
            let online = onlineSearchIndex
            var indexedIDs: Set<String> = []
            for entry in pool {
                guard indexedIDs.insert(entry.id).inserted, let text = online[entry.url.path] else { continue }
                let local = searchIndex[entry.id] ?? MediaNFOCache.shared.lookup(entry.id).value?.searchableText ?? ""
                searchIndex[entry.id] = local + "\n" + text
            }
        }
        let combinedSearchIndex = searchIndex
        let activeMeta = activeMediaMetadataText
        let selection = selectedTags
        let query = settledQuery
        let order = sortOrder
        let stacking = stackEpisodes
        let expandSubs = expandSubfolders
        let typeFilter = mediaTypeFilter
        let rootFolderTitle = currentTitle
        var onlineYears: [String: Int] = [:]
        if (order == "year-new" || order == "year-old") && onlineLibrary.enabled {
            for entry in entries + secondLevel + subtree where !entry.folder && entry.url.isFileURL {
                if onlineYears[entry.id] == nil,
                   let movie = onlineLibrary.movie(for: entry.url.path),
                   let year = Int(movie.year), (1900...2099).contains(year) {
                    onlineYears[entry.id] = year
                }
            }
        }
        let resolvedOnlineYears = onlineYears
        let ftsMatches: Set<String> = (!isWebDAV && !query.isEmpty && directory != nil)
            ? await MediaLibraryFTSIndex.shared.search(dirPath: directory!.path, query: query)
            : []

        let work = Task.detached(priority: .userInitiated) { () -> ([BrowserEntry], [BrowserStack], [BrowserMediaSection])? in
            let metadataSortMap: [String: MetadataSortKey]
            if order == "rating-high" || order == "year-new" || order == "year-old" {
                metadataSortMap = Self.buildMetadataSortMap(entries + secondLevel + subtree, onlineYears: resolvedOnlineYears)
            } else {
                metadataSortMap = [:]
            }
            if expandSubs && !secondLevel.isEmpty {
                return Self.buildExpandedSubfolderSections(
                    rootEntries: entries,
                    secondLevelEntries: secondLevel,
                    subtree: subtree,
                    tags: tags,
                    searchIndex: combinedSearchIndex,
                    ftsMatches: ftsMatches,
                    activeMetadata: activeMeta,
                    metadataSortMap: metadataSortMap,
                    selection: selection,
                    query: query,
                    order: order,
                    mediaType: typeFilter,
                    stacking: stacking,
                    rootFolderTitle: rootFolderTitle
                )
            } else {
                guard let result = Self.filterEntries(
                    entries,
                    subtree: subtree,
                    tags: tags,
                    searchIndex: combinedSearchIndex,
                    ftsMatches: ftsMatches,
                    activeMetadata: activeMeta,
                    metadataSortMap: metadataSortMap,
                    selection: selection,
                    query: query,
                    order: order,
                    mediaType: typeFilter
                ) else { return nil }
                let stacks = BrowserStack.build(result, enabled: stacking)
                let section = BrowserMediaSection(
                    id: "root",
                    folderName: nil,
                    folderEntry: nil,
                    stacks: stacks,
                    mediaEntries: result.filter { !$0.folder }
                )
                return (result, stacks, result.isEmpty ? [] : [section])
            }
        }
        let result = await withTaskCancellationHandler { await work.value }
            onCancel: { work.cancel() }
        guard !Task.isCancelled, let result else { return }
        if displayedEntries != result.0 { displayedEntries = result.0 }
        if displayedStacks != result.1 { displayedStacks = result.1 }
        if displayedSections != result.2 { displayedSections = result.2 }
        let validStackIDs = Set(result.2.flatMap { $0.stacks.map(\.id) })
        expandedStacks.formIntersection(validStackIDs)
    }

    private func editFile(_ url: URL, trash: Bool) {
        guard !fileBusy else { return }
        // Playing and queued paths remain stable; explicit queue edits are separate.
        guard !model.queue.contains(where: { $0.filename == url.path || $0.filename.hasPrefix(url.path + "/") }) else {
            failure = String(localized: "Remove this file or folder's media from the play queue before editing it.")
            return
        }
        let name = newFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trash || (!name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains(":")) else {
            failure = String(localized: "Enter a valid filename."); return
        }
        fileBusy = true
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    if trash { try FileManager.default.trashItem(at: url, resultingItemURL: nil) }
                    else { try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent(name)) }
                }.value
                let affected = (entries + secondLevelMediaEntries + subtreeMediaEntries).filter {
                    $0.url.path == url.path || $0.url.path.hasPrefix(url.path + "/")
                }
                for oldPath in Set(affected.filter { !$0.folder }.map { $0.url.path } + [url.path]) {
                    if trash { onlineLibrary.remove(oldPath) }
                    else {
                        let destination = url.deletingLastPathComponent().appendingPathComponent(name).path + String(oldPath.dropFirst(url.path.count))
                        await onlineLibrary.relocate(from: oldPath, to: destination)
                    }
                }
                MediaNFOCache.shared.invalidateLocalPath(url.path)
                MediaNFOCache.shared.invalidateLocalPath(url.deletingLastPathComponent().appendingPathComponent(name).path)
                for entry in entries + secondLevelMediaEntries + subtreeMediaEntries
                where entry.url.path == url.path || entry.url.path.hasPrefix(url.path + "/") {
                    ThumbnailImageCache.shared.remove(entry.id)
                }
                if PlayerSpotlightLibrary.shared.enabled { PlayerSpotlightLibrary.shared.refresh() }
                if expandedEntryID == url.path {
                    expandedEntryID = trash ? nil : url.deletingLastPathComponent().appendingPathComponent(name).path
                }
                reloadToken = UUID()
            } catch { failure = error.localizedDescription }
            fileBusy = false
        }
    }

    private var isWebDAV: Bool { selectedServerID != nil }
    private var isMediaServer: Bool { mediaServerStore.isActive }

    private var currentTitle: String {
        if isMediaServer {
            return mediaServerStore.currentTitle
        }
        if isWebDAV {
            if let davFolder, !davFolder.lastPathComponent.isEmpty, davFolder.path != "/" {
                return davFolder.lastPathComponent
            }
            if let id = selectedServerID, let server = servers.servers.first(where: { $0.id == id }) {
                return server.name
            }
            return "WebDAV"
        }
        return directory?.lastPathComponent ?? String(localized: "Files")
    }

    private var currentPathHelp: String {
        if isMediaServer { return mediaServerStore.activeServerName }
        if isWebDAV { return davFolder?.absoluteString ?? "" }
        return directory?.path ?? ""
    }

    private var canGoUp: Bool {
        if isWebDAV {
            guard let davFolder else { return false }
            let path = davFolder.path.isEmpty ? "/" : davFolder.path
            return path != "/" && path != davRootPath
        }
        guard let directory else { return false }
        return directory.path != "/"
    }

    private struct BrowserBreadcrumb: Identifiable, Equatable {
        let id: String
        let title: String
        let url: URL
        let isHome: Bool
    }

    private struct MetadataSortKey: Sendable {
        let rating: Double?
        let year: Int?
    }

    private var breadcrumbs: [BrowserBreadcrumb] {
        if isWebDAV {
            guard let davFolder else { return [] }
            let serverName = selectedServerID.flatMap { id in servers.servers.first(where: { $0.id == id })?.name } ?? "WebDAV"
            let normalizedRoot = davRootPath.hasSuffix("/") ? davRootPath : (davRootPath + "/")
            var components = URLComponents(url: davFolder, resolvingAgainstBaseURL: false)
            components?.path = normalizedRoot
            guard let rootURL = components?.url else { return [] }

            var items = [BrowserBreadcrumb(id: rootURL.absoluteString, title: serverName, url: rootURL, isHome: true)]
            let currentPath = davFolder.path.hasSuffix("/") ? davFolder.path : (davFolder.path + "/")
            guard currentPath.hasPrefix(normalizedRoot), currentPath != normalizedRoot else { return items }
            let relative = String(currentPath.dropFirst(normalizedRoot.count))
            var running = rootURL
            for part in relative.split(separator: "/").map(String.init) where !part.isEmpty {
                running.appendPathComponent(part, isDirectory: true)
                items.append(BrowserBreadcrumb(id: running.absoluteString, title: part, url: running, isHome: false))
            }
            return items
        }

        guard let directory else { return [] }
        let std = directory.standardizedFileURL
        let homeURL = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let homePath = homeURL.path
        let anchorURL: URL
        let anchorTitle: String
        let anchorIsHome: Bool
        if std.path == homePath || std.path.hasPrefix(homePath + "/") {
            anchorURL = homeURL
            anchorTitle = homeURL.lastPathComponent
            anchorIsHome = true
        } else if std.path.hasPrefix("/Volumes/") {
            let parts = std.path.split(separator: "/").map(String.init)
            if parts.count >= 2 {
                anchorURL = URL(fileURLWithPath: "/Volumes/\(parts[1])", isDirectory: true)
                anchorTitle = parts[1]
            } else {
                anchorURL = URL(fileURLWithPath: "/", isDirectory: true)
                anchorTitle = "/"
            }
            anchorIsHome = false
        } else {
            anchorURL = URL(fileURLWithPath: "/", isDirectory: true)
            anchorTitle = "/"
            anchorIsHome = false
        }

        var items = [BrowserBreadcrumb(id: anchorURL.path, title: anchorTitle, url: anchorURL, isHome: anchorIsHome)]
        guard std.path != anchorURL.path else { return items }
        let prefix = anchorURL.path == "/" ? "/" : (anchorURL.path + "/")
        guard std.path.hasPrefix(prefix) else { return items }
        let relative = String(std.path.dropFirst(prefix.count))
        var running = anchorURL
        for part in relative.split(separator: "/").map(String.init) where !part.isEmpty {
            running.appendPathComponent(part, isDirectory: true)
            items.append(BrowserBreadcrumb(id: running.path, title: part, url: running, isHome: false))
        }
        return items
    }

    nonisolated private static func extractFallbackYear(from name: String) -> Int? {
        let scalars = Array(name.unicodeScalars)
        guard scalars.count >= 4 else { return nil }
        var found: Int?
        var i = 0
        while i + 3 < scalars.count {
            let isDigit = (0..<4).allSatisfy { CharacterSet.decimalDigits.contains(scalars[i + $0]) }
            if isDigit {
                let prevIsDigit = i > 0 && CharacterSet.decimalDigits.contains(scalars[i - 1])
                let nextIsDigit = i + 4 < scalars.count && CharacterSet.decimalDigits.contains(scalars[i + 4])
                if !prevIsDigit && !nextIsDigit {
                    let yearStr = String(String.UnicodeScalarView(scalars[i..<(i + 4)]))
                    if let year = Int(yearStr), (1900...2099).contains(year) {
                        found = year
                    }
                }
                i += 4
            } else {
                i += 1
            }
        }
        return found
    }

    nonisolated private static func buildMetadataSortMap(_ entries: [BrowserEntry], onlineYears: [String: Int] = [:]) -> [String: MetadataSortKey] {
        var map: [String: MetadataSortKey] = [:]
        map.reserveCapacity(entries.count)
        for entry in entries {
            guard map[entry.id] == nil else { continue }
            let nfo = MediaNFOCache.shared.lookup(entry.id).value
            let rating = nfo?.rating
            let nfoYear = nfo.flatMap { Int($0.year.prefix(4)) }
            let year = nfoYear ?? onlineYears[entry.id] ?? extractFallbackYear(from: entry.name)
            if rating != nil || year != nil {
                map[entry.id] = MetadataSortKey(rating: rating, year: year)
            }
        }
        return map
    }

    nonisolated private static func compareEntries(
        _ a: BrowserEntry,
        _ b: BrowserEntry,
        order: String,
        metadata: [String: MetadataSortKey] = [:]
    ) -> Bool {
        if a.folder != b.folder { return a.folder }
        if order == "rating-high" {
            let left = metadata[a.id]?.rating
            let right = metadata[b.id]?.rating
            if left != right {
                guard let left else { return false }
                guard let right else { return true }
                return left > right
            }
        } else if order == "year-new" || order == "year-old" {
            let left = metadata[a.id]?.year
            let right = metadata[b.id]?.year
            if left != right {
                guard let left else { return false }
                guard let right else { return true }
                return order == "year-new" ? left > right : left < right
            }
        }
        if order.hasPrefix("created-") || order.hasPrefix("modified-") {
            let left = order.hasPrefix("created-") ? a.created : a.modified
            let right = order.hasPrefix("created-") ? b.created : b.modified
            if left != right {
                guard let left else { return false }
                guard let right else { return true }
                return order.hasSuffix("new") ? left > right : left < right
            }
        }
        if order == "size", a.size != b.size { return (a.size ?? -1) > (b.size ?? -1) }
        let comparison = a.name.localizedStandardCompare(b.name)
        if comparison == .orderedSame { return a.id < b.id }
        return order == "descending" ? comparison == .orderedDescending : comparison == .orderedAscending
    }

    nonisolated private static func buildExpandedSubfolderSections(
        rootEntries: [BrowserEntry],
        secondLevelEntries: [BrowserEntry],
        subtree: [BrowserEntry],
        tags: [String: Set<String>],
        searchIndex: [String: String],
        ftsMatches: Set<String> = [],
        activeMetadata: (path: String, text: String)?,
        metadataSortMap: [String: MetadataSortKey],
        selection: Set<String>,
        query: String,
        order: String,
        mediaType: String = "all",
        stacking: Bool,
        rootFolderTitle: String
    ) -> ([BrowserEntry], [BrowserStack], [BrowserMediaSection])? {
        guard !Task.isCancelled else { return nil }
        // Group second-level media strictly by immediate subfolder name (no 3rd-level "/" paths).
        var mediaBySubfolder: [String: [BrowserEntry]] = [:]
        for item in secondLevelEntries {
            guard let rel = item.relativeFolder, !rel.isEmpty, !rel.contains("/") else { continue }
            mediaBySubfolder[rel, default: []].append(item)
        }
        let populatedSubfolders = Set(mediaBySubfolder.keys)
        let folderEntriesByName = Dictionary(
            rootEntries.filter(\.folder).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }
        )

        // Root entries: keep folders that have no extracted 2nd-level media, plus direct root media files.
        let rootCandidateEntries = rootEntries.filter { entry in
            if entry.folder {
                return !populatedSubfolders.contains(entry.name)
            }
            return true
        }
        guard let filteredRoot = filterEntries(
            rootCandidateEntries,
            subtree: [],
            tags: tags,
            searchIndex: searchIndex,
            ftsMatches: ftsMatches,
            activeMetadata: activeMetadata,
            metadataSortMap: metadataSortMap,
            selection: selection,
            query: query,
            order: order,
            mediaType: mediaType
        ) else { return nil }

        // Aggregate metadata keys per subfolder when sorting by rating or release year.
        var subfolderRatings: [String: Double] = [:]
        var subfolderYears: [String: Int] = [:]
        if order == "rating-high" || order == "year-new" || order == "year-old" {
            for (subName, items) in mediaBySubfolder {
                if order == "rating-high" {
                    if let best = items.compactMap({ metadataSortMap[$0.id]?.rating }).max() {
                        subfolderRatings[subName] = best
                    }
                } else {
                    let years = items.compactMap { metadataSortMap[$0.id]?.year }
                    if let chosen = (order == "year-new" ? years.max() : years.min()) ?? extractFallbackYear(from: subName) {
                        subfolderYears[subName] = chosen
                    }
                }
            }
        }

        // Sort second-level subfolders according to the active sort order.
        let orderedSubfolderNames = mediaBySubfolder.keys.sorted { lhsName, rhsName in
            if order == "rating-high" {
                let left = subfolderRatings[lhsName]
                let right = subfolderRatings[rhsName]
                if left != right {
                    guard let left else { return false }
                    guard let right else { return true }
                    return left > right
                }
            } else if order == "year-new" || order == "year-old" {
                let left = subfolderYears[lhsName]
                let right = subfolderYears[rhsName]
                if left != right {
                    guard let left else { return false }
                    guard let right else { return true }
                    return order == "year-new" ? left > right : left < right
                }
            }
            if let lhsFolder = folderEntriesByName[lhsName], let rhsFolder = folderEntriesByName[rhsName] {
                return compareEntries(lhsFolder, rhsFolder, order: order, metadata: metadataSortMap)
            }
            let cmp = lhsName.localizedStandardCompare(rhsName)
            return order == "descending" ? cmp == .orderedDescending : cmp == .orderedAscending
        }

        var subfolderSections: [BrowserMediaSection] = []
        for subName in orderedSubfolderNames {
            guard !Task.isCancelled else { return nil }
            let rawItems = mediaBySubfolder[subName] ?? []
            guard let filteredSub = filterEntries(
                rawItems,
                subtree: [],
                tags: tags,
                searchIndex: searchIndex,
                activeMetadata: activeMetadata,
                metadataSortMap: metadataSortMap,
                selection: selection,
                query: query,
                order: order,
                mediaType: mediaType
            ), !filteredSub.isEmpty else { continue }
            let stacks = BrowserStack.build(filteredSub, enabled: stacking)
            let folderEntry = folderEntriesByName[subName]
            subfolderSections.append(
                BrowserMediaSection(
                    id: "subfolder:" + (folderEntry?.id ?? subName),
                    folderName: subName,
                    folderEntry: folderEntry,
                    stacks: stacks,
                    mediaEntries: filteredSub.filter { !$0.folder }
                )
            )
        }

        var sections: [BrowserMediaSection] = []
        let rootFolders = filteredRoot.filter(\.folder)
        let rootMedia = filteredRoot.filter { !$0.folder }

        if !rootFolders.isEmpty {
            let folderStacks = BrowserStack.build(rootFolders, enabled: false)
            sections.append(
                BrowserMediaSection(
                    id: "root-folders",
                    folderName: nil,
                    folderEntry: nil,
                    stacks: folderStacks,
                    mediaEntries: []
                )
            )
        }
        if !rootMedia.isEmpty {
            let mediaStacks = BrowserStack.build(rootMedia, enabled: stacking)
            sections.append(
                BrowserMediaSection(
                    id: "root-media",
                    folderName: subfolderSections.isEmpty ? nil : rootFolderTitle,
                    folderEntry: nil,
                    stacks: mediaStacks,
                    mediaEntries: rootMedia
                )
            )
        }
        sections.append(contentsOf: subfolderSections)

        let flatEntries = sections.flatMap { section in
            section.stacks.flatMap(\.entries)
        }
        let allStacks = sections.flatMap(\.stacks)
        return Task.isCancelled ? nil : (flatEntries, allStacks, sections)
    }

    nonisolated private static func filterEntries(
        _ entries: [BrowserEntry], subtree: [BrowserEntry], tags: [String: Set<String>],
        searchIndex: [String: String], ftsMatches: Set<String> = [],
        activeMetadata: (path: String, text: String)?,
        metadataSortMap: [String: MetadataSortKey] = [:],
        selection: Set<String>, query: String, order: String, mediaType: String = "all"
    ) -> [BrowserEntry]? {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let pool: [BrowserEntry]
        if !selection.isEmpty {
            pool = subtree.isEmpty ? entries : subtree
        } else if !words.isEmpty && !subtree.isEmpty {
            var seen = Set(entries.map(\.id))
            var combined = entries
            for sub in subtree where seen.insert(sub.id).inserted {
                combined.append(sub)
            }
            pool = combined
        } else {
            pool = entries
        }
        var matches: [BrowserEntry] = []
        for item in pool {
            guard !Task.isCancelled else { return nil }
            if mediaType != "all" {
                guard !item.folder else { continue }
                let isAudio = FolderMedia.audioExtensions.contains(item.url.pathExtension.lowercased())
                if mediaType == "audio" && !isAudio { continue }
                if mediaType == "video" && isAudio { continue }
                if mediaType == "hdr" {
                    if isAudio { continue }
                    let hay = item.name.lowercased()
                    let isHDR = hay.contains("hdr") || hay.contains("dovi") || hay.contains("dolby") || hay.contains("hlg") || hay.contains("pq10") || hay.contains(".dv.") || hay.contains(" dv ")
                    if !isHDR { continue }
                }
                if mediaType == "4k" {
                    if isAudio { continue }
                    let hay = item.name.lowercased()
                    let is4K = hay.contains("2160p") || hay.contains("4k") || hay.contains("uhd")
                    if !is4K { continue }
                }
            }
            if !selection.isEmpty {
                guard !item.folder, let itemTags = tags[item.id], selection.isSubset(of: itemTags) else { continue }
            }
            if words.isEmpty {
                matches.append(item)
            } else if ftsMatches.contains(item.id) {
                matches.append(item)
            } else {
                let indexedText = searchIndex[item.id] ?? MediaNFOCache.shared.lookup(item.id).value?.searchableText ?? ""
                let liveText = (activeMetadata?.path == item.id) ? (activeMetadata?.text ?? "") : ""
                if words.allSatisfy({ word in
                    item.name.localizedStandardContains(word) ||
                    item.relativeFolder?.localizedStandardContains(word) == true ||
                    (!indexedText.isEmpty && indexedText.localizedStandardContains(word)) ||
                    (!liveText.isEmpty && liveText.localizedStandardContains(word))
                }) {
                    matches.append(item)
                }
            }
        }
        matches.sort { a, b in compareEntries(a, b, order: order, metadata: metadataSortMap) }
        return Task.isCancelled ? nil : matches
    }

    var body: some View {
        let visible = displayedEntries
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 1) {
                    Button("Back", systemImage: "chevron.left") {
                        if isMediaServer { mediaServerStore.goBack() } else { goBack() }
                    }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .frame(width: 22, height: 22)
                        .disabled(isMediaServer ? (!mediaServerStore.canGoBack || mediaServerStore.loading) : (historyBack.isEmpty || loading))
                        .help("Back")
                    Button("Forward", systemImage: "chevron.right", action: goForward)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .frame(width: 22, height: 22)
                        .disabled(isMediaServer || historyForward.isEmpty || loading)
                        .help("Forward")
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 3)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                Menu {
                    Section("Local") {
                        Button {
                            mediaServerStore.clear()
                            selectedServerID = nil
                        } label: {
                            Label(
                                directory?.lastPathComponent ?? String(localized: "Local Folder"),
                                systemImage: (!isMediaServer && selectedServerID == nil) ? "checkmark" : "folder"
                            )
                        }
                        Button("Choose Local Folder…", systemImage: "folder.badge.plus") {
                            chooseLocalFolder()
                        }
                        if !isWebDAV, directory != nil {
                            Button(isCurrentFolderPinned ? "Unpin This Folder" : "Pin This Folder",
                                   systemImage: isCurrentFolderPinned ? "pin.slash" : "pin") {
                                togglePinCurrentFolder()
                            }
                        }
                        Button("Use This as Default Folder", systemImage: "folder.badge.checkmark") {
                            guard let directory else { return }
                            do { try model.fileDialogs.saveDefaultBrowserFolder(directory) }
                            catch { failure = error.localizedDescription }
                        }.disabled(directory == nil)
                        Button("Open Default Folder", systemImage: "house") {
                            do {
                                if let url = try model.fileDialogs.restoreDefaultBrowserFolder() {
                                    navigate(to: .local(url))
                                }
                            } catch { failure = error.localizedDescription }
                        }
                    }
                    if !pinnedFolders.isEmpty {
                        Section("Pinned Folders") {
                            ForEach(pinnedFolders, id: \.self) { pinnedPath in
                                let url = URL(fileURLWithPath: pinnedPath, isDirectory: true)
                                let isCurrent = !isWebDAV && directory?.standardizedFileURL.path == url.standardizedFileURL.path
                                Button {
                                    navigate(to: .local(url))
                                } label: {
                                    Label(url.lastPathComponent, systemImage: isCurrent ? "checkmark" : "pin.fill")
                                }
                            }
                        }
                    }
                    if !model.recent.isEmpty || !remoteContinueWatching.isEmpty {
                        Section("Continue Watching") {
                            ForEach(Array(model.recent.prefix(5)), id: \.self) { recentPath in
                                let url = URL(fileURLWithPath: recentPath)
                                let savedPos = model.playbackMemory.savedPosition(for: recentPath)
                                let label = savedPos.map { "\(url.lastPathComponent) · \(formatResumeTime($0))" } ?? url.lastPathComponent
                                Button {
                                    model.open(url)
                                } label: {
                                    Label(label, systemImage: model.path == recentPath ? "play.fill" : "clock.arrow.circlepath")
                                }
                            }
                            ForEach(Array(remoteContinueWatching.prefix(4))) { hit in
                                if case .remote(let serverID, let serverName, _, let itemID, _, let isContainer, let containerKey, let duration, let resumePos) = hit.source {
                                    let timeSuffix = resumePos.map { " · \(formatResumeTime($0))" } ?? ""
                                    Button {
                                        mediaServerStore.openRemoteSearchHit(
                                            serverID: serverID,
                                            itemID: itemID,
                                            title: hit.name,
                                            isContainer: isContainer,
                                            containerKey: containerKey,
                                            duration: duration,
                                            resumePos: resumePos,
                                            model: model
                                        )
                                    } label: {
                                        Label("\(hit.name) (\(serverName))\(timeSuffix)", systemImage: "play.tv")
                                    }
                                }
                            }
                        }
                    }
                    Section("SMB / Network Volumes") {
                        ForEach(mountedNetworkVolumes) { vol in
                            let isCurrent = !isWebDAV && directory?.standardizedFileURL.path == vol.url.standardizedFileURL.path
                            Button {
                                navigate(to: .local(vol.url))
                            } label: {
                                Label(vol.name, systemImage: isCurrent ? "checkmark" : "externaldrive.connected.to.line.below")
                            }
                        }
                        if !smbDiscovery.servers.isEmpty {
                            ForEach(smbDiscovery.servers) { server in
                                Button {
                                    if !MountedNetworkVolume.openSystemSMBMount(server.smbAddress) {
                                        smbAddress = server.smbAddress
                                        showSMBConnectAlert = true
                                    }
                                } label: {
                                    Label("\(server.name) (LAN)", systemImage: "server.rack")
                                }
                            }
                        }
                        Button("Connect SMB Share…", systemImage: "externaldrive.badge.wifi") {
                            showSMBConnectAlert = true
                        }
                    }
                    Section("Media Servers & WebDAV") {
                        ForEach(savedMediaServers.servers) { server in
                            Button {
                                selectedServerID = nil
                                mediaServerStore.selectServer(server.id)
                            } label: {
                                Label(
                                    "\(server.name) · \(server.kind.title)",
                                    systemImage: mediaServerStore.selectedServerID == server.id ? "checkmark" : "play.tv"
                                )
                            }
                        }
                        Button("Manage Jellyfin / Emby / Plex…", systemImage: "play.tv") {
                            showMediaServerSheet = true
                        }
                        ForEach(servers.servers) { server in
                            Button {
                                mediaServerStore.clear()
                                selectWebDAVServer(server.id)
                            } label: {
                                Label(server.name, systemImage: (!isMediaServer && selectedServerID == server.id) ? "checkmark" : "network")
                            }
                        }
                        Button("Open / Manage WebDAV…", systemImage: "network") {
                            model.showNetworkSheet = true
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isMediaServer ? "play.tv" : (isWebDAV ? "network" : "folder"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(currentTitle)
                            .font(.headline)
                            .lineLimit(1)
                    }
                }
                .menuStyle(.borderlessButton)
                .help(currentPathHelp)

                Spacer(minLength: 0)

                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        viewMode = (viewMode == "grid") ? "list" : "grid"
                    }
                } label: {
                    Image(systemName: viewMode == "grid" ? "list.bullet" : "square.grid.2x2")
                }
                .buttonStyle(.borderless)
                .help(viewMode == "grid" ? String(localized: "Switch to List View") : String(localized: "Switch to Poster Wall"))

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
                .disabled(isWebDAV && entries.isEmpty && secondLevelMediaEntries.isEmpty && query.isEmpty)
                .help("Search Folder")

                Menu {
                    Menu("Sort By", systemImage: "arrow.up.arrow.down") {
                        sortChoice("Name · A–Z", value: "name")
                        sortChoice("Name · Z–A", value: "descending")
                        sortChoice("Size · Largest First", value: "size")
                        Divider()
                        sortChoice("Rating · Highest First", value: "rating-high")
                        sortChoice("Year · Newest First", value: "year-new")
                        sortChoice("Year · Oldest First", value: "year-old")
                        Divider()
                        sortChoice("Date Created · Newest First", value: "created-new")
                        sortChoice("Date Created · Oldest First", value: "created-old")
                        sortChoice("Date Modified · Newest First", value: "modified-new")
                        sortChoice("Date Modified · Oldest First", value: "modified-old")
                    }
                    Picker("Layout", selection: $viewMode) {
                        Label("List View", systemImage: "list.bullet").tag("list")
                        Label("Poster Wall", systemImage: "square.grid.2x2").tag("grid")
                    }
                    if viewMode == "list" {
                        Picker("Display", selection: $detailedView) {
                            Label("Title & Icon", systemImage: "list.bullet").tag(false)
                            Label("Thumbnail, Title, Duration & Size", systemImage: "photo.on.rectangle").tag(true)
                        }
                    }
                    Divider()
                    Toggle("Show Subfolder Media", isOn: $expandSubfolders)
                    Toggle("Stack Similar Episodes", isOn: $stackEpisodes)
                    if !isWebDAV {
                        Toggle("Hide Folders Without Media", isOn: $hideEmptyFolders)
                    }
                    Divider()
                    Button("Parent Folder", systemImage: "chevron.up", action: goUp)
                        .disabled(!canGoUp || loading)
                    Button("Locate Playing Media", systemImage: "scope") {
                        model.revealInFileBrowser(path: model.path)
                    }
                    .disabled(!model.canRevealInFileBrowser(path: model.path))
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        if isMediaServer {
                            mediaServerStore.reload()
                        } else {
                            BrowserDirectoryIndex.clear()
                            MediaNFOCache.clearFileIndex()
                            reloadToken = UUID()
                        }
                    }
                    .disabled(isMediaServer ? mediaServerStore.loading : loading)
                    if !isWebDAV {
                        Button("Choose Local Folder…", systemImage: "folder.badge.plus") {
                            chooseLocalFolder()
                        }
                    } else {
                        Button("Manage WebDAV Servers…", systemImage: "network") {
                            model.showNetworkSheet = true
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 26, height: 24)
                .help("Sort, view mode and folder options")
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, breadcrumbs.count > 1 ? 4 : 10)

            if breadcrumbs.count > 1 {
                let trail = breadcrumbs
                ScrollViewReader { crumbProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 3) {
                            ForEach(Array(trail.enumerated()), id: \.element.id) { index, crumb in
                                let isCurrent = index == trail.count - 1
                                if index > 0 {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 8, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                Button {
                                    guard !isCurrent else { return }
                                    query = ""
                                    if isWebDAV, let id = selectedServerID {
                                        navigate(to: .webDAV(id, crumb.url), restoreReturnAnchor: true, departingFolderURL: davFolder)
                                    } else {
                                        navigate(to: .local(crumb.url), restoreReturnAnchor: true, departingFolderURL: directory)
                                    }
                                } label: {
                                    HStack(spacing: 3) {
                                        if crumb.isHome {
                                            Image(systemName: isWebDAV ? "network" : "house")
                                                .font(.system(size: 9, weight: .medium))
                                        }
                                        Text(crumb.title)
                                            .font(.caption2.weight(isCurrent ? .semibold : .regular))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(isCurrent ? .primary : .secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(isCurrent ? Color.primary.opacity(0.07) : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isCurrent || loading)
                                .id(crumb.id)
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                    .onChange(of: trail.last?.id, initial: true) { _, targetID in
                        guard let targetID else { return }
                        crumbProxy.scrollTo(targetID, anchor: .trailing)
                    }
                }
                .padding(.bottom, 6)
            }

            if showSearch || !query.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                    TextField(
                        (globalSearchScope && !isWebDAV) ? "Search All Indexed" : "Search Folder",
                        text: $query
                    )
                        .compatibleTextInputBorder(capsule: true)
                        .controlSize(.small)
                        .focused($searchFocused)
                        .onKeyPress(.escape) {
                            if !query.isEmpty { query = ""; return .handled }
                            showSearch = false; return .handled
                        }
                    if !isWebDAV {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                globalSearchScope.toggle()
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: globalSearchScope ? "globe" : "folder")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(globalSearchScope ? "All" : "Folder")
                                    .font(.caption2.weight(.medium))
                            }
                            .foregroundStyle(globalSearchScope ? Color.white : Color.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(globalSearchScope ? Color.accentColor.opacity(0.9) : Color.primary.opacity(0.08))
                            )
                        }
                        .buttonStyle(.plain)
                        .help(globalSearchScope
                            ? String(localized: "Searching all indexed local folders and media servers")
                            : String(localized: "Switch to unified local & media server search"))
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
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if !pinnedFolders.isEmpty && !isWebDAV {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(pinnedFolders, id: \.self) { pinnedPath in
                            let url = URL(fileURLWithPath: pinnedPath, isDirectory: true)
                            let isCurrent = directory?.standardizedFileURL.path == url.standardizedFileURL.path
                            tagCapsule(title: "📌 " + url.lastPathComponent, count: nil, selected: isCurrent) {
                                navigate(to: .local(url))
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 2)
                }
                .padding(.bottom, 4)
            }

            let hasHDRCandidates = entries.contains { !$0.folder && ($0.name.localizedCaseInsensitiveContains("hdr") || $0.name.localizedCaseInsensitiveContains("dovi") || $0.name.localizedCaseInsensitiveContains("hlg")) }
            let has4KCandidates = entries.contains { !$0.folder && ($0.name.localizedCaseInsensitiveContains("2160p") || $0.name.localizedCaseInsensitiveContains("4k") || $0.name.localizedCaseInsensitiveContains("uhd")) }
            if !availableTags.isEmpty || hasMixedMediaTypes || hasHDRCandidates || has4KCandidates || mediaTypeFilter != "all" {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if hasMixedMediaTypes || mediaTypeFilter == "video" || mediaTypeFilter == "audio" {
                            tagCapsule(title: String(localized: "Video"), count: nil, selected: mediaTypeFilter == "video") {
                                withAnimation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.08)) {
                                    mediaTypeFilter = (mediaTypeFilter == "video") ? "all" : "video"
                                }
                            }
                            tagCapsule(title: String(localized: "Audio"), count: nil, selected: mediaTypeFilter == "audio") {
                                withAnimation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.08)) {
                                    mediaTypeFilter = (mediaTypeFilter == "audio") ? "all" : "audio"
                                }
                            }
                        }
                        if hasHDRCandidates || mediaTypeFilter == "hdr" {
                            tagCapsule(title: "HDR", count: nil, selected: mediaTypeFilter == "hdr") {
                                withAnimation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.08)) {
                                    mediaTypeFilter = (mediaTypeFilter == "hdr") ? "all" : "hdr"
                                }
                            }
                        }
                        if has4KCandidates || mediaTypeFilter == "4k" {
                            tagCapsule(title: "4K", count: nil, selected: mediaTypeFilter == "4k") {
                                withAnimation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.08)) {
                                    mediaTypeFilter = (mediaTypeFilter == "4k") ? "all" : "4k"
                                }
                            }
                        }
                        if !availableTags.isEmpty {
                            tagCapsule(
                                title: String(localized: "All"),
                                count: nil,
                                selected: selectedTags.isEmpty && mediaTypeFilter == "all"
                            ) {
                                withAnimation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.08)) {
                                    selectedTags.removeAll()
                                    mediaTypeFilter = "all"
                                }
                            }

                            ForEach(availableTags) { tag in
                                let isSelected = selectedTags.contains(tag.key)
                                tagCapsule(
                                    title: tag.display,
                                    count: tag.count,
                                    selected: isSelected
                                ) {
                                    withAnimation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.08)) {
                                        if isSelected {
                                            selectedTags.remove(tag.key)
                                        } else {
                                            selectedTags.insert(tag.key)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 2)
                }
                .padding(.bottom, 6)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            Divider().opacity(0.45)

            if globalSearchScope && !isWebDAV && !settledQuery.isEmpty {
                globalSearchContentView
            } else if isMediaServer {
                mediaServerContentView
            } else {
            if loading || refreshing {
                ProgressView()
                    .controlSize(.small)
                    .padding(8)
            }
            if !failure.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        if isWebDAV {
                            Button("Retry", systemImage: "arrow.clockwise") { reloadToken = UUID() }
                                .controlSize(.small)
                            Button("Open Network…", systemImage: "network") { model.showNetworkSheet = true }
                                .controlSize(.small)
                        } else {
                            Button("Choose Folder…", systemImage: "folder.badge.plus") { chooseLocalFolder() }
                                .controlSize(.small)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            if !loading && entries.isEmpty && secondLevelMediaEntries.isEmpty && failure.isEmpty {
                let canShowCurrentFolder = model.canRevealInFileBrowser(path: model.path)
                ScrollView {
                    VStack(spacing: 20) {
                        Spacer(minLength: 24)
                        VStack(spacing: 10) {
                            ZStack {
                                Circle()
                                    .fill(Color.primary.opacity(0.06))
                                    .frame(width: 52, height: 52)
                                Image(systemName: isWebDAV ? "network" : "folder")
                                    .font(.system(size: 22, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            Text(isWebDAV ? String(localized: "No Media in WebDAV Folder") :
                                 directory == nil ? String(localized: "Choose a Folder") : String(localized: "No Media in Folder"))
                                .font(.headline)
                                .multilineTextAlignment(.center)
                            Text("Browse media, folders and episode details here.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 16)

                            VStack(spacing: 8) {
                                if canShowCurrentFolder {
                                    Button("Show Current Media Folder", systemImage: "scope") {
                                        model.revealInFileBrowser(path: model.path)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.regular)
                                }
                                if !isWebDAV {
                                    if canShowCurrentFolder {
                                        Button("Choose Folder…", systemImage: "folder.badge.plus", action: chooseLocalFolder)
                                            .buttonStyle(.bordered)
                                            .controlSize(.regular)
                                    } else {
                                        Button("Choose Folder…", systemImage: "folder.badge.plus", action: chooseLocalFolder)
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.regular)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        }

                        if !isWebDAV, directory == nil, (!model.recent.isEmpty || !remoteContinueWatching.isEmpty) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Continue Watching")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.top, 10)
                                VStack(spacing: 0) {
                                    let recentItems = Array(model.recent.prefix(4))
                                    ForEach(Array(recentItems.enumerated()), id: \.element) { index, recentPath in
                                        let url = URL(fileURLWithPath: recentPath)
                                        let savedPos = model.playbackMemory.savedPosition(for: recentPath)
                                        if index > 0 {
                                            Divider().opacity(0.35).padding(.horizontal, 12)
                                        }
                                        HStack(spacing: 8) {
                                            Button {
                                                model.open(url)
                                            } label: {
                                                HStack(spacing: 8) {
                                                    Image(systemName: "play.circle.fill")
                                                        .font(.callout)
                                                        .foregroundStyle(.tint)
                                                    VStack(alignment: .leading, spacing: 2) {
                                                        Text(url.lastPathComponent)
                                                            .font(.caption.weight(.medium))
                                                            .lineLimit(1)
                                                        if let savedPos {
                                                            Text("Resume at \(formatResumeTime(savedPos))")
                                                                .font(.caption2.monospacedDigit())
                                                                .foregroundStyle(.secondary)
                                                        }
                                                    }
                                                    Spacer(minLength: 0)
                                                }
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            Button {
                                                navigate(to: .local(url.deletingLastPathComponent()))
                                            } label: {
                                                Image(systemName: "folder")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .frame(width: 24, height: 24)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.borderless)
                                            .help("Open Folder")
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                    }
                                    let remoteItems = Array(remoteContinueWatching.prefix(4))
                                    ForEach(Array(remoteItems.enumerated()), id: \.element.id) { rIndex, hit in
                                        if case .remote(let serverID, let serverName, let serverKind, let itemID, _, let isContainer, let containerKey, let duration, let resumePos) = hit.source {
                                            if !recentItems.isEmpty || rIndex > 0 {
                                                Divider().opacity(0.35).padding(.horizontal, 12)
                                            }
                                            HStack(spacing: 8) {
                                                Button {
                                                    mediaServerStore.openRemoteSearchHit(
                                                        serverID: serverID,
                                                        itemID: itemID,
                                                        title: hit.name,
                                                        isContainer: isContainer,
                                                        containerKey: containerKey,
                                                        duration: duration,
                                                        resumePos: resumePos,
                                                        model: model
                                                    )
                                                } label: {
                                                    HStack(spacing: 8) {
                                                        Image(systemName: "play.tv.fill")
                                                            .font(.callout)
                                                            .foregroundStyle(.tint)
                                                        VStack(alignment: .leading, spacing: 2) {
                                                            Text(hit.name)
                                                                .font(.caption.weight(.medium))
                                                                .lineLimit(1)
                                                            HStack(spacing: 4) {
                                                                Text("\(serverKind) · \(serverName)")
                                                                if let resumePos {
                                                                    Text("· \(formatResumeTime(resumePos))")
                                                                }
                                                            }
                                                            .font(.caption2.monospacedDigit())
                                                            .foregroundStyle(.secondary)
                                                            .lineLimit(1)
                                                        }
                                                        Spacer(minLength: 0)
                                                    }
                                                    .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)
                                            }
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                        }
                                    }
                                }
                                .padding(.bottom, 4)
                            }
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.primary.opacity(0.045))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                                    )
                            )
                            .padding(.horizontal, 14)
                        }
                        Spacer(minLength: 20)
                    }
                    .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !loading && visible.isEmpty && (!query.isEmpty || !selectedTags.isEmpty) {
                if !query.isEmpty && selectedTags.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("No matching items", systemImage: "tag.slash")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(displayedSections) { section in
                                let isCollapsed = section.folderName != nil && collapsedSections.contains(section.id)
                                if let sectionTitle = section.folderName {
                                    let collapsibleIDs = displayedSections.filter { $0.folderName != nil }.map(\.id)
                                    BrowserSubfolderSectionHeader(
                                        title: sectionTitle,
                                        itemCount: section.mediaEntries.count,
                                        isCollapsed: isCollapsed,
                                        isPlayingInSection: section.mediaEntries.contains(where: isEntryCurrentlyPlaying),
                                        isPaused: model.paused,
                                        canShowInFinder: section.folderEntry?.url.isFileURL == true,
                                        isPinned: section.folderEntry.map { isFolderPinned($0.url) } ?? false,
                                        onToggleCollapse: {
                                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                                                if collapsedSections.contains(section.id) {
                                                    collapsedSections.remove(section.id)
                                                } else {
                                                    collapsedSections.insert(section.id)
                                                }
                                            }
                                        },
                                        onCollapseAll: collapsibleIDs.count > 1 ? {
                                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                                                collapsedSections.formUnion(collapsibleIDs)
                                            }
                                        } : nil,
                                        onExpandAll: collapsibleIDs.count > 1 ? {
                                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                                                collapsedSections.removeAll()
                                            }
                                        } : nil,
                                        onOpenFolder: section.folderEntry.map { folder in
                                            { openEntry(folder) }
                                        },
                                        onPlaySection: { playSection(section) },
                                        onEnqueueSection: { playNext in enqueueSection(section, playNext: playNext) },
                                        onTogglePin: section.folderEntry.flatMap { folder in
                                            folder.url.isFileURL ? { togglePinFolder(folder.url) } : nil
                                        },
                                        onShowInFinder: section.folderEntry?.url.isFileURL == true ? {
                                            if let path = section.folderEntry?.url.path {
                                                model.showInFinder(path: path)
                                            }
                                        } : nil
                                    )
                                    .id(section.id)
                                }
                                if !isCollapsed {
                                    if viewMode == "grid" {
                                        let gridEntries = section.stacks.flatMap(\.entries)
                                        LazyVGrid(
                                            columns: [GridItem(.adaptive(minimum: 124, maximum: 176), spacing: 10, alignment: .top)],
                                            spacing: 12
                                        ) {
                                            ForEach(gridEntries) { entry in
                                                browserPosterCard(entry)
                                                    .id(entry.id)
                                            }
                                        }
                                        .padding(.top, 4)
                                        .padding(.bottom, 6)
                                    } else {
                                        ForEach(section.stacks) { stack in
                                            if stack.entries.count > 1 {
                                                BrowserStackRow(stack: stack,
                                                    expanded: Binding(get: { expandedStacks.contains(stack.id) }, set: { value in
                                                        if value { expandedStacks.insert(stack.id) } else { expandedStacks.remove(stack.id) }
                                                    }), detailed: detailedView, active: active, model: model,
                                                    credentials: davCredentials, remoteDeferred: model.remoteMetadataDeferred,
                                                    remoteRevision: model.metadataPriorityRevision) {
                                                        ForEach(stack.entries) { entry in
                                                            browserRow(entry, inNamedSection: section.folderName != nil, inStackedSeries: true, stackGroupID: stack.id)
                                                                .id(entry.id)
                                                        }
                                                    }
                                                    .id(stack.id)
                                                    .disabled(fileBusy || loading)
                                            } else if let entry = stack.entries.first {
                                                browserRow(entry, inNamedSection: section.folderName != nil, inStackedSeries: false, stackGroupID: nil)
                                                    .id(entry.id)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                    .environment(\.browserScrolling, browserScrolling)
                    .onScrollPhaseChange { _, phase in
                        let moving = phase != .idle
                        if browserScrolling != moving { browserScrolling = moving }
                    }
                    .modifier(ArtworkReflectionLayer())
                    .onChange(of: displayedEntries) { _, _ in
                        performPendingRevealIfNeeded(using: proxy)
                        performPendingReturnScrollIfNeeded(using: proxy)
                    }
                    .onChange(of: pendingRevealEntryID) { _, _ in
                        performPendingRevealIfNeeded(using: proxy)
                    }
                    .onChange(of: pendingReturnScrollID) { _, _ in
                        performPendingReturnScrollIfNeeded(using: proxy)
                    }
                }
                browserFooterBar(visible: visible)
            }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let first = urls.first, first.isFileURL else { return false }
            if (try? first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                navigate(to: .local(first))
                return true
            }
            model.openFiles(urls)
            return true
        }
        .quickLookPreview($quickLookURL)
        .onChange(of: active, initial: true) { _, value in
            observation.update(model, active: value)
            if value { smbDiscovery.start() }
            else { quickLookURL = nil; directoryWatcher.stop(); smbDiscovery.stop() }
        }
        .onAppear { observation.update(model, active: active); if active { smbDiscovery.start() } }
        .onDisappear { observation.stop(); directoryWatcher.stop(); smbDiscovery.stop() }
        .onChange(of: directoryWatcher.revision) { _, _ in directoryRefreshPending = true }
        .task(id: "\(directoryWatcher.revision)|\(browserScrolling)|\(active)") {
            guard active, !isWebDAV, !browserScrolling, directoryRefreshPending else { return }
            directoryRefreshPending = false
            reloadToken = UUID()
        }
        .task(id: "\(browserRevision)|\(active)") { await updateDisplayedEntries() }
        .task(id: "online-index|\(active)|\(settledQuery.isEmpty)|\(onlinePoolRevision)|\(onlineLibrary.searchRevision)") {
            guard active, !settledQuery.isEmpty, onlineLibrary.enabled else {
                onlineSearchIndex = [:]; onlineSearchLoading = false; refreshDisplayedEntries(); return
            }
            onlineSearchLoading = true
            defer { if !Task.isCancelled { onlineSearchLoading = false } }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            let poolRevision = onlinePoolRevision
            let paths = (entries + secondLevelMediaEntries + subtreeMediaEntries)
                .filter { !$0.folder && $0.url.isFileURL }.map { $0.url.path }
            let index = await onlineLibrary.searchIndex(paths: paths)
            guard !Task.isCancelled, poolRevision == onlinePoolRevision else { return }
            onlineSearchIndex = index
            onlineSearchRevision = onlineLibrary.searchRevision
            indexedPoolRevision = poolRevision
            refreshDisplayedEntries()
        }
        .onChange(of: entries, initial: true) { _, _ in onlinePoolRevision &+= 1; refreshDisplayedEntries() }
        .onChange(of: secondLevelMediaEntries) { _, _ in onlinePoolRevision &+= 1; refreshDisplayedEntries() }
        .onChange(of: subtreeMediaEntries) { _, _ in onlinePoolRevision &+= 1; refreshDisplayedEntries() }
        .onChange(of: entryTagsByID) { _, _ in refreshDisplayedEntries() }
        .onChange(of: onlineLibrary.searchRevision) { _, _ in refreshDisplayedEntries() }
        .onChange(of: entrySearchIndexByID) { _, _ in refreshDisplayedEntries() }
        .onChange(of: selectedTags) { _, _ in refreshDisplayedEntries() }
        .onReceive(NotificationCenter.default.publisher(for: .browserSearchCurrentFolder)) { note in
            if let sender = note.object as? PlayerModel, sender !== model { return }
            guard let term = note.userInfo?["query"] as? String, !term.isEmpty else { return }
            if let folderURL = note.userInfo?["folderURL"] as? URL {
                selectedServerID = nil
                if directory != folderURL {
                    pendingSearchQuery = term
                    directory = folderURL
                }
            }
            withAnimation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.06)) {
                selectedTags.removeAll()
                expandedEntryID = nil
                showSearch = true
                query = term
                settledQuery = term
            }
            refreshDisplayedEntries()
        }
        .onReceive(NotificationCenter.default.publisher(for: .browserRevealMediaItem)) { note in
            if let sender = note.object as? PlayerModel, sender !== model { return }
            handleRevealMediaItem(note)
        }
        .task(id: query) {
            // Cancel superseded searches while keeping the text field responsive.
            if !query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            settledQuery = query
            refreshDisplayedEntries()
        }
        .task(id: "global-fts|\(active)|\(globalSearchScope)|\(isWebDAV)|\(settledQuery)") {
            guard active, globalSearchScope, !isWebDAV, !settledQuery.isEmpty else {
                if !globalSearchHits.isEmpty { globalSearchHits = [] }
                return
            }
            let hits = await MediaLibraryFTSIndex.shared.searchGlobal(query: settledQuery, limit: 150)
            guard !Task.isCancelled else { return }
            if globalSearchHits != hits { globalSearchHits = hits }
        }
        .onChange(of: sortOrder) { _, _ in refreshDisplayedEntries() }
        .onChange(of: stackEpisodes) { _, _ in refreshDisplayedEntries() }
        .onChange(of: expandSubfolders) { _, _ in refreshDisplayedEntries() }
        .onChange(of: mediaTypeFilter) { _, _ in refreshDisplayedEntries() }
        .alert("Rename", isPresented: Binding(get: { editingFile != nil }, set: { if !$0 { editingFile = nil } })) {
            TextField("Filename", text: $newFilename)
            Button("Save") { if let url = editingFile { editFile(url, trash: false) }; editingFile = nil }
            Button("Cancel", role: .cancel) { editingFile = nil }
        }
        .alert("Connect SMB Share", isPresented: $showSMBConnectAlert) {
            TextField("smb://nas.local/Share", text: $smbAddress)
            Button("Mount in Finder") {
                if !MountedNetworkVolume.openSystemSMBMount(smbAddress) {
                    failure = String(localized: "Enter a valid SMB address (e.g. smb://nas.local/Media).")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Mounts the SMB share natively via macOS. Once mounted, select it under SMB / Network Volumes to browse and play directly.")
        }
        .sheet(isPresented: $showMediaServerSheet) {
            MediaServerBrowserSheet(model: model)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            mountedNetworkVolumes = MountedNetworkVolume.discover()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            mountedNetworkVolumes = MountedNetworkVolume.discover()
        }
        .confirmationDialog("Move to Trash?", isPresented: Binding(get: { trashFile != nil }, set: { if !$0 { trashFile = nil } }), titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { if let url = trashFile { editFile(url, trash: true) }; trashFile = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaNFODidChange)) { _ in tagRefresh += 1 }
        .task(id: "\(tagRefresh)|\(active)|\(selectedServerID?.uuidString ?? "local")|\(directory?.path ?? "")") {
            guard tagRefresh > 0, active, !isWebDAV, let directory else { return }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await scanLocalFolderTreeForTags(root: directory)
        }
        .task(id: "remote-cw|\(active)|\(mediaServerStore.items.count)") {
            guard active else { return }
            let hits = await MediaLibraryFTSIndex.shared.recentRemoteContinueWatching(limit: 8)
            if !Task.isCancelled {
                remoteContinueWatching = hits
            }
        }
        .task(id: active) {
            guard active, directory == nil, selectedServerID == nil else { return }
            do { directory = try model.fileDialogs.restoreDefaultBrowserFolder() }
            catch { failure = error.localizedDescription }
        }
        .task(id: "\(selectedServerID?.uuidString ?? "local")|\(directory?.path ?? "")|\(davFolder?.absoluteString ?? "")|\(expandSubfolders)|\(hideEmptyFolders)|\(reloadToken.uuidString)|\(active)") {
            guard active else { return }
            let location = "\(selectedServerID?.uuidString ?? "local")|\(directory?.path ?? "")|\(davFolder?.absoluteString ?? "")"
            if location != loadedLocation {
                directoryWatcher.stop()
                refreshing = false
                loadedLocation = location
                directoryRefreshPending = false
                expandedEntryID = nil
                expandedStacks.removeAll()
                collapsedSections.removeAll()
                selectedTags.removeAll()
                mediaTypeFilter = "all"
                availableTags = []
                entryTagsByID = [:]
                entrySearchIndexByID = [:]
                entries = []; displayedEntries = []; displayedStacks = []; displayedSections = []
                secondLevelMediaEntries = []; subtreeMediaEntries = []
            }
            if let pending = pendingSearchQuery {
                pendingSearchQuery = nil
                showSearch = true
                query = pending
                settledQuery = pending
            }
            if isWebDAV {
                await loadWebDAVFolder()
            } else {
                await loadLocalFolder()
            }
        }
    }

    private func handleRevealMediaItem(_ note: Notification) {
        guard let info = note.userInfo, let targetID = info["entryID"] as? String else { return }
        withAnimation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.06)) {
            selectedTags.removeAll()
            query = ""
            settledQuery = ""
            showSearch = false
        }
        pendingRevealEntryID = targetID
        if let folderURL = info["folderURL"] as? URL {
            selectedServerID = nil
            // If expandSubfolders is enabled and the current directory is the immediate parent of folderURL,
            // keep the current parent directory so the item is revealed directly in its 2nd-level subfolder section.
            let stdTargetFolder = folderURL.standardizedFileURL
            let stdCurrent = directory?.standardizedFileURL
            let isSecondLevelOfCurrent = expandSubfolders && stdCurrent != nil && stdTargetFolder.deletingLastPathComponent() == stdCurrent && stdTargetFolder != stdCurrent
            if !isSecondLevelOfCurrent && stdCurrent != stdTargetFolder {
                directory = stdTargetFolder
            } else {
                refreshDisplayedEntries()
            }
        } else if let davFolderURL = info["davFolderURL"] as? URL,
                  let creds = info["davCredentials"] as? NetworkServerCredentials {
            let targetHost = davFolderURL.host ?? URL(string: creds.address)?.host ?? ""
            if let matchedServer = servers.servers.first(where: { !$0.host.isEmpty && $0.host == targetHost }) {
                selectedServerID = matchedServer.id
            } else if selectedServerID == nil {
                selectedServerID = servers.lastSelected ?? servers.servers.first?.id ?? UUID()
            }
            davCredentials = creds
            if davFolder != davFolderURL {
                davFolder = davFolderURL
            } else {
                refreshDisplayedEntries()
            }
        }
    }

    private func performPendingRevealIfNeeded(using proxy: ScrollViewProxy) {
        guard let targetID = pendingRevealEntryID else { return }
        guard displayedEntries.contains(where: { $0.id == targetID }) else { return }
        pendingRevealEntryID = nil

        for section in displayedSections {
            if section.mediaEntries.contains(where: { $0.id == targetID }) {
                collapsedSections.remove(section.id)
            }
            for stack in section.stacks where stack.entries.count > 1 {
                if stack.entries.contains(where: { $0.id == targetID }) {
                    expandedStacks.insert(stack.id)
                }
            }
        }

        highlightDismissTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            highlightedEntryID = targetID
        }
        Task { @MainActor in
            await Task.yield()
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.30)) {
                proxy.scrollTo(targetID, anchor: .center)
            }
        }
        highlightDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2000))
            guard !Task.isCancelled, highlightedEntryID == targetID else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) {
                highlightedEntryID = nil
            }
        }
    }

    private func performPendingReturnScrollIfNeeded(using proxy: ScrollViewProxy) {
        guard pendingReturnScrollID != nil || pendingReturnFolderURL != nil else { return }
        guard !loading, !displayedEntries.isEmpty else { return }
        var matchedID: String? = nil
        if let targetID = pendingReturnScrollID, displayedEntries.contains(where: { $0.id == targetID }) {
            matchedID = targetID
        } else if let depURL = pendingReturnFolderURL {
            let stdDep = depURL.isFileURL ? depURL.standardizedFileURL : depURL
            if let folderEntry = displayedEntries.first(where: {
                $0.folder && (($0.url.isFileURL ? $0.url.standardizedFileURL : $0.url) == stdDep)
            }) {
                matchedID = folderEntry.id
            }
        }
        guard let scrollTarget = matchedID else { return }
        pendingReturnScrollID = nil
        pendingReturnFolderURL = nil
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(scrollTarget, anchor: .center)
        }
    }

    private func sortChoice(_ title: LocalizedStringKey, value: String) -> some View {
        Button { sortOrder = value } label: {
            Label(title, systemImage: sortOrder == value ? "checkmark" : "arrow.up.arrow.down")
        }
    }

    private func queuedItemID(for entry: BrowserEntry) -> Int64? {
        guard !entry.folder else { return nil }
        if entry.webDAVItem != nil {
            for row in model.queue {
                if let remote = model.remoteEntries[row.filename], remote.item.url == entry.url {
                    return row.id
                }
            }
            return nil
        }
        let stdPath = entry.url.standardizedFileURL.path
        return model.queue.first(where: {
            $0.filename == entry.url.path ||
            ($0.filename.hasPrefix("/") && URL(fileURLWithPath: $0.filename).standardizedFileURL.path == stdPath)
        })?.id
    }

    @ViewBuilder
    private func browserFooterBar(visible: [BrowserEntry]) -> some View {
        let mediaItems = visible.filter { !$0.folder }
        let folderCount = visible.filter(\.folder).count
        let totalBytes = mediaItems.compactMap(\.size).reduce(0, +)
        let isFiltered = !settledQuery.isEmpty || !selectedTags.isEmpty || mediaTypeFilter != "all"
        VStack(spacing: 0) {
            Divider().opacity(0.45)
            HStack(spacing: 8) {
                Group {
                    if isFiltered {
                        Text("\(visible.count) matching")
                    } else if folderCount > 0 && !mediaItems.isEmpty {
                        Text("\(mediaItems.count) media · \(folderCount) folders")
                    } else if !mediaItems.isEmpty {
                        Text("\(mediaItems.count) media")
                    } else {
                        Text("\(folderCount) folders")
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                if totalBytes > 0 {
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(SharedByteCountFormatter.format(totalBytes))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let firstMedia = mediaItems.first {
                    Button {
                        openEntry(firstMedia, siblingsOverride: mediaItems)
                    } label: {
                        Label("Play All", systemImage: "play.fill")
                            .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                    .help("Play all visible media in order")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private func browserPosterCard(_ entry: BrowserEntry) -> some View {
        let isCurrent = isEntryCurrentlyPlaying(entry)
        let queueID = queuedItemID(for: entry)
        let isQueued = queueID != nil
        let isHighlighted = highlightedEntryID == entry.id
        let savedPos = (!entry.folder && entry.url.isFileURL) ? model.playbackMemory.savedPosition(for: entry.url.path) : nil
        let pinned = entry.folder && isFolderPinned(entry.url)
        BrowserPosterCard(
            model: model,
            entry: entry,
            active: active,
            isCurrent: isCurrent,
            isQueued: isQueued,
            isHighlighted: isHighlighted,
            savedPosition: savedPos,
            duration: isCurrent ? model.duration : 0,
            isPinnedFolder: pinned,
            webDAVCredentials: davCredentials,
            remoteDeferred: entry.webDAVItem != nil && model.remoteMetadataDeferred,
            remoteRevision: entry.webDAVItem != nil ? model.metadataPriorityRevision : 0,
            onOpen: { openEntry(entry) },
            onPlayFromBeginning: (!entry.folder && entry.url.isFileURL) ? {
                model.open(entry.url, resume: false)
            } : nil,
            onPreview: { quickLookURL = entry.url },
            onEnqueue: { playNext in enqueueEntry(entry, playNext: playNext) },
            onPlayFolder: entry.folder && entry.url.isFileURL ? { playFolderEntry(entry) } : nil,
            onEnqueueFolder: entry.folder && entry.url.isFileURL ? { playNext in enqueueFolderEntry(entry, playNext: playNext) } : nil,
            onTogglePinFolder: entry.folder && entry.url.isFileURL ? { togglePinFolder(entry.url) } : nil,
            onRemoveFromQueue: (!isCurrent && queueID != nil) ? {
                if let id = queueID { model.removeQueueItem(id) }
            } : nil,
            onRename: entry.url.isFileURL ? { editingFile = entry.url; newFilename = entry.name } : nil,
            onTrash: entry.url.isFileURL ? { trashFile = entry.url } : nil
        )
        .equatable()
        .disabled(fileBusy || loading)
    }

    @ViewBuilder
    private func browserRow(_ entry: BrowserEntry, inNamedSection: Bool = false, inStackedSeries: Bool = false, stackGroupID: String? = nil) -> some View {
        let isCurrent = isEntryCurrentlyPlaying(entry)
        let queueID = queuedItemID(for: entry)
        let isQueued = queueID != nil
        let isHighlighted = highlightedEntryID == entry.id
        let isExpanded = expandedEntryID == entry.id
        let savedPos = (!entry.folder && entry.url.isFileURL) ? model.playbackMemory.savedPosition(for: entry.url.path) : nil
        let pinned = entry.folder && isFolderPinned(entry.url)
        BrowserEntryRow(
            duration: isCurrent ? model.duration : 0,
            remoteDeferred: entry.webDAVItem != nil && model.remoteMetadataDeferred,
            remoteRevision: entry.webDAVItem != nil ? model.metadataPriorityRevision : 0,
            browserRevision: browserRevision,
            searchQuery: settledQuery,
            model: model,
            entry: entry,
            detailed: detailedView,
            active: active,
            isCurrent: isCurrent,
            isQueued: isQueued,
            isHighlighted: isHighlighted,
            showsRelativeFolder: !inNamedSection,
            isExpanded: isExpanded,
            inStackedSeries: inStackedSeries,
            stackGroupID: stackGroupID,
            savedPosition: savedPos,
            isPinnedFolder: pinned,
            webDAVCredentials: davCredentials,
            onSingleClick: {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.04)) {
                    expandedEntryID = (expandedEntryID == entry.id) ? nil : entry.id
                }
            },
            onOpen: { openEntry(entry) },
            onPlayFromBeginning: (!entry.folder && entry.url.isFileURL) ? {
                model.open(entry.url, resume: false)
            } : nil,
            onPreview: { quickLookURL = entry.url },
            onEnqueue: { playNext in enqueueEntry(entry, playNext: playNext) },
            onPlayFolder: entry.folder && entry.url.isFileURL ? { playFolderEntry(entry) } : nil,
            onEnqueueFolder: entry.folder && entry.url.isFileURL ? { playNext in enqueueFolderEntry(entry, playNext: playNext) } : nil,
            onTogglePinFolder: entry.folder && entry.url.isFileURL ? { togglePinFolder(entry.url) } : nil,
            onRemoveFromQueue: (!isCurrent && queueID != nil) ? {
                if let id = queueID { model.removeQueueItem(id) }
            } : nil,
            onRename: entry.url.isFileURL ? { editingFile = entry.url; newFilename = entry.name } : nil,
            onTrash: entry.url.isFileURL ? { trashFile = entry.url } : nil
        )
        .equatable()
        .disabled(fileBusy || loading)
    }

    @ViewBuilder
    private func tagCapsule(title: String, count: Int?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                if let count {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                }
            }
            .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.88))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(selected ? Color.accentColor.opacity(0.88) : Color.primary.opacity(0.08))
            )
            .overlay(
                Capsule()
                    .strokeBorder(selected ? Color.white.opacity(0.22) : Color.white.opacity(0.10), lineWidth: 0.5)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func chooseLocalFolder() {
        model.fileDialogs.importFiles(title: "Choose Folder", types: [.folder]) { result in
            if case .success(let urls) = result, let picked = urls.first {
                navigate(to: .local(picked))
            }
        }
    }

    private func selectWebDAVServer(_ id: UUID, initialFolder: URL? = nil) {
        selectedServerID = id
        failure = ""
        entries = []
        secondLevelMediaEntries = []
        do {
            let creds = try servers.credentials(for: id)
            var rootURL = try NetworkMediaRequest.parse(creds.address, webDAV: true)
            if !rootURL.path.hasSuffix("/") { rootURL.appendPathComponent("") }
            davCredentials = creds
            davRootPath = rootURL.path.isEmpty ? "/" : rootURL.path
            if let initialFolder {
                davFolder = initialFolder
            } else {
                let key = RemoteBrowserMemory.davKey(rootURL, user: creds.username, password: creds.password)
                if let remembered = RemoteBrowserMemory.davPosition(for: key) {
                    davFolder = remembered
                } else {
                    davFolder = rootURL
                }
            }
            servers.select(id)
        } catch {
            davCredentials = nil
            davFolder = nil
            failure = error.localizedDescription
        }
    }

    private func goUp() {
        if isWebDAV, let id = selectedServerID {
            guard let current = davFolder, canGoUp else { return }
            var parent = current.deletingLastPathComponent()
            if !parent.path.hasSuffix("/") { parent.appendPathComponent("") }
            navigate(to: .webDAV(id, parent), restoreReturnAnchor: true, departingFolderURL: current)
        } else {
            guard let current = directory, canGoUp else { return }
            navigate(to: .local(current.deletingLastPathComponent()), restoreReturnAnchor: true, departingFolderURL: current)
        }
    }

    private func isEntryCurrentlyPlaying(_ entry: BrowserEntry) -> Bool {
        guard !entry.folder else { return false }
        if entry.webDAVItem != nil {
            if let activeRemote = model.remoteEntries[model.path] {
                return activeRemote.item.url == entry.url
            }
            return false
        }
        return model.path == entry.url.path
    }

    private func openEntry(_ entry: BrowserEntry, siblingsOverride: [BrowserEntry]? = nil) {
        if entry.folder {
            if let current = currentLocation {
                folderReturnAnchorByLocation[current] = entry.id
            }
            query = ""
            if isWebDAV, let id = selectedServerID {
                var nextURL = entry.url
                if !nextURL.path.hasSuffix("/") { nextURL.appendPathComponent("") }
                navigate(to: .webDAV(id, nextURL))
            } else {
                navigate(to: .local(entry.url))
            }
            return
        }
        if let davItem = entry.webDAVItem, let creds = davCredentials {
            let siblings = (siblingsOverride ?? displayedEntries).filter { !$0.folder }.compactMap(\.webDAVItem)
            let useExplicitOrder = siblingsOverride != nil || expandSubfolders || !selectedTags.isEmpty || !settledQuery.isEmpty || sortOrder != "name"
            model.openWebDAV(
                davItem,
                siblings: siblings.isEmpty ? [davItem] : siblings,
                credentials: NetworkServerCredentials(
                    address: davFolder?.absoluteString ?? creds.address,
                    username: creds.username,
                    password: creds.password
                ),
                append: false,
                explicitItems: useExplicitOrder && model.autoQueueFolder && !siblings.isEmpty ? siblings : nil
            )
        } else if entry.url.isFileURL {
            let siblingURLs = (siblingsOverride ?? displayedEntries).filter { !$0.folder && $0.url.isFileURL }.map(\.url)
            model.openFromBrowser(entry.url, siblingURLs: siblingURLs)
        } else {
            model.open(entry.url)
        }
    }

    private func playSection(_ section: BrowserMediaSection) {
        guard let first = section.mediaEntries.first else { return }
        openEntry(first, siblingsOverride: section.mediaEntries)
    }

    private func enqueueSection(_ section: BrowserMediaSection, playNext: Bool) {
        let media = section.mediaEntries
        guard !media.isEmpty else { return }
        if let creds = davCredentials, isWebDAV {
            let davItems = media.compactMap(\.webDAVItem)
            guard !davItems.isEmpty else { return }
            let origin = RemoteMediaOrigin.webDAV(
                .init(
                    address: davFolder?.absoluteString ?? creds.address,
                    username: creds.username,
                    password: creds.password
                )
            )
            if playNext {
                model.playNextRemoteBatch(davItems, origin: origin)
            } else {
                model.appendRemoteBatch(davItems, origin: origin)
            }
        } else {
            let urls = media.filter { $0.url.isFileURL }.map(\.url)
            guard !urls.isEmpty else { return }
            if playNext {
                model.playNextLocalFiles(urls)
            } else {
                model.openFiles(urls, append: true)
            }
        }
    }

    private func playFolderEntry(_ folderEntry: BrowserEntry) {
        guard folderEntry.folder, folderEntry.url.isFileURL else { return }
        model.openFiles([folderEntry.url], append: false)
    }

    private func enqueueFolderEntry(_ folderEntry: BrowserEntry, playNext: Bool) {
        guard folderEntry.folder, folderEntry.url.isFileURL else { return }
        if playNext {
            model.playNextLocalFiles([folderEntry.url])
        } else {
            model.openFiles([folderEntry.url], append: true)
        }
    }

    private func enqueueEntry(_ entry: BrowserEntry, playNext: Bool) {
        guard !entry.folder else { return }
        if let davItem = entry.webDAVItem, let creds = davCredentials {
            let origin = RemoteMediaOrigin.webDAV(
                .init(
                    address: davFolder?.absoluteString ?? creds.address,
                    username: creds.username,
                    password: creds.password
                )
            )
            if playNext {
                model.playNextRemoteBatch([davItem], origin: origin)
            } else {
                model.appendRemoteBatch([davItem], origin: origin)
            }
        } else if entry.url.isFileURL {
            if playNext {
                model.playNextLocalFiles([entry.url])
            } else {
                model.openFiles([entry.url], append: true)
            }
        }
    }

    /// Lightweight short-circuit check for whether a local folder contains playable media within 2 levels.
    nonisolated private static func folderContainsMedia(_ folder: URL, maxDepth: Int = 2) -> Bool {
        var stack: [(URL, Int)] = [(folder, 0)]
        var visitedDirs = 0
        while let (current, depth) = stack.popLast() {
            if Task.isCancelled { return true }
            visitedDirs += 1
            if visitedDirs > 48 { return true }
            let children = BrowserDirectoryIndex.files(current)
            var checked = 0
            for child in children {
                checked += 1
                if checked > 250 { break }
                if FolderMedia.extensions.contains(child.pathExtension.lowercased()) {
                    if (try? child.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                        return true
                    }
                } else if depth + 1 < maxDepth,
                          let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]),
                          vals.isDirectory == true, vals.isSymbolicLink != true, vals.isPackage != true {
                    stack.append((child, depth + 1))
                }
            }
        }
        return false
    }

    private func loadLocalFolder() async {
        guard let directory else { return }
        let shouldExpandSubfolders = expandSubfolders
        let shouldHideEmptyFolders = hideEmptyFolders
        failure = ""
        let wasEmpty = entries.isEmpty && secondLevelMediaEntries.isEmpty
        loading = wasEmpty
        refreshing = true
        // Subscribe before scanning so a write during the read triggers another snapshot.
        directoryWatcher.watch([directory] + (shouldExpandSubfolders ? entries.filter(\.folder).map(\.url) : []))

        // Kick off live filesystem scan concurrently while we perform 0-I/O SQLite cold-start hydration.
        let read = Task.detached(priority: .utility) { () throws -> (root: [BrowserEntry], secondLevel: [BrowserEntry]) in
            let keys: [URLResourceKey] = [
                .isDirectoryKey, .isRegularFileKey, .fileSizeKey,
                .creationDateKey, .contentModificationDateKey,
                .isSymbolicLinkKey, .isPackageKey
            ]
            let urls = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
            var nfoByBase: [String: URL] = [:]
            var movieNFO: URL? = nil
            for url in urls where url.pathExtension.lowercased() == "nfo" {
                let base = url.deletingPathExtension().lastPathComponent.lowercased()
                nfoByBase[base] = url
                if base == "movie" { movieNFO = url }
            }
            let playableCount = urls.filter { FolderMedia.extensions.contains($0.pathExtension.lowercased()) }.count
            var childFolders: [URL] = []
            let rootEntries = try urls.compactMap { url -> BrowserEntry? in
                try Task.checkCancellation()
                let values = try url.resourceValues(forKeys: Set(keys))
                let folder = values.isDirectory == true
                guard folder || (values.isRegularFile == true && FolderMedia.extensions.contains(url.pathExtension.lowercased())) else {
                    return nil
                }
                if folder {
                    if shouldHideEmptyFolders, values.isSymbolicLink != true, values.isPackage != true,
                       !Self.folderContainsMedia(url) {
                        return nil
                    }
                    if values.isSymbolicLink != true, values.isPackage != true {
                        childFolders.append(url)
                    }
                }
                let base = url.deletingPathExtension().lastPathComponent.lowercased()
                let matchedNFO = folder ? nil : (nfoByBase[base] ?? (playableCount <= 2 ? movieNFO : nil))
                if let matchedNFO, let parsed = MediaNFOCache.indexedLocalMetadata(matchedNFO) {
                    MediaNFOCache.shared.store(url.path, value: parsed)
                }
                return BrowserEntry(
                    id: url.path,
                    url: url,
                    name: url.lastPathComponent,
                    folder: folder,
                    size: values.fileSize.map(Int64.init),
                    webDAVItem: nil,
                    nfoURL: matchedNFO, created: values.creationDate, modified: values.contentModificationDate
                )
            }.sorted { a, b in
                if a.folder != b.folder { return a.folder }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }

            var extractedSecondLevel: [BrowserEntry] = []
            if shouldExpandSubfolders {
                let sortedFolders = childFolders.sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                for subfolderURL in sortedFolders {
                    try Task.checkCancellation()
                    let subName = subfolderURL.lastPathComponent
                    let subURLs = (try? FileManager.default.contentsOfDirectory(
                        at: subfolderURL,
                        includingPropertiesForKeys: keys,
                        options: [.skipsHiddenFiles, .skipsPackageDescendants]
                    )) ?? []
                    var subNFOByBase: [String: URL] = [:]
                    var subMovieNFO: URL? = nil
                    for u in subURLs where u.pathExtension.lowercased() == "nfo" {
                        let base = u.deletingPathExtension().lastPathComponent.lowercased()
                        subNFOByBase[base] = u
                        if base == "movie" { subMovieNFO = u }
                    }
                    let subPlayableCount = subURLs.filter { FolderMedia.extensions.contains($0.pathExtension.lowercased()) }.count
                    for u in subURLs {
                        try Task.checkCancellation()
                        guard let subValues = try? u.resourceValues(forKeys: Set(keys)),
                              subValues.isDirectory != true,
                              subValues.isRegularFile == true,
                              subValues.isSymbolicLink != true,
                              FolderMedia.extensions.contains(u.pathExtension.lowercased()) else {
                            // Strictly ignore 3rd-level folders and non-media files.
                            continue
                        }
                        let base = u.deletingPathExtension().lastPathComponent.lowercased()
                        let matchedNFO = subNFOByBase[base] ?? (subPlayableCount <= 2 ? subMovieNFO : nil)
                        if let matchedNFO, let parsed = MediaNFOCache.indexedLocalMetadata(matchedNFO) {
                            MediaNFOCache.shared.store(u.path, value: parsed)
                        }
                        extractedSecondLevel.append(
                            BrowserEntry(
                                id: u.path,
                                url: u,
                                name: u.lastPathComponent,
                                folder: false,
                                size: subValues.fileSize.map(Int64.init),
                                webDAVItem: nil,
                                nfoURL: matchedNFO,
                                relativeFolder: subName,
                                created: subValues.creationDate,
                                modified: subValues.contentModificationDate
                            )
                        )
                    }
                }
            }
            return (rootEntries, extractedSecondLevel)
        }

        // 0-I/O cold-start hydration: render poster wall, durations, HDR badges, tags & search index
        // directly from SQLite before `contentsOfDirectory` finishes.
        let cachedFTS = await MediaLibraryFTSIndex.shared.loadCachedDirectoryIndex(dirPath: directory.path)
        let cachedDisplayByID = Dictionary(cachedFTS.displayRows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var hydratedFromSQLite = false
        if !Task.isCancelled, self.directory == directory, !isWebDAV {
            if entrySearchIndexByID.isEmpty, !cachedFTS.searchIndexByID.isEmpty {
                entrySearchIndexByID = cachedFTS.searchIndexByID
            }
            if entryTagsByID.isEmpty, !cachedFTS.tagsByID.isEmpty {
                entryTagsByID = cachedFTS.tagsByID
                if availableTags.isEmpty {
                    var counts: [String: Int] = [:]
                    for tagSet in cachedFTS.tagsByID.values {
                        for key in tagSet { counts[key, default: 0] += 1 }
                    }
                    availableTags = counts.map { key, count in
                        BrowserTagSummary(key: key, display: key.localizedCapitalized, count: count)
                    }.sorted { a, b in
                        if a.count != b.count { return a.count > b.count }
                        return a.display.localizedStandardCompare(b.display) == .orderedAscending
                    }
                }
            }
            if wasEmpty, !cachedFTS.displayRows.isEmpty {
                let stdRootPath = directory.standardizedFileURL.path
                var hydratedRoot: [BrowserEntry] = []
                var hydratedSecond: [BrowserEntry] = []
                for row in cachedFTS.displayRows {
                    let itemURL = URL(fileURLWithPath: row.id, isDirectory: row.isFolder)
                    let parentURL = itemURL.deletingLastPathComponent().standardizedFileURL
                    let modDate = row.mtime > 0 ? Date(timeIntervalSince1970: row.mtime) : nil
                    if parentURL.path == stdRootPath {
                        hydratedRoot.append(BrowserEntry(
                            id: row.id,
                            url: itemURL,
                            name: row.name,
                            folder: row.isFolder,
                            size: row.size,
                            webDAVItem: nil,
                            modified: modDate,
                            cachedDuration: row.duration,
                            cachedHDRBadge: row.hdrBadge,
                            cachedResumePos: row.resumePos
                        ))
                    } else if shouldExpandSubfolders, !row.isFolder,
                              parentURL.deletingLastPathComponent().standardizedFileURL.path == stdRootPath {
                        hydratedSecond.append(BrowserEntry(
                            id: row.id,
                            url: itemURL,
                            name: row.name,
                            folder: false,
                            size: row.size,
                            webDAVItem: nil,
                            relativeFolder: parentURL.lastPathComponent,
                            modified: modDate,
                            cachedDuration: row.duration,
                            cachedHDRBadge: row.hdrBadge,
                            cachedResumePos: row.resumePos
                        ))
                    }
                }
                hydratedRoot.sort { a, b in
                    if a.folder != b.folder { return a.folder }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                if !hydratedRoot.isEmpty {
                    entries = hydratedRoot
                    if !hydratedSecond.isEmpty { secondLevelMediaEntries = hydratedSecond }
                    loading = false
                    hydratedFromSQLite = true
                }
            }
        }

        do {
            let result = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
            guard !Task.isCancelled else { return }
            guard self.directory == directory, !isWebDAV else { return }
            let attachCached: (BrowserEntry) -> BrowserEntry = { entry in
                guard let cached = cachedDisplayByID[entry.id] else { return entry }
                var copy = entry
                copy.cachedDuration = cached.duration
                copy.cachedHDRBadge = cached.hdrBadge
                copy.cachedResumePos = cached.resumePos
                return copy
            }
            let enrichedRoot = result.root.map(attachCached)
            let enrichedSecond = result.secondLevel.map(attachCached)
            let old = Dictionary((entries + secondLevelMediaEntries).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let fresh = Dictionary((enrichedRoot + enrichedSecond).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if !hydratedFromSQLite {
                for (id, previous) in old {
                    guard let current = fresh[id] else {
                        ThumbnailImageCache.shared.remove(id)
                        MediaNFOCache.shared.invalidateLocalPath(id)
                        continue
                    }
                    if previous.size != current.size || previous.modified != current.modified || previous.nfoURL != current.nfoURL {
                        ThumbnailImageCache.shared.remove(id)
                        MediaNFOCache.shared.invalidateLocalPath(id)
                    }
                }
            }
            if entries != enrichedRoot { entries = enrichedRoot }
            if secondLevelMediaEntries != enrichedSecond { secondLevelMediaEntries = enrichedSecond }
            if let id = expandedEntryID, old[id] != nil, fresh[id] == nil { expandedEntryID = nil }
            directoryWatcher.watch([directory] + (shouldExpandSubfolders ? enrichedRoot.filter(\.folder).map(\.url) : []))
            loading = false
            await scanLocalFolderTreeForTags(root: directory)
            if !Task.isCancelled { refreshing = false }
        } catch {
            guard !Task.isCancelled else { return }
            directoryWatcher.stop()
            failure = String(localized: "Unable to read this folder. Choose Folder to grant access.")
            loading = false; refreshing = false
        }
    }

    /// Recursively scans the current folder and its subfolders for playable media and `.nfo` files,
    /// populating `MediaNFOCache.shared` and building the tag capsule filter index.
    private func scanLocalFolderTreeForTags(root: URL) async {
        let scanTask = Task.detached(priority: .utility) { () -> (media: [BrowserEntry], tagsByID: [String: Set<String>], searchIndexByID: [String: String], summaries: [BrowserTagSummary]) in
            let rootPath = root.standardizedFileURL.path
            var filesByDir: [URL: [URL]] = [:]
            var sizesByURL: [URL: Int64] = [:]
            var totalFiles = 0, visitedEntries = 0
            var pending: [(URL, Int)] = [(root.standardizedFileURL, 0)]
            scan: while let (folder, depth) = pending.popLast() {
                for next in BrowserDirectoryIndex.files(folder) {
                    guard !Task.isCancelled else { return ([], [:], [:], []) }
                    visitedEntries += 1
                    if visitedEntries > 20_000 { break scan }
                    guard let values = try? next.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey, .isPackageKey]) else { continue }
                    if values.isDirectory == true {
                        if depth < 6 && values.isSymbolicLink != true && values.isPackage != true { pending.append((next, depth + 1)) }
                        continue
                    }
                    guard values.isRegularFile == true else { continue }
                    let ext = next.pathExtension.lowercased()
                    guard ext == "nfo" || FolderMedia.extensions.contains(ext) else { continue }
                    let dir = next.deletingLastPathComponent().standardizedFileURL
                    filesByDir[dir, default: []].append(next)
                    if let size = values.fileSize { sizesByURL[next] = Int64(size) }
                    totalFiles += 1
                    if totalFiles >= 2000 { break scan }
                }
            }

            var allMedia: [BrowserEntry] = []
            var tagsByID: [String: Set<String>] = [:]
            var searchIndexByID: [String: String] = [:]
            var displayByKey: [String: String] = [:]
            var countsByKey: [String: Int] = [:]
            var folderNFOCache: [URL: MediaNFOMetadata?] = [:]

            func folderNFO(for dir: URL, files: [URL]) -> MediaNFOMetadata? {
                if let existing = folderNFOCache[dir] { return existing }
                for name in ["tvshow.nfo", "movie.nfo", "\(dir.lastPathComponent.lowercased()).nfo"] {
                    if let match = files.first(where: { $0.lastPathComponent.lowercased() == name }),
                       let parsed = MediaNFOCache.indexedLocalMetadata(match) {
                        folderNFOCache[dir] = parsed
                        return parsed
                    }
                }
                if dir != root.standardizedFileURL {
                    let parent = dir.deletingLastPathComponent().standardizedFileURL
                    if let parentFiles = filesByDir[parent],
                       let match = parentFiles.first(where: { $0.lastPathComponent.lowercased() == "tvshow.nfo" }),
                       let parsed = MediaNFOCache.indexedLocalMetadata(match) {
                        folderNFOCache[dir] = parsed
                        return parsed
                    }
                }
                folderNFOCache[dir] = nil
                return nil
            }

            let sortedDirs = filesByDir.keys.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            for dir in sortedDirs {
                if Task.isCancelled { return ([], [:], [:], []) }
                let urls = filesByDir[dir] ?? []
                var nfoByBase: [String: URL] = [:]
                var movieNFO: URL? = nil
                for u in urls where u.pathExtension.lowercased() == "nfo" {
                    let base = u.deletingPathExtension().lastPathComponent.lowercased()
                    nfoByBase[base] = u
                    if base == "movie" { movieNFO = u }
                }
                let mediaURLs = urls.filter { FolderMedia.extensions.contains($0.pathExtension.lowercased()) }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                let playableCount = mediaURLs.count
                let inheritedNFO = folderNFO(for: dir, files: urls)

                let dirPath = dir.path
                let relFolder: String?
                if dirPath == rootPath {
                    relFolder = nil
                } else if dirPath.hasPrefix(rootPath + "/") {
                    relFolder = String(dirPath.dropFirst(rootPath.count + 1))
                } else {
                    relFolder = dir.lastPathComponent
                }

                for mediaURL in mediaURLs {
                    if Task.isCancelled { return ([], [:], [:], []) }
                    let base = mediaURL.deletingPathExtension().lastPathComponent.lowercased()
                    let matchedNFOURL = nfoByBase[base] ?? (playableCount <= 2 ? movieNFO : nil)
                    let entryID = mediaURL.path
                    let entry = BrowserEntry(
                        id: entryID,
                        url: mediaURL,
                        name: mediaURL.lastPathComponent,
                        folder: false,
                        size: sizesByURL[mediaURL],
                        webDAVItem: nil,
                        nfoURL: matchedNFOURL,
                        relativeFolder: relFolder,
                        created: (try? mediaURL.resourceValues(forKeys: [.creationDateKey]))?.creationDate,
                        modified: (try? mediaURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    )
                    allMedia.append(entry)

                    var resolvedNFO: MediaNFOMetadata? = nil
                    if let matchedNFOURL,
                              let parsed = MediaNFOCache.indexedLocalMetadata(matchedNFOURL) {
                        resolvedNFO = parsed
                        MediaNFOCache.shared.store(entryID, value: resolvedNFO)
                    }

                    // Merge item NFO tags/genres & searchable metadata with show/folder-level NFO
                    var combinedLabels: [String] = []
                    var searchChunks: [String] = []
                    if let resolvedNFO {
                        combinedLabels.append(contentsOf: resolvedNFO.genres)
                        combinedLabels.append(contentsOf: resolvedNFO.tags)
                        let text = resolvedNFO.searchableText
                        if !text.isEmpty { searchChunks.append(text) }
                    }
                    if let inheritedNFO {
                        combinedLabels.append(contentsOf: inheritedNFO.genres)
                        combinedLabels.append(contentsOf: inheritedNFO.tags)
                        let text = inheritedNFO.searchableText
                        if !text.isEmpty { searchChunks.append(text) }
                    }
                    if !searchChunks.isEmpty {
                        searchIndexByID[entryID] = searchChunks.joined(separator: "\n")
                    }

                    if !combinedLabels.isEmpty {
                        var itemKeys: Set<String> = []
                        for rawLabel in combinedLabels {
                            let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { continue }
                            let key = trimmed.lowercased()
                            if itemKeys.insert(key).inserted {
                                if displayByKey[key] == nil {
                                    displayByKey[key] = trimmed
                                }
                                countsByKey[key, default: 0] += 1
                            }
                        }
                        if !itemKeys.isEmpty {
                            tagsByID[entryID] = itemKeys
                        }
                    }
                }
            }

            let summaries = countsByKey.map { key, count in
                BrowserTagSummary(key: key, display: displayByKey[key] ?? key, count: count)
            }.sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                return a.display.localizedStandardCompare(b.display) == .orderedAscending
            }
            return (allMedia, tagsByID, searchIndexByID, summaries)
        }

        let result = await withTaskCancellationHandler {
            await scanTask.value
        } onCancel: {
            scanTask.cancel()
        }
        guard !Task.isCancelled, !isWebDAV, directory == root else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
            if subtreeMediaEntries != result.media { subtreeMediaEntries = result.media }
            if entryTagsByID != result.tagsByID { entryTagsByID = result.tagsByID }
            if entrySearchIndexByID != result.searchIndexByID { entrySearchIndexByID = result.searchIndexByID }
            if availableTags != result.summaries { availableTags = result.summaries }
        }
        let dirPath = root.path
        let rootFolderRows = entries.filter(\.folder).map { folder in
            MediaLibraryFTSIndex.IndexRow(
                id: folder.id,
                name: folder.name,
                searchText: "",
                tags: [],
                mtime: folder.modified?.timeIntervalSince1970 ?? 0,
                fileSize: -1,
                isFolder: true
            )
        }
        let mediaRows = result.media.map { entry -> MediaLibraryFTSIndex.IndexRow in
            let cachedThumb = ThumbnailImageCache.shared.lookup(entry.id)
            let hay = entry.name.lowercased()
            let hdrBadge: String
            if hay.contains("dovi") || hay.contains("dolby") || hay.contains(".dv.") { hdrBadge = "DV" }
            else if hay.contains("hdr") || hay.contains("hlg") || hay.contains("pq10") { hdrBadge = "HDR" }
            else if hay.contains("2160p") || hay.contains("4k") || hay.contains("uhd") { hdrBadge = "4K" }
            else { hdrBadge = "" }
            let savedPos = model.playbackMemory.savedPosition(for: entry.id) ?? 0
            return MediaLibraryFTSIndex.IndexRow(
                id: entry.id,
                name: entry.name,
                searchText: result.searchIndexByID[entry.id] ?? "",
                tags: Array(result.tagsByID[entry.id] ?? []),
                mtime: entry.modified?.timeIntervalSince1970 ?? 0,
                duration: cachedThumb?.duration ?? entry.cachedDuration ?? 0,
                hdrBadge: hdrBadge,
                resumePos: savedPos,
                fileSize: entry.size ?? cachedThumb?.size ?? -1,
                isFolder: false
            )
        }
        let rows = rootFolderRows + mediaRows
        Task.detached(priority: .utility) {
            await MediaLibraryFTSIndex.shared.upsertDirectory(dirPath: dirPath, rows: rows)
        }
    }

    @ViewBuilder
    private var globalSearchContentView: some View {
        if globalSearchHits.isEmpty {
            ContentUnavailableView.search(text: settledQuery)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(globalSearchHits) { hit in
                        switch hit.source {
                        case .local:
                            let fileURL = URL(fileURLWithPath: hit.id)
                            let folderURL = fileURL.deletingLastPathComponent()
                            let isAudio = FolderMedia.audioExtensions.contains(fileURL.pathExtension.lowercased())
                            let isCurrent = model.path == hit.id
                            HStack(spacing: 8) {
                                Button {
                                    model.open(fileURL)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: isCurrent ? "play.fill" : (isAudio ? "music.note" : "film"))
                                            .font(.caption)
                                            .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                                            .frame(width: 18)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(hit.name)
                                                .font(.callout.weight(isCurrent ? .semibold : .regular))
                                                .lineLimit(1)
                                            Text(folderURL.lastPathComponent)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    globalSearchScope = false
                                    query = ""
                                    settledQuery = ""
                                    mediaServerStore.clear()
                                    navigate(to: .local(folderURL))
                                } label: {
                                    Image(systemName: "folder")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .help(folderURL.path)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isCurrent ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.03))
                            )
                            .contextMenu {
                                Button("Play", systemImage: "play.fill") {
                                    model.open(fileURL)
                                }
                                Button("Play Next", systemImage: "text.insert") {
                                    model.playNextLocalFiles([fileURL])
                                }
                                Button("Add to Queue", systemImage: "text.badge.plus") {
                                    model.openFiles([fileURL], append: true)
                                }
                                Divider()
                                Button("Open Folder", systemImage: "folder") {
                                    globalSearchScope = false
                                    query = ""
                                    settledQuery = ""
                                    mediaServerStore.clear()
                                    navigate(to: .local(folderURL))
                                }
                                Button("Show in Finder", systemImage: "finder") {
                                    model.showInFinder(path: hit.id)
                                }
                            }

                        case .remote(let serverID, let serverName, let serverKind, let itemID, let subtitle, let isContainer, let containerKey, let duration, let resumePos):
                            let metaLine = subtitle.isEmpty ? "\(serverKind) · \(serverName)" : "\(serverKind) · \(serverName) · \(subtitle)"
                            HStack(spacing: 8) {
                                Button {
                                    globalSearchScope = false
                                    query = ""
                                    settledQuery = ""
                                    if isContainer { selectedServerID = nil }
                                    mediaServerStore.openRemoteSearchHit(
                                        serverID: serverID,
                                        itemID: itemID,
                                        title: hit.name,
                                        isContainer: isContainer,
                                        containerKey: containerKey,
                                        duration: duration,
                                        resumePos: resumePos,
                                        model: model
                                    )
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: isContainer ? "folder.fill" : "play.tv")
                                            .font(.caption)
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 18)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(hit.name)
                                                .font(.callout)
                                                .lineLimit(1)
                                            Text(metaLine)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.primary.opacity(0.03))
                            )
                            .contextMenu {
                                Button(isContainer ? "Open" : "Play", systemImage: isContainer ? "folder" : "play.fill") {
                                    globalSearchScope = false
                                    query = ""
                                    settledQuery = ""
                                    if isContainer { selectedServerID = nil }
                                    mediaServerStore.openRemoteSearchHit(
                                        serverID: serverID,
                                        itemID: itemID,
                                        title: hit.name,
                                        isContainer: isContainer,
                                        containerKey: containerKey,
                                        duration: duration,
                                        resumePos: resumePos,
                                        model: model
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            VStack(spacing: 0) {
                Divider().opacity(0.45)
                HStack(spacing: 8) {
                    Text("\(globalSearchHits.count) indexed matches")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder
    private var mediaServerContentView: some View {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filteredItems: [MediaServerItem] = trimmedQuery.isEmpty
            ? mediaServerStore.items
            : mediaServerStore.items.filter {
                $0.title.lowercased().contains(trimmedQuery) ||
                $0.subtitle.lowercased().contains(trimmedQuery) ||
                ($0.overview?.lowercased().contains(trimmedQuery) ?? false)
            }
        if mediaServerStore.loading {
            VStack(spacing: 8) {
                Spacer()
                ProgressView().controlSize(.small)
                Text("Loading library…").font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if !mediaServerStore.error.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Text(mediaServerStore.error).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Retry", systemImage: "arrow.clockwise") { mediaServerStore.reload() }
                    .controlSize(.small)
                Spacer()
            }
            .padding(14)
            .frame(maxWidth: .infinity)
        } else if filteredItems.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "play.tv").font(.title2).foregroundStyle(.secondary)
                Text(trimmedQuery.isEmpty ? "No items found" : "No matches for \"\(query)\"")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                if viewMode == "grid" {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 118, maximum: 156), spacing: 10)], spacing: 12) {
                        ForEach(filteredItems) { item in
                            mediaServerPosterCard(item)
                        }
                    }
                    .padding(12)
                } else {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredItems) { item in
                            mediaServerListRow(item)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private func mediaServerPosterCard(_ item: MediaServerItem) -> some View {
        Button {
            if item.isContainer {
                mediaServerStore.openContainer(item)
            } else {
                mediaServerStore.play(item, model: model, append: false)
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                        .overlay {
                            if let posterURL = item.posterURL {
                                AsyncImage(url: posterURL) { phase in
                                    switch phase {
                                    case .success(let image):
                                        image.resizable().scaledToFill()
                                    default:
                                        Image(systemName: item.isContainer ? "folder.fill" : "film")
                                            .font(.title2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            } else {
                                Image(systemName: item.isContainer ? "folder.fill" : "film")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    if let rating = item.rating, rating > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "star.fill").font(.system(size: 8))
                            Text(String(format: "%.1f", rating)).font(.caption2.monospacedDigit().weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.68), in: Capsule())
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }

                    if let resume = item.resumePositionSeconds, let dur = item.durationSeconds, dur > 30, resume > 10 {
                        let fraction = min(1.0, max(0.0, resume / dur))
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.black.opacity(0.45))
                                Rectangle().fill(Color.accentColor).frame(width: geo.size.width * fraction)
                            }
                        }
                        .frame(height: 3)
                    }
                }
                Text(item.title)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.overview ?? item.title)
        .contextMenu {
            if !item.isContainer {
                Button("Play", systemImage: "play.fill") {
                    mediaServerStore.play(item, model: model, append: false)
                }
                Button("Add to Queue", systemImage: "text.badge.plus") {
                    mediaServerStore.play(item, model: model, append: true)
                }
            }
        }
    }

    private func mediaServerListRow(_ item: MediaServerItem) -> some View {
        Button {
            if item.isContainer {
                mediaServerStore.openContainer(item)
            } else {
                mediaServerStore.play(item, model: model, append: false)
            }
        } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
                    .frame(width: 38, height: 54)
                    .overlay {
                        if let posterURL = item.posterURL {
                            AsyncImage(url: posterURL) { phase in
                                if case .success(let image) = phase {
                                    image.resizable().scaledToFill()
                                } else {
                                    Image(systemName: item.isContainer ? "folder.fill" : "film")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Image(systemName: item.isContainer ? "folder.fill" : "film")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title).font(.callout.weight(.medium)).lineLimit(1)
                        if let rating = item.rating, rating > 0 {
                            Text(String(format: "★ %.1f", rating))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.orange)
                        }
                    }
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let overview = item.overview, !overview.isEmpty {
                        Text(overview).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    if let resume = item.resumePositionSeconds, let dur = item.durationSeconds, dur > 30, resume > 10 {
                        ProgressView(value: min(1.0, max(0.0, resume / dur)))
                            .controlSize(.mini)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: item.isContainer ? "chevron.right" : "play.circle")
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !item.isContainer {
                Button("Play", systemImage: "play.fill") {
                    mediaServerStore.play(item, model: model, append: false)
                }
                Button("Add to Queue", systemImage: "text.badge.plus") {
                    mediaServerStore.play(item, model: model, append: true)
                }
            }
        }
    }

    private func loadWebDAVFolder() async {
        guard let folderURL = davFolder, let creds = davCredentials else { return }
        let shouldExpandSubfolders = expandSubfolders
        failure = ""; loading = true
        var normalized = folderURL
        if !normalized.path.hasSuffix("/") { normalized.appendPathComponent("") }
        let cacheKey = RemoteBrowserMemory.davKey(normalized, user: creds.username, password: creds.password)
        if let rootURL = try? NetworkMediaRequest.parse(creds.address, webDAV: true),
           WebDAVDirectory.sameOrigin(normalized, rootURL) {
            let connKey = RemoteBrowserMemory.davKey(rootURL, user: creds.username, password: creds.password)
            RemoteBrowserMemory.rememberDAV(normalized, connection: connKey)
        }
        do {
            let davItems = try await WebDAVDirectory.read(normalized, username: creds.username, password: creds.password)
            guard !Task.isCancelled else { return }
            RemoteBrowserMemory.webDAV.store(
                .init(items: davItems, selection: [], updated: ProcessInfo.processInfo.systemUptime),
                for: cacheKey
            )
            var nfoByBase: [String: URL] = [:]
            var movieNFO: URL? = nil
            for item in davItems where !item.directory && (item.name as NSString).pathExtension.lowercased() == "nfo" {
                let base = ((item.name as NSString).deletingPathExtension).lowercased()
                nfoByBase[base] = item.url
                if base == "movie" { movieNFO = item.url }
            }
            let playableCount = davItems.filter {
                !$0.directory && NetworkMediaRequest.directFormats[($0.name as NSString).pathExtension.lowercased()] != nil
            }.count
            let loadedEntries = davItems.compactMap { item -> BrowserEntry? in
                let ext = (item.name as NSString).pathExtension.lowercased()
                guard item.directory || NetworkMediaRequest.directFormats[ext] != nil else { return nil }
                let base = ((item.name as NSString).deletingPathExtension).lowercased()
                let matchedNFO = item.directory ? nil : (nfoByBase[base] ?? (playableCount <= 2 ? movieNFO : nil))
                return BrowserEntry(
                    id: item.id,
                    url: item.url,
                    name: item.name,
                    folder: item.directory,
                    size: item.size,
                    webDAVItem: item,
                    nfoURL: matchedNFO, created: item.created, modified: item.modified
                )
            }

            var extractedSecondLevel: [BrowserEntry] = []
            if shouldExpandSubfolders {
                let davSubfolders = loadedEntries.filter(\.folder).prefix(24)
                for folderEntry in davSubfolders {
                    guard !Task.isCancelled else { return }
                    var subURL = folderEntry.url
                    if !subURL.path.hasSuffix("/") { subURL.appendPathComponent("") }
                    guard let subItems = try? await WebDAVDirectory.read(subURL, username: creds.username, password: creds.password) else {
                        continue
                    }
                    var subNFOByBase: [String: URL] = [:]
                    var subMovieNFO: URL? = nil
                    for item in subItems where !item.directory && (item.name as NSString).pathExtension.lowercased() == "nfo" {
                        let base = ((item.name as NSString).deletingPathExtension).lowercased()
                        subNFOByBase[base] = item.url
                        if base == "movie" { subMovieNFO = item.url }
                    }
                    let subPlayableCount = subItems.filter {
                        !$0.directory && NetworkMediaRequest.directFormats[($0.name as NSString).pathExtension.lowercased()] != nil
                    }.count
                    for subItem in subItems where !subItem.directory {
                        let ext = (subItem.name as NSString).pathExtension.lowercased()
                        guard NetworkMediaRequest.directFormats[ext] != nil else { continue }
                        let base = ((subItem.name as NSString).deletingPathExtension).lowercased()
                        let matchedNFO = subNFOByBase[base] ?? (subPlayableCount <= 2 ? subMovieNFO : nil)
                        extractedSecondLevel.append(
                            BrowserEntry(
                                id: subItem.id,
                                url: subItem.url,
                                name: subItem.name,
                                folder: false,
                                size: subItem.size,
                                webDAVItem: subItem,
                                nfoURL: matchedNFO,
                                relativeFolder: folderEntry.name,
                                created: subItem.created,
                                modified: subItem.modified
                            )
                        )
                    }
                }
            }

            entries = loadedEntries
            secondLevelMediaEntries = extractedSecondLevel
            loading = false
            await scanWebDAVEntriesForTags(entries: loadedEntries + extractedSecondLevel, credentials: creds)
        } catch {
            guard !Task.isCancelled else { return }
            loading = false
            failure = NetworkMediaError.message(for: error)
        }
    }

    private func scanWebDAVEntriesForTags(entries: [BrowserEntry], credentials: NetworkServerCredentials) async {
        let mediaEntries = entries.filter { !$0.folder }
        var tagsByID: [String: Set<String>] = [:]
        var searchIndexByID: [String: String] = [:]
        var displayByKey: [String: String] = [:]
        var countsByKey: [String: Int] = [:]

        for entry in mediaEntries where entry.nfoURL != nil {
            guard !Task.isCancelled else { return }
            if let nfo = await MediaNFOCache.shared.metadata(
                for: entry.id,
                localMediaURL: nil,
                nfoURL: entry.nfoURL,
                isFolder: false,
                credentials: credentials
            ) {
                let text = nfo.searchableText
                if !text.isEmpty { searchIndexByID[entry.id] = text }
                var itemKeys: Set<String> = []
                for rawLabel in (nfo.genres + nfo.tags) {
                    let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let key = trimmed.lowercased()
                    if itemKeys.insert(key).inserted {
                        if displayByKey[key] == nil { displayByKey[key] = trimmed }
                        countsByKey[key, default: 0] += 1
                    }
                }
                if !itemKeys.isEmpty {
                    tagsByID[entry.id] = itemKeys
                }
            }
        }
        guard !Task.isCancelled else { return }
        let summaries = countsByKey.map { key, count in
            BrowserTagSummary(key: key, display: displayByKey[key] ?? key, count: count)
        }.sorted { a, b in
            if a.count != b.count { return a.count > b.count }
            return a.display.localizedStandardCompare(b.display) == .orderedAscending
        }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
            subtreeMediaEntries = mediaEntries
            entryTagsByID = tagsByID
            entrySearchIndexByID = searchIndexByID
            availableTags = summaries
        }
    }
}

