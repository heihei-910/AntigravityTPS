import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Incremental SQLite key-value cache store. Only changed entries are written per update,
/// avoiding full-file JSON rewrites and 300-second throttle loss windows.
public final class SQLiteCacheStore {
    public let url: URL
    private let schemaVersion: Int
    private let lock = NSLock()
    private var db: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(url: URL, schemaVersion: Int) throws {
        self.url = url
        self.schemaVersion = schemaVersion
        try openAndMigrate()
    }

    deinit {
        lock.lock()
        if let db { sqlite3_close(db); self.db = nil }
        lock.unlock()
    }

    private func openAndMigrate() throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard status == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开缓存数据库"
            if let handle { sqlite3_close(handle) }
            throw MonitorError.database(msg)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        db = handle

        sqlite3_busy_timeout(handle, 500)
        _ = sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        _ = sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil)

        try execute("""
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS entries (
                namespace TEXT NOT NULL,
                entry_key TEXT NOT NULL,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY (namespace, entry_key)
            );
            """)

        let storedVersion = readMetaUnlocked("schema_version").flatMap(Int.init)
        if storedVersion != schemaVersion {
            try execute("DELETE FROM entries;")
            try writeMetaUnlocked("schema_version", String(schemaVersion))
        }
    }

    private func execute(_ sql: String) throws {
        guard let db else { throw MonitorError.database("缓存数据库未打开") }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func readMetaUnlocked(_ key: String) -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = ?", -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: ptr)
    }

    private func writeMetaUnlocked(_ key: String, _ value: String) throws {
        guard let db else { throw MonitorError.database("缓存数据库未打开") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, value, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func readMeta(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return readMetaUnlocked(key)
    }

    public func writeMeta(_ key: String, _ value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeMetaUnlocked(key, value)
    }

    public func loadAll<T: Decodable>(namespace: String, as type: T.Type = T.self) throws -> [String: T] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw MonitorError.database("缓存数据库未打开") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT entry_key, payload FROM entries WHERE namespace = ?", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, namespace, -1, sqliteTransient)
        var result: [String: T] = [:]
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            if let keyPtr = sqlite3_column_text(stmt, 0),
               let blobPtr = sqlite3_column_blob(stmt, 1) {
                let count = Int(sqlite3_column_bytes(stmt, 1))
                let data = Data(bytes: blobPtr, count: count)
                if let value = try? decoder.decode(T.self, from: data) {
                    result[String(cString: keyPtr)] = value
                }
            }
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else {
            throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
        }
        return result
    }

    public func applyBatch<T: Encodable>(namespace: String, upserts: [String: T], deletions: Set<String>) throws {
        guard !upserts.isEmpty || !deletions.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw MonitorError.database("缓存数据库未打开") }

        try execute("BEGIN IMMEDIATE;")
        do {
            let now = Date().timeIntervalSince1970
            if !deletions.isEmpty {
                var delStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "DELETE FROM entries WHERE namespace = ? AND entry_key = ?", -1, &delStmt, nil) == SQLITE_OK, let delStmt else {
                    throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(delStmt) }
                for key in deletions {
                    sqlite3_reset(delStmt)
                    sqlite3_clear_bindings(delStmt)
                    sqlite3_bind_text(delStmt, 1, namespace, -1, sqliteTransient)
                    sqlite3_bind_text(delStmt, 2, key, -1, sqliteTransient)
                    guard sqlite3_step(delStmt) == SQLITE_DONE else {
                        throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
                    }
                }
            }

            if !upserts.isEmpty {
                var putStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO entries (namespace, entry_key, payload, updated_at) VALUES (?, ?, ?, ?)", -1, &putStmt, nil) == SQLITE_OK, let putStmt else {
                    throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(putStmt) }
                for (key, value) in upserts {
                    let data = try encoder.encode(value)
                    sqlite3_reset(putStmt)
                    sqlite3_clear_bindings(putStmt)
                    sqlite3_bind_text(putStmt, 1, namespace, -1, sqliteTransient)
                    sqlite3_bind_text(putStmt, 2, key, -1, sqliteTransient)
                    _ = data.withUnsafeBytes { raw in
                        sqlite3_bind_blob(putStmt, 3, raw.baseAddress, Int32(raw.count), sqliteTransient)
                    }
                    sqlite3_bind_double(putStmt, 4, now)
                    guard sqlite3_step(putStmt) == SQLITE_DONE else {
                        throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
                    }
                }
            }
            try execute("COMMIT;")
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }
}
