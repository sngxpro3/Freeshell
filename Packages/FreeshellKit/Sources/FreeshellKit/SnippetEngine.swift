import Foundation

/// SnippetEngine 协议的默认实现：{{变量名}} 占位符提取与替换。
/// 变量名允许字母、数字、下划线、点、连字符；占位符内允许空格，如 {{ name }}。
public struct DefaultSnippetEngine: SnippetEngine {
    public init() {}

    // 编译一次复用；NSRegularExpression 线程安全。
    private static let regex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\{\\{\\s*([A-Za-z0-9_.\\-]+)\\s*\\}\\}")

    public func variables(in command: String) -> [String] {
        guard let regex = Self.regex else { return [] }
        let ns = command as NSString
        var seen = Set<String>()
        var result: [String] = []
        regex.enumerateMatches(in: command, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match = match, match.numberOfRanges > 1 else { return }
            let name = ns.substring(with: match.range(at: 1))
            if seen.insert(name).inserted { result.append(name) }
        }
        return result
    }

    public func render(_ command: String, values: [String: String]) -> String {
        guard let regex = Self.regex else { return command }
        let ns = command as NSString
        var result = ""
        var cursor = 0
        regex.enumerateMatches(in: command, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match = match, match.numberOfRanges > 1 else { return }
            let full = match.range(at: 0)
            if full.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: full.location - cursor))
            }
            let name = ns.substring(with: match.range(at: 1))
            // 缺值时原样保留占位符，方便 UI 提示未填。
            result += values[name] ?? ns.substring(with: full)
            cursor = full.location + full.length
        }
        if cursor < ns.length {
            result += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
        }
        return result
    }

    /// 给 Snippet 自动填充 variables 字段后返回副本。
    public func refreshed(_ snippet: Snippet) -> Snippet {
        var copy = snippet
        copy.variables = variables(in: snippet.command)
        return copy
    }
}
