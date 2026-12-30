import Foundation
import SQLite3
import Darwin
import TPSCore

private struct RawStep {
    var index: Int
    var type: Int
    var status: Int
    var created: Double?
    var viewable: Double?
    var finished: Double?
    var modelEnum: Int?
    var payloadBytes: Int
    var metadataData: Data?
}

public struct AGYScanResult: Equatable {
    public var revision: Int
    public var files: Int
    public var invalid: Int
    public var titles: [String: String]
    public var subagents: [String: SubagentMeta]
    public var runningConversations: Set<String>
    public var summaryRunning: Set<String>
    public var errors: [String]
    public var loading: Bool
    public var progress: String
    public var changedFiles: Int

    public init(
        revision: Int = 0,
        files: Int = 0,
        invalid: Int = 0,
        titles: [String: String] = [:],
        subagents: [String: SubagentMeta] = [:],
        runningConversations: Set<String> = [],
        summaryRunning: Set<String> = [],
        errors: [String] = [],
        loading: Bool = false,
        progress: String = "",
        changedFiles: Int = 0
    ) {
        self.revision = revision
        self.files = files
        self.invalid = invalid
        self.titles = titles
        self.subagents = subagents
        self.runningConversations = runningConversations
        self.summaryRunning = summaryRunning
        self.errors = errors
        self.loading = loading
        self.progress = progress
        self.changedFiles = changedFiles
    }
}

/// High-performance Antigravity SQLite collector backed by normalized relational `IndexDatabase`.
/// Eliminates `length(step_payload)` overflow-page traversal on closed DBs (20x-40x faster reads),
/// reuses `lstat` signatures, parses changed DBs in parallel, and writes only changed rows.
public final class Collector: TelemetryEngine {
    public let engineID = "antigravity"
    public let displayName = "Antigravity"
    public var rootURL: URL { root }

    public let root: URL
    public let indexDB: IndexDatabase
    public let catalog: ModelCatalogStore

    public func scan(scope: ScanScope, progress: ((String) -> Void)?) -> AGYScanResult {
        scan(scope: scope, liveRunning: nil, liveEmail: nil, progress: progress)
    }

    public func stats(filter: QueryFilter, matchedThreadIDs: [String]?) -> AGYAggregateStats {
        indexDB.fetchAGYStats(filter: filter, matchedThreadIDs: matchedThreadIDs)
    }

    public func latest() -> SpeedRecord? {
        indexDB.fetchAGYLatest()
    }

    public func healthReport() -> ProtocolHealthReport {
        indexDB.agyHealthReport()
    }

    /// Third signal for active session voting: checks recent `.db-wal` writes within `maxAge` seconds.
    public func recentWALActiveIDs(maxAge: Double = 15, now: Double = Date().timeIntervalSince1970) -> Set<String> {
        var active: Set<String> = []
        let minSec = Int(now - maxAge)
        for path in fileMetas.keys {
            var st = stat()
            if lstat(path + "-wal", &st) == 0 && st.st_size > 0 && st.st_mtimespec.tv_sec >= minSec {
                active.insert(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
            }
        }
        return active
    }

    private var fileMetas: [String: AGYFileMeta]
    private var titles: [String: String]
    private var subagents: [String: SubagentMeta]
    private var runningConversations: Set<String> = []
    private var summaryRunning: Set<String> = []
    private var signatureMemo: [String: (Stamp, Stamp?, Bool, String)] = [:]
    private var revision: Int = 0
    private var summarySignature = ""

    private struct Stamp: Equatable {
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanos: Int

        init?(_ path: String) throws {
            var data = stat()
            if lstat(path, &data) != 0 {
                let code = errno
                if code == ENOENT { return nil }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            inode = UInt64(data.st_ino)
            size = data.st_size
            seconds = data.st_mtimespec.tv_sec
            nanos = data.st_mtimespec.tv_nsec
        }

        var signaturePart: String {
            "\(inode):\(size):\(seconds).\(nanos)"
        }
    }

    public init(root: URL, indexDB: IndexDatabase, catalog: ModelCatalogStore = ModelCatalog.shared) {
        self.root = root
        self.indexDB = indexDB
        self.catalog = catalog
        catalog.attachStorage(indexDB)
        self.fileMetas = indexDB.loadAGYFileMetas()
        let summaries = indexDB.loadAGYSummaries()
        self.titles = summaries.titles
        self.subagents = summaries.subagents
    }

    /// Convenience init for tests creating an isolated cache file.
    public convenience init(root: URL, cacheURL: URL, catalog: ModelCatalogStore = ModelCatalog.shared) throws {
        let db = try IndexDatabase(url: cacheURL)
        self.init(root: root, indexDB: db, catalog: catalog)
    }

    public func scan(
        scope: ScanScope = .full,
        liveRunning: Set<String>? = nil,
        liveEmail: String? = nil,
        progress: ((String) -> Void)? = nil
    ) -> AGYScanResult {
        var errors: [String] = []
        var candidates: [URL] = []
        var deletions: Set<String> = []
        var stateChanged = false
        let fm = FileManager.default

        let cleanLiveEmail = liveEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeEmail = (cleanLiveEmail?.isEmpty == false) ? cleanLiveEmail : nil
        let now = Date().timeIntervalSince1970

        switch scope {
        case .recompute:
            let prevRunning = runningConversations
            if let liveRunning { runningConversations = liveRunning }
            if prevRunning != runningConversations { stateChanged = true }
            candidates = fileMetas.keys.filter { path in
                let id = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                return prevRunning.contains(id) != runningConversations.contains(id) || runningConversations.contains(id)
            }.map { URL(fileURLWithPath: $0) }
            if refreshMissingSummariesIfNeeded(targetIDs: [], liveRunning: liveRunning, fm: fm) {
                stateChanged = true
            }

        case .targeted(let rawPaths):
            let normalizedTargets = rawPaths.map { path -> String in
                if path.hasSuffix(".db-wal") || path.hasSuffix(".db-shm") {
                    return String(path.dropLast(4))
                }
                return path
            }.filter { $0.contains("/conversations/") && $0.hasSuffix(".db") }

            let existingPaths = Dictionary(fileMetas.keys.map { path in
                (URL(fileURLWithPath: path).resolvingSymlinksInPath().path, path)
            }, uniquingKeysWith: { first, _ in first })
            var targetSet = Set(normalizedTargets)
            let knownDBIDs = Set(fileMetas.keys.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent })
            let targetIDs = normalizedTargets.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
            let missingLiveIDs = (liveRunning ?? []).subtracting(knownDBIDs)

            if refreshMissingSummariesIfNeeded(targetIDs: targetIDs, liveRunning: liveRunning, fm: fm) {
                stateChanged = true
            }
            if !missingLiveIDs.isEmpty, fm.fileExists(atPath: root.path),
               let storeDirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                   .filter({ $0.lastPathComponent.hasPrefix("antigravity") }) {
                for store in storeDirs {
                    for missingID in missingLiveIDs {
                        let dbURL = store.appendingPathComponent("conversations").appendingPathComponent("\(missingID).db")
                        if fm.fileExists(atPath: dbURL.path) { targetSet.insert(dbURL.path) }
                    }
                }
            }

            let prevRunning = runningConversations
            if let liveRunning { runningConversations = liveRunning }
            if prevRunning != runningConversations { stateChanged = true }

            let combinedPaths = targetSet.union(fileMetas.keys.filter {
                let id = URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
                return prevRunning.contains(id) != runningConversations.contains(id)
            })
            var unique: [String: URL] = [:]
            for path in combinedPaths {
                let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                unique[canonical] = URL(fileURLWithPath: existingPaths[canonical] ?? path)
            }
            for (_, file) in unique {
                if fm.fileExists(atPath: file.path) {
                    candidates.append(file)
                } else if fileMetas.removeValue(forKey: file.path) != nil {
                    deletions.insert(file.path)
                    signatureMemo.removeValue(forKey: file.path)
                    stateChanged = true
                }
            }

        case .full:
            var enumerated = false
            let prevTitles = titles
            let prevSubagents = subagents
            let prevSummaryRunning = summaryRunning
            let prevRunning = runningConversations
            var newTitles: [String: String] = [:]
            var newSubagents: [String: SubagentMeta] = [:]
            do {
                var stores: [URL] = []
                if fm.fileExists(atPath: root.path) {
                    stores = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                        .filter { $0.lastPathComponent.hasPrefix("antigravity") }
                        .sorted { $0.lastPathComponent < $1.lastPathComponent }
                }
                var seenCanonical: Set<String> = []
                var currentRunning: Set<String> = []
                var sigParts: [String] = []
                for store in stores {
                    let summary = store.appendingPathComponent("conversation_summaries.db")
                    if let s1 = try? Stamp(summary.path) { sigParts.append(s1.signaturePart) }
                    if let s2 = try? Stamp(summary.path + "-wal") { sigParts.append(s2.signaturePart) }
                    let dir = store.appendingPathComponent("conversations")
                    if fm.fileExists(atPath: dir.path) {
                        let dbFiles = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                            .filter { $0.pathExtension == "db" }
                            .sorted { $0.lastPathComponent < $1.lastPathComponent }
                        for file in dbFiles {
                            let canonical = file.resolvingSymlinksInPath().path
                            if seenCanonical.insert(canonical).inserted {
                                candidates.append(file)
                            }
                        }
                    }
                }
                let nextSumSig = sigParts.joined(separator: "|")
                if nextSumSig != summarySignature || titles.isEmpty {
                    for store in stores {
                        let summary = store.appendingPathComponent("conversation_summaries.db")
                        if fm.fileExists(atPath: summary.path) {
                            do {
                                let res = try readSummaries(summary)
                                currentRunning.formUnion(res.running)
                                for (k, v) in res.titles { newTitles[k] = v }
                                for (k, v) in res.subagents { newSubagents[k] = v }
                            } catch {
                                errors.append("会话摘要 (\(store.lastPathComponent))：\(error.localizedDescription)")
                            }
                        }
                    }
                    summarySignature = nextSumSig
                    if !newTitles.isEmpty { for (k, v) in newTitles { titles[k] = v } }
                    if !newSubagents.isEmpty { for (k, v) in newSubagents { subagents[k] = v } }
                    summaryRunning = currentRunning
                    if titles != prevTitles || subagents != prevSubagents {
                        indexDB.saveAGYSummaries(titles: newTitles, subagents: newSubagents)
                    }
                }
                runningConversations = liveRunning ?? summaryRunning
                enumerated = fm.fileExists(atPath: root.path)
            } catch {
                errors.append(error.localizedDescription)
            }

            if titles != prevTitles || subagents != prevSubagents || summaryRunning != prevSummaryRunning || runningConversations != prevRunning {
                stateChanged = true
            }
            if enumerated {
                let present = Set(candidates.map(\.path))
                for key in fileMetas.keys where !present.contains(key) {
                    fileMetas.removeValue(forKey: key)
                    deletions.insert(key)
                    signatureMemo.removeValue(forKey: key)
                    stateChanged = true
                }
            }
        }

        // Phase 1: Fast lstat signature filtering (single-pass syscall, zero ObjC dicts)
        var toParse: [(url: URL, signature: String, isRunning: Bool)] = []
        toParse.reserveCapacity(candidates.count)
        for file in candidates {
            do {
                let threadID = file.deletingPathExtension().lastPathComponent
                let isRunning = runningConversations.contains(threadID)
                let key = try fingerprint(file, isRunning: isRunning)
                if fileMetas[file.path]?.signature != key {
                    toParse.append((file, key, isRunning))
                }
            } catch {
                errors.append("\(file.lastPathComponent)：\(error.localizedDescription)")
            }
        }

        // Phase 2: Parallel parse across bounded workers when multiple DBs changed
        var upserts: [AGYFileBatch] = []
        if !toParse.isEmpty {
            let total = toParse.count
            let parseLock = NSLock()
            var completed = 0
            let workerCount = total >= 4 ? min(6, max(2, ProcessInfo.processInfo.activeProcessorCount)) : 1
            let activeEmailCopy = activeEmail
            let runningCopy = runningConversations

            func processItem(_ idx: Int) {
                let item = toParse[idx]
                do {
                    let prevEmails = indexDB.loadExistingAGYEmails(for: item.url.path)
                    var batch = try readDatabase(item.url, signature: item.signature, isRunning: item.isRunning)
                    for i in batch.requests.indices {
                        if let existing = prevEmails.requests[batch.requests[i].id] {
                            batch.requests[i].accountEmail = existing
                        } else if let email = activeEmailCopy, item.isRunning || (batch.requests[i].timestamp > 0 && abs(now - batch.requests[i].timestamp) <= 300) {
                            batch.requests[i].accountEmail = email
                        }
                    }
                    for i in batch.turns.indices {
                        if let existing = prevEmails.turns[batch.turns[i].id] {
                            batch.turns[i].accountEmail = existing
                        } else if let email = activeEmailCopy {
                            let stamp = batch.turns[i].ended ?? batch.turns[i].lastActivity
                            if item.isRunning || (stamp > 0 && abs(now - stamp) <= 300) {
                                batch.turns[i].accountEmail = email
                            }
                        }
                    }
                    parseLock.lock()
                    upserts.append(batch)
                    completed += 1
                    let c = completed
                    parseLock.unlock()
                    if let progress, c % 20 == 0 || c == total {
                        progress("正在并行解析 Antigravity 会话 (\(c)/\(total))…")
                    }
                } catch {
                    parseLock.lock()
                    errors.append("\(item.url.lastPathComponent)：\(error.localizedDescription)")
                    completed += 1
                    parseLock.unlock()
                }
            }

            if workerCount > 1 {
                let sem = DispatchSemaphore(value: workerCount)
                let group = DispatchGroup()
                let queue = DispatchQueue(label: "local.antigravity.tps.agy-parse", qos: .utility, attributes: .concurrent)
                for i in 0..<total {
                    sem.wait()
                    group.enter()
                    queue.async {
                        defer { sem.signal(); group.leave() }
                        processItem(i)
                    }
                }
                group.wait()
            } else {
                for i in 0..<total { processItem(i) }
            }
            _ = runningCopy
        }

        // Phase 3: Commit only changed/deleted rows in a single atomic SQLite transaction
        if !upserts.isEmpty || !deletions.isEmpty {
            do {
                try indexDB.applyAGYBatch(upserts: upserts, deletions: deletions, catalog: catalog)
                for b in upserts { fileMetas[b.meta.path] = b.meta }
                stateChanged = true
            } catch {
                errors.append("索引保存：\(error.localizedDescription)")
            }
        }

        if let activeEmail {
            indexDB.tagAGYEmailForRecent(filePaths: [], email: activeEmail, runningIDs: runningConversations, now: now)
        }

        if case .full = scope, candidates.isEmpty && errors.isEmpty {
            errors.append("未找到 Antigravity 会话数据库：\(root.path)")
        }

        if stateChanged { revision &+= 1 }
        let totalInvalid = fileMetas.values.reduce(0) { $0 + $1.invalid }
        return AGYScanResult(
            revision: revision,
            files: fileMetas.count,
            invalid: totalInvalid,
            titles: titles,
            subagents: subagents,
            runningConversations: runningConversations,
            summaryRunning: summaryRunning,
            errors: errors,
            loading: false,
            progress: "本地只读 · 关系型 SQLite 索引 · 并行增量更新",
            changedFiles: upserts.count + deletions.count
        )
    }

    private func refreshMissingSummariesIfNeeded(targetIDs: [String], liveRunning: Set<String>?, fm: FileManager) -> Bool {
        let knownDBIDs = Set(fileMetas.keys.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent })
        let missingLiveIDs = (liveRunning ?? []).subtracting(knownDBIDs)
        let needsSummary = !missingLiveIDs.isEmpty
            || (liveRunning ?? []).contains(where: { titles[$0] == nil && subagents[$0] == nil })
            || targetIDs.contains(where: { titles[$0] == nil && subagents[$0] == nil })
        guard needsSummary, fm.fileExists(atPath: root.path),
              let storeDirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                  .filter({ $0.lastPathComponent.hasPrefix("antigravity") }) else { return false }
        var currentRunning: Set<String> = []
        var newTitles: [String: String] = [:]
        var newSubagents: [String: SubagentMeta] = [:]
        var changed = false
        for store in storeDirs {
            let summary = store.appendingPathComponent("conversation_summaries.db")
            if fm.fileExists(atPath: summary.path), let res = try? readSummaries(summary) {
                currentRunning.formUnion(res.running)
                for (k, v) in res.titles where titles[k] != v { titles[k] = v; newTitles[k] = v; changed = true }
                for (k, v) in res.subagents where subagents[k] != v { subagents[k] = v; newSubagents[k] = v; changed = true }
            }
        }
        if !currentRunning.isEmpty && currentRunning != summaryRunning {
            summaryRunning = currentRunning
            changed = true
        }
        if !newTitles.isEmpty || !newSubagents.isEmpty {
            indexDB.saveAGYSummaries(titles: newTitles, subagents: newSubagents)
        }
        return changed
    }

    private func fingerprint(_ url: URL, isRunning: Bool) throws -> String {
        let path = url.path
        let main = try Stamp(path)
        let wal = try Stamp(path + "-wal")
        if let main, let prior = signatureMemo[path], prior.0 == main, prior.1 == wal, prior.2 == isRunning {
            return prior.3
        }
        var parts: [String] = ["v5", isRunning ? "R1" : "R0"]
        if let main { parts.append(main.signaturePart) }
        if let wal { parts.append(wal.signaturePart) }
        let value = parts.joined(separator: "|")
        if let main { signatureMemo[path] = (main, wal, isRunning, value) }
        return value
    }

    private func openReadOnly(_ url: URL, allowImmutableFallback: Bool = false) throws -> OpaquePointer {
        var db: OpaquePointer?
        let uri = url.absoluteString + "?mode=ro"
        var errCode = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        if errCode == SQLITE_OK, let db {
            sqlite3_busy_timeout(db, 200)
            // SQLite opens lazily; running PRAGMAs also surfaces WAL-without-SHM SQLITE_CANTOPEN here.
            errCode = sqlite3_exec(db, "PRAGMA query_only=1; PRAGMA mmap_size=67108864; PRAGMA cache_size=-8192;", nil, nil, nil)
            if errCode == SQLITE_OK {
                return db
            }
        }
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "数据库无法打开"
        if let db { sqlite3_close(db) }

        // Fallback for closed historical DBs marked with WAL header version 2 and no `-wal` file on disk.
        if allowImmutableFallback, errCode == SQLITE_CANTOPEN, !FileManager.default.fileExists(atPath: url.path + "-wal") {
            var immDB: OpaquePointer?
            let immURI = url.absoluteString + "?mode=ro&immutable=1"
            if sqlite3_open_v2(immURI, &immDB, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let immDB {
                if sqlite3_exec(immDB, "PRAGMA query_only=1; PRAGMA cache_size=-8192;", nil, nil, nil) == SQLITE_OK {
                    return immDB
                }
            }
            if let immDB { sqlite3_close(immDB) }
        }
        throw MonitorError.database(message)
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
        }
        return statement
    }

    private func blobData(_ statement: OpaquePointer, _ column: Int32) -> Data? {
        guard let pointer = sqlite3_column_blob(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count > 0, count <= 2_097_152 else { return nil }
        return Data(bytes: pointer, count: count)
    }

    private func readDatabase(_ url: URL, signature: String, isRunning: Bool) throws -> AGYFileBatch {
        let db = try openReadOnly(url, allowImmutableFallback: !isRunning)
        defer { sqlite3_close(db) }

        let thread = url.deletingPathExtension().lastPathComponent
        let store = url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent

        var steps: [Int: RawStep] = [:]
        var orderedStepIndices: [Int] = []
        var rows: [SpeedRecord] = []
        var coveredPlannerSteps: Set<Int> = []
        var invalid = 0

        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw MonitorError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        // HUGE 20x-40x optimization: never traverse overflow pages for `length(step_payload)`
        // on closed DBs or finished historical steps!
        let stepSQL = isRunning
            ? "SELECT idx, step_type, status, metadata, CASE WHEN status IN (1, 2, 8) THEN length(step_payload) ELSE 0 END FROM steps ORDER BY idx ASC"
            : "SELECT idx, step_type, status, metadata, 0 FROM steps ORDER BY idx ASC"

        do {
            let s = try prepare(db, stepSQL)
            defer { sqlite3_finalize(s) }
            var status = sqlite3_step(s)
            while status == SQLITE_ROW {
                let idx = Int(sqlite3_column_int(s, 0))
                let stepType = Int(sqlite3_column_int(s, 1))
                let stepStatus = Int(sqlite3_column_int(s, 2))
                let payloadBytes = Int(sqlite3_column_int(s, 4))
                let metaData = blobData(s, 3)
                var created: Double?
                var viewable: Double?
                var finished: Double?
                var modelEnum: Int?
                if let metaData {
                    metaData.withUnsafeBytes { rawBuf in
                        guard let base = rawBuf.baseAddress else { return }
                        let msg = ProtoMessage(base, count: metaData.count)
                        created = msg.message(1)?.seconds
                        viewable = msg.message(6)?.seconds
                        finished = msg.message(7)?.seconds ?? msg.message(8)?.seconds ?? msg.message(32)?.seconds
                        modelEnum = msg.integer(11) ?? msg.message(9)?.integer(1)
                    }
                }
                steps[idx] = RawStep(
                    index: idx, type: stepType, status: stepStatus,
                    created: created, viewable: viewable, finished: finished,
                    modelEnum: modelEnum, payloadBytes: payloadBytes, metadataData: metaData
                )
                orderedStepIndices.append(idx)
                status = sqlite3_step(s)
            }
            guard status == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
        }

        do {
            let g = try prepare(db, "SELECT idx, data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx DESC")
            defer { sqlite3_finalize(g) }
            var status = sqlite3_step(g)
            while status == SQLITE_ROW {
                defer { status = sqlite3_step(g) }
                let genIdx = Int(sqlite3_column_int(g, 0))
                guard let data = blobData(g, 1) else {
                    invalid += 1
                    continue
                }
                data.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    let outer = ProtoMessage(base, count: data.count)
                    guard let chat = outer.message(1), let usage = chat.message(4) else {
                        invalid += 1
                        return
                    }
                    let output = usage.integer(3) ?? 0
                    guard output > 0 else { return }

                    let indices = outer.values(2).flatMap { value -> [Int] in
                        switch value {
                        case .integer(let number): return Int(exactly: number).map { [$0] } ?? []
                        case .message(let packed): return packed.packedIntegers ?? []
                        }
                    }
                    let plannerIndices = indices.filter { steps[$0]?.type == 15 }
                    let targetIndices = plannerIndices.isEmpty ? indices : plannerIndices
                    for pIdx in plannerIndices { coveredPlannerSteps.insert(pIdx) }

                    let created = targetIndices.compactMap { steps[$0]?.created }.min()
                    let ended = targetIndices.compactMap { steps[$0]?.finished }.max()
                    let stepEnum = targetIndices.compactMap { steps[$0]?.modelEnum }.first(where: { $0 > 0 })
                        ?? chat.integer(3)
                        ?? usage.integer(1)

                    let rawRequested = outer.message(3)?.string(28)
                    let rawResponse = chat.string(19) ?? chat.string(22)
                    let rawLabel = chat.string(21)
                    let resolved = catalog.learnAndResolve(
                        rawRequested: rawRequested, rawResponse: rawResponse,
                        rawLabel: rawLabel, modelEnum: stepEnum
                    )

                    let ttft = chat.message(11)?.seconds ?? {
                        guard let c = created, let v = targetIndices.compactMap({ steps[$0]?.viewable }).min(), v >= c else { return nil }
                        return v - c
                    }()
                    let stream = chat.message(12)?.seconds ?? {
                        guard let v = targetIndices.compactMap({ steps[$0]?.viewable }).min(), let e = ended, e >= v else { return nil }
                        return e - v
                    }()

                    let sysIn = usage.integer(1) ?? 0
                    let userIn = usage.integer(2) ?? 0
                    let cacheRead = usage.integer(5) ?? 0
                    let reasoning = usage.integer(9) ?? 0
                    let visible = usage.integer(10) ?? max(0, output - reasoning)

                    rows.append(SpeedRecord(
                        id: "\(thread):gen:\(genIdx)", threadID: thread, store: store,
                        model: resolved.requestedEndpoint, responseModel: resolved.responseEndpoint,
                        label: resolved.label, effort: resolved.effort,
                        ended: ended, created: created,
                        output: output, reasoning: reasoning, visible: visible,
                        input: sysIn + userIn, cacheRead: cacheRead,
                        ttft: ttft, stream: stream, stepIndices: indices
                    ))
                }
            }
            guard status == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
            rows.reverse()
        }

        for idx in orderedStepIndices where steps[idx]?.type == 15 && !coveredPlannerSteps.contains(idx) {
            guard let step = steps[idx], let metaData = step.metadataData else { continue }
            metaData.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                let msg = ProtoMessage(base, count: metaData.count)
                guard let usage = msg.message(9) else { return }
                let output = usage.integer(3) ?? 0
                guard output > 0 else { return }
                let stepEnum = step.modelEnum ?? usage.integer(1)
                let resolved = catalog.resolve(rawRequested: nil, rawResponse: nil, rawLabel: nil, modelEnum: stepEnum)
                let ttft: Double? = {
                    guard let c = step.created, let v = step.viewable, v >= c else { return nil }
                    return v - c
                }()
                let stream: Double? = {
                    guard let v = step.viewable, let f = step.finished, f >= v else { return nil }
                    return f - v
                }()
                let reasoning = usage.integer(9) ?? 0
                let visible = usage.integer(10) ?? max(0, output - reasoning)
                rows.append(SpeedRecord(
                    id: "\(thread):step:\(idx)", threadID: thread, store: store,
                    model: resolved.requestedEndpoint, responseModel: resolved.responseEndpoint,
                    label: resolved.label, effort: resolved.effort,
                    ended: step.finished, created: step.created,
                    output: output, reasoning: reasoning, visible: visible,
                    input: (usage.integer(1) ?? 0) + (usage.integer(2) ?? 0),
                    cacheRead: usage.integer(5) ?? 0,
                    ttft: ttft, stream: stream, stepIndices: [idx]
                ))
            }
        }

        let turns = buildTurns(
            thread: thread, store: store, orderedIndices: orderedStepIndices,
            steps: steps, requests: rows, isConversationRunning: isRunning
        )
        return AGYFileBatch(meta: AGYFileMeta(path: url.path, signature: signature, invalid: invalid), requests: rows, turns: turns)
    }

    private func buildTurns(
        thread: String, store: String, orderedIndices: [Int],
        steps: [Int: RawStep], requests: [SpeedRecord], isConversationRunning: Bool
    ) -> [TurnRecord] {
        guard !orderedIndices.isEmpty else { return [] }
        var slices: [[Int]] = []
        var currentSlice: [Int] = []
        for idx in orderedIndices {
            if steps[idx]?.type == 14 {
                if !currentSlice.isEmpty { slices.append(currentSlice) }
                currentSlice = [idx]
            } else {
                currentSlice.append(idx)
            }
        }
        if !currentSlice.isEmpty { slices.append(currentSlice) }

        let latestConversationModel = requests.last
        var turnRecords: [TurnRecord] = []
        for (turnOffset, slice) in slices.enumerated() {
            let isLastSlice = (turnOffset == slices.count - 1)
            let sliceSet = Set(slice)
            let turnRequests = requests.filter { $0.stepIndices.contains(where: { sliceSet.contains($0) }) }
            let sliceSteps = slice.compactMap { steps[$0] }
            guard let startStamp = sliceSteps.compactMap(\.created).min() ?? turnRequests.compactMap(\.created).min() else { continue }

            let activeSteps = sliceSteps.filter { $0.finished == nil && ($0.status == 1 || $0.status == 2 || $0.status == 8) }
            let isTurnActive = isLastSlice && isConversationRunning
            let lastStamp = max(
                sliceSteps.compactMap { $0.finished ?? $0.viewable ?? $0.created }.max() ?? startStamp,
                turnRequests.compactMap { $0.ended ?? $0.created }.max() ?? startStamp
            )

            let totalOutput = turnRequests.reduce(0) { $0 + $1.output }
            let totalReasoning = turnRequests.reduce(0) { $0 + $1.reasoning }
            let totalVisible = turnRequests.reduce(0) { $0 + $1.visible }
            let totalInput = turnRequests.reduce(0) { $0 + $1.input }
            let totalCache = turnRequests.reduce(0) { $0 + $1.cacheRead }
            let modelSecs = turnRequests.reduce(0.0) { $0 + ($1.requestSeconds ?? 0) }
            let toolCount = sliceSteps.filter { $0.type != 14 && $0.type != 15 }.count

            guard totalOutput > 0 || isTurnActive else { continue }

            let stepEnum = sliceSteps.compactMap(\.modelEnum).last(where: { $0 > 0 })
            let fallbackResolved = catalog.resolve(rawRequested: nil, rawResponse: nil, rawLabel: nil, modelEnum: stepEnum)
            let label = turnRequests.last?.label ?? (stepEnum != nil ? fallbackResolved.label : (latestConversationModel?.label ?? "模型待结算"))
            let endpoint = turnRequests.last?.model ?? (stepEnum != nil ? fallbackResolved.requestedEndpoint : (latestConversationModel?.model ?? "pending"))
            let effort = turnRequests.last?.effort ?? (stepEnum != nil ? fallbackResolved.effort : (latestConversationModel?.effort ?? "—"))
            let turnMismatchCount = turnRequests.filter(\.isModelMismatch).count
            let turnResponseModel = turnRequests.last(where: \.isModelMismatch)?.responseModel ?? turnRequests.compactMap(\.responseModel).last

            var activeDescription: String?
            var streamingBytes = 0
            if isTurnActive {
                if let genStep = activeSteps.last(where: { $0.type == 15 }) {
                    streamingBytes = genStep.payloadBytes
                    if genStep.status == 8 || genStep.payloadBytes > 400 {
                        let kb = Double(genStep.payloadBytes) / 1024.0
                        activeDescription = String(format: "模型流式生成中 (Step #%d · 已接收 %.1f KB)", genStep.index, kb)
                    } else {
                        activeDescription = "模型思考或等待首字响应 (Step #\(genStep.index))"
                    }
                } else if let toolStep = activeSteps.last {
                    activeDescription = "工具执行中 (Step #\(toolStep.index)) · 已完成 \(turnRequests.count) 次模型调用"
                } else {
                    activeDescription = "会话运行中 · 已完成 \(turnRequests.count) 次模型调用"
                }
            }

            turnRecords.append(TurnRecord(
                id: "\(thread):turn:\(slice.first ?? turnOffset)", threadID: thread, store: store,
                model: endpoint, responseModel: turnResponseModel, mismatchCount: turnMismatchCount,
                label: label, effort: effort, started: startStamp, ended: isTurnActive ? nil : lastStamp,
                lastActivity: lastStamp, output: totalOutput, reasoning: totalReasoning, visible: totalVisible,
                input: totalInput, cacheRead: totalCache, requests: turnRequests.count, toolSteps: toolCount,
                modelSeconds: modelSecs, ttft: turnRequests.first?.ttft,
                status: isTurnActive ? "进行中" : "已完成", activeState: activeDescription, streamingBytes: streamingBytes
            ))
        }
        return turnRecords
    }

    private func readSummaries(_ url: URL) throws -> (running: Set<String>, titles: [String: String], subagents: [String: SubagentMeta]) {
        let db = try openReadOnly(url)
        defer { sqlite3_close(db) }
        var columns: Set<String> = []
        if let info = try? prepare(db, "PRAGMA table_info(conversation_summaries)") {
            defer { sqlite3_finalize(info) }
            while sqlite3_step(info) == SQLITE_ROW {
                if let colPtr = sqlite3_column_text(info, 1) { columns.insert(String(cString: colPtr)) }
            }
        }
        let hasSubagentCols = columns.contains("agent_name")
            && columns.contains("parent_conversation_id")
            && columns.contains("nesting_depth")
        let sql = hasSubagentCols
            ? "SELECT conversation_id, title, status, agent_name, parent_conversation_id, nesting_depth FROM conversation_summaries"
            : "SELECT conversation_id, title, status FROM conversation_summaries"
        let s = try prepare(db, sql)
        defer { sqlite3_finalize(s) }
        var running: Set<String> = []
        var outTitles: [String: String] = [:]
        var outSubagents: [String: SubagentMeta] = [:]
        var status = sqlite3_step(s)
        while status == SQLITE_ROW {
            defer { status = sqlite3_step(s) }
            guard let idPtr = sqlite3_column_text(s, 0) else { continue }
            let cid = String(cString: idPtr)
            if let namePtr = sqlite3_column_text(s, 1) {
                let title = String(cString: namePtr)
                if !title.isEmpty { outTitles[cid] = title }
            }
            if let statusPtr = sqlite3_column_text(s, 2), String(cString: statusPtr) == "CASCADE_RUN_STATUS_RUNNING" {
                running.insert(cid)
            }
            if hasSubagentCols {
                let agentName = sqlite3_column_text(s, 3).map { String(cString: $0) } ?? ""
                let parentID = sqlite3_column_text(s, 4).map { String(cString: $0) } ?? ""
                let depth = Int(sqlite3_column_int(s, 5))
                if !parentID.isEmpty || depth > 0 || !agentName.isEmpty {
                    outSubagents[cid] = SubagentMeta(agentName: agentName, parentID: parentID, depth: depth)
                }
            }
        }
        guard status == SQLITE_DONE else { throw MonitorError.database(String(cString: sqlite3_errmsg(db))) }
        return (running, outTitles, outSubagents)
    }
}
