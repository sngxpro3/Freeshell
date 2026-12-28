import Foundation

/// 一条预置常用命令片段。名称/说明/分组只存本地化 key，播种时由 App 按当前语言解析成文案，
/// 之后与用户自定义片段一样是普通用户数据（可编辑、可删除，不随界面语言切换改名）。
public struct PresetSnippet: Equatable {
    /// 稳定 ID：跨版本/跨设备不变，用于补种去重；用户删除后靠 seededIDs 记录不再补回。
    public var id: UUID
    public var nameKey: String
    public var detailKey: String
    public var groupKey: String
    public var command: String

    public init(id: UUID, nameKey: String, detailKey: String, groupKey: String, command: String) {
        self.id = id
        self.nameKey = nameKey
        self.detailKey = detailKey
        self.groupKey = groupKey
        self.command = command
    }
}

/// 预置片段目录与版本化补种合并。
///
/// 补种规则（老用户升级时也能拿到新预置，且不打扰已有数据）：
/// - 每条预置只播种一次：播种过的 ID 记在 seededIDs 里（App 侧存 UserDefaults）；
/// - 已有片段中存在相同 ID（导入过配置）或相同命令（用户自己建过同类）时跳过添加，只记为已播种；
/// - 用户删掉某条预置后不会被补回（seededIDs 里已有记录）；
/// - 未来新增预置时往 all 里追加新条目即可，老用户下次启动自动补种新增的那几条。
public enum PresetSnippets {
    public static let all: [PresetSnippet] = [
        PresetSnippet(id: UUID(uuidString: "F5EE0001-0000-4000-8000-000000000001")!,
                      nameKey: "snippet.preset.overview.name",
                      detailKey: "snippet.preset.overview.detail",
                      groupKey: "snippet.preset.group.system",
                      command: "hostname; uptime; free -h; df -h"),
        PresetSnippet(id: UUID(uuidString: "F5EE0002-0000-4000-8000-000000000002")!,
                      nameKey: "snippet.preset.disk-ranking.name",
                      detailKey: "snippet.preset.disk-ranking.detail",
                      groupKey: "snippet.preset.group.system",
                      command: "df -h; du -xhd1 / 2>/dev/null | sort -hr | head -20"),
        PresetSnippet(id: UUID(uuidString: "F5EE0003-0000-4000-8000-000000000003")!,
                      nameKey: "snippet.preset.top-memory.name",
                      detailKey: "snippet.preset.top-memory.detail",
                      groupKey: "snippet.preset.group.system",
                      command: "ps aux --sort=-%mem | head -15"),
        PresetSnippet(id: UUID(uuidString: "F5EE0004-0000-4000-8000-000000000004")!,
                      nameKey: "snippet.preset.top-cpu.name",
                      detailKey: "snippet.preset.top-cpu.detail",
                      groupKey: "snippet.preset.group.system",
                      command: "ps aux --sort=-%cpu | head -15"),
        PresetSnippet(id: UUID(uuidString: "F5EE0005-0000-4000-8000-000000000005")!,
                      nameKey: "snippet.preset.listening-ports.name",
                      detailKey: "snippet.preset.listening-ports.detail",
                      groupKey: "snippet.preset.group.network",
                      command: "ss -tulnp"),
        PresetSnippet(id: UUID(uuidString: "F5EE0006-0000-4000-8000-000000000006")!,
                      nameKey: "snippet.preset.port-process.name",
                      detailKey: "snippet.preset.port-process.detail",
                      groupKey: "snippet.preset.group.network",
                      command: "ss -tulnp | grep {{port}}"),
        PresetSnippet(id: UUID(uuidString: "F5EE0007-0000-4000-8000-000000000007")!,
                      nameKey: "snippet.preset.docker-stats.name",
                      detailKey: "snippet.preset.docker-stats.detail",
                      groupKey: "snippet.preset.group.docker",
                      command: "docker stats --no-stream"),
        PresetSnippet(id: UUID(uuidString: "F5EE0008-0000-4000-8000-000000000008")!,
                      nameKey: "snippet.preset.docker-logs.name",
                      detailKey: "snippet.preset.docker-logs.detail",
                      groupKey: "snippet.preset.group.docker",
                      command: "docker logs --tail=200 {{container}}"),
        PresetSnippet(id: UUID(uuidString: "F5EE0009-0000-4000-8000-000000000009")!,
                      nameKey: "snippet.preset.service-status.name",
                      detailKey: "snippet.preset.service-status.detail",
                      groupKey: "snippet.preset.group.system",
                      command: "systemctl status {{service}} --no-pager"),
        PresetSnippet(id: UUID(uuidString: "F5EE000A-0000-4000-8000-00000000000A")!,
                      nameKey: "snippet.preset.service-logs.name",
                      detailKey: "snippet.preset.service-logs.detail",
                      groupKey: "snippet.preset.group.logs",
                      command: "journalctl -u {{service}} -n 200 --no-pager"),
        PresetSnippet(id: UUID(uuidString: "F5EE000B-0000-4000-8000-00000000000B")!,
                      nameKey: "snippet.preset.system-errors.name",
                      detailKey: "snippet.preset.system-errors.detail",
                      groupKey: "snippet.preset.group.logs",
                      command: "journalctl -p err -n 100 --no-pager"),
        PresetSnippet(id: UUID(uuidString: "F5EE000C-0000-4000-8000-00000000000C")!,
                      nameKey: "snippet.preset.upgradable.name",
                      detailKey: "snippet.preset.upgradable.detail",
                      groupKey: "snippet.preset.group.system",
                      command: "apt update && apt list --upgradable"),
        PresetSnippet(id: UUID(uuidString: "F5EE000D-0000-4000-8000-00000000000D")!,
                      nameKey: "snippet.preset.public-ip.name",
                      detailKey: "snippet.preset.public-ip.detail",
                      groupKey: "snippet.preset.group.network",
                      command: "curl -s ifconfig.me; echo")
    ]

    /// 把尚未播种的预置合并进已有片段。resolve 把本地化 key 解析成当前语言文案。
    /// 返回合并后的片段、更新后的 seededIDs 与本次实际新增条数；不修改、不删除任何已有片段。
    public static func merge(into existing: [Snippet],
                             seededIDs: Set<UUID>,
                             resolve: (String) -> String) -> (snippets: [Snippet], seededIDs: Set<UUID>, added: Int) {
        var result = existing
        var seeded = seededIDs
        var added = 0
        let existingIDs = Set(existing.map { $0.id })
        var existingCommands = Set(existing.map { normalized($0.command) })
        for preset in all where !seeded.contains(preset.id) {
            seeded.insert(preset.id)
            if existingIDs.contains(preset.id) || existingCommands.contains(normalized(preset.command)) {
                continue
            }
            result.append(Snippet(id: preset.id,
                                  name: resolve(preset.nameKey),
                                  command: preset.command,
                                  group: resolve(preset.groupKey),
                                  variables: DefaultSnippetEngine().variables(in: preset.command),
                                  detail: resolve(preset.detailKey)))
            existingCommands.insert(normalized(preset.command))
            added += 1
        }
        return (result, seeded, added)
    }

    private static func normalized(_ command: String) -> String {
        command.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
