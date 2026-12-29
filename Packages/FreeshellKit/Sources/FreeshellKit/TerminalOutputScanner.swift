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
                    state = .osc
                    oscBuffer.removeAll(keepingCapacity: true)
                    oscOverflowKind = nil
                    cachedOscLimit = Self.oscPassthroughLimit
                    cachedOscStripped = false
                case 0x5B: // [
                    state = .csi
                    csiBuffer.removeAll(keepingCapacity: true)
                    filtered.append(contentsOf: [0x1B, 0x5B])
                default:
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
                    state = .osc
                    oscBuffer.removeAll(keepingCapacity: true)
                    oscOverflowKind = nil
                    cachedOscLimit = Self.oscPassthroughLimit
                    cachedOscStripped = false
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
                    state = .osc
                    oscBuffer.removeAll(keepingCapacity: true)
                    oscOverflowKind = nil
                    cachedOscLimit = Self.oscPassthroughLimit
                    cachedOscStripped = false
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
                    state = .ground
                }
            }
        }
        return (events, filtered)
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
            cachedOscLimit = 400 * 1024
        } else if head.hasPrefix("1337;File=") {
            cachedOscLimit = 7_200_000
        } else if head.hasPrefix("1337;") {
            cachedOscLimit = 400 * 1024
        } else {
            cachedOscLimit = Self.oscPassthroughLimit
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
            oscOverflowKind = head.hasPrefix("52;") ? "52" : "1337"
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
            events.append(kind == "52"
                ? .clipboardRejected
                : .inlineImageUnsupported(.tooLarge))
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
            case .write(let value): return [.clipboardWrite(value)]
            case .query(let selection): return [.clipboardQuery(selection: selection)]
            case .tooLarge: return [.clipboardRejected]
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
