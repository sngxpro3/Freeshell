import Foundation

/// 主 App 与 Widget 共享设置（App Group UserDefaults）。
/// 组 ID 运行时自动适配证书已授权组（AppGroupResolver），不再写死
/// 默认组；无可用组时 defaults 为 nil、读写静默降级，UI 以
/// isAppGroupAvailable 明示。目前同步界面语言选择，使小组件跟随
/// App 内手动语言而非只跟系统。
public enum SharedSettings {
    public static let languageKey = "freeshell.language"

    /// 当前选定的 App Group；nil 表示无可用组（降级中）。
    public static var selectedAppGroupID: String? {
        AppGroupResolver.selectedGroupID
    }

    /// App Group 是否可用（设置页自检 / UI 降级提示用）。
    public static var isAppGroupAvailable: Bool {
        AppGroupResolver.isAppGroupAvailable
    }

    /// 共享 defaults（供 Shared 层待办等共用同一选组逻辑）；
    /// 无可用组时 nil，不要回退 standard 冒充共享。
    public static var sharedDefaults: UserDefaults? {
        AppGroupResolver.sharedDefaults
    }

    private static var defaults: UserDefaults? { sharedDefaults }

    /// 主 App 写入语言选择（system / zh-Hans / zh-Hant / en）。
    public static func setLanguage(_ language: String) {
        defaults?.set(language, forKey: languageKey)
    }

    /// Widget 读取语言选择；未设置时返回 system。
    public static var language: String {
        defaults?.string(forKey: languageKey) ?? "system"
    }

    // MARK: - 待执行动作（快捷指令/控制中心 -> 主 App）

    public static let pendingHostIDKey = "freeshell.pendingHostID"
    public static let pendingCommandKey = "freeshell.pendingCommand"
    /// 原子待办：hostID/command/createdAt 打包进单个键一次写入，
    /// 避免两键先后写被另一进程读到半成品；带时间戳可过期。
    public static let pendingActionKey = "freeshell.pendingAction.v2"

    private struct PendingPayload: Codable {
        var hostID: String
        var command: String?
        var createdAt: TimeInterval
    }

    public static func setPendingAction(hostID: String, command: String?,
                                        now: Date = Date()) {
        guard UUID(uuidString: hostID) != nil else { return }
        let payload = PendingPayload(
            hostID: hostID,
            command: command.map { String($0.prefix(2000)) },
            createdAt: now.timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(payload) {
            defaults?.set(data, forKey: pendingActionKey)
        }
        // 清除旧两键格式，避免旧通道残留被重复消费。
        defaults?.removeObject(forKey: pendingHostIDKey)
        defaults?.removeObject(forKey: pendingCommandKey)
    }

    public static func clearPendingAction() {
        defaults?.removeObject(forKey: pendingActionKey)
        defaults?.removeObject(forKey: pendingHostIDKey)
        defaults?.removeObject(forKey: pendingCommandKey)
    }

    /// 取出并清除待执行动作。过期（>10 分钟）或时间异常直接丢弃；
    /// 旧格式无时间戳无法判新旧，同样丢弃不执行。
    public static func consumePendingAction(now: Date = Date())
        -> (hostID: String, command: String?)? {
        let data = defaults?.data(forKey: pendingActionKey)
        clearPendingAction()
        guard let data,
              let payload = try? JSONDecoder().decode(PendingPayload.self, from: data),
              UUID(uuidString: payload.hostID) != nil,
              !PendingActionPolicy.isExpired(
                createdAt: Date(timeIntervalSince1970: payload.createdAt), now: now)
        else { return nil }
        return (payload.hostID, payload.command)
    }

    /// 有效语言代码：手动选择优先，其次系统偏好。
    public static var effectiveLanguageCode: String {
        effectiveLanguageCode(selection: language)
    }

    /// 有效语言代码判定（主 App / 小组件 / 预置播种共用同一逻辑）。
    /// - 手动选择 zh-Hans / zh-Hant / en 时直接采用；
    /// - 跟随系统时按偏好顺序匹配：繁体（zh-Hant 及 zh-TW / zh-HK / zh-MO）
    ///   返回 zh-Hant，其余中文（zh / zh-Hans / zh-CN 等）返回 zh-Hans，
    ///   英文返回 en；都不匹配时回退 en。
    public static func effectiveLanguageCode(
        selection: String,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String {
        switch selection {
        case "zh-Hans", "zh-Hant", "en":
            return selection
        default:
            break
        }
        for preferred in preferredLanguages {
            let code = preferred.lowercased()
            if code.hasPrefix("zh") {
                if code.contains("hant") || code.contains("-tw")
                    || code.contains("-hk") || code.contains("-mo") {
                    return "zh-Hant"
                }
                return "zh-Hans"
            }
            if code.hasPrefix("en") {
                return "en"
            }
        }
        return "en"
    }
}
