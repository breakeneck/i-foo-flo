// Local SQLite mirror of the FM server stats (playcount, loved) for instant UI,
// plus the offline queue (`pending`) of scrobbles / loves not yet sent.
// Titles are always normalised through cleanQueryTitle (same as the server).

import Foundation
import SQLite3

@MainActor
final class FmCache {
    static let shared = FmCache()

    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("FooBarSwift", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("fmcache.db").path
        if sqlite3_open(path, &db) != SQLITE_OK { db = nil; return }
        exec("""
        CREATE TABLE IF NOT EXISTS track_stats(
            artist TEXT NOT NULL COLLATE NOCASE,
            title  TEXT NOT NULL COLLATE NOCASE,
            playcount INTEGER DEFAULT 0,
            loved     INTEGER DEFAULT 0,
            cached_at REAL DEFAULT 0,
            PRIMARY KEY(artist, title));
        """)
        exec("""
        CREATE TABLE IF NOT EXISTS pending(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL,
            payload TEXT NOT NULL,
            created_at REAL NOT NULL);
        """)
    }

    private func exec(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func prepare(_ sql: String, _ texts: [String] = []) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        for (i, s) in texts.enumerated() { sqlite3_bind_text(stmt, Int32(i + 1), s, -1, transient) }
        return stmt
    }

    struct Stats { var playcount: Int?; var loved: Bool }

    func get(artist: String, title: String) -> Stats? {
        guard let stmt = prepare("SELECT playcount, loved FROM track_stats WHERE artist=? AND title=?",
                                 [artist, cleanQueryTitle(title)]) else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        var pc: Int? = nil
        if sqlite3_column_type(stmt, 0) != SQLITE_NULL {
            let v = Int(sqlite3_column_int(stmt, 0))
            if v >= 0 { pc = v }
        }
        return Stats(playcount: pc, loved: sqlite3_column_int(stmt, 1) == 1)
    }

    /// raw playcount (for local +1 bookkeeping)
    func peek(artist: String, title: String) -> Int? { get(artist: artist, title: title)?.playcount }

    /// one-pass dump of every known playcount/loved (table hydration, migration)
    func all() -> [(artist: String, title: String, playcount: Int, loved: Bool)] {
        var out: [(String, String, Int, Bool)] = []
        guard let stmt = prepare(
            // loved rows count too even without a known playcount (NULL / -1)
            "SELECT artist,title,MAX(COALESCE(playcount,0),0),loved FROM track_stats WHERE playcount >= 0 OR loved=1") else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((String(cString: sqlite3_column_text(stmt, 0)),
                        String(cString: sqlite3_column_text(stmt, 1)),
                        Int(sqlite3_column_int(stmt, 2)),
                        sqlite3_column_int(stmt, 3) == 1))
        }
        return out
    }

    func set(artist: String, title: String, playcount: Int?, loved: Bool?) {
        let sql = """
        INSERT INTO track_stats(artist,title,playcount,loved,cached_at) VALUES(?,?,?,?,?)
        ON CONFLICT(artist,title) DO UPDATE SET
            playcount=COALESCE(?,playcount), loved=COALESCE(?,loved), cached_at=?
        """
        guard let stmt = prepare(sql, [artist, cleanQueryTitle(title)]) else { return }
        defer { sqlite3_finalize(stmt) }
        let now = Date().timeIntervalSince1970
        sqlite3_bind_int(stmt, 3, Int32(playcount ?? 0))
        sqlite3_bind_int(stmt, 4, Int32(loved == true ? 1 : 0))
        sqlite3_bind_double(stmt, 5, now)
        if let pc = playcount { sqlite3_bind_int(stmt, 6, Int32(pc)) } else { sqlite3_bind_null(stmt, 6) }
        if let l = loved { sqlite3_bind_int(stmt, 7, l ? 1 : 0) } else { sqlite3_bind_null(stmt, 7) }
        sqlite3_bind_double(stmt, 8, now)
        sqlite3_step(stmt)
    }

    /// merge /api/stats into the cache: playcount = max(local, server), loved = server's
    /// (only called after a successful migration). Rows absent from the answer are untouched.
    func mergeFromServer(_ rows: [(artist: String, title: String, playcount: Int, loved: Bool)]) {
        exec("BEGIN")
        for r in rows {
            let local = peek(artist: r.artist, title: r.title) ?? 0
            set(artist: r.artist, title: r.title, playcount: max(local, r.playcount), loved: r.loved)
        }
        exec("COMMIT")
    }

    // MARK: offline queue

    struct PendingItem { var id: Int64; var kind: String; var payload: [String: Any] }

    func enqueue(kind: String, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8),
              let stmt = prepare("INSERT INTO pending(kind,payload,created_at) VALUES(?,?,?)", [kind, json])
        else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    /// all queued items, oldest first
    func pendingItems() -> [PendingItem] {
        var out: [PendingItem] = []
        guard let stmt = prepare("SELECT id,kind,payload FROM pending ORDER BY id") else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let json = String(cString: sqlite3_column_text(stmt, 2))
            let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
            out.append(PendingItem(id: sqlite3_column_int64(stmt, 0),
                                   kind: String(cString: sqlite3_column_text(stmt, 1)), payload: obj))
        }
        return out
    }

    func firstPending() -> PendingItem? { pendingItems().first }

    func removePending(id: Int64) {
        guard let stmt = prepare("DELETE FROM pending WHERE id=?") else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        sqlite3_step(stmt)
    }

    func pendingCount() -> Int {
        guard let stmt = prepare("SELECT COUNT(*) FROM pending") else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }
}
