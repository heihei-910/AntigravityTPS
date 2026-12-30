import XCTest
import SQLite3
@testable import TPSCore
@testable import TPSCollectors

final class TPSTests: XCTestCase {

    // MARK: - ProtoMessage

    func testProtoMessageDecodeAndMalformedSafety() {
        func varintBytes(_ value: UInt64) -> [UInt8] {
            var v = value
            var out: [UInt8] = []
            repeat {
                var b = UInt8(v & 0x7f)
                v >>= 7
                if v != 0 { b |= 0x80 }
                out.append(b)
            } while v != 0
            return out
        }
        func tag(_ field: UInt64, _ wire: UInt64) -> [UInt8] { varintBytes((field << 3) | wire) }
        func lenDelim(_ field: UInt64, _ payload: [UInt8]) -> [UInt8] { tag(field, 2) + varintBytes(UInt64(payload.count)) + payload }

        var payload: [UInt8] = []
        payload += tag(1, 0) + varintBytes(150)
        payload += lenDelim(2, Array("gemini-3.8-flash-n".utf8))
        payload += lenDelim(3, varintBytes(1) + varintBytes(2) + varintBytes(15))
        let tsBody = tag(1, 0) + varintBytes(1_700_000_000) + tag(2, 0) + varintBytes(500_000_000)
        payload += lenDelim(4, tsBody)

        payload.withUnsafeBytes { raw in
            let msg = ProtoMessage(raw.baseAddress!, count: raw.count)
            XCTAssertEqual(msg.integer(1), 150)
            XCTAssertEqual(msg.string(2), "gemini-3.8-flash-n")
            XCTAssertEqual(msg.message(3)?.packedIntegers, [1, 2, 15])
            XCTAssertEqual(msg.message(4)?.seconds, 1_700_000_000.5)
        }

        let broken: [UInt8] = [0x12, 0x7f, 0x41]
        broken.withUnsafeBytes { raw in
            let msg = ProtoMessage(raw.baseAddress!, count: raw.count)
            XCTAssertNil(msg.string(2))
        }
    }

    // MARK: - JSONByteScanner

    func testJSONByteScannerZeroAllocMatching() {
        let sample = #"{"timestamp": "2026-12-30T01:02:03.456Z", "type" : "response_item", "id":"abc\"123"}"#
        sample.utf8.withContiguousStorageIfAvailable { buf in
            let raw = UnsafeRawBufferPointer(buf)
            let typeRange = JSONByteScanner.rawValueRange(in: raw, key: "\"type\"")
            XCTAssertNotNil(typeRange)
            XCTAssertTrue(JSONByteScanner.equals(raw, range: typeRange!, "response_item"))
            XCTAssertFalse(JSONByteScanner.equals(raw, range: typeRange!, "event_msg"))
            XCTAssertEqual(JSONByteScanner.stringValue(in: raw, key: "\"id\""), #"abc\"123"#)
            let tsRange = JSONByteScanner.rawValueRange(in: raw, key: "\"timestamp\"")!
            let tsSlice = UnsafeRawBufferPointer(start: raw.baseAddress!.advanced(by: tsRange.lowerBound), count: tsRange.count)
            let parsed = DateFormatterCache.parseISO8601UTF8(tsSlice)!
            let ref = ISO8601DateFormatter()
            ref.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            XCTAssertEqual(parsed, ref.date(from: "2026-12-30T01:02:03.456Z")!.timeIntervalSince1970, accuracy: 0.001)
        }
    }

    // MARK: - Fast DateFormatting parity

    func testFastDateFormattingMatchesFoundation() {
        let stamps: [Double] = [1_700_000_000, 1_709_251_199, 1_798_606_216, 1_609_459_200] // includes leap year 2024-02-29
        for zoneID in ["UTC", "Asia/Shanghai"] {
            let zone = TimeZone(identifier: zoneID)!
            for fmt in ["MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "HH:mm:ss", "HH:mm", "MM-dd HH:mm"] {
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                df.timeZone = zone
                df.dateFormat = fmt
                for s in stamps {
                    XCTAssertEqual(dateText(s, format: fmt, zone: zone), df.string(from: Date(timeIntervalSince1970: s)), "Mismatch for \(zoneID) \(fmt) \(s)")
                }
            }
        }
        XCTAssertEqual(number(0), "0")
        XCTAssertEqual(number(999), "999")
        XCTAssertEqual(number(1_234_567), "1,234,567")
    }

    // MARK: - ModelCatalog & Persistence via IndexDatabase

    func testModelCatalogConfigAndPersistence() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tps-catalog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("index.sqlite")
        let db = try IndexDatabase(url: dbURL)
        let config = ModelCatalogConfig.loadBundledOrDefault()
        let catalog = ModelCatalogStore(config: config, storage: db)

        XCTAssertEqual(catalog.isConsistent(requested: "gemini-3.8-flash-high", response: "gemini-3.8-flash-n"), true)
        XCTAssertEqual(catalog.isConsistent(requested: "gemini-3.8-flash-high", response: "gemini-3.8-flash-h"), false)
        XCTAssertEqual(catalog.isConsistent(requested: "gemini-3.8-flash-high", response: nil), nil)
        XCTAssertEqual(catalog.underlyingModel(requested: "gemini-3.8-flash-high", response: "gemini-3.8-flash-n"), "gemini-3.8-flash-n")
        XCTAssertEqual(catalog.underlyingModel(requested: "pending", response: nil), "模型待结算")

        let resolved = catalog.learnAndResolve(rawRequested: "gemini-9-test-high", rawResponse: "gemini-9-test-n", rawLabel: "Gemini 9 Test (High)", modelEnum: 1999)
        XCTAssertEqual(resolved.requestedEndpoint, "gemini-9-test-high")
        XCTAssertEqual(resolved.responseEndpoint, "gemini-9-test-n")
        XCTAssertGreaterThan(catalog.revision, 0)

        let db2 = try IndexDatabase(url: dbURL)
        let reloaded = ModelCatalogStore(config: config, storage: db2)
        XCTAssertEqual(reloaded.dynamicEntry(1999)?.endpoint, "gemini-9-test-high")
        XCTAssertEqual(reloaded.dynamicEntry(1999)?.label, "Gemini 9 Test (High)")
    }

    // MARK: - IndexDatabase Relational Queries & Paging

    func testIndexDatabaseRelationalUpsertQueryAndPaging() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tps-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let db = try IndexDatabase(url: tmp.appendingPathComponent("index.sqlite"))
        let catalog = ModelCatalogStore(config: .fallback, storage: db)

        let recs = (0..<250).map { i in
            SpeedRecord(
                id: "t1:gen:\(i)", threadID: "t1", store: "antigravity",
                model: "gemini-3.8-flash-high", responseModel: i % 5 == 0 ? "gemini-3.8-flash-h" : "gemini-3.8-flash-n",
                label: "Gemini 3.8 Flash (High)", effort: "High",
                ended: 1_798_600_000 + Double(i), created: 1_798_599_995 + Double(i),
                output: 500, reasoning: 100, visible: 400, input: 1000, cacheRead: 1000,
                ttft: 1.0, stream: 4.0, stepIndices: [i]
            )
        }
        try db.applyAGYBatch(upserts: [AGYFileBatch(meta: AGYFileMeta(path: "/f1.db", signature: "s1", invalid: 0), requests: recs, turns: [])], deletions: [], catalog: catalog)

        let stats = db.fetchAGYStats(filter: QueryFilter(), matchedThreadIDs: nil)
        XCTAssertEqual(stats.requestCount, 250)
        XCTAssertEqual(stats.validRequestCount, 250)
        XCTAssertEqual(stats.weightedRequestTPS!, 100.0, accuracy: 0.01)
        XCTAssertEqual(stats.cacheHitRate!, 0.5, accuracy: 0.001)

        let page1 = db.fetchAGYRequestPage(filter: QueryFilter(), matchedThreadIDs: nil, offset: 0, limit: 200)
        let page2 = db.fetchAGYRequestPage(filter: QueryFilter(), matchedThreadIDs: nil, offset: 200, limit: 200)
        XCTAssertEqual(page1.count, 200)
        XCTAssertEqual(page2.count, 50)
        XCTAssertGreaterThan(page1.first!.timestamp, page2.last!.timestamp)

        let chart = db.fetchAGYChartRequests(filter: QueryFilter(), matchedThreadIDs: nil, limit: 240)
        XCTAssertEqual(chart.count, 240)

        let summaries = db.fetchAGYModelSummaries(filter: QueryFilter(), matchedThreadIDs: nil, catalog: catalog)
        XCTAssertEqual(summaries.count, 2)
        XCTAssertEqual(summaries.first?.mismatchRequests == 0 || summaries.last?.mismatchRequests == 50, true)

        try db.applyAGYBatch(upserts: [], deletions: ["/f1.db"], catalog: catalog)
        XCTAssertEqual(db.fetchAGYStats(filter: QueryFilter(), matchedThreadIDs: nil).requestCount, 0)
    }

    // MARK: - ScanScope merge

    func testScanScopeMerge() {
        var scope = ScanScope.recompute
        scope.merge(.targeted([]))
        XCTAssertEqual(scope, .recompute)
        scope.merge(.targeted(["/a.db"]))
        XCTAssertEqual(scope, .targeted(["/a.db"]))
        scope.merge(.targeted(["/b.db"]))
        XCTAssertEqual(scope, .targeted(["/a.db", "/b.db"]))
        scope.merge(.full)
        XCTAssertEqual(scope, .full)
        scope.merge(.targeted(["/c.db"]))
        XCTAssertEqual(scope, .full)
    }

    // MARK: - CodexUnifiedCollector (plain + streaming .jsonl.zst + append turn continuity)

    func testCodexUnifiedCollectorSinglePassPlainAndZstd() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tps-codex-\(UUID().uuidString)")
        let sessions = tmp.appendingPathComponent("sessions")
        let archived = tmp.appendingPathComponent("archived_sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let lines = [
            #"{"type":"session_meta","timestamp":"2026-12-30T01:00:00.000Z","payload":{"id":"thread-1"}}"#,
            #"{"type":"turn_context","timestamp":"2026-12-30T01:00:01.000Z","payload":{"model":"gpt-5.4","effort":"high","turn_id":"turn-1"}}"#,
            #"{"type":"event_msg","timestamp":"2026-12-30T01:00:02.000Z","payload":{"type":"task_started","turn_id":"turn-1"}}"#,
            #"{"type":"event_msg","timestamp":"2026-12-30T01:00:04.000Z","payload":{"type":"item_completed","started_at_ms":1798592403000,"completed_at_ms":1798592405000,"item":{"type":"AgentMessage","id":"msg-1"}}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-12-30T01:00:06.000Z","payload":{"thread_id":"thread-1","turn_id":"turn-1","response_id":"resp-1","usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":400,"reasoning_output_tokens":100}}}"#,
            #"{"type":"event_msg","timestamp":"2026-12-30T01:00:06.500Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":400,"reasoning_output_tokens":100},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":400,"reasoning_output_tokens":100}}}}"#,
            #"{"type":"event_msg","timestamp":"2026-12-30T01:00:07.000Z","payload":{"type":"task_complete","turn_id":"turn-1","duration_ms":5000,"time_to_first_token_ms":1000}}"#
        ].joined(separator: "\n") + "\n"

        let plainURL = sessions.appendingPathComponent("s1.jsonl")
        try lines.write(to: plainURL, atomically: true, encoding: .utf8)

        let archLines = lines
            .replacingOccurrences(of: "thread-1", with: "thread-2")
            .replacingOccurrences(of: "turn-1", with: "turn-2")
            .replacingOccurrences(of: "resp-1", with: "resp-2")
        let archPlain = tmp.appendingPathComponent("s2.jsonl")
        let archZst = archived.appendingPathComponent("s2.jsonl.zst")
        try archLines.write(to: archPlain, atomically: true, encoding: .utf8)
        let zstdRes = try LocalCommand.run("/opt/homebrew/bin/zstd", ["-q", "-f", archPlain.path, "-o", archZst.path], timeout: 5)
        XCTAssertEqual(zstdRes.status, 0)

        let dbURL = tmp.appendingPathComponent("index.sqlite")
        let collector = try CodexUnifiedCollector(root: tmp, cacheURL: dbURL)
        let res1 = collector.scan(scope: .full)

        XCTAssertEqual(res1.files, 2)
        XCTAssertEqual(res1.compressedFiles, 1)
        let stats = collector.indexDB.fetchCodexStats(filter: QueryFilter(), matchedThreadIDs: nil)
        XCTAssertEqual(stats.requestCount, 2)
        XCTAssertEqual(stats.turnCount, 2)
        XCTAssertEqual(stats.usageRequestCount, 2)
        XCTAssertEqual(stats.usageTotalTokens, 2800)

        // Empty targeted scope must be a safe no-op
        let resEmpty = collector.scan(scope: .targeted([]))
        XCTAssertEqual(resEmpty.revision, res1.revision)

        // Reload preserves all relational records
        let collector2 = try CodexUnifiedCollector(root: tmp, cacheURL: dbURL)
        let stats2 = collector2.indexDB.fetchCodexStats(filter: QueryFilter(), matchedThreadIDs: nil)
        XCTAssertEqual(stats2.requestCount, 2)
        XCTAssertEqual(stats2.usageTotalTokens, 2800)
    }

    // MARK: - AGY Collector + Subagent metadata

    func testAGYCollectorSubagentsAndRelationalPersistence() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tps-agy-\(UUID().uuidString)")
        let storeDir = tmp.appendingPathComponent("antigravity")
        let convDir = storeDir.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let sumURL = storeDir.appendingPathComponent("conversation_summaries.db")
        var sumDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(sumURL.path, &sumDB), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(sumDB, """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT,
                status TEXT,
                agent_name TEXT,
                parent_conversation_id TEXT,
                nesting_depth INTEGER
            );
            INSERT INTO conversation_summaries VALUES ('root-1', '主任务', 'CASCADE_RUN_STATUS_RUNNING', '', '', 0);
            INSERT INTO conversation_summaries VALUES ('sub-1', '', 'CASCADE_RUN_STATUS_RUNNING', 'research', 'root-1', 1);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(sumDB)

        let dbURL = tmp.appendingPathComponent("index.sqlite")
        let catalog = ModelCatalogStore(config: .fallback)
        let collector = try Collector(root: tmp, cacheURL: dbURL, catalog: catalog)
        let res = collector.scan(scope: .full)

        XCTAssertEqual(res.titles["root-1"], "主任务")
        XCTAssertEqual(res.subagents["sub-1"]?.agentName, "research")
        XCTAssertEqual(res.subagents["sub-1"]?.parentID, "root-1")
        XCTAssertEqual(res.subagents["sub-1"]?.depth, 1)
        XCTAssertTrue(res.summaryRunning.contains("sub-1"))

        let db2 = try IndexDatabase(url: dbURL)
        let loaded = db2.loadAGYSummaries()
        XCTAssertEqual(loaded.titles["root-1"], "主任务")
        XCTAssertEqual(loaded.subagents["sub-1"]?.agentName, "research")
    }

    // MARK: - LiveProbe & >6 Subagents

    func testLiveActivityPreservesMoreThanSixSubagentsAndFiltersZeroTime() {
        let summaryDict: [String: Any] = (0..<9).reduce(into: [:]) { acc, idx in
            acc["conv-\(idx)"] = [
                "status": "CASCADE_RUN_STATUS_RUNNING",
                "lastUserInputTime": "0001-01-01T00:00:00Z",
                "createdTime": "2026-12-30T01:00:00Z",
                "lastModifiedTime": "2026-12-30T01:01:0\(idx)Z",
                "stepCount": idx + 1,
                "summary": "Task \(idx)"
            ]
        }
        let conn = ServerConnection(
            process: ServerProcess(pid: 123, csrf: "abc", executable: "/app/language_server", store: "antigravity"),
            port: 12345,
            ports: [12345],
            summaries: summaryDict
        )
        let convs = LanguageServerProbe.conversations(conn)
        XCTAssertEqual(convs.count, 9)
        XCTAssertTrue(convs.allSatisfy { $0.started > 1_700_000_000 })

        let status = LiveServerStatus(connected: true, pid: 123, port: 12345, conversations: convs)
        let turns = LiveActivity.turns(snapshot: CollectorSnapshot(), status: status, now: 1_798_600_000)
        XCTAssertEqual(turns.count, 9)
    }

    // MARK: - CSVExporter formula injection protection

    func testCSVExporterFormulaInjectionEscaping() {
        XCTAssertEqual(CSVExporter.escapeCell("=SUM(A1:A2)"), "\"'=SUM(A1:A2)\"")
        XCTAssertEqual(CSVExporter.escapeCell("+1"), "\"'+1\"")
        XCTAssertEqual(CSVExporter.escapeCell("he said \"hi\""), "\"he said \"\"hi\"\"\"")
        XCTAssertEqual(CSVExporter.escapeCell("normal"), "\"normal\"")
    }

    // MARK: - DateFormatterCache thread safety

    func testDateFormatterCacheConcurrentAccess() {
        let exp = expectation(description: "concurrent date formatting")
        exp.expectedFulfillmentCount = 16
        for i in 0..<16 {
            DispatchQueue.global(qos: .userInitiated).async {
                let zone = i % 2 == 0 ? TimeZone(identifier: "UTC")! : TimeZone(identifier: "Asia/Shanghai")!
                for j in 0..<200 {
                    let s = dateText(1_798_592_400 + Double(j), format: "yyyy-MM-dd HH:mm:ss", zone: zone)
                    XCTAssertFalse(s.isEmpty)
                    _ = DateFormatterCache.shared.parseISO8601("2026-12-30T01:00:00.123Z")
                }
                exp.fulfill()
            }
        }
        wait(for: [exp], timeout: 10)
    }

    // MARK: - LocalCommand timeout and pipe safety

    func testLocalCommandTimeoutAndOutput() throws {
        let ok = try LocalCommand.run("/bin/echo", ["hello"], timeout: 2)
        XCTAssertEqual(ok.status, 0)
        XCTAssertFalse(ok.timedOut)
        XCTAssertEqual(String(data: ok.output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), "hello")

        let timed = try LocalCommand.run("/bin/sleep", ["5"], timeout: 0.4)
        XCTAssertTrue(timed.timedOut)
    }

    // MARK: - v3.0.0 NativeProcessDiscovery (libproc + sysctl)

    func testNativeProcessDiscoverySelf() {
        let me = Int(getpid())
        XCTAssertNotNil(NativeProcessDiscovery.processStartTime(pid: me))
        let args = NativeProcessDiscovery.processArguments(pid: me)
        XCTAssertNotNil(args)
        XCTAssertFalse(args?.isEmpty ?? true)
        XCTAssertTrue(NativeProcessDiscovery.allPIDs().contains(me))
        _ = NativeProcessDiscovery.listeningTCPPorts(for: me)
    }

    // MARK: - v3.0.0 Delta summary accuracy + enum history audit + protocol health

    func testSummaryTablesAndEnumConflictAudit() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tps-v3-sum-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let db = try IndexDatabase(url: tmp.appendingPathComponent("index-v3.sqlite"))
        let catalog = ModelCatalogStore(config: .fallback, storage: db)

        let batch1 = AGYFileBatch(
            meta: AGYFileMeta(path: "/a.db", signature: "s1", invalid: 2),
            requests: [
                SpeedRecord(id: "r1", threadID: "t1", store: "antigravity", model: "gemini-3.8-flash-high", responseModel: "gemini-3.8-flash-n", label: "Gemini 3.8 Flash (High)", effort: "High", ended: 1_798_600_005, created: 1_798_600_000, output: 500, reasoning: 100, visible: 400, input: 1000, cacheRead: 1000, ttft: 1.0, stream: 4.0, stepIndices: [1])
            ],
            turns: []
        )
        let batch2 = AGYFileBatch(
            meta: AGYFileMeta(path: "/b.db", signature: "s1", invalid: 0),
            requests: [
                SpeedRecord(id: "r2", threadID: "t2", store: "antigravity", model: "gemini-3.8-flash-high", responseModel: nil, label: "Gemini 3.8 Flash (High)", effort: "High", ended: 1_798_600_010, created: 1_798_600_005, output: 250, reasoning: 50, visible: 200, input: 500, cacheRead: 500, ttft: 1.0, stream: 4.0, stepIndices: [1])
            ],
            turns: []
        )
        try db.applyAGYBatch(upserts: [batch1, batch2], deletions: [], catalog: catalog)
        var stats = db.fetchAGYStats(filter: QueryFilter(), matchedThreadIDs: nil)
        XCTAssertEqual(stats.requestCount, 2)
        XCTAssertEqual(stats.totalOutput, 750)
        XCTAssertEqual(stats.missingUpstreamCount, 1)

        // Subtract-old on delete keeps summary exact!
        try db.applyAGYBatch(upserts: [], deletions: ["/a.db"], catalog: catalog)
        stats = db.fetchAGYStats(filter: QueryFilter(), matchedThreadIDs: nil)
        XCTAssertEqual(stats.requestCount, 1)
        XCTAssertEqual(stats.totalOutput, 250)

        // Enum history conflict tracking
        db.saveModelCatalogDynamic([1318: .init(label: "Gemini 3.8 Flash (High)", endpoint: "gemini-3.8-flash-n")])
        db.saveModelCatalogDynamic([1318: .init(label: "Gemini 3.8 Flash (High)", endpoint: "gemini-3.8-flash-h")])
        let history = db.fetchModelEnumHistory()
        XCTAssertEqual(history.filter { $0.enumCode == 1318 }.count, 2)
        let health = db.agyHealthReport()
        XCTAssertEqual(health.enumConflictCount, 1)
        XCTAssertNotNil(health.warningMessage)
    }

    // MARK: - v3.0.0 ModelCatalog external override hot-reload

    func testModelCatalogOverrideHotReload() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tps-override-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let overrideURL = tmp.appendingPathComponent("model-rules.override.json")
        let catalog = ModelCatalogStore(config: .fallback)
        XCTAssertEqual(catalog.isConsistent(requested: "gemini-9-high", response: "gemini-9-v2"), false)

        let json = """
        {
          "version": 1,
          "consistentSuffixMappings": [
            { "requestedSuffix": "-high", "responseSuffix": "-n" },
            { "requestedSuffix": "-high", "responseSuffix": "-v2" }
          ],
          "enumMap": {},
          "keywordRules": []
        }
        """
        try json.write(to: overrideURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(catalog.applyOverride(from: overrideURL))
        XCTAssertEqual(catalog.isConsistent(requested: "gemini-9-high", response: "gemini-9-v2"), true)
    }

    // MARK: - v3.0.0 Codex pread incremental append & turn continuity

    func testCodexPreadIncrementalAppendTurnContinuity() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tps-pread-\(UUID().uuidString)")
        let sessions = tmp.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let logURL = sessions.appendingPathComponent("append.jsonl")
        let part1 = [
            #"{"type":"session_meta","timestamp":"2026-12-30T01:00:00.000Z","payload":{"id":"t-inc"}}"#,
            #"{"type":"turn_context","timestamp":"2026-12-30T01:00:01.000Z","payload":{"model":"gpt-5.4","effort":"high","turn_id":"u-inc"}}"#,
            #"{"type":"event_msg","timestamp":"2026-12-30T01:00:02.000Z","payload":{"type":"task_started","turn_id":"u-inc"}}"#
        ].joined(separator: "\n") + "\n"
        try part1.write(to: logURL, atomically: true, encoding: .utf8)

        let collector = try CodexUnifiedCollector(root: tmp, cacheURL: tmp.appendingPathComponent("idx.sqlite"))
        _ = collector.scan(scope: .full)

        // Append completion lines -> triggers POSIX pread() tail path!
        let part2 = [
            #"{"type":"token_usage_record","timestamp":"2026-12-30T01:00:05.000Z","payload":{"thread_id":"t-inc","turn_id":"u-inc","response_id":"r-inc","usage":{"input_tokens":500,"cached_input_tokens":100,"output_tokens":300,"reasoning_output_tokens":50}}}"#,
            #"{"type":"event_msg","timestamp":"2026-12-30T01:00:06.000Z","payload":{"type":"task_complete","turn_id":"u-inc","duration_ms":4000,"time_to_first_token_ms":500}}"#
        ].joined(separator: "\n") + "\n"
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(part2.utf8))
        try handle.close()

        _ = collector.scan(scope: .targeted([logURL.path]))
        let stats = collector.indexDB.fetchCodexStats(filter: QueryFilter(), matchedThreadIDs: nil)
        XCTAssertEqual(stats.requestCount, 1)
        XCTAssertEqual(stats.turnCount, 1)
        XCTAssertEqual(stats.usageTotalTokens, 800)
        XCTAssertEqual(stats.weightedTurnTPS ?? 0, 75.0, accuracy: 0.1)
    }

    // MARK: - v3.0.3 Single-letter variant suffix highlight rule

    func testHasSingleLetterVariantSuffix() {
        let positives = [
            "gemini-3.8-flash-h",
            "gemini-3.8-flash-q",
            "gemini-4-neon-b",
            "gemini-3.8-flash-k",
            "gemini-3.8-flash-s",
            "gemini-4-neon-A",
            "  gemini-3.8-flash-h  "
        ]
        for model in positives {
            XCTAssertTrue(ModelCatalog.hasSingleLetterVariantSuffix(model), "Expected true for \(model)")
        }

        let negatives: [String?] = [
            "gemini-3.8-flash-n",
            "gemini-3.8-flash-N",
            "  gemini-3.8-flash-n  ",
            "gemini-4-neon",
            "gemini-4-hydrogen",
            "gemini-4-helium",
            "gemini-3.8-flash-tiered",
            "gemini-4-argon-trial",
            "gemini-4-hydrogen-tiered-high",
            "claude-opus-5-5-medium",
            "claude-opus-5-5-high",
            "gemini-3.8-flash",
            "gemini-4-carbon",
            "model-1",
            "a",
            "-",
            "",
            nil
        ]
        for model in negatives {
            XCTAssertFalse(ModelCatalog.hasSingleLetterVariantSuffix(model), "Expected false for \(String(describing: model))")
        }
    }
}
