import Foundation
import SQLite3
import Darwin
import TPSCore

private struct CodexUnifiedFileCursor: Codable {
    var offset = 0
    var size = 0
    var inode: UInt64 = 0
    var modified: Double = 0
    var threadID = ""
    var model = "未知"
    var effort = ""
    var turnID = ""
    var turnStart: Double?
    var boundary: Double?
    var firstOutput: Double?
    var lastOutput: Double?
    var lastItemID = ""
    var totalOutput = 0
    var totalInput = 0
    var totalReasoning = 0
    var lastUsageAt: Double?
    var lastRecordID: String?
    var awaitingRecordedSnapshot = false
    var recordedUsage: [Int] = []
    var usageItem = ""
    var usageLastTotals: [Int]?
    var usageModern: [Int]?
}

public struct CodexScanResult: Equatable {
    public var revision: Int
    public var files: Int
    public var compressedFiles: Int
    public var skipped: Int
    public var titles: [String: String]
    public var errors: [String]
    public var loading: Bool
    public var progress: String
    public var changedFiles: Int

    public init(
        revision: Int = 0,
        files: Int = 0,
        compressedFiles: Int = 0,
        skipped: Int = 0,
        titles: [String: String] = [:],
        errors: [String] = [],
        loading: Bool = false,
        progress: String = "",
        changedFiles: Int = 0
    ) {
        self.revision = revision
        self.files = files
        self.compressedFiles = compressedFiles
        self.skipped = skipped
        self.titles = titles
        self.errors = errors
        self.loading = loading
        self.progress = progress
        self.changedFiles = changedFiles
    }
}

/// High-performance single-pass streaming Codex collector backed by relational `IndexDatabase`.
/// Eliminates NSRegularExpression & String decoding on skipped lines (zero-allocation byte scanner),
/// uses Hinnant O(1) UTF-8 ISO-8601 timestamp parsing, streams `.jsonl.zst` line-by-line,
/// and parses multiple modified files in parallel across worker threads.
public final class CodexUnifiedCollector: TelemetryEngine {
    public let engineID = "codex"
    public let displayName = "Codex"
    public var rootURL: URL { root }

    public let root: URL
    public let indexDB: IndexDatabase

    public func stats(filter: QueryFilter, matchedThreadIDs: [String]?) -> CodexAggregateStats {
        indexDB.fetchCodexStats(filter: filter, matchedThreadIDs: matchedThreadIDs)
    }

    public func latest() -> CodexSpeedRecord? {
        indexDB.fetchCodexLatest()
    }

    public func healthReport() -> ProtocolHealthReport {
        indexDB.codexHealthReport(skipped: skipped)
    }

    private var fileMetas: [String: CodexFileMeta]
    private var titles: [String: String]
    private var knownFiles: Set<String>
    private var titleSignature = ""
    private var skipped = 0
    private var revision = 0

    public init(root: URL, indexDB: IndexDatabase) {
        self.root = root.resolvingSymlinksInPath()
        self.indexDB = indexDB
        if indexDB.readMetaValue("codex_root_path") != self.root.path {
            try? indexDB.resetCodexData(newRoot: self.root.path)
            self.fileMetas = [:]
            self.titles = [:]
            self.knownFiles = []
        } else {
            self.fileMetas = indexDB.loadCodexFileMetas()
            self.titles = indexDB.loadCodexTitles()
            self.knownFiles = Set(self.fileMetas.keys)
        }
    }

    public convenience init(root: URL, cacheURL: URL) throws {
        let db = try IndexDatabase(url: cacheURL)
        self.init(root: root, indexDB: db)
    }

    public static func isLog(_ path: String) -> Bool {
        path.hasSuffix(".jsonl") || path.hasSuffix(".jsonl.zst")
    }

    private func fileStat(_ path: String) -> (size: Int, inode: UInt64, modified: Double)? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let mod = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000
        return (Int(st.st_size), UInt64(st.st_ino), mod)
    }

    public func scan(scope: ScanScope = .full, progress: ((String) -> Void)? = nil) -> CodexScanResult {
        let fm = FileManager.default
        var errors: [String] = []
        var filesToCheck: [URL] = []
        var deletions: Set<String> = []
        var stateChanged = false

        switch scope {
        case .recompute:
            break

        case .targeted(let changedPaths):
            if !changedPaths.isEmpty {
                let allValidTarget = changedPaths.allSatisfy {
                    Self.isLog($0) || URL(fileURLWithPath: $0).lastPathComponent.hasPrefix("state_5.sqlite")
                }
                if allValidTarget {
                    for changed in changedPaths where Self.isLog(changed) {
                        let path = URL(fileURLWithPath: changed).resolvingSymlinksInPath().path
                        if fileStat(path) != nil {
                            knownFiles.insert(path)
                            filesToCheck.append(URL(fileURLWithPath: path))
                        } else {
                            knownFiles.remove(path)
                            if fileMetas.removeValue(forKey: path) != nil {
                                deletions.insert(path)
                                stateChanged = true
                            }
                        }
                    }
                } else {
                    filesToCheck = enumerateAllLogs(fm: fm, errors: &errors, deletions: &deletions, stateChanged: &stateChanged)
                }
            }

        case .full:
            filesToCheck = enumerateAllLogs(fm: fm, errors: &errors, deletions: &deletions, stateChanged: &stateChanged)
            if knownFiles.isEmpty {
                errors.append("没有找到 Codex 会话日志：\(root.path)")
            }
        }

        // Phase 1: Fast lstat filter — skip unchanged files without opening or decoding cursor
        var toRead: [(url: URL, size: Int, inode: UInt64, modified: Double, priorMeta: CodexFileMeta?)] = []
        toRead.reserveCapacity(filesToCheck.count)
        for url in filesToCheck {
            guard let st = fileStat(url.path) else { continue }
            if let existing = fileMetas[url.path],
               existing.size == st.size,
               existing.inode == st.inode,
               abs(existing.modified - st.modified) < 0.000_001 {
                continue
            }
            toRead.append((url, st.size, st.inode, st.modified, fileMetas[url.path]))
        }

        // Phase 2: Parallel parse across bounded worker threads
        var upserts: [CodexFileBatch] = []
        var totalSkipped = 0
        if !toRead.isEmpty {
            let total = toRead.count
            let lock = NSLock()
            var completed = 0
            let workerCount = total >= 4 ? min(6, max(2, ProcessInfo.processInfo.activeProcessorCount)) : 1

            func parseOne(_ idx: Int) {
                let item = toRead[idx]
                do {
                    let (batch, localSkipped) = try Self.parseFile(
                        url: item.url,
                        size: item.size,
                        inode: item.inode,
                        modified: item.modified,
                        priorMeta: item.priorMeta,
                        indexDB: self.indexDB
                    )
                    lock.lock()
                    upserts.append(batch)
                    totalSkipped += localSkipped
                    completed += 1
                    let c = completed
                    lock.unlock()
                    if let progress, c % 15 == 0 || c == total {
                        progress("正在并行流式解析 Codex 日志 (\(c)/\(total))…")
                    }
                } catch {
                    lock.lock()
                    errors.append("\(item.url.lastPathComponent)：\(error.localizedDescription)")
                    completed += 1
                    lock.unlock()
                }
            }

            if workerCount > 1 {
                let sem = DispatchSemaphore(value: workerCount)
                let group = DispatchGroup()
                let queue = DispatchQueue(label: "local.codex.tps.parse", qos: .utility, attributes: .concurrent)
                for i in 0..<total {
                    sem.wait()
                    group.enter()
                    queue.async {
                        defer { sem.signal(); group.leave() }
                        parseOne(i)
                    }
                }
                group.wait()
            } else {
                for i in 0..<total { parseOne(i) }
            }
        }
        skipped += totalSkipped

        // Phase 3: Batch write changed rows into relational SQLite in one transaction
        if !upserts.isEmpty || !deletions.isEmpty {
            do {
                try indexDB.applyCodexBatch(upserts: upserts, deletions: deletions)
                for b in upserts { fileMetas[b.meta.path] = b.meta }
                stateChanged = true
            } catch {
                errors.append("Codex 索引保存失败：\(error.localizedDescription)")
            }
        }

        if readTitles() {
            stateChanged = true
        }

        if stateChanged { revision &+= 1 }
        let compressed = knownFiles.filter { $0.hasSuffix(".zst") }.count
        return CodexScanResult(
            revision: revision,
            files: knownFiles.count,
            compressedFiles: compressed,
            skipped: skipped,
            titles: titles,
            errors: errors,
            loading: false,
            progress: "Codex 零拷贝流式扫描 · \(knownFiles.count) 个日志文件",
            changedFiles: upserts.count + deletions.count
        )
    }

    private func enumerateAllLogs(
        fm: FileManager,
        errors: inout [String],
        deletions: inout Set<String>,
        stateChanged: inout Bool
    ) -> [URL] {
        var found: [URL] = []
        var enumErrors: [String] = []
        for name in ["sessions", "archived_sessions"] {
            let dir = root.appendingPathComponent(name)
            guard fm.fileExists(atPath: dir.path) else { continue }
            if let it = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles],
                errorHandler: { url, error in
                    enumErrors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                    return true
                }
            ) {
                for case let url as URL in it where Self.isLog(url.path) {
                    found.append(url.resolvingSymlinksInPath())
                }
            }
        }
        errors.append(contentsOf: enumErrors)
        knownFiles = Set(found.map(\.path))
        for stale in fileMetas.keys where !knownFiles.contains(stale) {
            fileMetas.removeValue(forKey: stale)
            deletions.insert(stale)
            stateChanged = true
        }
        return found
    }

    private static func parseFile(
        url: URL,
        size: Int,
        inode: UInt64,
        modified: Double,
        priorMeta: CodexFileMeta?,
        indexDB: IndexDatabase
    ) throws -> (CodexFileBatch, Int) {
        let compressed = url.path.hasSuffix(".zst")
        var cursor: CodexUnifiedFileCursor
        var wasReset = false

        if compressed {
            cursor = CodexUnifiedFileCursor()
            wasReset = true
        } else if let priorMeta,
                  priorMeta.inode == inode,
                  size >= priorMeta.offset,
                  !(size == priorMeta.size && abs(modified - priorMeta.modified) >= 0.000_001),
                  let saved = try? JSONDecoder().decode(CodexUnifiedFileCursor.self, from: priorMeta.cursorData) {
            cursor = saved
        } else {
            cursor = CodexUnifiedFileCursor()
            wasReset = true
        }

        var reqMap: [String: CodexSpeedRecord] = [:]
        var turnMap: [String: CodexTurnRecord] = [:]
        var usageMap: [String: UsageRecord] = [:]
        var localSkipped = 0

        if !wasReset && !cursor.turnID.isEmpty, let activeTurn = indexDB.fetchCodexTurn(id: cursor.turnID) {
            turnMap[activeTurn.id] = activeTurn
        }

        if compressed {
            try readZstd(url) { line in
                consumeLine(line, cursor: &cursor, requests: &reqMap, turns: &turnMap, usage: &usageMap, skipped: &localSkipped)
            }
        } else if !wasReset && cursor.offset > 0 && size > cursor.offset {
            // Zero-overhead tail read via POSIX `pread()`: reads ONLY newly appended bytes!
            let fd = Darwin.open(url.path, O_RDONLY)
            guard fd >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            defer { Darwin.close(fd) }
            let deltaCount = size - cursor.offset
            let tailBuf = UnsafeMutableRawPointer.allocate(byteCount: deltaCount, alignment: 1)
            defer { tailBuf.deallocate() }
            var totalRead = 0
            while totalRead < deltaCount {
                let n = pread(fd, tailBuf.advanced(by: totalRead), deltaCount - totalRead, off_t(cursor.offset + totalRead))
                if n > 0 { totalRead += n }
                else if n < 0 && errno == EINTR { continue }
                else { break }
            }
            if totalRead > 0 {
                var pos = 0
                while pos < totalRead, let newline = memchr(tailBuf.advanced(by: pos), 10, totalRead - pos) {
                    let end = tailBuf.distance(to: newline)
                    let line = UnsafeRawBufferPointer(start: tailBuf.advanced(by: pos), count: end - pos)
                    consumeLine(line, cursor: &cursor, requests: &reqMap, turns: &turnMap, usage: &usageMap, skipped: &localSkipped)
                    pos = end + 1
                }
                cursor.offset += pos
            }
        } else {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                guard let base = bytes.baseAddress else { return }
                var pos = cursor.offset
                while pos < bytes.count, let newline = memchr(base.advanced(by: pos), 10, bytes.count - pos) {
                    let end = base.distance(to: newline)
                    let line = UnsafeRawBufferPointer(start: base.advanced(by: pos), count: end - pos)
                    consumeLine(line, cursor: &cursor, requests: &reqMap, turns: &turnMap, usage: &usageMap, skipped: &localSkipped)
                    pos = end + 1
                    cursor.offset = pos
                }
            }
        }

        cursor.size = size
        cursor.modified = modified
        cursor.inode = inode
        if compressed { cursor.offset = 0 }
        let encodedCursor = (try? JSONEncoder().encode(cursor)) ?? Data()
        let realMeta = CodexFileMeta(
            path: url.path,
            offset: cursor.offset,
            size: size,
            inode: inode,
            modified: modified,
            cursorData: encodedCursor
        )
        return (
            CodexFileBatch(
                meta: realMeta,
                replaceExistingRows: wasReset || compressed,
                requests: Array(reqMap.values),
                turns: Array(turnMap.values),
                usageRecords: Array(usageMap.values)
            ),
            localSkipped
        )
    }

    private static func consumeLine(
        _ bytes: UnsafeRawBufferPointer,
        cursor c: inout CodexUnifiedFileCursor,
        requests: inout [String: CodexSpeedRecord],
        turns: inout [String: CodexTurnRecord],
        usage: inout [String: UsageRecord],
        skipped: inout Int
    ) {
        let headerLen = min(600, bytes.count)
        guard let base = bytes.baseAddress else { return }
        let header = UnsafeRawBufferPointer(start: base, count: headerLen)

        // Zero-allocation byte-level `"type"` match (replaces NSRegularExpression + String alloc)
        guard let kindRange = JSONByteScanner.rawValueRange(in: header, key: "\"type\"") else { return }

        if JSONByteScanner.equals(header, range: kindRange, "response_item") {
            consumeResponseHeader(header, cursor: &c)
            return
        }

        let isSessionMeta = JSONByteScanner.equals(header, range: kindRange, "session_meta")
        let isTurnContext = !isSessionMeta && JSONByteScanner.equals(header, range: kindRange, "turn_context")
        let isTokenUsageRecord = !isSessionMeta && !isTurnContext && JSONByteScanner.equals(header, range: kindRange, "token_usage_record")
        let isEventMsg = !isSessionMeta && !isTurnContext && !isTokenUsageRecord && JSONByteScanner.equals(header, range: kindRange, "event_msg")
        guard isSessionMeta || isTurnContext || isTokenUsageRecord || isEventMsg else { return }

        if isEventMsg {
            let relevant = JSONByteScanner.contains(header, needle: "token_count")
                || JSONByteScanner.contains(header, needle: "task_started")
                || JSONByteScanner.contains(header, needle: "task_complete")
                || JSONByteScanner.contains(header, needle: "turn_aborted")
                || JSONByteScanner.contains(header, needle: "item_completed")
            if !relevant { return }
            if JSONByteScanner.contains(header, needle: "item_completed")
                && !JSONByteScanner.contains(header, needle: "AgentMessage")
                && !JSONByteScanner.contains(header, needle: "Reasoning") {
                return
            }
        }

        let kind = isSessionMeta ? "session_meta"
            : isTurnContext ? "turn_context"
            : isTokenUsageRecord ? "token_usage_record" : "event_msg"

        let lineData = Data(bytes)
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else {
            skipped += 1
            return
        }
        consumeEvent(obj: obj, payload: payload, kind: kind, cursor: &c, requests: &requests, turns: &turns, usageMap: &usage)
    }

    private static func consumeResponseHeader(_ header: UnsafeRawBufferPointer, cursor c: inout CodexUnifiedFileCursor) {
        let isAssistant = JSONByteScanner.contains(header, needle: "\"assistant\"")
        let isGenerated = isAssistant
            || JSONByteScanner.contains(header, needle: "\"reasoning\"")
            || JSONByteScanner.contains(header, needle: "\"function_call\"")
            || JSONByteScanner.contains(header, needle: "\"custom_tool_call\"")
        if isGenerated {
            c.usageItem = JSONByteScanner.stringValue(in: header, key: "\"id\"") ?? "~"
        }

        guard let tsRange = JSONByteScanner.rawValueRange(in: header, key: "\"timestamp\""),
              let base = header.baseAddress else { return }
        let tsBuf = UnsafeRawBufferPointer(start: base.advanced(by: tsRange.lowerBound), count: tsRange.count)
        guard let t = DateFormatterCache.parseISO8601UTF8(tsBuf) else { return }

        if JSONByteScanner.contains(header, needle: "custom_tool_call_output")
            || JSONByteScanner.contains(header, needle: "function_call_output") {
            c.boundary = t
            return
        }
        let isMessage = JSONByteScanner.contains(header, needle: "\"role\":\"assistant\"")
            || JSONByteScanner.contains(header, needle: "\"role\": \"assistant\"")
        let isOutput = JSONByteScanner.contains(header, needle: "custom_tool_call")
            || JSONByteScanner.contains(header, needle: "function_call")
            || JSONByteScanner.contains(header, needle: "\"type\":\"reasoning\"")
            || JSONByteScanner.contains(header, needle: "\"type\": \"reasoning\"")
            || isMessage
        if isOutput {
            c.lastOutput = t
            if let id = JSONByteScanner.stringValue(in: header, key: "\"id\"") {
                c.lastItemID = id
            }
        }
    }

    private static func consumeEvent(
        obj: [String: Any],
        payload p: [String: Any],
        kind: String,
        cursor c: inout CodexUnifiedFileCursor,
        requests: inout [String: CodexSpeedRecord],
        turns: inout [String: CodexTurnRecord],
        usageMap: inout [String: UsageRecord]
    ) {
        if kind == "session_meta" {
            c.threadID = p["id"] as? String ?? c.threadID
            return
        }
        if kind == "turn_context" {
            c.model = p["model"] as? String ?? c.model
            c.effort = p["effort"] as? String ?? p["reasoning_effort"] as? String ?? c.effort
            if let mode = p["collaboration_mode"] as? [String: Any],
               let settings = mode["settings"] as? [String: Any],
               let effort = settings["reasoning_effort"] as? String {
                c.effort = effort
            }
            c.turnID = p["turn_id"] as? String ?? c.turnID
            if var turn = turns[c.turnID] {
                turn.model = c.model
                turn.effort = c.effort
                turns[c.turnID] = turn
            }
            return
        }

        guard let t = DateFormatterCache.shared.parseISO8601(obj["timestamp"] as? String) else { return }

        if kind == "token_usage_record" {
            guard let u = p["usage"] as? [String: Any] else { return }
            let thread = (p["thread_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? c.threadID
            c.threadID = thread
            c.turnID = p["turn_id"] as? String ?? c.turnID
            let id = p["response_id"] as? String ?? "request:\(thread):\(t)"

            addSpeedUsage(u, at: t, id: id, source: "响应 token 记录", cursor: &c, requests: &requests, turns: &turns)
            c.awaitingRecordedSnapshot = true
            c.recordedUsage = [intVal(u, "output_tokens"), intVal(u, "input_tokens"), intVal(u, "reasoning_output_tokens")]

            addTokenUsage(u, id: id, time: t, thread: thread, cursor: &c, usageMap: &usageMap)
            c.usageModern = usageTuple(u)
            c.usageItem = ""
            return
        }

        guard let event = p["type"] as? String else { return }
        switch event {
        case "task_started":
            c.usageItem = ""
            c.turnID = p["turn_id"] as? String ?? "turn:\(c.threadID):\(t)"
            c.turnStart = t
            c.boundary = t
            c.firstOutput = nil
            c.lastOutput = nil
            c.lastItemID = ""
            if turns[c.turnID] == nil {
                turns[c.turnID] = CodexTurnRecord(id: c.turnID, threadID: c.threadID, model: c.model, effort: c.effort, started: t, lastActivity: t)
            }

        case "item_completed":
            guard let item = p["item"] as? [String: Any],
                  let type = item["type"] as? String,
                  ["AgentMessage", "Reasoning"].contains(type) else { return }
            if let start = (p["started_at_ms"] as? NSNumber)?.doubleValue, start > 0 {
                c.firstOutput = min(c.firstOutput ?? start / 1000, start / 1000)
            }
            c.lastOutput = (p["completed_at_ms"] as? NSNumber).map { $0.doubleValue / 1000 } ?? t
            c.lastItemID = item["id"] as? String ?? c.lastItemID
            if var turn = turns[c.turnID] {
                turn.lastActivity = t
                turns[c.turnID] = turn
            }

        case "token_count":
            guard let info = p["info"] as? [String: Any],
                  let total = info["total_token_usage"] as? [String: Any] else { return }
            let last = info["last_token_usage"] as? [String: Any]

            let uTotals = usageTuple(total)
            let prevUTotals = c.usageLastTotals
            c.usageLastTotals = uTotals
            if let modern = c.usageModern, last == nil || usageTuple(last!) == modern {
                c.usageModern = nil
                c.usageItem = ""
            } else if uTotals != prevUTotals, !c.usageItem.isEmpty {
                let uPayload: [String: Any] = last ?? [
                    "input_tokens": max(0, uTotals[0] - (prevUTotals?[0] ?? 0)),
                    "cached_input_tokens": max(0, uTotals[1] - (prevUTotals?[1] ?? 0)),
                    "output_tokens": max(0, uTotals[2] - (prevUTotals?[2] ?? 0))
                ]
                let uID = c.usageItem == "~" ? "legacy:\(c.threadID):\(uTotals)" : "legacy:\(c.usageItem):\(uTotals)"
                addTokenUsage(uPayload, id: uID, time: t, thread: c.threadID, cursor: &c, usageMap: &usageMap)
                c.usageItem = ""
                c.usageModern = nil
            }

            let out = intVal(total, "output_tokens")
            let input = intVal(total, "input_tokens")
            let reason = intVal(total, "reasoning_output_tokens")
            let reportedUsage = last.map { [intVal($0, "output_tokens"), intVal($0, "input_tokens"), intVal($0, "reasoning_output_tokens")] }
            if c.awaitingRecordedSnapshot && (reportedUsage == nil || reportedUsage == c.recordedUsage) {
                setTotals(total, cursor: &c)
                c.awaitingRecordedSnapshot = false
                return
            }
            if out == c.totalOutput && input == c.totalInput { return }
            c.awaitingRecordedSnapshot = false
            if c.lastOutput == nil {
                setTotals(total, cursor: &c)
                return
            }
            let speedPayload: [String: Any] = last ?? [
                "output_tokens": max(0, out - c.totalOutput),
                "input_tokens": max(0, input - c.totalInput),
                "reasoning_output_tokens": max(0, reason - c.totalReasoning)
            ]
            let sID = c.lastItemID.isEmpty ? "legacy:\(c.threadID):\(t)" : "legacy:\(c.lastItemID):\(out)"
            addSpeedUsage(speedPayload, at: t, id: sID, source: last == nil ? "累计 token 差值" : "最近请求 token 记录", cursor: &c, requests: &requests, turns: &turns)
            setTotals(total, cursor: &c)

        case "task_complete", "turn_aborted":
            let id = p["turn_id"] as? String ?? c.turnID
            if var turn = turns[id] {
                turn.ended = t
                turn.duration = (p["duration_ms"] as? NSNumber).map { $0.doubleValue / 1000 } ?? (t - turn.started)
                turn.ttft = (p["time_to_first_token_ms"] as? NSNumber).map { $0.doubleValue / 1000 }
                turn.lastActivity = t
                turn.status = event == "task_complete" ? "已完成" : "已中止"
                turns[id] = turn
            }
            c.turnID = ""
            c.turnStart = nil
            c.firstOutput = nil
            c.lastOutput = nil

        default:
            break
        }
    }

    @inline(__always)
    private static func intVal(_ usage: [String: Any], _ key: String) -> Int {
        max(0, (usage[key] as? NSNumber)?.intValue ?? 0)
    }

    private static func usageTuple(_ usage: [String: Any]) -> [Int] {
        ["input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens"].map { intVal(usage, $0) }
    }

    private static func setTotals(_ total: [String: Any], cursor c: inout CodexUnifiedFileCursor) {
        c.totalOutput = intVal(total, "output_tokens")
        c.totalInput = intVal(total, "input_tokens")
        c.totalReasoning = intVal(total, "reasoning_output_tokens")
    }

    private static func addTokenUsage(
        _ u: [String: Any], id: String, time: Double, thread: String,
        cursor c: inout CodexUnifiedFileCursor, usageMap: inout [String: UsageRecord]
    ) {
        let tokens = usageTuple(u)
        guard tokens[0] + tokens[2] > 0 else { return }
        usageMap[id] = UsageRecord(id: id, timestamp: time, model: c.model, thread: thread, input: tokens[0], cached: min(tokens[0], tokens[1]), output: tokens[2])
    }

    private static func addSpeedUsage(
        _ u: [String: Any], at t: Double, id: String, source: String,
        cursor c: inout CodexUnifiedFileCursor,
        requests: inout [String: CodexSpeedRecord],
        turns: inout [String: CodexTurnRecord]
    ) {
        let output = intVal(u, "output_tokens")
        let end = c.lastOutput
        let start = c.firstOutput
        let validSpan = start != nil && end != nil && end! > start! && end! <= t + 0.01
        let boundary = [c.boundary, c.lastUsageAt, c.turnStart].compactMap { $0 }.filter { $0 <= (start ?? t) }.max()
        if output > 0 && requests[id] == nil {
            requests[id] = CodexSpeedRecord(
                id: id, threadID: c.threadID, turnID: c.turnID, model: c.model, effort: c.effort,
                ended: t, output: output, reasoning: intVal(u, "reasoning_output_tokens"),
                input: intVal(u, "input_tokens"), generationStart: validSpan ? start : nil,
                generationEnd: validSpan ? end : nil, requestStart: boundary, source: source
            )
            if var turn = turns[c.turnID] {
                turn.output += output
                turn.reasoning += intVal(u, "reasoning_output_tokens")
                turn.requests += 1
                turn.lastActivity = t
                turns[c.turnID] = turn
            }
        }
        c.lastUsageAt = t
        c.lastRecordID = id
        c.firstOutput = nil
        c.lastOutput = nil
        c.lastItemID = ""
    }

    private func readTitles() -> Bool {
        let dbURL = root.appendingPathComponent("state_5.sqlite")
        let signature = [dbURL.path, dbURL.path + "-wal"].compactMap { path -> String? in
            guard let st = fileStat(path) else { return nil }
            return "\(st.inode):\(st.size):\(st.modified)"
        }.joined(separator: "|")
        guard signature != titleSignature else { return false }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return false
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, title FROM threads", -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        var nextTitles: [String: String] = [:]
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            defer { step = sqlite3_step(statement) }
            if let id = sqlite3_column_text(statement, 0), let title = sqlite3_column_text(statement, 1) {
                nextTitles[String(cString: id)] = String(cString: title)
            }
        }
        if step == SQLITE_DONE {
            let changed = nextTitles != titles
            titles = nextTitles
            titleSignature = signature
            if changed { indexDB.saveCodexTitles(nextTitles) }
            return changed
        }
        return false
    }
}
