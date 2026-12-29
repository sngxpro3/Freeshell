import Foundation

/// 主 App 与 Widget 共享设置（App Group UserDefaults）。
/// 目前同步界面语言选择，使小组件跟随 App 内手动语言而非只跟系统。
public enum SharedSettings {
    public static let languageKey = "freeshell.language"

    private static var defaults: UserDefaults? {
        UserDefaults(suiteName: WidgetSnapshotStore.defaultAppGroupID)
    }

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
