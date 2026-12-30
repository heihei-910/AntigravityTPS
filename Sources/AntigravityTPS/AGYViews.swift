import AppKit
import SwiftUI
import Charts
import TPSCore
import TPSCollectors

enum AGYHistoryViewMode: String, CaseIterable {
    case requests = "每次请求"
    case turns = "完整轮次"
    case models = "模型与节点"
}

/// Strictly isolated 1Hz elapsed readout so parent sections NEVER re-render every second.
struct AGYActivityRow: View {
    @Environment(AGYStore.self) private var agy
    @Environment(ServerStatusStore.self) private var server
    @Environment(MonitorClock.self) private var clock
    var turn: TurnRecord

    var body: some View {
        let age = max(0, clock.now - turn.lastActivity)
        let elapsed = max(0.1, clock.now - turn.started)
        let displayRate = turn.modelTPS
        let subMeta = agy.subagentMeta(turn.threadID)
        HStack(spacing: 14) {
            Circle()
                .fill(age < 120 ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
                .padding(.leading, subMeta != nil ? 12 : 0)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let subMeta {
                        Text(agy.subagentRole(subMeta))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(agyAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(agyAccent.opacity(0.14), in: Capsule())
                        Text(agy.parentTitle(turn.threadID, liveConversations: server.status.conversations))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    } else {
                        Text(agy.title(turn.threadID))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .help("\(agy.title(turn.threadID))\n会话 ID: \(turn.threadID)")
                let modelText = turn.responseModel ?? "未记录"
                let isVariant = ModelCatalog.hasSingleLetterVariantSuffix(turn.responseModel)
                let accountText = turn.accountEmail.map { " · \($0)" } ?? ""
                HStack(spacing: 0) {
                    Text(modelText)
                        .foregroundStyle(isVariant ? Color.red : .secondary)
                    if !accountText.isEmpty {
                        Text(accountText)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11))
                .lineLimit(1)
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 3) {
                if turn.output > 0 {
                    Text("\(rate(displayRate)) TPS · 整轮 \(rate(Double(turn.output) / elapsed)) TPS")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(agyAccent)
                } else {
                    Text("生成中 · \(Int(elapsed)) s")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(agySecondaryAccent)
                    if turn.streamingBytes > 0 {
                        Text(String(format: "%.1f KB", Double(turn.streamingBytes) / 1024.0))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .layoutPriority(1)
        }
        .padding(.vertical, 6)
    }
}

struct AGYBenchmarkElapsedText: View {
    @Environment(MonitorClock.self) private var clock
    var startedAt: Double
    var stateText: String?

    var body: some View {
        let elapsed = max(0.1, clock.now - startedAt)
        Text("\(stateText ?? "已发送无工具纯流式基准测试请求") · 已耗时 \(String(format: "%.1f s", elapsed))")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
    }
}

struct AGYBenchmarkBanner: View {
    @Environment(AGYStore.self) private var agy
    @Environment(MonitorCoordinator.self) private var coordinator
    var onSelectRecord: (String) -> Void

    var body: some View {
        switch agy.benchmarkState {
        case .idle:
            EmptyView()
        case .running(let cid, let startedAt, let tier):
            let activeState = cid.flatMap { id in agy.activeTurns.first(where: { $0.threadID == id })?.activeState }
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在实测 Antigravity 实时生成速度 (\(tier.displayName))…")
                        .font(.system(size: 12, weight: .semibold))
                    AGYBenchmarkElapsedText(startedAt: startedAt, stateText: activeState)
                }
                Spacer()
                Button("取消显示") { agy.benchmarkState = .idle }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
            .padding(12)
            .background(agyAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        case .completed(let rec):
            HStack(spacing: 14) {
                Image(systemName: "bolt.badge.checkmark.fill")
                    .foregroundStyle(agySecondaryAccent)
                    .font(.system(size: 18))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 10) {
                        Text("实时测速完成：请求平均 \(rate(rec.requestTPS)) TPS")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(agyAccent)
                        if let visTPS = rec.visibleTPS {
                            Text("可见流式 \(rate(visTPS)) TPS")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(agySecondaryAccent)
                        }
                        if let thinkTPS = rec.thinkingTPS {
                            Text("思考阶段 \(rate(thinkTPS)) TPS")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("\(rec.responseModel ?? "未记录") · 总输出 \(number(rec.output)) token (思考 \(number(rec.reasoning)) + 可见 \(number(rec.visible))) · 首字/思考 \(seconds(rec.ttft)) · 流式 \(seconds(rec.stream))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("定位记录") { onSelectRecord(rec.id) }
                    .controlSize(.small)
                Button("关闭") { agy.benchmarkState = .idle }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
            .padding(12)
            .background(agySecondaryAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        case .failed(let message):
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 16))
                VStack(alignment: .leading, spacing: 2) {
                    Text("实时测速提示")
                        .font(.system(size: 12, weight: .semibold))
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                Spacer()
                Button("立即重试") { coordinator.runLiveBenchmark() }
                    .controlSize(.small)
                Button("关闭") { agy.benchmarkState = .idle }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
            .padding(12)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

struct AGYSectionView: View {
    @Environment(AGYStore.self) private var agy
    @Environment(ServerStatusStore.self) private var server
    @Environment(MonitorCoordinator.self) private var coordinator
    private let zoneID = DateZone.defaultIdentifier

    @State private var mode = AGYHistoryViewMode.requests
    @State private var range = GlobalDateRange.today
    @State private var chosenModel = "全部模型"
    @State private var selectedRequest: SpeedRecord?
    @State private var selectedTurn: TurnRecord?
    @State private var chosenModelSummary: String?

    private static let agyAccentNS = NSColor(red: 0.10, green: 0.49, blue: 0.45, alpha: 1.0)

    private static let requestColumns: [TableColumnSpec] = [
        TableColumnSpec(id: "time", title: "时间", width: 120, minWidth: 110, monospacedDigits: true),
        TableColumnSpec(id: "title", title: "聊天会话", width: 320, minWidth: 180, resizesWithTable: true),
        TableColumnSpec(id: "model", title: "上游节点", width: 230, minWidth: 160),
        TableColumnSpec(id: "reqTPS", title: "请求 TPS", width: 100, minWidth: 85, alignment: .right, monospacedDigits: true, isAccent: true)
    ]

    private static let turnColumns: [TableColumnSpec] = [
        TableColumnSpec(id: "time", title: "时间", width: 120, minWidth: 110, monospacedDigits: true),
        TableColumnSpec(id: "title", title: "聊天会话", width: 280, minWidth: 160, resizesWithTable: true),
        TableColumnSpec(id: "model", title: "模型", width: 185, minWidth: 130),
        TableColumnSpec(id: "output", title: "输出 token", width: 85, alignment: .right, monospacedDigits: true),
        TableColumnSpec(id: "turnTPS", title: "整轮 TPS", width: 80, alignment: .right, monospacedDigits: true, isAccent: true),
        TableColumnSpec(id: "modelTPS", title: "模型 TPS", width: 85, alignment: .right, monospacedDigits: true),
        TableColumnSpec(id: "sec", title: "耗时", width: 78, alignment: .right, monospacedDigits: true),
        TableColumnSpec(id: "reason", title: "思考", width: 72, alignment: .right, monospacedDigits: true)
    ]

    private var currentFilter: QueryFilter {
        QueryFilter(cutoff: DateZone.cutoff(range, zone: DateZone.zone(zoneID)), model: chosenModel, query: "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader
            statCards
            if !agy.activeTurns.isEmpty { activeSection(turns: agy.activeTurns) }
            filters
            chartSection.frame(height: 215)
            tableSection
                .frame(maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
            selectedDetails
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
        .onAppear { pushFilter(debounce: false) }
        .onChange(of: mode) { _, _ in pushFilter(debounce: false) }
        .onChange(of: range) { _, _ in pushFilter(debounce: false) }
        .onChange(of: chosenModel) { _, _ in pushFilter(debounce: false) }
        .onChange(of: zoneID) { _, _ in pushFilter(debounce: false) }
        .onChange(of: coordinator.dayKey) { _, _ in pushFilter(debounce: false) }
    }

    private func pushFilter(debounce: Bool) {
        coordinator.updateAGYFilter(mode: mode, filter: currentFilter, debounce: debounce)
    }

    var sectionHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("AGY")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(agyAccent, in: RoundedRectangle(cornerRadius: 5))
            Text("Antigravity")
                .font(.system(size: 15, weight: .bold))
            serverBadge
            Spacer()
        }
    }

    @ViewBuilder var serverBadge: some View {
        if server.status.connected {
            let plan = server.status.planName ?? "Local"
            let emailPart = server.status.email.map { " · \($0)" } ?? ""
            let primaryQuota = server.status.quotas.first(where: { $0.modelId.contains("gemini-3.8-flash") }) ?? server.status.quotas.first
            let quotaText = primaryQuota.map { " · \(Int(($0.remainingFraction * 100).rounded()))%" } ?? ""
            let helpLines = [server.status.email.map { "账号: \($0)" }] + server.status.quotas.map { "\($0.label): \(percent($0.remainingFraction))" }
            HStack(spacing: 5) {
                Circle().fill(Color.green).frame(width: 6, height: 6)
                Text("\(plan)\(emailPart)\(quotaText)")
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Color.green.opacity(0.12), in: Capsule())
            .help(helpLines.compactMap { $0 }.joined(separator: "\n"))
        }
    }

    var statCards: some View {
        HStack(spacing: 10) {
            let latest = agy.latest
            UnifiedStatTile(
                label: "最近请求 TPS",
                value: rate(latest?.requestTPS),
                detail: latest.map { "\($0.responseModel ?? "未记录") · \(dateText($0.timestamp, format: "HH:mm:ss")) · \(number($0.output)) tok" } ?? "—",
                prominent: true,
                tintColor: agyAccent
            )
            UnifiedStatTile(
                label: "\(range.rawValue) · 总 Token",
                value: number(agy.stats.grandTotalTokens),
                detail: "缓存率 \(percent(agy.stats.cacheHitRate))",
                tintColor: agyAccent
            )
        }
    }

    func activeSection(turns: [TurnRecord]) -> some View {
        let subCount = turns.filter { agy.subagentMeta($0.threadID) != nil }.count
        return VStack(alignment: .leading, spacing: 4) {
            Text(subCount > 0 ? "活动会话 (\(turns.count) · \(subCount) 子智能体)" : "活动会话 (\(turns.count))")
                .font(.system(size: 12, weight: .semibold))
            ForEach(turns) { turn in
                AGYActivityRow(turn: turn)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }

    var filters: some View {
        HStack(spacing: 10) {
            Picker("时间", selection: $range) {
                ForEach(GlobalDateRange.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .frame(width: 115)

            Picker("模型", selection: $chosenModel) {
                Text("全部模型").tag("全部模型")
                ForEach(agy.availableModels, id: \.self) { item in
                    Text(item).tag(item)
                }
            }
            .frame(width: 220)

            Spacer()
        }
    }

    @ViewBuilder var chartSection: some View {
        switch mode {
        case .requests:
            AGYRequestChartView(rows: agy.chartRequests, isToday: range == .today, loading: agy.loading, progress: agy.progress)
        case .turns:
            AGYTurnChartView(rows: agy.chartTurns, isToday: range == .today, loading: agy.loading, progress: agy.progress)
        case .models:
            AGYModelChartView(summaries: agy.modelSummaries)
        }
    }

    @ViewBuilder var tableSection: some View {
        switch mode {
        case .requests:
            let z = DateZone.zone(zoneID)
            let titles = agy.titles
            VirtualTableView<SpeedRecord>(
                columns: Self.requestColumns,
                version: agy.tableVersion * 31 + agy.titleGeneration,
                totalCount: agy.stats.requestCount,
                accentNSColor: Self.agyAccentNS,
                fetchPage: { offset, limit in coordinator.fetchAGYRequestPage(offset: offset, limit: limit) },
                rowID: { $0.id },
                cellValue: { r, colID in
                    switch colID {
                    case "time": return VirtualCellValue(dateText(r.timestamp, zone: z))
                    case "title":
                        let t = titles[r.threadID] ?? String(r.threadID.prefix(12))
                        return VirtualCellValue(t, tooltip: t)
                    case "model":
                        let display = r.responseModel ?? "未记录"
                        let tip = underlyingModelHelp(underlying: display, requested: r.model, response: r.responseModel, status: r.modelStatusText, label: r.label, account: r.accountEmail)
                        return VirtualCellValue(display, tooltip: tip, color: ModelCatalog.hasSingleLetterVariantSuffix(r.responseModel) ? .systemRed : .labelColor)
                    case "reqTPS": return VirtualCellValue(rate(r.requestTPS))
                    default: return VirtualCellValue("")
                    }
                },
                onSelect: { selectedRequest = $0 }
            )
        case .turns:
            let z = DateZone.zone(zoneID)
            let titles = agy.titles
            VirtualTableView<TurnRecord>(
                columns: Self.turnColumns,
                version: agy.tableVersion * 31 + agy.titleGeneration,
                totalCount: agy.stats.turnCount,
                accentNSColor: Self.agyAccentNS,
                fetchPage: { offset, limit in coordinator.fetchAGYTurnPage(offset: offset, limit: limit) },
                rowID: { $0.id },
                cellValue: { t, colID in
                    switch colID {
                    case "time": return VirtualCellValue(dateText(t.ended ?? t.lastActivity, zone: z))
                    case "title":
                        let name = titles[t.threadID] ?? String(t.threadID.prefix(12))
                        return VirtualCellValue(name, tooltip: name)
                    case "model":
                        let display = t.responseModel ?? "未记录"
                        let tip = underlyingModelHelp(underlying: display, requested: t.model, response: t.responseModel, status: t.modelStatusText, label: t.label, account: t.accountEmail)
                        return VirtualCellValue(display, tooltip: tip, color: ModelCatalog.hasSingleLetterVariantSuffix(t.responseModel) ? .systemRed : .labelColor)
                    case "output": return VirtualCellValue(number(t.output))
                    case "turnTPS": return VirtualCellValue(rate(t.turnTPS))
                    case "modelTPS": return VirtualCellValue(rate(t.modelTPS))
                    case "sec": return VirtualCellValue(seconds(t.duration))
                    case "reason": return VirtualCellValue(number(t.reasoning))
                    default: return VirtualCellValue("")
                    }
                },
                onSelect: { selectedTurn = $0 }
            )
        case .models:
            AGYModelSummaryTable(rows: agy.modelSummaries, selection: $chosenModelSummary)
        }
    }

    @ViewBuilder var selectedDetails: some View {
        if mode == .requests, let row = selectedRequest {
            let isVariant = ModelCatalog.hasSingleLetterVariantSuffix(row.responseModel)
            HStack(spacing: 16) {
                Text("上游响应 \(row.responseModel ?? "未记录") · 请求 \(row.model)\(row.accountEmail.map { " · \($0)" } ?? "")")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isVariant ? Color.red : .primary)
                Text("总消耗 \(number(row.totalTokens)) (输入 \(number(row.input)) + 缓存 \(number(row.cacheRead)) + 输出 \(number(row.output)))")
                    .font(.system(size: 11))
                Text("思考 \(number(row.reasoning)) + 可见 \(number(row.visible)) · 缓存率 \(percent(row.cacheHitRate))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("首字 \(seconds(row.ttft)) · 流式 \(seconds(row.stream))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("复制会话 ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.threadID, forType: .string)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 6)
        } else if mode == .turns, let row = selectedTurn {
            let isVariant = ModelCatalog.hasSingleLetterVariantSuffix(row.responseModel)
            HStack(spacing: 16) {
                Text("上游响应 \(row.responseModel ?? "未记录") · 请求 \(row.model)\(row.accountEmail.map { " · \($0)" } ?? "")")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isVariant ? Color.red : .primary)
                Text("总消耗 \(number(row.totalTokens)) (输入 \(number(row.input)) + 缓存 \(number(row.cacheRead)) + 输出 \(number(row.output)))")
                    .font(.system(size: 11))
                Text("\(row.requests) 次模型 · \(row.toolSteps) 次工具")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("模型 \(seconds(row.modelSeconds)) (\(rate(row.modelTPS)) TPS) · 整轮 \(seconds(row.duration)) (\(rate(row.turnTPS)) TPS)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("复制会话 ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.threadID, forType: .string)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 6)
        } else if mode == .models, let id = chosenModelSummary, let row = agy.modelSummaries.first(where: { $0.id == id }) {
            let isVariant = ModelCatalog.hasSingleLetterVariantSuffix(row.responseModel)
            HStack(spacing: 16) {
                Text("\(row.responseModel ?? "未记录") (请求 \(row.requestedModel)) · 总消耗 \(number(row.totalTokens))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isVariant ? Color.red : .primary)
                Text("\(row.requests) 次 · 思考 \(number(row.reasoning)) / 可见 \(number(row.visible)) · 缓存率 \(percent(row.cacheHitRate))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("加权 \(rate(row.weightedTPS)) · P50 \(rate(row.medianTPS)) · P90 \(rate(row.p90TPS)) · 峰值 \(rate(row.maxTPS))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 6)
        }
    }
}

private struct AGYRequestChartView: View {
    var rows: [SpeedRecord]
    var isToday: Bool
    var loading: Bool
    var progress: String

    var body: some View {
        if rows.isEmpty {
            Text(loading ? progress : "暂无记录")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let maxValue = rows.compactMap(\.requestTPS).max() ?? 400
            let upper = max(400.0, ceil(maxValue / 100.0) * 100.0)
            let tickStep: Double = upper <= 600 ? 50 : (upper <= 1200 ? 100 : 200)
            let yTicks = stride(from: 0.0, through: upper, by: tickStep).map { $0 }

            Chart(rows) { row in
                PointMark(
                    x: .value("时间", Date(timeIntervalSince1970: row.timestamp)),
                    y: .value("TPS", row.requestTPS ?? 0)
                )
                .foregroundStyle(by: .value("模型", row.responseModel ?? "未记录"))
                .symbolSize(22)
            }
            .chartYScale(domain: 0...upper)
            .chartYAxis {
                AxisMarks(position: .trailing, values: yTicks) { value in
                    let numeric = value.as(Double.self) ?? 0
                    let isMajor = numeric.truncatingRemainder(dividingBy: 100) == 0
                    AxisGridLine(
                        stroke: StrokeStyle(
                            lineWidth: isMajor ? 0.7 : 0.45,
                            dash: isMajor ? [] : [3, 3]
                        )
                    )
                    .foregroundStyle(Color.secondary.opacity(isMajor ? 0.35 : 0.20))
                    AxisTick(stroke: StrokeStyle(lineWidth: isMajor ? 0.8 : 0.5))
                    AxisValueLabel {
                        Text("\(Int(numeric))")
                            .font(.system(size: isMajor ? 10 : 9, weight: isMajor ? .medium : .regular, design: .monospaced))
                            .foregroundStyle(isMajor ? Color.secondary : Color.secondary.opacity(0.75))
                    }
                }
            }
            .chartYAxisLabel(position: .top, alignment: .trailing) {
                Text("TPS")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 6)) { value in
                    AxisGridLine()
                    AxisTick()
                    AxisValueLabel {
                        if let date = value.as(Date.self) {
                            Text(dateText(date.timeIntervalSince1970, format: isToday ? "HH:mm" : "MM-dd HH:mm"))
                        }
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.top, 4)
        }
    }
}

private struct AGYTurnChartView: View {
    var rows: [TurnRecord]
    var isToday: Bool
    var loading: Bool
    var progress: String

    var body: some View {
        if rows.isEmpty {
            Text(loading ? progress : "暂无记录")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Chart(rows) { row in
                PointMark(
                    x: .value("时间", Date(timeIntervalSince1970: row.ended ?? row.lastActivity)),
                    y: .value("TPS", row.modelTPS ?? row.turnTPS ?? 0)
                )
                .foregroundStyle(by: .value("模型", row.responseModel ?? "未记录"))
                .symbolSize(24)
            }
            .chartYAxisLabel("TPS")
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 6)) { value in
                    AxisGridLine()
                    AxisTick()
                    AxisValueLabel {
                        if let date = value.as(Date.self) {
                            Text(dateText(date.timeIntervalSince1970, format: isToday ? "HH:mm" : "MM-dd HH:mm"))
                        }
                    }
                }
            }
            .padding(.horizontal, 6)
        }
    }
}

private struct AGYModelChartView: View {
    var summaries: [ModelSummaryRecord]

    var body: some View {
        let valid = summaries.filter { ($0.weightedTPS ?? 0) > 0 }
        if valid.isEmpty {
            Text("暂无记录")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Chart(valid) { item in
                let isVariant = ModelCatalog.hasSingleLetterVariantSuffix(item.responseModel)
                BarMark(
                    x: .value("TPS", item.weightedTPS ?? 0),
                    y: .value("模型", item.responseModel ?? "未记录")
                )
                .foregroundStyle(isVariant ? Color.red : agyAccent)
                .annotation(position: .trailing) {
                    Text("\(rate(item.weightedTPS)) (P90 \(rate(item.p90TPS)))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .chartXAxisLabel("TPS")
            .padding(.horizontal, 6)
        }
    }
}

struct AGYModelSummaryTable: View {
    var rows: [ModelSummaryRecord]
    @Binding var selection: String?

    var body: some View {
        Table(rows, selection: $selection) {
            TableColumn("上游响应") { row in
                let isVariant = ModelCatalog.hasSingleLetterVariantSuffix(row.responseModel)
                Text(row.responseModel ?? "未记录")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isVariant ? Color.red : .primary)
                    .lineLimit(1)
                    .help("上游响应: \(row.responseModel ?? "未记录") · 请求: \(row.requestedModel)")
            }.width(210)
            TableColumn("请求模型") { row in
                Text(row.requestedModel)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(underlyingModelHelp(underlying: row.responseModel ?? "未记录", requested: row.requestedModel, response: row.responseModel, status: row.modelStatusText, label: row.label, account: nil))
            }.width(195)
            TableColumn("请求数") {
                Text(number($0.requests)).monospacedDigit().font(.system(size: 11))
            }.width(55)
            TableColumn("总消耗 Token") {
                Text(number($0.totalTokens))
                    .monospacedDigit()
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(red: 0.11, green: 0.38, blue: 0.72))
                    .help("总消耗 \($0.totalTokens) = 未缓存输入 \($0.input) + 缓存读取 \($0.cacheRead) + 输出 \($0.output) · 计费 \($0.billableTokens)")
            }.width(95)
            TableColumn("总输出 Token") {
                Text("\(number($0.output)) (\(number($0.reasoning))/\(number($0.visible)))")
                    .monospacedDigit()
                    .font(.system(size: 11))
            }.width(110)
            TableColumn("加权平均 TPS") {
                Text(rate($0.weightedTPS))
                    .monospacedDigit()
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(agyAccent)
            }.width(85)
            TableColumn("P50 / P90 / 峰值") {
                Text("\(rate($0.medianTPS)) / \(rate($0.p90TPS)) / \(rate($0.maxTPS))")
                    .monospacedDigit()
                    .font(.system(size: 11))
                    .foregroundStyle(agySecondaryAccent)
            }.width(120)
            TableColumn("可见流式 TPS") {
                Text(rate($0.visibleTPS)).monospacedDigit().font(.system(size: 11))
            }.width(80)
            TableColumn("平均首字 TTFT") {
                Text(seconds($0.avgTTFT)).monospacedDigit().font(.system(size: 11))
            }.width(80)
            TableColumn("缓存命中率") {
                Text(percent($0.cacheHitRate)).monospacedDigit().font(.system(size: 11))
            }.width(70)
        }
        .frame(minHeight: 190)
    }
}
