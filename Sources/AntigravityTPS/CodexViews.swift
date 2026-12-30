import AppKit
import SwiftUI
import Charts
import TPSCore

enum CodexHistoryViewMode: String, CaseIterable {
    case requests = "每次请求"
    case turns = "完整轮次"
}

struct CodexSectionView: View {
    @Environment(CodexStore.self) private var codex
    @Environment(MonitorCoordinator.self) private var coordinator
    private let zoneID = DateZone.defaultIdentifier

    @State private var mode = CodexHistoryViewMode.requests
    @State private var range = GlobalDateRange.today
    @State private var chosenModel = "全部模型"
    @State private var selectedRequest: CodexSpeedRecord?
    @State private var selectedTurn: CodexTurnRecord?

    private static let codexAccentNS = NSColor(red: 0.10, green: 0.49, blue: 0.45, alpha: 1.0)

    private static let requestColumns: [TableColumnSpec] = [
        TableColumnSpec(id: "time", title: "时间", width: 120, minWidth: 110, monospacedDigits: true),
        TableColumnSpec(id: "title", title: "聊天会话", width: 280, minWidth: 160, resizesWithTable: true),
        TableColumnSpec(id: "model", title: "模型", width: 155, minWidth: 120),
        TableColumnSpec(id: "output", title: "输出 token", width: 88, alignment: .right, monospacedDigits: true),
        TableColumnSpec(id: "reqTPS", title: "请求 TPS", width: 85, alignment: .right, monospacedDigits: true, isAccent: true),
        TableColumnSpec(id: "genTPS", title: "生成区间 TPS", width: 98, alignment: .right, monospacedDigits: true),
        TableColumnSpec(id: "sec", title: "耗时", width: 80, alignment: .right, monospacedDigits: true),
        TableColumnSpec(id: "reason", title: "思考", width: 75, alignment: .right, monospacedDigits: true)
    ]

    private static let turnColumns: [TableColumnSpec] = [
        TableColumnSpec(id: "time", title: "时间", width: 120, minWidth: 110, monospacedDigits: true),
        TableColumnSpec(id: "title", title: "聊天会话", width: 280, minWidth: 160, resizesWithTable: true),
        TableColumnSpec(id: "model", title: "模型", width: 155, minWidth: 120),
        TableColumnSpec(id: "output", title: "输出 token", width: 88, alignment: .right, monospacedDigits: true),
        TableColumnSpec(id: "tps", title: "整轮 TPS", width: 85, alignment: .right, monospacedDigits: true, isAccent: true),
        TableColumnSpec(id: "ttft", title: "首字等待", width: 92, alignment: .right, monospacedDigits: true),
        TableColumnSpec(id: "sec", title: "耗时", width: 80, alignment: .right, monospacedDigits: true),
        TableColumnSpec(id: "reason", title: "思考", width: 75, alignment: .right, monospacedDigits: true)
    ]

    private var currentFilter: QueryFilter {
        QueryFilter(cutoff: DateZone.cutoff(range, zone: DateZone.zone(zoneID)), model: chosenModel, query: "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader
            statCards
            if !codex.activeTurns.isEmpty {
                CodexActivityView(turns: codex.activeTurns)
            }
            filters
            chartSection.frame(height: 140)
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
        coordinator.updateCodexFilter(mode: mode, filter: currentFilter, debounce: debounce)
    }

    var sectionHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("CDX")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(codexAccent, in: RoundedRectangle(cornerRadius: 5))
            Text("Codex")
                .font(.system(size: 15, weight: .bold))
            HStack(spacing: 4) {
                Circle().fill(Color.green).frame(width: 6, height: 6)
                Text("\(codex.files) 文件")
                    .font(.system(size: 10, weight: .medium))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.green.opacity(0.12), in: Capsule())
            Spacer()
        }
    }

    var statCards: some View {
        HStack(spacing: 10) {
            let latest = codex.latest
            UnifiedStatTile(
                label: "最近请求 TPS",
                value: rate(latest?.requestTPS),
                detail: latest.map { "\($0.model) · \(dateText($0.ended, format: "HH:mm:ss")) · \(number($0.output)) tok" } ?? "—",
                prominent: true,
                tintColor: codexAccent
            )
            UnifiedStatTile(
                label: "\(range.rawValue) · \(mode == .requests ? "加权 TPS" : "整轮 TPS")",
                value: rate(mode == .requests ? codex.stats.weightedRequestTPS : codex.stats.weightedTurnTPS),
                detail: mode == .requests ? "\(codex.stats.validRequestCount) / \(codex.stats.requestCount)" : "\(codex.stats.turnCount) 轮",
                tintColor: codexAccent
            )
            UnifiedStatTile(
                label: "\(range.rawValue) · 总 Token",
                value: number(codex.stats.usageTotalTokens),
                detail: codex.loading ? codex.progress : "\(number(codex.stats.usageRequestCount)) 次",
                tintColor: codexAccent
            )
        }
    }

    var filters: some View {
        HStack(spacing: 10) {
            Picker("视图", selection: $mode) {
                ForEach(CodexHistoryViewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 190)

            Picker("时间", selection: $range) {
                ForEach(GlobalDateRange.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .frame(width: 115)

            Picker("模型", selection: $chosenModel) {
                Text("全部模型").tag("全部模型")
                ForEach(codex.availableModels, id: \.self) { item in
                    Text(item).tag(item)
                }
            }
            .frame(width: 220)

            Spacer()
        }
    }

    var chartSection: some View {
        CodexChartView(rows: codex.chartRequests, isToday: range == .today, loading: codex.loading, progress: codex.progress)
    }

    @ViewBuilder var tableSection: some View {
        let z = DateZone.zone(zoneID)
        let titles = codex.titles
        switch mode {
        case .requests:
            VirtualTableView<CodexSpeedRecord>(
                columns: Self.requestColumns,
                version: codex.tableVersion,
                totalCount: codex.stats.requestCount,
                accentNSColor: Self.codexAccentNS,
                fetchPage: { offset, limit in coordinator.fetchCodexRequestPage(offset: offset, limit: limit) },
                rowID: { $0.id },
                cellValue: { r, colID in
                    switch colID {
                    case "time": return VirtualCellValue(dateText(r.ended, zone: z))
                    case "title":
                        let t = titles[r.threadID].flatMap { $0.isEmpty ? nil : $0 } ?? String(r.threadID.prefix(12))
                        return VirtualCellValue(t, tooltip: t)
                    case "model": return VirtualCellValue(r.model)
                    case "output": return VirtualCellValue(number(r.output))
                    case "reqTPS": return VirtualCellValue(rate(r.requestTPS))
                    case "genTPS": return VirtualCellValue(rate(r.generationTPS))
                    case "sec": return VirtualCellValue(seconds(r.requestSeconds))
                    case "reason": return VirtualCellValue(number(r.reasoning))
                    default: return VirtualCellValue("")
                    }
                },
                onSelect: { selectedRequest = $0 }
            )
        case .turns:
            VirtualTableView<CodexTurnRecord>(
                columns: Self.turnColumns,
                version: codex.tableVersion,
                totalCount: codex.stats.turnCount,
                accentNSColor: Self.codexAccentNS,
                fetchPage: { offset, limit in coordinator.fetchCodexTurnPage(offset: offset, limit: limit) },
                rowID: { $0.id },
                cellValue: { t, colID in
                    switch colID {
                    case "time": return VirtualCellValue(dateText(t.ended ?? t.started, zone: z))
                    case "title":
                        let name = titles[t.threadID].flatMap { $0.isEmpty ? nil : $0 } ?? String(t.threadID.prefix(12))
                        return VirtualCellValue(name, tooltip: name)
                    case "model": return VirtualCellValue(t.model)
                    case "output": return VirtualCellValue(number(t.output))
                    case "tps": return VirtualCellValue(rate(t.tps))
                    case "ttft": return VirtualCellValue(seconds(t.ttft))
                    case "sec": return VirtualCellValue(seconds(t.duration))
                    case "reason": return VirtualCellValue(number(t.reasoning))
                    default: return VirtualCellValue("")
                    }
                },
                onSelect: { selectedTurn = $0 }
            )
        }
    }

    @ViewBuilder var selectedDetails: some View {
        if mode == .requests, let row = selectedRequest {
            HStack(spacing: 16) {
                Text("思考 \(number(row.reasoning)) / 输出 \(number(row.output))").font(.system(size: 11))
                Text("生成区间 \(seconds(row.generationSeconds))").font(.system(size: 11))
                Text("请求平均 \(rate(row.requestTPS)) TPS（估算，含首字等待）").font(.system(size: 11))
                Spacer()
                Button("打开聊天") { openChat(row.threadID) }
            }.padding(.horizontal, 5)
        } else if mode == .turns, let row = selectedTurn {
            HStack {
                Text("思考 \(number(row.reasoning)) / 输出 \(number(row.output)) · \(row.requests) 次请求 · \(row.status)").font(.system(size: 11))
                Spacer()
                Button("打开聊天") { openChat(row.threadID) }
            }.padding(.horizontal, 5)
        }
    }

    func openChat(_ id: String) {
        if let url = URL(string: "codex://threads/\(id)") { NSWorkspace.shared.open(url) }
    }
}

private struct CodexChartView: View {
    var rows: [CodexSpeedRecord]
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
                    x: .value("时间", Date(timeIntervalSince1970: row.ended)),
                    y: .value("TPS", row.requestTPS ?? 0)
                )
                .foregroundStyle(by: .value("模型", row.model))
                .symbolSize(20)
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
            .padding(.horizontal, 4)
        }
    }
}

struct CodexActivityView: View {
    @Environment(CodexStore.self) private var codex
    var turns: [CodexTurnRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("活动会话 (\(turns.count))")
                .font(.system(size: 11, weight: .semibold))
            ForEach(turns) { turn in
                CodexActivityRow(turn: turn, title: codex.title(turn.threadID))
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct CodexActivityRow: View {
    @Environment(MonitorClock.self) private var clock
    var turn: CodexTurnRecord
    var title: String

    var body: some View {
        let age = max(0, clock.now - turn.lastActivity)
        let elapsed = max(0.001, clock.now - turn.started)
        HStack(spacing: 12) {
            Circle().fill(age < 120 ? codexAccent : Color.orange).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text("\(turn.model) · \(turn.effort) · \(age < 120 ? "进行中" : "等待日志更新")")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text("\(rate(Double(turn.output) / elapsed)) TPS")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("本轮已结算 \(number(turn.output)) token / \(Int(elapsed)) s")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
