import Foundation

/// 粘贴保护判定（数据层，FreeshellKit）。
///
/// 终端粘贴与普通文本框不同：多行内容粘进去会逐行执行，尾随换行会
/// 立即执行最后一行，危险命令更可能不可逆。因此粘贴前先判定：
/// 多行 / 尾随换行 / 危险命令 / 控制字符 / 超大内容需要预览确认，
/// 单行普通文本直接放行不打扰。危险口径复用 DangerousCommand，
/// 并补粘贴场景特有的管道执行、fork 炸弹等形态。
public enum PasteGuard {
    public enum Reason: Equatable {
        /// 内容含多行（lineCount 为实际行数，不含尾随空行）。
        case multiline(lineCount: Int)
        /// 单行但以换行结尾：粘贴即执行。
        case trailingNewline
        /// 命中危险命令模式（canonical 标签列表，如 "rm -rf"）。
        case dangerous(patterns: [String])
        /// 含 ESC 等控制字符（可能伪造终端序列，如 bracketed paste 终止符）。
        case controlCharacters
        /// 内容过长（字符数），误粘大段文本时给一次确认机会。
        case veryLarge(characterCount: Int)
    }

    public struct Assessment: Equatable {
        public var lineCount: Int
        public var characterCount: Int
        public var reasons: [Reason]
        public var requiresConfirmation: Bool { !reasons.isEmpty }
        public var isDangerous: Bool {
            reasons.contains { if case .dangerous = $0 { return true }; return false }
        }
        public var dangerousPatterns: [String] {
            for reason in reasons {
                if case .dangerous(let patterns) = reason { return patterns }
            }
            return []
        }
    }

    /// 超过此字符数视为超大粘贴。
    public static let largePasteThreshold = 50_000

    /// 粘贴特有危险形态（DangerousCommand 之外补充）：下载后直接管道
    /// 执行、fork 炸弹、init 关机、递归改权限/属主、覆写块设备。
    private static let extraPatterns: [(label: String, needles: [String])] = [
        ("curl | sh", ["curl ", "curl\t"]),
        ("wget | sh", ["wget ", "wget\t"]),
        (":(){ :|:& };:", [":(){", ":() {"]),
        ("init 0", ["init 0", "init 6", "telinit 0", "telinit 6"]),
        ("chmod -R", ["chmod -r ", "chmod -R "]),
        ("chown -R", ["chown -r ", "chown -R "]),
        ("dd of=/dev/", ["dd of=/dev/", "of=/dev/sd", "of=/dev/nvme", "of=/dev/mmcblk"]),
        ("mkfs", ["mkfs."]),
        ("rm -rf", ["rm -rf", "rm -fr", "rm -r -f", "rm -f -r",
                    "rm --recursive", "rm -rfv", "rm -frv"]),
    ]

    public static func assess(_ text: String) -> Assessment {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        let hasTrailingNewline = normalized.hasSuffix("\n") && normalized.count > 1
        if hasTrailingNewline, lines.last == "" { lines.removeLast() }
        // 纯换行/空内容不算多行。
        let meaningfulLines = lines.filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        let lineCount = max(meaningfulLines.count, text.isEmpty ? 0 : 1)

        var reasons: [Reason] = []
        if meaningfulLines.count > 1 {
            reasons.append(.multiline(lineCount: meaningfulLines.count))
        } else if hasTrailingNewline {
            reasons.append(.trailingNewline)
        }

        let patterns = dangerousPatterns(in: text)
        if !patterns.isEmpty {
            reasons.append(.dangerous(patterns: patterns))
        }

        if containsControlCharacters(text) {
            reasons.append(.controlCharacters)
        }
        if text.count > largePasteThreshold {
            reasons.append(.veryLarge(characterCount: text.count))
        }
        return Assessment(lineCount: lineCount,
                          characterCount: text.count,
                          reasons: reasons)
    }

    /// 命中的危险模式标签（去重、保序）。管道执行需同时出现下载工具
    /// 与管道到 shell 才命中，避免误伤普通 curl。
    public static func dangerousPatterns(in text: String) -> [String] {
        var result: [String] = []
        func add(_ label: String) {
            if !result.contains(label) { result.append(label) }
        }
        for pattern in DangerousCommand.matchedPatterns(in: text) {
            add(pattern)
        }
        let lowered = text.lowercased()
        let pipesToShell = ["| sh", "|sh", "| bash", "|bash", "| zsh", "|zsh",
                            "| sudo sh", "| sudo bash"]
            .contains { lowered.contains($0) }
        for extra in extraPatterns {
            if extra.label.hasSuffix("| sh") {
                if pipesToShell,
                   extra.needles.contains(where: { lowered.contains($0) }) {
                    add(extra.label)
                }
            } else if extra.needles.contains(where: { lowered.contains($0) }) {
                add(extra.label)
            }
        }
        return result
    }

    static func containsControlCharacters(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value == 0x7F { return true }
            if value < 0x20, value != 0x0A, value != 0x0D, value != 0x09 {
                return true
            }
        }
        return false
    }

    /// 把粘贴文本编码为发往终端的字节。
    /// - bracketed=true（设置开启且远端已启用 DECSET 2004）时用
    ///   ESC[200~ … ESC[201~ 包裹，并剥掉内容里伪造的终止/起始序列，
    ///   防止粘贴内容提前结束 bracketed 模式后注入命令；
    /// - 换行统一为 CR（与键盘回车一致，远端行 discipline 处理）。
    public static func encodeForTerminal(_ text: String,
                                         bracketed: Bool) -> [UInt8] {
        var body = text
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        if bracketed {
            body = body
                .replacingOccurrences(of: "\u{1B}[201~", with: "")
                .replacingOccurrences(of: "\u{1B}[200~", with: "")
            return Array("\u{1B}[200~".utf8) + Array(body.utf8)
                + Array("\u{1B}[201~".utf8)
        }
        return Array(body.utf8)
    }
}
