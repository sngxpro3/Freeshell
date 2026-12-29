import Foundation

/// 面向用户的数值格式化，三语（简体中文 + 繁體中文 + English）。
/// 所有函数接受 locale 参数；中文 locale 用 天/小时/分钟/秒，英文用 d/h/m/s 或全称；
/// 字节单位 B/KB/MB/GB/TB 两语言相同，速率统一 "/s" 后缀。
public enum FreeshellFormat {

    /// 是否中文 locale（zh / zh-Hans / zh-Hant 等）。
    public static func isChinese(_ locale: Locale) -> Bool {
        (locale.languageCode ?? "").lowercased() == "zh"
    }

    /// 是否繁体中文 locale（zh-Hant 及 zh-TW / zh-HK / zh-MO）。
    public static func isTraditionalChinese(_ locale: Locale) -> Bool {
        guard isChinese(locale) else { return false }
        let identifier = locale.identifier.lowercased()
        return identifier.contains("hant") || identifier.contains("_tw")
            || identifier.contains("_hk") || identifier.contains("_mo")
            || identifier.contains("-tw") || identifier.contains("-hk")
            || identifier.contains("-mo")
    }

    /// 字节数，如 "512 B"、"1.5 KB"、"2.3 GB"。1024 进制，保留 1 位小数（整数去掉 .0）。
    public static func bytes(_ value: UInt64, locale: Locale = .current) -> String {
        bytes(Double(value), locale: locale)
    }

    public static func bytes(_ value: Int64, locale: Locale = .current) -> String {
        bytes(Double(max(0, value)), locale: locale)
    }

    public static func bytes(_ value: Double, locale: Locale = .current) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var amount = max(0, value)
        var unitIndex = 0
        while amount >= 1024, unitIndex < units.count - 1 {
            amount /= 1024
            unitIndex += 1
        }
        if unitIndex == 0 {
            return "\(Int(amount.rounded())) B"
        }
        return "\(number(amount, fractionDigits: 1, locale: locale)) \(units[unitIndex])"
    }

    /// 速率（字节/秒），如 "1.5 MB/s"。
    public static func rate(bytesPerSecond: Double, locale: Locale = .current) -> String {
        bytes(bytesPerSecond, locale: locale) + "/s"
    }

    /// 百分比，如 "42%" / "42.5%"。入参为 0...100 量级。
    public static func percent(_ value: Double, fractionDigits: Int = 0, locale: Locale = .current) -> String {
        number(value, fractionDigits: fractionDigits, locale: locale) + "%"
    }

    /// 时长。compact=true 时如 "3天4小时" / "3d 4h"（Widget 用）；
    /// 否则 "3 天 4 小时 5 分钟" / "3 days 4 hours 5 minutes"。最多显示两个最大单位。
    public static func duration(seconds: Double, locale: Locale = .current, compact: Bool = false) -> String {
        let total = Int(max(0, seconds).rounded())
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        let zh = isChinese(locale)
        let hant = isTraditionalChinese(locale)

        func part(_ value: Int, zhUnit: String, enShort: String, enLong: String) -> String {
            if zh { return compact ? "\(value)\(zhUnit)" : "\(value) \(zhUnit)" }
            if compact { return "\(value)\(enShort)" }
            return "\(value) \(value == 1 ? enLong : enLong + "s")"
        }

        var parts: [String] = []
        if days > 0 { parts.append(part(days, zhUnit: "天", enShort: "d", enLong: "day")) }
        if hours > 0 { parts.append(part(hours, zhUnit: hant ? "小時" : "小时", enShort: "h", enLong: "hour")) }
        if minutes > 0 { parts.append(part(minutes, zhUnit: hant ? "分鐘" : "分钟", enShort: "m", enLong: "minute")) }
        if parts.isEmpty || (days == 0 && hours == 0 && secs > 0) {
            parts.append(part(secs, zhUnit: "秒", enShort: "s", enLong: "second"))
        }
        let shown = Array(parts.prefix(2))
        return shown.joined(separator: compact && !zh ? " " : (compact ? "" : " "))
    }

    /// 运行时长别名（语义同 duration）。
    public static func uptime(seconds: Double, locale: Locale = .current, compact: Bool = false) -> String {
        duration(seconds: seconds, locale: locale, compact: compact)
    }

    /// 负载三元组，如 "0.52 / 0.48 / 0.40"（语言无关）。
    public static func load(_ load1: Double, _ load5: Double, _ load15: Double, locale: Locale = .current) -> String {
        [load1, load5, load15].map { number($0, fractionDigits: 2, locale: locale) }.joined(separator: " / ")
    }

    // MARK: - 内部

    /// 按 locale 小数点格式化，尾随零去掉（fractionDigits 为上限）。
    static func number(_ value: Double, fractionDigits: Int, locale: Locale) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = locale
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = fractionDigits
        formatter.usesGroupingSeparator = false
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}
