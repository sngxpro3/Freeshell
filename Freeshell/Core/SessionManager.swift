import Foundation
import SwiftUI
import Citadel
import NIO
import NIOSSH
import Network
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
    /// 密码提示输入的密码（仅内存保留，供信任后重连；成功后写入 Keychain 并清除）。
    private var lastPasswordOverride: String?

    private(set) var connection: SSHConnection?
    private var writer: TTYStdinWriter?
    private var ptyTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var userClosed = false
    var cols: Int = 80
    var rows: Int = 24
    var onOutput: ((ArraySlice<UInt8>) -> Void)?
    var outputBuffer: [UInt8] = []

    init(host: HostProfile) {
        self.host = host
        self.title = host.name.isEmpty ? host.hostname : host.name
    }

    @MainActor
    func connect(state appState: AppState, passwordOverride: String? = nil) async throws {
        guard state != .connecting else { return }
        userClosed = false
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
            startPTY(appState: appState)
            startKeepalive()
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
                                self.outputBuffer.append(contentsOf: bytes)
                                if self.outputBuffer.count > 512 * 1024 {
                                    self.outputBuffer.removeFirst(self.outputBuffer.count - 512 * 1024)
                                }
                                self.onOutput?(ArraySlice(bytes))
                            }
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    if !self.userClosed {
                        self.state = .disconnected(error.localizedDescription)
                        self.lastError = error.localizedDescription
                        self.scheduleReconnect(appState: appState)
                    }
                }
            }
        }
    }

    private func startKeepalive() {
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, let connection = self.connection, connection.isConnected else { return }
                _ = try? await connection.exec("true", maxResponseSize: 1024)
            }
        }
    }

    @MainActor
    func scheduleReconnect(appState: AppState) {
        guard appState.settings.autoReconnect, !userClosed else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            var attempt = 0
            while !Task.isCancelled, !self.userClosed, attempt < 8 {
                attempt += 1
                await MainActor.run { self.state = .reconnecting(attempt: attempt) }
                let delay = min(pow(2.0, Double(attempt)), 30.0)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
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
                if !self.userClosed { self.state = .disconnected(self.lastError) }
            }
        }
    }

    func send(_ bytes: [UInt8]) {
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
        pendingHostKey = nil
        lastPasswordOverride = nil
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

    init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let previous = self.lastPathStatus
            self.lastPathStatus = path.status
            if previous != nil, previous != path.status, path.status == .satisfied {
                // 网络恢复/切换：断开的会话由各自重连逻辑处理，这里只做标记
                DispatchQueue.main.async { self.objectWillChange.send() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "freeshell.pathmonitor"))
    }

    @MainActor
    func openSession(host: HostProfile, state: AppState,
                     passwordOverride: String? = nil,
                     activate: Bool = true) async throws -> TerminalSession {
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
