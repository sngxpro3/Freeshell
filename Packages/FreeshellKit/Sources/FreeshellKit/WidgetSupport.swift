import Foundation

/// 小组件相关本地化键清单（空状态指引 + 设置页自检）。
/// 小组件与单测共用同一份清单，保证三语 strings 不漏键；
/// 文案本身在各 target 的 Localizable.strings 里。
public enum WidgetLocalizationKeys {
    /// 小组件空状态键（FreeshellWidget 三语 strings）。
    public static let emptyStateKeys: [String] = [
        "widget.empty.no_snapshot_title",
        "widget.empty.no_snapshot_message",
        "widget.empty.no_hosts_title",
        "widget.empty.no_hosts_message",
        "widget.empty.step.open",
        "widget.empty.step.resign",
        "widget.empty.step.readd",
        "widget.empty.compact",
        "widget.empty.accessory",
        "widget.empty.inline"
    ]

    /// 设置页小组件自检键（主 App 三语 strings）。
    public static let settingsSelfCheckKeys: [String] = [
        "settings.widget.title",
        "settings.widget.group.status",
        "settings.widget.group.available",
        "settings.widget.group.unavailable",
        "settings.widget.group.current",
        "settings.widget.group.none",
        "settings.widget.snapshot.updated",
        "settings.widget.snapshot.never",
        "settings.widget.snapshot.hosts",
        "settings.widget.refresh",
        "settings.widget.help"
    ]
}

/// 连接期间采样间隔策略：监控页可见（fullMode）保持高频不变；
/// 非监控页只为小组件供数，拉长到低频并在省电/低电量时再降频，
/// 不与终端交互抢 SSH 通道。纯函数可单测，MonitorService 与
/// 设置页说明应共用同一口径。
public enum WidgetSamplingPolicy {
    /// 非监控页低频间隔（秒）：小组件新鲜度阈值 10 分钟，60 秒足够新。
    public static let lowFrequencyInterval: TimeInterval = 60
    /// 省电模式 / 低电量下非监控页间隔（秒）。
    public static let powerSavingInterval: TimeInterval = 180

    /// 有效采样间隔。
    /// - fullMode（监控页可见）：与旧 MonitorTiming 一致，
    ///   base 秒、省电 ×3，保证监控页高频行为不回归。
    /// - 非 fullMode：低频 60 秒，省电/低电量 180 秒。
    public static func interval(base: Double, fullMode: Bool,
                                powerSaving: Bool) -> Double {
        if fullMode {
            let interval = max(base.isFinite ? base : 2, 1)
            return powerSaving ? interval * 3 : interval
        }
        return powerSaving ? powerSavingInterval : lowFrequencyInterval
    }

    /// 重脚本（进程/Docker/systemd/端口）是否在本轮跑：
    /// 监控页每轮；非监控页每 10 轮（低频下约 10 分钟一次，
    /// 小组件不用重数据，进监控页后 fullMode 立即恢复每轮）。
    public static func shouldRunHeavyScript(round: Int, fullMode: Bool) -> Bool {
        if fullMode { return true }
        return round % 10 == 1
    }

    /// 快照过期判定窗口：至少 30 秒、有效间隔 3 倍，
    /// 低频模式下不会刚采样完就被判过期。
    public static func staleAfter(effectiveInterval: Double) -> TimeInterval {
        max(effectiveInterval * 3, 30)
    }
}
