import Foundation
import SwiftUI
import UIKit
import Citadel
import NIO
import NIOSSH
import Network
import UserNotifications
import SwiftTerm
import FreeshellKit

/// 待用户确认的主机指纹（首次连接或指纹变更）。确认前连接被拒绝，绝不自动信任。
struct PendingHostKey: Equatable {
    var hostname: String
    var port: Int
    var fingerprint: String
    var publicKey: String
    var changed: Bool
    var expectedFingerprint: String?
}

enum SessionState: Equatable {
    case idle
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case disconnected(String?)
}

/// 一个终端会话：持有 SSH 连接与 PTY，输出喂给 SwiftTerm，输入来自键盘条/软键盘。
final class TerminalSession: ObservableObject, Identifiable {
    let id = UUID()
    let host: HostProfile
    @Published var state: SessionState = .idle
    @Published var title: String
    @Published var lastError: String?
    /// 非 nil 表示连接因主机指纹未确认被拒绝，UI 应提供「信任并连接」。
    @Published var pendingHostKey: PendingHostKey?
    /// 登录提示（MOTD）折叠文本，非 nil 时终端顶部显示「登录提示 ›」条。
    @Published var loginBannerText: String?
    /// 会话往返延迟（毫秒，SSH exec 往返测量），未知为 nil。
    @Published var latencyMs: Double?
    /// 自动重连倒计时秒数，nil 表示不在等待重连。
    @Published var reconnectCountdown: Int?
    /// 网络切换提示类型："wifi" / "cellular" / "other"，短暂显示后自动清除。
    @Published var networkNoticeKind: String?
    /// OSC 7 上报的远端当前目录（联动 SFTP 打开位置）。
    @Published var currentDirectory: String?
    /// 是否处于 alternate screen（vim/tmux 全屏），预测回显硬禁用判定。
    @Published var alternateScreenActive = false
    /// 最近一条命令退出码（OSC 133 D），未知为 nil。
    @Published var lastExitCode: Int?
    /// 延迟打点：本地入队→写完成毫秒 / 写完成→首个回显毫秒（与 exec RTT 分开）。
    @Published var localWriteMs: Double?
    @Published var echoMs: Double?
    /// 密码提示输入的密码（仅内存保留，供信任后重连；成功后写入 Keychain 并清除）。
    private var lastPasswordOverride: String?
    /// 最近一次连接用的 AppState（弱引用），供重连/网络恢复时使用。
    private(set) weak var lastAppState: AppState?
    /// 当前终端视图（弱引用），供键盘条修饰键/查找/收起键盘使用。
    weak var terminalView: TerminalView?

    private(set) var connection: SSHConnection?
    private var writer: TTYStdinWriter?
    private var ptyTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var bannerTimeoutTask: Task<Void, Never>?
    private var userClosed = false
    var cols: Int = 80
    var rows: Int = 24
    var onOutput: ((ArraySlice<UInt8>) -> Void)?
    /// 回滚环形缓冲（512KiB 定容），snapshot 供回放/复制/导出。
    private(set) var outputRing = ByteRingBuffer(capacity: 512 * 1024)
    var outputBuffer: [UInt8] { outputRing.snapshot() }

    /// 输出旁路扫描（BEL / OSC 7 / OSC 133 / alternate screen）。
    private let scanner = TerminalOutputScanner()
    private var commandStartedAt: Date?
    private var lastBellNotifyAt: Date?
    /// 串行发送队列：单消费者保序写 PTY，消除每键一个无序 Task。
    private var sendContinuation: AsyncStream<[UInt8]>.Continuation?
    private var sendTask: Task<Void, Never>?
    private var lastInputAt: Date?
    private var lastWriteDoneAt: Date?
    /// 预测回显待对账字节（实验性，默认关）。
    private var predictedPending: [UInt8] = []
    private var passwordPromptSuspected = false

    // MOTD 折叠捕获状态：连接初期暂扣输出，识别到 shell 提示符后
    // 把提示符之前的内容折叠为 loginBannerText，只把提示符起的内容喂终端。
    private var bannerCapturing = false
    private var bannerBytes: [UInt8] = []

    init(host: HostProfile) {
        self.host = host
        self.title = host.name.isEmpty ? host.hostname : host.name
    }

    var hostDisplayName: String {
        host.name.isEmpty ? host.hostname : host.name
    }

    @MainActor
    func connect(state appState: AppState, passwordOverride: String? = nil,
                 isReconnect: Bool = false) async throws {
        guard state != .connecting else { return }
        userClosed = false
        lastAppState = appState
        reconnectCountdown = nil
        state = .connecting
        lastError = nil
        if let passwordOverride { lastPasswordOverride = passwordOverride }
        do {
            let conn = try await SSHConnector.connect(
                host: host, state: appState,
                passwordOverride: passwordOverride ?? lastPasswordOverride,
                skipBiometricGate: isReconnect)
            connection = conn
            pendingHostKey = nil
            if let password = lastPasswordOverride, host.authKind == "password", host.identityID == nil {
                KeychainStore.shared.set(password, for: KeychainStore.passwordAccount(hostID: host.id))
            }
            lastPasswordOverride = nil
            appState.markConnected(host.id)
            appState.touchKnownHost(hostname: host.hostname, port: host.port)
            state = .connected
            beginBannerCapture(enabled: appState.settings.collapseLoginBanner)
            startPTY(appState: appState)
            startKeepalive()
            updateLiveActivity(appState: appState)
            Task { await self.measureLatency() }
        } catch {
            if let fsError = error as? FreeshellError {
                switch fsError {
                case .hostKeyUnknown(let hostname, let port, let fingerprint, let publicKey):
                    pendingHostKey = PendingHostKey(hostname: hostname, port: port,
                                                    fingerprint: fingerprint, publicKey: publicKey,
                                                    changed: false, expectedFingerprint: nil)
                case .hostKeyChanged(let hostname, let port, let fingerprint, let publicKey, let expected):
                    pendingHostKey = PendingHostKey(hostname: hostname, port: port,
                                                    fingerprint: fingerprint, publicKey: publicKey,
                                                    changed: true, expectedFingerprint: expected)
                default:
                    break
                }
            }
            state = .disconnected(error.localizedDescription)
            lastError = error.localizedDescription
            updateLiveActivity(appState: appState)
            throw error
        }
    }

    /// 用户在会话层确认指纹后：写入已知主机并立即重连。
    @MainActor
    func trustPendingHostKey(state appState: AppState) async throws {
        guard let pending = pendingHostKey else { return }
        appState.trustHost(hostname: pending.hostname, port: pending.port,
                           fingerprint: pending.fingerprint,
                           publicKeyData: Data(pending.publicKey.utf8))
        pendingHostKey = nil
        try await connect(state: appState)
    }

    // MARK: - 登录提示（MOTD）折叠

    @MainActor
    private func beginBannerCapture(enabled: Bool) {
        bannerTimeoutTask?.cancel()
        bannerBytes = []
        loginBannerText = nil
        bannerCapturing = enabled
        guard enabled else { return }
        // 超时仍未识别到提示符：把暂扣内容原样喂回终端，不折叠（宁可不折叠也不吞输出）。
        bannerTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled else { return }
            await MainActor.run { self.flushBannerCaptureAsIs() }
        }
    }

    /// PTY 输出入口：折叠捕获期间先暂扣，识别提示符后分流；其余直达终端。
    @MainActor
    private func handleOutput(_ bytes: [UInt8]) {
        guard bannerCapturing else {
            deliver(bytes)
            return
        }
        bannerBytes.append(contentsOf: bytes)
        // 全屏程序（tmux/vim 等备用屏幕）或输出过大：放弃折叠，原样放行。
        if bannerBytes.count > 32 * 1024 || Self.containsAlternateScreen(bannerBytes) {
            flushBannerCaptureAsIs()
            return
        }
        if let split = Self.bannerSplitIndex(in: bannerBytes) {
            let banner = Array(bannerBytes[..<split])
            let rest = Array(bannerBytes[split...])
            bannerCapturing = false
            bannerBytes = []
            bannerTimeoutTask?.cancel()
            let text = Self.stripANSI(String(decoding: banner, as: UTF8.self))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // 只有足够长、多行的登录提示才值得折叠；一两行直接显示。
            if text.split(separator: "\n").count >= 3 || text.count > 160 {
                loginBannerText = text
                deliver(rest)
            } else {
                deliver(banner + rest)
            }
        }
    }

    @MainActor
    private func flushBannerCaptureAsIs() {
        guard bannerCapturing else { return }
        bannerCapturing = false
        bannerTimeoutTask?.cancel()
        let bytes = bannerBytes
        bannerBytes = []
        if !bytes.isEmpty { deliver(bytes) }
    }

    @MainActor
    private func deliver(_ bytes: [UInt8]) {
        outputRing.append(bytes)
        // 延迟打点：写完成 -> 首个回显到达（近似网络回显耗时）。
        if let written = lastWriteDoneAt {
            echoMs = Date().timeIntervalSince(written) * 1000
            lastWriteDoneAt = nil
        }
        handleScanEvents(scanner.scan(ArraySlice(bytes)))
        updatePasswordPromptHeuristic(bytes)
        let visible = reconcilePrediction(with: bytes)
        if !visible.isEmpty {
            onOutput?(ArraySlice(visible))
        }
    }

    /// 扫描事件处理：目录联动、命令完成/BEL 通知、alternate screen 状态。
    @MainActor
    private func handleScanEvents(_ events: [TerminalOutputScanner.Event]) {
        guard let appState = lastAppState else { return }
        for event in events {
            switch event {
            case .currentDirectory(let path):
                currentDirectory = path
            case .alternateScreen(let active):
                alternateScreenActive = active
                if active { predictedPending = [] }
            case .commandExecuted:
                commandStartedAt = Date()
            case .commandFinished(let exitCode):
                lastExitCode = exitCode
                let duration = commandStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                commandStartedAt = nil
                guard appState.settings.commandNotifyEnabled else { break }
                // 后台、长命令或失败时通知；前台短命令不打扰。
                let background = UIApplication.shared.applicationState != .active
                if background || duration >= 10 || (exitCode ?? 0) != 0 {
                    let codeText = exitCode.map { " (exit \($0))" } ?? ""
                    Notify.post(
                        title: L10n.tf("notify.command.done.title", hostDisplayName),
                        body: L10n.tf("notify.command.done.body",
                                      Int(duration.rounded())) + codeText,
                        identifier: "freeshell-cmd-\(id.uuidString)")
                }
            case .bell:
                guard appState.settings.commandNotifyEnabled else { break }
                // BEL 先行：节流 10 秒，后台才发通知，前台只靠震动（delegate）。
                let now = Date()
                if let last = lastBellNotifyAt, now.timeIntervalSince(last) < 10 { break }
                lastBellNotifyAt = now
                if UIApplication.shared.applicationState != .active {
                    Notify.post(title: L10n.tf("notify.bell.title", hostDisplayName),
                                body: L10n.t("notify.bell.body"),
                                identifier: "freeshell-bell-\(id.uuidString)")
                }
            case .notify(let title, let body):
                guard appState.settings.commandNotifyEnabled else { break }
                Notify.post(title: title.isEmpty ? hostDisplayName : title,
                            body: body,
                            identifier: "freeshell-osc777-\(id.uuidString)-\(UUID().uuidString)")
            case .promptStart, .commandStart:
                break
            }
        }
    }

    /// 密码提示启发式：最近输出含 password/passphrase/密码 时怀疑在输密码，
    /// 预测回显硬禁用，直到出现换行输出（登录完成/失败）解除。
    @MainActor
    private func updatePasswordPromptHeuristic(_ bytes: [UInt8]) {
        let text = String(decoding: bytes.suffix(512), as: UTF8.self).lowercased()
        if text.contains("password") || text.contains("passphrase")
            || text.contains("密码") || text.contains("口令") {
            passwordPromptSuspected = true
            predictedPending = []
        } else if passwordPromptSuspected, bytes.contains(0x0A) {
            passwordPromptSuspected = false
        }
    }

    /// 预测回显对账：服务器回显与预测一致则吞掉重复字节；
    /// 不一致则先用退格擦除预测再原样显示（可回滚），并清空预测队列。
    @MainActor
    private func reconcilePrediction(with bytes: [UInt8]) -> [UInt8] {
        guard !predictedPending.isEmpty else { return bytes }
        var index = 0
        while index < bytes.count, index < predictedPending.count,
              bytes[index] == predictedPending[index] {
            index += 1
        }
        if index == predictedPending.count {
            predictedPending = []
            return Array(bytes[index...])
        }
        // 部分匹配后分叉或完全不匹配：回滚剩余预测。
        let remaining = predictedPending.count - index
        predictedPending = []
        var rollback: [UInt8] = []
        for _ in 0..<remaining { rollback += [0x08, 0x20, 0x08] }
        return rollback + Array(bytes[index...])
    }

    /// 是否允许预测回显：设置开启 + 非 alternate screen + 非密码提示 + 已连接。
    var predictionAllowed: Bool {
        guard let appState = lastAppState else { return false }
        return appState.settings.predictiveEchoEnabled
            && !alternateScreenActive
            && !passwordPromptSuspected
            && state == .connected
    }

    /// 回滚纯文本（去 ANSI），供保存/分享。
    func scrollbackText() -> String {
        Self.stripANSI(String(decoding: outputRing.snapshot(), as: UTF8.self))
    }

    private static func containsAlternateScreen(_ bytes: [UInt8]) -> Bool {
        let text = String(decoding: bytes, as: UTF8.self)
        return text.contains("\u{1b}[?1049h") || text.contains("\u{1b}[?47h")
            || text.contains("\u{1b}[?1047h")
    }

    /// 在捕获字节里找 shell 提示符行的起始位置（字节偏移）。
    /// 提示符形如 `root@host:~# ` / `user@host:~$ `，且是最后一行。
    private static func bannerSplitIndex(in bytes: [UInt8]) -> Int? {
        // 找最后一个换行符，提示符在它之后。
        guard let lastNewline = bytes.lastIndex(of: 0x0a) else { return nil }
        let tail = Array(bytes[(lastNewline + 1)...])
        let tailText = stripANSI(String(decoding: tail, as: UTF8.self))
        guard isPromptLine(tailText) else { return nil }
        return lastNewline + 1
    }

    private static func isPromptLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, trimmed.count <= 120 else { return false }
        guard let last = trimmed.last, "#$>%".contains(last) else { return false }
        // 典型提示符包含 @ 或冒号路径，避免把普通输出行误判为提示符。
        return trimmed.contains("@") || trimmed.contains(":")
    }

    static func stripANSI(_ text: String) -> String {
        var result = text
        // CSI 序列与 OSC 序列、回车。
        result = result.replacingOccurrences(
            of: "\u{1b}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        result = result.replacingOccurrences(
            of: "\u{1b}\\][^\u{07}\u{1b}]*(\u{07}|\u{1b}\\\\)", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "\r", with: "")
        return result
    }

    // MARK: - PTY / 保活 / 延迟

    private func startPTY(appState: AppState) {
        guard let connection else { return }
        ptyTask?.cancel()
        ptyTask = Task { [weak self] in
            guard let self else { return }
            let request = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true, term: "xterm-256color",
                terminalCharacterWidth: max(self.cols, 10),
                terminalRowHeight: max(self.rows, 5),
                terminalPixelWidth: 0, terminalPixelHeight: 0,
                terminalModes: SSHTerminalModes([:]))
            do {
                try await connection.client.withPTY(request) { inbound, outbound in
                    self.writer = outbound
                    // 启动序列：默认目录 → tmux attach → 启动命令
                    var startup: [String] = []
                    if !self.host.defaultDirectory.isEmpty {
                        startup.append("cd \(Self.shellQuoted(self.host.defaultDirectory))")
                    }
                    if !self.host.tmuxSession.isEmpty {
                        startup.append("tmux new-session -A -s \(Self.shellQuoted(self.host.tmuxSession))")
                    }
                    if !self.host.startupCommand.isEmpty {
                        startup.append(self.host.startupCommand)
                    }
                    if !startup.isEmpty {
                        let line = startup.joined(separator: "; ") + "\n"
                        try? await outbound.write(ByteBuffer(string: line))
                    }
                    for try await output in inbound {
                        switch output {
                        case .stdout(let buffer), .stderr(let buffer):
                            let bytes = Array(buffer.readableBytesView)
                            await MainActor.run {
                                self.handleOutput(bytes)
                            }
                        }
                    }
                    // PTY 正常结束（远端关闭 shell）：视为断开。
                    await MainActor.run {
                        self.handleUnexpectedDisconnect(
                            appState: appState,
                            reason: L10n.t("terminal.disconnected.remote"))
                    }
                }
            } catch {
                await MainActor.run {
                    self.handleUnexpectedDisconnect(
                        appState: appState, reason: error.localizedDescription)
                }
            }
        }
    }

    @MainActor
    private func handleUnexpectedDisconnect(appState: AppState, reason: String) {
        guard !userClosed, state == .connected || state == .connecting else { return }
        flushBannerCaptureAsIs()
        connection = nil
        writer = nil
        latencyMs = nil
        state = .disconnected(reason)
        lastError = reason
        notifyDisconnected(appState: appState, reason: reason)
        updateLiveActivity(appState: appState)
        scheduleReconnect(appState: appState)
    }

    private func startKeepalive() {
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                // 省电模式或系统低电量时保活/延迟测量降频，减少 exec 通道抢占。
                let saving = (self?.lastAppState?.settings.powerSavingEnabled ?? false)
                    || ProcessInfo.processInfo.isLowPowerModeEnabled
                let interval: UInt64 = saving ? 60_000_000_000 : 15_000_000_000
                try? await Task.sleep(nanoseconds: interval)
                guard let self, let connection = self.connection, connection.isConnected else { return }
                await self.measureLatency()
            }
        }
    }

    /// 用一条 SSH exec 往返测量会话延迟并刷新状态展示。
    @MainActor
    func measureLatency() async {
        guard let connection, connection.isConnected else {
            latencyMs = nil
            return
        }
        let start = Date()
        do {
            _ = try await connection.exec("true", maxResponseSize: 1024)
            latencyMs = Date().timeIntervalSince(start) * 1000
        } catch {
            latencyMs = nil
        }
        if let appState = lastAppState {
            updateLiveActivity(appState: appState)
        }
    }

    // MARK: - 自动重连（倒计时 + 可取消）

    @MainActor
    func scheduleReconnect(appState: AppState) {
        guard appState.settings.autoReconnect, !userClosed else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            var attempt = 0
            while !Task.isCancelled, !self.userClosed, attempt < 8 {
                attempt += 1
                let delay = Int(min(pow(2.0, Double(attempt)), 30.0))
                await MainActor.run {
                    self.state = .reconnecting(attempt: attempt)
                    self.updateLiveActivity(appState: appState)
                }
                // 逐秒倒计时，UI 显示剩余秒数并可取消。
                var remaining = delay
                while remaining > 0, !Task.isCancelled, !self.userClosed {
                    let current = remaining
                    await MainActor.run { self.reconnectCountdown = current }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    remaining -= 1
                }
                await MainActor.run { self.reconnectCountdown = nil }
                if Task.isCancelled || self.userClosed { return }
                do {
                    try await self.connect(state: appState, isReconnect: true)
                    return
                } catch {
                    // 指纹未确认/已变更：停自动重连，等用户在会话层确认，避免无限循环。
                    if self.pendingHostKey != nil { break }
                    continue
                }
            }
            await MainActor.run {
                self.reconnectCountdown = nil
                if !self.userClosed {
                    self.state = .disconnected(self.lastError)
                    self.updateLiveActivity(appState: appState)
                }
            }
        }
    }

    /// 用户取消自动重连：停倒计时，保持断开状态，可手动重连。
    @MainActor
    func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectCountdown = nil
        if state != .connected {
            state = .disconnected(lastError)
        }
        if let appState = lastAppState {
            updateLiveActivity(appState: appState)
        }
    }

    // MARK: - 网络切换恢复

    /// Wi-Fi / 蜂窝等网络路径变化时由 SessionManager 调用。
    @MainActor
    func handleNetworkChange(kind: String) {
        guard let appState = lastAppState, !userClosed else { return }
        networkNoticeKind = kind
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await MainActor.run { self?.networkNoticeKind = nil }
        }
        switch state {
        case .connected:
            // 已连接：探活一次，失败则走断开+自动重连流程。
            Task { [weak self] in
                guard let self else { return }
                await self.measureLatency()
                if self.latencyMs == nil, self.state == .connected {
                    await MainActor.run {
                        self.handleUnexpectedDisconnect(
                            appState: appState, reason: L10n.t("terminal.disconnected.network"))
                    }
                }
            }
        case .disconnected, .reconnecting:
            // 已断开且允许自动重连：不等倒计时，立即重试。
            guard appState.settings.autoReconnect, pendingHostKey == nil else { return }
            reconnectTask?.cancel()
            reconnectCountdown = nil
            Task { try? await self.connect(state: appState, isReconnect: true) }
        default:
            break
        }
    }

    // MARK: - 断开通知 / Live Activity

    private func notifyDisconnected(appState: AppState, reason: String) {
        guard appState.settings.disconnectNotifyEnabled else { return }
        Notify.post(title: L10n.tf("notify.disconnected.title", hostDisplayName),
                    body: reason,
                    identifier: "freeshell-disconnected-\(id.uuidString)")
    }

    @MainActor
    func updateLiveActivity(appState: AppState) {
        let statusText: String
        let connected: Bool
        switch state {
        case .connected:
            statusText = L10n.t("terminal.connected")
            connected = true
        case .connecting:
            statusText = L10n.t("terminal.connecting")
            connected = false
        case .reconnecting(let attempt):
            statusText = L10n.tf("terminal.reconnecting", attempt)
            connected = false
        case .disconnected:
            statusText = L10n.t("terminal.disconnected")
            connected = false
        case .idle:
            LiveActivityManager.shared.end(hostID: host.id)
            return
        }
        LiveActivityManager.shared.startOrUpdate(
            hostID: host.id, hostName: hostDisplayName, statusText: statusText,
            latencyMs: latencyMs.map { Int($0.rounded()) }, connected: connected,
            enabled: appState.settings.liveActivityEnabled)
    }

    // MARK: - 输入 / 尺寸 / 关闭

    /// 输入直发入口：入队到单消费者串行队列保序写 PTY（不再每键一个无序 Task）。
    /// 键盘条/片段/粘贴/软键盘统一经 TerminalView.send 进 delegate 再到这里，
    /// 以触发 SwiftTerm 的立即显示窗口（150ms 内回显不等帧率节流）。
    func send(_ bytes: [UInt8]) {
        if bannerCapturing {
            Task { @MainActor in self.flushBannerCaptureAsIs() }
        }
        lastInputAt = Date()
        maybePredictEcho(bytes)
        ensureSendLoop()
        sendContinuation?.yield(bytes)
    }

    private func ensureSendLoop() {
        guard sendTask == nil else { return }
        let stream = AsyncStream<[UInt8]> { continuation in
            sendContinuation = continuation
        }
        sendTask = Task { [weak self] in
            for await bytes in stream {
                guard let self, !self.userClosed else { continue }
                // writer 尚未就绪（连接中）时短暂等待，避免丢首批输入。
                var waited = 0
                while self.writer == nil, waited < 40, !self.userClosed {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    waited += 1
                }
                guard let writer = self.writer else { continue }
                let start = Date()
                try? await writer.write(ByteBuffer(bytes: bytes))
                await MainActor.run {
                    self.localWriteMs = Date().timeIntervalSince(start) * 1000
                    self.lastWriteDoneAt = Date()
                }
            }
        }
    }

    /// 实验性预测回显：仅单个可打印字符、非 alternate screen、非密码提示时
    /// 先本地显示，服务器回显到达后对账（见 reconcilePrediction）。
    private func maybePredictEcho(_ bytes: [UInt8]) {
        guard predictionAllowed, bytes.count == 1 else { return }
        let byte = bytes[0]
        guard byte >= 0x20, byte < 0x7F else { return }
        predictedPending.append(byte)
        if predictedPending.count > 64 {
            // 预测积压过多说明回显异常，放弃预测并回滚。
            let count = predictedPending.count
            predictedPending = []
            var rollback: [UInt8] = []
            for _ in 0..<count { rollback += [0x08, 0x20, 0x08] }
            onOutput?(ArraySlice(rollback))
            return
        }
        onOutput?(ArraySlice(bytes))
    }

    func send(text: String) {
        send(Array(text.utf8))
    }

    func resize(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
        guard let writer else { return }
        Task { try? await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0) }
    }

    @MainActor
    func close() async {
        userClosed = true
        reconnectTask?.cancel()
        keepaliveTask?.cancel()
        ptyTask?.cancel()
        bannerTimeoutTask?.cancel()
        sendContinuation?.finish()
        sendContinuation = nil
        sendTask?.cancel()
        sendTask = nil
        predictedPending = []
        scanner.reset()
        bannerCapturing = false
        bannerBytes = []
        reconnectCountdown = nil
        latencyMs = nil
        pendingHostKey = nil
        lastPasswordOverride = nil
        LiveActivityManager.shared.end(hostID: host.id)
        await connection?.close()
        connection = nil
        writer = nil
        state = .idle
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// 多会话管理 + 网络变化感知。
final class SessionManager: ObservableObject {
    @Published var sessions: [TerminalSession] = []
    @Published var activeSessionID: UUID?
    /// 分屏第二会话（与 active 并排显示），nil 表示单会话。
    @Published var splitSessionID: UUID?
    /// 广播模式：输入同时发往所有已连接会话。默认关，UI 必须醒目标识防误发。
    @Published var broadcastEnabled = false
    private let pathMonitor = NWPathMonitor()
    private var lastPathStatus: NWPath.Status?
    private var lastInterfaceKind: String?
    private weak var appState: AppState?

    init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let kind = Self.interfaceKind(of: path)
            let previousStatus = self.lastPathStatus
            let previousKind = self.lastInterfaceKind
            self.lastPathStatus = path.status
            self.lastInterfaceKind = kind
            guard previousStatus != nil, path.status == .satisfied else { return }
            // 网络恢复或接口类型变化（Wi-Fi ↔ 蜂窝）：通知各会话恢复/探活。
            if previousStatus != .satisfied || (previousKind != nil && previousKind != kind) {
                DispatchQueue.main.async {
                    for session in self.sessions {
                        session.handleNetworkChange(kind: kind)
                    }
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "freeshell.pathmonitor"))
    }

    private static func interfaceKind(of path: NWPath) -> String {
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "wired" }
        return "other"
    }

    @MainActor
    func openSession(host: HostProfile, state: AppState,
                     passwordOverride: String? = nil,
                     activate: Bool = true) async throws -> TerminalSession {
        appState = state
        // 复用同主机已断开的会话（如指纹待确认的会话），避免每次尝试都堆一个新会话。
        let session: TerminalSession
        if let existing = sessions.last(where: {
            $0.host.id == host.id && $0.connection == nil && $0.state != .connecting && $0.state != .connected
        }) {
            session = existing
        } else {
            session = TerminalSession(host: host)
            sessions.append(session)
        }
        try await session.connect(state: state, passwordOverride: passwordOverride)
        // 连接成功后才切到会话页：失败（含指纹待确认）时留在当前页，
        // 保证主机页的信任 Alert 能正常弹出。
        if activate { activeSessionID = session.id }
        return session
    }

    @MainActor
    func closeSession(_ session: TerminalSession) async {
        await session.close()
        sessions.removeAll { $0.id == session.id }
        if activeSessionID == session.id {
            activeSessionID = sessions.last?.id
        }
    }

    func session(id: UUID?) -> TerminalSession? {
        sessions.first { $0.id == id }
    }

    /// 广播输入到除来源外的已连接会话（来源会话由其 TerminalView 正常发送）。
    func broadcast(_ bytes: [UInt8], from source: TerminalSession) {
        guard broadcastEnabled else { return }
        for session in sessions where session.id != source.id && session.state == .connected {
            session.send(bytes)
        }
    }

    var broadcastTargetCount: Int {
        sessions.filter { $0.state == .connected }.count
    }
}
