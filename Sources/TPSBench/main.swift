import Foundation
import Darwin
import TPSCore
import TPSCollectors

private func nowMS() -> Double {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return Double(ts.tv_sec) * 1000.0 + Double(ts.tv_nsec) / 1_000_000.0
}

@main
struct TPSBench {
    static func main() throws {
        print("=== Antigravity TPS v3.0.0 Automated Benchmark ===")

        // 1. Native libproc + sysctl vs /bin/ps
        let tPS0 = nowMS()
        let psOut = try LocalCommand.run("/bin/ps", ["-axww", "-o", "pid=,command="], timeout: 5)
        let tPS = nowMS() - tPS0

        let tNative0 = nowMS()
        let nativeServers = NativeProcessDiscovery.discoverLanguageServers()
        let tNative = nowMS() - tNative0
        print(String(format: "DISCOVERY  ps=%.2fms (%d B) | libproc+sysctl=%.2fms (found=%d) | speedup=%.1fx",
                     tPS, psOut.output.count, tNative, nativeServers.count, tPS / max(0.01, tNative)))

        // 2. Dictionary-normalized SQLite + pre-aggregated summary table (10,000 rows)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tps-bench-v3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("index-v3.sqlite")
        let db = try IndexDatabase(url: dbURL)
        let catalog = ModelCatalogStore(config: .fallback, storage: db)

        var batches: [AGYFileBatch] = []
        for f in 0..<100 {
            let path = "/Users/example/.gemini/antigravity/conversations/thread-\(f)-very-long-unique-path.db"
            let recs = (0..<100).map { i in
                SpeedRecord(
                    id: "t\(f):gen:\(i)", threadID: "thread-\(f)", store: "antigravity",
                    model: "gemini-3.8-flash-high", responseModel: i % 5 == 0 ? "gemini-3.8-flash-h" : "gemini-3.8-flash-n",
                    label: "Gemini 3.8 Flash (High)", effort: "High", accountEmail: "user@example.com",
                    ended: 1_798_600_000 + Double(f * 100 + i), created: 1_798_599_995 + Double(f * 100 + i),
                    output: 500, reasoning: 100, visible: 400, input: 4000, cacheRead: 2000,
                    ttft: 1.0, stream: 4.0, stepIndices: [i]
                )
            }
            batches.append(AGYFileBatch(meta: AGYFileMeta(path: path, signature: "s\(f)", invalid: 0), requests: recs, turns: []))
        }
        let tWrite0 = nowMS()
        try db.applyAGYBatch(upserts: batches, deletions: [], catalog: catalog)
        let tWrite = nowMS() - tWrite0

        let tSum0 = nowMS()
        var s = AGYAggregateStats()
        for _ in 0..<100 { s = db.fetchAGYStats(filter: QueryFilter(), matchedThreadIDs: nil) }
        let tSum = (nowMS() - tSum0) / 100.0

        let tPage0 = nowMS()
        var pCount = 0
        for _ in 0..<100 { pCount = db.fetchAGYRequestPage(filter: QueryFilter(), matchedThreadIDs: nil, offset: 0, limit: 200).count }
        let tPage = (nowMS() - tPage0) / 100.0

        let sz = ((try? FileManager.default.attributesOfItem(atPath: dbURL.path)[.size]) as? NSNumber)?.intValue ?? 0
        print(String(format: "SQLITE_V3  insert_10k=%.1fms | file=%.2fMB | summary_avg=%.3fms (n=%d) | page200_avg=%.3fms (rows=%d)",
                     tWrite, Double(sz) / 1_048_576.0, tSum, s.requestCount, tPage, pCount))

        // 3. Fast date formatting (100,000 calls)
        let zone = TimeZone(identifier: "Asia/Shanghai")!
        let tFmt0 = nowMS()
        var last = ""
        for i in 0..<100_000 { last = dateText(1_798_600_000 + Double(i), format: "yyyy-MM-dd HH:mm:ss", zone: zone) }
        let tFmt = nowMS() - tFmt0
        print(String(format: "DATE_FMT   100k_calls=%.1fms (sample=%@)", tFmt, last))

        // 4. Zero-alloc JSONByteScanner (100,000 skipped lines)
        let line = #"{"timestamp":"2026-12-30T01:02:03.456Z","type":"custom_misc_event","payload":{"data":"abcdefghijklmnopqrstuvwxyz"}}"#
        let tScan0 = nowMS()
        var hits = 0
        line.utf8.withContiguousStorageIfAvailable { buf in
            let raw = UnsafeRawBufferPointer(buf)
            for _ in 0..<100_000 {
                if let r = JSONByteScanner.rawValueRange(in: raw, key: "\"type\""),
                   JSONByteScanner.equals(raw, range: r, "event_msg") {
                    hits += 1
                }
            }
        }
        let tScan = nowMS() - tScan0
        print(String(format: "BYTESCAN   100k_lines=%.1fms (hits=%d)", tScan, hits))
    }
}
