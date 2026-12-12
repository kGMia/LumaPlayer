// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import SQLite3

/// Persistent SQLite FTS5 index for local/NAS directories and NFO metadata.
/// Provides sub-millisecond full-text search and instant cache hydration on folder re-entry.
actor MediaLibraryFTSIndex {
    static let shared = MediaLibraryFTSIndex()

    private var db: OpaquePointer?
    private let dbPath: String
    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init() {
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = cacheDir.appendingPathComponent("LumaPlayer", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.dbPath = folder.appendingPathComponent("media_library_fts5.sqlite").path
    }

    private func ensureOpen() -> OpaquePointer? {
        if let db { return db }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbPath, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        sqlite3_busy_timeout(handle, 1500)
        _ = exec(handle, "PRAGMA journal_mode=WAL;")
        _ = exec(handle, "PRAGMA synchronous=NORMAL;")
        _ = exec(handle, "PRAGMA temp_store=MEMORY;")
        _ = exec(handle, """
            CREATE VIRTUAL TABLE IF NOT EXISTS media_fts USING fts5(
                entry_id UNINDEXED,
                dir_path UNINDEXED,
                name,
                search_text,
                tags,
                tokenize='unicode61'
            );
            """)
        _ = exec(handle, """
            CREATE TABLE IF NOT EXISTS dir_entries (
                dir_path TEXT NOT NULL,
                entry_id TEXT NOT NULL,
                search_text TEXT NOT NULL,
                tags_csv TEXT NOT NULL,
                updated_at REAL NOT NULL,
                mtime REAL NOT NULL DEFAULT 0,
                name TEXT NOT NULL DEFAULT '',
                duration REAL NOT NULL DEFAULT 0,
                width INTEGER NOT NULL DEFAULT 0,
                height INTEGER NOT NULL DEFAULT 0,
                hdr_badge TEXT NOT NULL DEFAULT '',
                poster_key TEXT NOT NULL DEFAULT '',
                resume_pos REAL NOT NULL DEFAULT 0,
                file_size INTEGER NOT NULL DEFAULT -1,
                is_folder INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (dir_path, entry_id)
            );
            """)
        // Idempotent column migrations for existing SQLite databases.
        let migrations = [
            "ALTER TABLE dir_entries ADD COLUMN mtime REAL NOT NULL DEFAULT 0;",
            "ALTER TABLE dir_entries ADD COLUMN name TEXT NOT NULL DEFAULT '';",
            "ALTER TABLE dir_entries ADD COLUMN duration REAL NOT NULL DEFAULT 0;",
            "ALTER TABLE dir_entries ADD COLUMN width INTEGER NOT NULL DEFAULT 0;",
            "ALTER TABLE dir_entries ADD COLUMN height INTEGER NOT NULL DEFAULT 0;",
            "ALTER TABLE dir_entries ADD COLUMN hdr_badge TEXT NOT NULL DEFAULT '';",
            "ALTER TABLE dir_entries ADD COLUMN poster_key TEXT NOT NULL DEFAULT '';",
            "ALTER TABLE dir_entries ADD COLUMN resume_pos REAL NOT NULL DEFAULT 0;",
            "ALTER TABLE dir_entries ADD COLUMN file_size INTEGER NOT NULL DEFAULT -1;",
            "ALTER TABLE dir_entries ADD COLUMN is_folder INTEGER NOT NULL DEFAULT 0;"
        ]
        for sql in migrations { _ = exec(handle, sql) }
        _ = exec(handle, "CREATE INDEX IF NOT EXISTS idx_dir_entries_dir ON dir_entries(dir_path);")
        // Remote media server metadata index (Jellyfin / Emby / Plex).
        // SECURITY: Never store auth tokens, API keys, or tokenized stream/poster URLs in SQLite.
        _ = exec(handle, """
            CREATE TABLE IF NOT EXISTS remote_items (
                server_id TEXT NOT NULL,
                item_id TEXT NOT NULL,
                server_name TEXT NOT NULL,
                server_kind TEXT NOT NULL,
                title TEXT NOT NULL,
                subtitle TEXT NOT NULL,
                overview TEXT NOT NULL,
                media_type TEXT NOT NULL,
                is_container INTEGER NOT NULL DEFAULT 0,
                container_key TEXT NOT NULL DEFAULT '',
                duration REAL NOT NULL DEFAULT 0,
                rating REAL NOT NULL DEFAULT 0,
                resume_pos REAL NOT NULL DEFAULT 0,
                updated_at REAL NOT NULL,
                PRIMARY KEY (server_id, item_id)
            );
            """)
        _ = exec(handle, "CREATE INDEX IF NOT EXISTS idx_remote_items_server ON remote_items(server_id);")
        self.db = handle
        return handle
    }

    private func exec(_ db: OpaquePointer, _ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    struct IndexRow: Sendable {
        let id: String
        let name: String
        let searchText: String
        let tags: [String]
        let mtime: Double
        let duration: Double
        let width: Int
        let height: Int
        let hdrBadge: String
        let posterKey: String
        let resumePos: Double
        let fileSize: Int64
        let isFolder: Bool

        init(
            id: String,
            name: String,
            searchText: String,
            tags: [String],
            mtime: Double = 0,
            duration: Double = 0,
            width: Int = 0,
            height: Int = 0,
            hdrBadge: String = "",
            posterKey: String = "",
            resumePos: Double = 0,
            fileSize: Int64 = -1,
            isFolder: Bool = false
        ) {
            self.id = id
            self.name = name
            self.searchText = searchText
            self.tags = tags
            self.mtime = mtime
            self.duration = duration
            self.width = width
            self.height = height
            self.hdrBadge = hdrBadge
            self.posterKey = posterKey
            self.resumePos = resumePos
            self.fileSize = fileSize
            self.isFolder = isFolder
        }
    }

    struct CachedDisplayRow: Sendable, Equatable {
        let id: String
        let name: String
        let size: Int64?
        let mtime: Double
        let duration: Double?
        let width: Int?
        let height: Int?
        let hdrBadge: String?
        let posterKey: String?
        let resumePos: Double?
        let isFolder: Bool
    }

    struct RemoteIndexItem: Sendable {
        let itemID: String
        let title: String
        let subtitle: String
        let overview: String
        let mediaType: String
        let isContainer: Bool
        let containerKey: String
        let duration: Double
        let rating: Double
        let resumePos: Double
    }

    struct GlobalSearchHit: Identifiable, Equatable, Sendable {
        enum Source: Equatable, Sendable {
            case local
            case remote(
                serverID: UUID,
                serverName: String,
                serverKind: String,
                itemID: String,
                subtitle: String,
                isContainer: Bool,
                containerKey: String,
                duration: Double?,
                resumePos: Double?
            )
        }

        let id: String
        let dirPath: String
        let name: String
        let source: Source

        init(id: String, dirPath: String, name: String, source: Source = .local) {
            self.id = id
            self.dirPath = dirPath
            self.name = name
            self.source = source
        }
    }

    /// Incrementally updates the cached FTS5 + metadata rows for a directory using `mtime` & content diffing.
    func upsertDirectory(dirPath: String, rows: [IndexRow]) {
        guard !dirPath.isEmpty, let db = ensureOpen() else { return }

        struct ExistingRow {
            let mtime: Double
            let searchText: String
            let tagsJoined: String
            let name: String
            let duration: Double
            let width: Int
            let height: Int
            let hdrBadge: String
            let posterKey: String
            let resumePos: Double
            let fileSize: Int64
            let isFolder: Bool
        }

        // 1. Read existing fingerprints for this directory so unchanged files incur zero write I/O.
        var existing: [String: ExistingRow] = [:]
        var selStmt: OpaquePointer?
        let selSQL = """
            SELECT entry_id, mtime, search_text, tags_csv, name, duration, width, height,
                   hdr_badge, poster_key, resume_pos, file_size, is_folder
            FROM dir_entries WHERE dir_path = ?;
            """
        if sqlite3_prepare_v2(db, selSQL, -1, &selStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(selStmt, 1, dirPath, -1, Self.transientDestructor)
            while sqlite3_step(selStmt) == SQLITE_ROW {
                guard let idC = sqlite3_column_text(selStmt, 0) else { continue }
                let id = String(cString: idC)
                existing[id] = ExistingRow(
                    mtime: sqlite3_column_double(selStmt, 1),
                    searchText: sqlite3_column_text(selStmt, 2).map { String(cString: $0) } ?? "",
                    tagsJoined: sqlite3_column_text(selStmt, 3).map { String(cString: $0) } ?? "",
                    name: sqlite3_column_text(selStmt, 4).map { String(cString: $0) } ?? "",
                    duration: sqlite3_column_double(selStmt, 5),
                    width: Int(sqlite3_column_int(selStmt, 6)),
                    height: Int(sqlite3_column_int(selStmt, 7)),
                    hdrBadge: sqlite3_column_text(selStmt, 8).map { String(cString: $0) } ?? "",
                    posterKey: sqlite3_column_text(selStmt, 9).map { String(cString: $0) } ?? "",
                    resumePos: sqlite3_column_double(selStmt, 10),
                    fileSize: sqlite3_column_int64(selStmt, 11),
                    isFolder: sqlite3_column_int(selStmt, 12) != 0
                )
            }
            sqlite3_finalize(selStmt)
        }

        let incomingIDs = Set(rows.map(\.id))
        let removedIDs = existing.keys.filter { !incomingIDs.contains($0) }

        // Merge preserved display metadata (e.g. previously probed duration/dimensions) so rescans never erase it.
        var mergedChangedRows: [IndexRow] = []
        mergedChangedRows.reserveCapacity(rows.count)
        for row in rows {
            if let prev = existing[row.id] {
                let mergedDuration = row.duration > 0 ? row.duration : prev.duration
                let mergedWidth = row.width > 0 ? row.width : prev.width
                let mergedHeight = row.height > 0 ? row.height : prev.height
                let mergedHDR = !row.hdrBadge.isEmpty ? row.hdrBadge : prev.hdrBadge
                let mergedPoster = !row.posterKey.isEmpty ? row.posterKey : prev.posterKey
                let mergedResume = row.resumePos > 0 ? row.resumePos : prev.resumePos
                let mergedSize = row.fileSize >= 0 ? row.fileSize : prev.fileSize
                let tagsJoined = row.tags.joined(separator: "\u{1F}")
                let changed = abs(prev.mtime - row.mtime) > 0.5
                    || prev.searchText != row.searchText
                    || prev.tagsJoined != tagsJoined
                    || prev.name != row.name
                    || abs(prev.duration - mergedDuration) > 0.5
                    || prev.width != mergedWidth
                    || prev.height != mergedHeight
                    || prev.hdrBadge != mergedHDR
                    || prev.posterKey != mergedPoster
                    || abs(prev.resumePos - mergedResume) > 0.5
                    || prev.fileSize != mergedSize
                    || prev.isFolder != row.isFolder
                if changed {
                    mergedChangedRows.append(IndexRow(
                        id: row.id,
                        name: row.name,
                        searchText: row.searchText,
                        tags: row.tags,
                        mtime: row.mtime,
                        duration: mergedDuration,
                        width: mergedWidth,
                        height: mergedHeight,
                        hdrBadge: mergedHDR,
                        posterKey: mergedPoster,
                        resumePos: mergedResume,
                        fileSize: mergedSize,
                        isFolder: row.isFolder
                    ))
                }
            } else {
                mergedChangedRows.append(row)
            }
        }

        // Fast path: nothing added, removed, or modified.
        if removedIDs.isEmpty && mergedChangedRows.isEmpty { return }

        guard exec(db, "BEGIN IMMEDIATE;") else { return }
        var ok = true

        let idsToDelete = removedIDs + mergedChangedRows.map(\.id)
        if !idsToDelete.isEmpty {
            var delFTS: OpaquePointer?
            var delMeta: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM media_fts WHERE dir_path = ? AND entry_id = ?;", -1, &delFTS, nil) == SQLITE_OK,
               sqlite3_prepare_v2(db, "DELETE FROM dir_entries WHERE dir_path = ? AND entry_id = ?;", -1, &delMeta, nil) == SQLITE_OK {
                for id in idsToDelete {
                    sqlite3_reset(delFTS)
                    sqlite3_clear_bindings(delFTS)
                    sqlite3_bind_text(delFTS, 1, dirPath, -1, Self.transientDestructor)
                    sqlite3_bind_text(delFTS, 2, id, -1, Self.transientDestructor)
                    if sqlite3_step(delFTS) != SQLITE_DONE { ok = false; break }

                    sqlite3_reset(delMeta)
                    sqlite3_clear_bindings(delMeta)
                    sqlite3_bind_text(delMeta, 1, dirPath, -1, Self.transientDestructor)
                    sqlite3_bind_text(delMeta, 2, id, -1, Self.transientDestructor)
                    if sqlite3_step(delMeta) != SQLITE_DONE { ok = false; break }
                }
            } else {
                ok = false
            }
            if let delFTS { sqlite3_finalize(delFTS) }
            if let delMeta { sqlite3_finalize(delMeta) }
        }

        if ok && !mergedChangedRows.isEmpty {
            let now = Date().timeIntervalSince1970
            var insFTS: OpaquePointer?
            var insMeta: OpaquePointer?
            let insMetaSQL = """
                INSERT OR REPLACE INTO dir_entries(
                    dir_path, entry_id, search_text, tags_csv, updated_at, mtime,
                    name, duration, width, height, hdr_badge, poster_key, resume_pos, file_size, is_folder
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """
            if sqlite3_prepare_v2(db, "INSERT INTO media_fts(entry_id, dir_path, name, search_text, tags) VALUES (?, ?, ?, ?, ?);", -1, &insFTS, nil) == SQLITE_OK,
               sqlite3_prepare_v2(db, insMetaSQL, -1, &insMeta, nil) == SQLITE_OK {
                for row in mergedChangedRows {
                    let tagsJoined = row.tags.joined(separator: "\u{1F}")
                    let tagsSpace = row.tags.joined(separator: " ")

                    sqlite3_reset(insFTS)
                    sqlite3_clear_bindings(insFTS)
                    sqlite3_bind_text(insFTS, 1, row.id, -1, Self.transientDestructor)
                    sqlite3_bind_text(insFTS, 2, dirPath, -1, Self.transientDestructor)
                    sqlite3_bind_text(insFTS, 3, row.name, -1, Self.transientDestructor)
                    sqlite3_bind_text(insFTS, 4, row.searchText, -1, Self.transientDestructor)
                    sqlite3_bind_text(insFTS, 5, tagsSpace, -1, Self.transientDestructor)
                    if sqlite3_step(insFTS) != SQLITE_DONE { ok = false; break }

                    sqlite3_reset(insMeta)
                    sqlite3_clear_bindings(insMeta)
                    sqlite3_bind_text(insMeta, 1, dirPath, -1, Self.transientDestructor)
                    sqlite3_bind_text(insMeta, 2, row.id, -1, Self.transientDestructor)
                    sqlite3_bind_text(insMeta, 3, row.searchText, -1, Self.transientDestructor)
                    sqlite3_bind_text(insMeta, 4, tagsJoined, -1, Self.transientDestructor)
                    sqlite3_bind_double(insMeta, 5, now)
                    sqlite3_bind_double(insMeta, 6, row.mtime)
                    sqlite3_bind_text(insMeta, 7, row.name, -1, Self.transientDestructor)
                    sqlite3_bind_double(insMeta, 8, row.duration)
                    sqlite3_bind_int(insMeta, 9, Int32(row.width))
                    sqlite3_bind_int(insMeta, 10, Int32(row.height))
                    sqlite3_bind_text(insMeta, 11, row.hdrBadge, -1, Self.transientDestructor)
                    sqlite3_bind_text(insMeta, 12, row.posterKey, -1, Self.transientDestructor)
                    sqlite3_bind_double(insMeta, 13, row.resumePos)
                    sqlite3_bind_int64(insMeta, 14, row.fileSize)
                    sqlite3_bind_int(insMeta, 15, row.isFolder ? 1 : 0)
                    if sqlite3_step(insMeta) != SQLITE_DONE { ok = false; break }
                }
            } else {
                ok = false
            }
            if let insFTS { sqlite3_finalize(insFTS) }
            if let insMeta { sqlite3_finalize(insMeta) }
        }

        _ = exec(db, ok ? "COMMIT;" : "ROLLBACK;")
    }

    /// Lightweight targeted update of probed display metadata (duration, dimensions, HDR badge, resume)
    /// without rewriting FTS5 rows.
    func updateDisplayMetadata(
        entryID: String,
        duration: Double? = nil,
        width: Int? = nil,
        height: Int? = nil,
        hdrBadge: String? = nil,
        posterKey: String? = nil,
        resumePos: Double? = nil,
        fileSize: Int64? = nil
    ) {
        guard !entryID.isEmpty, let db = ensureOpen() else { return }
        var sets: [String] = []
        if duration != nil { sets.append("duration = ?") }
        if width != nil { sets.append("width = ?") }
        if height != nil { sets.append("height = ?") }
        if hdrBadge != nil { sets.append("hdr_badge = ?") }
        if posterKey != nil { sets.append("poster_key = ?") }
        if resumePos != nil { sets.append("resume_pos = ?") }
        if fileSize != nil { sets.append("file_size = ?") }
        guard !sets.isEmpty else { return }

        let sql = "UPDATE dir_entries SET \(sets.joined(separator: ", ")) WHERE entry_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        var idx: Int32 = 1
        if let duration { sqlite3_bind_double(stmt, idx, duration); idx += 1 }
        if let width { sqlite3_bind_int(stmt, idx, Int32(width)); idx += 1 }
        if let height { sqlite3_bind_int(stmt, idx, Int32(height)); idx += 1 }
        if let hdrBadge { sqlite3_bind_text(stmt, idx, hdrBadge, -1, Self.transientDestructor); idx += 1 }
        if let posterKey { sqlite3_bind_text(stmt, idx, posterKey, -1, Self.transientDestructor); idx += 1 }
        if let resumePos { sqlite3_bind_double(stmt, idx, resumePos); idx += 1 }
        if let fileSize { sqlite3_bind_int64(stmt, idx, fileSize); idx += 1 }
        sqlite3_bind_text(stmt, idx, entryID, -1, Self.transientDestructor)
        _ = sqlite3_step(stmt)
    }

    /// Loads cached search strings, tags, and display metadata for a directory immediately on folder open (0 filesystem I/O).
    func loadCachedDirectoryIndex(dirPath: String) -> (
        searchIndexByID: [String: String],
        tagsByID: [String: Set<String>],
        displayRows: [CachedDisplayRow]
    ) {
        guard !dirPath.isEmpty, let db = ensureOpen() else { return ([:], [:], []) }
        var stmt: OpaquePointer?
        let sql = """
            SELECT entry_id, search_text, tags_csv, name, duration, width, height,
                   hdr_badge, poster_key, resume_pos, file_size, mtime, is_folder
            FROM dir_entries WHERE dir_path = ?;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ([:], [:], []) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, dirPath, -1, Self.transientDestructor)

        var searchIndex: [String: String] = [:]
        var tagsByID: [String: Set<String>] = [:]
        var displayRows: [CachedDisplayRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idC = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: idC)
            if let textC = sqlite3_column_text(stmt, 1) {
                let text = String(cString: textC)
                if !text.isEmpty { searchIndex[id] = text }
            }
            if let tagsC = sqlite3_column_text(stmt, 2) {
                let raw = String(cString: tagsC)
                if !raw.isEmpty {
                    let parts = raw.split(separator: "\u{1F}").map(String.init)
                    if !parts.isEmpty { tagsByID[id] = Set(parts) }
                }
            }
            let storedName = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let name = storedName.isEmpty ? URL(fileURLWithPath: id).lastPathComponent : storedName
            let dur = sqlite3_column_double(stmt, 4)
            let w = Int(sqlite3_column_int(stmt, 5))
            let h = Int(sqlite3_column_int(stmt, 6))
            let hdr = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? ""
            let poster = sqlite3_column_text(stmt, 8).map { String(cString: $0) } ?? ""
            let resume = sqlite3_column_double(stmt, 9)
            let fileSize = sqlite3_column_int64(stmt, 10)
            let mtime = sqlite3_column_double(stmt, 11)
            let isFolder = sqlite3_column_int(stmt, 12) != 0
            displayRows.append(CachedDisplayRow(
                id: id,
                name: name,
                size: fileSize >= 0 ? fileSize : nil,
                mtime: mtime,
                duration: dur > 0 ? dur : nil,
                width: w > 0 ? w : nil,
                height: h > 0 ? h : nil,
                hdrBadge: hdr.isEmpty ? nil : hdr,
                posterKey: poster.isEmpty ? nil : poster,
                resumePos: resume > 0 ? resume : nil,
                isFolder: isFolder
            ))
        }
        return (searchIndex, tagsByID, displayRows)
    }

    /// Upserts sanitized Jellyfin/Emby/Plex metadata into `remote_items` and `media_fts`
    /// for unified local + remote instant search. Never persists tokens or tokenized URLs.
    func upsertRemoteItems(
        serverID: UUID,
        serverName: String,
        serverKind: String,
        items: [RemoteIndexItem]
    ) {
        guard !items.isEmpty, let db = ensureOpen() else { return }
        let sid = serverID.uuidString
        let dirKey = "remote:\(sid)"
        let now = Date().timeIntervalSince1970

        guard exec(db, "BEGIN IMMEDIATE;") else { return }
        var ok = true

        var delFTS: OpaquePointer?
        var insFTS: OpaquePointer?
        var insRemote: OpaquePointer?
        let insRemoteSQL = """
            INSERT OR REPLACE INTO remote_items(
                server_id, item_id, server_name, server_kind, title, subtitle, overview,
                media_type, is_container, container_key, duration, rating, resume_pos, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        if sqlite3_prepare_v2(db, "DELETE FROM media_fts WHERE dir_path = ? AND entry_id = ?;", -1, &delFTS, nil) == SQLITE_OK,
           sqlite3_prepare_v2(db, "INSERT INTO media_fts(entry_id, dir_path, name, search_text, tags) VALUES (?, ?, ?, ?, ?);", -1, &insFTS, nil) == SQLITE_OK,
           sqlite3_prepare_v2(db, insRemoteSQL, -1, &insRemote, nil) == SQLITE_OK {
            for item in items {
                let ftsEntryID = "remote:\(sid):\(item.itemID)"
                let searchText = [item.subtitle, item.overview, serverName, serverKind]
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")

                sqlite3_reset(delFTS)
                sqlite3_clear_bindings(delFTS)
                sqlite3_bind_text(delFTS, 1, dirKey, -1, Self.transientDestructor)
                sqlite3_bind_text(delFTS, 2, ftsEntryID, -1, Self.transientDestructor)
                if sqlite3_step(delFTS) != SQLITE_DONE { ok = false; break }

                sqlite3_reset(insFTS)
                sqlite3_clear_bindings(insFTS)
                sqlite3_bind_text(insFTS, 1, ftsEntryID, -1, Self.transientDestructor)
                sqlite3_bind_text(insFTS, 2, dirKey, -1, Self.transientDestructor)
                sqlite3_bind_text(insFTS, 3, item.title, -1, Self.transientDestructor)
                sqlite3_bind_text(insFTS, 4, searchText, -1, Self.transientDestructor)
                sqlite3_bind_text(insFTS, 5, item.mediaType, -1, Self.transientDestructor)
                if sqlite3_step(insFTS) != SQLITE_DONE { ok = false; break }

                sqlite3_reset(insRemote)
                sqlite3_clear_bindings(insRemote)
                sqlite3_bind_text(insRemote, 1, sid, -1, Self.transientDestructor)
                sqlite3_bind_text(insRemote, 2, item.itemID, -1, Self.transientDestructor)
                sqlite3_bind_text(insRemote, 3, serverName, -1, Self.transientDestructor)
                sqlite3_bind_text(insRemote, 4, serverKind, -1, Self.transientDestructor)
                sqlite3_bind_text(insRemote, 5, item.title, -1, Self.transientDestructor)
                sqlite3_bind_text(insRemote, 6, item.subtitle, -1, Self.transientDestructor)
                sqlite3_bind_text(insRemote, 7, item.overview, -1, Self.transientDestructor)
                sqlite3_bind_text(insRemote, 8, item.mediaType, -1, Self.transientDestructor)
                sqlite3_bind_int(insRemote, 9, item.isContainer ? 1 : 0)
                sqlite3_bind_text(insRemote, 10, item.containerKey, -1, Self.transientDestructor)
                sqlite3_bind_double(insRemote, 11, item.duration)
                sqlite3_bind_double(insRemote, 12, item.rating)
                sqlite3_bind_double(insRemote, 13, item.resumePos)
                sqlite3_bind_double(insRemote, 14, now)
                if sqlite3_step(insRemote) != SQLITE_DONE { ok = false; break }
            }
        } else {
            ok = false
        }
        if let delFTS { sqlite3_finalize(delFTS) }
        if let insFTS { sqlite3_finalize(insFTS) }
        if let insRemote { sqlite3_finalize(insRemote) }
        _ = exec(db, ok ? "COMMIT;" : "ROLLBACK;")
    }

    /// Removes all indexed remote entries for a deleted media server.
    func removeRemoteServer(_ serverID: UUID) {
        guard let db = ensureOpen() else { return }
        let sid = serverID.uuidString
        let dirKey = "remote:\(sid)"
        guard exec(db, "BEGIN IMMEDIATE;") else { return }
        var ok = true
        var stmt1: OpaquePointer?
        var stmt2: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM media_fts WHERE dir_path = ?;", -1, &stmt1, nil) == SQLITE_OK,
           sqlite3_prepare_v2(db, "DELETE FROM remote_items WHERE server_id = ?;", -1, &stmt2, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt1, 1, dirKey, -1, Self.transientDestructor)
            sqlite3_bind_text(stmt2, 1, sid, -1, Self.transientDestructor)
            if sqlite3_step(stmt1) != SQLITE_DONE || sqlite3_step(stmt2) != SQLITE_DONE { ok = false }
        } else {
            ok = false
        }
        if let stmt1 { sqlite3_finalize(stmt1) }
        if let stmt2 { sqlite3_finalize(stmt2) }
        _ = exec(db, ok ? "COMMIT;" : "ROLLBACK;")
    }

    private func buildMatchExpr(_ query: String) -> String? {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map { token -> String in
                let cleaned = token.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
                return cleaned.isEmpty ? "" : "\"\(cleaned)\"*"
            }
            .filter { !$0.isEmpty }
        return tokens.isEmpty ? nil : tokens.joined(separator: " AND ")
    }

    /// Sub-millisecond FTS5 prefix search scoped to a directory.
    func search(dirPath: String, query: String, limit: Int = 500) -> Set<String> {
        guard !dirPath.isEmpty, let matchExpr = buildMatchExpr(query), let db = ensureOpen() else { return [] }

        var stmt: OpaquePointer?
        let sql = "SELECT entry_id FROM media_fts WHERE dir_path = ? AND media_fts MATCH ? LIMIT ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, dirPath, -1, Self.transientDestructor)
        sqlite3_bind_text(stmt, 2, matchExpr, -1, Self.transientDestructor)
        sqlite3_bind_int(stmt, 3, Int32(limit))

        var matched = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let idC = sqlite3_column_text(stmt, 0) {
                matched.insert(String(cString: idC))
            }
        }
        return matched
    }

    /// Cross-directory FTS5 full-text prefix search across all indexed local folders AND remote media servers.
    func searchGlobal(query: String, limit: Int = 150) -> [GlobalSearchHit] {
        guard let matchExpr = buildMatchExpr(query), let db = ensureOpen() else { return [] }

        var stmt: OpaquePointer?
        let sql = "SELECT entry_id, dir_path, name FROM media_fts WHERE media_fts MATCH ? LIMIT ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, matchExpr, -1, Self.transientDestructor)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var rawHits: [(id: String, dirPath: String, name: String)] = []
        var seenIDs = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idC = sqlite3_column_text(stmt, 0),
                  let dirC = sqlite3_column_text(stmt, 1),
                  let nameC = sqlite3_column_text(stmt, 2) else { continue }
            let id = String(cString: idC)
            guard seenIDs.insert(id).inserted else { continue }
            rawHits.append((id, String(cString: dirC), String(cString: nameC)))
        }

        // Hydrate remote_items metadata for any remote hits.
        var remoteMetaStmt: OpaquePointer?
        let hasRemote = rawHits.contains { $0.dirPath.hasPrefix("remote:") }
        if hasRemote {
            _ = sqlite3_prepare_v2(
                db,
                "SELECT server_name, server_kind, subtitle, is_container, container_key, duration, resume_pos FROM remote_items WHERE server_id = ? AND item_id = ?;",
                -1,
                &remoteMetaStmt,
                nil
            )
        }
        defer { if let remoteMetaStmt { sqlite3_finalize(remoteMetaStmt) } }

        var results: [GlobalSearchHit] = []
        results.reserveCapacity(rawHits.count)
        for hit in rawHits {
            if hit.dirPath.hasPrefix("remote:") {
                let sidStr = String(hit.dirPath.dropFirst("remote:".count))
                let prefix = "remote:\(sidStr):"
                guard let serverUUID = UUID(uuidString: sidStr),
                      hit.id.hasPrefix(prefix),
                      let rStmt = remoteMetaStmt else { continue }
                let itemID = String(hit.id.dropFirst(prefix.count))
                sqlite3_reset(rStmt)
                sqlite3_clear_bindings(rStmt)
                sqlite3_bind_text(rStmt, 1, sidStr, -1, Self.transientDestructor)
                sqlite3_bind_text(rStmt, 2, itemID, -1, Self.transientDestructor)
                guard sqlite3_step(rStmt) == SQLITE_ROW else { continue }
                let serverName = sqlite3_column_text(rStmt, 0).map { String(cString: $0) } ?? "Media Server"
                let serverKind = sqlite3_column_text(rStmt, 1).map { String(cString: $0) } ?? "Jellyfin"
                let subtitle = sqlite3_column_text(rStmt, 2).map { String(cString: $0) } ?? ""
                let isContainer = sqlite3_column_int(rStmt, 3) != 0
                let containerKey = sqlite3_column_text(rStmt, 4).map { String(cString: $0) } ?? ""
                let dur = sqlite3_column_double(rStmt, 5)
                let res = sqlite3_column_double(rStmt, 6)
                results.append(GlobalSearchHit(
                    id: hit.id,
                    dirPath: hit.dirPath,
                    name: hit.name,
                    source: .remote(
                        serverID: serverUUID,
                        serverName: serverName,
                        serverKind: serverKind,
                        itemID: itemID,
                        subtitle: subtitle,
                        isContainer: isContainer,
                        containerKey: containerKey,
                        duration: dur > 0 ? dur : nil,
                        resumePos: res > 0 ? res : nil
                    )
                ))
            } else {
                results.append(GlobalSearchHit(
                    id: hit.id,
                    dirPath: hit.dirPath,
                    name: hit.name,
                    source: .local
                ))
            }
        }
        return results
    }

    /// Returns recently played remote media items (Jellyfin / Emby / Plex) with saved resume positions
    /// so Continue Watching can aggregate local files and connected media servers seamlessly.
    func recentRemoteContinueWatching(limit: Int = 8) -> [GlobalSearchHit] {
        guard limit > 0, let db = ensureOpen() else { return [] }
        var stmt: OpaquePointer?
        let sql = """
            SELECT server_id, item_id, server_name, server_kind, title, subtitle,
                   is_container, container_key, duration, resume_pos
            FROM remote_items
            WHERE is_container = 0 AND resume_pos > 5
            ORDER BY updated_at DESC
            LIMIT ?;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var results: [GlobalSearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let sidC = sqlite3_column_text(stmt, 0),
                  let itemC = sqlite3_column_text(stmt, 1),
                  let titleC = sqlite3_column_text(stmt, 4) else { continue }
            let sidStr = String(cString: sidC)
            guard let serverUUID = UUID(uuidString: sidStr) else { continue }
            let itemID = String(cString: itemC)
            let serverName = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "Media Server"
            let serverKind = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "Jellyfin"
            let title = String(cString: titleC)
            let subtitle = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
            let isContainer = sqlite3_column_int(stmt, 6) != 0
            let containerKey = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? ""
            let dur = sqlite3_column_double(stmt, 8)
            let res = sqlite3_column_double(stmt, 9)
            results.append(GlobalSearchHit(
                id: "remote:\(sidStr):\(itemID)",
                dirPath: "remote:\(sidStr)",
                name: title,
                source: .remote(
                    serverID: serverUUID,
                    serverName: serverName,
                    serverKind: serverKind,
                    itemID: itemID,
                    subtitle: subtitle,
                    isContainer: isContainer,
                    containerKey: containerKey,
                    duration: dur > 0 ? dur : nil,
                    resumePos: res > 0 ? res : nil
                )
            ))
        }
        return results
    }
}

/// Extracted @Observable store for browsing Jellyfin / Emby / Plex media servers directly inside the sidebar poster wall.
@MainActor @Observable final class MediaServerSidebarStore {
    var selectedServerID: UUID? = nil
    var stack: [(title: String, key: String?)] = []
    var items: [MediaServerItem] = []
    var loading = false
    var error = ""
    private(set) var activeCredentials: MediaServerCredentials? = nil
    private(set) var activeUserID: String = ""
    private var fetchTask: Task<Void, Never>? = nil

    var isActive: Bool { selectedServerID != nil }

    var activeServerName: String {
        guard let id = selectedServerID else { return "" }
        return MediaServerStore.shared.servers.first(where: { $0.id == id })?.name ?? "Media Server"
    }

    var currentTitle: String {
        stack.last?.title ?? activeServerName
    }

    var canGoBack: Bool { stack.count > 1 }

    func clear() {
        fetchTask?.cancel()
        fetchTask = nil
        selectedServerID = nil
        stack = []
        items = []
        loading = false
        error = ""
        activeCredentials = nil
        activeUserID = ""
    }

    func selectServer(_ id: UUID) {
        fetchTask?.cancel()
        selectedServerID = id
        stack = []
        items = []
        error = ""
        loading = true
        activeCredentials = nil
        activeUserID = ""

        fetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let creds = try MediaServerStore.shared.credentials(for: id)
                let baseURL = try MediaServerAPI.normalizeBaseURL(creds.baseURL)
                var uid = creds.userID
                if creds.kind != .plex && uid.isEmpty {
                    uid = try await MediaServerAPI.resolveJellyfinUserID(baseURL: baseURL, token: creds.token)
                }
                guard !Task.isCancelled else { return }
                self.activeCredentials = creds
                self.activeUserID = uid
                let rootTitle = MediaServerStore.shared.servers.first(where: { $0.id == id })?.name ?? creds.kind.title
                let fetched = (creds.kind == .plex)
                    ? try await MediaServerAPI.fetchPlexItems(baseURL: baseURL, token: creds.token, containerPath: nil)
                    : try await MediaServerAPI.fetchJellyfinItems(baseURL: baseURL, userID: uid, token: creds.token, parentID: nil)
                guard !Task.isCancelled else { return }
                self.stack = [(title: rootTitle, key: nil)]
                self.items = fetched
                self.loading = false
                self.indexFetchedItems(fetched, serverID: id, serverName: rootTitle, serverKind: creds.kind.title)
            } catch {
                guard !Task.isCancelled else { return }
                self.loading = false
                self.error = NetworkMediaError.message(for: error)
            }
        }
    }

    func openContainer(_ item: MediaServerItem) {
        fetchDirectory(title: item.title, key: item.containerKey, push: true)
    }

    func goBack() {
        guard stack.count > 1 else { return }
        stack.removeLast()
        if let top = stack.last {
            fetchDirectory(title: top.title, key: top.key, push: false)
        }
    }

    func reload() {
        if let top = stack.last {
            fetchDirectory(title: top.title, key: top.key, push: false)
        } else if let id = selectedServerID {
            selectServer(id)
        }
    }

    private func indexFetchedItems(
        _ fetched: [MediaServerItem],
        serverID: UUID,
        serverName: String,
        serverKind: String
    ) {
        guard !fetched.isEmpty else { return }
        let sanitized = fetched.map { item in
            MediaLibraryFTSIndex.RemoteIndexItem(
                itemID: item.id,
                title: item.title,
                subtitle: item.subtitle,
                overview: item.overview ?? "",
                mediaType: item.mediaType,
                isContainer: item.isContainer,
                containerKey: item.containerKey,
                duration: item.durationSeconds ?? 0,
                rating: item.rating ?? 0,
                resumePos: item.resumePositionSeconds ?? 0
            )
        }
        Task.detached(priority: .utility) {
            await MediaLibraryFTSIndex.shared.upsertRemoteItems(
                serverID: serverID,
                serverName: serverName,
                serverKind: serverKind,
                items: sanitized
            )
        }
    }

    /// Opens or plays a remote search hit resolved from SQLite FTS5 by reconstructing
    /// authenticated URLs on the fly from macOS Keychain credentials (never from SQLite).
    func openRemoteSearchHit(
        serverID: UUID,
        itemID: String,
        title: String,
        isContainer: Bool,
        containerKey: String,
        duration: Double?,
        resumePos: Double?,
        model: PlayerModel
    ) {
        fetchTask?.cancel()
        error = ""
        if isContainer {
            selectedServerID = serverID
            loading = true
            items = []
            fetchTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let creds = try MediaServerStore.shared.credentials(for: serverID)
                    let baseURL = try MediaServerAPI.normalizeBaseURL(creds.baseURL)
                    var uid = creds.userID
                    if creds.kind != .plex && uid.isEmpty {
                        uid = try await MediaServerAPI.resolveJellyfinUserID(baseURL: baseURL, token: creds.token)
                    }
                    guard !Task.isCancelled else { return }
                    self.activeCredentials = creds
                    self.activeUserID = uid
                    let rootTitle = MediaServerStore.shared.servers.first(where: { $0.id == serverID })?.name ?? creds.kind.title
                    let keyArg = containerKey.isEmpty ? itemID : containerKey
                    let fetched = (creds.kind == .plex)
                        ? try await MediaServerAPI.fetchPlexItems(baseURL: baseURL, token: creds.token, containerPath: keyArg)
                        : try await MediaServerAPI.fetchJellyfinItems(baseURL: baseURL, userID: uid, token: creds.token, parentID: keyArg)
                    guard !Task.isCancelled else { return }
                    self.stack = [(title: rootTitle, key: nil), (title: title, key: keyArg)]
                    self.items = fetched
                    self.loading = false
                    self.indexFetchedItems(fetched, serverID: serverID, serverName: rootTitle, serverKind: creds.kind.title)
                } catch {
                    guard !Task.isCancelled else { return }
                    self.loading = false
                    self.error = NetworkMediaError.message(for: error)
                }
            }
            return
        }

        // Playable remote item: resolve credentials from Keychain and start direct playback.
        fetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let creds = try MediaServerStore.shared.credentials(for: serverID)
                let baseURL = try MediaServerAPI.normalizeBaseURL(creds.baseURL)
                guard !Task.isCancelled else { return }
                if creds.kind == .plex {
                    let metaPath = containerKey.isEmpty ? "/library/metadata/\(itemID)" : containerKey
                    let fetched = try await MediaServerAPI.fetchPlexItems(baseURL: baseURL, token: creds.token, containerPath: metaPath)
                    guard !Task.isCancelled else { return }
                    if let matched = fetched.first(where: { $0.id == itemID && $0.streamURL != nil }) ?? fetched.first(where: { $0.streamURL != nil }) {
                        self.activeCredentials = creds
                        self.play(matched, model: model, append: false)
                    } else {
                        self.error = String(localized: "Unable to resolve Plex stream URL for this item.")
                    }
                } else {
                    var comps = URLComponents(url: baseURL.appendingPathComponent("Videos/\(itemID)/stream"), resolvingAgainstBaseURL: false)
                    comps?.queryItems = [
                        URLQueryItem(name: "static", value: "true"),
                        URLQueryItem(name: "api_key", value: creds.token)
                    ]
                    guard let streamURL = comps?.url else {
                        self.error = String(localized: "Unable to build media stream URL.")
                        return
                    }
                    let resumeStart: Double? = {
                        guard let pos = resumePos, pos > 10 else { return nil }
                        if let dur = duration, dur > 30, pos >= dur - 15 { return nil }
                        return pos
                    }()
                    let request = try NetworkMediaRequest(
                        url: streamURL,
                        extraSubtitleURL: nil,
                        titleOverride: title,
                        startSeconds: resumeStart
                    )
                    model.savePosition(isStopping: true)
                    model.mediaServerQueueMetadata.removeAll()
                    model.mediaServerQueueMetadata[streamURL.absoluteString] = (
                        kind: creds.kind, baseURL: baseURL, token: creds.token,
                        itemID: itemID, durationSeconds: duration ?? 0,
                        chapters: []
                    )
                    model.openNetwork(request, append: false)
                    model.activeMediaServerPlayback = (
                        kind: creds.kind,
                        streamURL: streamURL.absoluteString,
                        baseURL: baseURL,
                        token: creds.token,
                        itemID: itemID,
                        durationSeconds: duration ?? 0
                    )
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = NetworkMediaError.message(for: error)
            }
        }
    }

    private func fetchDirectory(title: String, key: String?, push: Bool) {
        guard let creds = activeCredentials else { return }
        fetchTask?.cancel()
        loading = true
        error = ""
        let uid = activeUserID
        let sid = selectedServerID
        let sName = activeServerName
        fetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let baseURL = try MediaServerAPI.normalizeBaseURL(creds.baseURL)
                let fetched = (creds.kind == .plex)
                    ? try await MediaServerAPI.fetchPlexItems(baseURL: baseURL, token: creds.token, containerPath: key)
                    : try await MediaServerAPI.fetchJellyfinItems(baseURL: baseURL, userID: uid, token: creds.token, parentID: key)
                guard !Task.isCancelled else { return }
                if push { self.stack.append((title: title, key: key)) }
                self.items = fetched
                self.loading = false
                if let sid {
                    self.indexFetchedItems(fetched, serverID: sid, serverName: sName, serverKind: creds.kind.title)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.loading = false
                self.error = NetworkMediaError.message(for: error)
            }
        }
    }

    func updateInMemoryProgress(itemID: String, positionSeconds: Double) {
        guard positionSeconds.isFinite, positionSeconds >= 0,
              let idx = items.firstIndex(where: { $0.id == itemID }) else { return }
        let dur = items[idx].durationSeconds ?? 0
        if dur > 30 && positionSeconds >= dur - 15 {
            items[idx].resumePositionSeconds = nil
        } else if positionSeconds > 5 {
            items[idx].resumePositionSeconds = positionSeconds
        }
    }

    func play(_ item: MediaServerItem, model: PlayerModel, append: Bool) {
        guard let url = item.streamURL, let creds = activeCredentials else { return }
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
            let normalizedBase = try? MediaServerAPI.normalizeBaseURL(creds.baseURL)
            if !append {
                model.savePosition(isStopping: true)
                model.mediaServerQueueMetadata.removeAll()
                model.onMediaServerProgressUpdate = { [weak self] itemID, pos in
                    self?.updateInMemoryProgress(itemID: itemID, positionSeconds: pos)
                }
            }
            if let baseURL = normalizedBase {
                model.mediaServerQueueMetadata[url.absoluteString] = (
                    kind: creds.kind, baseURL: baseURL, token: creds.token,
                    itemID: item.id, durationSeconds: item.durationSeconds ?? 0,
                    chapters: item.chapters
                )
            }
            model.openNetwork(request, append: append)
            if !append, let baseURL = normalizedBase {
                model.activeMediaServerPlayback = (
                    kind: creds.kind,
                    streamURL: url.absoluteString,
                    baseURL: baseURL,
                    token: creds.token,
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
                                kind: creds.kind, baseURL: baseURL, token: creds.token,
                                itemID: nextItem.id, durationSeconds: nextItem.durationSeconds ?? 0,
                                chapters: nextItem.chapters
                            )
                        }
                        model.openNetwork(nextReq, append: true)
                    }
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
