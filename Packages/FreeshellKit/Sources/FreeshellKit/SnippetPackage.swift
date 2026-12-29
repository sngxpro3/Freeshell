import Foundation

// MARK: - 片段包分享 / 导入（项20）
// JSON 文件 + 二维码双通道。片段本身不含凭据（Snippet 模型无秘密字段），
// 包格式只带名称 / 命令 / 分组 / 说明，{{变量}} 占位原样保留，
// variables 字段一律由命令重新提取，不信任包内声明。
// 导入走「预览勾选 + 冲突逐条决策」：重名 / 同命令冲突可选
// 跳过 / 覆盖 / 改名，默认跳过（最安全），绝不静默覆盖用户片段。

/// 片段包（JSON 文件的根对象）。
public struct SnippetPackage: Codable, Equatable {
    public var format: String
    public var version: Int
    public var exportedAt: Date
    /// 包名（分享者填写，可空）。
    public var name: String
    public var snippets: [Snippet]

    public static let formatIdentifier = "freeshell-snippets"
    public static let currentVersion = 1

    public init(exportedAt: Date = Date(), name: String = "", snippets: [Snippet] = []) {
        self.format = Self.formatIdentifier
        self.version = Self.currentVersion
        self.exportedAt = exportedAt
        self.name = name
        self.snippets = snippets
    }

    private enum CodingKeys: String, CodingKey {
        case format, version, exportedAt, name, snippets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.value(.format, default: Self.formatIdentifier)
        version = try c.value(.version, default: Self.currentVersion)
        exportedAt = try c.value(.exportedAt, default: Date())
        name = try c.value(.name, default: "")
        snippets = try c.value(.snippets, default: [Snippet]())
    }
}

public enum SnippetPackageError: Error, Equatable {
    case invalidFormat
    case empty
    case tooLargeForQRCode(byteCount: Int, limit: Int)
}

/// 导入冲突类型。
public enum SnippetImportConflictKind: String, Codable, Equatable {
    /// 名称相同（忽略大小写与首尾空白）但命令不同。
    case sameName
    /// 命令相同（忽略首尾空白）但名称不同。
    case sameCommand
    /// 名称与命令都相同（完全重复）。
    case duplicate
}

/// 一条导入项的冲突分析结果（预览页展示用）。
public struct SnippetImportItem: Identifiable, Equatable {
    public var snippet: Snippet
    public var conflictKind: SnippetImportConflictKind?
    /// 冲突的既有片段 id / 名称（无冲突为 nil）。
    public var existingID: UUID?
    public var existingName: String?

    public var id: UUID { snippet.id }
    public var hasConflict: Bool { conflictKind != nil }

    public init(snippet: Snippet, conflictKind: SnippetImportConflictKind? = nil,
                existingID: UUID? = nil, existingName: String? = nil) {
        self.snippet = snippet
        self.conflictKind = conflictKind
        self.existingID = existingID
        self.existingName = existingName
    }
}

/// 冲突处理方式（逐条可选，默认 skip）。
public enum SnippetImportResolution: String, Codable, Equatable, CaseIterable {
    case skip
    case overwrite
    case rename
}

/// 导入应用结果计数（完成提示用）。
public struct SnippetImportSummary: Equatable {
    public var added = 0
    public var overwritten = 0
    public var renamed = 0
    public var skipped = 0
    public init() {}
}

public enum SnippetPackageCodec {
    /// 单包最多片段数（防恶意 / 误传超大文件拖垮预览列表）。
    public static let maxSnippets = 500
    public static let maxNameCharacters = 200
    public static let maxCommandCharacters = 8000
    /// 二维码载荷上限（UTF-8 字节）。CIQRCodeGenerator 理论容量更大，
    /// 但超过约 1.6KB 后码点过密、扫码成功率明显下降，此时应改走文件。
    public static let maxQRPayloadBytes = 1600
    public static let qrPrefix = "freeshell-snippets:"

    /// 导出前清洗：去空命令、钳制长度、按命令重算 variables、限量。
    public static func sanitized(_ snippets: [Snippet]) -> [Snippet] {
        let engine = DefaultSnippetEngine()
        var result: [Snippet] = []
        for snippet in snippets {
            let name = snippet.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let command = snippet.command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { continue }
            var copy = snippet
            copy.name = String((name.isEmpty ? command : name).prefix(maxNameCharacters))
            copy.command = String(command.prefix(maxCommandCharacters))
            copy.group = String(snippet.group
                .trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameCharacters))
            copy.detail = String(snippet.detail.prefix(500))
            copy.variables = engine.variables(in: copy.command)
            result.append(copy)
            if result.count >= maxSnippets { break }
        }
        return result
    }

    public static func makePackage(name: String, snippets: [Snippet]) -> SnippetPackage {
        SnippetPackage(name: String(name.trimmingCharacters(in: .whitespacesAndNewlines)
                                        .prefix(maxNameCharacters)),
                       snippets: sanitized(snippets))
    }

    /// JSON 文件数据（prettyPrinted，便于人工核对）。
    public static func encodeFile(_ package: SnippetPackage) throws -> Data {
        var copy = package
        copy.snippets = sanitized(package.snippets)
        guard !copy.snippets.isEmpty else { throw SnippetPackageError.empty }
        return try JSONCoding.makeEncoder().encode(copy)
    }

    /// 解析 JSON 文件：接受片段包对象，也接受裸 [Snippet] 数组（宽容导入）。
    /// 包内多余字段（如误带的凭据字段）被 Codable 忽略，永不落盘。
    public static func decodeFile(_ data: Data) throws -> SnippetPackage {
        let decoder = JSONCoding.makeDecoder()
        if let package = try? decoder.decode(SnippetPackage.self, from: data),
           package.format == SnippetPackage.formatIdentifier {
            let cleaned = makePackage(name: package.name, snippets: package.snippets)
            guard !cleaned.snippets.isEmpty else { throw SnippetPackageError.empty }
            return cleaned
        }
        if let snippets = try? decoder.decode([Snippet].self, from: data) {
            let cleaned = makePackage(name: "", snippets: snippets)
            guard !cleaned.snippets.isEmpty else { throw SnippetPackageError.empty }
            return cleaned
        }
        throw SnippetPackageError.invalidFormat
    }

    /// 二维码载荷：前缀 + 紧凑 JSON 的 base64。超限抛 tooLargeForQRCode，
    /// UI 据此提示改用 JSON 文件分享。
    public static func qrPayload(_ package: SnippetPackage) throws -> String {
        let payload = try rawQRPayload(package)
        let byteCount = payload.utf8.count
        guard byteCount <= maxQRPayloadBytes else {
            throw SnippetPackageError.tooLargeForQRCode(
                byteCount: byteCount, limit: maxQRPayloadBytes)
        }
        return payload
    }

    private static func rawQRPayload(_ package: SnippetPackage) throws -> String {
        var copy = package
        copy.snippets = sanitized(package.snippets)
        guard !copy.snippets.isEmpty else { throw SnippetPackageError.empty }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(copy)
        return qrPrefix + json.base64EncodedString()
    }

    /// 载荷实际字节数（分享页在生成二维码前提示是否过大）；空包返回 0。
    public static func qrPayloadByteCount(_ package: SnippetPackage) -> Int {
        (try? rawQRPayload(package))?.utf8.count ?? 0
    }

    public static func package(fromQRPayload payload: String) throws -> SnippetPackage {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(qrPrefix),
              let data = Data(base64Encoded: String(trimmed.dropFirst(qrPrefix.count)))
        else { throw SnippetPackageError.invalidFormat }
        return try decodeFile(data)
    }

    public static func isSnippetQRPayload(_ payload: String) -> Bool {
        payload.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(qrPrefix)
    }
}

/// 导入冲突分析与应用（纯函数，可单测）。
public enum SnippetImportPlanner {
    static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func normalizedCommand(_ command: String) -> String {
        command.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 对照既有片段逐条分析冲突；包内自重复也算冲突
    /// （后出现者与先出现者比对，existingID 指向先出现者的 id）。
    public static func analyze(incoming: [Snippet],
                               existing: [Snippet]) -> [SnippetImportItem] {
        var pool = existing
        return incoming.map { snippet in
            let item = conflict(of: snippet, in: pool)
            pool.append(snippet)
            return item
        }
    }

    private static func conflict(of snippet: Snippet,
                                 in pool: [Snippet]) -> SnippetImportItem {
        let name = normalizedName(snippet.name)
        let command = normalizedCommand(snippet.command)
        var sameName: Snippet?
        var sameCommand: Snippet?
        for candidate in pool {
            let nameMatch = !name.isEmpty && normalizedName(candidate.name) == name
            let commandMatch = normalizedCommand(candidate.command) == command
            if nameMatch && commandMatch {
                return SnippetImportItem(snippet: snippet, conflictKind: .duplicate,
                                         existingID: candidate.id,
                                         existingName: candidate.name)
            }
            if nameMatch, sameName == nil { sameName = candidate }
            if commandMatch, sameCommand == nil { sameCommand = candidate }
        }
        if let sameName {
            return SnippetImportItem(snippet: snippet, conflictKind: .sameName,
                                     existingID: sameName.id,
                                     existingName: sameName.name)
        }
        if let sameCommand {
            return SnippetImportItem(snippet: snippet, conflictKind: .sameCommand,
                                     existingID: sameCommand.id,
                                     existingName: sameCommand.name)
        }
        return SnippetImportItem(snippet: snippet)
    }

    /// 应用勾选的导入项。冲突项按 resolutions 决策（缺省 skip）；
    /// 顺序处理并与「演进中的结果」比对，包内重复同样受决策约束。
    /// - overwrite：替换冲突目标内容但保留其 id（引用不失效）；
    /// - rename：生成唯一新名（"名称 (2)"、"(3)"…）后作为新片段加入；
    /// - 新增片段一律换新 id，避免与既有 id 撞车。
    /// variables 始终按命令重算，{{变量}} 占位原样保留。
    public static func apply(incoming: [Snippet],
                             selectedIDs: Set<UUID>,
                             resolutions: [UUID: SnippetImportResolution],
                             to existing: [Snippet])
        -> (snippets: [Snippet], summary: SnippetImportSummary) {
        var result = existing
        var summary = SnippetImportSummary()
        let engine = DefaultSnippetEngine()
        for raw in incoming where selectedIDs.contains(raw.id) {
            var snippet = raw
            snippet.variables = engine.variables(in: snippet.command)
            let item = conflict(of: snippet, in: result)
            guard item.hasConflict else {
                snippet.id = UUID()
                result.append(snippet)
                summary.added += 1
                continue
            }
            switch resolutions[raw.id] ?? .skip {
            case .skip:
                summary.skipped += 1
            case .overwrite:
                if let targetID = item.existingID,
                   let index = result.firstIndex(where: { $0.id == targetID }) {
                    snippet.id = targetID
                    result[index] = snippet
                    summary.overwritten += 1
                } else {
                    summary.skipped += 1
                }
            case .rename:
                snippet.id = UUID()
                snippet.name = uniqueName(snippet.name, in: result)
                result.append(snippet)
                summary.renamed += 1
            }
        }
        return (result, summary)
    }

    /// 生成不与既有重名的名称：原名可用则用原名，否则追加 (2)、(3)…
    public static func uniqueName(_ name: String, in existing: [Snippet]) -> String {
        let taken = Set(existing.map { normalizedName($0.name) })
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !taken.contains(normalizedName(base)) { return base }
        var suffix = 2
        while taken.contains(normalizedName("\(base) (\(suffix))")) {
            suffix += 1
        }
        return "\(base) (\(suffix))"
    }
}
