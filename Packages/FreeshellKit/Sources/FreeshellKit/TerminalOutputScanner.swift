import Foundation

/// 终端输出旁路扫描器（数据层，FreeshellKit）。
///
/// SwiftTerm 1.21 没有公开的「命令完成」delegate，OSC 7 也只经 TerminalDelegate
/// 内部回调。因此在 feed 给 SwiftTerm 之前旁路扫描原始字节流，识别：
/// - BEL（0x07）：命令完成通知的先行信号（注意 OSC 终止符也是 BEL，需区分）；
/// - OSC 7：当前工作目录（file://host/path），联动 SFTP；
/// - OSC 133 A/B/C/D：shell integration，D 带退出码；
/// - OSC 777：桌面通知（title;body）；
/// - CSI ?1049/1047/47 h/l：alternate screen 进出（预测回显硬禁用判定）。
///
/// 状态机跨 chunk 保持；OSC 内容上限 4KB，超限丢弃防内存膨胀。不修改原始字节。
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
    }

    private enum State {
        case ground
        case escape                 // 已见 ESC
        case osc                    // ESC ] ... 等待 BEL 或 ST
        case oscEscape              // OSC 中见 ESC，等待 \
        case csi                    // ESC [ ... 等待 final byte
    }

    private var state: State = .ground
    private var oscBuffer: [UInt8] = []
    private var csiBuffer: [UInt8] = []
    private static let oscLimit = 4096
    private static let csiLimit = 64

    public init() {}

    public func reset() {
        state = .ground
        oscBuffer.removeAll()
        csiBuffer.removeAll()
    }

    /// 扫描一段输出，返回其中识别到的事件（按出现顺序）。
    public func scan(_ bytes: ArraySlice<UInt8>) -> [Event] {
        var events: [Event] = []
        for byte in bytes {
            switch state {
            case .ground:
                if byte == 0x07 {
                    events.append(.bell)
                } else if byte == 0x1B {
                    state = .escape
                }
            case .escape:
                switch byte {
                case 0x5D: // ]
                    state = .osc
                    oscBuffer.removeAll(keepingCapacity: true)
                case 0x5B: // [
                    state = .csi
                    csiBuffer.removeAll(keepingCapacity: true)
                default:
                    state = .ground
                }
            case .osc:
                if byte == 0x07 { // BEL 终止 OSC，不是响铃
                    if let event = parseOSC(oscBuffer) { events.append(event) }
                    state = .ground
                } else if byte == 0x1B {
                    state = .oscEscape
                } else if oscBuffer.count < Self.oscLimit {
                    oscBuffer.append(byte)
                }
            case .oscEscape:
                if byte == 0x5C { // ST
                    if let event = parseOSC(oscBuffer) { events.append(event) }
                    state = .ground
                } else if byte == 0x5D {
                    state = .osc
                    oscBuffer.removeAll(keepingCapacity: true)
                } else {
                    state = .ground
                }
            case .csi:
                if (0x40...0x7E).contains(byte) {
                    if let event = parseCSI(csiBuffer, final: byte) { events.append(event) }
                    state = .ground
                } else if csiBuffer.count < Self.csiLimit {
                    csiBuffer.append(byte)
                } else {
                    state = .ground
                }
            }
        }
        return events
    }

    private func parseOSC(_ buffer: [UInt8]) -> Event? {
        let text = String(decoding: buffer, as: UTF8.self)
        if text.hasPrefix("7;") {
            let url = String(text.dropFirst(2))
            if let path = Self.pathFromOSC7(url) {
                return .currentDirectory(path)
            }
            return nil
        }
        if text.hasPrefix("133;") {
            let rest = String(text.dropFirst(4))
            let fields = rest.split(separator: ";", omittingEmptySubsequences: false)
            guard let action = fields.first else { return nil }
            switch action {
            case "A": return .promptStart
            case "B": return .commandStart
            case "C": return .commandExecuted
            case "D":
                let code = fields.count > 1 ? Int(fields[1]) : nil
                return .commandFinished(exitCode: code)
            default: return nil
            }
        }
        if text.hasPrefix("777;notify;") {
            let rest = String(text.dropFirst("777;notify;".count))
            let parts = rest.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            let title = parts.first.map(String.init) ?? ""
            let body = parts.count > 1 ? String(parts[1]) : ""
            return .notify(title: title, body: body)
        }
        return nil
    }

    private func parseCSI(_ buffer: [UInt8], final: UInt8) -> Event? {
        // DEC private mode set/reset: CSI ? <modes> h/l
        guard buffer.first == 0x3F, final == 0x68 || final == 0x6C else { return nil }
        let modes = String(decoding: buffer.dropFirst(), as: UTF8.self)
            .split(separator: ";").compactMap { Int($0) }
        if modes.contains(1049) || modes.contains(1047) || modes.contains(47) {
            return .alternateScreen(active: final == 0x68)
        }
        return nil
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
