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
    var outputBuffer: [UInt8] = []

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
    func connect(state appState: AppState, passwordOverride: String? = nil) async throws {
        guard state != .connecting else { return }
        userClosed = false
        lastAppState = appState
        reconnectCountdown = nil
        state = .connecting
        lastError = nil
        if let passwordOverride { lastPasswordOverride = passwordOverride }
        do {
            let conn = try await SSHConnector.connect(host: host, state: appState,
                                                      passwordOverride: passwordOverride ?? lastPasswordOverride)
            connection = conn
            pendingHostKey = nil
            if let password = lastPasswordOverride, host.authKind == "password", host.identityID == nil {
                KeychainStore.shared.set(password, for: KeychainStore.passwordAccount(hostID: host.id))
            }
            lastPasswordOverride = nil
            appState.markConnected(host.id)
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
        outputBuffer.append(contentsOf: bytes)
        if outputBuffer.count > 512 * 1024 {
            outputBuffer.removeFirst(outputBuffer.count - 512 * 1024)
        }
        onOutput?(ArraySlice(bytes))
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
                try? await Task.sleep(nanoseconds: 15_000_000_000)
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
                    try await self.connect(state: appState)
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
            Task { try? await self.connect(state: appState) }
        default:
            break
        }
    }

    // MARK: - 断开通知 / Live Activity

    private func notifyDisconnected(appState: AppState, reason: String) {
        guard appState.settings.disconnectNotifyEnabled else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = L10n.tf("notify.disconnected.title", self.hostDisplayName)
            content.body = reason
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "freeshell-disconnected-\(self.id.uuidString)",
                content: content, trigger: nil)
            center.add(request, withCompletionHandler: nil)
        }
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

    func send(_ bytes: [UInt8]) {
        // 用户开始输入时若还在暂扣登录提示，先把暂扣内容放行，避免吞输出。
        if bannerCapturing {
            Task { @MainActor in self.flushBannerCaptureAsIs() }
        }
        guard let writer else { return }
        Task { try? await writer.write(ByteBuffer(bytes: bytes)) }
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
}
