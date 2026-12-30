import AppKit
import Observation
import Foundation
import TPSCore
import TPSCollectors

@Observable
final class MonitorClock {
    var now = Date().timeIntervalSince1970
}

@Observable
final class ServerStatusStore {
    var status = LiveServerStatus()
    var revision = 0

    func update(_ next: LiveServerStatus) {
        var comparable = next
        comparable.updatedAt = status.updatedAt
        if comparable != status {
            status = next
            revision &+= 1
        }
    }
}

@Observable
final class AGYStore {
    var files = 0
    var invalid = 0
    var loading = true
    var progress = "正在初始化 Antigravity 索引…"
    var errors: [String] = []
    var latest: SpeedRecord?
    var stats = AGYAggregateStats()
    var availableModels: [String] = []
    var chartRequests: [SpeedRecord] = []
    var chartTurns: [TurnRecord] = []
    var modelSummaries: [ModelSummaryRecord] = []
    var activeTurns: [TurnRecord] = []
    var dataVersion = 0
    var tableVersion = 0
    var titleGeneration = 0
    var titles: [String: String] = [:]
    var subagents: [String: SubagentMeta] = [:]
    var rawTitles: [String: String] = [:]
    var summaryRunning: Set<String> = []
    var benchmarkState: BenchmarkState = .idle
    var benchmarkTier: BenchmarkTier = .flash
    var healthWarning: String?
    var currentFilter = QueryFilter()
    var matchedThreadIDs: [String]?

    func subagentMeta(_ id: String) -> SubagentMeta? { subagents[id] }

    func rootID(_ id: String) -> String {
        var current = id
        var visited: Set<String> = [id]
        for _ in 0..<10 {
            guard let parent = subagents[current]?.parentID, !parent.isEmpty, visited.insert(parent).inserted else { break }
            current = parent
        }
        return current
    }

    func subagentRole(_ meta: SubagentMeta) -> String {
        let depthSuffix = meta.depth > 1 ? " L\(meta.depth)" : ""
        if !meta.agentName.isEmpty && meta.agentName != "self" {
            return "子智能体\(depthSuffix) · \(meta.agentName)"
        }
        return "子智能体\(depthSuffix)"
    }

    func title(_ id: String) -> String {
        titles[id] ?? String(id.prefix(12))
    }

    func parentTitle(_ id: String, liveConversations: [LiveConversation]) -> String {
        guard let meta = subagents[id] else { return title(id) }
        let root = rootID(id)
        if let t = rawTitles[meta.parentID], !t.isEmpty { return t }
        if let t = rawTitles[root], !t.isEmpty { return t }
        if let t = liveConversations.first(where: { $0.id == root && !$0.title.isEmpty })?.title { return t }
        return String((meta.parentID.isEmpty ? root : meta.parentID).prefix(12))
    }

    func rebuildTitles(liveConversations: [LiveConversation]) {
        var rawMap = rawTitles
        for conversation in liveConversations where !conversation.title.isEmpty {
            rawMap[conversation.id] = conversation.title
        }
        var map = rawMap
        for (id, meta) in subagents where (map[id]?.isEmpty ?? true) {
            let root = rootID(id)
            let parentTitle = rawMap[meta.parentID]
                ?? rawMap[root]
                ?? String((meta.parentID.isEmpty ? root : meta.parentID).prefix(8))
            map[id] = "[\(subagentRole(meta))] \(parentTitle)"
        }
        if map != titles {
            titles = map
            titleGeneration &+= 1
        }
    }

    func computeActiveTurns(status: LiveServerStatus, candidates: [TurnRecord], walActiveIDs: Set<String> = [], now: Double) -> [TurnRecord] {
        let snap = CollectorSnapshot(turns: candidates, summaryRunning: summaryRunning)
        let raw = LiveActivity.turns(snapshot: snap, status: status, walActiveIDs: walActiveIDs, now: now)
        var groupLatest: [String: Double] = [:]
        for turn in raw {
            let root = rootID(turn.threadID)
            groupLatest[root] = max(groupLatest[root] ?? 0, turn.lastActivity, turn.started)
        }
        return raw.sorted { a, b in
            let rootA = rootID(a.threadID)
            let rootB = rootID(b.threadID)
            if rootA != rootB {
                let gA = groupLatest[rootA] ?? 0
                let gB = groupLatest[rootB] ?? 0
                if gA != gB { return gA > gB }
                return rootA < rootB
            }
            let depthA = subagents[a.threadID]?.depth ?? (a.threadID == rootA ? 0 : 1)
            let depthB = subagents[b.threadID]?.depth ?? (b.threadID == rootB ? 0 : 1)
            if depthA != depthB { return depthA < depthB }
            if a.started != b.started { return a.started > b.started }
            return a.threadID < b.threadID
        }
    }

    func matchingThreadIDs(for query: String) -> [String]? {
        guard !query.isEmpty else { return nil }
        return titles.compactMap { id, name in
            name.localizedCaseInsensitiveContains(query) ? id : nil
        }
    }
}

@Observable
final class CodexStore {
    var files = 0
    var compressedFiles = 0
    var skipped = 0
    var loading = true
    var progress = "正在初始化 Codex 索引…"
    var errors: [String] = []
    var latest: CodexSpeedRecord?
    var stats = CodexAggregateStats()
    var availableModels: [String] = []
    var chartRequests: [CodexSpeedRecord] = []
    var activeTurns: [CodexTurnRecord] = []
    var titles: [String: String] = [:]
    var dataVersion = 0
    var tableVersion = 0
    var healthWarning: String?
    var currentFilter = QueryFilter()
    var matchedThreadIDs: [String]?

    func title(_ id: String) -> String {
        titles[id].flatMap { $0.isEmpty ? nil : $0 } ?? String(id.prefix(12))
    }

    func matchingThreadIDs(for query: String) -> [String]? {
        guard !query.isEmpty else { return nil }
        return titles.compactMap { id, name in
            name.localizedCaseInsensitiveContains(query) ? id : nil
        }
    }
}

@Observable
final class MonitorCoordinator {
    let agy = AGYStore()
    let codex = CodexStore()
    let server = ServerStatusStore()
    let clock = MonitorClock()

    var dayKey = DateZone.dayKey()
    var openWindowHandler: ((String) -> Void)?

    let agyRootPath: String
    let codexRootPath: String

    @ObservationIgnored private let agyQueue = DispatchQueue(label: "local.antigravity.tps.collector", qos: .utility)
    @ObservationIgnored private let codexQueue = DispatchQueue(label: "local.codex.tps.collector", qos: .utility)
    @ObservationIgnored private let queryQueue = DispatchQueue(label: "local.antigravity.tps.query", qos: .userInitiated)
    @ObservationIgnored private let lsProbe = LanguageServerProbe()

    @ObservationIgnored private var indexDB: IndexDatabase?
    @ObservationIgnored private var agyCollector: Collector?
    @ObservationIgnored private var codexCollector: CodexUnifiedCollector?
    @ObservationIgnored private var agyQuerySeq = 0
    @ObservationIgnored private var codexQuerySeq = 0
    @ObservationIgnored private var agySearchWorkItem: DispatchWorkItem?
    @ObservationIgnored private var codexSearchWorkItem: DispatchWorkItem?

    @ObservationIgnored private var energyScheduler: EnergyScheduler?
    @ObservationIgnored private var overrideWatcher: FileChanges?
    @ObservationIgnored private var agyWatcher: FileChanges?
    @ObservationIgnored private var codexWatcher: FileChanges?
    @ObservationIgnored private var watcherErrors: [String] = []
    @ObservationIgnored private var pendingAGYScope: ScanScope?
    @ObservationIgnored private var pendingCodexScope: ScanScope?
    @ObservationIgnored private var lastServerPoll = Date.distantPast
    @ObservationIgnored private var lastActivitySignature = ""
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var agyScanning = false
    @ObservationIgnored private var codexScanning = false
    @ObservationIgnored private var currentAGYMode: AGYHistoryViewMode = .requests
    @ObservationIgnored private var currentCodexMode: CodexHistoryViewMode = .requests

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let geminiHome = env["ANTIGRAVITY_GEMINI_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".gemini")
        let codexHome = env["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex")
        let supportDir = home.appendingPathComponent("Library/Application Support/AntigravityTPS")
        let dbURL = supportDir.appendingPathComponent("index-v3.sqlite")
        let overrideURL = supportDir.appendingPathComponent("model-rules.override.json")
        agyRootPath = geminiHome.path
        codexRootPath = codexHome.path

        lsProbe.onServerExited = { [weak self] in
            guard let self else { return }
            self.server.update(LiveServerStatus(message: "Antigravity 已退出，等待重新启动"))
            self.lastActivitySignature = ""
            self.energyScheduler?.updateBusy(false)
        }

        queryQueue.async { [weak self] in
            guard let self else { return }
            do {
                let db = try IndexDatabase(url: dbURL)
                _ = ModelCatalog.shared.applyOverride(from: overrideURL)
                self.indexDB = db
                self.agyCollector = Collector(root: geminiHome, indexDB: db)
                self.codexCollector = CodexUnifiedCollector(root: codexHome, indexDB: db)

                let agySum = db.loadAGYSummaries()
                let cdxTitles = db.loadCodexTitles()
                DispatchQueue.main.async {
                    self.agy.rawTitles = agySum.titles
                    self.agy.subagents = agySum.subagents
                    self.agy.rebuildTitles(liveConversations: self.server.status.conversations)
                    self.codex.titles = cdxTitles
                    self.reloadAGYView(mode: self.currentAGYMode)
                    self.reloadCodexView(mode: self.currentCodexMode)
                    self.refreshAGY(initial: true, scope: .full)
                    self.refreshCodex(initial: true, scope: .full)
                    self.refreshServerStatus()
                }
            } catch {
                DispatchQueue.main.async {
                    self.agy.errors = ["索引库初始化失败：\(error.localizedDescription)"]
                    self.agy.loading = false
                    self.codex.loading = false
                }
            }
        }

        setupWatchers(geminiHome: geminiHome, codexHome: codexHome, overrideDir: supportDir, overrideURL: overrideURL)
        setupEnergySchedulerAndNotifications()
    }

    private func setupWatchers(geminiHome: URL, codexHome: URL, overrideDir: URL, overrideURL: URL) {
        let geminiRoot = geminiHome.resolvingSymlinksInPath().path
        let codexRoot = codexHome.resolvingSymlinksInPath().path
        let sessionPrefixes = [codexRoot + "/sessions/", codexRoot + "/archived_sessions/"]
        let statePrefix = codexRoot + "/state_5.sqlite"

        do {
            agyWatcher = try FileChanges(root: geminiHome, relevant: { path in
                guard path.hasPrefix(geminiRoot + "/") else { return false }
                let parts = path.dropFirst(geminiRoot.count + 1).split(separator: "/")
                guard parts.first?.hasPrefix("antigravity") == true else { return false }
                if parts.count == 1 { return true }
                if path.hasSuffix(".db-shm") { return false }
                if parts[1].hasPrefix("conversation_summaries.db") { return true }
                return parts[1] == "conversations" && (parts.count == 2 || path.hasSuffix(".db") || path.hasSuffix(".db-wal"))
            }) { [weak self] paths in
                self?.refreshAGY(scope: paths.map { .targeted($0) } ?? .full)
                self?.pokeServerStatus()
            }
        } catch {
            watcherErrors.append("Antigravity：\(error.localizedDescription)")
        }

        do {
            codexWatcher = try FileChanges(root: codexHome, relevant: { path in
                let directory = path + "/"
                return sessionPrefixes.contains { directory.hasPrefix($0) } || path.hasPrefix(statePrefix)
            }) { [weak self] paths in
                self?.refreshCodex(scope: paths.map { .targeted($0) } ?? .full)
            }
        } catch {
            watcherErrors.append("Codex：\(error.localizedDescription)")
        }

        try? FileManager.default.createDirectory(at: overrideDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let overrideName = overrideURL.lastPathComponent
        overrideWatcher = try? FileChanges(root: overrideDir, relevant: { path in
            URL(fileURLWithPath: path).lastPathComponent == overrideName
        }) { [weak self] _ in
            guard let self else { return }
            if ModelCatalog.shared.applyOverride(from: overrideURL) {
                self.reloadAGYView(mode: self.currentAGYMode)
            }
        }
    }

    private func setupEnergySchedulerAndNotifications() {
        energyScheduler = EnergyScheduler(
            onPoll: { [weak self] in self?.refreshServerStatus() },
            onClockTick: { [weak self] in self?.tick() }
        )

        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleURL?.lastPathComponent == "Antigravity.app" else { return }
                self?.refreshServerStatus(forceDiscovery: true)
            })
        }
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refreshServerStatus(forceDiscovery: true)
            self?.refreshAGY(scope: .full)
            self?.refreshCodex(scope: .full)
        })
    }

    deinit {
        energyScheduler = nil
        overrideWatcher?.stop()
        agyWatcher?.stop()
        codexWatcher?.stop()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    private var benchmarkRunning: Bool {
        if case .running = agy.benchmarkState { return true }
        return false
    }

    // MARK: - Virtualized Page Fetching (called by NSTableView off-main or fast SQLite B-tree)

    func fetchAGYRequestPage(offset: Int, limit: Int) -> [SpeedRecord] {
        guard let db = indexDB else { return [] }
        return db.fetchAGYRequestPage(filter: agy.currentFilter, matchedThreadIDs: agy.matchedThreadIDs, offset: offset, limit: limit)
    }

    func fetchAGYTurnPage(offset: Int, limit: Int) -> [TurnRecord] {
        guard let db = indexDB else { return [] }
        return db.fetchAGYTurnPage(filter: agy.currentFilter, matchedThreadIDs: agy.matchedThreadIDs, offset: offset, limit: limit)
    }

    func fetchCodexRequestPage(offset: Int, limit: Int) -> [CodexSpeedRecord] {
        guard let db = indexDB else { return [] }
        return db.fetchCodexRequestPage(filter: codex.currentFilter, matchedThreadIDs: codex.matchedThreadIDs, offset: offset, limit: limit)
    }

    func fetchCodexTurnPage(offset: Int, limit: Int) -> [CodexTurnRecord] {
        guard let db = indexDB else { return [] }
        return db.fetchCodexTurnPage(filter: codex.currentFilter, matchedThreadIDs: codex.matchedThreadIDs, offset: offset, limit: limit)
    }

    // MARK: - Async Query Triggers

    func updateAGYFilter(mode: AGYHistoryViewMode, filter: QueryFilter, debounce: Bool = false) {
        currentAGYMode = mode
        agy.currentFilter = filter
        agySearchWorkItem?.cancel()
        if debounce {
            let item = DispatchWorkItem { [weak self] in self?.reloadAGYView(mode: mode) }
            agySearchWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
        } else {
            reloadAGYView(mode: mode)
        }
    }

    func reloadAGYView(mode: AGYHistoryViewMode) {
        guard let db = indexDB else { return }
        agyQuerySeq &+= 1
        let seq = agyQuerySeq
        let filter = agy.currentFilter
        let matched = agy.matchingThreadIDs(for: filter.query)
        agy.matchedThreadIDs = matched
        let status = server.status
        let activeIDs = Set(status.conversations.filter(\.running).map(\.id)).union(agy.summaryRunning)
        let walIDs = agyCollector?.recentWALActiveIDs(maxAge: 15) ?? []
        let allActiveIDs = activeIDs.union(walIDs)
        let nowVal = Date().timeIntervalSince1970

        queryQueue.async {
            let stats = db.fetchAGYStats(filter: filter, matchedThreadIDs: matched)
            let latest = db.fetchAGYLatest()
            let models = db.fetchAGYModels()
            let health = db.agyHealthReport()
            let chartReq = mode == .requests ? db.fetchAGYChartRequests(filter: filter, matchedThreadIDs: matched) : []
            let chartTurn = mode == .turns ? db.fetchAGYChartTurns(filter: filter, matchedThreadIDs: matched) : []
            let summaries = mode == .models ? db.fetchAGYModelSummaries(filter: filter, matchedThreadIDs: matched) : []
            let activeCandidates = db.fetchAGYActiveCandidateTurns(for: allActiveIDs)

            DispatchQueue.main.async {
                guard seq == self.agyQuerySeq else { return }
                self.agy.stats = stats
                self.agy.latest = latest
                self.agy.healthWarning = health.warningMessage
                if self.agy.availableModels != models { self.agy.availableModels = models }
                self.agy.files = stats.totalFiles
                self.agy.invalid = stats.invalidCount
                if mode == .requests { self.agy.chartRequests = chartReq }
                if mode == .turns { self.agy.chartTurns = chartTurn }
                if mode == .models { self.agy.modelSummaries = summaries }
                self.agy.activeTurns = self.agy.computeActiveTurns(status: status, candidates: activeCandidates, walActiveIDs: walIDs, now: nowVal)
                self.agy.tableVersion &+= 1
            }
        }
    }

    func updateCodexFilter(mode: CodexHistoryViewMode, filter: QueryFilter, debounce: Bool = false) {
        currentCodexMode = mode
        codex.currentFilter = filter
        codexSearchWorkItem?.cancel()
        if debounce {
            let item = DispatchWorkItem { [weak self] in self?.reloadCodexView(mode: mode) }
            codexSearchWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
        } else {
            reloadCodexView(mode: mode)
        }
    }

    func reloadCodexView(mode: CodexHistoryViewMode) {
        guard let db = indexDB else { return }
        codexQuerySeq &+= 1
        let seq = codexQuerySeq
        let filter = codex.currentFilter
        let matched = codex.matchingThreadIDs(for: filter.query)
        codex.matchedThreadIDs = matched
        let nowVal = Date().timeIntervalSince1970

        queryQueue.async {
            let stats = db.fetchCodexStats(filter: filter, matchedThreadIDs: matched)
            let latest = db.fetchCodexLatest()
            let models = db.fetchCodexModels()
            let chartReq = db.fetchCodexChartRequests(filter: filter, matchedThreadIDs: matched)
            let active = db.fetchCodexActiveTurns(now: nowVal)

            DispatchQueue.main.async {
                guard seq == self.codexQuerySeq else { return }
                self.codex.stats = stats
                self.codex.latest = latest
                if self.codex.availableModels != models { self.codex.availableModels = models }
                self.codex.files = stats.totalFiles
                self.codex.compressedFiles = stats.compressedFiles
                self.codex.chartRequests = chartReq
                self.codex.activeTurns = active
                self.codex.tableVersion &+= 1
            }
        }
    }

    // MARK: - Async CSV Export

    func exportAGYCSV(mode: AGYHistoryViewMode, zoneID: String) {
        guard let db = indexDB else { return }
        let filter = agy.currentFilter
        let matched = agy.matchedThreadIDs
        let titleCopy = agy.titles
        let titleFn: (String) -> String = { id in titleCopy[id] ?? String(id.prefix(12)) }
        queryQueue.async {
            let content: String
            switch mode {
            case .requests:
                content = CSVExporter.agyRequests(rows: db.fetchAGYAllRequests(filter: filter, matchedThreadIDs: matched), zoneID: zoneID, title: titleFn)
            case .turns:
                content = CSVExporter.agyTurns(rows: db.fetchAGYAllTurns(filter: filter, matchedThreadIDs: matched), zoneID: zoneID, title: titleFn)
            case .models:
                content = CSVExporter.agyModels(rows: db.fetchAGYModelSummaries(filter: filter, matchedThreadIDs: matched))
            }
            DispatchQueue.main.async {
                saveCSV(suggestedName: "Antigravity TPS-\(mode.rawValue).csv", content: content)
            }
        }
    }

    func exportCodexCSV(mode: CodexHistoryViewMode, zoneID: String) {
        guard let db = indexDB else { return }
        let filter = codex.currentFilter
        let matched = codex.matchedThreadIDs
        let titleCopy = codex.titles
        let titleFn: (String) -> String = { id in titleCopy[id].flatMap { $0.isEmpty ? nil : $0 } ?? String(id.prefix(12)) }
        queryQueue.async {
            let content: String
            switch mode {
            case .requests:
                content = CSVExporter.codexRequests(rows: db.fetchCodexAllRequests(filter: filter, matchedThreadIDs: matched), zoneID: zoneID, title: titleFn)
            case .turns:
                content = CSVExporter.codexTurns(rows: db.fetchCodexAllTurns(filter: filter, matchedThreadIDs: matched), zoneID: zoneID, title: titleFn)
            }
            DispatchQueue.main.async {
                saveCSV(suggestedName: "Codex TPS \(mode.rawValue).csv", content: content)
            }
        }
    }

    // MARK: - Background Scanning

    func refreshAGY(initial: Bool = false, scope: ScanScope = .full) {
        guard let collector = agyCollector else { return }
        if pendingAGYScope != nil { pendingAGYScope?.merge(scope) } else { pendingAGYScope = scope }
        guard !agyScanning, let activeScope = pendingAGYScope else { return }
        pendingAGYScope = nil
        agyScanning = true

        let liveRunning = server.status.connected ? Set(server.status.conversations.filter(\.running).map(\.id)) : nil
        let liveEmail = server.status.connected ? server.status.email : nil
        let extraErrors = watcherErrors

        agyQueue.async {
            let result = collector.scan(
                scope: activeScope,
                liveRunning: liveRunning,
                liveEmail: liveEmail,
                progress: initial ? { text in
                    DispatchQueue.main.async {
                        self.agy.progress = text
                        self.agy.loading = true
                    }
                } : nil
            )
            DispatchQueue.main.async {
                self.agy.loading = false
                self.agy.progress = result.progress
                self.agy.errors = result.errors + extraErrors
                self.agy.files = result.files
                self.agy.invalid = result.invalid
                self.agy.rawTitles = result.titles
                self.agy.subagents = result.subagents
                self.agy.summaryRunning = result.summaryRunning
                self.agy.rebuildTitles(liveConversations: self.server.status.conversations)
                if result.changedFiles > 0 || initial {
                    self.agy.dataVersion &+= 1
                    self.reloadAGYView(mode: self.currentAGYMode)
                }
                self.checkBenchmarkCompletion()
                self.agyScanning = false
                if let queued = self.pendingAGYScope {
                    self.pendingAGYScope = nil
                    self.refreshAGY(scope: queued)
                }
            }
        }
    }

    func refreshCodex(initial: Bool = false, scope: ScanScope = .full) {
        guard let collector = codexCollector else { return }
        if pendingCodexScope != nil { pendingCodexScope?.merge(scope) } else { pendingCodexScope = scope }
        guard !codexScanning, let activeScope = pendingCodexScope else { return }
        pendingCodexScope = nil
        codexScanning = true

        let extraErrors = watcherErrors
        codexQueue.async {
            let result = collector.scan(
                scope: activeScope,
                progress: initial ? { text in
                    DispatchQueue.main.async {
                        self.codex.progress = text
                        self.codex.loading = true
                    }
                } : nil
            )
            DispatchQueue.main.async {
                self.codex.loading = false
                self.codex.progress = result.progress
                self.codex.errors = result.errors + extraErrors
                self.codex.files = result.files
                self.codex.compressedFiles = result.compressedFiles
                self.codex.skipped = result.skipped
                if !result.titles.isEmpty && result.titles != self.codex.titles {
                    self.codex.titles = result.titles
                }
                if result.changedFiles > 0 || initial {
                    self.codex.dataVersion &+= 1
                    self.reloadCodexView(mode: self.currentCodexMode)
                }
                self.codexScanning = false
                if let queued = self.pendingCodexScope {
                    self.pendingCodexScope = nil
                    self.refreshCodex(scope: queued)
                }
            }
        }
    }

    func refreshServerStatus(forceDiscovery: Bool = false) {
        lastServerPoll = Date()
        lsProbe.fetchStatus(forceDiscovery: forceDiscovery) { [weak self] nextStatus in
            guard let self else { return }
            let wasRunning = Set(self.server.status.conversations.filter(\.running).map(\.id))
            let running = Set(nextStatus.conversations.filter(\.running).map(\.id))
            let quotasChanged = nextStatus.quotas != self.server.status.quotas
            let emailChanged = nextStatus.email != self.server.status.email

            self.server.update(nextStatus)
            self.agy.rebuildTitles(liveConversations: nextStatus.conversations)
            let busy = !running.isEmpty || self.benchmarkRunning
            self.energyScheduler?.updateBusy(busy)

            let sig = nextStatus.conversations
                .filter(\.running)
                .map { "\($0.id):\($0.stepCount):\(Int($0.modified))" }
                .joined(separator: "|")
            let sigChanged = sig != self.lastActivitySignature
            self.lastActivitySignature = sig

            if wasRunning != running || quotasChanged || emailChanged {
                self.refreshAGY(scope: .recompute)
            } else if sigChanged && !running.isEmpty {
                self.queryQueue.async {
                    guard let db = self.indexDB else { return }
                    let walIDs = self.agyCollector?.recentWALActiveIDs(maxAge: 15) ?? []
                    let ids = running.union(self.agy.summaryRunning).union(walIDs)
                    let cands = db.fetchAGYActiveCandidateTurns(for: ids)
                    let nowVal = Date().timeIntervalSince1970
                    DispatchQueue.main.async {
                        self.agy.activeTurns = self.agy.computeActiveTurns(status: nextStatus, candidates: cands, walActiveIDs: walIDs, now: nowVal)
                    }
                }
            }
        }
    }

    private func pokeServerStatus() {
        if Date().timeIntervalSince(lastServerPoll) >= 2 { refreshServerStatus() }
    }

    func tick() {
        let key = DateZone.dayKey()
        if dayKey != key { dayKey = key }
        if NSApp.windows.contains(where: { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }) {
            clock.now = Date().timeIntervalSince1970
        }
        checkBenchmarkCompletion()
    }

    func refreshAll() {
        refreshServerStatus(forceDiscovery: true)
        refreshAGY(scope: .full)
        refreshCodex(scope: .full)
    }

    func openWindow(_ id: String) {
        if let openWindowHandler { openWindowHandler(id) }
        else {
            for window in NSApp.windows where window.canBecomeMain { window.makeKeyAndOrderFront(nil) }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func runLiveBenchmark() {
        if case .running = agy.benchmarkState { return }
        guard server.status.connected else {
            agy.benchmarkState = .failed("Antigravity 尚未连接，服务恢复后再点击实测")
            refreshServerStatus()
            return
        }
        let start = Date().timeIntervalSince1970
        let tier = agy.benchmarkTier
        agy.benchmarkState = .running(conversationID: nil, startedAt: start, tier: tier)
        BenchmarkRunner.trigger(tier: tier, probe: lsProbe) { [weak self] result in
            guard let self,
                  case .running(_, let activeStart, _) = self.agy.benchmarkState,
                  activeStart == start else { return }
            switch result {
            case .success(let cid):
                self.agy.benchmarkState = .running(conversationID: cid, startedAt: start, tier: tier)
                self.refreshAGY(scope: .full)
            case .failure(let err):
                self.agy.benchmarkState = .failed(err.localizedDescription)
            }
        }
    }

    private func checkBenchmarkCompletion() {
        guard case .running(let cidOpt, let startedAt, _) = agy.benchmarkState else { return }
        if let cid = cidOpt, let db = indexDB, let finished = db.findLatestAGYRequest(forThreadID: cid) {
            agy.benchmarkState = .completed(finished)
            return
        }
        if Date().timeIntervalSince1970 - startedAt > 90 {
            agy.benchmarkState = .failed("实时测速超时（请确认 Antigravity 正在运行且网络畅通）")
        }
    }
}
