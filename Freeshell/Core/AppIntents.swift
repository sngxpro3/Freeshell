import Foundation
import FreeshellKit
#if canImport(AppIntents)
import AppIntents

/// App Intents / 快捷指令（iOS 16+ 门控，低版本不注册）。
/// 标题文案走 Localizable.strings，中英双语。
@available(iOS 16.0, *)
struct OpenFreeshellIntent: AppIntent {
    static var title: LocalizedStringResource = "intent.open.title"
    static var description = IntentDescription("intent.open.description")
    static var openAppWhenRun: Bool = true
    func perform() async throws -> some IntentResult {
        .result()
    }
}

@available(iOS 16.0, *)
struct HostStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "intent.status.title"
    static var description = IntentDescription("intent.status.description")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let snapshot = WidgetSnapshotStore().load()
        guard let snapshot, let first = snapshot.hosts.first else {
            return .result(dialog: IntentDialog(stringLiteral: L10n.t("intent.status.empty")))
        }
        let cpu = first.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "--"
        let mem = first.memoryPercent.map { String(format: "%.0f%%", $0) } ?? "--"
        let text = L10n.tf("intent.status.summary", first.name, cpu, mem)
        return .result(dialog: IntentDialog(stringLiteral: text))
    }
}

@available(iOS 16.0, *)
struct FreeshellShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenFreeshellIntent(),
                    phrases: ["Open \(.applicationName)", "打开 \(.applicationName)"],
                    shortTitle: "intent.open.title",
                    systemImageName: "terminal")
        AppShortcut(intent: HostStatusIntent(),
                    phrases: ["\(.applicationName) server status", "\(.applicationName) 服务器状态"],
                    shortTitle: "intent.status.title",
                    systemImageName: "chart.bar")
    }
}
#endif
