import Foundation

/// Structured confidence level for resolved model identities.
public enum ModelConfidence: String, Codable, Equatable, Sendable {
    case exact      // Upstream response_model or planner_config explicitly recorded
    case learned    // Learned dynamically from GetUserStatus or recent unpruned step
    case inferred   // Resolved via static enum map or keyword hint
    case unknown    // Unmapped enum / missing metadata
}

/// Audit record tracking server-side routing changes for a model enum code.
public struct ModelEnumHistoryEntry: Codable, Equatable, Sendable, Identifiable {
    public var id: String { "\(enumCode)|\(endpoint)" }
    public var enumCode: Int
    public var endpoint: String
    public var label: String
    public var firstSeen: Double
    public var lastSeen: Double
    public var hitCount: Int

    public init(enumCode: Int, endpoint: String, label: String, firstSeen: Double, lastSeen: Double, hitCount: Int) {
        self.enumCode = enumCode
        self.endpoint = endpoint
        self.label = label
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.hitCount = hitCount
    }
}

/// Diagnostic health counters for detecting upstream schema/protocol drift early.
public struct ProtocolHealthReport: Equatable, Sendable {
    public var engineID: String
    public var invalidBlobCount: Int
    public var skippedLineCount: Int
    public var missingUpstreamCount: Int
    public var totalRequestCount: Int
    public var enumConflictCount: Int

    public var missingUpstreamRatio: Double {
        totalRequestCount > 0 ? Double(missingUpstreamCount) / Double(totalRequestCount) : 0
    }

    public var warningMessage: String? {
        if totalRequestCount >= 20 && missingUpstreamRatio > 0.85 {
            return "疑似上游协议字段变化：\(Int((missingUpstreamRatio * 100).rounded()))% 的记录缺失上游模型字段"
        }
        if invalidBlobCount >= 10 {
            return "检测到 \(invalidBlobCount) 条异常元数据块，建议检查日志格式是否更新"
        }
        if enumConflictCount > 0 {
            return "检测到 \(enumConflictCount) 个模型枚举存在多节点映射（可能发生灰度切流）"
        }
        return nil
    }

    public init(
        engineID: String,
        invalidBlobCount: Int = 0,
        skippedLineCount: Int = 0,
        missingUpstreamCount: Int = 0,
        totalRequestCount: Int = 0,
        enumConflictCount: Int = 0
    ) {
        self.engineID = engineID
        self.invalidBlobCount = invalidBlobCount
        self.skippedLineCount = skippedLineCount
        self.missingUpstreamCount = missingUpstreamCount
        self.totalRequestCount = totalRequestCount
        self.enumConflictCount = enumConflictCount
    }
}

/// Unified protocol enabling new local AI engine adapters (e.g. Claude Code, Cursor, Gemini CLI)
/// to plug in cleanly without duplicating collector orchestration or dashboard contracts.
public protocol TelemetryEngine {
    associatedtype ScanOutput
    associatedtype StatsOutput
    associatedtype LatestOutput

    var engineID: String { get }
    var displayName: String { get }
    var rootURL: URL { get }

    func scan(scope: ScanScope, progress: ((String) -> Void)?) -> ScanOutput
    func stats(filter: QueryFilter, matchedThreadIDs: [String]?) -> StatsOutput
    func latest() -> LatestOutput?
    func healthReport() -> ProtocolHealthReport
}
