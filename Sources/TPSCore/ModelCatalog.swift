import Foundation

public struct ModelInfo: Equatable {
    public var label: String
    public var requestedEndpoint: String
    public var responseEndpoint: String?
    public var effort: String

    public init(label: String, requestedEndpoint: String, responseEndpoint: String?, effort: String) {
        self.label = label
        self.requestedEndpoint = requestedEndpoint
        self.responseEndpoint = responseEndpoint
        self.effort = effort
    }
}

public struct ModelCatalogConfig: Codable, Equatable {
    public struct EnumEntry: Codable, Equatable {
        public var family: String
        public var effort: String
        public var defaultEndpoint: String

        public init(family: String, effort: String, defaultEndpoint: String) {
            self.family = family
            self.effort = effort
            self.defaultEndpoint = defaultEndpoint
        }
    }

    public struct SuffixMapping: Codable, Equatable {
        public var requestedSuffix: String
        public var responseSuffix: String

        public init(requestedSuffix: String, responseSuffix: String) {
            self.requestedSuffix = requestedSuffix
            self.responseSuffix = responseSuffix
        }
    }

    public struct KeywordRule: Codable, Equatable {
        public var contains: String
        public var label: String
        public var defaultEffort: String

        public init(contains: String, label: String, defaultEffort: String) {
            self.contains = contains
            self.label = label
            self.defaultEffort = defaultEffort
        }
    }

    public var version: Int
    public var consistentSuffixMappings: [SuffixMapping]
    public var enumMap: [String: EnumEntry]
    public var keywordRules: [KeywordRule]

    public init(
        version: Int = 1,
        consistentSuffixMappings: [SuffixMapping] = [],
        enumMap: [String: EnumEntry] = [:],
        keywordRules: [KeywordRule] = []
    ) {
        self.version = version
        self.consistentSuffixMappings = consistentSuffixMappings
        self.enumMap = enumMap
        self.keywordRules = keywordRules
    }

    public static func loadBundledOrDefault() -> ModelCatalogConfig {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "ModelCatalogConfig", withExtension: "json"),
            Bundle.module.url(forResource: "ModelCatalogConfig", withExtension: "json")
        ]
        for case let url? in candidates {
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(ModelCatalogConfig.self, from: data) {
                return decoded
            }
        }
        return fallback
    }

    public static let fallback = ModelCatalogConfig(
        version: 1,
        consistentSuffixMappings: [SuffixMapping(requestedSuffix: "-high", responseSuffix: "-n")],
        enumMap: [
            "1417": EnumEntry(family: "Gemini 4 Argon", effort: "High", defaultEndpoint: "gemini-4-argon-high"),
            "1318": EnumEntry(family: "Gemini 3.8 Flash", effort: "High", defaultEndpoint: "gemini-3.8-flash-high"),
            "1319": EnumEntry(family: "Gemini 3.8 Flash", effort: "Medium", defaultEndpoint: "gemini-3.8-flash-medium"),
            "1320": EnumEntry(family: "Gemini 3.8 Flash", effort: "Low", defaultEndpoint: "gemini-3.8-flash-low"),
            "1322": EnumEntry(family: "Gemini 3.8 Flash", effort: "Tiered", defaultEndpoint: "gemini-3.8-flash-tiered")
        ],
        keywordRules: []
    )
}

public final class ModelCatalogStore {
    public struct DynamicEntry: Codable, Equatable {
        public var label: String
        public var endpoint: String?

        public init(label: String, endpoint: String?) {
            self.label = label
            self.endpoint = endpoint
        }
    }

    private let lock = NSLock()
    private var config: ModelCatalogConfig
    private var parsedEnumMap: [Int: ModelCatalogConfig.EnumEntry]
    private var dynamicEntries: [Int: DynamicEntry] = [:]
    private var storage: IndexDatabase?
    private var overrideURL: URL?
    private var _revision: Int = 0

    public var revision: Int {
        lock.lock()
        defer { lock.unlock() }
        return _revision
    }

    public init(config: ModelCatalogConfig = .loadBundledOrDefault(), storage: IndexDatabase? = nil, overrideURL: URL? = nil) {
        self.config = config
        self.overrideURL = overrideURL
        var map: [Int: ModelCatalogConfig.EnumEntry] = [:]
        for (key, value) in config.enumMap {
            if let code = Int(key) { map[code] = value }
        }
        self.parsedEnumMap = map
        self.storage = storage
        if let storage {
            let loaded = storage.loadModelCatalogDynamic()
            for (k, v) in loaded { dynamicEntries[k] = v }
        }
        if let overrideURL { applyOverride(from: overrideURL) }
    }

    /// Hot-reloads user-provided rule overrides (e.g. new suffix mappings or enum entries) without rebuilding the app.
    @discardableResult
    public func applyOverride(from url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let patch = try? JSONDecoder().decode(ModelCatalogConfig.self, from: data) else {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        var nextConfig = self.config
        if !patch.consistentSuffixMappings.isEmpty {
            nextConfig.consistentSuffixMappings = patch.consistentSuffixMappings
        }
        for (k, v) in patch.enumMap { nextConfig.enumMap[k] = v }
        if !patch.keywordRules.isEmpty {
            nextConfig.keywordRules = patch.keywordRules + nextConfig.keywordRules
        }
        guard nextConfig != self.config else { return false }
        self.config = nextConfig
        var nextMap: [Int: ModelCatalogConfig.EnumEntry] = [:]
        for (k, v) in nextConfig.enumMap {
            if let code = Int(k) { nextMap[code] = v }
        }
        self.parsedEnumMap = nextMap
        self._revision &+= 1
        return true
    }

    public func attachStorage(_ store: IndexDatabase) {
        lock.lock()
        self.storage = store
        var merged = dynamicEntries
        let loaded = store.loadModelCatalogDynamic()
        for (k, v) in loaded where merged[k] == nil {
            merged[k] = v
        }
        let changed = merged != dynamicEntries
        dynamicEntries = merged
        if changed { _revision &+= 1 }
        let snapshot = merged
        lock.unlock()

        if !snapshot.isEmpty {
            store.saveModelCatalogDynamic(snapshot)
        }
    }

    public func enumCode(fromModelID id: String) -> Int? {
        let text = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if let raw = Int(text), raw > 0 { return raw }
        let upper = text.uppercased()
        guard let range = upper.range(of: #"M(\d+)$"#, options: .regularExpression),
              let number = Int(upper[range].dropFirst()) else { return nil }
        return 1000 + number
    }

    private func placeholderEndpoint(_ code: Int) -> String {
        code >= 1000 ? "model-m\(code - 1000)" : "model-#\(code)"
    }

    private func extractEffort(from text: String) -> String? {
        let lower = text.lowercased()
        if lower.contains("high") { return "High" }
        if lower.contains("medium") { return "Medium" }
        if lower.contains("low") { return "Low" }
        if lower.contains("thinking") { return "Thinking" }
        if lower.contains("tiered") { return "Tiered" }
        return nil
    }

    private func resolveLocked(rawRequested: String?, rawResponse: String?, rawLabel: String?, modelEnum: Int?) -> ModelInfo {
        let cleanRequested = rawRequested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanResponse = rawResponse?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanLabel = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let responseEndpoint = cleanResponse.isEmpty ? nil : cleanResponse

        if let code = modelEnum, let mapped = parsedEnumMap[code] {
            let fullLabel = cleanLabel.isEmpty ? "\(mapped.family) (\(mapped.effort))" : cleanLabel
            let dynamicEp = dynamicEntries[code]?.endpoint
            let reqEp = !cleanRequested.isEmpty ? cleanRequested : (dynamicEp ?? mapped.defaultEndpoint)
            return ModelInfo(label: fullLabel, requestedEndpoint: reqEp, responseEndpoint: responseEndpoint, effort: mapped.effort)
        }

        if let code = modelEnum, let dynamic = dynamicEntries[code] {
            let fullLabel = cleanLabel.isEmpty ? dynamic.label : cleanLabel
            let reqEp = !cleanRequested.isEmpty ? cleanRequested : (dynamic.endpoint ?? placeholderEndpoint(code))
            let effort = extractEffort(from: fullLabel) ?? extractEffort(from: reqEp) ?? "—"
            return ModelInfo(label: fullLabel, requestedEndpoint: reqEp, responseEndpoint: responseEndpoint, effort: effort)
        }

        if !cleanLabel.isEmpty {
            let effort = extractEffort(from: cleanLabel) ?? extractEffort(from: cleanRequested) ?? extractEffort(from: responseEndpoint ?? "") ?? "—"
            let fallbackSlug = cleanLabel.lowercased()
                .replacingOccurrences(of: "(", with: "")
                .replacingOccurrences(of: ")", with: "")
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: "-")
            let reqEp = !cleanRequested.isEmpty ? cleanRequested : (modelEnum.map(placeholderEndpoint) ?? fallbackSlug)
            return ModelInfo(label: cleanLabel, requestedEndpoint: reqEp, responseEndpoint: responseEndpoint, effort: effort)
        }

        if !cleanRequested.isEmpty {
            let lower = cleanRequested.lowercased()
            for rule in config.keywordRules where lower.contains(rule.contains.lowercased()) {
                let effort = extractEffort(from: cleanRequested) ?? rule.defaultEffort
                return ModelInfo(label: rule.label, requestedEndpoint: cleanRequested, responseEndpoint: responseEndpoint, effort: effort)
            }
            return ModelInfo(label: cleanRequested, requestedEndpoint: cleanRequested, responseEndpoint: responseEndpoint, effort: extractEffort(from: cleanRequested) ?? "—")
        }

        if let code = modelEnum, code > 0 {
            let endpoint = placeholderEndpoint(code)
            let mCode = code >= 1000 ? "M\(code - 1000)" : "#\(code)"
            return ModelInfo(label: "Model \(mCode)", requestedEndpoint: endpoint, responseEndpoint: responseEndpoint, effort: "—")
        }

        return ModelInfo(label: "未知模型", requestedEndpoint: "unknown", responseEndpoint: responseEndpoint, effort: "—")
    }

    public func resolve(rawRequested: String?, rawResponse: String?, rawLabel: String?, modelEnum: Int?) -> ModelInfo {
        lock.lock()
        defer { lock.unlock() }
        return resolveLocked(rawRequested: rawRequested, rawResponse: rawResponse, rawLabel: rawLabel, modelEnum: modelEnum)
    }

    public func learnAndResolve(rawRequested: String?, rawResponse: String?, rawLabel: String?, modelEnum: Int?) -> ModelInfo {
        var persisted: (IndexDatabase, Int, DynamicEntry)?
        lock.lock()
        if let code = modelEnum, code > 0,
           let ep = rawRequested?.trimmingCharacters(in: .whitespacesAndNewlines), !ep.isEmpty {
            let cleanLabel = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLabel = (cleanLabel?.isEmpty == false ? cleanLabel! : nil)
                ?? parsedEnumMap[code].map { "\($0.family) (\($0.effort))" }
                ?? ep
            let old = dynamicEntries[code]
            let updated = DynamicEntry(label: old?.label ?? resolvedLabel, endpoint: ep)
            if old != updated {
                dynamicEntries[code] = updated
                _revision &+= 1
                if let storage { persisted = (storage, code, updated) }
            }
        }
        let result = resolveLocked(rawRequested: rawRequested, rawResponse: rawResponse, rawLabel: rawLabel, modelEnum: modelEnum)
        lock.unlock()

        if let (store, code, entry) = persisted {
            store.saveModelCatalogDynamic([code: entry])
        }
        return result
    }

    @discardableResult
    public func register(_ entries: [(id: String, label: String, endpoint: String?)]) -> Bool {
        var next: [Int: DynamicEntry] = [:]
        for entry in entries {
            let label = entry.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let ep = entry.endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanEp = (ep?.isEmpty == false) ? ep : nil
            guard !label.isEmpty, let code = enumCode(fromModelID: entry.id) else { continue }
            next[code] = DynamicEntry(label: label, endpoint: cleanEp)
        }
        var toPersist: (IndexDatabase, [Int: DynamicEntry])?
        lock.lock()
        let merged = dynamicEntries.merging(next) { old, new in
            DynamicEntry(label: new.label, endpoint: new.endpoint ?? old.endpoint)
        }
        let changed = merged != dynamicEntries
        if changed {
            var diff: [Int: DynamicEntry] = [:]
            for (code, entry) in merged where dynamicEntries[code] != entry {
                diff[code] = entry
            }
            dynamicEntries = merged
            _revision &+= 1
            if let storage, !diff.isEmpty { toPersist = (storage, diff) }
        }
        lock.unlock()

        if let (store, diff) = toPersist {
            store.saveModelCatalogDynamic(diff)
        }
        return changed
    }

    public func relabel(label: String, endpoint: String) -> (label: String, requestedEndpoint: String, effort: String)? {
        let parsed: Int?
        if endpoint.hasPrefix("model-m") { parsed = Int(endpoint.dropFirst(7)).map { $0 + 1000 } }
        else if endpoint.hasPrefix("model-#") { parsed = Int(endpoint.dropFirst(7)) }
        else { parsed = nil }
        guard let code = parsed else { return nil }

        lock.lock()
        defer { lock.unlock() }
        if let mapped = parsedEnumMap[code] {
            let finalLabel = label.hasPrefix("Model ") ? "\(mapped.family) (\(mapped.effort))" : label
            return (finalLabel, dynamicEntries[code]?.endpoint ?? mapped.defaultEndpoint, mapped.effort)
        }
        guard let entry = dynamicEntries[code] else { return nil }
        let finalLabel = label.hasPrefix("Model ") ? entry.label : label
        let finalEndpoint = entry.endpoint ?? endpoint
        guard finalLabel != label || finalEndpoint != endpoint else { return nil }
        return (finalLabel, finalEndpoint, extractEffort(from: finalLabel) ?? extractEffort(from: finalEndpoint) ?? "—")
    }

    public func isConsistent(requested: String, response: String?) -> Bool? {
        let req = requested.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resp = response?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !resp.isEmpty, !req.isEmpty, req != "unknown", req != "pending" else { return nil }
        if resp == req { return true }
        for mapping in config.consistentSuffixMappings {
            let reqSuffix = mapping.requestedSuffix.lowercased()
            let respSuffix = mapping.responseSuffix.lowercased()
            if req.hasSuffix(reqSuffix) {
                let base = String(req.dropLast(reqSuffix.count))
                if resp == base + respSuffix { return true }
            }
        }
        return false
    }

    public func mismatchStatusText(requested: String, response: String?) -> String {
        switch isConsistent(requested: requested, response: response) {
        case nil: return "未记录上游"
        case true: return "一致"
        case false: return "模型不一致"
        }
    }

    /// Returns true ONLY when the upstream response model ends with `-[a-zA-Z]` (a hyphen + single letter),
    /// excluding `-n`/`-N` (such as `gemini-3.8-flash-h`, `gemini-4-neon-b`).
    /// Suffixes like `-n`, `-high`, `-medium`, `-helium`, `-trial`, `-tiered` return false.
    public func hasSingleLetterVariantSuffix(_ modelName: String?) -> Bool {
        guard let raw = modelName?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.count >= 2 else { return false }
        let bytes = Array(raw.utf8)
        let last = bytes[bytes.count - 1]
        let prev = bytes[bytes.count - 2]
        let isLetter = (last >= 65 && last <= 90) || (last >= 97 && last <= 122)
        let isExcludedN = (last == 110 /* 'n' */ || last == 78 /* 'N' */)
        return prev == 45 /* '-' */ && isLetter && !isExcludedN
    }

    public func underlyingModel(requested: String, response: String?) -> String {
        let cleanResponse = response?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanResponse.isEmpty { return cleanResponse }
        let cleanRequested = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanRequested == "pending" { return "模型待结算" }
        return cleanRequested.isEmpty ? "unknown" : cleanRequested
    }

    public func dynamicEntry(_ code: Int) -> DynamicEntry? {
        lock.lock()
        defer { lock.unlock() }
        return dynamicEntries[code]
    }
}

/// Default shared catalog for app runtime. Unit tests can instantiate isolated `ModelCatalogStore` instances.
public enum ModelCatalog {
    public static let shared = ModelCatalogStore()

    public static var revision: Int { shared.revision }
    public static func attachStorage(_ store: IndexDatabase) { shared.attachStorage(store) }
    public static func resolve(rawRequested: String?, rawResponse: String?, rawLabel: String?, modelEnum: Int?) -> ModelInfo {
        shared.resolve(rawRequested: rawRequested, rawResponse: rawResponse, rawLabel: rawLabel, modelEnum: modelEnum)
    }
    public static func learnAndResolve(rawRequested: String?, rawResponse: String?, rawLabel: String?, modelEnum: Int?) -> ModelInfo {
        shared.learnAndResolve(rawRequested: rawRequested, rawResponse: rawResponse, rawLabel: rawLabel, modelEnum: modelEnum)
    }
    @discardableResult
    public static func register(_ entries: [(id: String, label: String, endpoint: String?)]) -> Bool {
        shared.register(entries)
    }
    public static func relabel(label: String, endpoint: String) -> (label: String, requestedEndpoint: String, effort: String)? {
        shared.relabel(label: label, endpoint: endpoint)
    }
    public static func isConsistent(requested: String, response: String?) -> Bool? {
        shared.isConsistent(requested: requested, response: response)
    }
    public static func mismatchStatusText(requested: String, response: String?) -> String {
        shared.mismatchStatusText(requested: requested, response: response)
    }
    public static func hasSingleLetterVariantSuffix(_ modelName: String?) -> Bool {
        shared.hasSingleLetterVariantSuffix(modelName)
    }
    public static func underlyingModel(requested: String, response: String?) -> String {
        shared.underlyingModel(requested: requested, response: response)
    }
    public static func enumCode(fromModelID id: String) -> Int? {
        shared.enumCode(fromModelID: id)
    }
    public static func dynamicEntry(_ code: Int) -> ModelCatalogStore.DynamicEntry? {
        shared.dynamicEntry(code)
    }
}
