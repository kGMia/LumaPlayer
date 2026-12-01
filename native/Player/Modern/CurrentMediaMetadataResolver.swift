// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum CurrentMediaMetadataResolver {
    private static func splitList(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: "/,，、·;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    static func resolve(nfo: MediaNFOMetadata?, raw: [String: String], fallbackTitle: String, online: OnlineMovie? = nil) -> MediaNFOMetadata {
        var tags: [String: String] = [:]
        for (key, value) in raw { tags[key.lowercased()] = value }
        func tag(_ keys: String...) -> String { keys.compactMap { tags[$0] }.first(where: { !$0.isEmpty }) ?? "" }
        var info = nfo ?? MediaNFOMetadata()
        if info.title.isEmpty { info.title = tag("title") }
        if info.title.isEmpty { info.title = online?.title ?? fallbackTitle }
        if info.originalTitle.isEmpty { info.originalTitle = tag("originaltitle", "original_title") }
        if info.year.isEmpty { info.year = String(tag("year", "date", "creation_time").prefix(4)) }
        if nfo?.year.isEmpty != false, Int(info.year) == nil { info.year = "" }
        if info.mpaa.isEmpty { info.mpaa = tag("mpaa", "content_rating", "parental_rating") }
        if info.plot.isEmpty { info.plot = tag("synopsis", "description", "comment") }
        if info.studio.isEmpty { info.studio = tag("studio", "publisher") }
        if info.directors.isEmpty { info.directors = splitList(tag("director")) }
        if info.actors.isEmpty { info.actors = splitList(tag("actors", "cast", "artist")) }
        if info.genres.isEmpty { info.genres = splitList(tag("genre")) }
        if info.tags.isEmpty { info.tags = splitList(tag("keywords", "tags")) }
        if let online {
            if info.originalTitle.isEmpty { info.originalTitle = online.originalTitle ?? "" }
            if info.year.isEmpty { info.year = online.year }
            if info.plot.isEmpty { info.plot = online.overview ?? "" }
            if info.runtimeMinutes == nil, let runtime = online.runtime, runtime > 0 { info.runtimeMinutes = runtime }
            if info.studio.isEmpty { info.studio = online.productionCompanies?.map(\.name).joined(separator: " / ") ?? "" }
            if info.genres.isEmpty { info.genres = online.genres?.map(\.name) ?? [] }
            if info.directors.isEmpty { info.directors = online.credits?.crew.filter { $0.job == "Director" }.map(\.name) ?? [] }
            if info.actors.isEmpty { info.actors = online.credits?.cast.prefix(12).map(\.name) ?? [] }
        }
        return info
    }
}
