import Foundation
import Darwin
import Security
import CryptoKit
import TPSCore

public struct CommandResult {
    public var output: Data
    public var error: Data
    public var status: Int32
    public var timedOut: Bool
}

private final class BoundedPipeAccumulator {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()

    init(limit: Int = 8 * 1024 * 1024) { self.limit = limit }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        let remaining = limit - data.count
        if remaining > 0 { data.append(chunk.prefix(remaining)) }
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

public enum LocalCommand {
    public static func run(
        _ path: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        timeout: Double = 3,
        maxOutputBytes: Int = 8 * 1024 * 1024
    ) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        let outBuffer = BoundedPipeAccumulator(limit: maxOutputBytes)
        let errBuffer = BoundedPipeAccumulator(limit: maxOutputBytes)

        let outEOF = DispatchSemaphore(value: 0)
        let errEOF = DispatchSemaphore(value: 0)
        var outClosed = false
        var errClosed = false
        let eofLock = NSLock()

        outHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                eofLock.lock()
                if !outClosed { outClosed = true; outEOF.signal() }
                eofLock.unlock()
            } else {
                outBuffer.append(chunk)
            }
        }
        errHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                eofLock.lock()
                if !errClosed { errClosed = true; errEOF.signal() }
                eofLock.unlock()
            } else {
                errBuffer.append(chunk)
            }
        }

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let timedOut = exited.wait(timeout: .now() + timeout) == .timedOut
        if timedOut && process.isRunning {
            process.terminate()
            if exited.wait(timeout: .now() + 0.3) == .timedOut && process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
        }

        _ = outEOF.wait(timeout: .now() + 0.25)
        _ = errEOF.wait(timeout: .now() + 0.25)
        outHandle.readabilityHandler = nil
        errHandle.readabilityHandler = nil
        if !timedOut {
            let finalOut = outHandle.availableData
            if !finalOut.isEmpty { outBuffer.append(finalOut) }
            let finalErr = errHandle.availableData
            if !finalErr.isEmpty { errBuffer.append(finalErr) }
        }
        try? outHandle.close()
        try? errHandle.close()

        let status: Int32 = process.isRunning ? -1 : process.terminationStatus
        return CommandResult(output: outBuffer.snapshot(), error: errBuffer.snapshot(), status: status, timedOut: timedOut || process.isRunning)
    }
}

/// Pins the first observed leaf certificate SHA-256 fingerprint for each localhost port.
final class LocalhostTLSDelegate: NSObject, URLSessionDelegate {
    private let lock = NSLock()
    private var pinnedFingerprints: [Int: Data] = [:]

    func resetPin(for port: Int) {
        lock.lock(); pinnedFingerprints.removeValue(forKey: port); lock.unlock()
    }

    func resetAllPins() {
        lock.lock(); pinnedFingerprints.removeAll(); lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == "127.0.0.1",
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let port = challenge.protectionSpace.port
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let digest = Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
        lock.lock()
        if let existing = pinnedFingerprints[port] {
            let match = (existing == digest)
            lock.unlock()
            completionHandler(match ? .useCredential : .cancelAuthenticationChallenge, match ? URLCredential(trust: trust) : nil)
            return
        }
        pinnedFingerprints[port] = digest
        lock.unlock()
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

public struct ServerProcess: Equatable, Sendable {
    public var pid: Int
    public var csrf: String
    public var executable: String
    public var store: String
    public var startTime: Double?

    public init(pid: Int, csrf: String, executable: String, store: String, startTime: Double? = nil) {
        self.pid = pid
        self.csrf = csrf
        self.executable = executable
        self.store = store
        self.startTime = startTime
    }
}

public struct ServerConnection {
    public var process: ServerProcess
    public var port: Int
    public var ports: [Int]
    public var summaries: [String: Any]

    public init(process: ServerProcess, port: Int, ports: [Int], summaries: [String: Any]) {
        self.process = process
        self.port = port
        self.ports = ports
        self.summaries = summaries
    }
}

/// Explicit connection lifecycle state machine with circuit breaker and exponential backoff.
public enum ProbeConnectionState: Equatable, Sendable {
    case disconnected
    case discovering
    case probing
    case connected(pid: Int, port: Int, startTime: Double?)
    case degraded(failures: Int, retryDelay: Double)
}

public enum LiveActivity {
    private static func matchingTurn(for live: LiveConversation, in snapshot: CollectorSnapshot) -> TurnRecord? {
        if live.started > 0,
           let exact = snapshot.turns.first(where: { $0.threadID == live.id && abs($0.started - live.started) < 5 }) {
            return exact
        }
        return snapshot.turns.last(where: { $0.threadID == live.id && $0.ended == nil })
    }

    /// Three-signal active voting:
    /// 1) Live LanguageServer `CASCADE_RUN_STATUS_RUNNING`
    /// 2) `conversation_summaries.db` running set
    /// 3) Recent `conversations/*.db-wal` growth within last 15s (passed via `walActiveIDs`)
    public static func turns(
        snapshot: CollectorSnapshot,
        status: LiveServerStatus,
        walActiveIDs: Set<String> = [],
        now: Double
    ) -> [TurnRecord] {
        guard status.connected || !walActiveIDs.isEmpty else { return [] }
        let knownByLS = Set(status.conversations.map(\.id))
        var active = status.connected ? status.conversations.filter(\.running).sorted { $0.modified > $1.modified }.map { live -> TurnRecord in
            if var turn = matchingTurn(for: live, in: snapshot) {
                turn.ended = nil
                turn.lastActivity = now
                turn.status = "进行中"
                turn.activeState = turn.activeState ?? "会话运行中 · 已完成 \(turn.requests) 次模型调用"
                return turn
            }
            let started = live.started > 0 ? live.started : (live.modified > 0 ? live.modified : now)
            return TurnRecord(
                id: "\(live.id):live", threadID: live.id, store: live.store,
                model: "pending", responseModel: nil, mismatchCount: 0,
                label: "模型待结算", effort: "—", accountEmail: status.email,
                started: started, ended: nil, lastActivity: now,
                output: 0, reasoning: 0, visible: 0, input: 0, cacheRead: 0,
                requests: 0, toolSteps: 0, modelSeconds: 0, ttft: nil,
                status: "进行中",
                activeState: "服务实时活动 · 模型生成或工具执行中 (\(live.stepCount) 步)",
                streamingBytes: 0
            )
        } : []

        let activeIDs = Set(active.map(\.threadID))
        // Signal 2: summaryRunning fallback
        for cid in snapshot.summaryRunning where !knownByLS.contains(cid) && !activeIDs.contains(cid) {
            if var turn = snapshot.turns.last(where: { $0.threadID == cid && $0.ended == nil && now - $0.lastActivity < 1800 }) {
                turn.status = "进行中"
                turn.activeState = turn.activeState ?? "会话运行中 · 已完成 \(turn.requests) 次模型调用"
                active.append(turn)
            }
        }
        // Signal 3: recent WAL activity fallback (prevents subagent flicker)
        let currentActiveIDs = Set(active.map(\.threadID))
        for cid in walActiveIDs where !currentActiveIDs.contains(cid) {
            if var turn = snapshot.turns.last(where: { $0.threadID == cid && now - $0.lastActivity < 900 }) {
                turn.ended = nil
                turn.status = "进行中"
                turn.activeState = turn.activeState ?? "检测到数据库实时写入 · 生成中"
                active.append(turn)
            }
        }
        return active
    }
}

public final class LanguageServerProbe {
    public typealias Command = (String, [String]) -> String?
    public typealias RPC = (ServerProcess, Int, String, [String: Any]) throws -> [String: Any]

    private let queue = DispatchQueue(label: "local.antigravity.tps.server", qos: .utility)
    private let stateLock = NSLock()
    private let tlsDelegate = LocalhostTLSDelegate()
    private let exitMonitor = ProcessExitMonitor()
    private let session: URLSession
    private let injectedCommand: Command?
    private let injectedRPC: RPC?
    private let catalog: ModelCatalogStore

    private var polling = false
    private var previousStatus = LiveServerStatus()
    private var lastQuotaRead = Date.distantPast
    private var quotaProcess: ServerProcess?
    private var cachedConnections: [ServerConnection] = []
    private var lastDiscovery = Date.distantPast
    private var consecutiveFailures = 0
    private var nextAllowedRetry = Date.distantPast
    private var _connectionState: ProbeConnectionState = .disconnected
    public var onServerExited: (() -> Void)?

    public var connectionState: ProbeConnectionState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _connectionState
    }

    private func setConnectionState(_ next: ProbeConnectionState) {
        stateLock.lock(); _connectionState = next; stateLock.unlock()
    }

    private static let backoffSchedule: [Double] = [1, 2, 4, 10, 30]

    public init(
        catalog: ModelCatalogStore = ModelCatalog.shared,
        command: Command? = nil,
        rpc: RPC? = nil
    ) {
        self.catalog = catalog
        self.injectedCommand = command
        self.injectedRPC = rpc
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 2
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.5
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        self.session = URLSession(configuration: config, delegate: tlsDelegate, delegateQueue: nil)
    }

    public static func flag(_ name: String, in text: String) -> String? {
        let pattern = "(?:^|\\s)" + NSRegularExpression.escapedPattern(for: name) + "(?:=|\\s+)([^\\s]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    public static func processes(_ output: String) -> [ServerProcess] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard fields.count == 2, let pid = Int(fields[0]) else { return nil }
            let args = String(fields[1])
            let names = ["language_server ", "language_server_macos_arm ", "language_server_macos_x64 "]
            guard let executableEnd = names.compactMap({ args.range(of: "/" + $0) }).first?.upperBound else { return nil }
            let executable = String(args[..<executableEnd]).trimmingCharacters(in: .whitespaces)
            guard executable.hasPrefix("/"), !executable.contains("/bin/sh "),
                  let csrf = flag("--csrf_token", in: args),
                  let store = flag("--app_data_dir", in: args) ?? flag("--app-data-dir", in: args),
                  store.hasPrefix("antigravity") else { return nil }
            return ServerProcess(pid: pid, csrf: csrf, executable: executable, store: store)
        }.sorted { $0.pid > $1.pid }
    }

    public static func ports(_ output: String) -> [Int] {
        var result: [Int] = []
        for line in output.split(separator: "\n") {
            guard let range = line.range(of: "127.0.0.1:") else { continue }
            if let port = Int(line[range.upperBound...].prefix(while: \.isNumber)), port > 0, port <= 65535, !result.contains(port) {
                result.append(port)
            }
        }
        return result
    }

    private func isProcessIdentityValid(_ process: ServerProcess) -> Bool {
        if injectedRPC != nil { return true }
        guard process.pid > 0, (kill(pid_t(process.pid), 0) == 0 || errno == EPERM) else { return false }
        if let expectedStart = process.startTime,
           let actualStart = NativeProcessDiscovery.processStartTime(pid: process.pid) {
            // Tolerance of 0.05s protects against rounding while catching any PID reuse.
            return abs(actualStart - expectedStart) < 0.05
        }
        return true
    }

    public func connections(forceDiscovery: Bool = true) -> [ServerConnection] {
        // Respect exponential backoff circuit breaker unless forced by user/kqueue/wake.
        if !forceDiscovery && consecutiveFailures >= 3 && Date() < nextAllowedRetry {
            return cachedConnections
        }

        if !forceDiscovery, !cachedConnections.isEmpty, Date().timeIntervalSince(lastDiscovery) < 60 {
            var valid: [ServerConnection] = []
            for var connection in cachedConnections {
                guard isProcessIdentityValid(connection.process) else {
                    tlsDelegate.resetPin(for: connection.port)
                    consecutiveFailures = 0
                    return connections(forceDiscovery: true)
                }
                if let root = try? rpc(connection.process, connection.port, "GetAllCascadeTrajectories", [:]) {
                    connection.summaries = root["trajectorySummaries"] as? [String: Any] ?? [:]
                    valid.append(connection)
                    consecutiveFailures = 0
                } else {
                    consecutiveFailures += 1
                    let delay = Self.backoffSchedule[min(consecutiveFailures - 1, Self.backoffSchedule.count - 1)]
                    nextAllowedRetry = Date().addingTimeInterval(delay)
                    setConnectionState(.degraded(failures: consecutiveFailures, retryDelay: delay))
                    if consecutiveFailures < 3 {
                        return cachedConnections
                    }
                    tlsDelegate.resetPin(for: connection.port)
                    return connections(forceDiscovery: true)
                }
            }
            cachedConnections = valid
            if let first = valid.first {
                setConnectionState(.connected(pid: first.process.pid, port: first.port, startTime: first.process.startTime))
            }
            return valid
        }

        setConnectionState(.discovering)
        lastDiscovery = Date()
        tlsDelegate.resetAllPins()
        exitMonitor.stop()

        let discoveredProcesses: [ServerProcess]
        if let injectedCommand {
            guard let output = injectedCommand("/bin/ps", ["-axww", "-o", "pid=,command="]) else {
                cachedConnections = []
                setConnectionState(.disconnected)
                return []
            }
            discoveredProcesses = Self.processes(output)
        } else {
            // Zero-subprocess native libproc + sysctl discovery (< 2ms!)
            discoveredProcesses = NativeProcessDiscovery.discoverLanguageServers()
        }

        setConnectionState(.probing)
        var found: [ServerConnection] = []
        for process in discoveredProcesses {
            let ports: [Int]
            if let injectedCommand {
                guard let sockets = injectedCommand("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(process.pid)]) else { continue }
                ports = Self.ports(sockets)
            } else {
                ports = NativeProcessDiscovery.listeningTCPPorts(for: process.pid)
            }
            for port in ports {
                if let root = try? rpc(process, port, "GetAllCascadeTrajectories", [:]) {
                    found.append(ServerConnection(process: process, port: port, ports: ports, summaries: root["trajectorySummaries"] as? [String: Any] ?? [:]))
                    break
                } else {
                    tlsDelegate.resetPin(for: port)
                }
            }
        }

        cachedConnections = found
        if let first = found.first {
            consecutiveFailures = 0
            setConnectionState(.connected(pid: first.process.pid, port: first.port, startTime: first.process.startTime))
            if injectedRPC == nil {
                exitMonitor.watch(pid: first.process.pid) { [weak self] in
                    guard let self else { return }
                    self.queue.async {
                        self.cachedConnections = []
                        self.tlsDelegate.resetAllPins()
                        self.consecutiveFailures = 0
                        self.setConnectionState(.disconnected)
                        DispatchQueue.main.async { self.onServerExited?() }
                    }
                }
            }
        } else {
            consecutiveFailures += 1
            let delay = Self.backoffSchedule[min(consecutiveFailures - 1, Self.backoffSchedule.count - 1)]
            nextAllowedRetry = Date().addingTimeInterval(delay)
            setConnectionState(.disconnected)
        }
        return found
    }

    private func rpc(_ process: ServerProcess, _ port: Int, _ method: String, _ body: [String: Any]) throws -> [String: Any] {
        if let injectedRPC { return try injectedRPC(process, port, method, body) }
        guard let url = URL(string: "https://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/\(method)") else {
            throw MonitorError.database("无效的本地服务地址")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(process.csrf, forHTTPHeaderField: "x-codeium-csrf-token")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let done = DispatchSemaphore(value: 0)
        var result: Result<[String: Any], Error> = .failure(MonitorError.database("本地服务请求超时"))
        let task = session.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            if let error { result = .failure(error); return }
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  let data, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                result = .failure(MonitorError.database("本地服务返回无效响应"))
                return
            }
            result = .success(root)
        }
        task.resume()
        guard done.wait(timeout: .now() + 2.5) == .success else {
            task.cancel()
            throw MonitorError.database("本地服务请求超时")
        }
        return try result.get()
    }

    public static func timestamp(_ text: String?) -> Double? {
        DateFormatterCache.shared.parseISO8601(text)
    }

    public static func conversations(_ connection: ServerConnection) -> [LiveConversation] {
        func parse(_ value: Any?) -> Double? {
            guard let text = value as? String,
                  let timestamp = DateFormatterCache.shared.parseISO8601(text) else { return nil }
            return timestamp > 946_684_800 ? timestamp : nil
        }
        return connection.summaries.compactMap { id, value in
            guard let summary = value as? [String: Any] else { return nil }
            let annotations = summary["annotations"] as? [String: Any]
            let started = parse(summary["lastUserInputTime"]) ?? parse(summary["createdTime"]) ?? 0
            return LiveConversation(
                id: id,
                title: annotations?["title"] as? String ?? summary["summary"] as? String ?? "",
                running: summary["status"] as? String == "CASCADE_RUN_STATUS_RUNNING",
                started: started,
                modified: parse(summary["lastModifiedTime"]) ?? started,
                stepCount: (summary["stepCount"] as? NSNumber)?.intValue ?? 0,
                store: connection.process.store
            )
        }
    }

    public func fetchStatus(forceDiscovery: Bool = false, completion: @escaping (LiveServerStatus) -> Void) {
        stateLock.lock()
        if polling { stateLock.unlock(); return }
        polling = true
        stateLock.unlock()

        queue.async {
            let connections = self.connections(forceDiscovery: forceDiscovery)
            var status = LiveServerStatus(message: "等待 Antigravity 启动或重新连接")
            if let selected = connections.first {
                status = LiveServerStatus(connected: true, pid: selected.process.pid, port: selected.port, updatedAt: Date(), message: "本地服务已连接")
                status.conversations = connections.flatMap(Self.conversations)
                status.conversations = Dictionary(grouping: status.conversations, by: \.id).values.compactMap { copies in
                    copies.first(where: \.running) ?? copies.max(by: { $0.modified < $1.modified })
                }.sorted { $0.id < $1.id }
                status.email = self.previousStatus.email
                status.planName = self.previousStatus.planName
                status.promptCredits = self.previousStatus.promptCredits
                status.flowCredits = self.previousStatus.flowCredits
                status.quotas = self.previousStatus.quotas
                if self.quotaProcess != selected.process || Date().timeIntervalSince(self.lastQuotaRead) >= 30 {
                    if let root = try? self.rpc(selected.process, selected.port, "GetUserStatus", [:]) {
                        self.applyQuotas(root, to: &status)
                        self.lastQuotaRead = Date()
                    }
                    self.quotaProcess = selected.process
                }
            } else {
                self.quotaProcess = nil
            }
            self.previousStatus = status

            DispatchQueue.main.async {
                self.stateLock.lock(); self.polling = false; self.stateLock.unlock()
                completion(status)
            }
        }
    }

    private func applyQuotas(_ root: [String: Any], to status: inout LiveServerStatus) {
        guard let user = root["userStatus"] as? [String: Any] else { return }
        let rawEmail = (user["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        status.email = (rawEmail?.isEmpty == false) ? rawEmail : nil
        let plan = user["planStatus"] as? [String: Any]
        status.planName = (plan?["planInfo"] as? [String: Any])?["planName"] as? String
        let config = user["cascadeModelConfigData"] as? [String: Any]
        let configs = config?["clientModelConfigs"] as? [[String: Any]] ?? []
        func aliasModelID(_ model: [String: Any]) -> String? {
            (model["modelOrAlias"] as? [String: Any])?["model"] as? String
        }
        func modelID(_ model: [String: Any]) -> String? {
            model["modelId"] as? String ?? aliasModelID(model)
        }
        catalog.register(configs.compactMap { model -> (id: String, label: String, endpoint: String?)? in
            guard let label = model["label"] as? String,
                  let enumSource = aliasModelID(model) ?? (model["modelId"] as? String) else { return nil }
            let rawModelID = (model["modelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let slug = (rawModelID?.isEmpty == false && catalog.enumCode(fromModelID: rawModelID!) == nil) ? rawModelID : nil
            return (id: enumSource, label: label, endpoint: slug)
        })
        status.quotas = configs.compactMap { model in
            guard let label = model["label"] as? String, let id = modelID(model),
                  let quota = model["quotaInfo"] as? [String: Any],
                  let remaining = quota["remainingFraction"] as? NSNumber else { return nil }
            return QuotaModelStatus(
                label: label, modelId: id,
                remainingFraction: min(1, max(0, remaining.doubleValue)),
                resetTime: Self.timestamp(quota["resetTime"] as? String).map(Date.init(timeIntervalSince1970:))
            )
        }
    }

    public func prepareBenchmark(completion: @escaping (Result<(ServerProcess, [String: String]), Error>) -> Void) {
        queue.async {
            for connection in self.connections() {
                let sample = connection.summaries.keys.first ?? "00000000-0000-0000-0000-000000000000"
                for port in connection.ports where port != connection.port {
                    var environment = ProcessInfo.processInfo.environment
                    environment["ANTIGRAVITY_LS_ADDRESS"] = "127.0.0.1:\(port)"
                    environment["ANTIGRAVITY_CSRF_TOKEN"] = connection.process.csrf
                    environment["ANTIGRAVITY_APP_DATA_DIR"] = connection.process.store
                    if let result = try? LocalCommand.run(connection.process.executable, ["agentapi", "get-conversation-metadata", sample], environment: environment, timeout: 3),
                       !result.timedOut, let root = try? JSONSerialization.jsonObject(with: result.output) as? [String: Any],
                       result.status == 0 || (root["error"] as? String)?.contains("NotFound") == true {
                        DispatchQueue.main.async { completion(.success((connection.process, environment))) }
                        return
                    }
                }
            }
            DispatchQueue.main.async {
                completion(.failure(MonitorError.database("本地测速接口尚未就绪，等待 Antigravity 连接后重试")))
            }
        }
    }
}

public enum BenchmarkTier: String, CaseIterable {
    case flash = "flash", pro = "pro", flashLite = "flash_lite"

    public var displayName: String {
        switch self {
        case .flash: return "Flash (默认主力)"
        case .pro: return "Pro (深度推理)"
        case .flashLite: return "Flash Lite (极速)"
        }
    }
}

public enum BenchmarkState: Equatable {
    case idle
    case running(conversationID: String?, startedAt: Double, tier: BenchmarkTier)
    case completed(SpeedRecord)
    case failed(String)
}

public final class BenchmarkRunner {
    public static func trigger(
        tier: BenchmarkTier,
        probe: LanguageServerProbe,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        probe.prepareBenchmark { prepared in
            switch prepared {
            case .failure(let error):
                completion(.failure(error))
            case .success(let (process, environment)):
                DispatchQueue.global(qos: .userInitiated).async {
                    let prompt = "请连续输出一段约250字的技术短文，简要阐述大语言模型流式推理中首字延迟(TTFT)与解码吞吐量(TPS)的权衡关系。严禁调用任何工具，直接输出正文。"
                    do {
                        let result = try LocalCommand.run(
                            process.executable,
                            ["agentapi", "new-conversation", "--model=\(tier.rawValue)", "--title=Antigravity TPS 实时测速", prompt],
                            environment: environment,
                            timeout: 15
                        )
                        guard !result.timedOut else {
                            throw MonitorError.database("启动测速超时，请求可能已提交，请检查 Antigravity 会话后再重试")
                        }
                        let root = try? JSONSerialization.jsonObject(with: result.output) as? [String: Any]
                        if result.status == 0,
                           let response = root?["response"] as? [String: Any],
                           let conversation = response["newConversation"] as? [String: Any],
                           let id = conversation["conversationId"] as? String, !id.isEmpty {
                            DispatchQueue.main.async { completion(.success(id)) }
                        } else {
                            let message = root?["error"] as? String ?? "启动测速失败（退出码 \(result.status)）"
                            throw MonitorError.database(message)
                        }
                    } catch {
                        DispatchQueue.main.async { completion(.failure(error)) }
                    }
                }
            }
        }
    }
}
