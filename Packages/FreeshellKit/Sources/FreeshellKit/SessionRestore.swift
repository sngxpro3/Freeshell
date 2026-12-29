import Foundation

// MARK: - 会话恢复快照（项18）
// App 被杀 / 重启后恢复会话列表：主机、工作目录、tmux 会话名与回滚纯文本。
// 安全边界：快照模型里没有任何凭据字段（密码 / 私钥 / 口令只在 Keychain，
// 重连时经既有 SSHConnector + BiometricGate 路径取用）；恢复只重建
// 「已断开」会话占位，绝不自动连接、绝不自动执行命令，用户点重连才连。
// 回滚只存去 ANSI 的纯文本并设上限，避免沙盒 JSON 无限膨胀。

/// 单个可恢复会话的快照。
public struct RestorableSessionSnapshot: Identifiable, Codable, Equatable {
    /// 稳定会话 id：恢复后沿用，active / split 指向不失效。
    public var id: UUID
    public var hostID: UUID
    /// 保存时的终端标题（OSC 标题或主机名），恢复列表展示用。
    public var title: String
    /// OSC 7 上报的远端工作目录，未知为 nil。
    public var currentDirectory: String?
    /// 保存时主机配置的 tmux 会话名；重连时优先 attach 它恢复远端现场。
    public var tmuxSession: String
    /// 回滚纯文本（去 ANSI），长度受 SessionRestorePolicy 上限约束。
    public var scrollbackText: String
    public var cols: Int
    public var rows: Int
    /// 保存时是否处于已连接状态（仅展示参考，恢复后一律已断开）。
    public var wasConnected: Bool
    public var lastActiveAt: Date

    public init(id: UUID = UUID(), hostID: UUID, title: String = "",
                currentDirectory: String? = nil, tmuxSession: String = "",
                scrollbackText: String = "", cols: Int = 80, rows: Int = 24,
                wasConnected: Bool = false, lastActiveAt: Date = Date()) {
        self.id = id
        self.hostID = hostID
        self.title = title
        self.currentDirectory = currentDirectory
        self.tmuxSession = tmuxSession
        self.scrollbackText = scrollbackText
        self.cols = cols
        self.rows = rows
        self.wasConnected = wasConnected
        self.lastActiveAt = lastActiveAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, hostID, title, currentDirectory, tmuxSession, scrollbackText
        case cols, rows, wasConnected, lastActiveAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        hostID = try c.value(.hostID, default: UUID())
        title = try c.value(.title, default: "")
        currentDirectory = try c.decodeIfPresent(String.self, forKey: .currentDirectory)
        tmuxSession = try c.value(.tmuxSession, default: "")
        scrollbackText = try c.value(.scrollbackText, default: "")
        cols = try c.value(.cols, default: 80)
        rows = try c.value(.rows, default: 24)
        wasConnected = try c.value(.wasConnected, default: false)
        lastActiveAt = try c.value(.lastActiveAt, default: Date())
    }
}

/// 一次保存的全部可恢复会话（沙盒 JSON 的根对象）。
public struct SessionRestoreArchive: Codable, Equatable {
    public var version: Int
    public var savedAt: Date
    public var sessions: [RestorableSessionSnapshot]
    public var activeSessionID: UUID?
    public var splitSessionID: UUID?

    public init(version: Int = 1, savedAt: Date = Date(),
                sessions: [RestorableSessionSnapshot] = [],
                activeSessionID: UUID? = nil, splitSessionID: UUID? = nil) {
        self.version = version
        self.savedAt = savedAt
        self.sessions = sessions
        self.activeSessionID = activeSessionID
        self.splitSessionID = splitSessionID
    }

    private enum CodingKeys: String, CodingKey {
        case version, savedAt, sessions, activeSessionID, splitSessionID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.value(.version, default: 1)
        savedAt = try c.value(.savedAt, default: Date())
        sessions = try c.value(.sessions, default: [RestorableSessionSnapshot]())
        activeSessionID = try c.decodeIfPresent(UUID.self, forKey: .activeSessionID)
        splitSessionID = try c.decodeIfPresent(UUID.self, forKey: .splitSessionID)
    }
}

/// 会话恢复的上限与清洗规则（纯函数，可单测）。
public enum SessionRestorePolicy {
    /// 最多恢复的会话数；超出时保留最近活跃的。
    public static let maxSessions = 12
    /// 单会话回滚纯文本上限（字符数），超出保留尾部（最近输出）。
    public static let maxScrollbackCharactersPerSession = 48_000
    /// 全部会话回滚总上限（字符数）；超出时优先保最近活跃会话的回滚，
    /// 较旧会话的回滚被逐步截断直至清空，但会话条目本身保留。
    public static let maxTotalScrollbackCharacters = 192_000
    public static let maxTitleCharacters = 200
    public static let maxDirectoryCharacters = 1024

    /// 清洗一份归档：去重（同 id 保留 lastActiveAt 新者）、钳制尺寸、
    /// 截断回滚、剔除指向不存在会话的 active / split。
    /// 顺序保持输入顺序（会话列表顺序），仅在超 maxSessions 时按
    /// lastActiveAt 淘汰最旧者。
    public static func sanitize(_ archive: SessionRestoreArchive) -> SessionRestoreArchive {
        var byID: [UUID: RestorableSessionSnapshot] = [:]
        var order: [UUID] = []
        for session in archive.sessions {
            if let existing = byID[session.id] {
                if session.lastActiveAt >= existing.lastActiveAt {
                    byID[session.id] = session
                }
            } else {
                byID[session.id] = session
                order.append(session.id)
            }
        }
        var sessions = order.compactMap { byID[$0] }
        if sessions.count > maxSessions {
            let keep = Set(sessions.sorted { $0.lastActiveAt > $1.lastActiveAt }
                .prefix(maxSessions).map { $0.id })
            sessions = sessions.filter { keep.contains($0.id) }
        }
        sessions = sessions.map { session in
            var copy = session
            copy.title = String(copy.title.prefix(maxTitleCharacters))
            if let directory = copy.currentDirectory {
                let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
                copy.currentDirectory = trimmed.isEmpty
                    ? nil : String(trimmed.prefix(maxDirectoryCharacters))
            }
            copy.tmuxSession = String(copy.tmuxSession.prefix(200))
            copy.cols = min(max(copy.cols, 10), 1000)
            copy.rows = min(max(copy.rows, 5), 500)
            copy.scrollbackText = tail(copy.scrollbackText,
                                       maxCharacters: maxScrollbackCharactersPerSession)
            return copy
        }
        // 总量上限：按 lastActiveAt 从新到旧分配预算。
        var budget = maxTotalScrollbackCharacters
        let newestFirst = sessions.indices.sorted {
            sessions[$0].lastActiveAt > sessions[$1].lastActiveAt
        }
        for index in newestFirst {
            let text = sessions[index].scrollbackText
            if text.count <= budget {
                budget -= text.count
            } else {
                sessions[index].scrollbackText = tail(text, maxCharacters: budget)
                budget = 0
            }
        }
        let ids = Set(sessions.map { $0.id })
        var result = archive
        result.version = max(archive.version, 1)
        result.sessions = sessions
        result.activeSessionID = archive.activeSessionID.flatMap {
            ids.contains($0) ? $0 : nil
        }
        result.splitSessionID = archive.splitSessionID.flatMap {
            ids.contains($0) && $0 != result.activeSessionID ? $0 : nil
        }
        return result
    }

    /// 保留尾部 maxCharacters 个字符，并尽量从行首开始（丢弃半行）。
    static func tail(_ text: String, maxCharacters: Int) -> String {
        guard maxCharacters > 0 else { return "" }
        guard text.count > maxCharacters else { return text }
        var result = String(text.suffix(maxCharacters))
        if let newline = result.firstIndex(of: "\n"),
           result.distance(from: result.startIndex, to: newline) < 512 {
            result = String(result[result.index(after: newline)...])
        }
        return result
    }

    /// 编码为沙盒 JSON（编码前先清洗，保证落盘即合规）。
    public static func encode(_ archive: SessionRestoreArchive) throws -> Data {
        try JSONCoding.makeEncoder().encode(sanitize(archive))
    }

    /// 解码沙盒 JSON 并清洗；损坏数据抛错，调用方回退为空恢复。
    public static func decode(_ data: Data) throws -> SessionRestoreArchive {
        sanitize(try JSONCoding.makeDecoder().decode(SessionRestoreArchive.self, from: data))
    }
}
