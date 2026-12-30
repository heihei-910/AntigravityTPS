import AppKit
import SwiftUI
import TPSCore

let agyAccent = Color(red: 0.10, green: 0.49, blue: 0.45)
let agySecondaryAccent = Color(red: 0.09, green: 0.62, blue: 0.52)
let codexAccent = Color(red: 0.10, green: 0.49, blue: 0.45)

/// Caches one derived value per view so filters only recompute when inputs actually change.
final class Memo<Key: Equatable, Value> {
    private var key: Key?
    private var value: Value?

    func get(_ key: Key, _ make: () -> Value) -> Value {
        if let value, self.key == key { return value }
        let fresh = make()
        self.key = key
        value = fresh
        return fresh
    }
}

struct FilterKey: Equatable {
    var generation: Int
    var titles: Int
    var cutoff: Double
    var model: String
    var query: String
}

struct MonitorTime: View {
    @Environment(MonitorClock.self) private var clock

    var body: some View {
        Text("\(dateText(clock.now, format: "HH:mm:ss")) \(DateZone.label())")
    }
}

struct UnifiedStatTile: View {
    var label: String
    var value: String
    var detail: String
    var prominent = false
    var tintColor: Color = agyAccent

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: prominent ? 32 : 24, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(prominent ? tintColor : .primary)
                .lineLimit(1)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }
}

func underlyingModelPair(underlying: String, requested: String, response: String?) -> String {
    guard let response, !response.isEmpty, response != requested else { return underlying }
    return "\(response) (请求 \(requested))"
}

func underlyingModelHelp(underlying: String, requested: String, response: String?, status: String, label: String, account: String?) -> String {
    let accountPart = account.map { " · 账号: \($0)" } ?? ""
    return "底层基座: \(underlying) · 请求: \(requested) · 上游响应: \(response ?? "未记录") (\(status)) · 显式: \(label)\(accountPart)"
}

func saveCSV(suggestedName: String, content: String) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = suggestedName
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
        try content.write(to: url, atomically: true, encoding: .utf8)
    } catch {
        let alert = NSAlert(error: error)
        alert.runModal()
    }
}
