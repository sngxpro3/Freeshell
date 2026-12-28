import Foundation

/// 主 App 与 Widget 共享设置（App Group UserDefaults）。
/// 目前同步界面语言选择，使小组件跟随 App 内手动语言而非只跟系统。
public enum SharedSettings {
    public static let languageKey = "freeshell.language"

    private static var defaults: UserDefaults? {
        UserDefaults(suiteName: WidgetSnapshotStore.defaultAppGroupID)
    }

    /// 主 App 写入语言选择（system / zh-Hans / en）。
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

    public static func setPendingAction(hostID: String, command: String?) {
        defaults?.set(hostID, forKey: pendingHostIDKey)
        if let command {
            defaults?.set(command, forKey: pendingCommandKey)
        } else {
            defaults?.removeObject(forKey: pendingCommandKey)
        }
    }

    /// 取出并清除待执行动作。
    public static func consumePendingAction() -> (hostID: String, command: String?)? {
        guard let hostID = defaults?.string(forKey: pendingHostIDKey) else {
            return nil
        }
        let command = defaults?.string(forKey: pendingCommandKey)
        defaults?.removeObject(forKey: pendingHostIDKey)
        defaults?.removeObject(forKey: pendingCommandKey)
        return (hostID, command)
    }

    /// 有效语言代码：手动选择优先，其次系统偏好。
    public static var effectiveLanguageCode: String {
        switch language {
        case "zh-Hans": return "zh-Hans"
        case "en": return "en"
        default:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.hasPrefix("zh") ? "zh-Hans" : "en"
        }
    }
}
