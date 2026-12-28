import Foundation

/// iTerm2 配色文件（.itermcolors，plist）与 JSON 配色导入解析。
/// 产出 TerminalThemePalette，与内置主题共用结构（B7 字体与主题导入）。
public enum ThemeImportParser {
    /// 解析 .itermcolors：键为 "Ansi 0 Color"..."Ansi 15 Color"、
    /// "Background Color" / "Foreground Color" / "Cursor Color" / "Selection Color"，
    /// 值含 Red/Green/Blue Component（0...1）。
    public static func parseITermColors(data: Data, name: String) -> TerminalThemePalette? {
        guard let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        func hex(_ key: String) -> String? {
            guard let dict = plist[key] as? [String: Any],
                  let r = (dict["Red Component"] as? NSNumber)?.doubleValue,
                  let g = (dict["Green Component"] as? NSNumber)?.doubleValue,
                  let b = (dict["Blue Component"] as? NSNumber)?.doubleValue else {
                return nil
            }
            func byte(_ value: Double) -> Int {
                min(255, max(0, Int((value * 255).rounded())))
            }
            return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
        }
        guard let background = hex("Background Color"),
              let foreground = hex("Foreground Color") else {
            return nil
        }
        let cursor = hex("Cursor Color") ?? foreground
        var ansi: [String] = []
        for index in 0..<16 {
            ansi.append(hex("Ansi \(index) Color") ?? foreground)
        }
        let palette = TerminalThemePalette(
            id: "imported-\(UUID().uuidString.prefix(8).lowercased())",
            name: name,
            background: background, foreground: foreground, cursor: cursor,
            selection: hex("Selection Color"),
            ansiColors: ansi)
        return palette.isValidForImport ? palette : nil
    }

    /// 解析 JSON 配色：TerminalThemePalette 结构（id 可缺省自动生成）。
    public static func parseJSON(data: Data, name: String) -> TerminalThemePalette? {
        struct Raw: Decodable {
            var id: String?
            var name: String?
            var background: String
            var foreground: String
            var cursor: String?
            var selection: String?
            var ansiColors: [String]
        }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else {
            return nil
        }
        let palette = TerminalThemePalette(
            id: raw.id ?? "imported-\(UUID().uuidString.prefix(8).lowercased())",
            name: raw.name ?? name,
            background: raw.background, foreground: raw.foreground,
            cursor: raw.cursor ?? raw.foreground,
            selection: raw.selection,
            ansiColors: raw.ansiColors)
        return palette.isValidForImport ? palette : nil
    }

    /// 按扩展名自动选择解析器。
    public static func parse(data: Data, fileName: String) -> TerminalThemePalette? {
        let name = (fileName as NSString).deletingPathExtension
        if fileName.lowercased().hasSuffix(".json") {
            return parseJSON(data: data, name: name)
        }
        return parseITermColors(data: data, name: name)
            ?? parseJSON(data: data, name: name)
    }
}
