import Foundation

/// ~/.ssh/config 里一个 Host 块解析结果（已合并通配符块的默认值）。
public struct SSHConfigEntry: Equatable {
    /// Host 行的别名列表（可多个）。
    public var aliases: [String]
    public var hostName: String?
    public var port: Int?
    public var user: String?
    public var identityFile: String?
    public var proxyJump: String?
    /// 未专门建模的其它键（键已小写），如 serveraliveinterval。
    public var extra: [String: String]

    public init(aliases: [String] = [], hostName: String? = nil, port: Int? = nil, user: String? = nil,
                identityFile: String? = nil, proxyJump: String? = nil, extra: [String: String] = [:]) {
        self.aliases = aliases
        self.hostName = hostName
        self.port = port
        self.user = user
        self.identityFile = identityFile
        self.proxyJump = proxyJump
        self.extra = extra
    }

    /// 别名是否含通配符（* 或 ?）。
    public var isWildcard: Bool {
        aliases.contains { $0.contains("*") || $0.contains("?") }
    }
}

/// 解析 OpenSSH 客户端 config 的基础字段：Host / HostName / Port / User / IdentityFile / ProxyJump。
/// 规则：键大小写不敏感；支持 "Key value" 与 "Key=value"；# 注释；引号包裹的值去引号；
/// 通配符 Host 块与文件头全局段作为默认值合并进具体主机（具体值优先，与 OpenSSH 首个命中语义近似）；
/// Match 块整体跳过；Include 不展开（沙盒内通常读不到被包含文件，留给主 App 处理）。
public enum SSHConfigParser {

    /// 解析 config 文本，返回具体主机条目（通配符块不单独返回，已合并为默认值）。
    public static func parse(_ text: String) -> [SSHConfigEntry] {
        var globalDefaults = SSHConfigEntry()
        var blocks: [SSHConfigEntry] = []
        var current: SSHConfigEntry? = nil
        var inMatchBlock = false

        func flush() {
            if let entry = current { blocks.append(entry) }
            current = nil
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = stripComment(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            guard let (key, value) = splitKeyValue(line) else { continue }

            switch key {
            case "host":
                flush()
                inMatchBlock = false
                let aliases = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                current = SSHConfigEntry(aliases: aliases)
            case "match":
                flush()
                inMatchBlock = true
            default:
                if inMatchBlock { continue }
                if var entry = current {
                    apply(key: key, value: value, to: &entry)
                    current = entry
                } else {
                    apply(key: key, value: value, to: &globalDefaults)
                }
            }
        }
        flush()

        let wildcardBlocks = blocks.filter { $0.isWildcard }
        var result: [SSHConfigEntry] = []
        for block in blocks where !block.isWildcard {
            var merged = block
            // 先合并匹配的通配符块（文件顺序在前者优先填空），再合并全局段。
            for wildcard in wildcardBlocks where wildcardMatches(wildcard, alias: block.aliases.first ?? "") {
                fillMissing(&merged, from: wildcard)
            }
            fillMissing(&merged, from: globalDefaults)
            result.append(merged)
        }
        return result
    }

    /// 解析文件内容。读不到文件时抛 FreeshellKitError.ioFailure。
    public static func parseFile(at url: URL) throws -> [SSHConfigEntry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw FreeshellKitError.ioFailure(file: url.lastPathComponent)
        }
        return parse(text)
    }

    /// 转成 HostProfile 列表：name 取首个别名，hostname 缺省用别名，
    /// 有 IdentityFile 时 authKind=key（私钥本体需用户另行导入，路径保留在 entry 里供 UI 提示），
    /// ProxyJump 仅记录在 tags 之外——HostProfile 无对应字段，主 App 按别名匹配 jumpHostID。
    public static func hostProfiles(from entries: [SSHConfigEntry]) -> [HostProfile] {
        entries.map { entry in
            let alias = entry.aliases.first ?? ""
            return HostProfile(name: alias,
                               hostname: entry.hostName ?? alias,
                               port: entry.port ?? 22,
                               username: entry.user ?? "",
                               authKind: entry.identityFile != nil ? AuthKind.key.rawValue : AuthKind.password.rawValue)
        }
    }

    // MARK: - 内部

    private static func apply(key: String, value: String, to entry: inout SSHConfigEntry) {
        // OpenSSH 语义：同一键首个命中生效，故只填空。
        switch key {
        case "hostname": if entry.hostName == nil { entry.hostName = value }
        case "port": if entry.port == nil { entry.port = Int(value) }
        case "user": if entry.user == nil { entry.user = value }
        case "identityfile": if entry.identityFile == nil { entry.identityFile = expandTilde(value) }
        case "proxyjump": if entry.proxyJump == nil { entry.proxyJump = value }
        default: if entry.extra[key] == nil { entry.extra[key] = value }
        }
    }

    private static func fillMissing(_ entry: inout SSHConfigEntry, from defaults: SSHConfigEntry) {
        if entry.hostName == nil { entry.hostName = defaults.hostName }
        if entry.port == nil { entry.port = defaults.port }
        if entry.user == nil { entry.user = defaults.user }
        if entry.identityFile == nil { entry.identityFile = defaults.identityFile }
        if entry.proxyJump == nil { entry.proxyJump = defaults.proxyJump }
        for (k, v) in defaults.extra where entry.extra[k] == nil { entry.extra[k] = v }
    }

    private static func stripComment(_ line: String) -> String {
        // 值中的 # 若在引号内不算注释；简单处理：找引号外的 #。
        var inQuotes = false
        var index = line.startIndex
        while index < line.endIndex {
            let ch = line[index]
            if ch == "\"" { inQuotes.toggle() }
            if ch == "#" && !inQuotes { return String(line[..<index]) }
            index = line.index(after: index)
        }
        return line
    }

    private static func splitKeyValue(_ line: String) -> (key: String, value: String)? {
        // 键是首个空白或 = 之前的部分。
        var keyEnd = line.endIndex
        for index in line.indices {
            let ch = line[index]
            if ch == " " || ch == "\t" || ch == "=" { keyEnd = index; break }
        }
        let key = String(line[..<keyEnd]).lowercased()
        guard !key.isEmpty else { return nil }
        var rest = String(line[keyEnd...]).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("=") {
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if rest.count >= 2, rest.hasPrefix("\""), rest.hasSuffix("\"") {
            rest = String(rest.dropFirst().dropLast())
        }
        return (key, rest)
    }

    private static func expandTilde(_ path: String) -> String {
        guard path.hasPrefix("~/") else { return path }
        return NSHomeDirectory() + String(path.dropFirst(1))
    }

    private static func wildcardMatches(_ entry: SSHConfigEntry, alias: String) -> Bool {
        entry.aliases.contains { pattern in
            if pattern.hasPrefix("!") { return false } // 否定模式：不合并（简化处理）
            return globMatch(pattern: pattern.lowercased(), value: alias.lowercased())
        }
    }

    /// * 匹配任意串、? 匹配单字符的 glob 匹配。
    static func globMatch(pattern: String, value: String) -> Bool {
        let p = Array(pattern), v = Array(value)
        // 动态规划，避免递归爆炸。
        var dp = [Bool](repeating: false, count: v.count + 1)
        dp[0] = true
        for i in 0..<p.count {
            var next = [Bool](repeating: false, count: v.count + 1)
            if p[i] == "*" {
                next[0] = dp[0]
                for j in 1...max(v.count, 1) where j <= v.count {
                    next[j] = dp[j] || next[j - 1]
                }
            } else {
                for j in 1...max(v.count, 1) where j <= v.count {
                    next[j] = dp[j - 1] && (p[i] == "?" || p[i] == v[j - 1])
                }
            }
            dp = next
        }
        return dp[v.count]
    }
}
