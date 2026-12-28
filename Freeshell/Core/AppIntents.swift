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


// MARK: - 参数化：指定主机连接 / 在指定主机跑命令

/// 主机实体：从 App 数据文件读取主机列表供快捷指令选择。
@available(iOS 16.0, *)
struct HostEntity: AppEntity {
    var id: String
    var name: String
    var hostname: String

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "intent.host.entity"
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(hostname)")
    }
    static var defaultQuery = HostEntityQuery()
}

@available(iOS 16.0, *)
struct HostEntityQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [HostEntity] {
        Self.loadHosts().filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [HostEntity] {
        Self.loadHosts()
    }

    /// 只读主机元数据（id/名称/地址），不读凭据。
    static func loadHosts() -> [HostEntity] {
        struct DataFile: Decodable {
            struct Host: Decodable {
                var id: UUID
                var name: String
                var hostname: String
            }
            var hosts: [Host]
        }
        let url = FileManager.default.urls(for: .documentDirectory,
                                           in: .userDomainMask).first!
            .appendingPathComponent("freeshell-data.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(DataFile.self, from: data)
        else { return [] }
        return decoded.hosts.map {
            HostEntity(id: $0.id.uuidString,
                       name: $0.name.isEmpty ? $0.hostname : $0.name,
                       hostname: $0.hostname)
        }
    }
}

@available(iOS 16.0, *)
struct ConnectHostIntent: AppIntent {
    static var title: LocalizedStringResource = "intent.connect.title"
    static var description = IntentDescription("intent.connect.description")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "intent.host.parameter")
    var host: HostEntity

    func perform() async throws -> some IntentResult {
        SharedSettings.setPendingAction(hostID: host.id, command: nil)
        return .result()
    }
}

@available(iOS 16.0, *)
struct RunCommandIntent: AppIntent {
    static var title: LocalizedStringResource = "intent.run.title"
    static var description = IntentDescription("intent.run.description")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "intent.host.parameter")
    var host: HostEntity

    @Parameter(title: "intent.command.parameter")
    var command: String

    func perform() async throws -> some IntentResult {
        SharedSettings.setPendingAction(hostID: host.id, command: command)
        return .result()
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
        AppShortcut(intent: ConnectHostIntent(),
                    phrases: ["Connect with \(.applicationName)",
                              "用 \(.applicationName) 连接服务器"],
                    shortTitle: "intent.connect.title",
                    systemImageName: "terminal")
    }
}
#endif
