import Foundation

/// Shared CSV exporter with formula-injection protection and UTF-8 BOM output.
public enum CSVExporter {
    private static let formulaPrefixes: [Character] = ["=", "+", "-", "@", "\t", "\r"]

    public static func escapeCell(_ text: String) -> String {
        let safe = (text.first.map { formulaPrefixes.contains($0) } == true) ? "'" + text : text
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    public static func build(headers: [String], rows: [[String]]) -> String {
        var lines: [String] = []
        lines.reserveCapacity(rows.count + 1)
        lines.append(headers.joined(separator: ","))
        for row in rows {
            lines.append(row.map(escapeCell).joined(separator: ","))
        }
        return "\u{FEFF}" + lines.joined(separator: "\r\n")
    }

    public static func agyRequests(rows: [SpeedRecord], zoneID: String, title: (String) -> String) -> String {
        let zone = DateZone.zone(zoneID)
        let headers = [
            "完成时间(\(zoneID))", "会话标题", "会话ID", "存储目录", "账号",
            "底层基座模型", "请求模型", "上游响应模型", "模型一致状态", "推理强度",
            "总消耗Token(含缓存)", "计费Token(未缓存输入+输出)", "未缓存输入Token", "缓存读取Token",
            "总输出Token", "思考Token", "可见Token",
            "请求平均TPS(含首字)", "可见流式TPS", "思考阶段TPS",
            "首字等待秒(TTFT)", "流式生成秒(Stream)", "请求总耗时秒"
        ]
        let data = rows.map { r in
            [
                dateText(r.timestamp, format: "yyyy-MM-dd HH:mm:ss", zone: zone),
                title(r.threadID),
                r.threadID,
                r.store,
                r.accountEmail ?? "",
                r.underlyingModel,
                r.model,
                r.responseModel ?? "",
                r.modelStatusText,
                r.effort,
                String(r.totalTokens),
                String(r.billableTokens),
                String(r.input),
                String(r.cacheRead),
                String(r.output),
                String(r.reasoning),
                String(r.visible),
                r.requestTPS.map { String(format: "%.2f", $0) } ?? "",
                r.visibleTPS.map { String(format: "%.2f", $0) } ?? "",
                r.thinkingTPS.map { String(format: "%.2f", $0) } ?? "",
                r.ttft.map { String(format: "%.4f", $0) } ?? "",
                r.stream.map { String(format: "%.4f", $0) } ?? "",
                r.requestSeconds.map { String(format: "%.4f", $0) } ?? ""
            ]
        }
        return build(headers: headers, rows: data)
    }

    public static func agyTurns(rows: [TurnRecord], zoneID: String, title: (String) -> String) -> String {
        let zone = DateZone.zone(zoneID)
        let headers = [
            "结束时间(\(zoneID))", "会话标题", "会话ID", "账号",
            "底层基座模型", "请求模型", "上游响应模型", "模型一致状态", "状态",
            "模型调用次数", "工具调用次数",
            "本轮总消耗Token(含缓存)", "计费Token(未缓存输入+输出)", "未缓存输入Token", "缓存读取Token",
            "总输出Token", "思考Token", "可见Token",
            "纯模型加权TPS", "整轮端到端TPS(含工具)", "纯模型耗时秒", "整轮总耗时秒", "首字等待秒"
        ]
        let data = rows.map { t in
            [
                dateText(t.ended ?? t.lastActivity, format: "yyyy-MM-dd HH:mm:ss", zone: zone),
                title(t.threadID),
                t.threadID,
                t.accountEmail ?? "",
                t.underlyingModel,
                t.model,
                t.responseModel ?? "",
                t.modelStatusText,
                t.status,
                String(t.requests),
                String(t.toolSteps),
                String(t.totalTokens),
                String(t.billableTokens),
                String(t.input),
                String(t.cacheRead),
                String(t.output),
                String(t.reasoning),
                String(t.visible),
                t.modelTPS.map { String(format: "%.2f", $0) } ?? "",
                t.turnTPS.map { String(format: "%.2f", $0) } ?? "",
                String(format: "%.4f", t.modelSeconds),
                t.duration.map { String(format: "%.4f", $0) } ?? "",
                t.ttft.map { String(format: "%.4f", $0) } ?? ""
            ]
        }
        return build(headers: headers, rows: data)
    }

    public static func agyModels(rows: [ModelSummaryRecord]) -> String {
        let headers = [
            "底层基座模型", "请求模型", "上游响应模型", "模型一致状态", "推理强度", "请求次数",
            "总消耗Token(含缓存)", "计费Token(未缓存输入+输出)", "未缓存输入Token", "缓存读取Token",
            "总输出Token", "思考Token", "可见Token",
            "加权平均TPS", "中位数P50_TPS", "P90_TPS", "峰值Max_TPS",
            "可见流式加权TPS", "平均首字等待秒(TTFT)", "缓存命中率"
        ]
        let data: [[String]] = rows.map { m -> [String] in
            var row: [String] = []
            row.append(m.underlyingModel)
            row.append(m.requestedModel)
            row.append(m.responseModel ?? "")
            row.append(m.modelStatusText)
            row.append(m.effort)
            row.append(String(m.requests))
            row.append(String(m.totalTokens))
            row.append(String(m.billableTokens))
            row.append(String(m.input))
            row.append(String(m.cacheRead))
            row.append(String(m.output))
            row.append(String(m.reasoning))
            row.append(String(m.visible))
            row.append(m.weightedTPS.map { String(format: "%.2f", $0) } ?? "")
            row.append(m.medianTPS.map { String(format: "%.2f", $0) } ?? "")
            row.append(m.p90TPS.map { String(format: "%.2f", $0) } ?? "")
            row.append(m.maxTPS.map { String(format: "%.2f", $0) } ?? "")
            row.append(m.visibleTPS.map { String(format: "%.2f", $0) } ?? "")
            row.append(m.avgTTFT.map { String(format: "%.3f", $0) } ?? "")
            row.append(m.cacheHitRate.map { String(format: "%.4f", $0) } ?? "")
            return row
        }
        return build(headers: headers, rows: data)
    }

    public static func codexRequests(rows: [CodexSpeedRecord], zoneID: String, title: (String) -> String) -> String {
        let zone = DateZone.zone(zoneID)
        let headers = [
            "时间(\(zoneID))", "聊天", "模型", "思考强度", "输出token", "思考token",
            "生成区间TPS(估算)", "生成区间秒", "请求平均TPS(估算含等待)", "请求秒",
            "整轮TPS(含工具)", "整轮秒", "首字秒"
        ]
        let data = rows.map { r in
            [
                dateText(r.ended, format: "yyyy-MM-dd HH:mm:ss", zone: zone),
                title(r.threadID),
                r.model,
                r.effort,
                String(r.output),
                String(r.reasoning),
                r.generationTPS.map { String($0) } ?? "",
                r.generationSeconds.map { String($0) } ?? "",
                r.requestTPS.map { String($0) } ?? "",
                r.requestSeconds.map { String($0) } ?? "",
                "", "", ""
            ]
        }
        return build(headers: headers, rows: data)
    }

    public static func codexTurns(rows: [CodexTurnRecord], zoneID: String, title: (String) -> String) -> String {
        let zone = DateZone.zone(zoneID)
        let headers = [
            "时间(\(zoneID))", "聊天", "模型", "思考强度", "输出token", "思考token",
            "生成区间TPS(估算)", "生成区间秒", "请求平均TPS(估算含等待)", "请求秒",
            "整轮TPS(含工具)", "整轮秒", "首字秒"
        ]
        let data = rows.map { r in
            [
                dateText(r.ended ?? r.started, format: "yyyy-MM-dd HH:mm:ss", zone: zone),
                title(r.threadID),
                r.model,
                r.effort,
                String(r.output),
                String(r.reasoning),
                "", "", "", "",
                r.tps.map { String($0) } ?? "",
                r.duration.map { String($0) } ?? "",
                r.ttft.map { String($0) } ?? ""
            ]
        }
        return build(headers: headers, rows: data)
    }
}
