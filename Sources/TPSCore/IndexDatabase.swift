import Foundation
import SQLite3

private let idxTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct QueryFilter: Equatable, Sendable {
    public var cutoff: Double
    public var model: String
    public var query: String

    public init(cutoff: Double = 0, model: String = "全部模型", query: String = "") {
        self.cutoff = cutoff
        self.model = model
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isUnfilteredExceptCutoff: Bool {
        (model == "全部模型" || model.isEmpty) && query.isEmpty
    }
}

public struct AGYAggregateStats: Equatable, Sendable {
    public var requestCount: Int = 0
    public var validRequestCount: Int = 0
    public var weightedRequestTPS: Double?
    public var turnCount: Int = 0
    public var completedTurnCount: Int = 0
    public var weightedTurnEndToEndTPS: Double?
    public var totalInput: Int = 0
    public var totalCache: Int = 0
    public var totalOutput: Int = 0
    public var invalidCount: Int = 0
    public var totalFiles: Int = 0
    public var missingUpstreamCount: Int = 0

    public var grandTotalTokens: Int { totalInput + totalCache + totalOutput }
    public var cacheHitRate: Double? {
        let totalIn = totalInput + totalCache
        return totalIn > 0 ? Double(totalCache) / Double(totalIn) : nil
    }

    public init() {}
}

public struct CodexAggregateStats: Equatable, Sendable {
    public var requestCount: Int = 0
    public var validRequestCount: Int = 0
    public var weightedRequestTPS: Double?
    public var turnCount: Int = 0
    public var weightedTurnTPS: Double?
    public var usageTotalTokens: Int = 0
    public var usageRequestCount: Int = 0
    public var totalFiles: Int = 0
    public var compressedFiles: Int = 0
    public var skipped: Int = 0

    public init() {}
}

public struct AGYFileMeta: Equatable, Sendable {
    public var path: String
    public var signature: String
    public var invalid: Int

    public init(path: String, signature: String, invalid: Int) {
        self.path = path
        self.signature = signature
        self.invalid = invalid
    }
}

public struct CodexFileMeta: Equatable, Sendable {
    public var path: String
    public var offset: Int
    public var size: Int
    public var inode: UInt64
    public var modified: Double
    public var cursorData: Data

    public init(path: String, offset: Int, size: Int, inode: UInt64, modified: Double, cursorData: Data) {
        self.path = path
        self.offset = offset
        self.size = size
        self.inode = inode
        self.modified = modified
        self.cursorData = cursorData
    }
}

public struct AGYFileBatch {
    public var meta: AGYFileMeta
    public var requests: [SpeedRecord]
    public var turns: [TurnRecord]

    public init(meta: AGYFileMeta, requests: [SpeedRecord], turns: [TurnRecord]) {
        self.meta = meta
        self.requests = requests
        self.turns = turns
    }
}

public struct CodexFileBatch {
    public var meta: CodexFileMeta
    public var replaceExistingRows: Bool
    public var requests: [CodexSpeedRecord]
    public var turns: [CodexTurnRecord]
    public var usageRecords: [UsageRecord]

    public init(meta: CodexFileMeta, replaceExistingRows: Bool = false, requests: [CodexSpeedRecord], turns: [CodexTurnRecord], usageRecords: [UsageRecord]) {
        self.meta = meta
        self.replaceExistingRows = replaceExistingRows
        self.requests = requests
        self.turns = turns
        self.usageRecords = usageRecords
    }
}

/// v3.0.0 Dictionary-normalized relational SQLite WAL index engine.
/// Stores 4-byte integer IDs for files, models, and accounts across fact tables and B-tree indexes,
/// slashing disk footprint & mmap pressure while maintaining delta-updated daily/model summary tables
/// for sub-millisecond dashboard aggregations even at 1,000,000+ rows.
public final class IndexDatabase {
    public let url: URL
    private let schemaVersion = 3
    private let writeLock = NSLock()
    private let readLock = NSLock()
    private var writeDB: OpaquePointer?
    private var readDB: OpaquePointer?

    // In-memory bidirectional dictionary caches (guarded by writeLock on mutation, read via snapshot/lock)
    private var dictLock = NSLock()
    private var fileIDByPath: [String: Int64] = [:]
    private var modelIDByName: [String: Int64] = [:]
    private var modelNameByID: [Int64: String] = [:]
    private var accountIDByEmail: [String: Int64] = [:]
    private var accountEmailByID: [Int64: String] = [:]

    public init(url: URL) throws {
        self.url = url
        try openAndMigrate()
        loadDictionaries()
    }

    deinit {
        readLock.lock()
        if let readDB { sqlite3_close(readDB); self.readDB = nil }
        readLock.unlock()

        writeLock.lock()
        if let writeDB { sqlite3_close(writeDB); self.writeDB = nil }
        writeLock.unlock()
    }

    private func openAndMigrate() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        var wdb: OpaquePointer?
        guard sqlite3_open_v2(url.path, &wdb, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let wdb else {
            let msg = wdb.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开索引数据库"
            if let wdb { sqlite3_close(wdb) }
            throw MonitorError.database(msg)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        writeDB = wdb

        sqlite3_busy_timeout(wdb, 2000)
        _ = sqlite3_exec(wdb, """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA temp_store=MEMORY;
            PRAGMA mmap_size=134217728;
            PRAGMA cache_size=-16384;
            """, nil, nil, nil)

        try exec(wdb, "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);")
        let storedVersion = readMeta(wdb, "schema_version").flatMap(Int.init)
        if storedVersion != schemaVersion {
            try exec(wdb, """
                DROP TABLE IF EXISTS agy_files;
                DROP TABLE IF EXISTS agy_requests;
                DROP TABLE IF EXISTS agy_turns;
                DROP TABLE IF EXISTS agy_daily_model_stats;
                DROP TABLE IF EXISTS agy_titles;
                DROP TABLE IF EXISTS agy_subagents;
                DROP TABLE IF EXISTS codex_files;
                DROP TABLE IF EXISTS codex_requests;
                DROP TABLE IF EXISTS codex_turns;
                DROP TABLE IF EXISTS codex_usage;
                DROP TABLE IF EXISTS codex_daily_model_stats;
                DROP TABLE IF EXISTS codex_daily_usage_stats;
                DROP TABLE IF EXISTS codex_titles;
                DROP TABLE IF EXISTS dict_files;
                DROP TABLE IF EXISTS dict_models;
                DROP TABLE IF EXISTS dict_accounts;
                """)
            try writeMeta(wdb, "schema_version", String(schemaVersion))
        }

        try exec(wdb, """
            CREATE TABLE IF NOT EXISTS dict_files (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT UNIQUE NOT NULL
            );
            CREATE TABLE IF NOT EXISTS dict_models (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT UNIQUE NOT NULL
            );
            CREATE TABLE IF NOT EXISTS dict_accounts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                email TEXT UNIQUE NOT NULL
            );

            CREATE TABLE IF NOT EXISTS model_catalog_dynamic (
                enum_code INTEGER PRIMARY KEY,
                label TEXT NOT NULL,
                endpoint TEXT
            );
            CREATE TABLE IF NOT EXISTS model_enum_history (
                enum_code INTEGER NOT NULL,
                endpoint TEXT NOT NULL,
                label TEXT NOT NULL,
                first_seen REAL NOT NULL,
                last_seen REAL NOT NULL,
                hit_count INTEGER NOT NULL DEFAULT 1,
                PRIMARY KEY (enum_code, endpoint)
            );

            CREATE TABLE IF NOT EXISTS agy_files (
                file_id INTEGER PRIMARY KEY,
                signature TEXT NOT NULL,
                invalid INTEGER NOT NULL DEFAULT 0,
                updated_at REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS agy_requests (
                id TEXT PRIMARY KEY,
                file_id INTEGER NOT NULL,
                thread_id TEXT NOT NULL,
                store TEXT NOT NULL,
                model_id INTEGER NOT NULL,
                response_model_id INTEGER,
                underlying_model_id INTEGER NOT NULL,
                label_id INTEGER NOT NULL,
                effort TEXT NOT NULL,
                account_id INTEGER,
                ended REAL,
                created REAL,
                timestamp REAL NOT NULL,
                day_utc INTEGER NOT NULL,
                output INTEGER NOT NULL,
                reasoning INTEGER NOT NULL,
                visible INTEGER NOT NULL,
                input INTEGER NOT NULL,
                cache_read INTEGER NOT NULL,
                ttft REAL,
                stream REAL,
                request_seconds REAL,
                is_mismatch INTEGER NOT NULL DEFAULT 0,
                status_text TEXT NOT NULL,
                step_indices TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_agy_req_file ON agy_requests(file_id);
            CREATE INDEX IF NOT EXISTS idx_agy_req_ts ON agy_requests(timestamp DESC, id ASC);
            CREATE INDEX IF NOT EXISTS idx_agy_req_um_ts ON agy_requests(underlying_model_id, timestamp DESC);

            CREATE TABLE IF NOT EXISTS agy_turns (
                id TEXT PRIMARY KEY,
                file_id INTEGER NOT NULL,
                thread_id TEXT NOT NULL,
                store TEXT NOT NULL,
                model_id INTEGER NOT NULL,
                response_model_id INTEGER,
                underlying_model_id INTEGER NOT NULL,
                mismatch_count INTEGER NOT NULL DEFAULT 0,
                label_id INTEGER NOT NULL,
                effort TEXT NOT NULL,
                account_id INTEGER,
                started REAL NOT NULL,
                ended REAL,
                last_activity REAL NOT NULL,
                sort_time REAL NOT NULL,
                output INTEGER NOT NULL,
                reasoning INTEGER NOT NULL,
                visible INTEGER NOT NULL,
                input INTEGER NOT NULL,
                cache_read INTEGER NOT NULL,
                requests INTEGER NOT NULL,
                tool_steps INTEGER NOT NULL,
                model_seconds REAL NOT NULL,
                duration REAL,
                ttft REAL,
                status TEXT NOT NULL,
                active_state TEXT,
                streaming_bytes INTEGER NOT NULL DEFAULT 0,
                is_mismatch INTEGER NOT NULL DEFAULT 0,
                status_text TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_agy_turn_file ON agy_turns(file_id);
            CREATE INDEX IF NOT EXISTS idx_agy_turn_sort ON agy_turns(sort_time DESC, id ASC);
            CREATE INDEX IF NOT EXISTS idx_agy_turn_thread ON agy_turns(thread_id);

            CREATE TABLE IF NOT EXISTS agy_daily_model_stats (
                day_utc INTEGER NOT NULL,
                underlying_model_id INTEGER NOT NULL,
                req_count INTEGER NOT NULL DEFAULT 0,
                valid_req_count INTEGER NOT NULL DEFAULT 0,
                valid_output INTEGER NOT NULL DEFAULT 0,
                valid_seconds REAL NOT NULL DEFAULT 0,
                total_input INTEGER NOT NULL DEFAULT 0,
                total_cache INTEGER NOT NULL DEFAULT 0,
                total_output INTEGER NOT NULL DEFAULT 0,
                missing_upstream INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (day_utc, underlying_model_id)
            ) WITHOUT ROWID;

            CREATE TABLE IF NOT EXISTS agy_titles (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS agy_subagents (
                conversation_id TEXT PRIMARY KEY,
                agent_name TEXT NOT NULL,
                parent_id TEXT NOT NULL,
                depth INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS codex_files (
                file_id INTEGER PRIMARY KEY,
                offset INTEGER NOT NULL,
                size INTEGER NOT NULL,
                inode INTEGER NOT NULL,
                modified REAL NOT NULL,
                cursor_data BLOB NOT NULL,
                updated_at REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS codex_requests (
                id TEXT PRIMARY KEY,
                file_id INTEGER NOT NULL,
                thread_id TEXT NOT NULL,
                turn_id TEXT NOT NULL,
                model_id INTEGER NOT NULL,
                effort TEXT NOT NULL,
                ended REAL NOT NULL,
                day_utc INTEGER NOT NULL,
                output INTEGER NOT NULL,
                reasoning INTEGER NOT NULL,
                input INTEGER NOT NULL,
                generation_start REAL,
                generation_end REAL,
                request_start REAL,
                request_seconds REAL,
                source TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_cdx_req_file ON codex_requests(file_id);
            CREATE INDEX IF NOT EXISTS idx_cdx_req_ended ON codex_requests(ended DESC, id ASC);
            CREATE INDEX IF NOT EXISTS idx_cdx_req_model_ended ON codex_requests(model_id, ended DESC);

            CREATE TABLE IF NOT EXISTS codex_turns (
                id TEXT PRIMARY KEY,
                file_id INTEGER NOT NULL,
                thread_id TEXT NOT NULL,
                model_id INTEGER NOT NULL,
                effort TEXT NOT NULL,
                started REAL NOT NULL,
                ended REAL,
                duration REAL,
                ttft REAL,
                output INTEGER NOT NULL,
                reasoning INTEGER NOT NULL,
                requests INTEGER NOT NULL,
                last_activity REAL NOT NULL,
                status TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_cdx_turn_file ON codex_turns(file_id);
            CREATE INDEX IF NOT EXISTS idx_cdx_turn_ended ON codex_turns(ended DESC, id ASC);
            CREATE INDEX IF NOT EXISTS idx_cdx_turn_active ON codex_turns(ended, last_activity DESC);

            CREATE TABLE IF NOT EXISTS codex_usage (
                id TEXT PRIMARY KEY,
                file_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                day_utc INTEGER NOT NULL,
                model_id INTEGER NOT NULL,
                thread_id TEXT NOT NULL,
                input INTEGER NOT NULL,
                cached INTEGER NOT NULL,
                output INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_cdx_usage_file ON codex_usage(file_id);
            CREATE INDEX IF NOT EXISTS idx_cdx_usage_ts ON codex_usage(timestamp DESC);
            CREATE INDEX IF NOT EXISTS idx_cdx_usage_model_ts ON codex_usage(model_id, timestamp DESC);

            CREATE TABLE IF NOT EXISTS codex_daily_model_stats (
                day_utc INTEGER NOT NULL,
                model_id INTEGER NOT NULL,
                req_count INTEGER NOT NULL DEFAULT 0,
                valid_req_count INTEGER NOT NULL DEFAULT 0,
                valid_output INTEGER NOT NULL DEFAULT 0,
                valid_seconds REAL NOT NULL DEFAULT 0,
                PRIMARY KEY (day_utc, model_id)
            ) WITHOUT ROWID;

            CREATE TABLE IF NOT EXISTS codex_daily_usage_stats (
                day_utc INTEGER NOT NULL,
                model_id INTEGER NOT NULL,
                usage_count INTEGER NOT NULL DEFAULT 0,
                total_tokens INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (day_utc, model_id)
            ) WITHOUT ROWID;

            CREATE TABLE IF NOT EXISTS codex_titles (
                thread_id TEXT PRIMARY KEY,
                title TEXT NOT NULL
            );
            """)

        var rdb: OpaquePointer?
        guard sqlite3_open_v2(url.path, &rdb, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let rdb else {
            let msg = rdb.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开只读索引连接"
            if let rdb { sqlite3_close(rdb) }
            throw MonitorError.database(msg)
        }
        sqlite3_busy_timeout(rdb, 1000)
        _ = sqlite3_exec(rdb, """
            PRAGMA query_only=1;
            PRAGMA temp_store=MEMORY;
            PRAGMA mmap_size=134217728;
            PRAGMA cache_size=-16384;
            """, nil, nil, nil)
        readDB = rdb
    }

    private func loadDictionaries() {
        readLock.lock()
        defer { readLock.unlock() }
        guard let db = readDB else { return }
        dictLock.lock()
        defer { dictLock.unlock() }
        if let stmt = try? prepare(db, "SELECT id, path FROM dict_files") {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                fileIDByPath[colText(stmt, 1)] = sqlite3_column_int64(stmt, 0)
            }
        }
        if let stmt = try? prepare(db, "SELECT id, name FROM dict_models") {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let name = colText(stmt, 1)
                modelIDByName[name] = id
                modelNameByID[id] = name
            }
        }
        if let stmt = try? prepare(db, "SELECT id, email FROM dict_accounts") {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let email = colText(stmt, 1)
                accountIDByEmail[email] = id
                accountEmailByID[id] = email
            }
        }
    }

    // Must be called while holding writeLock inside a transaction
    private func internFileID(_ db: OpaquePointer, _ path: String) throws -> Int64 {
        dictLock.lock()
        if let id = fileIDByPath[path] { dictLock.unlock(); return id }
        dictLock.unlock()

        let ins = try prepare(db, "INSERT OR IGNORE INTO dict_files (path) VALUES (?)")
        defer { sqlite3_finalize(ins) }
        sqlite3_bind_text(ins, 1, path, -1, idxTransient)
        guard sqlite3_step(ins) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }

        let sel = try prepare(db, "SELECT id FROM dict_files WHERE path = ?")
        defer { sqlite3_finalize(sel) }
        sqlite3_bind_text(sel, 1, path, -1, idxTransient)
        guard sqlite3_step(sel) == SQLITE_ROW else { throw MonitorError.database("字典表查询失败") }
        let id = sqlite3_column_int64(sel, 0)
        dictLock.lock(); fileIDByPath[path] = id; dictLock.unlock()
        return id
    }

    private func internModelID(_ db: OpaquePointer, _ name: String) throws -> Int64 {
        dictLock.lock()
        if let id = modelIDByName[name] { dictLock.unlock(); return id }
        dictLock.unlock()

        let ins = try prepare(db, "INSERT OR IGNORE INTO dict_models (name) VALUES (?)")
        defer { sqlite3_finalize(ins) }
        sqlite3_bind_text(ins, 1, name, -1, idxTransient)
        guard sqlite3_step(ins) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }

        let sel = try prepare(db, "SELECT id FROM dict_models WHERE name = ?")
        defer { sqlite3_finalize(sel) }
        sqlite3_bind_text(sel, 1, name, -1, idxTransient)
        guard sqlite3_step(sel) == SQLITE_ROW else { throw MonitorError.database("模型字典查询失败") }
        let id = sqlite3_column_int64(sel, 0)
        dictLock.lock(); modelIDByName[name] = id; modelNameByID[id] = name; dictLock.unlock()
        return id
    }

    private func internAccountID(_ db: OpaquePointer, _ email: String?) throws -> Int64? {
        guard let email, !email.isEmpty else { return nil }
        dictLock.lock()
        if let id = accountIDByEmail[email] { dictLock.unlock(); return id }
        dictLock.unlock()

        let ins = try prepare(db, "INSERT OR IGNORE INTO dict_accounts (email) VALUES (?)")
        defer { sqlite3_finalize(ins) }
        sqlite3_bind_text(ins, 1, email, -1, idxTransient)
        guard sqlite3_step(ins) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }

        let sel = try prepare(db, "SELECT id FROM dict_accounts WHERE email = ?")
        defer { sqlite3_finalize(sel) }
        sqlite3_bind_text(sel, 1, email, -1, idxTransient)
        guard sqlite3_step(sel) == SQLITE_ROW else { return nil }
        let id = sqlite3_column_int64(sel, 0)
        dictLock.lock(); accountIDByEmail[email] = id; accountEmailByID[id] = email; dictLock.unlock()
        return id
    }

    private func lookupModelID(_ name: String) -> Int64? {
        dictLock.lock(); defer { dictLock.unlock() }
        return modelIDByName[name]
    }

    private func lookupModelName(_ id: Int64) -> String {
        dictLock.lock(); defer { dictLock.unlock() }
        return modelNameByID[id] ?? "unknown"
    }

    private func lookupAccountEmail(_ id: Int64?) -> String? {
        guard let id else { return nil }
        dictLock.lock(); defer { dictLock.unlock() }
        return accountEmailByID[id]
    }

    @inline(__always)
    private static func utcDayBucket(_ stamp: Double) -> Int64 {
        Int64(stamp.rounded(.towardZero)) / 86_400
    }

    // MARK: - Low-level helpers

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func readMeta(_ db: OpaquePointer, _ key: String) -> String? {
        guard let stmt = try? prepare(db, "SELECT value FROM meta WHERE key = ?") else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, idxTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: ptr)
    }

    private func writeMeta(_ db: OpaquePointer, _ key: String, _ value: String) throws {
        let stmt = try prepare(db, "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, idxTransient)
        sqlite3_bind_text(stmt, 2, value, -1, idxTransient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
    }

    public func readMetaValue(_ key: String) -> String? {
        readLock.lock(); defer { readLock.unlock() }
        guard let readDB else { return nil }
        return readMeta(readDB, key)
    }

    public func writeMetaValue(_ key: String, _ value: String) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        guard let writeDB else { throw MonitorError.database("索引数据库未打开") }
        try writeMeta(writeDB, key, value)
    }

    private func bindOptText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value { sqlite3_bind_text(stmt, idx, value, -1, idxTransient) } else { sqlite3_bind_null(stmt, idx) }
    }
    private func bindOptInt64(_ stmt: OpaquePointer, _ idx: Int32, _ value: Int64?) {
        if let value { sqlite3_bind_int64(stmt, idx, value) } else { sqlite3_bind_null(stmt, idx) }
    }
    private func bindOptDouble(_ stmt: OpaquePointer, _ idx: Int32, _ value: Double?) {
        if let value { sqlite3_bind_double(stmt, idx, value) } else { sqlite3_bind_null(stmt, idx) }
    }
    private func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: ptr)
    }
    private func colOptInt64(_ stmt: OpaquePointer, _ idx: Int32) -> Int64? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, idx)
    }
    private func colOptDouble(_ stmt: OpaquePointer, _ idx: Int32) -> Double? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, idx)
    }

    // MARK: - Model Catalog & Enum History Audit

    public func loadModelCatalogDynamic() -> [Int: ModelCatalogStore.DynamicEntry] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, "SELECT enum_code, label, endpoint FROM model_catalog_dynamic") else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var result: [Int: ModelCatalogStore.DynamicEntry] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let code = Int(sqlite3_column_int(stmt, 0))
            let ep: String? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : colText(stmt, 2)
            result[code] = ModelCatalogStore.DynamicEntry(label: colText(stmt, 1), endpoint: ep)
        }
        return result
    }

    public func saveModelCatalogDynamic(_ entries: [Int: ModelCatalogStore.DynamicEntry]) {
        guard !entries.isEmpty else { return }
        writeLock.lock(); defer { writeLock.unlock() }
        guard let db = writeDB, sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return }
        defer { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
        let now = Date().timeIntervalSince1970
        guard let stmt = try? prepare(db, "INSERT OR REPLACE INTO model_catalog_dynamic (enum_code, label, endpoint) VALUES (?, ?, ?)"),
              let hist = try? prepare(db, """
                  INSERT INTO model_enum_history (enum_code, endpoint, label, first_seen, last_seen, hit_count)
                  VALUES (?, ?, ?, ?, ?, 1)
                  ON CONFLICT(enum_code, endpoint) DO UPDATE SET
                      label = excluded.label,
                      last_seen = excluded.last_seen,
                      hit_count = hit_count + 1
                  """) else { return }
        defer { sqlite3_finalize(stmt); sqlite3_finalize(hist) }
        for (code, entry) in entries {
            sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
            sqlite3_bind_int(stmt, 1, Int32(code))
            sqlite3_bind_text(stmt, 2, entry.label, -1, idxTransient)
            bindOptText(stmt, 3, entry.endpoint)
            _ = sqlite3_step(stmt)

            if let ep = entry.endpoint, !ep.isEmpty {
                sqlite3_reset(hist); sqlite3_clear_bindings(hist)
                sqlite3_bind_int(hist, 1, Int32(code))
                sqlite3_bind_text(hist, 2, ep, -1, idxTransient)
                sqlite3_bind_text(hist, 3, entry.label, -1, idxTransient)
                sqlite3_bind_double(hist, 4, now)
                sqlite3_bind_double(hist, 5, now)
                _ = sqlite3_step(hist)
            }
        }
        _ = sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    public func fetchModelEnumHistory() -> [ModelEnumHistoryEntry] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, "SELECT enum_code, endpoint, label, first_seen, last_seen, hit_count FROM model_enum_history ORDER BY last_seen DESC") else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [ModelEnumHistoryEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(ModelEnumHistoryEntry(
                enumCode: Int(sqlite3_column_int(stmt, 0)),
                endpoint: colText(stmt, 1),
                label: colText(stmt, 2),
                firstSeen: sqlite3_column_double(stmt, 3),
                lastSeen: sqlite3_column_double(stmt, 4),
                hitCount: Int(sqlite3_column_int(stmt, 5))
            ))
        }
        return out
    }

    public func agyHealthReport() -> ProtocolHealthReport {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return ProtocolHealthReport(engineID: "antigravity") }
        var invalid = 0
        var total = 0
        var missing = 0
        var conflicts = 0
        if let stmt = try? prepare(db, "SELECT COALESCE(SUM(invalid), 0) FROM agy_files") {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW { invalid = Int(sqlite3_column_int64(stmt, 0)) }
        }
        if let stmt = try? prepare(db, "SELECT COALESCE(SUM(req_count), 0), COALESCE(SUM(missing_upstream), 0) FROM agy_daily_model_stats") {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                total = Int(sqlite3_column_int64(stmt, 0))
                missing = Int(sqlite3_column_int64(stmt, 1))
            }
        }
        if let stmt = try? prepare(db, "SELECT COUNT(*) FROM (SELECT enum_code FROM model_enum_history GROUP BY enum_code HAVING COUNT(*) > 1)") {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW { conflicts = Int(sqlite3_column_int64(stmt, 0)) }
        }
        return ProtocolHealthReport(engineID: "antigravity", invalidBlobCount: invalid, missingUpstreamCount: missing, totalRequestCount: total, enumConflictCount: conflicts)
    }

    public func codexHealthReport(skipped: Int = 0) -> ProtocolHealthReport {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return ProtocolHealthReport(engineID: "codex", skippedLineCount: skipped) }
        var total = 0
        if let stmt = try? prepare(db, "SELECT COALESCE(SUM(req_count), 0) FROM codex_daily_model_stats") {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW { total = Int(sqlite3_column_int64(stmt, 0)) }
        }
        return ProtocolHealthReport(engineID: "codex", skippedLineCount: skipped, totalRequestCount: total)
    }

    // MARK: - Summary Delta Helpers (writeLock held)

    private func subtractAGYSummary(_ db: OpaquePointer, fileID: Int64) throws {
        let sel = try prepare(db, """
            SELECT day_utc, underlying_model_id, COUNT(*),
                   SUM(CASE WHEN request_seconds > 0 THEN 1 ELSE 0 END),
                   SUM(CASE WHEN request_seconds > 0 THEN output ELSE 0 END),
                   COALESCE(SUM(CASE WHEN request_seconds > 0 THEN request_seconds ELSE 0 END), 0),
                   SUM(input), SUM(cache_read), SUM(output),
                   SUM(CASE WHEN response_model_id IS NULL THEN 1 ELSE 0 END)
            FROM agy_requests WHERE file_id = ?
            GROUP BY day_utc, underlying_model_id
            """)
        let upd = try prepare(db, """
            UPDATE agy_daily_model_stats SET
                req_count = req_count - ?,
                valid_req_count = valid_req_count - ?,
                valid_output = valid_output - ?,
                valid_seconds = MAX(0, valid_seconds - ?),
                total_input = total_input - ?,
                total_cache = total_cache - ?,
                total_output = total_output - ?,
                missing_upstream = missing_upstream - ?
            WHERE day_utc = ? AND underlying_model_id = ?
            """)
        defer { sqlite3_finalize(sel); sqlite3_finalize(upd) }
        sqlite3_bind_int64(sel, 1, fileID)
        while sqlite3_step(sel) == SQLITE_ROW {
            sqlite3_reset(upd); sqlite3_clear_bindings(upd)
            sqlite3_bind_int64(upd, 1, sqlite3_column_int64(sel, 2))
            sqlite3_bind_int64(upd, 2, sqlite3_column_int64(sel, 3))
            sqlite3_bind_int64(upd, 3, sqlite3_column_int64(sel, 4))
            sqlite3_bind_double(upd, 4, sqlite3_column_double(sel, 5))
            sqlite3_bind_int64(upd, 5, sqlite3_column_int64(sel, 6))
            sqlite3_bind_int64(upd, 6, sqlite3_column_int64(sel, 7))
            sqlite3_bind_int64(upd, 7, sqlite3_column_int64(sel, 8))
            sqlite3_bind_int64(upd, 8, sqlite3_column_int64(sel, 9))
            sqlite3_bind_int64(upd, 9, sqlite3_column_int64(sel, 0))
            sqlite3_bind_int64(upd, 10, sqlite3_column_int64(sel, 1))
            guard sqlite3_step(upd) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
        }
        try exec(db, "DELETE FROM agy_daily_model_stats WHERE req_count <= 0;")
    }

    private func addAGYSummary(_ db: OpaquePointer, fileID: Int64) throws {
        let ins = try prepare(db, """
            INSERT INTO agy_daily_model_stats (
                day_utc, underlying_model_id, req_count, valid_req_count, valid_output,
                valid_seconds, total_input, total_cache, total_output, missing_upstream
            )
            SELECT day_utc, underlying_model_id, COUNT(*),
                   SUM(CASE WHEN request_seconds > 0 THEN 1 ELSE 0 END),
                   SUM(CASE WHEN request_seconds > 0 THEN output ELSE 0 END),
                   COALESCE(SUM(CASE WHEN request_seconds > 0 THEN request_seconds ELSE 0 END), 0),
                   SUM(input), SUM(cache_read), SUM(output),
                   SUM(CASE WHEN response_model_id IS NULL THEN 1 ELSE 0 END)
            FROM agy_requests WHERE file_id = ?
            GROUP BY day_utc, underlying_model_id
            ON CONFLICT(day_utc, underlying_model_id) DO UPDATE SET
                req_count = req_count + excluded.req_count,
                valid_req_count = valid_req_count + excluded.valid_req_count,
                valid_output = valid_output + excluded.valid_output,
                valid_seconds = valid_seconds + excluded.valid_seconds,
                total_input = total_input + excluded.total_input,
                total_cache = total_cache + excluded.total_cache,
                total_output = total_output + excluded.total_output,
                missing_upstream = missing_upstream + excluded.missing_upstream
            """)
        defer { sqlite3_finalize(ins) }
        sqlite3_bind_int64(ins, 1, fileID)
        guard sqlite3_step(ins) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
    }

    private func subtractCodexSummary(_ db: OpaquePointer, fileID: Int64) throws {
        let selR = try prepare(db, """
            SELECT day_utc, model_id, COUNT(*),
                   SUM(CASE WHEN request_seconds > 0 THEN 1 ELSE 0 END),
                   SUM(CASE WHEN request_seconds > 0 THEN output ELSE 0 END),
                   COALESCE(SUM(CASE WHEN request_seconds > 0 THEN request_seconds ELSE 0 END), 0)
            FROM codex_requests WHERE file_id = ?
            GROUP BY day_utc, model_id
            """)
        let updR = try prepare(db, """
            UPDATE codex_daily_model_stats SET
                req_count = req_count - ?, valid_req_count = valid_req_count - ?,
                valid_output = valid_output - ?, valid_seconds = MAX(0, valid_seconds - ?)
            WHERE day_utc = ? AND model_id = ?
            """)
        defer { sqlite3_finalize(selR); sqlite3_finalize(updR) }
        sqlite3_bind_int64(selR, 1, fileID)
        while sqlite3_step(selR) == SQLITE_ROW {
            sqlite3_reset(updR); sqlite3_clear_bindings(updR)
            sqlite3_bind_int64(updR, 1, sqlite3_column_int64(selR, 2))
            sqlite3_bind_int64(updR, 2, sqlite3_column_int64(selR, 3))
            sqlite3_bind_int64(updR, 3, sqlite3_column_int64(selR, 4))
            sqlite3_bind_double(updR, 4, sqlite3_column_double(selR, 5))
            sqlite3_bind_int64(updR, 5, sqlite3_column_int64(selR, 0))
            sqlite3_bind_int64(updR, 6, sqlite3_column_int64(selR, 1))
            guard sqlite3_step(updR) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
        }
        try exec(db, "DELETE FROM codex_daily_model_stats WHERE req_count <= 0;")

        let selU = try prepare(db, "SELECT day_utc, model_id, COUNT(*), SUM(input + output) FROM codex_usage WHERE file_id = ? GROUP BY day_utc, model_id")
        let updU = try prepare(db, "UPDATE codex_daily_usage_stats SET usage_count = usage_count - ?, total_tokens = total_tokens - ? WHERE day_utc = ? AND model_id = ?")
        defer { sqlite3_finalize(selU); sqlite3_finalize(updU) }
        sqlite3_bind_int64(selU, 1, fileID)
        while sqlite3_step(selU) == SQLITE_ROW {
            sqlite3_reset(updU); sqlite3_clear_bindings(updU)
            sqlite3_bind_int64(updU, 1, sqlite3_column_int64(selU, 2))
            sqlite3_bind_int64(updU, 2, sqlite3_column_int64(selU, 3))
            sqlite3_bind_int64(updU, 3, sqlite3_column_int64(selU, 0))
            sqlite3_bind_int64(updU, 4, sqlite3_column_int64(selU, 1))
            guard sqlite3_step(updU) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
        }
        try exec(db, "DELETE FROM codex_daily_usage_stats WHERE usage_count <= 0;")
    }

    private func addCodexSummary(_ db: OpaquePointer, fileID: Int64) throws {
        let insR = try prepare(db, """
            INSERT INTO codex_daily_model_stats (day_utc, model_id, req_count, valid_req_count, valid_output, valid_seconds)
            SELECT day_utc, model_id, COUNT(*),
                   SUM(CASE WHEN request_seconds > 0 THEN 1 ELSE 0 END),
                   SUM(CASE WHEN request_seconds > 0 THEN output ELSE 0 END),
                   COALESCE(SUM(CASE WHEN request_seconds > 0 THEN request_seconds ELSE 0 END), 0)
            FROM codex_requests WHERE file_id = ?
            GROUP BY day_utc, model_id
            ON CONFLICT(day_utc, model_id) DO UPDATE SET
                req_count = req_count + excluded.req_count,
                valid_req_count = valid_req_count + excluded.valid_req_count,
                valid_output = valid_output + excluded.valid_output,
                valid_seconds = valid_seconds + excluded.valid_seconds
            """)
        let insU = try prepare(db, """
            INSERT INTO codex_daily_usage_stats (day_utc, model_id, usage_count, total_tokens)
            SELECT day_utc, model_id, COUNT(*), SUM(input + output)
            FROM codex_usage WHERE file_id = ?
            GROUP BY day_utc, model_id
            ON CONFLICT(day_utc, model_id) DO UPDATE SET
                usage_count = usage_count + excluded.usage_count,
                total_tokens = total_tokens + excluded.total_tokens
            """)
        defer { sqlite3_finalize(insR); sqlite3_finalize(insU) }
        sqlite3_bind_int64(insR, 1, fileID)
        guard sqlite3_step(insR) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
        sqlite3_bind_int64(insU, 1, fileID)
        guard sqlite3_step(insU) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
    }

    // MARK: - AGY Writes & Metadata

    public func loadAGYFileMetas() -> [String: AGYFileMeta] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, "SELECT f.path, a.signature, a.invalid FROM agy_files a JOIN dict_files f ON a.file_id = f.id") else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var map: [String: AGYFileMeta] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let path = colText(stmt, 0)
            map[path] = AGYFileMeta(path: path, signature: colText(stmt, 1), invalid: Int(sqlite3_column_int(stmt, 2)))
        }
        return map
    }

    public func applyAGYBatch(upserts: [AGYFileBatch], deletions: Set<String>, catalog: ModelCatalogStore) throws {
        guard !upserts.isEmpty || !deletions.isEmpty else { return }
        writeLock.lock(); defer { writeLock.unlock() }
        guard let db = writeDB else { throw MonitorError.database("索引数据库未打开") }

        try exec(db, "BEGIN IMMEDIATE;")
        do {
            let delFile = try prepare(db, "DELETE FROM agy_files WHERE file_id = ?")
            let delReq = try prepare(db, "DELETE FROM agy_requests WHERE file_id = ?")
            let delTurn = try prepare(db, "DELETE FROM agy_turns WHERE file_id = ?")
            let putFile = try prepare(db, "INSERT OR REPLACE INTO agy_files (file_id, signature, invalid, updated_at) VALUES (?, ?, ?, ?)")
            let putReq = try prepare(db, """
                INSERT OR REPLACE INTO agy_requests (
                    id, file_id, thread_id, store, model_id, response_model_id, underlying_model_id,
                    label_id, effort, account_id, ended, created, timestamp, day_utc,
                    output, reasoning, visible, input, cache_read, ttft, stream,
                    request_seconds, is_mismatch, status_text, step_indices
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let putTurn = try prepare(db, """
                INSERT OR REPLACE INTO agy_turns (
                    id, file_id, thread_id, store, model_id, response_model_id, underlying_model_id,
                    mismatch_count, label_id, effort, account_id, started, ended, last_activity,
                    sort_time, output, reasoning, visible, input, cache_read, requests,
                    tool_steps, model_seconds, duration, ttft, status, active_state,
                    streaming_bytes, is_mismatch, status_text
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            defer {
                sqlite3_finalize(delFile); sqlite3_finalize(delReq); sqlite3_finalize(delTurn)
                sqlite3_finalize(putFile); sqlite3_finalize(putReq); sqlite3_finalize(putTurn)
            }

            let now = Date().timeIntervalSince1970
            for path in deletions {
                dictLock.lock(); let fid = fileIDByPath[path]; dictLock.unlock()
                guard let fid else { continue }
                try subtractAGYSummary(db, fileID: fid)
                for stmt in [delFile, delReq, delTurn] {
                    sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                    sqlite3_bind_int64(stmt, 1, fid)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
                }
            }

            for batch in upserts {
                let fid = try internFileID(db, batch.meta.path)
                try subtractAGYSummary(db, fileID: fid)
                for stmt in [delReq, delTurn] {
                    sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                    sqlite3_bind_int64(stmt, 1, fid)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
                }

                sqlite3_reset(putFile); sqlite3_clear_bindings(putFile)
                sqlite3_bind_int64(putFile, 1, fid)
                sqlite3_bind_text(putFile, 2, batch.meta.signature, -1, idxTransient)
                sqlite3_bind_int(putFile, 3, Int32(batch.meta.invalid))
                sqlite3_bind_double(putFile, 4, now)
                guard sqlite3_step(putFile) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }

                for r in batch.requests {
                    let underlying = catalog.underlyingModel(requested: r.model, response: r.responseModel)
                    let mID = try internModelID(db, r.model)
                    let rmID = try r.responseModel.map { try internModelID(db, $0) }
                    let umID = try internModelID(db, underlying)
                    let lblID = try internModelID(db, r.label)
                    let accID = try internAccountID(db, r.accountEmail)
                    let isMismatch: Int32 = catalog.isConsistent(requested: r.model, response: r.responseModel) == false ? 1 : 0
                    let statusText = catalog.mismatchStatusText(requested: r.model, response: r.responseModel)
                    let stepsStr = r.stepIndices.map(String.init).joined(separator: ",")

                    sqlite3_reset(putReq); sqlite3_clear_bindings(putReq)
                    sqlite3_bind_text(putReq, 1, r.id, -1, idxTransient)
                    sqlite3_bind_int64(putReq, 2, fid)
                    sqlite3_bind_text(putReq, 3, r.threadID, -1, idxTransient)
                    sqlite3_bind_text(putReq, 4, r.store, -1, idxTransient)
                    sqlite3_bind_int64(putReq, 5, mID)
                    bindOptInt64(putReq, 6, rmID)
                    sqlite3_bind_int64(putReq, 7, umID)
                    sqlite3_bind_int64(putReq, 8, lblID)
                    sqlite3_bind_text(putReq, 9, r.effort, -1, idxTransient)
                    bindOptInt64(putReq, 10, accID)
                    bindOptDouble(putReq, 11, r.ended)
                    bindOptDouble(putReq, 12, r.created)
                    sqlite3_bind_double(putReq, 13, r.timestamp)
                    sqlite3_bind_int64(putReq, 14, Self.utcDayBucket(r.timestamp))
                    sqlite3_bind_int64(putReq, 15, Int64(r.output))
                    sqlite3_bind_int64(putReq, 16, Int64(r.reasoning))
                    sqlite3_bind_int64(putReq, 17, Int64(r.visible))
                    sqlite3_bind_int64(putReq, 18, Int64(r.input))
                    sqlite3_bind_int64(putReq, 19, Int64(r.cacheRead))
                    bindOptDouble(putReq, 20, r.ttft)
                    bindOptDouble(putReq, 21, r.stream)
                    bindOptDouble(putReq, 22, r.requestSeconds)
                    sqlite3_bind_int(putReq, 23, isMismatch)
                    sqlite3_bind_text(putReq, 24, statusText, -1, idxTransient)
                    sqlite3_bind_text(putReq, 25, stepsStr, -1, idxTransient)
                    guard sqlite3_step(putReq) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
                }

                for t in batch.turns {
                    let underlying = catalog.underlyingModel(requested: t.model, response: t.responseModel)
                    let mID = try internModelID(db, t.model)
                    let rmID = try t.responseModel.map { try internModelID(db, $0) }
                    let umID = try internModelID(db, underlying)
                    let lblID = try internModelID(db, t.label)
                    let accID = try internAccountID(db, t.accountEmail)
                    let isMismatch: Int32 = (t.mismatchCount > 0 || catalog.isConsistent(requested: t.model, response: t.responseModel) == false) ? 1 : 0
                    let statusText = t.mismatchCount > 0 ? "模型不一致" : catalog.mismatchStatusText(requested: t.model, response: t.responseModel)
                    let sortTime = t.ended ?? t.lastActivity

                    sqlite3_reset(putTurn); sqlite3_clear_bindings(putTurn)
                    sqlite3_bind_text(putTurn, 1, t.id, -1, idxTransient)
                    sqlite3_bind_int64(putTurn, 2, fid)
                    sqlite3_bind_text(putTurn, 3, t.threadID, -1, idxTransient)
                    sqlite3_bind_text(putTurn, 4, t.store, -1, idxTransient)
                    sqlite3_bind_int64(putTurn, 5, mID)
                    bindOptInt64(putTurn, 6, rmID)
                    sqlite3_bind_int64(putTurn, 7, umID)
                    sqlite3_bind_int(putTurn, 8, Int32(t.mismatchCount))
                    sqlite3_bind_int64(putTurn, 9, lblID)
                    sqlite3_bind_text(putTurn, 10, t.effort, -1, idxTransient)
                    bindOptInt64(putTurn, 11, accID)
                    sqlite3_bind_double(putTurn, 12, t.started)
                    bindOptDouble(putTurn, 13, t.ended)
                    sqlite3_bind_double(putTurn, 14, t.lastActivity)
                    sqlite3_bind_double(putTurn, 15, sortTime)
                    sqlite3_bind_int64(putTurn, 16, Int64(t.output))
                    sqlite3_bind_int64(putTurn, 17, Int64(t.reasoning))
                    sqlite3_bind_int64(putTurn, 18, Int64(t.visible))
                    sqlite3_bind_int64(putTurn, 19, Int64(t.input))
                    sqlite3_bind_int64(putTurn, 20, Int64(t.cacheRead))
                    sqlite3_bind_int(putTurn, 21, Int32(t.requests))
                    sqlite3_bind_int(putTurn, 22, Int32(t.toolSteps))
                    sqlite3_bind_double(putTurn, 23, t.modelSeconds)
                    bindOptDouble(putTurn, 24, t.duration)
                    bindOptDouble(putTurn, 25, t.ttft)
                    sqlite3_bind_text(putTurn, 26, t.status, -1, idxTransient)
                    bindOptText(putTurn, 27, t.activeState)
                    sqlite3_bind_int(putTurn, 28, Int32(t.streamingBytes))
                    sqlite3_bind_int(putTurn, 29, isMismatch)
                    sqlite3_bind_text(putTurn, 30, statusText, -1, idxTransient)
                    guard sqlite3_step(putTurn) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
                }

                try addAGYSummary(db, fileID: fid)
            }
            try exec(db, "COMMIT;")
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    public func saveAGYSummaries(titles: [String: String], subagents: [String: SubagentMeta]) {
        guard !titles.isEmpty || !subagents.isEmpty else { return }
        writeLock.lock(); defer { writeLock.unlock() }
        guard let db = writeDB, sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return }
        defer { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
        if !titles.isEmpty, let stmt = try? prepare(db, "INSERT OR REPLACE INTO agy_titles (conversation_id, title) VALUES (?, ?)") {
            defer { sqlite3_finalize(stmt) }
            for (k, v) in titles {
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, k, -1, idxTransient)
                sqlite3_bind_text(stmt, 2, v, -1, idxTransient)
                _ = sqlite3_step(stmt)
            }
        }
        if !subagents.isEmpty, let stmt = try? prepare(db, "INSERT OR REPLACE INTO agy_subagents (conversation_id, agent_name, parent_id, depth) VALUES (?, ?, ?, ?)") {
            defer { sqlite3_finalize(stmt) }
            for (k, v) in subagents {
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, k, -1, idxTransient)
                sqlite3_bind_text(stmt, 2, v.agentName, -1, idxTransient)
                sqlite3_bind_text(stmt, 3, v.parentID, -1, idxTransient)
                sqlite3_bind_int(stmt, 4, Int32(v.depth))
                _ = sqlite3_step(stmt)
            }
        }
        _ = sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    public func loadAGYSummaries() -> (titles: [String: String], subagents: [String: SubagentMeta]) {
        readLock.lock(); defer { readLock.unlock() }
        var titles: [String: String] = [:]
        var subagents: [String: SubagentMeta] = [:]
        guard let db = readDB else { return (titles, subagents) }
        if let stmt = try? prepare(db, "SELECT conversation_id, title FROM agy_titles") {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW { titles[colText(stmt, 0)] = colText(stmt, 1) }
        }
        if let stmt = try? prepare(db, "SELECT conversation_id, agent_name, parent_id, depth FROM agy_subagents") {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                subagents[colText(stmt, 0)] = SubagentMeta(agentName: colText(stmt, 1), parentID: colText(stmt, 2), depth: Int(sqlite3_column_int(stmt, 3)))
            }
        }
        return (titles, subagents)
    }

    public func tagAGYEmailForRecent(filePaths: [String], email: String, runningIDs: Set<String>, now: Double) {
        guard !email.isEmpty else { return }
        writeLock.lock(); defer { writeLock.unlock() }
        guard let db = writeDB, sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return }
        defer { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
        guard let accID = try? internAccountID(db, email) else { return }
        let minTime = now - 300.0
        if let stmt = try? prepare(db, "UPDATE agy_requests SET account_id = ? WHERE account_id IS NULL AND timestamp >= ?") {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, accID)
            sqlite3_bind_double(stmt, 2, minTime)
            _ = sqlite3_step(stmt)
        }
        if let stmt = try? prepare(db, "UPDATE agy_turns SET account_id = ? WHERE account_id IS NULL AND sort_time >= ?") {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, accID)
            sqlite3_bind_double(stmt, 2, minTime)
            _ = sqlite3_step(stmt)
        }
        if !runningIDs.isEmpty,
           let rStmt = try? prepare(db, "UPDATE agy_requests SET account_id = ? WHERE account_id IS NULL AND thread_id = ?"),
           let tStmt = try? prepare(db, "UPDATE agy_turns SET account_id = ? WHERE account_id IS NULL AND thread_id = ?") {
            defer { sqlite3_finalize(rStmt); sqlite3_finalize(tStmt) }
            for cid in runningIDs {
                sqlite3_reset(rStmt); sqlite3_clear_bindings(rStmt)
                sqlite3_bind_int64(rStmt, 1, accID); sqlite3_bind_text(rStmt, 2, cid, -1, idxTransient)
                _ = sqlite3_step(rStmt)
                sqlite3_reset(tStmt); sqlite3_clear_bindings(tStmt)
                sqlite3_bind_int64(tStmt, 1, accID); sqlite3_bind_text(tStmt, 2, cid, -1, idxTransient)
                _ = sqlite3_step(tStmt)
            }
        }
        _ = sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    public func loadExistingAGYEmails(for filePath: String) -> (requests: [String: String], turns: [String: String]) {
        dictLock.lock(); let fid = fileIDByPath[filePath]; dictLock.unlock()
        guard let fid else { return ([:], [:]) }
        readLock.lock(); defer { readLock.unlock() }
        var reqs: [String: String] = [:]
        var turns: [String: String] = [:]
        guard let db = readDB else { return (reqs, turns) }
        if let stmt = try? prepare(db, "SELECT id, account_id FROM agy_requests WHERE file_id = ? AND account_id IS NOT NULL") {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, fid)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let em = lookupAccountEmail(sqlite3_column_int64(stmt, 1)) { reqs[colText(stmt, 0)] = em }
            }
        }
        if let stmt = try? prepare(db, "SELECT id, account_id FROM agy_turns WHERE file_id = ? AND account_id IS NOT NULL") {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, fid)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let em = lookupAccountEmail(sqlite3_column_int64(stmt, 1)) { turns[colText(stmt, 0)] = em }
            }
        }
        return (reqs, turns)
    }

    // MARK: - Codex Writes & Metadata

    public func loadCodexFileMetas() -> [String: CodexFileMeta] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, "SELECT f.path, c.offset, c.size, c.inode, c.modified, c.cursor_data FROM codex_files c JOIN dict_files f ON c.file_id = f.id") else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var map: [String: CodexFileMeta] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let path = colText(stmt, 0)
            let blobPtr = sqlite3_column_blob(stmt, 5)
            let blobLen = Int(sqlite3_column_bytes(stmt, 5))
            let data = (blobPtr != nil && blobLen > 0) ? Data(bytes: blobPtr!, count: blobLen) : Data()
            map[path] = CodexFileMeta(
                path: path, offset: Int(sqlite3_column_int64(stmt, 1)), size: Int(sqlite3_column_int64(stmt, 2)),
                inode: UInt64(bitPattern: sqlite3_column_int64(stmt, 3)), modified: sqlite3_column_double(stmt, 4),
                cursorData: data
            )
        }
        return map
    }

    public func resetCodexData(newRoot: String) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        guard let db = writeDB else { return }
        try exec(db, "BEGIN IMMEDIATE;")
        do {
            try exec(db, """
                DELETE FROM codex_files; DELETE FROM codex_requests; DELETE FROM codex_turns;
                DELETE FROM codex_usage; DELETE FROM codex_daily_model_stats;
                DELETE FROM codex_daily_usage_stats; DELETE FROM codex_titles;
                """)
            try writeMeta(db, "codex_root_path", newRoot)
            try exec(db, "COMMIT;")
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    public func applyCodexBatch(upserts: [CodexFileBatch], deletions: Set<String>) throws {
        guard !upserts.isEmpty || !deletions.isEmpty else { return }
        writeLock.lock(); defer { writeLock.unlock() }
        guard let db = writeDB else { throw MonitorError.database("索引数据库未打开") }

        try exec(db, "BEGIN IMMEDIATE;")
        do {
            let delFile = try prepare(db, "DELETE FROM codex_files WHERE file_id = ?")
            let delReq = try prepare(db, "DELETE FROM codex_requests WHERE file_id = ?")
            let delTurn = try prepare(db, "DELETE FROM codex_turns WHERE file_id = ?")
            let delUsage = try prepare(db, "DELETE FROM codex_usage WHERE file_id = ?")
            let putFile = try prepare(db, "INSERT OR REPLACE INTO codex_files (file_id, offset, size, inode, modified, cursor_data, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)")
            let putReq = try prepare(db, """
                INSERT OR REPLACE INTO codex_requests (
                    id, file_id, thread_id, turn_id, model_id, effort, ended, day_utc,
                    output, reasoning, input, generation_start, generation_end,
                    request_start, request_seconds, source
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let putTurn = try prepare(db, """
                INSERT OR REPLACE INTO codex_turns (
                    id, file_id, thread_id, model_id, effort, started, ended,
                    duration, ttft, output, reasoning, requests, last_activity, status
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let putUsage = try prepare(db, """
                INSERT OR REPLACE INTO codex_usage (
                    id, file_id, timestamp, day_utc, model_id, thread_id, input, cached, output
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            defer {
                sqlite3_finalize(delFile); sqlite3_finalize(delReq); sqlite3_finalize(delTurn); sqlite3_finalize(delUsage)
                sqlite3_finalize(putFile); sqlite3_finalize(putReq); sqlite3_finalize(putTurn); sqlite3_finalize(putUsage)
            }

            let now = Date().timeIntervalSince1970
            for path in deletions {
                dictLock.lock(); let fid = fileIDByPath[path]; dictLock.unlock()
                guard let fid else { continue }
                try subtractCodexSummary(db, fileID: fid)
                for stmt in [delFile, delReq, delTurn, delUsage] {
                    sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                    sqlite3_bind_int64(stmt, 1, fid)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
                }
            }

            for batch in upserts {
                let m = batch.meta
                let fid = try internFileID(db, m.path)
                try subtractCodexSummary(db, fileID: fid)
                if batch.replaceExistingRows {
                    for stmt in [delReq, delTurn, delUsage] {
                        sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                        sqlite3_bind_int64(stmt, 1, fid)
                        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
                    }
                }

                sqlite3_reset(putFile); sqlite3_clear_bindings(putFile)
                sqlite3_bind_int64(putFile, 1, fid)
                sqlite3_bind_int64(putFile, 2, Int64(m.offset))
                sqlite3_bind_int64(putFile, 3, Int64(m.size))
                sqlite3_bind_int64(putFile, 4, Int64(bitPattern: m.inode))
                sqlite3_bind_double(putFile, 5, m.modified)
                _ = m.cursorData.withUnsafeBytes { raw in
                    sqlite3_bind_blob(putFile, 6, raw.baseAddress, Int32(raw.count), idxTransient)
                }
                sqlite3_bind_double(putFile, 7, now)
                guard sqlite3_step(putFile) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }

                for r in batch.requests {
                    let mID = try internModelID(db, r.model)
                    sqlite3_reset(putReq); sqlite3_clear_bindings(putReq)
                    sqlite3_bind_text(putReq, 1, r.id, -1, idxTransient)
                    sqlite3_bind_int64(putReq, 2, fid)
                    sqlite3_bind_text(putReq, 3, r.threadID, -1, idxTransient)
                    sqlite3_bind_text(putReq, 4, r.turnID, -1, idxTransient)
                    sqlite3_bind_int64(putReq, 5, mID)
                    sqlite3_bind_text(putReq, 6, r.effort, -1, idxTransient)
                    sqlite3_bind_double(putReq, 7, r.ended)
                    sqlite3_bind_int64(putReq, 8, Self.utcDayBucket(r.ended))
                    sqlite3_bind_int64(putReq, 9, Int64(r.output))
                    sqlite3_bind_int64(putReq, 10, Int64(r.reasoning))
                    sqlite3_bind_int64(putReq, 11, Int64(r.input))
                    bindOptDouble(putReq, 12, r.generationStart)
                    bindOptDouble(putReq, 13, r.generationEnd)
                    bindOptDouble(putReq, 14, r.requestStart)
                    bindOptDouble(putReq, 15, r.requestSeconds)
                    sqlite3_bind_text(putReq, 16, r.source, -1, idxTransient)
                    guard sqlite3_step(putReq) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
                }

                for t in batch.turns {
                    let mID = try internModelID(db, t.model)
                    sqlite3_reset(putTurn); sqlite3_clear_bindings(putTurn)
                    sqlite3_bind_text(putTurn, 1, t.id, -1, idxTransient)
                    sqlite3_bind_int64(putTurn, 2, fid)
                    sqlite3_bind_text(putTurn, 3, t.threadID, -1, idxTransient)
                    sqlite3_bind_int64(putTurn, 4, mID)
                    sqlite3_bind_text(putTurn, 5, t.effort, -1, idxTransient)
                    sqlite3_bind_double(putTurn, 6, t.started)
                    bindOptDouble(putTurn, 7, t.ended)
                    bindOptDouble(putTurn, 8, t.duration)
                    bindOptDouble(putTurn, 9, t.ttft)
                    sqlite3_bind_int64(putTurn, 10, Int64(t.output))
                    sqlite3_bind_int64(putTurn, 11, Int64(t.reasoning))
                    sqlite3_bind_int(putTurn, 12, Int32(t.requests))
                    sqlite3_bind_double(putTurn, 13, t.lastActivity)
                    sqlite3_bind_text(putTurn, 14, t.status, -1, idxTransient)
                    guard sqlite3_step(putTurn) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
                }

                for u in batch.usageRecords {
                    let mID = try internModelID(db, u.model)
                    sqlite3_reset(putUsage); sqlite3_clear_bindings(putUsage)
                    sqlite3_bind_text(putUsage, 1, u.id, -1, idxTransient)
                    sqlite3_bind_int64(putUsage, 2, fid)
                    sqlite3_bind_double(putUsage, 3, u.timestamp)
                    sqlite3_bind_int64(putUsage, 4, Self.utcDayBucket(u.timestamp))
                    sqlite3_bind_int64(putUsage, 5, mID)
                    sqlite3_bind_text(putUsage, 6, u.thread, -1, idxTransient)
                    sqlite3_bind_int64(putUsage, 7, Int64(u.input))
                    sqlite3_bind_int64(putUsage, 8, Int64(u.cached))
                    sqlite3_bind_int64(putUsage, 9, Int64(u.output))
                    guard sqlite3_step(putUsage) == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
                }

                try addCodexSummary(db, fileID: fid)
            }
            try exec(db, "COMMIT;")
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    public func saveCodexTitles(_ titles: [String: String]) {
        guard !titles.isEmpty else { return }
        writeLock.lock(); defer { writeLock.unlock() }
        guard let db = writeDB, sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return }
        defer { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
        if let stmt = try? prepare(db, "INSERT OR REPLACE INTO codex_titles (thread_id, title) VALUES (?, ?)") {
            defer { sqlite3_finalize(stmt) }
            for (k, v) in titles {
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, k, -1, idxTransient)
                sqlite3_bind_text(stmt, 2, v, -1, idxTransient)
                _ = sqlite3_step(stmt)
            }
        }
        _ = sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    public func loadCodexTitles() -> [String: String] {
        readLock.lock(); defer { readLock.unlock() }
        var map: [String: String] = [:]
        guard let db = readDB, let stmt = try? prepare(db, "SELECT thread_id, title FROM codex_titles") else { return map }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW { map[colText(stmt, 0)] = colText(stmt, 1) }
        return map
    }

    // MARK: - SQL Filter Building

    private enum BindVal {
        case int64(Int64)
        case double(Double)
        case text(String)
    }

    private func bind(_ stmt: OpaquePointer, _ vals: [BindVal]) {
        for (i, v) in vals.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case .int64(let n): sqlite3_bind_int64(stmt, idx, n)
            case .double(let d): sqlite3_bind_double(stmt, idx, d)
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, idxTransient)
            }
        }
    }

    private func buildAGYWhere(timeCol: String, filter: QueryFilter, matchedThreadIDs: [String]?) -> (sql: String, binds: [BindVal]) {
        var clauses: [String] = []
        var binds: [BindVal] = []

        if filter.cutoff > 0 {
            clauses.append("\(timeCol) >= ?")
            binds.append(.double(filter.cutoff))
        }
        if filter.model != "全部模型" && !filter.model.isEmpty {
            if let mid = lookupModelID(filter.model) {
                clauses.append("(underlying_model_id = ? OR model_id = ? OR response_model_id = ? OR label_id = ?)")
                for _ in 0..<4 { binds.append(.int64(mid)) }
            } else {
                clauses.append("1 = 0")
            }
        }
        if !filter.query.isEmpty {
            let like = "%\(filter.query)%"
            dictLock.lock()
            let matchingModelIDs = modelNameByID.compactMap { id, name in
                name.localizedCaseInsensitiveContains(filter.query) ? id : nil
            }
            let matchingAccountIDs = accountEmailByID.compactMap { id, email in
                email.localizedCaseInsensitiveContains(filter.query) ? id : nil
            }
            dictLock.unlock()

            var parts: [String] = ["status_text LIKE ? COLLATE NOCASE", "thread_id LIKE ? COLLATE NOCASE"]
            binds.append(.text(like)); binds.append(.text(like))
            if !matchingModelIDs.isEmpty {
                let lim = matchingModelIDs.prefix(100)
                let ph = Array(repeating: "?", count: lim.count).joined(separator: ",")
                parts.append("underlying_model_id IN (\(ph))")
                for id in lim { binds.append(.int64(id)) }
                parts.append("model_id IN (\(ph))")
                for id in lim { binds.append(.int64(id)) }
            }
            if !matchingAccountIDs.isEmpty {
                let ph = Array(repeating: "?", count: matchingAccountIDs.count).joined(separator: ",")
                parts.append("account_id IN (\(ph))")
                for id in matchingAccountIDs { binds.append(.int64(id)) }
            }
            if let ids = matchedThreadIDs, !ids.isEmpty {
                let lim = ids.prefix(200)
                let ph = Array(repeating: "?", count: lim.count).joined(separator: ",")
                parts.append("thread_id IN (\(ph))")
                for id in lim { binds.append(.text(id)) }
            }
            clauses.append("(\(parts.joined(separator: " OR ")))")
        }
        return (clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND "), binds)
    }

    private func buildCodexWhere(timeCol: String, filter: QueryFilter, extraClause: String? = nil, matchedThreadIDs: [String]?) -> (sql: String, binds: [BindVal]) {
        var clauses: [String] = []
        var binds: [BindVal] = []
        if let extraClause { clauses.append(extraClause) }
        if filter.cutoff > 0 {
            clauses.append("\(timeCol) >= ?")
            binds.append(.double(filter.cutoff))
        }
        if filter.model != "全部模型" && !filter.model.isEmpty {
            if let mid = lookupModelID(filter.model) {
                clauses.append("model_id = ?")
                binds.append(.int64(mid))
            } else {
                clauses.append("1 = 0")
            }
        }
        if !filter.query.isEmpty {
            let like = "%\(filter.query)%"
            dictLock.lock()
            let matchingModelIDs = modelNameByID.compactMap { id, name in
                name.localizedCaseInsensitiveContains(filter.query) ? id : nil
            }
            dictLock.unlock()
            var parts: [String] = ["thread_id LIKE ? COLLATE NOCASE"]
            binds.append(.text(like))
            if !matchingModelIDs.isEmpty {
                let lim = matchingModelIDs.prefix(100)
                let ph = Array(repeating: "?", count: lim.count).joined(separator: ",")
                parts.append("model_id IN (\(ph))")
                for id in lim { binds.append(.int64(id)) }
            }
            if let ids = matchedThreadIDs, !ids.isEmpty {
                let lim = ids.prefix(200)
                let ph = Array(repeating: "?", count: lim.count).joined(separator: ",")
                parts.append("thread_id IN (\(ph))")
                for id in lim { binds.append(.text(id)) }
            }
            clauses.append("(\(parts.joined(separator: " OR ")))")
        }
        return (clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND "), binds)
    }

    // MARK: - Fast AGY Queries (Sub-millisecond summary fast path!)

    public func fetchAGYModels() -> [String] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, """
            SELECT DISTINCT m.name FROM agy_daily_model_stats s
            JOIN dict_models m ON s.underlying_model_id = m.id
            ORDER BY m.name ASC
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var list: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let s = colText(stmt, 0)
            if !s.isEmpty { list.append(s) }
        }
        return list
    }

    public func fetchAGYLatest() -> SpeedRecord? {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, """
            SELECT id, thread_id, store, model_id, response_model_id, label_id, effort, account_id,
                   ended, created, output, reasoning, visible, input, cache_read, ttft, stream, step_indices
            FROM agy_requests ORDER BY timestamp DESC, id ASC LIMIT 1
            """) else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeAGYRequest(stmt)
    }

    public func fetchAGYStats(filter: QueryFilter, matchedThreadIDs: [String]?) -> AGYAggregateStats {
        readLock.lock(); defer { readLock.unlock() }
        var stats = AGYAggregateStats()
        guard let db = readDB else { return stats }

        // Fast path: when querying "全部历史" with no model/search filter, hit pre-aggregated summary table! (< 0.1 ms!)
        if filter.cutoff == 0 && filter.isUnfilteredExceptCutoff {
            if let stmt = try? prepare(db, """
                SELECT COALESCE(SUM(req_count), 0), COALESCE(SUM(valid_req_count), 0),
                       COALESCE(SUM(valid_output), 0), COALESCE(SUM(valid_seconds), 0),
                       COALESCE(SUM(total_input), 0), COALESCE(SUM(total_cache), 0),
                       COALESCE(SUM(total_output), 0), COALESCE(SUM(missing_upstream), 0)
                FROM agy_daily_model_stats
                """) {
                defer { sqlite3_finalize(stmt) }
                if sqlite3_step(stmt) == SQLITE_ROW {
                    stats.requestCount = Int(sqlite3_column_int64(stmt, 0))
                    stats.validRequestCount = Int(sqlite3_column_int64(stmt, 1))
                    let out = Double(sqlite3_column_int64(stmt, 2))
                    let sec = sqlite3_column_double(stmt, 3)
                    stats.weightedRequestTPS = sec > 0 ? out / sec : nil
                    stats.totalInput = Int(sqlite3_column_int64(stmt, 4))
                    stats.totalCache = Int(sqlite3_column_int64(stmt, 5))
                    stats.totalOutput = Int(sqlite3_column_int64(stmt, 6))
                    stats.missingUpstreamCount = Int(sqlite3_column_int64(stmt, 7))
                }
            }
        } else {
            let (rWhere, rBinds) = buildAGYWhere(timeCol: "timestamp", filter: filter, matchedThreadIDs: matchedThreadIDs)
            if let stmt = try? prepare(db, """
                SELECT COUNT(*),
                       SUM(CASE WHEN request_seconds > 0 THEN 1 ELSE 0 END),
                       SUM(CASE WHEN request_seconds > 0 THEN output ELSE 0 END),
                       SUM(CASE WHEN request_seconds > 0 THEN request_seconds ELSE 0 END),
                       COALESCE(SUM(input), 0), COALESCE(SUM(cache_read), 0), COALESCE(SUM(output), 0),
                       SUM(CASE WHEN response_model_id IS NULL THEN 1 ELSE 0 END)
                FROM agy_requests \(rWhere)
                """) {
                defer { sqlite3_finalize(stmt) }
                bind(stmt, rBinds)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    stats.requestCount = Int(sqlite3_column_int64(stmt, 0))
                    stats.validRequestCount = Int(sqlite3_column_int64(stmt, 1))
                    let out = Double(sqlite3_column_int64(stmt, 2))
                    let sec = sqlite3_column_double(stmt, 3)
                    stats.weightedRequestTPS = sec > 0 ? out / sec : nil
                    stats.totalInput = Int(sqlite3_column_int64(stmt, 4))
                    stats.totalCache = Int(sqlite3_column_int64(stmt, 5))
                    stats.totalOutput = Int(sqlite3_column_int64(stmt, 6))
                    stats.missingUpstreamCount = Int(sqlite3_column_int64(stmt, 7))
                }
            }
        }

        let (tWhere, tBinds) = buildAGYWhere(timeCol: "sort_time", filter: filter, matchedThreadIDs: matchedThreadIDs)
        if let stmt = try? prepare(db, """
            SELECT COUNT(*),
                   SUM(CASE WHEN duration > 0 THEN 1 ELSE 0 END),
                   SUM(CASE WHEN duration > 0 THEN output ELSE 0 END),
                   SUM(CASE WHEN duration > 0 THEN duration ELSE 0 END)
            FROM agy_turns \(tWhere)
            """) {
            defer { sqlite3_finalize(stmt) }
            bind(stmt, tBinds)
            if sqlite3_step(stmt) == SQLITE_ROW {
                stats.turnCount = Int(sqlite3_column_int64(stmt, 0))
                stats.completedTurnCount = Int(sqlite3_column_int64(stmt, 1))
                let out = Double(sqlite3_column_int64(stmt, 2))
                let dur = sqlite3_column_double(stmt, 3)
                stats.weightedTurnEndToEndTPS = dur > 0 ? out / dur : nil
            }
        }

        if let stmt = try? prepare(db, "SELECT COUNT(*), COALESCE(SUM(invalid), 0) FROM agy_files") {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                stats.totalFiles = Int(sqlite3_column_int64(stmt, 0))
                stats.invalidCount = Int(sqlite3_column_int64(stmt, 1))
            }
        }
        return stats
    }

    public func fetchAGYRequestPage(filter: QueryFilter, matchedThreadIDs: [String]?, offset: Int, limit: Int) -> [SpeedRecord] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return [] }
        let (whereSQL, binds) = buildAGYWhere(timeCol: "timestamp", filter: filter, matchedThreadIDs: matchedThreadIDs)
        guard let stmt = try? prepare(db, """
            SELECT id, thread_id, store, model_id, response_model_id, label_id, effort, account_id,
                   ended, created, output, reasoning, visible, input, cache_read, ttft, stream, step_indices
            FROM agy_requests \(whereSQL)
            ORDER BY timestamp DESC, id ASC LIMIT ? OFFSET ?
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(limit))
        sqlite3_bind_int(stmt, Int32(binds.count + 2), Int32(offset))
        var rows: [SpeedRecord] = []
        rows.reserveCapacity(limit)
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(decodeAGYRequest(stmt)) }
        return rows
    }

    public func fetchAGYChartRequests(filter: QueryFilter, matchedThreadIDs: [String]?, limit: Int = 240) -> [SpeedRecord] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return [] }
        var (whereSQL, binds) = buildAGYWhere(timeCol: "timestamp", filter: filter, matchedThreadIDs: matchedThreadIDs)
        whereSQL = whereSQL.isEmpty ? "WHERE request_seconds > 0 AND output > 0" : whereSQL + " AND request_seconds > 0 AND output > 0"
        guard let stmt = try? prepare(db, """
            SELECT id, thread_id, store, model_id, response_model_id, label_id, effort, account_id,
                   ended, created, output, reasoning, visible, input, cache_read, ttft, stream, step_indices
            FROM agy_requests \(whereSQL)
            ORDER BY timestamp DESC, id ASC LIMIT ?
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(limit))
        var rows: [SpeedRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(decodeAGYRequest(stmt)) }
        return rows.reversed()
    }

    public func fetchAGYAllRequests(filter: QueryFilter, matchedThreadIDs: [String]?) -> [SpeedRecord] {
        fetchAGYRequestPage(filter: filter, matchedThreadIDs: matchedThreadIDs, offset: 0, limit: 1_000_000)
    }

    public func fetchAGYTurnPage(filter: QueryFilter, matchedThreadIDs: [String]?, offset: Int, limit: Int) -> [TurnRecord] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return [] }
        let (whereSQL, binds) = buildAGYWhere(timeCol: "sort_time", filter: filter, matchedThreadIDs: matchedThreadIDs)
        guard let stmt = try? prepare(db, """
            SELECT id, thread_id, store, model_id, response_model_id, mismatch_count, label_id, effort, account_id,
                   started, ended, last_activity, output, reasoning, visible, input, cache_read,
                   requests, tool_steps, model_seconds, ttft, status, active_state, streaming_bytes
            FROM agy_turns \(whereSQL)
            ORDER BY sort_time DESC, id ASC LIMIT ? OFFSET ?
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(limit))
        sqlite3_bind_int(stmt, Int32(binds.count + 2), Int32(offset))
        var rows: [TurnRecord] = []
        rows.reserveCapacity(limit)
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(decodeAGYTurn(stmt)) }
        return rows
    }

    public func fetchAGYChartTurns(filter: QueryFilter, matchedThreadIDs: [String]?, limit: Int = 240) -> [TurnRecord] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return [] }
        var (whereSQL, binds) = buildAGYWhere(timeCol: "sort_time", filter: filter, matchedThreadIDs: matchedThreadIDs)
        whereSQL = whereSQL.isEmpty ? "WHERE output > 0 AND (model_seconds > 0 OR duration > 0)" : whereSQL + " AND output > 0 AND (model_seconds > 0 OR duration > 0)"
        guard let stmt = try? prepare(db, """
            SELECT id, thread_id, store, model_id, response_model_id, mismatch_count, label_id, effort, account_id,
                   started, ended, last_activity, output, reasoning, visible, input, cache_read,
                   requests, tool_steps, model_seconds, ttft, status, active_state, streaming_bytes
            FROM agy_turns \(whereSQL)
            ORDER BY sort_time DESC, id ASC LIMIT ?
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(limit))
        var rows: [TurnRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(decodeAGYTurn(stmt)) }
        return rows.reversed()
    }

    public func fetchAGYAllTurns(filter: QueryFilter, matchedThreadIDs: [String]?) -> [TurnRecord] {
        fetchAGYTurnPage(filter: filter, matchedThreadIDs: matchedThreadIDs, offset: 0, limit: 1_000_000)
    }

    public func fetchAGYActiveCandidateTurns(for threadIDs: Set<String>) -> [TurnRecord] {
        guard !threadIDs.isEmpty else { return [] }
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return [] }
        let ph = Array(repeating: "?", count: threadIDs.count).joined(separator: ",")
        guard let stmt = try? prepare(db, """
            SELECT id, thread_id, store, model_id, response_model_id, mismatch_count, label_id, effort, account_id,
                   started, ended, last_activity, output, reasoning, visible, input, cache_read,
                   requests, tool_steps, model_seconds, ttft, status, active_state, streaming_bytes
            FROM agy_turns WHERE thread_id IN (\(ph))
            ORDER BY sort_time DESC
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        for (i, id) in threadIDs.enumerated() { sqlite3_bind_text(stmt, Int32(i + 1), id, -1, idxTransient) }
        var rows: [TurnRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(decodeAGYTurn(stmt)) }
        return rows
    }

    public func fetchAGYModelSummaries(filter: QueryFilter, matchedThreadIDs: [String]?, catalog: ModelCatalogStore = ModelCatalog.shared) -> [ModelSummaryRecord] {
        let rows = fetchAGYAllRequests(filter: filter, matchedThreadIDs: matchedThreadIDs)
        let grouped = Dictionary(grouping: rows) { "\($0.label)|||\($0.model)|||\($0.responseModel ?? "")|||\($0.effort)" }
        return grouped.values.compactMap { group -> ModelSummaryRecord? in
            guard let first = group.first else { return nil }
            let valid = group.filter { ($0.requestSeconds ?? 0) > 0 }
            let totalOut = group.reduce(0) { $0 + $1.output }
            let totalReasoning = group.reduce(0) { $0 + $1.reasoning }
            let totalVisible = group.reduce(0) { $0 + $1.visible }
            let totalInput = group.reduce(0) { $0 + $1.input }
            let totalCache = group.reduce(0) { $0 + $1.cacheRead }
            let totalSecs = valid.reduce(0.0) { $0 + ($1.requestSeconds ?? 0) }
            let validOut = valid.reduce(0) { $0 + $1.output }
            let rates = valid.compactMap(\.requestTPS).sorted()
            let medianTPS: Double? = rates.isEmpty ? nil : (rates.count % 2 == 0 ? (rates[rates.count / 2 - 1] + rates[rates.count / 2]) / 2.0 : rates[rates.count / 2])
            let p90TPS: Double? = rates.isEmpty ? nil : rates[min(rates.count - 1, Int(ceil(Double(rates.count - 1) * 0.9)))]
            let ttfts = group.compactMap(\.ttft).filter { $0 > 0 }
            let streamGroup = group.filter { ($0.stream ?? 0) >= 0.5 && $0.visible > 0 }
            let streamSecs = streamGroup.reduce(0.0) { $0 + ($1.stream ?? 0) }
            let streamVis = streamGroup.reduce(0) { $0 + $1.visible }
            let mismatchCount = group.filter { catalog.isConsistent(requested: $0.model, response: $0.responseModel) == false }.count

            return ModelSummaryRecord(
                label: first.label, endpoint: first.responseModel ?? "未记录上游",
                requestedModel: first.model, responseModel: first.responseModel,
                effort: first.effort, requests: group.count, mismatchRequests: mismatchCount,
                output: totalOut, reasoning: totalReasoning, visible: totalVisible,
                input: totalInput, cacheRead: totalCache, totalSeconds: totalSecs,
                weightedTPS: totalSecs > 0 ? Double(validOut) / totalSecs : nil,
                medianTPS: medianTPS, p90TPS: p90TPS, maxTPS: rates.last,
                avgTTFT: ttfts.isEmpty ? nil : ttfts.reduce(0, +) / Double(ttfts.count),
                visibleTPS: streamSecs > 0 ? Double(streamVis) / streamSecs : nil,
                cacheHitRate: (totalInput + totalCache) > 0 ? Double(totalCache) / Double(totalInput + totalCache) : nil
            )
        }.sorted { $0.output != $1.output ? $0.output > $1.output : $0.requests > $1.requests }
    }

    public func findLatestAGYRequest(forThreadID threadID: String) -> SpeedRecord? {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, """
            SELECT id, thread_id, store, model_id, response_model_id, label_id, effort, account_id,
                   ended, created, output, reasoning, visible, input, cache_read, ttft, stream, step_indices
            FROM agy_requests WHERE thread_id = ? AND output > 0 ORDER BY timestamp DESC LIMIT 1
            """) else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadID, -1, idxTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeAGYRequest(stmt)
    }

    private func decodeAGYRequest(_ stmt: OpaquePointer) -> SpeedRecord {
        let stepsStr = colText(stmt, 17)
        let steps = stepsStr.isEmpty ? [] : stepsStr.split(separator: ",").compactMap { Int($0) }
        return SpeedRecord(
            id: colText(stmt, 0), threadID: colText(stmt, 1), store: colText(stmt, 2),
            model: lookupModelName(sqlite3_column_int64(stmt, 3)),
            responseModel: colOptInt64(stmt, 4).map(lookupModelName),
            label: lookupModelName(sqlite3_column_int64(stmt, 5)),
            effort: colText(stmt, 6),
            accountEmail: lookupAccountEmail(colOptInt64(stmt, 7)),
            ended: colOptDouble(stmt, 8), created: colOptDouble(stmt, 9),
            output: Int(sqlite3_column_int64(stmt, 10)),
            reasoning: Int(sqlite3_column_int64(stmt, 11)),
            visible: Int(sqlite3_column_int64(stmt, 12)),
            input: Int(sqlite3_column_int64(stmt, 13)),
            cacheRead: Int(sqlite3_column_int64(stmt, 14)),
            ttft: colOptDouble(stmt, 15), stream: colOptDouble(stmt, 16),
            stepIndices: steps
        )
    }

    private func decodeAGYTurn(_ stmt: OpaquePointer) -> TurnRecord {
        TurnRecord(
            id: colText(stmt, 0), threadID: colText(stmt, 1), store: colText(stmt, 2),
            model: lookupModelName(sqlite3_column_int64(stmt, 3)),
            responseModel: colOptInt64(stmt, 4).map(lookupModelName),
            mismatchCount: Int(sqlite3_column_int(stmt, 5)),
            label: lookupModelName(sqlite3_column_int64(stmt, 6)),
            effort: colText(stmt, 7),
            accountEmail: lookupAccountEmail(colOptInt64(stmt, 8)),
            started: sqlite3_column_double(stmt, 9),
            ended: colOptDouble(stmt, 10),
            lastActivity: sqlite3_column_double(stmt, 11),
            output: Int(sqlite3_column_int64(stmt, 12)),
            reasoning: Int(sqlite3_column_int64(stmt, 13)),
            visible: Int(sqlite3_column_int64(stmt, 14)),
            input: Int(sqlite3_column_int64(stmt, 15)),
            cacheRead: Int(sqlite3_column_int64(stmt, 16)),
            requests: Int(sqlite3_column_int(stmt, 17)),
            toolSteps: Int(sqlite3_column_int(stmt, 18)),
            modelSeconds: sqlite3_column_double(stmt, 19),
            ttft: colOptDouble(stmt, 20),
            status: colText(stmt, 21),
            activeState: sqlite3_column_type(stmt, 22) == SQLITE_NULL ? nil : colText(stmt, 22),
            streamingBytes: Int(sqlite3_column_int(stmt, 23))
        )
    }

    // MARK: - Fast Codex Queries (Sub-millisecond summary fast path!)

    public func fetchCodexModels() -> [String] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, """
            SELECT DISTINCT m.name FROM codex_daily_model_stats s
            JOIN dict_models m ON s.model_id = m.id
            ORDER BY m.name ASC
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var list: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let s = colText(stmt, 0)
            if !s.isEmpty { list.append(s) }
        }
        return list
    }

    public func fetchCodexLatest() -> CodexSpeedRecord? {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, """
            SELECT id, thread_id, turn_id, model_id, effort, ended, output, reasoning, input,
                   generation_start, generation_end, request_start, source
            FROM codex_requests ORDER BY ended DESC, id ASC LIMIT 1
            """) else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeCodexRequest(stmt)
    }

    public func fetchCodexTurn(id: String) -> CodexTurnRecord? {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, """
            SELECT id, thread_id, model_id, effort, started, ended, duration, ttft,
                   output, reasoning, requests, last_activity, status
            FROM codex_turns WHERE id = ? LIMIT 1
            """) else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, idxTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeCodexTurn(stmt)
    }

    public func fetchCodexActiveTurns(now: Double) -> [CodexTurnRecord] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB, let stmt = try? prepare(db, """
            SELECT id, thread_id, model_id, effort, started, ended, duration, ttft,
                   output, reasoning, requests, last_activity, status
            FROM codex_turns WHERE ended IS NULL AND last_activity >= ?
            ORDER BY last_activity DESC LIMIT 8
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now - 1800)
        var rows: [CodexTurnRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(decodeCodexTurn(stmt)) }
        return rows
    }

    public func fetchCodexStats(filter: QueryFilter, matchedThreadIDs: [String]?) -> CodexAggregateStats {
        readLock.lock(); defer { readLock.unlock() }
        var stats = CodexAggregateStats()
        guard let db = readDB else { return stats }

        if filter.cutoff == 0 && filter.isUnfilteredExceptCutoff {
            if let stmt = try? prepare(db, "SELECT COALESCE(SUM(req_count), 0), COALESCE(SUM(valid_req_count), 0), COALESCE(SUM(valid_output), 0), COALESCE(SUM(valid_seconds), 0) FROM codex_daily_model_stats") {
                defer { sqlite3_finalize(stmt) }
                if sqlite3_step(stmt) == SQLITE_ROW {
                    stats.requestCount = Int(sqlite3_column_int64(stmt, 0))
                    stats.validRequestCount = Int(sqlite3_column_int64(stmt, 1))
                    let out = Double(sqlite3_column_int64(stmt, 2))
                    let sec = sqlite3_column_double(stmt, 3)
                    stats.weightedRequestTPS = sec > 0 ? out / sec : nil
                }
            }
            if let stmt = try? prepare(db, "SELECT COALESCE(SUM(usage_count), 0), COALESCE(SUM(total_tokens), 0) FROM codex_daily_usage_stats") {
                defer { sqlite3_finalize(stmt) }
                if sqlite3_step(stmt) == SQLITE_ROW {
                    stats.usageRequestCount = Int(sqlite3_column_int64(stmt, 0))
                    stats.usageTotalTokens = Int(sqlite3_column_int64(stmt, 1))
                }
            }
        } else {
            let (rWhere, rBinds) = buildCodexWhere(timeCol: "ended", filter: filter, matchedThreadIDs: matchedThreadIDs)
            if let stmt = try? prepare(db, """
                SELECT COUNT(*), SUM(CASE WHEN request_seconds > 0 THEN 1 ELSE 0 END),
                       SUM(CASE WHEN request_seconds > 0 THEN output ELSE 0 END),
                       SUM(CASE WHEN request_seconds > 0 THEN request_seconds ELSE 0 END)
                FROM codex_requests \(rWhere)
                """) {
                defer { sqlite3_finalize(stmt) }
                bind(stmt, rBinds)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    stats.requestCount = Int(sqlite3_column_int64(stmt, 0))
                    stats.validRequestCount = Int(sqlite3_column_int64(stmt, 1))
                    let out = Double(sqlite3_column_int64(stmt, 2))
                    let sec = sqlite3_column_double(stmt, 3)
                    stats.weightedRequestTPS = sec > 0 ? out / sec : nil
                }
            }
            let (uWhere, uBinds) = buildCodexWhere(timeCol: "timestamp", filter: filter, matchedThreadIDs: matchedThreadIDs)
            if let stmt = try? prepare(db, "SELECT COUNT(*), COALESCE(SUM(input + output), 0) FROM codex_usage \(uWhere)") {
                defer { sqlite3_finalize(stmt) }
                bind(stmt, uBinds)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    stats.usageRequestCount = Int(sqlite3_column_int64(stmt, 0))
                    stats.usageTotalTokens = Int(sqlite3_column_int64(stmt, 1))
                }
            }
        }

        let (tWhere, tBinds) = buildCodexWhere(timeCol: "ended", filter: filter, extraClause: "ended IS NOT NULL", matchedThreadIDs: matchedThreadIDs)
        if let stmt = try? prepare(db, "SELECT COUNT(*), SUM(CASE WHEN duration > 0 THEN output ELSE 0 END), SUM(CASE WHEN duration > 0 THEN duration ELSE 0 END) FROM codex_turns \(tWhere)") {
            defer { sqlite3_finalize(stmt) }
            bind(stmt, tBinds)
            if sqlite3_step(stmt) == SQLITE_ROW {
                stats.turnCount = Int(sqlite3_column_int64(stmt, 0))
                let out = Double(sqlite3_column_int64(stmt, 1))
                let dur = sqlite3_column_double(stmt, 2)
                stats.weightedTurnTPS = dur > 0 ? out / dur : nil
            }
        }

        if let stmt = try? prepare(db, "SELECT COUNT(*), SUM(CASE WHEN f.path LIKE '%.zst' THEN 1 ELSE 0 END) FROM codex_files c JOIN dict_files f ON c.file_id = f.id") {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                stats.totalFiles = Int(sqlite3_column_int64(stmt, 0))
                stats.compressedFiles = Int(sqlite3_column_int64(stmt, 1))
            }
        }
        return stats
    }

    public func fetchCodexRequestPage(filter: QueryFilter, matchedThreadIDs: [String]?, offset: Int, limit: Int) -> [CodexSpeedRecord] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return [] }
        let (whereSQL, binds) = buildCodexWhere(timeCol: "ended", filter: filter, matchedThreadIDs: matchedThreadIDs)
        guard let stmt = try? prepare(db, """
            SELECT id, thread_id, turn_id, model_id, effort, ended, output, reasoning, input,
                   generation_start, generation_end, request_start, source
            FROM codex_requests \(whereSQL)
            ORDER BY ended DESC, id ASC LIMIT ? OFFSET ?
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(limit))
        sqlite3_bind_int(stmt, Int32(binds.count + 2), Int32(offset))
        var rows: [CodexSpeedRecord] = []
        rows.reserveCapacity(limit)
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(decodeCodexRequest(stmt)) }
        return rows
    }

    public func fetchCodexChartRequests(filter: QueryFilter, matchedThreadIDs: [String]?, limit: Int = 240) -> [CodexSpeedRecord] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return [] }
        var (whereSQL, binds) = buildCodexWhere(timeCol: "ended", filter: filter, matchedThreadIDs: matchedThreadIDs)
        whereSQL = whereSQL.isEmpty ? "WHERE request_seconds > 0 AND output > 0" : whereSQL + " AND request_seconds > 0 AND output > 0"
        guard let stmt = try? prepare(db, """
            SELECT id, thread_id, turn_id, model_id, effort, ended, output, reasoning, input,
                   generation_start, generation_end, request_start, source
            FROM codex_requests \(whereSQL)
            ORDER BY ended DESC, id ASC LIMIT ?
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(limit))
        var rows: [CodexSpeedRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(decodeCodexRequest(stmt)) }
        return rows.reversed()
    }

    public func fetchCodexAllRequests(filter: QueryFilter, matchedThreadIDs: [String]?) -> [CodexSpeedRecord] {
        fetchCodexRequestPage(filter: filter, matchedThreadIDs: matchedThreadIDs, offset: 0, limit: 1_000_000)
    }

    public func fetchCodexTurnPage(filter: QueryFilter, matchedThreadIDs: [String]?, offset: Int, limit: Int) -> [CodexTurnRecord] {
        readLock.lock(); defer { readLock.unlock() }
        guard let db = readDB else { return [] }
        let (whereSQL, binds) = buildCodexWhere(timeCol: "ended", filter: filter, extraClause: "ended IS NOT NULL", matchedThreadIDs: matchedThreadIDs)
        guard let stmt = try? prepare(db, """
            SELECT id, thread_id, model_id, effort, started, ended, duration, ttft,
                   output, reasoning, requests, last_activity, status
            FROM codex_turns \(whereSQL)
            ORDER BY ended DESC, id ASC LIMIT ? OFFSET ?
            """) else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(limit))
        sqlite3_bind_int(stmt, Int32(binds.count + 2), Int32(offset))
        var rows: [CodexTurnRecord] = []
        rows.reserveCapacity(limit)
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(decodeCodexTurn(stmt)) }
        return rows
    }

    public func fetchCodexAllTurns(filter: QueryFilter, matchedThreadIDs: [String]?) -> [CodexTurnRecord] {
        fetchCodexTurnPage(filter: filter, matchedThreadIDs: matchedThreadIDs, offset: 0, limit: 1_000_000)
    }

    private func decodeCodexRequest(_ stmt: OpaquePointer) -> CodexSpeedRecord {
        CodexSpeedRecord(
            id: colText(stmt, 0), threadID: colText(stmt, 1), turnID: colText(stmt, 2),
            model: lookupModelName(sqlite3_column_int64(stmt, 3)),
            effort: colText(stmt, 4), ended: sqlite3_column_double(stmt, 5),
            output: Int(sqlite3_column_int64(stmt, 6)), reasoning: Int(sqlite3_column_int64(stmt, 7)),
            input: Int(sqlite3_column_int64(stmt, 8)), generationStart: colOptDouble(stmt, 9),
            generationEnd: colOptDouble(stmt, 10), requestStart: colOptDouble(stmt, 11),
            source: colText(stmt, 12)
        )
    }

    private func decodeCodexTurn(_ stmt: OpaquePointer) -> CodexTurnRecord {
        CodexTurnRecord(
            id: colText(stmt, 0), threadID: colText(stmt, 1),
            model: lookupModelName(sqlite3_column_int64(stmt, 2)),
            effort: colText(stmt, 3), started: sqlite3_column_double(stmt, 4),
            ended: colOptDouble(stmt, 5), duration: colOptDouble(stmt, 6), ttft: colOptDouble(stmt, 7),
            output: Int(sqlite3_column_int64(stmt, 8)), reasoning: Int(sqlite3_column_int64(stmt, 9)),
            requests: Int(sqlite3_column_int(stmt, 10)), lastActivity: sqlite3_column_double(stmt, 11),
            status: colText(stmt, 12)
        )
    }
}
