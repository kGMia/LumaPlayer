// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

struct MediaNFOMetadata: Equatable, Sendable {
    var title: String = ""
    var originalTitle: String = ""
    var year: String = ""
    var rating: Double? = nil
    var mpaa: String = ""
    var runtimeMinutes: Int? = nil
    var directors: [String] = []
    var actors: [String] = []
    var actorRoles: [String: String] = [:]
    var genres: [String] = []
    var tags: [String] = []
    var studio: String = ""
    var plot: String = ""

    var hasContent: Bool {
        !title.isEmpty || !originalTitle.isEmpty || !year.isEmpty || rating != nil ||
        !directors.isEmpty || !actors.isEmpty || !genres.isEmpty || !tags.isEmpty || !plot.isEmpty
    }

    var searchableText: String {
        ([title, originalTitle, year, mpaa, studio, plot] + directors + actors + genres + tags)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

private final class NFOXMLDelegate: NSObject, XMLParserDelegate {
    var result = MediaNFOMetadata()
    private var elementStack: [String] = []
    private var currentText = ""
    private var currentActorName = ""
    private var currentActorRole = ""
    private var currentRatingValue = ""
    private var currentRatingDefault = false

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let lower = elementName.lowercased()
        elementStack.append(lower)
        currentText = ""
        if lower == "actor" {
            currentActorName = ""
            currentActorRole = ""
        } else if lower == "rating" && elementStack.contains("ratings") {
            currentRatingValue = ""
            currentRatingDefault = (attributeDict["default"]?.lowercased() == "true")
        }
        if elementStack.count > 24 { parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let lower = elementName.lowercased()
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = elementStack.dropLast().last ?? ""

        if parent == "actor" {
            if lower == "name", !trimmed.isEmpty {
                currentActorName = trimmed
            } else if lower == "role", !trimmed.isEmpty {
                currentActorRole = trimmed
            }
        } else if lower == "actor" {
            if !currentActorName.isEmpty && result.actors.count < 16 {
                if !result.actors.contains(currentActorName) {
                    result.actors.append(currentActorName)
                }
                if !currentActorRole.isEmpty && result.actorRoles[currentActorName] == nil {
                    result.actorRoles[currentActorName] = currentActorRole
                }
            }
        } else if parent == "rating" && elementStack.contains("ratings") {
            if lower == "value", !trimmed.isEmpty {
                currentRatingValue = trimmed
            }
        } else if lower == "rating" && elementStack.contains("ratings") {
            if let val = Double(currentRatingValue), val > 0, val <= 10.0 {
                if result.rating == nil || currentRatingDefault {
                    result.rating = val
                }
            }
        } else if elementStack.count <= 2 {
            switch lower {
            case "title":
                if !trimmed.isEmpty && result.title.isEmpty { result.title = trimmed }
            case "originaltitle":
                if !trimmed.isEmpty && result.originalTitle.isEmpty { result.originalTitle = trimmed }
            case "year":
                if !trimmed.isEmpty && result.year.isEmpty { result.year = String(trimmed.prefix(4)) }
            case "premiered", "releasedate", "aired":
                if result.year.isEmpty, trimmed.count >= 4 {
                    let prefix4 = String(trimmed.prefix(4))
                    if Int(prefix4) != nil { result.year = prefix4 }
                }
            case "rating":
                if result.rating == nil, let val = Double(trimmed), val > 0, val <= 10.0 {
                    result.rating = val
                }
            case "mpaa", "certification":
                if !trimmed.isEmpty && result.mpaa.isEmpty { result.mpaa = trimmed }
            case "runtime":
                if result.runtimeMinutes == nil {
                    let digits = trimmed.prefix { $0.isNumber }
                    if let mins = Int(digits), mins > 0 { result.runtimeMinutes = mins }
                }
            case "director":
                for part in Self.splitList(trimmed) where !result.directors.contains(part) && result.directors.count < 8 {
                    result.directors.append(part)
                }
            case "genre":
                for part in Self.splitList(trimmed) where !result.genres.contains(part) && result.genres.count < 12 {
                    result.genres.append(part)
                }
            case "tag":
                for part in Self.splitList(trimmed) where !result.tags.contains(part) && result.tags.count < 16 {
                    result.tags.append(part)
                }
            case "studio":
                if !trimmed.isEmpty && result.studio.isEmpty { result.studio = trimmed }
            case "plot":
                if !trimmed.isEmpty { result.plot = trimmed }
            case "outline", "tagline":
                if !trimmed.isEmpty && result.plot.isEmpty { result.plot = trimmed }
            default:
                break
            }
        }

        if !elementStack.isEmpty { elementStack.removeLast() }
        currentText = ""
    }

    static func splitList(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        return raw
            .split(whereSeparator: { $0 == "/" || $0 == "," || $0 == "、" || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

enum NFOParser {
    static func parse(_ data: Data) -> MediaNFOMetadata? {
        guard !data.isEmpty, data.count <= 1_048_576 else { return nil }
        if data.range(of: Data("<!DOCTYPE".utf8)) != nil { return nil }
        let delegate = NFOXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        if parser.parse(), delegate.result.hasContent {
            return delegate.result
        }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return delegate.result.hasContent ? delegate.result : nil
        }
        var fallback = delegate.result
        func firstTag(_ tag: String) -> String {
            guard let range = text.range(of: "<\(tag)[^>]*>(.*?)</\(tag)>", options: [.regularExpression, .caseInsensitive]) else {
                return ""
            }
            let match = String(text[range])
            guard let openEnd = match.firstIndex(of: ">"),
                  let closeStart = match.range(of: "</", options: .backwards)?.lowerBound,
                  openEnd < closeStart else { return "" }
            return String(match[match.index(after: openEnd)..<closeStart])
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#39;", with: "'")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func allTags(_ tag: String, limit: Int = 12) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: "<\(tag)[^>]*>([\\s\\S]*?)</\(tag)>", options: [.caseInsensitive]) else {
                return []
            }
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            var values: [String] = []
            for match in regex.matches(in: text, range: nsRange) {
                guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) else { continue }
                let raw = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                for item in NFOXMLDelegate.splitList(raw) where !values.contains(item) {
                    values.append(item)
                    if values.count >= limit { return values }
                }
            }
            return values
        }
        if fallback.title.isEmpty { fallback.title = firstTag("title") }
        if fallback.originalTitle.isEmpty { fallback.originalTitle = firstTag("originaltitle") }
        if fallback.year.isEmpty {
            let y = firstTag("year")
            if !y.isEmpty { fallback.year = String(y.prefix(4)) }
            else {
                let p = firstTag("premiered")
                if p.count >= 4, Int(p.prefix(4)) != nil { fallback.year = String(p.prefix(4)) }
            }
        }
        if fallback.rating == nil {
            let rStr = firstTag("rating")
            if let r = Double(rStr), r > 0, r <= 10.0 { fallback.rating = r }
            else if let v = Double(firstTag("value")), v > 0, v <= 10.0 { fallback.rating = v }
        }
        if fallback.directors.isEmpty { fallback.directors = allTags("director", limit: 8) }
        if fallback.genres.isEmpty { fallback.genres = allTags("genre", limit: 12) }
        if fallback.tags.isEmpty { fallback.tags = allTags("tag", limit: 16) }
        if fallback.actors.isEmpty {
            if let actorRegex = try? NSRegularExpression(pattern: "<actor[\\s\\S]*?<name>([\\s\\S]*?)</name>[\\s\\S]*?</actor>", options: [.caseInsensitive]) {
                let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
                for match in actorRegex.matches(in: text, range: nsRange) {
                    if match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) {
                        let name = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !name.isEmpty && !fallback.actors.contains(name) && fallback.actors.count < 16 {
                            fallback.actors.append(name)
                        }
                    }
                }
            }
        }
        if fallback.plot.isEmpty {
            let p = firstTag("plot")
            fallback.plot = !p.isEmpty ? p : firstTag("outline")
        }
        return fallback.hasContent ? fallback : nil
    }

    static func serialize(_ metadata: MediaNFOMetadata, rootElement: String = "movie") -> Data {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&apos;")
        }
        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>",
            "<\(rootElement)>"
        ]
        if !metadata.title.isEmpty {
            lines.append("    <title>\(escape(metadata.title))</title>")
        }
        if !metadata.originalTitle.isEmpty {
            lines.append("    <originaltitle>\(escape(metadata.originalTitle))</originaltitle>")
        }
        if !metadata.year.isEmpty {
            lines.append("    <year>\(escape(metadata.year))</year>")
        }
        if let rating = metadata.rating, rating > 0 {
            lines.append(String(format: "    <rating>%.1f</rating>", rating))
        }
        if !metadata.mpaa.isEmpty {
            lines.append("    <mpaa>\(escape(metadata.mpaa))</mpaa>")
        }
        if let mins = metadata.runtimeMinutes, mins > 0 {
            lines.append("    <runtime>\(mins)</runtime>")
        }
        if !metadata.studio.isEmpty {
            lines.append("    <studio>\(escape(metadata.studio))</studio>")
        }
        if !metadata.plot.isEmpty {
            lines.append("    <plot>\(escape(metadata.plot))</plot>")
        }
        for director in metadata.directors where !director.isEmpty {
            lines.append("    <director>\(escape(director))</director>")
        }
        for genre in metadata.genres where !genre.isEmpty {
            lines.append("    <genre>\(escape(genre))</genre>")
        }
        for tag in metadata.tags where !tag.isEmpty {
            lines.append("    <tag>\(escape(tag))</tag>")
        }
        for actor in metadata.actors where !actor.isEmpty {
            lines.append("    <actor>")
            lines.append("        <name>\(escape(actor))</name>")
            lines.append("    </actor>")
        }
        lines.append("</\(rootElement)>\n")
        return Data(lines.joined(separator: "\n").utf8)
    }
}

extension Notification.Name {
    static let mediaNFODidChange = Notification.Name("IIVEPlayerMediaNFODidChange")
    static let mediaCoverDidChange = Notification.Name("IIVEPlayerMediaCoverDidChange")
    static let browserSearchCurrentFolder = Notification.Name("IIVEPlayerBrowserSearchCurrentFolder")
    static let browserRevealMediaItem = Notification.Name("IIVEPlayerBrowserRevealMediaItem")
}

actor MediaNFOCache {
    static let shared = MediaNFOCache()
    struct LocalSnapshot: Sendable {
        let nfoURL: URL?
        let showNFOURL: URL?
        let contents: Data?
        let modification: Date?
        let metadata: MediaNFOMetadata?
    }
    private var localReads: [String: Task<LocalSnapshot, Never>] = [:]

    /// Coalesce simultaneous card/sidebar reads, but revalidate on the next request.
    /// Keep the original bytes and timestamp for conflict-safe editing.
    func localSnapshot(for path: String) async -> LocalSnapshot {
        if let pending = localReads[path] { return await pending.value }
        let task = Task.detached(priority: .utility) {
            let file = URL(fileURLWithPath: path)
            let item = Self.locateLocalNFO(for: file, isFolder: false)
            let folder = Self.locateLocalNFO(for: file.deletingLastPathComponent(), isFolder: true)
            let modification = item.flatMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            let contents = item.flatMap { Self.readLocalNFO($0) }
            var metadata = contents.flatMap { NFOParser.parse($0) }
            if let folder, folder != item, let inherited = Self.indexedLocalMetadata(folder) {
                if metadata == nil { metadata = inherited }
                else {
                    if metadata?.genres.isEmpty == true { metadata?.genres = inherited.genres }
                    if metadata?.tags.isEmpty == true { metadata?.tags = inherited.tags }
                    if metadata?.studio.isEmpty == true { metadata?.studio = inherited.studio }
                    if metadata?.actors.isEmpty == true { metadata?.actors = inherited.actors }
                }
            }
            return LocalSnapshot(nfoURL: item, showNFOURL: folder, contents: contents,
                                 modification: modification, metadata: metadata)
        }
        localReads[path] = task
        let snapshot = await task.value
        localReads[path] = nil
        return snapshot
    }

    private static let syncLock = NSLock()
    private nonisolated(unsafe) static var syncCache: [String: MediaNFOMetadata?] = [:]
    private nonisolated(unsafe) static var syncOrder: [String] = []

    nonisolated func lookup(_ key: String) -> (found: Bool, value: MediaNFOMetadata?) {
        Self.syncLock.lock()
        defer { Self.syncLock.unlock() }
        if let entry = Self.syncCache[key] {
            return (true, entry)
        }
        return (false, nil)
    }

    nonisolated func store(_ key: String, value: MediaNFOMetadata?) {
        Self.syncLock.lock()
        defer { Self.syncLock.unlock() }
        Self.syncCache[key] = .some(value)
        Self.syncOrder.removeAll { $0 == key }
        Self.syncOrder.append(key)
        while Self.syncOrder.count > 400 {
            let oldest = Self.syncOrder.removeFirst()
            Self.syncCache.removeValue(forKey: oldest)
        }
    }

    nonisolated func invalidateLocalPath(_ path: String) {
        Self.syncLock.lock()
        defer { Self.syncLock.unlock() }
        let keys = Self.syncOrder.filter { $0 == path || $0.hasPrefix(path + "/") }
        for key in keys { Self.syncCache.removeValue(forKey: key) }
        Self.syncOrder.removeAll { keys.contains($0) }
    }

    @discardableResult
    func saveLocalMetadata(_ metadata: MediaNFOMetadata, forMediaPath path: String, preferredNFOURL: URL? = nil, expectedModification: Date? = nil, expectedContents: Data? = nil, expectsMissing: Bool = false) throws -> URL {
        let mediaURL = URL(fileURLWithPath: path)
        let targetURL = preferredNFOURL
            ?? Self.locateLocalNFO(for: mediaURL, isFolder: false)
            ?? mediaURL.deletingPathExtension().appendingPathExtension("nfo")
        guard targetURL.isFileURL, targetURL.pathExtension.lowercased() == "nfo" else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if let expectedModification {
            let actual = try FileManager.default.attributesOfItem(atPath: targetURL.path)[.modificationDate] as? Date
            guard actual == expectedModification else { throw CocoaError(.fileWriteFileExists) }
        }
        if expectsMissing && FileManager.default.fileExists(atPath: targetURL.path) {
            throw CocoaError(.fileWriteFileExists)
        }
        if let expectedContents {
            guard try Data(contentsOf: targetURL) == expectedContents else { throw CocoaError(.fileWriteFileExists) }
        }
        var originalContents: Data?
        var xmlData = NFOParser.serialize(metadata)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            let size = try FileManager.default.attributesOfItem(atPath: targetURL.path)[.size] as? NSNumber
            guard let size, size.intValue <= 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
            let original = try Data(contentsOf: targetURL)
            originalContents = original
            guard original.count <= 1_048_576,
                  original.range(of: Data("<!DOCTYPE".utf8)) == nil,
                  let previous = NFOParser.parse(original) else { throw CocoaError(.fileReadCorruptFile) }
            let document = try XMLDocument(data: original, options: [.nodeLoadExternalEntitiesNever])
            guard let root = document.rootElement() else { throw CocoaError(.fileReadCorruptFile) }
            let before = try XMLDocument(data: NFOParser.serialize(previous), options: [])
            let after = try XMLDocument(data: xmlData, options: [])
            for name in ["title", "originaltitle", "year", "rating", "mpaa", "runtime", "studio", "plot", "director", "genre", "tag", "actor"] {
                let old = before.rootElement()?.elements(forName: name) ?? []
                let new = after.rootElement()?.elements(forName: name) ?? []
                guard old.map(\.xmlString) != new.map(\.xmlString) else { continue }
                for element in root.elements(forName: name) { element.detach() }
                for element in new { root.addChild(element.copy() as! XMLNode) }
                if name == "rating" {
                    // Kodi's nested ratings take precedence over its legacy rating field.
                    let ratings = root.elements(forName: "ratings").flatMap { $0.elements(forName: "rating") }
                    if let primary = ratings.first(where: { $0.attribute(forName: "default")?.stringValue == "true" }) ?? ratings.first {
                        primary.elements(forName: "value").first?.stringValue = metadata.rating.map { String($0) } ?? "0"
                    }
                }
            }
            xmlData = document.xmlData(options: [.nodePrettyPrint])
            let backup = targetURL.appendingPathExtension("luma-backup")
            if !FileManager.default.fileExists(atPath: backup.path) {
                try FileManager.default.copyItem(at: targetURL, to: backup)
            }
        }
        // Recheck after XML merging/backup creation; never overwrite a newer edit.
        if let originalContents {
            guard try Data(contentsOf: targetURL) == originalContents else { throw CocoaError(.fileWriteFileExists) }
            try xmlData.write(to: targetURL, options: .atomic)
        } else {
            try xmlData.write(to: targetURL, options: .withoutOverwriting)
        }
        store(path, value: metadata)
        store(targetURL.path, value: metadata)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .mediaNFODidChange, object: path)
        }
        return targetURL
    }

    @discardableResult
    func applyCoverAndSaveNFO(
        forMediaPath path: String,
        coverFileName: String,
        fallbackTitle: String,
        rawMetadata: [String: String]
    ) throws -> URL {
        let mediaURL = URL(fileURLWithPath: path)
        let defaultNFOURL = mediaURL.deletingPathExtension().appendingPathExtension("nfo")
        let existingLocated = Self.locateLocalNFO(for: mediaURL, isFolder: false)
        // Prefer the media-specific <basename>.nfo when creating or updating a video's cover.
        let targetURL: URL = {
            if let existingLocated,
               existingLocated.deletingLastPathComponent().standardizedFileURL == mediaURL.deletingLastPathComponent().standardizedFileURL,
               existingLocated.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(mediaURL.deletingPathExtension().lastPathComponent) == .orderedSame {
                return existingLocated
            }
            return defaultNFOURL
        }()

        var tags: [String: String] = [:]
        for (k, v) in rawMetadata { tags[k.lowercased()] = v }
        func rawTag(_ keys: String...) -> String {
            keys.compactMap { tags[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
        }
        func splitRaw(_ value: String) -> [String] {
            value.components(separatedBy: CharacterSet(charactersIn: "/,;|"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        let resolvedFallbackTitle: String = {
            let t = rawTag("title")
            if !t.isEmpty { return t }
            let cleaned = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
            return mediaURL.deletingPathExtension().lastPathComponent
        }()

        let document: XMLDocument
        var parsedMetadata: MediaNFOMetadata

        if FileManager.default.fileExists(atPath: targetURL.path),
           let existingData = Self.readLocalNFO(targetURL),
           existingData.range(of: Data("<!DOCTYPE".utf8)) == nil,
           let existingDoc = try? XMLDocument(data: existingData, options: [.nodeLoadExternalEntitiesNever]),
           let root = existingDoc.rootElement() {
            document = existingDoc
            parsedMetadata = NFOParser.parse(existingData) ?? MediaNFOMetadata()
            if parsedMetadata.title.isEmpty {
                parsedMetadata.title = resolvedFallbackTitle
                if root.elements(forName: "title").isEmpty {
                    root.addChild(XMLElement(name: "title", stringValue: resolvedFallbackTitle))
                }
            }
            // Update or insert <thumb aspect="poster"> and <cover>
            let existingThumbs = root.elements(forName: "thumb")
            let posterThumbs = existingThumbs.filter {
                let aspect = $0.attribute(forName: "aspect")?.stringValue?.lowercased()
                return aspect == nil || aspect == "poster"
            }
            if let firstPoster = posterThumbs.first {
                firstPoster.stringValue = coverFileName
                if firstPoster.attribute(forName: "aspect") == nil {
                    firstPoster.addAttribute(XMLNode.attribute(withName: "aspect", stringValue: "poster") as! XMLNode)
                }
            } else {
                let thumbElem = XMLElement(name: "thumb", stringValue: coverFileName)
                thumbElem.addAttribute(XMLNode.attribute(withName: "aspect", stringValue: "poster") as! XMLNode)
                root.addChild(thumbElem)
            }
        } else {
            var info = (existingLocated.flatMap { Self.readLocalNFO($0) }.flatMap { NFOParser.parse($0) }) ?? MediaNFOMetadata()
            if info.title.isEmpty { info.title = resolvedFallbackTitle }
            if info.originalTitle.isEmpty { info.originalTitle = rawTag("originaltitle", "original_title") }
            if info.year.isEmpty {
                let y = String(rawTag("year", "date", "creation_time").prefix(4))
                if Int(y) != nil { info.year = y }
            }
            if info.mpaa.isEmpty { info.mpaa = rawTag("mpaa", "content_rating", "parental_rating") }
            if info.studio.isEmpty { info.studio = rawTag("studio", "publisher") }
            if info.plot.isEmpty { info.plot = rawTag("synopsis", "description", "comment") }
            if info.directors.isEmpty { info.directors = splitRaw(rawTag("director")) }
            if info.actors.isEmpty { info.actors = splitRaw(rawTag("actors", "cast", "artist")) }
            if info.genres.isEmpty { info.genres = splitRaw(rawTag("genre")) }
            if info.tags.isEmpty { info.tags = splitRaw(rawTag("keywords", "tags")) }

            parsedMetadata = info
            let baseXML = NFOParser.serialize(info)
            document = try XMLDocument(data: baseXML, options: [.nodeLoadExternalEntitiesNever])
            if let root = document.rootElement() {
                let thumbElem = XMLElement(name: "thumb", stringValue: coverFileName)
                thumbElem.addAttribute(XMLNode.attribute(withName: "aspect", stringValue: "poster") as! XMLNode)
                root.addChild(thumbElem)
            }
        }

        let xmlData = document.xmlData(options: [.nodePrettyPrint])
        try xmlData.write(to: targetURL, options: .atomic)
        Self.clearFileIndex()
        invalidateLocalPath(path)
        store(path, value: parsedMetadata)
        store(mediaURL.standardizedFileURL.path, value: parsedMetadata)
        store(targetURL.path, value: parsedMetadata)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .mediaNFODidChange, object: path)
        }
        return targetURL
    }

    func metadata(for key: String, localMediaURL: URL?, nfoURL: URL?, isFolder: Bool, credentials: NetworkServerCredentials?) async -> MediaNFOMetadata? {
        let cached = lookup(key)
        if cached.found && nfoURL?.isFileURL != true && localMediaURL?.isFileURL != true {
            return cached.value
        }
        let parsed: MediaNFOMetadata?
        if let nfoURL {
            if nfoURL.isFileURL {
                parsed = await Task.detached(priority: .utility) {
                    return Self.indexedLocalMetadata(nfoURL)
                }.value
            } else if let credentials {
                parsed = await fetchRemoteNFO(url: nfoURL, credentials: credentials)
            } else {
                parsed = nil
            }
        } else if let localMediaURL, localMediaURL.isFileURL {
            parsed = await Task.detached(priority: .utility) {
                guard let candidate = Self.locateLocalNFO(for: localMediaURL, isFolder: isFolder) else { return nil }
                return Self.indexedLocalMetadata(candidate)
            }.value
        } else {
            parsed = nil
        }
        guard !Task.isCancelled else { return parsed }
        store(key, value: parsed)
        return parsed
    }

    private struct ParsedFile { let modified: Date?; let size: Int64; let metadata: MediaNFOMetadata? }
    private nonisolated(unsafe) static var parsedFiles: [URL: ParsedFile] = [:]
    nonisolated static func indexedLocalMetadata(_ url: URL) -> MediaNFOMetadata? {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let fileSize: Int64?
        let modified: Date?
        if let sz = values?.fileSize {
            fileSize = Int64(sz)
            modified = values?.contentModificationDate
        } else if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let sz = attrs[.size] as? NSNumber {
            fileSize = sz.int64Value
            modified = attrs[.modificationDate] as? Date
        } else {
            return nil
        }
        guard let validSize = fileSize, validSize <= 1_048_576 else { return nil }
        syncLock.lock(); let old = parsedFiles[url]; syncLock.unlock()
        if let old, old.modified == modified, old.size == validSize { return old.metadata }
        let metadata = (try? Data(contentsOf: url, options: .mappedIfSafe)).flatMap { NFOParser.parse($0) }
        syncLock.lock()
        if parsedFiles.count >= 400 { parsedFiles.removeAll() }
        parsedFiles[url] = ParsedFile(modified: modified, size: validSize, metadata: metadata)
        syncLock.unlock()
        return metadata
    }
    nonisolated static func clearFileIndex() { syncLock.lock(); parsedFiles.removeAll(); syncLock.unlock() }

    nonisolated static func readLocalNFO(_ url: URL) -> Data? {
        if let sz = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            guard sz <= 1_048_576 else { return nil }
        } else {
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber,
                  size.intValue <= 1_048_576 else { return nil }
        }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    nonisolated static func locateLocalNFO(for url: URL, isFolder: Bool) -> URL? {
        let fm = FileManager.default
        if isFolder {
            for name in ["tvshow.nfo", "movie.nfo", "\(url.lastPathComponent).nfo"] {
                let candidate = url.appendingPathComponent(name)
                if fm.isReadableFile(atPath: candidate.path) { return candidate }
            }
            return nil
        }
        let exact = url.deletingPathExtension().appendingPathExtension("nfo")
        if fm.isReadableFile(atPath: exact.path) { return exact }
        let dir = url.deletingLastPathComponent()
        let baseLower = url.deletingPathExtension().lastPathComponent.lowercased()
        if let siblings = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            if let match = siblings.first(where: {
                $0.pathExtension.lowercased() == "nfo" &&
                $0.deletingPathExtension().lastPathComponent.lowercased() == baseLower
            }) {
                return match
            }
            let movieNFO = dir.appendingPathComponent("movie.nfo")
            if fm.isReadableFile(atPath: movieNFO.path) {
                let videoCount = siblings.filter { FolderMedia.extensions.contains($0.pathExtension.lowercased()) }.count
                if videoCount <= 2 { return movieNFO }
            }
        }
        return nil
    }

    private func fetchRemoteNFO(url: URL, credentials: NetworkServerCredentials) async -> MediaNFOMetadata? {
        let config = NetworkRequestPolicy.configuration(remaining: 8)
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        if let auth = try? NetworkMediaRequest.authorization(username: credentials.username, password: credentials.password) {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            var data = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < 524_288 else { return nil }
                data.append(byte)
            }
            return NFOParser.parse(data)
        } catch {
            return nil
        }
    }
}

