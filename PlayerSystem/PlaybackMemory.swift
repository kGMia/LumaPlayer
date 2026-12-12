// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import SQLite3

struct PlaybackFileStamp: Codable, Equatable, Sendable {
    let size: Int
    let modified: Date
    static func read(_ path: String) -> Self? {
        guard path.hasPrefix("/"), let v = try? URL(fileURLWithPath: path).resourceValues(
            forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
            v.isRegularFile == true, let size = v.fileSize, let modified = v.contentModificationDate else { return nil }
        return Self(size: size, modified: modified)
    }
}
struct PlaybackMemoryRecord: Codable, Sendable {
    let stamp: PlaybackFileStamp
    let updated: Date
    let position: Double
    let speed: Double
    let audio: String?
    let subtitle: String?
    let secondarySubtitle: String?
    let externalSubtitle: String?
    let externalSecondarySubtitle: String?

    init(stamp: PlaybackFileStamp,
         updated: Date,
         position: Double,
         speed: Double,
         audio: String?,
         subtitle: String?,
         secondarySubtitle: String?,
         externalSubtitle: String? = nil,
         externalSecondarySubtitle: String? = nil) {
        self.stamp = stamp
        self.updated = updated
        self.position = position
        self.speed = speed
        self.audio = audio
        self.subtitle = subtitle
        self.secondarySubtitle = secondarySubtitle
        self.externalSubtitle = externalSubtitle
        self.externalSecondarySubtitle = externalSecondarySubtitle
    }

    static func embeddedSelection(_ id: String, type: String, tracks: [[String: Any]]) -> String? {
        if id == "no" { return "no" }
        guard let number = Int(id), tracks.contains(where: {
            ($0["id"] as? Int) == number && $0["type"] as? String == type && $0["external"] as? Bool != true
        }) else { return nil }
        return id
    }

    static func externalSubtitlePath(_ id: String, tracks: [[String: Any]]) -> String? {
        guard let number = Int(id),
              let match = tracks.first(where: {
                  ($0["id"] as? Int) == number && $0["type"] as? String == "sub" && $0["external"] as? Bool == true
              }),
              let path = match["external-filename"] as? String,
              path.hasPrefix("/") else { return nil }
        return path
    }

    func options(resume: Bool, selections: Bool) -> [String: String] {
        var result: [String: String] = [:]
        if resume, position.isFinite, position > 5 { result["start"] = String(position) }
        if selections {
            if speed.isFinite, (0.1...8).contains(speed) { result["speed"] = String(speed) }
            for (key, value) in [("aid", audio), ("sid", subtitle), ("secondary-sid", secondarySubtitle)] {
                if let value, value == "no" || (Int(value).map { $0 > 0 } ?? false) { result[key] = value }
            }
            if subtitle != "no", subtitle != nil, subtitle == secondarySubtitle { result["secondary-sid"] = "no" }
        }
        return result
    }
}

nonisolated(unsafe) private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private struct SendableSQLiteHandle: @unchecked Sendable { let pointer: OpaquePointer }

@MainActor final class PlaybackMemory {
    private static let maxRecords = 5000
    private static let pruneThreshold = 5500
    private let defaults: UserDefaults
    private let legacyKey = "localPlaybackMemory.v1"
    private let dbURL: URL
    nonisolated(unsafe) private var db: OpaquePointer?
    private let dbQueue = DispatchQueue(label: "com.lumaplayer.playback-memory.db", qos: .utility)
    private let recordsLock = NSLock()
    nonisolated(unsafe) private var records: [String: PlaybackMemoryRecord] = [:]
    nonisolated(unsafe) private var animeOverrides: [String: String] = [:]

    init(defaults: UserDefaults = .standard, databaseURL: URL? = nil) {
        self.defaults = defaults
        if let databaseURL {
            self.dbURL = databaseURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            let dir = support.appendingPathComponent("LumaPlayer", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.dbURL = dir.appendingPathComponent("playback_memory.sqlite")
        }
        openDatabase()
        loadAllRecords()
        migrateLegacyUserDefaultsIfNeeded()
    }

    deinit {
        let handle = db
        dbQueue.sync {
            if let handle { sqlite3_close(handle) }
        }
    }

    private func openDatabase() {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            return
        }
        db = handle
        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS playback_memory (
            path TEXT PRIMARY KEY,
            file_size INTEGER NOT NULL,
            file_mtime REAL NOT NULL,
            updated REAL NOT NULL,
            position REAL NOT NULL,
            speed REAL NOT NULL,
            audio TEXT,
            subtitle TEXT,
            secondary_subtitle TEXT,
            external_subtitle TEXT,
            external_secondary_subtitle TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_playback_memory_updated ON playback_memory(updated DESC);
        CREATE TABLE IF NOT EXISTS anime_overrides (
            scope_key TEXT PRIMARY KEY,
            mode TEXT NOT NULL,
            updated REAL NOT NULL
        );
        """
        sqlite3_exec(handle, schema, nil, nil, nil)
    }

    private func loadAllRecords() {
        guard let db else { return }
        let sql = """
        SELECT path, file_size, file_mtime, updated, position, speed,
               audio, subtitle, secondary_subtitle, external_subtitle, external_secondary_subtitle
        FROM playback_memory;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        func text(_ col: Int32) -> String? {
            guard let ptr = sqlite3_column_text(stmt, col) else { return nil }
            return String(cString: ptr)
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let path = text(0) else { continue }
            let stamp = PlaybackFileStamp(
                size: Int(sqlite3_column_int64(stmt, 1)),
                modified: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 2))
            )
            let record = PlaybackMemoryRecord(
                stamp: stamp,
                updated: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 3)),
                position: sqlite3_column_double(stmt, 4),
                speed: sqlite3_column_double(stmt, 5),
                audio: text(6),
                subtitle: text(7),
                secondarySubtitle: text(8),
                externalSubtitle: text(9),
                externalSecondarySubtitle: text(10)
            )
            records[path] = record
        }
        var overrideStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT scope_key, mode FROM anime_overrides;", -1, &overrideStmt, nil) == SQLITE_OK,
           let overrideStmt {
            defer { sqlite3_finalize(overrideStmt) }
            while sqlite3_step(overrideStmt) == SQLITE_ROW {
                if let kPtr = sqlite3_column_text(overrideStmt, 0),
                   let vPtr = sqlite3_column_text(overrideStmt, 1) {
                    animeOverrides[String(cString: kPtr)] = String(cString: vPtr)
                }
            }
        }
    }

    private func migrateLegacyUserDefaultsIfNeeded() {
        guard let data = defaults.data(forKey: legacyKey),
              let legacy = try? JSONDecoder().decode([String: PlaybackMemoryRecord].self, from: data) else {
            return
        }
        for (path, rec) in legacy where records[path] == nil {
            records[path] = rec
            upsertSQLite(rec, for: path)
        }
        defaults.removeObject(forKey: legacyKey)
    }

    private func upsertSQLite(_ record: PlaybackMemoryRecord, for path: String) {
        guard let raw = db else { return }
        let handle = SendableSQLiteHandle(pointer: raw)
        dbQueue.async {
            let sql = """
            INSERT OR REPLACE INTO playback_memory (
                path, file_size, file_mtime, updated, position, speed,
                audio, subtitle, secondary_subtitle, external_subtitle, external_secondary_subtitle
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle.pointer, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            func bindText(_ col: Int32, _ value: String?) {
                if let value {
                    sqlite3_bind_text(stmt, col, value, -1, sqliteTransient)
                } else {
                    sqlite3_bind_null(stmt, col)
                }
            }
            bindText(1, path)
            sqlite3_bind_int64(stmt, 2, Int64(record.stamp.size))
            sqlite3_bind_double(stmt, 3, record.stamp.modified.timeIntervalSinceReferenceDate)
            sqlite3_bind_double(stmt, 4, record.updated.timeIntervalSinceReferenceDate)
            sqlite3_bind_double(stmt, 5, record.position)
            sqlite3_bind_double(stmt, 6, record.speed)
            bindText(7, record.audio)
            bindText(8, record.subtitle)
            bindText(9, record.secondarySubtitle)
            bindText(10, record.externalSubtitle)
            bindText(11, record.externalSecondarySubtitle)
            sqlite3_step(stmt)
        }
    }

    private func deleteSQLite(_ path: String) {
        guard let raw = db else { return }
        let handle = SendableSQLiteHandle(pointer: raw)
        dbQueue.async {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle.pointer, "DELETE FROM playback_memory WHERE path = ?;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, path, -1, sqliteTransient)
            sqlite3_step(stmt)
        }
    }

    private func pruneIfNeeded() {
        recordsLock.lock()
        let needsPrune = records.count > Self.pruneThreshold
        if needsPrune {
            let retained = records.sorted { $0.value.updated > $1.value.updated }.prefix(Self.maxRecords)
            records = Dictionary(uniqueKeysWithValues: retained.map { ($0.key, $0.value) })
        }
        recordsLock.unlock()
        guard needsPrune, let raw = db else { return }
        let handle = SendableSQLiteHandle(pointer: raw)
        let limit = Self.maxRecords
        dbQueue.async {
            let sql = """
            DELETE FROM playback_memory
            WHERE path NOT IN (
                SELECT path FROM playback_memory ORDER BY updated DESC LIMIT \(limit)
            );
            """
            sqlite3_exec(handle.pointer, sql, nil, nil, nil)
        }
    }

    /// O(1) in-memory check so `on_load` skips blocking filesystem `stat` for brand-new files.
    nonisolated func hasCandidateRecord(for path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        recordsLock.lock()
        let exists = records[path] != nil
        recordsLock.unlock()
        return exists
    }

    /// Thread-safe read-only lookup for mpv's background `on_load` hook without hopping to MainActor.
    nonisolated func threadSafeRecord(for path: String, stamp: PlaybackFileStamp) -> PlaybackMemoryRecord? {
        guard path.hasPrefix("/") else { return nil }
        recordsLock.lock()
        let record = records[path]
        recordsLock.unlock()
        guard let record, record.stamp == stamp else { return nil }
        return record
    }

    func record(for path: String, stamp: PlaybackFileStamp) -> PlaybackMemoryRecord? {
        guard path.hasPrefix("/") else { return nil }
        recordsLock.lock()
        let record = records[path]
        recordsLock.unlock()
        guard let record else { return nil }
        guard record.stamp == stamp else { remove(path); return nil }
        return record
    }

    func savedPosition(for path: String) -> Double? {
        guard path.hasPrefix("/") else { return nil }
        recordsLock.lock()
        let pos = records[path]?.position
        recordsLock.unlock()
        guard let pos, pos.isFinite, pos > 5 else { return nil }
        return pos
    }

    func save(_ record: PlaybackMemoryRecord, for path: String) {
        guard path.hasPrefix("/"), record.position.isFinite, record.position >= 0, record.speed.isFinite else { return }
        recordsLock.lock()
        if let old = records[path], old.stamp == record.stamp,
           old.position == record.position, old.speed == record.speed,
           old.audio == record.audio, old.subtitle == record.subtitle,
           old.secondarySubtitle == record.secondarySubtitle,
           old.externalSubtitle == record.externalSubtitle,
           old.externalSecondarySubtitle == record.externalSecondarySubtitle {
            recordsLock.unlock()
            return
        }
        records[path] = record
        recordsLock.unlock()
        upsertSQLite(record, for: path)
        pruneIfNeeded()
    }

    func remove(_ path: String) {
        recordsLock.lock()
        let removed = records.removeValue(forKey: path)
        recordsLock.unlock()
        guard removed != nil else { return }
        deleteSQLite(path)
    }

    func resetPosition(for path: String) {
        recordsLock.lock()
        let old = records[path]
        recordsLock.unlock()
        guard let old, old.position != 0 else { return }
        let updated = PlaybackMemoryRecord(
            stamp: old.stamp,
            updated: Date(),
            position: 0,
            speed: old.speed,
            audio: old.audio,
            subtitle: old.subtitle,
            secondarySubtitle: old.secondarySubtitle,
            externalSubtitle: old.externalSubtitle,
            externalSecondarySubtitle: old.externalSecondarySubtitle
        )
        recordsLock.lock()
        records[path] = updated
        recordsLock.unlock()
        upsertSQLite(updated, for: path)
    }

    func animeOverride(forScope scope: String) -> String? {
        guard !scope.isEmpty else { return nil }
        recordsLock.lock()
        let mode = animeOverrides[scope]
        recordsLock.unlock()
        return mode
    }

    func setAnimeOverride(_ mode: String, forScope scope: String) {
        guard !scope.isEmpty else { return }
        let normalized = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        recordsLock.lock()
        if normalized.isEmpty || normalized == "auto" {
            animeOverrides.removeValue(forKey: scope)
        } else {
            animeOverrides[scope] = normalized
        }
        recordsLock.unlock()
        guard let raw = db else { return }
        let handle = SendableSQLiteHandle(pointer: raw)
        let now = Date().timeIntervalSinceReferenceDate
        dbQueue.async {
            if normalized.isEmpty || normalized == "auto" {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(handle.pointer, "DELETE FROM anime_overrides WHERE scope_key = ?;", -1, &stmt, nil) == SQLITE_OK,
                      let stmt else { return }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, scope, -1, sqliteTransient)
                sqlite3_step(stmt)
            } else {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(handle.pointer, "INSERT OR REPLACE INTO anime_overrides (scope_key, mode, updated) VALUES (?, ?, ?);", -1, &stmt, nil) == SQLITE_OK,
                      let stmt else { return }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, scope, -1, sqliteTransient)
                sqlite3_bind_text(stmt, 2, normalized, -1, sqliteTransient)
                sqlite3_bind_double(stmt, 3, now)
                sqlite3_step(stmt)
            }
        }
    }

    func clear() {
        recordsLock.lock()
        records.removeAll()
        animeOverrides.removeAll()
        recordsLock.unlock()
        defaults.removeObject(forKey: legacyKey)
        if let raw = db {
            let handle = SendableSQLiteHandle(pointer: raw)
            dbQueue.async {
                sqlite3_exec(handle.pointer, "DELETE FROM playback_memory; DELETE FROM anime_overrides;", nil, nil, nil)
            }
        }
    }
}

/// Monotonic, once-per-open notice. Playback confirmation comes from mpv, not
/// from the saved preference or merely accepting the start option.
struct PlaybackResumeNotice {
    private var epoch: UInt64?
    private var dismissed = false
    private var expires = 0.0
    private var position: Double?
    mutating func update(epoch next: UInt64, confirmed: Double?, ready: Bool, now: Double) -> Double? {
        if epoch != next { epoch = next; dismissed = false; expires = 0; position = nil }
        guard ready, !dismissed else { return nil }
        if position != nil && confirmed == nil { dismiss(); return nil }
        if position == nil, let confirmed, confirmed.isFinite, confirmed > 5 {
            position = confirmed; expires = now + 6
        }
        if position != nil && now >= expires { dismiss(); return nil }
        return position
    }
    mutating func dismiss() { dismissed = true; position = nil }
}

/// Native option property lists are scoped to the unchanged source file, never
/// translated into mpv track numbers. Empty data represents an explicit Off.
@MainActor enum SystemTrackMemory {
    private static let key = "systemTrackMemory.v1"
    private struct Entry: Codable {
        let stamp: PlaybackFileStamp
        var updated: Date
        var selections: [String: Data]
    }
    private static func read(_ defaults: UserDefaults) -> [String: Entry] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }
    static func selections(for path: String, stamp: PlaybackFileStamp, defaults: UserDefaults = .standard) -> [String: Data] {
        guard let entry = read(defaults)[path], entry.stamp == stamp else { return [:] }
        return entry.selections
    }
    static func save(_ data: Data, type: String, path: String, stamp: PlaybackFileStamp, defaults: UserDefaults = .standard) {
        guard path.hasPrefix("/"), ["aid", "sid"].contains(type), data.count <= 65_536 else { return }
        var records = read(defaults)
        var entry = records[path].flatMap { $0.stamp == stamp ? $0 : nil } ?? Entry(stamp: stamp, updated: Date(), selections: [:])
        guard entry.selections[type] != data else { return }
        entry.selections[type] = data; entry.updated = Date(); records[path] = entry
        if records.count > 100 { records = Dictionary(uniqueKeysWithValues: records.sorted { $0.value.updated > $1.value.updated }.prefix(100).map { ($0.key, $0.value) }) }
        if let encoded = try? JSONEncoder().encode(records) { defaults.set(encoded, forKey: key) }
    }
    static func clear(defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }
}

/// Conservative cross-backend matching: never use track order as identity.
struct TrackHandoffChoice: Equatable, Sendable {
    let language: String
    let title: String
    var disabled = false
    static let off = Self(language: "", title: "", disabled: true)
    private static func languageKey(_ value: String) -> String {
        let base = value.lowercased().replacingOccurrences(of: "_", with: "-")
        let parts = base.split(separator: "-", maxSplits: 1).map(String.init)
        let aliases = ["eng":"en", "zho":"zh", "chi":"zh", "jpn":"ja", "kor":"ko", "fra":"fr", "fre":"fr", "deu":"de", "ger":"de", "spa":"es", "ita":"it", "por":"pt", "rus":"ru"]
        guard let first = parts.first, !["und", "unknown"].contains(first) else { return "" }
        return (aliases[first] ?? first) + (parts.count > 1 ? "-" + parts[1] : "")
    }
    static func match(_ choice: Self, among candidates: [(String, Self)]) -> String? {
        if choice.disabled { return "no" }
        let language = languageKey(choice.language)
        let title = choice.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !language.isEmpty || !title.isEmpty else { return nil }
        var matches = candidates.filter { !$0.1.disabled }
        if !language.isEmpty {
            matches = matches.filter { languageKey($0.1.language) == language }
        }
        if !title.isEmpty {
            let titled = matches.filter { $0.1.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == title }
            if !titled.isEmpty { matches = titled }
            else if language.isEmpty { return nil }
        }
        return matches.count == 1 ? matches[0].0 : nil
    }
}
