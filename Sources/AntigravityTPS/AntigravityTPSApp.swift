import AppKit
import SwiftUI
import TPSCore
import TPSCollectors

enum EngineTab: String, CaseIterable, Identifiable {
    case antigravity, codex
    var id: String { rawValue }
    var title: String { self == .antigravity ? "Antigravity" : "Codex" }
    var iconName: String { self == .antigravity ? "sparkles" : "terminal" }
}

struct MonitorView: View {
    @Environment(MonitorCoordinator.self) private var coordinator
    @Environment(AGYStore.self) private var agy
    @Environment(CodexStore.self) private var codex
    @Environment(\.openWindow) private var openWindow
    @AppStorage("selectedEngineTab") private var selectedTab: EngineTab = .antigravity
    private let zoneID = DateZone.defaultIdentifier

    var body: some View {
        VStack(spacing: 0) {
            topGlobalHeader
            Divider()

            VStack(alignment: .leading, spacing: 8) {
                switch selectedTab {
                case .antigravity:
                    AGYSectionView()
                case .codex:
                    CodexSectionView()
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 1120, minHeight: 780)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { coordinator.openWindowHandler = { id in openWindow(id: id) } }
    }

    var topGlobalHeader: some View {
        HStack(alignment: .center, spacing: 14) {
            Text("Antigravity TPS")
                .font(.system(size: 20, weight: .bold, design: .rounded))

            Picker("监控引擎", selection: $selectedTab) {
                ForEach(EngineTab.allCases) { tab in
                    Label(tab.title, systemImage: tab.iconName).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 240)

            Spacer()

            Button("刷新") {
                coordinator.refreshAll()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    lazy var coordinator = MonitorCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func showWindow() {
        coordinator.openWindow("monitor")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWindow() }
        return true
    }
}

@main
struct AntigravityTPSApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Window("Antigravity TPS", id: "monitor") {
            MonitorView()
                .environment(delegate.coordinator)
                .environment(delegate.coordinator.agy)
                .environment(delegate.coordinator.codex)
                .environment(delegate.coordinator.server)
                .environment(delegate.coordinator.clock)
        }
        .defaultSize(width: 1260, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("实时 TPS") {
                Button("打开 Antigravity / Codex 实时 TPS") { delegate.coordinator.openWindow("monitor") }
                Button("重新统计全部") { delegate.coordinator.refreshAll() }.keyboardShortcut("r")
            }
        }
    }
}
