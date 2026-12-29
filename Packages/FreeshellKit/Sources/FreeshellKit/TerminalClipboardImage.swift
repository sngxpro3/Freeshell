import Foundation

/// OSC 52 剪贴板协议解析（数据层，FreeshellKit）。
///
/// 格式：ESC ] 52 ; Pc ; Pd BEL（或 ST 终止）。Pc 为选择区
/// （c=clipboard、p=primary、s=select、0-7=cut buffer，可组合/可空）；
/// Pd 为 base64 文本（写入）、"?"（查询，要求终端回送当前剪贴板）、
/// 或空（清空）。远端输出不可信：写入与查询都必须由调用方按设置
/// 开关放行，这里只做解析与大小限制。
public enum OSC52Parser {
    /// 单次写入/回送的解码后大小上限（256KB）。
    public static let maxBytes = 256 * 1024

    public enum Result: Equatable {
        case write(String)
        case query(selection: String)
        case tooLarge
        case invalid
    }

    /// 解析 "52;" 之后的部分（Pc;Pd）。
    public static func parse(_ payload: String) -> Result {
        guard let separator = payload.firstIndex(of: ";") else {
            return .invalid
        }
        let selection = String(payload[..<separator])
        let data = String(payload[payload.index(after: separator)...])
        if data == "?" {
            return .query(selection: sanitizedSelection(selection))
        }
        if data.isEmpty {
            return .write("")
        }
        // 先按 base64 长度粗判，超限不解码，防内存膨胀。
        let compact = data.filter { !$0.isWhitespace }
        let maxBase64Length = (maxBytes + 2) / 3 * 4 + 4
        guard compact.count <= maxBase64Length else { return .tooLarge }
        guard isBase64(compact),
              let decoded = Data(base64Encoded: compact),
              decoded.count <= maxBytes else {
            return decodedCountExceeds(compact) ? .tooLarge : .invalid
        }
        guard let text = String(data: decoded, encoding: .utf8) else {
            return .invalid
        }
        return .write(text)
    }

    private static func decodedCountExceeds(_ base64: String) -> Bool {
        // 解码失败时无法确知大小；长度已在上限内则按 invalid 处理。
        base64.count > (maxBytes + 2) / 3 * 4 + 4
    }

    static func isBase64(_ text: String) -> Bool {
        guard !text.isEmpty, text.count % 4 != 1 else { return false }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
        return text.allSatisfy { allowed.contains($0) }
    }

    /// 选择区只保留协议字符，防回送时注入其它序列；空回退 "c"。
    public static func sanitizedSelection(_ selection: String) -> String {
        let allowed = Set("cpqs01234567")
        let filtered = String(selection.filter { allowed.contains($0) }.prefix(8))
        return filtered.isEmpty ? "c" : filtered
    }

    /// 构造查询响应字节：ESC ] 52 ; Pc ; base64 ESC \。
    /// 文本超上限时回送空载荷（不截断，避免把半截内容当完整剪贴板）。
    public static func responseBytes(selection: String, text: String) -> [UInt8] {
        let payload: String
        if text.utf8.count <= maxBytes {
            payload = Data(text.utf8).base64EncodedString()
        } else {
            payload = ""
        }
        let sequence = "\u{1B}]52;\(sanitizedSelection(selection));\(payload)\u{1B}\\"
        return Array(sequence.utf8)
    }
}

/// iTerm2 内联图片（OSC 1337 File=…:base64）解析结果。
public struct TerminalInlineImage: Equatable {
    /// 文件名（name= 参数 base64 解码，已去路径分隔符），可空。
    public var name: String?
    /// width=/height= 原始规格（格数、"Npx"、"N%"），可空。
    public var widthSpec: String?
    public var heightSpec: String?
    public var preserveAspectRatio: Bool
    public var data: Data

    public init(name: String?, widthSpec: String?, heightSpec: String?,
                preserveAspectRatio: Bool, data: Data) {
        self.name = name
        self.widthSpec = widthSpec
        self.heightSpec = heightSpec
        self.preserveAspectRatio = preserveAspectRatio
        self.data = data
    }
}

public enum InlineImageUnsupportedReason: String, Equatable {
    case tooLarge
    case unsupportedFormat
    case downloadOnly
    case multipart
    case disabled
}

/// OSC 1337 内联图片解析（数据层，FreeshellKit）。
/// 只接受 inline 图片且魔数可识别的常见格式；其余一律退化为
/// 不支持占位，绝不自动落盘/执行。单图上限 5MB（解码后）。
public enum InlineImageParser {
    public static let maxBytes = 5 * 1024 * 1024

    public enum Result: Equatable {
        case image(TerminalInlineImage)
        case unsupported(InlineImageUnsupportedReason)
        /// 非图片类 1337 序列（ReportCellSize 等），静默忽略。
        case notImage
    }

    /// 解析 "1337;" 之后的部分。
    public static func parse(_ payload: String) -> Result {
        if payload.hasPrefix("MultipartFile=") {
            return .unsupported(.multipart)
        }
        if payload.hasPrefix("FilePart=") || payload.hasPrefix("FileEnd") {
            // 分片后续段：占位已在 MultipartFile 时给出，静默吞掉。
            return .notImage
        }
        guard payload.hasPrefix("File=") else { return .notImage }
        let rest = String(payload.dropFirst("File=".count))
        guard let colon = rest.firstIndex(of: ":") else {
            return .unsupported(.unsupportedFormat)
        }
        let argsText = String(rest[..<colon])
        let base64 = String(rest[rest.index(after: colon)...])
            .filter { !$0.isWhitespace }

        var name: String?
        var widthSpec: String?
        var heightSpec: String?
        var preserveAspectRatio = true
        var inline = true
        for pair in argsText.split(separator: ";", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1,
                                omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            let key = String(kv[0]).lowercased()
            let value = String(kv[1])
            switch key {
            case "name":
                if let decoded = Data(base64Encoded: value),
                   let text = String(data: decoded, encoding: .utf8) {
                    name = sanitizedFileName(text)
                }
            case "width":
                widthSpec = validDimensionSpec(value)
            case "height":
                heightSpec = validDimensionSpec(value)
            case "preserveaspectratio":
                preserveAspectRatio = value != "0"
            case "inline":
                inline = value != "0"
            default:
                break // size 等参数仅作参考，真实大小以解码结果为准
            }
        }
        guard inline else { return .unsupported(.downloadOnly) }

        let maxBase64Length = (maxBytes + 2) / 3 * 4 + 4
        guard base64.count <= maxBase64Length else {
            return .unsupported(.tooLarge)
        }
        guard OSC52Parser.isBase64(base64),
              let data = Data(base64Encoded: base64) else {
            return .unsupported(.unsupportedFormat)
        }
        guard data.count <= maxBytes else { return .unsupported(.tooLarge) }
        guard isRecognizedImage(data) else {
            return .unsupported(.unsupportedFormat)
        }
        return .image(TerminalInlineImage(
            name: name, widthSpec: widthSpec, heightSpec: heightSpec,
            preserveAspectRatio: preserveAspectRatio, data: data))
    }

    /// width/height 规格：正整数（格）、Npx、N%。非法规格丢弃。
    static func validDimensionSpec(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()
        var digits = trimmed
        if digits.hasSuffix("px") { digits = String(digits.dropLast(2)) }
        else if digits.hasSuffix("%") { digits = String(digits.dropLast()) }
        guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber }),
              let number = Int(digits), number > 0, number <= 100_000 else {
            return nil
        }
        return trimmed
    }

    static func sanitizedFileName(_ name: String) -> String? {
        let last = name.split(separator: "/").last.map(String.init) ?? name
        let cleaned = last.filter { !$0.isNewline }
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(120))
    }

    /// 魔数识别：PNG / JPEG / GIF / WebP / BMP / TIFF。
    static func isRecognizedImage(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(12))
        guard bytes.count >= 3 else { return false }
        if bytes.count >= 8,
           Array(bytes[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
            return true
        }
        if Array(bytes[0..<3]) == [0xFF, 0xD8, 0xFF] { return true }
        if bytes.count >= 6 {
            let head = String(decoding: bytes[0..<6], as: UTF8.self)
            if head == "GIF87a" || head == "GIF89a" { return true }
        }
        if bytes.count >= 12,
           String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF",
           String(decoding: bytes[8..<12], as: UTF8.self) == "WEBP" {
            return true
        }
        if bytes.count >= 2, Array(bytes[0..<2]) == [0x42, 0x4D] { return true }
        if bytes.count >= 4,
           Array(bytes[0..<4]) == [0x49, 0x49, 0x2A, 0x00]
            || Array(bytes[0..<4]) == [0x4D, 0x4D, 0x00, 0x2A] {
            return true
        }
        return false
    }
}
