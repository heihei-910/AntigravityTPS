import Foundation

/// Explicit scan intent replacing ambiguous empty `Set` semantics.
public enum ScanScope: Equatable {
    case full
    case targeted(Set<String>)
    case recompute

    public mutating func merge(_ other: ScanScope) {
        switch (self, other) {
        case (.full, _), (_, .full):
            self = .full
        case (.targeted(let lhs), .targeted(let rhs)):
            self = .targeted(lhs.union(rhs))
        case (.targeted, .recompute):
            break
        case (.recompute, .targeted(let rhs)):
            self = rhs.isEmpty ? .recompute : .targeted(rhs)
        case (.recompute, .recompute):
            self = .recompute
        }
    }
}

public enum MonitorError: Error, LocalizedError {
    case database(String)

    public var errorDescription: String? {
        if case .database(let text) = self { return text }
        return nil
    }
}

public enum UsageError: LocalizedError {
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

public struct SpeedRecord: Codable, Identifiable, Equatable {
    public var id: String
    public var threadID: String
    public var store: String
    public var model: String
    public var responseModel: String?
    public var label: String
    public var effort: String
    public var accountEmail: String?
    public var ended: Double?
    public var created: Double?
    public var output: Int
    public var reasoning: Int
    public var visible: Int
    public var input: Int
    public var cacheRead: Int
    public var ttft: Double?
    public var stream: Double?
    public var stepIndices: [Int]

    public init(
        id: String,
        threadID: String,
        store: String,
        model: String,
        responseModel: String? = nil,
        label: String,
        effort: String,
        accountEmail: String? = nil,
        ended: Double?,
        created: Double?,
        output: Int,
        reasoning: Int,
        visible: Int,
        input: Int,
        cacheRead: Int,
        ttft: Double?,
        stream: Double?,
        stepIndices: [Int]
    ) {
        self.id = id
        self.threadID = threadID
        self.store = store
        self.model = model
        self.responseModel = responseModel
        self.label = label
        self.effort = effort
        self.accountEmail = accountEmail
        self.ended = ended
        self.created = created
        self.output = output
        self.reasoning = reasoning
        self.visible = visible
        self.input = input
        self.cacheRead = cacheRead
        self.ttft = ttft
        self.stream = stream
        self.stepIndices = stepIndices
    }

    public var timestamp: Double { ended ?? created ?? 0 }
    public var underlyingModel: String { ModelCatalog.underlyingModel(requested: model, response: responseModel) }
    public var isModelConsistent: Bool? { ModelCatalog.isConsistent(requested: model, response: responseModel) }
    public var isModelMismatch: Bool { isModelConsistent == false }
    public var modelStatusText: String { ModelCatalog.mismatchStatusText(requested: model, response: responseModel) }
    public var totalInput: Int { input + cacheRead }
    public var totalTokens: Int { totalInput + output }
    public var billableTokens: Int { input + output }

    public var requestSeconds: Double? {
        if let ttft, let stream, ttft >= 0, stream >= 0, ttft + stream > 0 { return ttft + stream }
        if let created, let ended, ended > created { return ended - created }
        return nil
    }

    public var requestTPS: Double? {
        guard let sec = requestSeconds, sec > 0, output > 0 else { return nil }
        return Double(output) / sec
    }

    // Sub-0.5s streams are typically a single buffered function-call or short chunk.
    public var visibleTPS: Double? {
        guard let stream, stream >= 0.5, visible > 0 else { return nil }
        return Double(visible) / stream
    }

    public var thinkingTPS: Double? {
        guard let ttft, ttft >= 0.2, reasoning > 0 else { return nil }
        return Double(reasoning) / ttft
    }

    public var cacheHitRate: Double? {
        let totalIn = input + cacheRead
        guard totalIn > 0 else { return nil }
        return Double(cacheRead) / Double(totalIn)
    }
}

public struct TurnRecord: Codable, Identifiable, Equatable {
    public var id: String
    public var threadID: String
    public var store: String
    public var model: String
    public var responseModel: String?
    public var mismatchCount: Int
    public var label: String
    public var effort: String
    public var accountEmail: String?
    public var started: Double
    public var ended: Double?
    public var lastActivity: Double
    public var output: Int
    public var reasoning: Int
    public var visible: Int
    public var input: Int
    public var cacheRead: Int
    public var requests: Int
    public var toolSteps: Int
    public var modelSeconds: Double
    public var ttft: Double?
    public var status: String
    public var activeState: String?
    public var streamingBytes: Int

    public init(
        id: String,
        threadID: String,
        store: String,
        model: String,
        responseModel: String? = nil,
        mismatchCount: Int = 0,
        label: String,
        effort: String,
        accountEmail: String? = nil,
        started: Double,
        ended: Double?,
        lastActivity: Double,
        output: Int,
        reasoning: Int,
        visible: Int,
        input: Int,
        cacheRead: Int,
        requests: Int,
        toolSteps: Int,
        modelSeconds: Double,
        ttft: Double?,
        status: String,
        activeState: String?,
        streamingBytes: Int
    ) {
        self.id = id
        self.threadID = threadID
        self.store = store
        self.model = model
        self.responseModel = responseModel
        self.mismatchCount = mismatchCount
        self.label = label
        self.effort = effort
        self.accountEmail = accountEmail
        self.started = started
        self.ended = ended
        self.lastActivity = lastActivity
        self.output = output
        self.reasoning = reasoning
        self.visible = visible
        self.input = input
        self.cacheRead = cacheRead
        self.requests = requests
        self.toolSteps = toolSteps
        self.modelSeconds = modelSeconds
        self.ttft = ttft
        self.status = status
        self.activeState = activeState
        self.streamingBytes = streamingBytes
    }

    public var underlyingModel: String { ModelCatalog.underlyingModel(requested: model, response: responseModel) }
    public var isModelConsistent: Bool? {
        if mismatchCount > 0 { return false }
        return ModelCatalog.isConsistent(requested: model, response: responseModel)
    }
    public var isModelMismatch: Bool { isModelConsistent == false }
    public var modelStatusText: String {
        if mismatchCount > 0 { return "模型不一致" }
        return ModelCatalog.mismatchStatusText(requested: model, response: responseModel)
    }
    public var totalInput: Int { input + cacheRead }
    public var totalTokens: Int { totalInput + output }
    public var billableTokens: Int { input + output }
    public var cacheHitRate: Double? { totalInput > 0 ? Double(cacheRead) / Double(totalInput) : nil }
    public var duration: Double? {
        guard let ended, ended > started else { return nil }
        return ended - started
    }
    public var modelTPS: Double? {
        guard modelSeconds > 0, output > 0 else { return nil }
        return Double(output) / modelSeconds
    }
    public var turnTPS: Double? {
        guard let dur = duration, dur > 0, output > 0 else { return nil }
        return Double(output) / dur
    }
}

public struct ModelSummaryRecord: Identifiable, Equatable {
    public var id: String { "\(label)|\(requestedModel)|\(responseModel ?? "")|\(effort)" }
    public var label: String
    public var endpoint: String
    public var requestedModel: String
    public var responseModel: String?
    public var effort: String
    public var requests: Int
    public var mismatchRequests: Int
    public var output: Int
    public var reasoning: Int
    public var visible: Int
    public var input: Int
    public var cacheRead: Int
    public var totalSeconds: Double
    public var weightedTPS: Double?
    public var medianTPS: Double?
    public var p90TPS: Double?
    public var maxTPS: Double?
    public var avgTTFT: Double?
    public var visibleTPS: Double?
    public var cacheHitRate: Double?

    public init(
        label: String,
        endpoint: String,
        requestedModel: String,
        responseModel: String?,
        effort: String,
        requests: Int,
        mismatchRequests: Int,
        output: Int,
        reasoning: Int,
        visible: Int,
        input: Int,
        cacheRead: Int,
        totalSeconds: Double,
        weightedTPS: Double?,
        medianTPS: Double?,
        p90TPS: Double?,
        maxTPS: Double?,
        avgTTFT: Double?,
        visibleTPS: Double?,
        cacheHitRate: Double?
    ) {
        self.label = label
        self.endpoint = endpoint
        self.requestedModel = requestedModel
        self.responseModel = responseModel
        self.effort = effort
        self.requests = requests
        self.mismatchRequests = mismatchRequests
        self.output = output
        self.reasoning = reasoning
        self.visible = visible
        self.input = input
        self.cacheRead = cacheRead
        self.totalSeconds = totalSeconds
        self.weightedTPS = weightedTPS
        self.medianTPS = medianTPS
        self.p90TPS = p90TPS
        self.maxTPS = maxTPS
        self.avgTTFT = avgTTFT
        self.visibleTPS = visibleTPS
        self.cacheHitRate = cacheHitRate
    }

    public var underlyingModel: String { ModelCatalog.underlyingModel(requested: requestedModel, response: responseModel) }
    public var isModelConsistent: Bool? { ModelCatalog.isConsistent(requested: requestedModel, response: responseModel) }
    public var isModelMismatch: Bool { isModelConsistent == false }
    public var modelStatusText: String { ModelCatalog.mismatchStatusText(requested: requestedModel, response: responseModel) }
    public var totalInput: Int { input + cacheRead }
    public var totalTokens: Int { totalInput + output }
    public var billableTokens: Int { input + output }
}

public struct QuotaModelStatus: Identifiable, Equatable {
    public var id: String { modelId }
    public var label: String
    public var modelId: String
    public var remainingFraction: Double
    public var resetTime: Date?

    public init(label: String, modelId: String, remainingFraction: Double, resetTime: Date?) {
        self.label = label
        self.modelId = modelId
        self.remainingFraction = remainingFraction
        self.resetTime = resetTime
    }
}

public struct LiveConversation: Equatable, Identifiable {
    public var id: String
    public var title: String
    public var running: Bool
    public var started: Double
    public var modified: Double
    public var stepCount: Int
    public var store: String

    public init(id: String, title: String, running: Bool, started: Double, modified: Double, stepCount: Int, store: String) {
        self.id = id
        self.title = title
        self.running = running
        self.started = started
        self.modified = modified
        self.stepCount = stepCount
        self.store = store
    }
}

public struct LiveServerStatus: Equatable {
    public var connected: Bool
    public var pid: Int?
    public var port: Int?
    public var email: String?
    public var planName: String?
    public var promptCredits: Int?
    public var flowCredits: Int?
    public var quotas: [QuotaModelStatus]
    public var updatedAt: Date?
    public var message: String
    public var conversations: [LiveConversation]

    public init(
        connected: Bool = false,
        pid: Int? = nil,
        port: Int? = nil,
        email: String? = nil,
        planName: String? = nil,
        promptCredits: Int? = nil,
        flowCredits: Int? = nil,
        quotas: [QuotaModelStatus] = [],
        updatedAt: Date? = nil,
        message: String = "正在发现 Antigravity 本地服务…",
        conversations: [LiveConversation] = []
    ) {
        self.connected = connected
        self.pid = pid
        self.port = port
        self.email = email
        self.planName = planName
        self.promptCredits = promptCredits
        self.flowCredits = flowCredits
        self.quotas = quotas
        self.updatedAt = updatedAt
        self.message = message
        self.conversations = conversations
    }
}

public struct SubagentMeta: Codable, Equatable {
    public var agentName: String
    public var parentID: String
    public var depth: Int

    public init(agentName: String, parentID: String, depth: Int) {
        self.agentName = agentName
        self.parentID = parentID
        self.depth = depth
    }
}

public struct CollectorSnapshot: Equatable {
    public var revision: Int
    public var requests: [SpeedRecord]
    public var turns: [TurnRecord]
    public var titles: [String: String]
    public var subagents: [String: SubagentMeta]
    public var runningConversations: Set<String>
    public var summaryRunning: Set<String>
    public var files: Int
    public var errors: [String]
    public var invalid: Int
    public var loading: Bool
    public var progress: String

    public init(
        revision: Int = 0,
        requests: [SpeedRecord] = [],
        turns: [TurnRecord] = [],
        titles: [String: String] = [:],
        subagents: [String: SubagentMeta] = [:],
        runningConversations: Set<String> = [],
        summaryRunning: Set<String> = [],
        files: Int = 0,
        errors: [String] = [],
        invalid: Int = 0,
        loading: Bool = true,
        progress: String = ""
    ) {
        self.revision = revision
        self.requests = requests
        self.turns = turns
        self.titles = titles
        self.subagents = subagents
        self.runningConversations = runningConversations
        self.summaryRunning = summaryRunning
        self.files = files
        self.errors = errors
        self.invalid = invalid
        self.loading = loading
        self.progress = progress
    }
}

public struct CodexSpeedRecord: Codable, Identifiable, Equatable {
    public var id: String
    public var threadID: String
    public var turnID: String
    public var model: String
    public var effort: String
    public var ended: Double
    public var output: Int
    public var reasoning: Int
    public var input: Int
    public var generationStart: Double?
    public var generationEnd: Double?
    public var requestStart: Double?
    public var source: String

    public init(
        id: String,
        threadID: String,
        turnID: String,
        model: String,
        effort: String,
        ended: Double,
        output: Int,
        reasoning: Int,
        input: Int,
        generationStart: Double?,
        generationEnd: Double?,
        requestStart: Double?,
        source: String
    ) {
        self.id = id
        self.threadID = threadID
        self.turnID = turnID
        self.model = model
        self.effort = effort
        self.ended = ended
        self.output = output
        self.reasoning = reasoning
        self.input = input
        self.generationStart = generationStart
        self.generationEnd = generationEnd
        self.requestStart = requestStart
        self.source = source
    }

    public var generationSeconds: Double? {
        guard let a = generationStart, let b = generationEnd, b > a else { return nil }
        return b - a
    }
    public var generationTPS: Double? { generationSeconds.map { Double(output) / $0 } }
    public var requestSeconds: Double? {
        guard let a = requestStart, ended > a else { return nil }
        return ended - a
    }
    public var requestTPS: Double? { requestSeconds.map { Double(output) / $0 } }
}

public struct CodexTurnRecord: Codable, Identifiable, Equatable {
    public var id: String
    public var threadID: String
    public var model: String
    public var effort: String
    public var started: Double
    public var ended: Double?
    public var duration: Double?
    public var ttft: Double?
    public var output: Int
    public var reasoning: Int
    public var requests: Int
    public var lastActivity: Double
    public var status: String

    public init(
        id: String,
        threadID: String,
        model: String,
        effort: String,
        started: Double,
        ended: Double? = nil,
        duration: Double? = nil,
        ttft: Double? = nil,
        output: Int = 0,
        reasoning: Int = 0,
        requests: Int = 0,
        lastActivity: Double,
        status: String = "未结束"
    ) {
        self.id = id
        self.threadID = threadID
        self.model = model
        self.effort = effort
        self.started = started
        self.ended = ended
        self.duration = duration
        self.ttft = ttft
        self.output = output
        self.reasoning = reasoning
        self.requests = requests
        self.lastActivity = lastActivity
        self.status = status
    }

    public var tps: Double? {
        guard let duration, duration > 0 else { return nil }
        return Double(output) / duration
    }
}

public struct UsageRecord: Codable, Equatable {
    public var id: String
    public var timestamp: Double
    public var model: String
    public var thread: String
    public var input: Int
    public var cached: Int
    public var output: Int
    public var total: Int { input + output }

    public init(id: String, timestamp: Double, model: String, thread: String, input: Int, cached: Int, output: Int) {
        self.id = id
        self.timestamp = timestamp
        self.model = model
        self.thread = thread
        self.input = input
        self.cached = cached
        self.output = output
    }
}

public struct CodexUnifiedSnapshot: Equatable {
    public var revision: Int
    public var requests: [CodexSpeedRecord]
    public var turns: [CodexTurnRecord]
    public var usageRecords: [UsageRecord]
    public var titles: [String: String]
    public var files: Int
    public var compressedFiles: Int
    public var errors: [String]
    public var skipped: Int
    public var loading: Bool
    public var progress: String

    public init(
        revision: Int = 0,
        requests: [CodexSpeedRecord] = [],
        turns: [CodexTurnRecord] = [],
        usageRecords: [UsageRecord] = [],
        titles: [String: String] = [:],
        files: Int = 0,
        compressedFiles: Int = 0,
        errors: [String] = [],
        skipped: Int = 0,
        loading: Bool = true,
        progress: String = ""
    ) {
        self.revision = revision
        self.requests = requests
        self.turns = turns
        self.usageRecords = usageRecords
        self.titles = titles
        self.files = files
        self.compressedFiles = compressedFiles
        self.errors = errors
        self.skipped = skipped
        self.loading = loading
        self.progress = progress
    }
}
