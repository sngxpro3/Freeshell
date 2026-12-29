import Foundation

/// 终端输出旁路扫描器（数据层，FreeshellKit）。
///
/// SwiftTerm 1.21 没有公开的「命令完成」delegate，OSC 7 也只经 TerminalDelegate
/// 内部回调。因此在 feed 给 SwiftTerm 之前旁路扫描原始字节流，识别：
/// - BEL（0x07）：命令完成通知的先行信号（注意 OSC 终止符也是 BEL，需区分）；
/// - OSC 7：当前工作目录（file://host/path），联动 SFTP；
/// - OSC 52：剪贴板写入/查询（大小限制见 OSC52Parser）；
/// - OSC 133 A/B/C/D：shell integration，D 带退出码；
/// - OSC 777：桌面通知（title;body）；
/// - OSC 1337 File=：iTerm2 内联图片（大小限制见 InlineImageParser）；
/// - CSI ?1049/1047/47 h/l：alternate screen 进出（预测回显硬禁用判定）；
/// - CSI ?2004 h/l：bracketed paste 模式（粘贴包裹判定）。
///
/// 状态机跨 chunk 保持。scanFiltering 额外返回过滤后字节：OSC 52 与
/// OSC 1337 图片序列被剥掉再喂 SwiftTerm/回滚缓冲——一是避免 SwiftTerm
/// 自带 clipboardCopy 绕过设置开关与大小限制重复写剪贴板，二是避免
/// 数 MB base64 冲垮 512KB 回滚环、污染回滚导出。其余序列原样透传，
/// 不破坏 OSC 133/7/8、BEL 与查找/回滚。OSC 缓冲上限按类型分级：
/// 普通 64KB（超限透传且不再解析）、OSC 52 约 400KB、图片约 7.2MB，
/// 超限丢弃并上报拒绝事件，防内存膨胀。
public final class TerminalOutputScanner {
    /// 功能开关短路：关闭的功能在扫描层就不解码/不缓冲大载荷，
    /// 只剥掉序列（图片关闭时仍给一个 disabled 占位事件）。
    /// 调用方在设置变化时更新，下一段输出立即生效。
    public struct Options: Equatable {
        public var clipboardWriteEnabled: Bool
        public var clipboardReadEnabled: Bool
        public var inlineImagesEnabled: Bool
        public init(clipboardWriteEnabled: Bool = true,
                    clipboardReadEnabled: Bool = false,
                    inlineImagesEnabled: Bool = true) {
            self.clipboardWriteEnabled = clipboardWriteEnabled
            self.clipboardReadEnabled = clipboardReadEnabled
            self.inlineImagesEnabled = inlineImagesEnabled
        }
    }

    public var options = Options()

    public enum Event: Equatable {
        case bell
        case currentDirectory(String)
        case promptStart          // OSC 133 A
        case commandStart         // OSC 133 B（用户开始输入）
        case commandExecuted      // OSC 133 C（命令开始执行）
        case commandFinished(exitCode: Int?) // OSC 133 D
        case notify(title: String, body: String) // OSC 777
        case alternateScreen(active: Bool)
        case bracketedPaste(active: Bool) // CSI ?2004
        case clipboardWrite(String)       // OSC 52 写入（已限 256KB）
        case clipboardQuery(selection: String) // OSC 52 查询（Pd="?"）
        case clipboardRejected            // OSC 52 超限
        case inlineImage(TerminalInlineImage) // OSC 1337 File=
        case inlineImageUnsupported(InlineImageUnsupportedReason)
    }

    private enum State {
        case ground
        case escape                 // 已见 ESC
        case osc                    // ESC ] ... 等待 BEL 或 ST（缓冲中）
        case oscEscape              // OSC 中见 ESC，等待 \
        case oscPassthrough         // 超限的普通 OSC：透传字节等终止符
        case oscPassthroughEscape   // 透传中见 ESC，等待 \
        case csi                    // ESC [ ... 等待 final byte（透传中）
        case csiPassthrough         // 超长 CSI：透传到 final byte，不误扫内部
        case escapeIntermediate     // ESC + 中间字节（字符集等），等 final
        case stringSequence         // DCS/APC/SOS/PM：透传到 ST，内部不扫描
        case stringSequenceEscape   // 字符串序列中见 ESC，等待 \
    }

    private var state: State = .ground
    private var oscBuffer: [UInt8] = []
    private var csiBuffer: [UInt8] = []
    /// 当前 OSC 已超限且属剥离类型（52/1337）：丢弃后续字节，
    /// 终止时上报拒绝事件。值为类型标记 "52" / "1337"。
    private var oscOverflowKind: String?
    /// 前缀判定缓存：缓冲超过 24 字节后类型不再变化，避免逐字节
    /// 构造前缀字符串（图片 base64 可达数 MB）。
    private var cachedOscLimit = TerminalOutputScanner.oscPassthroughLimit
    private var cachedOscStripped = false
    private static let oscPassthroughLimit = 64 * 1024
    private static let csiLimit = 64

    public init() {}

    public func reset() {
        state = .ground
        oscBuffer.removeAll()
        csiBuffer.removeAll()
        oscOverflowKind = nil
        cachedOscLimit = Self.oscPassthroughLimit
        cachedOscStripped = false
    }

    /// 扫描一段输出，返回其中识别到的事件（按出现顺序）。
    public func scan(_ bytes: ArraySlice<UInt8>) -> [Event] {
        scanFiltering(bytes).events
    }

    /// 扫描并返回事件 + 过滤后字节（剥掉 OSC 52 / OSC 1337 图片序列）。
    public func scanFiltering(_ bytes: ArraySlice<UInt8>)
        -> (events: [Event], filtered: [UInt8]) {
        var events: [Event] = []
        var filtered: [UInt8] = []
        filtered.reserveCapacity(bytes.count)
        for byte in bytes {
            switch state {
            case .ground:
                if byte == 0x07 {
                    events.append(.bell)
                    filtered.append(byte)
                } else if byte == 0x1B {
                    state = .escape
                } else {
                    filtered.append(byte)
                }
            case .escape:
                switch byte {
                case 0x5D: // ]
                    beginOSC()
                case 0x5B: // [
                    state = .csi
                    csiBuffer.removeAll(keepingCapacity: true)
                    filtered.append(contentsOf: [0x1B, 0x5B])
                case 0x50, 0x5F, 0x58, 0x5E:
                    // DCS (P) / APC (_) / SOS (X) / PM (^)：
                    // tmux passthrough、sixel、kitty graphics 等
                    // 载荷内部的 BEL/ESC] 不是响铃/OSC，整段透传
                    // 给 SwiftTerm，只等 ST 终止。
                    state = .stringSequence
                    filtered.append(contentsOf: [0x1B, byte])
                case 0x20...0x2F:
                    // 中间字节序列（ESC ( B 字符集、ESC # 8 等）。
                    state = .escapeIntermediate
                    filtered.append(contentsOf: [0x1B, byte])
                default:
                    state = .ground
                    filtered.append(contentsOf: [0x1B, byte])
                }
            case .escapeIntermediate:
                filtered.append(byte)
                if (0x30...0x7E).contains(byte) {
                    state = .ground
                } else if byte == 0x1B {
                    // 未完成的中间序列被新 ESC 打断：已透传部分保留，
                    // 新 ESC 重新走 escape 状态（其字节尚未透传）。
                    filtered.removeLast()
                    state = .escape
                } else if !(0x20...0x2F).contains(byte) {
                    state = .ground
                }
            case .stringSequence:
                if byte == 0x1B {
                    state = .stringSequenceEscape
                } else {
                    filtered.append(byte)
                }
            case .stringSequenceEscape:
                if byte == 0x5C { // ST，字符串序列正常终止
                    filtered.append(contentsOf: [0x1B, 0x5C])
                    state = .ground
                } else if byte == 0x5D { // 被新 OSC 打断
                    beginOSC()
                } else if byte == 0x5B { // 被 CSI 打断
                    state = .csi
                    csiBuffer.removeAll(keepingCapacity: true)
                    filtered.append(contentsOf: [0x1B, 0x5B])
                } else if byte == 0x50 || byte == 0x5F
                            || byte == 0x58 || byte == 0x5E {
                    state = .stringSequence
                    filtered.append(contentsOf: [0x1B, byte])
                } else if (0x20...0x2F).contains(byte) {
                    state = .escapeIntermediate
                    filtered.append(contentsOf: [0x1B, byte])
                } else {
                    state = .ground
                    filtered.append(contentsOf: [0x1B, byte])
                }
            case .osc:
                if byte == 0x07 { // BEL 终止 OSC，不是响铃
                    finishOSC(terminator: [0x07], events: &events,
                              filtered: &filtered)
                    state = .ground
                } else if byte == 0x1B {
                    state = .oscEscape
                } else {
                    appendOSCByte(byte, filtered: &filtered)
                }
            case .oscEscape:
                if byte == 0x5C { // ST
                    finishOSC(terminator: [0x1B, 0x5C], events: &events,
                              filtered: &filtered)
                    state = .ground
                } else if byte == 0x5D {
                    // 未终止的旧 OSC 被新 OSC 打断：旧的按未完成丢弃/透传，
                    // 新的重新缓冲（与旧行为一致，不误报事件）。
                    flushUnfinishedOSC(filtered: &filtered)
                    beginOSC()
                } else {
                    // ESC 后不是 \：OSC 被其它序列打断。先把已缓冲部分
                    // 按原样透传（剥离类型则丢弃），再按 escape 状态
                    // 处理当前字节，避免吞掉后续序列的起始。
                    flushUnfinishedOSC(filtered: &filtered)
                    if byte == 0x5B { // [
                        state = .csi
                        csiBuffer.removeAll(keepingCapacity: true)
                        filtered.append(contentsOf: [0x1B, 0x5B])
                    } else {
                        state = .ground
                        filtered.append(contentsOf: [0x1B, byte])
                    }
                }
            case .oscPassthrough:
                if byte == 0x07 {
                    filtered.append(byte)
                    state = .ground
                } else if byte == 0x1B {
                    state = .oscPassthroughEscape
                } else {
                    filtered.append(byte)
                }
            case .oscPassthroughEscape:
                if byte == 0x5C {
                    filtered.append(contentsOf: [0x1B, 0x5C])
                    state = .ground
                } else if byte == 0x5D {
                    // 新 OSC 开始：透传的 ESC 已属新序列，重新缓冲。
                    beginOSC()
                } else if byte == 0x5B {
                    state = .csi
                    csiBuffer.removeAll(keepingCapacity: true)
                    filtered.append(contentsOf: [0x1B, 0x5B])
                } else {
                    state = .ground
                    filtered.append(contentsOf: [0x1B, byte])
                }
            case .csi:
                filtered.append(byte)
                if (0x40...0x7E).contains(byte) {
                    events.append(contentsOf: parseCSI(csiBuffer, final: byte))
                    state = .ground
                } else if csiBuffer.count < Self.csiLimit {
                    csiBuffer.append(byte)
                } else {
                    // 超长 CSI 不再解析，但剩余字节仍属该序列：
                    // 透传到 final byte，避免内部 BEL/ESC 被误扫。
                    state = .csiPassthrough
                }
            case .csiPassthrough:
                filtered.append(byte)
                if (0x40...0x7E).contains(byte) {
                    state = .ground
                }
            }
        }
        return (events, filtered)
    }

    private func beginOSC() {
        state = .osc
        oscBuffer.removeAll(keepingCapacity: true)
        oscOverflowKind = nil
        cachedOscLimit = Self.oscPassthroughLimit
        cachedOscStripped = false
    }

    // MARK: - OSC 缓冲与分级上限

    /// 当前 OSC 是否属剥离类型（52 / 1337 图片相关）。
    private var oscIsStrippedKind: Bool { cachedOscStripped }

    private var oscLimit: Int { cachedOscLimit }

    /// 缓冲尚短时按前缀刷新类型缓存；超过 24 字节后前缀已定型。
    private func refreshOscKindCache() {
        guard oscBuffer.count <= 24 else { return }
        let head = String(decoding: oscBuffer.prefix(24), as: UTF8.self)
        cachedOscStripped = head.hasPrefix("52;")
            || head.hasPrefix("1337;File=")
            || head.hasPrefix("1337;MultipartFile=")
            || head.hasPrefix("1337;FilePart=")
            || head.hasPrefix("1337;FileEnd")
        if head.hasPrefix("52;") {
            // 写关闭时只需缓冲到能区分查询（Pd="?"）为止，
            // 不为将被丢弃的剪贴板载荷留 400KB 缓冲。
            cachedOscLimit = options.clipboardWriteEnabled
                ? 400 * 1024 : 1024
        } else if head.hasPrefix("1337;File=") {
            cachedOscLimit = options.inlineImagesEnabled
                ? 7_200_000 : 1024
        } else if head.hasPrefix("1337;") {
            cachedOscLimit = 400 * 1024
        } else {
            cachedOscLimit = Self.oscPassthroughLimit
        }
        applyDisabledShortCircuit(head: head)
    }

    /// 开关关闭的 OSC 52 / 1337 图片：一旦前缀可判定就转入
    /// 丢弃模式（复用 oscOverflowKind 通道），后续载荷字节
    /// 不再缓冲、不解码 base64。finishOSC 按标记决定是否
    /// 上报 disabled 占位（图片）或静默（剪贴板）。
    private func applyDisabledShortCircuit(head: String) {
        guard oscOverflowKind == nil else { return }
        if head.hasPrefix("1337;File=") || head.hasPrefix("1337;MultipartFile=") {
            if !options.inlineImagesEnabled {
                oscOverflowKind = "1337-disabled"
                oscBuffer.removeAll(keepingCapacity: false)
            }
            return
        }
        if head.hasPrefix("1337;FilePart=") || head.hasPrefix("1337;FileEnd") {
            if !options.inlineImagesEnabled {
                oscOverflowKind = "1337-silent"
                oscBuffer.removeAll(keepingCapacity: false)
            }
            return
        }
        guard head.hasPrefix("52;") else { return }
        if !options.clipboardWriteEnabled, !options.clipboardReadEnabled {
            oscOverflowKind = "52-silent"
            oscBuffer.removeAll(keepingCapacity: false)
            return
        }
        // Pd 首字节可判定后：查询看读开关，写入看写开关。
        let rest = head.dropFirst(3)
        guard let separator = rest.firstIndex(of: ";") else { return }
        let payloadStart = rest.index(after: separator)
        guard payloadStart < rest.endIndex else { return }
        let isQuery = rest[payloadStart] == "?"
        if (isQuery && !options.clipboardReadEnabled)
            || (!isQuery && !options.clipboardWriteEnabled) {
            oscOverflowKind = "52-silent"
            oscBuffer.removeAll(keepingCapacity: false)
        }
    }

    private func appendOSCByte(_ byte: UInt8, filtered: inout [UInt8]) {
        if oscOverflowKind != nil { return } // 超限剥离中，丢弃
        if oscBuffer.count < oscLimit {
            oscBuffer.append(byte)
            refreshOscKindCache()
            return
        }
        // 达到上限：剥离类型转入丢弃模式并记类型；普通 OSC 则把
        // 已缓冲部分透传出去，后续字节流式透传（不再解析事件）。
        if oscIsStrippedKind {
            let head = String(decoding: oscBuffer.prefix(8), as: UTF8.self)
            if head.hasPrefix("52;") {
                // 写关闭时超限只是被丢弃的载荷，不报「超限」提示。
                oscOverflowKind = options.clipboardWriteEnabled
                    ? "52" : "52-silent"
            } else if !options.inlineImagesEnabled {
                oscOverflowKind = "1337-disabled"
            } else {
                oscOverflowKind = "1337"
            }
            oscBuffer.removeAll(keepingCapacity: false)
        } else {
            filtered.append(contentsOf: [0x1B, 0x5D])
            filtered.append(contentsOf: oscBuffer)
            filtered.append(byte)
            oscBuffer.removeAll(keepingCapacity: false)
            state = .oscPassthrough
        }
    }

    /// OSC 正常终止：解析事件；剥离类型不进 filtered，其余原样透传。
    private func finishOSC(terminator: [UInt8], events: inout [Event],
                           filtered: inout [UInt8]) {
        if let kind = oscOverflowKind {
            switch kind {
            case "52":
                events.append(.clipboardRejected)
            case "1337":
                events.append(.inlineImageUnsupported(.tooLarge))
            case "1337-disabled":
                events.append(.inlineImageUnsupported(.disabled))
            default:
                break // 52-silent / 1337-silent：开关关闭，静默丢弃
            }
            oscOverflowKind = nil
            oscBuffer.removeAll(keepingCapacity: true)
            return
        }
        events.append(contentsOf: parseOSC(oscBuffer))
        if !oscIsStrippedKind {
            filtered.append(contentsOf: [0x1B, 0x5D])
            filtered.append(contentsOf: oscBuffer)
            filtered.append(contentsOf: terminator)
        }
        oscBuffer.removeAll(keepingCapacity: true)
    }

    /// OSC 被打断（无终止符）：剥离类型丢弃，其余透传已缓冲部分。
    private func flushUnfinishedOSC(filtered: inout [UInt8]) {
        if oscOverflowKind == nil, !oscIsStrippedKind, !oscBuffer.isEmpty {
            filtered.append(contentsOf: [0x1B, 0x5D])
            filtered.append(contentsOf: oscBuffer)
        }
        oscBuffer.removeAll(keepingCapacity: true)
        oscOverflowKind = nil
    }

    private func parseOSC(_ buffer: [UInt8]) -> [Event] {
        let text = String(decoding: buffer, as: UTF8.self)
        if text.hasPrefix("7;") {
            let url = String(text.dropFirst(2))
            if let path = Self.pathFromOSC7(url) {
                return [.currentDirectory(path)]
            }
            return []
        }
        if text.hasPrefix("52;") {
            switch OSC52Parser.parse(String(text.dropFirst(3))) {
            case .write(let value):
                return options.clipboardWriteEnabled
                    ? [.clipboardWrite(value)] : []
            case .query(let selection):
                return options.clipboardReadEnabled
                    ? [.clipboardQuery(selection: selection)] : []
            case .tooLarge:
                return options.clipboardWriteEnabled
                    ? [.clipboardRejected] : []
            case .invalid: return []
            }
        }
        if text.hasPrefix("133;") {
            let rest = String(text.dropFirst(4))
            let fields = rest.split(separator: ";", omittingEmptySubsequences: false)
            guard let action = fields.first else { return [] }
            switch action {
            case "A": return [.promptStart]
            case "B": return [.commandStart]
            case "C": return [.commandExecuted]
            case "D":
                let code = fields.count > 1 ? Int(fields[1]) : nil
                return [.commandFinished(exitCode: code)]
            default: return []
            }
        }
        if text.hasPrefix("777;notify;") {
            let rest = String(text.dropFirst("777;notify;".count))
            let parts = rest.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            let title = parts.first.map(String.init) ?? ""
            let body = parts.count > 1 ? String(parts[1]) : ""
            return [.notify(title: title, body: body)]
        }
        if text.hasPrefix("1337;") {
            if !options.inlineImagesEnabled {
                let rest = text.dropFirst(5)
                if rest.hasPrefix("File=") || rest.hasPrefix("MultipartFile=") {
                    return [.inlineImageUnsupported(.disabled)]
                }
                return []
            }
            switch InlineImageParser.parse(String(text.dropFirst(5))) {
            case .image(let image): return [.inlineImage(image)]
            case .unsupported(let reason): return [.inlineImageUnsupported(reason)]
            case .notImage: return []
            }
        }
        return []
    }

    private func parseCSI(_ buffer: [UInt8], final: UInt8) -> [Event] {
        // DEC private mode set/reset: CSI ? <modes> h/l
        guard buffer.first == 0x3F, final == 0x68 || final == 0x6C else { return [] }
        let modes = String(decoding: buffer.dropFirst(), as: UTF8.self)
            .split(separator: ";").compactMap { Int($0) }
        var events: [Event] = []
        if modes.contains(1049) || modes.contains(1047) || modes.contains(47) {
            events.append(.alternateScreen(active: final == 0x68))
        }
        if modes.contains(2004) {
            events.append(.bracketedPaste(active: final == 0x68))
        }
        return events
    }

    /// OSC 7 值形如 file://hostname/path（path 百分号编码），提取解码后的路径。
    static func pathFromOSC7(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("file://") {
            let afterScheme = trimmed.dropFirst("file://".count)
            guard let slash = afterScheme.firstIndex(of: "/") else { return nil }
            let path = String(afterScheme[slash...])
            return path.removingPercentEncoding ?? path
        }
        if trimmed.hasPrefix("/") {
            return trimmed.removingPercentEncoding ?? trimmed
        }
        return nil
    }
}

// MARK: - 终端输入纯逻辑（键盘条修饰键 / 预测回显 / 队列 / 探活）

/// Ctrl/Alt 粘滞修饰变换（键盘条核心键与符号键共用）。
/// 旧实现只变换单字节字母，Ctrl+方向/Home/End/PgUp 等多字节
/// 序列原样发出且粘滞不清，用户以为按了 Ctrl+← 实际只是 ←。
public enum TerminalInputModifiers {
    public struct Result: Equatable {
        public var bytes: [UInt8]
        public var consumedCtrl: Bool
        public var consumedAlt: Bool
    }

    public static func transform(_ bytes: [UInt8], ctrl: Bool,
                                 alt: Bool) -> Result {
        var out = bytes
        var consumedCtrl = false
        if ctrl {
            if let transformed = ctrlTransformed(bytes) {
                out = transformed
                consumedCtrl = true
            }
        }
        var consumedAlt = false
        if alt, !out.isEmpty {
            // Alt = ESC 前缀；本身已是 ESC 开头的序列同样加前缀
            //（Alt+方向 = ESC ESC [ D，readline/vi 均按 Meta 识别）。
            out = [0x1B] + out
            consumedAlt = true
        }
        return Result(bytes: out, consumedCtrl: consumedCtrl,
                      consumedAlt: consumedAlt)
    }

    private static func ctrlTransformed(_ bytes: [UInt8]) -> [UInt8]? {
        if bytes.count == 1 {
            let byte = bytes[0]
            switch byte {
            case 0x61...0x7A: return [byte - 0x60]        // a-z
            case 0x41...0x5A: return [byte - 0x40]        // A-Z
            case 0x20, 0x40: return [0x00]                // Ctrl-Space / Ctrl-@
            case 0x5B: return [0x1B]                      // Ctrl-[
            case 0x5C: return [0x1C]                      // Ctrl-\
            case 0x5D: return [0x1D]                      // Ctrl-]
            case 0x5E: return [0x1E]                      // Ctrl-^
            case 0x5F, 0x2F: return [0x1F]                // Ctrl-_ / Ctrl-/
            case 0x3F: return [0x7F]                      // Ctrl-?
            case 0x09, 0x0D, 0x1B: return [byte]          // Tab/Enter/Esc 本身
            default: return nil
            }
        }
        // CSI 序列加修饰参数 5（Ctrl）：ESC [ D -> ESC [ 1;5 D，
        // ESC [ 5 ~ -> ESC [ 5;5 ~，ESC [ H/F 同理。
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.hasPrefix("\u{1B}[") else { return nil }
        let body = String(text.dropFirst(2))
        guard let final = body.last, final.isLetter || final == "~" else {
            return nil
        }
        let params = String(body.dropLast())
        if params.isEmpty {
            return Array("\u{1B}[1;5\(final)".utf8)
        }
        if params.allSatisfy({ $0.isNumber }) {
            return Array("\u{1B}[\(params);5\(final)".utf8)
        }
        return nil
    }
}

/// 预测回显对账器：本地先显示用户输入，服务器回显到达后
/// 吞掉重复部分；分叉时用退格擦除未对上的预测再显示真实
/// 输出。旧实现按字节逐个回滚且回显分片（只到一半）会被
/// 误判分叉整段回滚；这里按字素簇记宽度（CJK/全角占 2 格），
/// 回显只匹配前缀时保留剩余预测等下一片。
public struct PredictedEchoReconciler: Equatable {
    private struct Entry: Equatable {
        var bytes: [UInt8]
        var width: Int
    }
    private var entries: [Entry] = []
    public init() {}
    public var isEmpty: Bool { entries.isEmpty }
    public var pendingByteCount: Int {
        entries.reduce(0) { $0 + $1.bytes.count }
    }
    public var pendingBytes: [UInt8] { entries.flatMap { $0.bytes } }

    /// 尝试预测一段输入。仅可打印文本（无控制字符/换行/Tab），
    /// 最多 8 个字素簇；不可预测返回 false 且不改变状态。
    public mutating func predict(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty, bytes.count <= 64 else { return false }
        guard let text = String(bytes: bytes, encoding: .utf8) else {
            return false
        }
        var newEntries: [Entry] = []
        for character in text {
            guard character.unicodeScalars.allSatisfy({
                $0.value >= 0x20 && $0.value != 0x7F
            }) else { return false }
            newEntries.append(Entry(bytes: Array(String(character).utf8),
                                    width: Self.displayWidth(of: character)))
        }
        guard !newEntries.isEmpty, newEntries.count <= 8 else { return false }
        entries.append(contentsOf: newEntries)
        return true
    }

    /// 与服务器输出对账，返回应真正喂给终端的字节。
    public mutating func reconcile(with bytes: [UInt8]) -> [UInt8] {
        guard !entries.isEmpty else { return bytes }
        let pending = pendingBytes
        var matched = 0
        while matched < bytes.count, matched < pending.count,
              bytes[matched] == pending[matched] {
            matched += 1
        }
        if matched == pending.count {
            entries = []
            return Array(bytes[matched...])
        }
        if matched == bytes.count {
            // 回显只到一半且完全吻合：保留剩余预测等下一片，
            // 不回滚（旧实现此处误判分叉）。
            dropMatchedBytes(matched)
            return []
        }
        // 分叉：擦除未对上的预测，再原样显示分叉后的真实输出。
        dropMatchedBytes(matched)
        let rollback = rollbackBytes()
        entries = []
        return rollback + Array(bytes[matched...])
    }

    /// 放弃全部预测，返回擦除已显示预测所需的退格序列。
    public mutating func rollback() -> [UInt8] {
        let bytes = rollbackBytes()
        entries = []
        return bytes
    }

    public mutating func reset() { entries = [] }

    private func rollbackBytes() -> [UInt8] {
        var result: [UInt8] = []
        for entry in entries.reversed() {
            for _ in 0..<max(entry.width, 1) {
                result += [0x08, 0x20, 0x08]
            }
        }
        return result
    }

    private mutating func dropMatchedBytes(_ count: Int) {
        var remaining = count
        while remaining > 0, let first = entries.first {
            if first.bytes.count <= remaining {
                remaining -= first.bytes.count
                entries.removeFirst()
            } else {
                // 字素簇被回显分片切开：保留未到字节，宽度不变。
                entries[0].bytes = Array(first.bytes[remaining...])
                remaining = 0
            }
        }
    }

    static func displayWidth(of character: Character) -> Int {
        for scalar in character.unicodeScalars {
            let value = scalar.value
            if (0x1100...0x115F).contains(value)
                || (0x2E80...0xA4CF).contains(value)
                || (0xAC00...0xD7A3).contains(value)
                || (0xF900...0xFAFF).contains(value)
                || (0xFE30...0xFE6F).contains(value)
                || (0xFF00...0xFF60).contains(value)
                || (0xFFE0...0xFFE6).contains(value)
                || (0x1F300...0x1FAFF).contains(value)
                || (0x20000...0x3FFFD).contains(value) {
                return 2
            }
        }
        return 1
    }
}

/// 输入队列代次与上限：断开/重连/关闭时 bump 代次，旧代次
/// 排队输入一律丢弃（绝不把断线前敲的命令/密码灌进新 shell）；
/// 队列字节/条数封顶，洪泛输入丢弃超限部分而非无限积压。
public struct TerminalInputQueuePolicy: Equatable {
    public private(set) var generation: Int = 0
    public private(set) var queuedBytes: Int = 0
    public private(set) var queuedItems: Int = 0
    public var maxQueuedBytes: Int
    public var maxQueuedItems: Int

    public init(maxQueuedBytes: Int = 1024 * 1024,
                maxQueuedItems: Int = 512) {
        self.maxQueuedBytes = maxQueuedBytes
        self.maxQueuedItems = maxQueuedItems
    }

    /// 入队判定。单条超上限但队列为空时放行（用户已确认的
    /// 大粘贴不能被静默截断），其余超限丢弃。
    public mutating func enqueue(byteCount: Int) -> Bool {
        guard byteCount > 0 else { return false }
        if queuedItems >= maxQueuedItems { return false }
        if queuedBytes > 0, queuedBytes + byteCount > maxQueuedBytes {
            return false
        }
        queuedBytes += byteCount
        queuedItems += 1
        return true
    }

    /// 消费者取走一条（仅当前代次计账；旧代次在 bump 时已清零）。
    public mutating func dequeue(byteCount: Int, generation itemGeneration: Int) {
        guard itemGeneration == generation else { return }
        queuedBytes = max(0, queuedBytes - byteCount)
        queuedItems = max(0, queuedItems - 1)
    }

    /// 新连接/断开/关闭：代次 +1 并清零计账，旧排队项作废。
    @discardableResult
    public mutating func advanceGeneration() -> Int {
        generation += 1
        queuedBytes = 0
        queuedItems = 0
        return generation
    }
}

/// 探活连续失败计数：单次 exec 探活失败（通道抢占/瞬时抖动）
/// 不断开，连续达到阈值才判定连接已死；任一成功或 PTY
/// 输出活动清零。
public struct TerminalProbeFailureTracker: Equatable {
    public private(set) var consecutiveFailures: Int = 0
    public var threshold: Int
    public init(threshold: Int = 3) {
        self.threshold = max(threshold, 1)
    }
    /// 记录一次探活结果，返回是否已达断开阈值。
    @discardableResult
    public mutating func record(success: Bool) -> Bool {
        if success {
            consecutiveFailures = 0
            return false
        }
        consecutiveFailures += 1
        return consecutiveFailures >= threshold
    }
    public mutating func reset() { consecutiveFailures = 0 }
}

/// 待执行外部动作（深链/快捷指令/小组件）：绑定目标主机与
/// 来源、带过期时间。旧实现 pendingCommand 是全局裸字符串，
/// 任意下一次连接（哪怕连的是别的主机）都会消费它，且
/// 放多久都有效。
public struct PendingTerminalAction: Equatable {
    public enum Source: String, Equatable {
        case deepLink
        case shortcut
        case widget
        case external
    }
    public var hostID: UUID
    public var command: String?
    public var source: Source
    public var createdAt: Date
    public var ttl: TimeInterval

    public init(hostID: UUID, command: String?, source: Source,
                createdAt: Date = Date(), ttl: TimeInterval = 300) {
        self.hostID = hostID
        self.command = command
        self.source = source
        self.createdAt = createdAt
        self.ttl = ttl
    }

    public func isExpired(now: Date = Date()) -> Bool {
        now.timeIntervalSince(createdAt) > ttl
    }

    /// 是否仍可对该主机执行（未过期且主机匹配）。
    public func isValid(for hostID: UUID, now: Date = Date()) -> Bool {
        self.hostID == hostID && !isExpired(now: now)
    }
}

/// 键盘条核心键顺序去重：用户保存的顺序可能含重复 id
///（旧版本/同步合并），ForEach 以 id 为标识时重复会渲染
/// 两份同键且状态串扰。去重保序、过滤未知、补齐缺失。
public enum TerminalKeyboardBarOrder {
    public static func deduplicated(saved: [String],
                                    defaultOrder: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in saved where defaultOrder.contains(id) && !seen.contains(id) {
            seen.insert(id)
            result.append(id)
        }
        for id in defaultOrder where !seen.contains(id) {
            seen.insert(id)
            result.append(id)
        }
        return result
    }
}
