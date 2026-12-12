// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import Network

extension View {
    @ViewBuilder
    func compatibleTextInputBorder(capsule: Bool = false) -> some View {
        if #available(macOS 27.0, *) {
            if capsule {
                self.textInputBorderShape(.capsule)
            } else {
                self.textInputBorderShape(.roundedRectangle)
            }
        } else {
            self.textFieldStyle(.roundedBorder)
        }
    }

    @ViewBuilder
    func compatibleTabsPickerStyle() -> some View {
        if #available(macOS 27.0, *) {
            self.pickerStyle(.tabs)
        } else {
            self.pickerStyle(.segmented)
        }
    }
}

struct NetworkMediaSheet: View {
    @ObservedObject var model: PlayerModel
    var initialServerID: UUID? = nil
    @State private var oneDriveBrowser = false
    @State private var mediaServerBrowser = false
    private let servers = NetworkServerStore.shared
    @Environment(\.openWindow) private var openWindow
    @State private var serverID: UUID?
    @State private var serverName = ""
    @State private var appeared = false
    @State private var operation = "Reading folder…"
    @Environment(\.dismiss) private var dismiss
    @State private var address = "https://"
    @State private var username = ""
    @State private var password = ""
    @State private var referer = ""
    @State private var userAgent = ""
    @State private var showStreamOptions = false
    @State private var append = false
    @State private var items: [WebDAVItem] = []
    @State private var folder: URL?
    @State private var listingCredentials: (String, String)?
    @State private var busy = false
    @State private var retry = RemoteRetryState()
    @State private var message = ""
    @State private var task: Task<Void, Never>?
    @State private var ticket = UUID()
    @State private var connectionKey: String?
    @State private var connectionAuth: String?
    @State private var connectionURL: URL?
    @State private var listingKey: String?
    @State private var selection: Set<String> = []
    @State private var restoreSelection = UUID()
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Open Network", systemImage: "network").font(.title2.bold())
                Spacer()
                Button("Jellyfin / Emby / Plex…", systemImage: "play.tv") { mediaServerBrowser = true }
                Button("OneDrive…", systemImage: "cloud") { oneDriveBrowser = true }
            }
            HStack {
                Picker("Saved server", selection: Binding(get: { serverID?.uuidString ?? "" }, set: { value in
                    if let id = UUID(uuidString: value) { loadServer(id) } else { newConnection() }
                })) {
                    Text("New Connection").tag("")
                    ForEach(servers.servers) { Text($0.name).tag($0.id.uuidString) }
                }
                Button("New", systemImage: "plus") { newConnection() }
            }.disabled(busy)
            HStack {
                TextField("Server name (optional)", text: $serverName)
                    .compatibleTextInputBorder()
                Button(serverID == nil ? String(localized: "Save Server") : String(localized: "Save Changes"), systemImage: "key") { saveServer() }
            }.disabled(busy)
            HStack(spacing: 6) {
                TextField("Media, stream, or web page URL (HTTP/HLS/RTSP/RTMP/WebDAV)", text: $address)
                    .compatibleTextInputBorder()
                    .onSubmit { playAddress() }
                Button("Paste", systemImage: "doc.on.clipboard") {
                    if let raw = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                        address = raw
                    }
                }
                .help("Paste URL from Clipboard")
                Menu {
                    ForEach(model.recentStreamURLs, id: \.self) { urlString in
                        Button(urlString) { address = urlString }
                    }
                    Divider()
                    Button("Clear Recent Links", role: .destructive) {
                        model.clearRecentStreamURLs()
                    }
                } label: {
                    Label("Recent", systemImage: "clock.arrow.circlepath")
                }
                .disabled(model.recentStreamURLs.isEmpty)
                .help("Recent Stream URLs")
            }.disabled(busy)
            HStack {
                TextField("Username (optional)", text: $username)
                    .compatibleTextInputBorder()
                SecureField("Password", text: $password)
                    .compatibleTextInputBorder()
            }.disabled(busy)
            DisclosureGroup("Advanced Stream Options", isExpanded: $showStreamOptions) {
                VStack(spacing: 8) {
                    TextField("Referer (optional)", text: $referer)
                        .compatibleTextInputBorder()
                    TextField("User-Agent (optional)", text: $userAgent)
                        .compatibleTextInputBorder()
                }
                .padding(.top, 4)
            }
            .font(.caption)
            .disabled(busy)
            HStack {
                Toggle("Add to play queue", isOn: $append)
                Spacer()
                Button("Browse WebDAV", systemImage: "folder.badge.gearshape") { browse() }.disabled(busy)
                Button("Play URL", systemImage: "play.fill") { playAddress() }.disabled(busy)
                    .buttonStyle(.borderedProminent)
            }
            Toggle("Add Media from the Same Folder", isOn: $model.autoQueueFolder)
            Text("Supports direct media, HLS/DASH playlists, RTSP/RTMP/SRT/UDP/MMS streams, WebDAV folders, and video web pages (when yt-dlp is installed). Save Server remembers WebDAV credentials in macOS Keychain.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if address.lowercased().hasPrefix("http://") || address.lowercased().hasPrefix("dav://") {
                Label("HTTP sends credentials and media without encryption. Use HTTPS when available.", systemImage: "lock.open")
                    .font(.caption).foregroundStyle(.secondary)
            }
            RemoteRetryBanner(state: retry) { task?.cancel(); retry.reset(); ticket = UUID(); busy = false; message = "Request cancelled." }
            if busy && retry.secondsRemaining == nil {
                HStack(spacing: 8) {
                    ProgressView(operation).controlSize(.small)
                    Spacer()
                    Button("Cancel") {
                        task?.cancel(); retry.reset(); ticket = UUID(); busy = false; message = "Request cancelled."
                    }.controlSize(.small)
                }
            }
            if let folder {
                HStack {
                    Button("Up", systemImage: "arrow.up", action: goUp)
                        .disabled(busy || folder.path == "/" || folder.path.isEmpty)
                    Text(folder.path).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        address = folder.absoluteString; browse(force: true)
                    }.disabled(busy).keyboardShortcut("r", modifiers: .command)
                }
            }
            if folder != nil {
                RemoteDirectoryList(rows: items.map(RemoteBrowserRow.init), locationKey: listingKey ?? "",
                    restoreSelection: restoreSelection, busy: busy, hasMore: false,
                    canGoUp: folder.map { !$0.path.isEmpty && $0.path != "/" } ?? false,
                    selection: $selection, open: openItem, goUp: goUp,
                    addToQueue: { appendSelected($0) }, playNext: { appendSelected($0, next: true) })
                    .frame(minHeight: 210, idealHeight: 290)
            }

            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(22).frame(width: 610)
        .sheet(isPresented: $oneDriveBrowser) { OneDriveBrowser(model: model) }
        .sheet(isPresented: $mediaServerBrowser) { MediaServerBrowserSheet(model: model) }
        .onAppear {
            guard !appeared else { return }; appeared = true
            if let id = initialServerID ?? servers.lastSelected, servers.servers.contains(where: { $0.id == id }) { loadServer(id) }
            else if address == "https://",
                    let raw = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !raw.isEmpty,
                    (try? NetworkMediaRequest.parse(raw)) != nil {
                address = raw
            }
        }
        .onDisappear {
            if let listingKey { RemoteBrowserMemory.webDAV.select(selection, in: listingKey) }
            task?.cancel(); retry.reset(); ticket = UUID(); password = ""; listingCredentials = nil
        }
    }
    private func goUp() {
        guard !busy, let folder, !folder.path.isEmpty, folder.path != "/" else { return }
        address = folder.deletingLastPathComponent().absoluteString; browse()
    }
    private func appendSelected(_ ids: [String], next: Bool = false) {
        guard !busy, let folder else { return }
        guard listingCredentials?.0 == username, listingCredentials?.1 == password else {
            message = "Credentials changed. Browse the folder again."; return
        }
        let indexed = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let media = RemoteMediaBatch.media(ids.compactMap { indexed[$0] })
        guard !media.isEmpty else { return }
        openWindow(id: "player")
        let origin = RemoteMediaOrigin.webDAV(.init(address: folder.absoluteString, username: username, password: password))
        if next { model.playNextRemoteBatch(media, origin: origin) }
        else { model.appendRemoteBatch(media, origin: origin) }
        message = model.folderQueueStatus; selection = []
        if let listingKey { RemoteBrowserMemory.webDAV.select([], in: listingKey) }
    }
    private func openItem(_ id: String) {
        guard !busy, let item = items.first(where: { $0.id == id }) else { return }
        guard listingCredentials?.0 == username, listingCredentials?.1 == password else {
            message = "Credentials changed. Browse the folder again."; return
        }
        if let listingKey { RemoteBrowserMemory.webDAV.select([item.id], in: listingKey) }
        if item.directory { address = item.url.absoluteString; browse() }
        else { play(item.url, fileName: item.name) }
    }
    private func playAddress() {
        do { play(try NetworkMediaRequest.parse(address)) }
        catch { message = error.localizedDescription }
    }
    private func play(_ url: URL, fileName: String? = nil) {
        if let item = items.first(where: { $0.url == url && !$0.directory }) {
            openWindow(id: "player")
            model.openWebDAV(item, siblings: items, credentials: NetworkServerCredentials(address: folder?.absoluteString ?? address, username: username, password: password), append: append)
            if append { message = "Added to play queue." } else { dismiss() }
            return
        }
        task?.cancel(); let id = UUID(); ticket = id
        let user = username, secret = password, shouldAppend = append
        let ref = referer, ua = userAgent
        busy = true; operation = "Resolving stream…"; message = ""
        task = Task {
            do {
                let request = try await NetworkPlaybackResolver.prepare(
                    url,
                    username: user,
                    password: secret,
                    fileName: fileName,
                    referer: ref,
                    userAgent: ua
                )
                guard !Task.isCancelled, ticket == id else { return }
                busy = false
                openWindow(id: "player")
                model.openNetwork(request, append: shouldAppend)
                if shouldAppend { message = "Added to play queue." } else { dismiss() }
            } catch {
                guard !Task.isCancelled, ticket == id else { return }
                busy = false
                message = NetworkMediaError.message(for: error)
            }
        }
    }
    private func newConnection() {
        task?.cancel(); retry.reset(); ticket = UUID(); busy = false
        serverID = nil; serverName = ""; address = "https://"; username = ""; password = ""
        referer = ""; userAgent = ""
        items = []; folder = nil; listingCredentials = nil; message = ""
        listingKey = nil; connectionKey = nil; connectionAuth = nil; connectionURL = nil; selection = []
    }
    private func loadServer(_ id: UUID) {
        newConnection(); serverID = id
        serverName = servers.servers.first(where: { $0.id == id })?.name ?? ""
        do {
            let saved = try servers.credentials(for: id)
            address = saved.address; username = saved.username; password = saved.password
            let key = RemoteBrowserMemory.davKey(try NetworkMediaRequest.parse(saved.address, webDAV: true), user: username, password: password)
            connectionKey = key
            connectionAuth = RemoteBrowserMemory.key([username, password])
            connectionURL = try NetworkMediaRequest.parse(saved.address, webDAV: true)
            servers.select(id)
            if let remembered = RemoteBrowserMemory.davPosition(for: key) {
                address = remembered.absoluteString; browse()
            }
        } catch { message = error.localizedDescription }
    }
    private func saveServer() {
        do {
            serverID = try servers.save(id: serverID, name: serverName,
                credentials: NetworkServerCredentials(address: address, username: username, password: password))
            if let serverID { serverName = servers.servers.first(where: { $0.id == serverID })?.name ?? serverName }
            connectionKey = RemoteBrowserMemory.davKey(try NetworkMediaRequest.parse(address, webDAV: true), user: username, password: password)
            connectionAuth = RemoteBrowserMemory.key([username, password])
            connectionURL = try NetworkMediaRequest.parse(address, webDAV: true)
            if let folder, let connectionURL, WebDAVDirectory.sameOrigin(folder, connectionURL),
               listingCredentials?.0 == username, listingCredentials?.1 == password,
               let connectionKey { RemoteBrowserMemory.rememberDAV(folder, connection: connectionKey) }
            message = "Connection saved in Keychain. Use Save Changes after editing it."
        } catch { message = error.localizedDescription }
    }
    private func browse(force: Bool = false) {
        task?.cancel(); retry.reset(); ticket = UUID(); busy = false; message = ""
        if let listingKey { RemoteBrowserMemory.webDAV.select(selection, in: listingKey) }
        do {
            var url = try NetworkMediaRequest.parse(address, webDAV: true)
            if !url.path.hasSuffix("/") { url.appendPathComponent("") }
            let user = username, secret = password, id = UUID()
            if connectionAuth != RemoteBrowserMemory.key([user, secret]) ||
                connectionURL.map({ !WebDAVDirectory.sameOrigin($0, url) }) == true {
                connectionKey = nil; connectionAuth = nil; connectionURL = nil
            }
            let key = RemoteBrowserMemory.davKey(url, user: user, password: secret)
            let sameListing = key == listingKey
            let cached = RemoteBrowserMemory.webDAV.read(key)
            if !sameListing {
                items = cached?.items ?? []; selection = cached?.selection ?? []
                listingKey = key; folder = url; listingCredentials = (user, secret)
                restoreSelection = UUID()
            }
            if !force, let cached, cached.isFresh() {
                if let connectionKey { RemoteBrowserMemory.rememberDAV(url, connection: connectionKey) }
                message = "Recent folder listing · Refresh to check for changes."
                return
            }
            ticket = id; busy = true; operation = "Reading folder…"
            task = Task {
                do {
                    let entries = try await NetworkRequestPolicy.$retryWait.withValue({ seconds in try await retry.wait(seconds: seconds) }) {
                        try await WebDAVDirectory.read(url, username: user, password: secret)
                    }
                    guard !Task.isCancelled, ticket == id else { return }
                    items = entries; folder = url; listingCredentials = (user, secret); busy = false
                    selection.formIntersection(entries.map(\.id))
                    RemoteBrowserMemory.webDAV.store(.init(items: entries, selection: selection,
                        updated: ProcessInfo.processInfo.systemUptime), for: key)
                    if let connectionKey { RemoteBrowserMemory.rememberDAV(url, connection: connectionKey) }
                    if !sameListing { restoreSelection = UUID() }
                    if entries.isEmpty { message = "This folder has no accessible children." }
                } catch {
                    guard !Task.isCancelled, ticket == id else { return }
                    busy = false
                    // Retain visible rows on transient failures, but never reuse
                    // a rejected listing as a fresh result on the next visit.
                    RemoteBrowserMemory.webDAV.remove(key)
                    // URLSession descriptions can contain signed URLs. Display only safe detail.
                    message = NetworkMediaError.message(for: error)
                }
            }
        } catch { busy = false; message = error.localizedDescription }
    }
}


struct NetworkServerSettings: View {
    @ObservedObject var model: PlayerModel
    private let servers = NetworkServerStore.shared
    @State private var showingBrowser = false
    @State private var selected: UUID?
    @State private var message = ""
    var body: some View {
        Form {
            Section("WebDAV & Network Media") {
                Button("Open Network…", systemImage: "network") { selected = servers.lastSelected; showingBrowser = true }
                Text("Browse a WebDAV folder, play a media URL, or save a server. Connections are available from File → Open Network (⌘N).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            OneDriveSettingsSection(model: model)
            Section("Resume Network Media") {
                Toggle("Remember WebDAV & OneDrive Progress", isOn: $model.rememberNetworkProgress)
                Text("Requires Resume Videos Where You Left Off in General. Stores up to 100 file identity hashes and positions; credentials and temporary download URLs are not included. Reopen the file from its network browser to resume.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Live streams, pasted URLs, query-based WebDAV addresses and servers without file version markers are excluded.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Clear Saved Network Progress", systemImage: "trash") { model.clearRemotePlaybackMemory() }
                if !model.networkResumeStatus.isEmpty { Text(model.networkResumeStatus).font(.caption).foregroundStyle(.secondary) }
            }
            Section("Streaming Cache") {
                Picker("Buffer Budget", selection: $model.networkCachePolicy) {
                    ForEach(NetworkCachePolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text(model.networkCachePolicy.summary).font(.caption).foregroundStyle(.secondary)
                Text("Applies when opening or reconnecting HTTP(S) media. Hidden queue items do not start metadata reads; buffering gives playback priority. RTSP keeps its existing settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Online Streaming & yt-dlp") {
                Picker("Max Resolution (yt-dlp)", selection: $model.ytdlpMaxHeight) {
                    Text("Best Available").tag(0)
                    Text("4K (2160p)").tag(2160)
                    Text("1440p").tag(1440)
                    Text("1080p").tag(1080)
                    Text("720p").tag(720)
                }
                Picker("Browser Cookies", selection: $model.ytdlpBrowserCookies) {
                    Text("None").tag("none")
                    Text("Safari").tag("safari")
                    Text("Chrome").tag("chrome")
                    Text("Edge").tag("edge")
                    Text("Firefox").tag("firefox")
                }
                if let ytdlpPath = WebStreamResolver.findYTDLP() {
                    Text("yt-dlp detected at \(ytdlpPath)").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("yt-dlp not found. Install via Homebrew (brew install yt-dlp) to extract streams from YouTube, Bilibili, and other video pages.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Remote Folder Browsing") {
                Text("Folder listings and the last visited folder are remembered for this app session. Refresh checks the server again; quitting clears this cache. Addresses and page links are not written to preferences.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Clear Folder Browsing Cache", systemImage: "trash") {
                    RemoteBrowserMemory.clear(); message = "Folder browsing cache cleared."
                }
            }
            Section("Saved Servers") {
                if servers.servers.isEmpty { Text("No saved servers. Open Network and choose Save Server.").foregroundStyle(.secondary) }
                ForEach(servers.servers) { server in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(server.name)
                            Text(server.host).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Open / Edit") { selected = server.id; showingBrowser = true }
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            do { try servers.remove(server.id); RemoteBrowserMemory.clear(); message = "Server and its saved Keychain record removed." }
                            catch { message = error.localizedDescription }
                        }
                    }
                }
            }
            Section("Privacy & Compatibility") {
                Text("Complete addresses, usernames and passwords are stored in your login Keychain, not plain preferences. Removing a server deletes that saved connection; it does not change files on the server or stop already queued playback.")
                Text("Use HTTPS when available. Same-origin media redirects preserve login; redirects to a different origin do not receive your credentials. Login-required HLS playlists and web-page login flows are not supported.")
            }.font(.caption).foregroundStyle(.secondary)
            if !message.isEmpty { Section { Text(message).textSelection(.enabled) } }
        }.formStyle(.grouped)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .sheet(isPresented: $showingBrowser) { NetworkMediaSheet(model: model, initialServerID: selected) }
    }
}

// MARK: - Native macOS SMB / Network Volume Discovery (Zero-Dependency)

struct MountedNetworkVolume: Identifiable, Equatable, Sendable {
    var id: String { url.path }
    let name: String
    let url: URL

    static func discover() -> [MountedNetworkVolume] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsLocalKey]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else { return [] }
        return urls.compactMap { url in
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  vals.volumeIsLocal == false else { return nil }
            let name = vals.volumeName ?? url.lastPathComponent
            return MountedNetworkVolume(name: name, url: url)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @MainActor static func openSystemSMBMount(_ rawAddress: String) -> Bool {
        var trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if !trimmed.contains("://") { trimmed = "smb://" + trimmed }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["smb", "cifs", "afp", "nfs"].contains(scheme),
              !(url.host ?? "").isEmpty else { return false }
        return NSWorkspace.shared.open(url)
    }
}

struct DiscoveredSMBServer: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let domain: String
    var smbAddress: String {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = cleanName.replacingOccurrences(of: " ", with: "-")
        let encoded = host.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? host
        return "smb://\(encoded).local"
    }
}

/// Zero-dependency Bonjour `_smb._tcp` browser powered by Apple's Network.framework.
@MainActor @Observable final class LocalSMBDiscovery {
    private(set) var servers: [DiscoveredSMBServer] = []
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private let queue = DispatchQueue(label: "org.iive.player.smb-discovery", qos: .utility)

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let nwBrowser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: nil), using: params)
        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let discovered: [DiscoveredSMBServer] = results.compactMap { result in
                guard case .service(let name, let type, let domain, _) = result.endpoint else { return nil }
                let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { return nil }
                return DiscoveredSMBServer(id: "\(clean)|\(type)|\(domain)", name: clean, domain: domain)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            Task { @MainActor [weak self] in
                guard let self, self.servers != discovered else { return }
                self.servers = discovered
            }
        }
        nwBrowser.start(queue: queue)
        browser = nwBrowser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}

// MARK: - Lightweight Jellyfin / Emby / Plex REST Client

enum MediaServerKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case jellyfin, emby, plex
    var id: String { rawValue }
    var title: String {
        switch self {
        case .jellyfin: return "Jellyfin"
        case .emby: return "Emby"
        case .plex: return "Plex"
        }
    }
    var defaultPlaceholder: String {
        switch self {
        case .jellyfin: return "https://jellyfin.local:8096"
        case .emby: return "https://emby.local:8096"
        case .plex: return "https://plex.local:32400"
        }
    }
}

struct SavedMediaServer: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var kind: MediaServerKind
    var host: String
}

struct MediaServerCredentials: Equatable, Sendable {
    var kind: MediaServerKind
    var baseURL: String
    var token: String
    var userID: String
    var username: String
}

@MainActor @Observable final class MediaServerStore {
    static let shared = MediaServerStore()
    private(set) var servers: [SavedMediaServer]
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let keychain = NetworkServerKeychain(service: "io.iive.player.media-servers.v1")
    @ObservationIgnored private let key = "mediaServers.v1"

    init() {
        servers = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([SavedMediaServer].self, from: $0) } ?? []
    }

    func credentials(for id: UUID) throws -> MediaServerCredentials {
        let raw = try keychain.read(id)
        let parts = raw.username.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let kind = parts.first.flatMap(MediaServerKind.init(rawValue:)) ?? .jellyfin
        let userID = parts.count > 1 ? parts[1] : ""
        let username = parts.count > 2 ? parts[2] : ""
        return MediaServerCredentials(kind: kind, baseURL: raw.address, token: raw.password, userID: userID, username: username)
    }

    @discardableResult
    func save(id: UUID?, name: String, credentials: MediaServerCredentials) throws -> UUID {
        let parsed = try MediaServerAPI.normalizeBaseURL(credentials.baseURL)
        let serverID = id ?? UUID()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = trimmed.isEmpty ? "\(credentials.kind.title) · \(parsed.host ?? "Server")" : String(trimmed.prefix(80))
        let record = SavedMediaServer(id: serverID, name: display, kind: credentials.kind, host: parsed.host ?? "")
        let packedUser = "\(credentials.kind.rawValue)|\(credentials.userID)|\(credentials.username)"
        let stored = NetworkServerCredentials(address: parsed.absoluteString, username: packedUser, password: credentials.token)
        try keychain.write(stored, id: serverID)
        var updated = servers
        if let idx = updated.firstIndex(where: { $0.id == serverID }) { updated[idx] = record }
        else { updated.append(record) }
        defaults.set(try JSONEncoder().encode(updated), forKey: key)
        servers = updated
        return serverID
    }

    func remove(_ id: UUID) {
        try? keychain.delete(id)
        let updated = servers.filter { $0.id != id }
        if let data = try? JSONEncoder().encode(updated) { defaults.set(data, forKey: key) }
        servers = updated
        Task.detached(priority: .utility) {
            await MediaLibraryFTSIndex.shared.removeRemoteServer(id)
        }
    }
}

struct MediaServerItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let isContainer: Bool
    let durationSeconds: Double?
    let streamURL: URL?
    let containerKey: String
    let posterURL: URL?
    let overview: String?
    let rating: Double?
    var resumePositionSeconds: Double?
    let mediaType: String
    let externalSubtitleURL: URL?
    let chapters: [NetworkStreamChapter]

    init(
        id: String,
        title: String,
        subtitle: String,
        isContainer: Bool,
        durationSeconds: Double?,
        streamURL: URL?,
        containerKey: String,
        posterURL: URL? = nil,
        overview: String? = nil,
        rating: Double? = nil,
        resumePositionSeconds: Double? = nil,
        mediaType: String = "",
        externalSubtitleURL: URL? = nil,
        chapters: [NetworkStreamChapter] = []
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.isContainer = isContainer
        self.durationSeconds = durationSeconds
        self.streamURL = streamURL
        self.containerKey = containerKey
        self.posterURL = posterURL
        self.overview = overview
        self.rating = rating
        self.resumePositionSeconds = resumePositionSeconds
        self.mediaType = mediaType
        self.externalSubtitleURL = externalSubtitleURL
        self.chapters = chapters
    }
}

enum MediaServerAPI {
    static func normalizeBaseURL(_ raw: String) throws -> URL {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if !text.contains("://") { text = "http://" + text }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              !(url.host ?? "").isEmpty else {
            throw NetworkMediaError.invalid("Enter a valid HTTP/HTTPS server URL.")
        }
        return url
    }

    private static func makeSession() -> URLSession {
        URLSession(configuration: NetworkRequestPolicy.configuration(remaining: 20))
    }

    private static func mediaBrowserHeader(token: String = "") -> String {
        var header = "MediaBrowser Client=\"LumaPlayer\", Device=\"Mac\", DeviceId=\"lumaplayer-mac\", Version=\"0.4\""
        if !token.isEmpty { header += ", Token=\"\(token)\"" }
        return header
    }

    static func resolveJellyfinUserID(baseURL: URL, token: String) async throws -> String {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: baseURL.appendingPathComponent("Users"))
        req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        req.setValue(mediaBrowserHeader(token: token), forHTTPHeaderField: "X-Emby-Authorization")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw NetworkMediaError.invalid("No response from server.") }
        guard (200...299).contains(http.statusCode) else { throw NetworkMediaError.http(http.statusCode) }
        guard let users = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let firstID = users.first?["Id"] as? String else {
            throw NetworkMediaError.invalid("No user found. Check your API Key permissions.")
        }
        return firstID
    }

    static func fetchJellyfinItems(baseURL: URL, userID: String, token: String, parentID: String?) async throws -> [MediaServerItem] {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let url: URL
        if let parentID, !parentID.isEmpty {
            var comps = URLComponents(url: baseURL.appendingPathComponent("Users/\(userID)/Items"), resolvingAgainstBaseURL: false)!
            comps.queryItems = [
                URLQueryItem(name: "ParentId", value: parentID),
                URLQueryItem(name: "SortBy", value: "IsFolder,SortName"),
                URLQueryItem(name: "SortOrder", value: "Ascending"),
                URLQueryItem(name: "Fields", value: "MediaSources,RunTimeTicks,ProductionYear,Overview,CommunityRating,UserData,PrimaryImageAspectRatio,Chapters")
            ]
            url = comps.url!
        } else {
            url = baseURL.appendingPathComponent("Users/\(userID)/Views")
        }
        var req = URLRequest(url: url)
        req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        req.setValue(mediaBrowserHeader(token: token), forHTTPHeaderField: "X-Emby-Authorization")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw NetworkMediaError.invalid("No response from server.") }
        guard (200...299).contains(http.statusCode) else { throw NetworkMediaError.http(http.statusCode) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawItems = root["Items"] as? [[String: Any]] else { return [] }
        return rawItems.compactMap { item -> MediaServerItem? in
            guard let id = item["Id"] as? String, let name = item["Name"] as? String else { return nil }
            let type = (item["Type"] as? String) ?? ""
            let isFolder = (item["IsFolder"] as? Bool) ?? ["CollectionFolder", "Folder", "Series", "Season", "BoxSet", "UserView"].contains(type)
            let ticks = (item["RunTimeTicks"] as? NSNumber)?.doubleValue
            let duration = ticks.map { $0 / 10_000_000.0 }
            let year = (item["ProductionYear"] as? Int).map(String.init) ?? ""
            let overview = (item["Overview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rating = (item["CommunityRating"] as? NSNumber)?.doubleValue
            let userData = item["UserData"] as? [String: Any]
            let resumePos = (userData?["PlaybackPositionTicks"] as? NSNumber).map { $0.doubleValue / 10_000_000.0 }
            var subParts: [String] = []
            if !year.isEmpty { subParts.append(year) }
            if let ep = item["IndexNumber"] as? Int {
                if let season = item["ParentIndexNumber"] as? Int { subParts.append(String(format: "S%02dE%02d", season, ep)) }
                else { subParts.append("E\(ep)") }
            }
            if !isFolder, let duration, duration > 0 { subParts.append(formatDuration(duration)) }
            else if isFolder, !type.isEmpty { subParts.append(type) }

            var posterURL: URL? = nil
            let imageTags = item["ImageTags"] as? [String: Any]
            let hasPrimary = (imageTags?["Primary"] as? String)?.isEmpty == false
            let seriesID = item["SeriesId"] as? String
            if hasPrimary || isFolder {
                var pComps = URLComponents(url: baseURL.appendingPathComponent("Items/\(id)/Images/Primary"), resolvingAgainstBaseURL: false)
                pComps?.queryItems = [
                    URLQueryItem(name: "maxWidth", value: "480"),
                    URLQueryItem(name: "quality", value: "88"),
                    URLQueryItem(name: "api_key", value: token)
                ]
                posterURL = pComps?.url
            } else if let seriesID, !seriesID.isEmpty {
                var pComps = URLComponents(url: baseURL.appendingPathComponent("Items/\(seriesID)/Images/Primary"), resolvingAgainstBaseURL: false)
                pComps?.queryItems = [
                    URLQueryItem(name: "maxWidth", value: "480"),
                    URLQueryItem(name: "quality", value: "88"),
                    URLQueryItem(name: "api_key", value: token)
                ]
                posterURL = pComps?.url
            }

            var streamURL: URL? = nil
            var externalSubURL: URL? = nil
            var parsedChapters: [NetworkStreamChapter] = []
            if !isFolder {
                var comps = URLComponents(url: baseURL.appendingPathComponent("Videos/\(id)/stream"), resolvingAgainstBaseURL: false)
                comps?.queryItems = [
                    URLQueryItem(name: "static", value: "true"),
                    URLQueryItem(name: "api_key", value: token)
                ]
                streamURL = comps?.url

                if let mediaSources = item["MediaSources"] as? [[String: Any]],
                   let firstSource = mediaSources.first,
                   let streams = firstSource["MediaStreams"] as? [[String: Any]] {
                    let sourceID = (firstSource["Id"] as? String) ?? id
                    let extSubs = streams.filter { ($0["Type"] as? String) == "Subtitle" && ($0["IsExternal"] as? Bool) == true }
                    if let chosen = extSubs.first(where: { ($0["IsDefault"] as? Bool) == true }) ?? extSubs.first,
                       let subIndex = chosen["Index"] as? Int {
                        let rawCodec = ((chosen["Codec"] as? String) ?? "srt").lowercased()
                        let ext: String = switch rawCodec {
                        case "subrip", "srt": "srt"
                        case "ass": "ass"
                        case "ssa": "ssa"
                        case "webvtt", "vtt": "vtt"
                        default: "srt"
                        }
                        var sComps = URLComponents(url: baseURL.appendingPathComponent("Videos/\(id)/\(sourceID)/Subtitles/\(subIndex)/Stream.\(ext)"), resolvingAgainstBaseURL: false)
                        sComps?.queryItems = [URLQueryItem(name: "api_key", value: token)]
                        externalSubURL = sComps?.url
                    }
                }
                if let rawChapters = item["Chapters"] as? [[String: Any]] {
                    parsedChapters = rawChapters.enumerated().compactMap { idx, ch in
                        guard let startTicks = (ch["StartPositionTicks"] as? NSNumber)?.doubleValue else { return nil }
                        let chName = ((ch["Name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        return NetworkStreamChapter(title: chName.isEmpty ? "Chapter \(idx + 1)" : chName, time: max(0, startTicks / 10_000_000.0))
                    }.sorted { $0.time < $1.time }
                }
            }
            return MediaServerItem(
                id: id,
                title: name,
                subtitle: subParts.joined(separator: " · "),
                isContainer: isFolder,
                durationSeconds: duration,
                streamURL: streamURL,
                containerKey: id,
                posterURL: posterURL,
                overview: (overview?.isEmpty == false) ? overview : nil,
                rating: rating,
                resumePositionSeconds: (resumePos ?? 0) > 0 ? resumePos : nil,
                mediaType: type,
                externalSubtitleURL: externalSubURL,
                chapters: parsedChapters
            )
        }
    }

    static func fetchPlexItems(baseURL: URL, token: String, containerPath: String?) async throws -> [MediaServerItem] {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let path = (containerPath?.isEmpty == false) ? containerPath! : "/library/sections"
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw NetworkMediaError.invalid("Invalid Plex server URL.")
        }
        comps.path = path.hasPrefix("/") ? path : ("/" + path)
        comps.queryItems = [
            URLQueryItem(name: "includeChapters", value: "1"),
            URLQueryItem(name: "includeMarkers", value: "1"),
            URLQueryItem(name: "X-Plex-Token", value: token)
        ]
        guard let url = comps.url else { throw NetworkMediaError.invalid("Unable to build Plex request URL.") }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw NetworkMediaError.invalid("No response from server.") }
        guard (200...299).contains(http.statusCode) else { throw NetworkMediaError.http(http.statusCode) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mc = root["MediaContainer"] as? [String: Any] else { return [] }

        var results: [MediaServerItem] = []
        func plexImageURL(_ rawPath: String?) -> URL? {
            guard let rawPath, !rawPath.isEmpty else { return nil }
            var imgComps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            imgComps?.path = rawPath.hasPrefix("/") ? rawPath : ("/" + rawPath)
            imgComps?.queryItems = [URLQueryItem(name: "X-Plex-Token", value: token)]
            return imgComps?.url
        }
        if let dirs = mc["Directory"] as? [[String: Any]] {
            for dir in dirs {
                guard let key = dir["key"] as? String, let title = dir["title"] as? String else { continue }
                let nextPath = (path == "/library/sections") ? "/library/sections/\(key)/all" : (key.hasPrefix("/") ? key : "\(path)/\(key)")
                let poster = plexImageURL((dir["thumb"] as? String) ?? (dir["composite"] as? String) ?? (dir["art"] as? String))
                results.append(MediaServerItem(
                    id: nextPath,
                    title: title,
                    subtitle: (dir["type"] as? String)?.capitalized ?? "Folder",
                    isContainer: true,
                    durationSeconds: nil,
                    streamURL: nil,
                    containerKey: nextPath,
                    posterURL: poster,
                    mediaType: (dir["type"] as? String) ?? "Folder"
                ))
            }
        }
        if let videos = mc["Metadata"] as? [[String: Any]] {
            for entry in videos {
                guard let title = entry["title"] as? String else { continue }
                let type = (entry["type"] as? String) ?? ""
                let key = (entry["key"] as? String) ?? ""
                let isContainer = ["show", "season", "artist", "album"].contains(type)
                let duration = (entry["duration"] as? NSNumber).map { $0.doubleValue / 1000.0 }
                let resumePos = (entry["viewOffset"] as? NSNumber).map { $0.doubleValue / 1000.0 }
                let overview = (entry["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let rating = (entry["audienceRating"] as? NSNumber)?.doubleValue ?? (entry["rating"] as? NSNumber)?.doubleValue
                let poster = plexImageURL((entry["thumb"] as? String) ?? (entry["parentThumb"] as? String) ?? (entry["grandparentThumb"] as? String))
                let year = (entry["year"] as? Int).map(String.init) ?? ""
                var subParts: [String] = []
                if !year.isEmpty { subParts.append(year) }
                if let idx = entry["index"] as? Int {
                    if let parentIdx = entry["parentIndex"] as? Int { subParts.append(String(format: "S%02dE%02d", parentIdx, idx)) }
                    else if type == "season" { subParts.append("Season \(idx)") }
                    else { subParts.append("E\(idx)") }
                }
                if let duration, duration > 0 { subParts.append(formatDuration(duration)) }
                var streamURL: URL? = nil
                var externalSubURL: URL? = nil
                var parsedChapters: [NetworkStreamChapter] = []
                if !isContainer,
                   let mediaList = entry["Media"] as? [[String: Any]],
                   let parts = mediaList.first?["Part"] as? [[String: Any]],
                   let firstPart = parts.first,
                   let partKey = firstPart["key"] as? String {
                    var streamComps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
                    streamComps?.path = partKey.hasPrefix("/") ? partKey : ("/" + partKey)
                    streamComps?.queryItems = [URLQueryItem(name: "X-Plex-Token", value: token)]
                    streamURL = streamComps?.url

                    if let streams = firstPart["Stream"] as? [[String: Any]] {
                        let extSubs = streams.filter { ($0["streamType"] as? Int) == 3 && (($0["key"] as? String)?.isEmpty == false) }
                        if let chosen = extSubs.first(where: { ($0["selected"] as? Bool) == true || ($0["default"] as? Bool) == true }) ?? extSubs.first,
                           let subKey = chosen["key"] as? String {
                            var subComps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
                            subComps?.path = subKey.hasPrefix("/") ? subKey : ("/" + subKey)
                            subComps?.queryItems = [URLQueryItem(name: "X-Plex-Token", value: token)]
                            externalSubURL = subComps?.url
                        }
                    }
                }
                if !isContainer {
                    if let rawChapters = entry["Chapter"] as? [[String: Any]] {
                        for (idx, ch) in rawChapters.enumerated() {
                            guard let startMs = (ch["startTimeOffset"] as? NSNumber)?.doubleValue else { continue }
                            let chName = ((ch["tag"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            parsedChapters.append(NetworkStreamChapter(title: chName.isEmpty ? "Chapter \(idx + 1)" : chName, time: max(0, startMs / 1000.0)))
                        }
                    }
                    if let rawMarkers = entry["Marker"] as? [[String: Any]] {
                        for mk in rawMarkers {
                            guard let mkType = (mk["type"] as? String)?.lowercased(),
                                  mkType == "intro" || mkType == "credits",
                                  let startMs = (mk["startTimeOffset"] as? NSNumber)?.doubleValue else { continue }
                            let label = mkType == "intro" ? "Intro" : "Credits"
                            parsedChapters.append(NetworkStreamChapter(title: label, time: max(0, startMs / 1000.0)))
                            if let endMs = (mk["endTimeOffset"] as? NSNumber)?.doubleValue, endMs > startMs {
                                parsedChapters.append(NetworkStreamChapter(title: mkType == "intro" ? "Main" : "End", time: endMs / 1000.0))
                            }
                        }
                    }
                    parsedChapters.sort { $0.time < $1.time }
                }
                results.append(MediaServerItem(
                    id: (entry["ratingKey"] as? String) ?? key,
                    title: title,
                    subtitle: subParts.joined(separator: " · "),
                    isContainer: isContainer,
                    durationSeconds: duration,
                    streamURL: streamURL,
                    containerKey: key,
                    posterURL: poster,
                    overview: (overview?.isEmpty == false) ? overview : nil,
                    rating: rating,
                    resumePositionSeconds: (resumePos ?? 0) > 0 ? resumePos : nil,
                    mediaType: type,
                    externalSubtitleURL: externalSubURL,
                    chapters: parsedChapters
                ))
            }
        }
        return results
    }

    /// Reports playback position back to a Jellyfin or Emby server (best-effort, non-blocking).
    static func reportJellyfinProgress(
        baseURL: URL,
        token: String,
        itemID: String,
        positionSeconds: Double,
        isPaused: Bool,
        isStopped: Bool
    ) async {
        guard positionSeconds.isFinite, positionSeconds >= 0, !itemID.isEmpty, !token.isEmpty else { return }
        let endpoint = isStopped ? "Sessions/Playing/Stopped" : "Sessions/Playing/Progress"
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: baseURL.appendingPathComponent(endpoint))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        req.setValue(mediaBrowserHeader(token: token), forHTTPHeaderField: "X-Emby-Authorization")
        let ticks = Int64((positionSeconds * 10_000_000.0).rounded())
        let payload: [String: Any] = [
            "ItemId": itemID,
            "PositionTicks": ticks,
            "IsPaused": isPaused,
            "PlayMethod": "DirectStream"
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await session.data(for: req)
    }

    /// Reports playback timeline progress back to a Plex Media Server (/:/timeline).
    static func reportPlexProgress(
        baseURL: URL,
        token: String,
        ratingKey: String,
        positionSeconds: Double,
        durationSeconds: Double,
        isPaused: Bool,
        isStopped: Bool
    ) async {
        guard positionSeconds.isFinite, positionSeconds >= 0, !ratingKey.isEmpty, !token.isEmpty else { return }
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return }
        comps.path = "/:/timeline"
        let state = isStopped ? "stopped" : (isPaused ? "paused" : "playing")
        let timeMs = max(0, Int64((positionSeconds * 1000.0).rounded()))
        let durationMs = max(timeMs, Int64((max(0, durationSeconds) * 1000.0).rounded()))
        comps.queryItems = [
            URLQueryItem(name: "ratingKey", value: ratingKey),
            URLQueryItem(name: "key", value: "/library/metadata/\(ratingKey)"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "time", value: String(timeMs)),
            URLQueryItem(name: "duration", value: String(durationMs)),
            URLQueryItem(name: "X-Plex-Token", value: token),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: "lumaplayer-mac"),
            URLQueryItem(name: "X-Plex-Product", value: "LumaPlayer")
        ]
        guard let url = comps.url else { return }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: url)
        req.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        _ = try? await session.data(for: req)
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        let h = s / 3600
        let m = (s % 3600) / 60
        return h > 0 ? String(format: "%dh %02dm", h, m) : String(format: "%dm", m)
    }
}

struct MediaServerBrowserSheet: View {
    @ObservedObject var model: PlayerModel
    private let store = MediaServerStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    @State private var selectedID: UUID? = nil
    @State private var serverName = ""
    @State private var kind: MediaServerKind = .jellyfin
    @State private var baseURLText = "https://"
    @State private var apiToken = ""
    @State private var resolvedUserID = ""

    @State private var items: [MediaServerItem] = []
    @State private var stack: [(title: String, key: String?)] = []
    @State private var searchQuery = ""
    @State private var busy = false
    @State private var statusMessage = ""
    @State private var showConnectionForm = true

    private var filteredItems: [MediaServerItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter { $0.title.localizedStandardContains(q) || $0.subtitle.localizedStandardContains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Media Server (Jellyfin / Emby / Plex)", systemImage: "play.tv")
                    .font(.title3.bold())
                Spacer()
                if !items.isEmpty {
                    Button(showConnectionForm ? "Hide Connection" : "Connection") { showConnectionForm.toggle() }
                        .controlSize(.small)
                }
            }

            if showConnectionForm {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("Saved", selection: Binding(
                            get: { selectedID?.uuidString ?? "" },
                            set: { val in
                                if let id = UUID(uuidString: val) { loadSavedServer(id) } else { resetForm() }
                            }
                        )) {
                            Text("New Connection").tag("")
                            ForEach(store.servers) { Text($0.name).tag($0.id.uuidString) }
                        }
                        Picker("Type", selection: $kind) {
                            ForEach(MediaServerKind.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 210)
                    }
                    HStack(spacing: 8) {
                        TextField("Name (optional)", text: $serverName).frame(width: 140)
                        TextField(kind.defaultPlaceholder, text: $baseURLText).onSubmit { connectAndBrowse() }
                    }.textFieldStyle(.roundedBorder)
                    SecureField(kind == .plex ? "X-Plex-Token" : "API Key (generated in server dashboard)", text: $apiToken)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { connectAndBrowse() }
                    HStack(spacing: 8) {
                        Button("Connect & Browse", systemImage: "arrow.right.circle.fill") { connectAndBrowse() }
                            .buttonStyle(.borderedProminent).disabled(busy)
                        Button("Save to Keychain", systemImage: "key") { saveCurrentServer() }
                            .disabled(busy || apiToken.isEmpty)
                        if let selectedID {
                            Button("Delete", role: .destructive) { store.remove(selectedID); resetForm() }.disabled(busy)
                        }
                        Spacer()
                        if busy { ProgressView().controlSize(.small) }
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            }

            if !stack.isEmpty || !items.isEmpty {
                HStack(spacing: 8) {
                    Button("Back", systemImage: "chevron.left") { goBack() }
                        .disabled(busy || stack.count <= 1).controlSize(.small)
                    Text(stack.map(\.title).joined(separator: " / "))
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                    Spacer()
                    TextField("Filter", text: $searchQuery)
                        .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 150)
                }
                List(filteredItems) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.isContainer ? "folder.fill" : "film")
                            .foregroundStyle(item.isContainer ? Color.accentColor : Color.secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.callout).lineLimit(1)
                            if !item.subtitle.isEmpty {
                                Text(item.subtitle).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if item.isContainer {
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        } else if item.streamURL != nil {
                            Button { play(item, append: true) } label: { Image(systemName: "text.badge.plus") }
                                .buttonStyle(.borderless).help("Add to Play Queue")
                            Button { play(item, append: false) } label: { Image(systemName: "play.fill") }
                                .buttonStyle(.borderedProminent).controlSize(.small).help("Play Direct Stream")
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { if item.isContainer { openContainer(item) } else { play(item, append: false) } }
                    .onTapGesture(count: 1) { if item.isContainer { openContainer(item) } }
                }
                .listStyle(.inset)
                .frame(minHeight: 240, maxHeight: 360)
            }

            if !statusMessage.isEmpty {
                Text(statusMessage).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(18).frame(width: 600)
        .onAppear { if selectedID == nil, let first = store.servers.first { loadSavedServer(first.id) } }
    }

    private func resetForm() {
        selectedID = nil; serverName = ""; baseURLText = "https://"; apiToken = ""; resolvedUserID = ""
        items = []; stack = []; statusMessage = ""; showConnectionForm = true
    }

    private func loadSavedServer(_ id: UUID) {
        guard let meta = store.servers.first(where: { $0.id == id }) else { return }
        selectedID = id; serverName = meta.name; kind = meta.kind
        do {
            let creds = try store.credentials(for: id)
            baseURLText = creds.baseURL; apiToken = creds.token; resolvedUserID = creds.userID
            statusMessage = "Loaded \(meta.name). Click Connect & Browse to open libraries."
        } catch { statusMessage = error.localizedDescription }
    }

    private func saveCurrentServer() {
        do {
            let creds = MediaServerCredentials(kind: kind, baseURL: baseURLText, token: apiToken, userID: resolvedUserID, username: "")
            selectedID = try store.save(id: selectedID, name: serverName, credentials: creds)
            statusMessage = "Server credentials saved in macOS Keychain."
        } catch { statusMessage = error.localizedDescription }
    }

    private func connectAndBrowse() {
        busy = true; statusMessage = "Connecting to \(kind.title)…"
        let currentKind = kind, rawURL = baseURLText
        let token = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingUID = resolvedUserID.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let baseURL = try MediaServerAPI.normalizeBaseURL(rawURL)
                guard !token.isEmpty else {
                    throw NetworkMediaError.invalid(currentKind == .plex ? "Enter your X-Plex-Token." : "Enter your API Key.")
                }
                if currentKind == .plex {
                    let fetched = try await MediaServerAPI.fetchPlexItems(baseURL: baseURL, token: token, containerPath: nil)
                    await MainActor.run {
                        items = fetched; stack = [(title: serverName.isEmpty ? "Plex" : serverName, key: nil)]
                        busy = false; showConnectionForm = fetched.isEmpty
                        statusMessage = fetched.isEmpty ? "No libraries found." : "Loaded \(fetched.count) libraries."
                    }
                } else {
                    let uid = existingUID.isEmpty ? try await MediaServerAPI.resolveJellyfinUserID(baseURL: baseURL, token: token) : existingUID
                    let fetched = try await MediaServerAPI.fetchJellyfinItems(baseURL: baseURL, userID: uid, token: token, parentID: nil)
                    await MainActor.run {
                        resolvedUserID = uid; items = fetched
                        stack = [(title: serverName.isEmpty ? currentKind.title : serverName, key: nil)]
                        busy = false; showConnectionForm = fetched.isEmpty
                        statusMessage = fetched.isEmpty ? "No libraries found." : "Loaded \(fetched.count) libraries."
                    }
                }
            } catch {
                await MainActor.run { busy = false; statusMessage = NetworkMediaError.message(for: error) }
            }
        }
    }

    private func openContainer(_ item: MediaServerItem) { fetchDirectory(title: item.title, key: item.containerKey, push: true) }

    private func goBack() {
        guard stack.count > 1 else { return }
        stack.removeLast()
        if let top = stack.last { fetchDirectory(title: top.title, key: top.key, push: false) }
    }

    private func fetchDirectory(title: String, key: String?, push: Bool) {
        busy = true; searchQuery = ""
        let currentKind = kind, rawURL = baseURLText, token = apiToken, uid = resolvedUserID
        Task {
            do {
                let baseURL = try MediaServerAPI.normalizeBaseURL(rawURL)
                let fetched = (currentKind == .plex)
                    ? try await MediaServerAPI.fetchPlexItems(baseURL: baseURL, token: token, containerPath: key)
                    : try await MediaServerAPI.fetchJellyfinItems(baseURL: baseURL, userID: uid, token: token, parentID: key)
                await MainActor.run {
                    items = fetched; if push { stack.append((title: title, key: key)) }
                    busy = false; statusMessage = "\(fetched.count) items"
                }
            } catch {
                await MainActor.run { busy = false; statusMessage = NetworkMediaError.message(for: error) }
            }
        }
    }

    private func play(_ item: MediaServerItem, append: Bool) {
        guard let url = item.streamURL else { return }
        do {
            let resumeStart: Double? = {
                guard !append, let pos = item.resumePositionSeconds, pos > 10 else { return nil }
                if let dur = item.durationSeconds, dur > 30, pos >= dur - 15 { return nil }
                return pos
            }()
            let request = try NetworkMediaRequest(
                url: url,
                extraSubtitleURL: item.externalSubtitleURL,
                titleOverride: item.title,
                startSeconds: resumeStart,
                initialChapters: item.chapters
            )
            openWindow(id: "player")
            let normalizedBase = try? MediaServerAPI.normalizeBaseURL(baseURLText)
            if !append {
                model.savePosition(isStopping: true)
                model.mediaServerQueueMetadata.removeAll()
            }
            if let baseURL = normalizedBase {
                model.mediaServerQueueMetadata[url.absoluteString] = (
                    kind: kind, baseURL: baseURL, token: apiToken,
                    itemID: item.id, durationSeconds: item.durationSeconds ?? 0,
                    chapters: item.chapters
                )
            }
            model.openNetwork(request, append: append)
            if !append, let baseURL = normalizedBase {
                model.activeMediaServerPlayback = (
                    kind: kind,
                    streamURL: url.absoluteString,
                    baseURL: baseURL,
                    token: apiToken,
                    itemID: item.id,
                    durationSeconds: item.durationSeconds ?? 0
                )
            }
            if !append, model.autoQueueFolder,
               let idx = items.firstIndex(where: { $0.id == item.id }) {
                let trailing = items[(idx + 1)...].filter { !$0.isContainer && $0.streamURL != nil }
                for nextItem in trailing {
                    guard let nextURL = nextItem.streamURL else { continue }
                    if let nextReq = try? NetworkMediaRequest(
                        url: nextURL,
                        extraSubtitleURL: nextItem.externalSubtitleURL,
                        titleOverride: nextItem.title,
                        initialChapters: nextItem.chapters
                    ) {
                        if let baseURL = normalizedBase {
                            model.mediaServerQueueMetadata[nextURL.absoluteString] = (
                                kind: kind, baseURL: baseURL, token: apiToken,
                                itemID: nextItem.id, durationSeconds: nextItem.durationSeconds ?? 0,
                                chapters: nextItem.chapters
                            )
                        }
                        model.openNetwork(nextReq, append: true)
                    }
                }
            }
            if append { statusMessage = "Added to queue: \(item.title)" } else { dismiss() }
        } catch { statusMessage = error.localizedDescription }
    }
}
