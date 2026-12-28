import Foundation

/// 终端主题配色（数据层，FreeshellKit）。
///
/// 设计目标：
/// - 内置主题与导入主题（iTerm2 .itermcolors 等，B7）共用同一结构，
///   颜色一律以 `#RRGGBB` 十六进制字符串存储，可 Codable 持久化与分享。
/// - 主机主题为空字符串表示「跟随全局」；解析优先级：每主机 > 全局 > 内置兜底。
public struct TerminalThemePalette: Identifiable, Codable, Equatable {
    public var id: String
    /// 导入主题的显示名；内置主题用 nameKey 走本地化，name 作为兜底。
    public var name: String
    public var nameKey: String?
    public var background: String
    public var foreground: String
    public var cursor: String
    /// 选中背景（可选，导入时保留）。
    public var selection: String?
    /// 16 色 ANSI 调色板（黑红绿黄蓝品红青白 + 亮色版），顺序与 xterm 一致。
    public var ansiColors: [String]

    public init(id: String, name: String, nameKey: String? = nil,
                background: String, foreground: String, cursor: String,
                selection: String? = nil, ansiColors: [String]) {
        self.id = id
        self.name = name
        self.nameKey = nameKey
        self.background = background
        self.foreground = foreground
        self.cursor = cursor
        self.selection = selection
        self.ansiColors = ansiColors
    }

    /// 导入校验：背景/前景/光标合法且 ANSI 恰好 16 色全部合法。
    public var isValidForImport: Bool {
        Self.normalizedHex(background) != nil
            && Self.normalizedHex(foreground) != nil
            && Self.normalizedHex(cursor) != nil
            && ansiColors.count == 16
            && ansiColors.allSatisfy { Self.normalizedHex($0) != nil }
    }

    /// 归一化为大写 `#RRGGBB`；接受 `#RGB`、`RRGGBB`、`#RRGGBBAA`（忽略 alpha）。
    public static func normalizedHex(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 {
            s = s.map { "\($0)\($0)" }.joined()
        }
        if s.count == 8 {
            s = String(s.prefix(6))
        }
        guard s.count == 6, s.allSatisfy({ $0.isHexDigit }) else { return nil }
        return "#" + s.uppercased()
    }

    /// 解析为 0...255 的 RGB 分量；非法返回 nil。
    public static func rgbComponents(_ raw: String) -> (red: Int, green: Int, blue: Int)? {
        guard let hex = normalizedHex(raw) else { return nil }
        let digits = Array(hex.dropFirst())
        func pair(_ i: Int) -> Int { Int(String(digits[i...i + 1]), radix: 16) ?? 0 }
        return (pair(0), pair(2), pair(4))
    }
}

/// 内置主题目录与解析优先级。
public enum TerminalThemeCatalog {
    public static let fallbackID = "midnight"

    public static let builtIns: [TerminalThemePalette] = [
        TerminalThemePalette(
            id: "midnight", name: "Midnight", nameKey: "theme.midnight",
            background: "#0D121A", foreground: "#D9E6F2", cursor: "#2ED48C",
            selection: "#24344D",
            ansiColors: ["#1C2333", "#FF6B6B", "#51CF66", "#FFD43B",
                         "#4DABF7", "#CC5DE8", "#3BC9DB", "#D9E6F2",
                         "#49536B", "#FF8787", "#69DB7C", "#FFE066",
                         "#74C0FC", "#DA77F2", "#66D9E8", "#FFFFFF"]),
        TerminalThemePalette(
            id: "dracula", name: "Dracula", nameKey: "theme.dracula",
            background: "#282A36", foreground: "#F8F8F2", cursor: "#FF79C6",
            selection: "#44475A",
            ansiColors: ["#21222C", "#FF5555", "#50FA7B", "#F1FA8C",
                         "#BD93F9", "#FF79C6", "#8BE9FD", "#F8F8F2",
                         "#6272A4", "#FF6E6E", "#69FF94", "#FFFFA5",
                         "#D6ACFF", "#FF92DF", "#A4FFFF", "#FFFFFF"]),
        TerminalThemePalette(
            id: "solarized", name: "Solarized", nameKey: "theme.solarized",
            background: "#002B36", foreground: "#839496", cursor: "#268BD2",
            selection: "#073642",
            ansiColors: ["#073642", "#DC322F", "#859900", "#B58900",
                         "#268BD2", "#D33682", "#2AA198", "#EEE8D5",
                         "#002B36", "#CB4B16", "#586E75", "#657B83",
                         "#839496", "#6C71C4", "#93A1A1", "#FDF6E3"]),
        TerminalThemePalette(
            id: "paper", name: "Paper", nameKey: "theme.paper",
            background: "#FAF7F0", foreground: "#262626", cursor: "#D94033",
            selection: "#E8DFC8",
            ansiColors: ["#262626", "#C0392B", "#1E8449", "#B7950B",
                         "#2471A3", "#7D3C98", "#148F77", "#AEB6BF",
                         "#616A6B", "#E74C3C", "#27AE60", "#D4AC0D",
                         "#2E86C1", "#9B59B6", "#17A589", "#D5D8DC"]),
        TerminalThemePalette(
            id: "matrix", name: "Matrix", nameKey: "theme.matrix",
            background: "#000000", foreground: "#00FF41", cursor: "#00FF41",
            selection: "#0A2E0A",
            ansiColors: ["#0A2E0A", "#FF3131", "#00FF41", "#ADFF2F",
                         "#00BFFF", "#FF00FF", "#00FFFF", "#C8FFC8",
                         "#1F6F1F", "#FF6B6B", "#39FF14", "#CCFF00",
                         "#33CCFF", "#FF66FF", "#66FFFF", "#FFFFFF"])
    ]

    /// 内置 + 自定义（导入）主题；同 id 时自定义覆盖内置，便于用户改内置配色。
    public static func all(custom: [TerminalThemePalette] = []) -> [TerminalThemePalette] {
        var result = builtIns
        for theme in custom {
            if let idx = result.firstIndex(where: { $0.id == theme.id }) {
                result[idx] = theme
            } else {
                result.append(theme)
            }
        }
        return result
    }

    public static func palette(id: String, custom: [TerminalThemePalette] = []) -> TerminalThemePalette? {
        all(custom: custom).first { $0.id == id }
    }

    /// 解析最终生效主题：每主机（非空且存在）> 全局（存在）> 内置兜底。
    /// 主机主题为空表示跟随全局；指向已删除的导入主题时回退全局，不卡死在未知 id。
    public static func resolve(hostThemeID: String, globalThemeID: String,
                               custom: [TerminalThemePalette] = []) -> TerminalThemePalette {
        if !hostThemeID.isEmpty, let host = palette(id: hostThemeID, custom: custom) {
            return host
        }
        if let global = palette(id: globalThemeID, custom: custom) {
            return global
        }
        return builtIns.first { $0.id == fallbackID } ?? builtIns[0]
    }
}
