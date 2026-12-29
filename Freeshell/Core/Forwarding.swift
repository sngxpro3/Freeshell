import Foundation
import NIO
import NIOSSH
import Citadel
import FreeshellKit

/// 端口转发（项8 转发管理器的数据层）：
/// - 本地转发（-L）：本机监听 → direct-tcpip 通道 → 目标。已实现。
/// - 动态转发（-D）：本机 SOCKS5 监听 → 按请求开 direct-tcpip。已实现（no-auth + CONNECT）。
/// - 远程转发（-R）：Citadel 0.9.2 未暴露 tcpip-forward 全局请求与 forwarded-tcpip 入站通道，
///   接口预留、如实报错，不做假 UI。
/// - Agent 转发：NIOSSH 0.3.2 不支持 auth-agent 通道，接口预留。
/// 每条规则独立状态（运行中/已停止/失败+原因）与流量统计
/// （连接数、活跃连接、失败连接、上/下行字节）。统计只记字节数，
/// 不记目标地址与内容。

enum ForwardRunStatus: Equatable {
    case stopped
    case starting
    case running
    case failed
}

struct ForwardStats: Equatable {
    var totalConnections = 0
    var activeConnections = 0
    var failedConnections = 0
    /// 上行：本机 → 远程；下行：远程 → 本机。SOCKS5 握手字节不计。
    var bytesUp: Int64 = 0
    var bytesDown: Int64 = 0
}

struct ForwardRuleState: Equatable {
    var status: ForwardRunStatus = .stopped
    /// 启停失败或最近一次连接失败的原因（界面可见）。
    var errorText: String?
    var stats = ForwardStats()
}

/// 线程安全计数器：NIO 线程写、主线程读快照。
private final class ForwardCounter {
    private let lock = NSLock()
    private var stats = ForwardStats()

    func mutate(_ change: (inout ForwardStats) -> Void) {
        lock.lock(); change(&stats); lock.unlock()
    }
    func snapshot() -> ForwardStats {
        lock.lock(); defer { lock.unlock() }; return stats
    }
    func reset() {
        lock.lock(); stats = ForwardStats(); lock.unlock()
    }
}

final class ForwardingService: ObservableObject {
    /// 兼容旧引用；新 UI 用 ruleStates。
    @Published var activeRuleIDs: Set<UUID> = []
    @Published var errorText: String?
    @Published private(set) var ruleStates: [UUID: ForwardRuleState] = [:]
    private var listeners: [UUID: Channel] = [:]
    private var counters: [UUID: ForwardCounter] = [:]
    private var group: MultiThreadedEventLoopGroup?
    /// 统计发布节流门（NIO 线程与主线程共用，锁保护）。
    private let publishGate = NSLock()
    private var pendingPublishIDs: Set<UUID> = []
    private var publishTimerActive = false

    func state(for rule: ForwardRule) -> ForwardRuleState {
        ruleStates[rule.id] ?? ForwardRuleState()
    }

    @MainActor
    func start(rule: ForwardRule, connection: SSHConnection) async {
        guard state(for: rule).status != .running,
              state(for: rule).status != .starting else { return }
        setStatus(rule.id, .starting, error: nil)
        let counter = counter(for: rule.id)
        do {
            let channel: Channel
            switch rule.kind {
            case "local":
                channel = try await listen(port: rule.bindPort, host: rule.bindHost) { [weak self] local in
                    guard let self else { return }
                    counter.mutate { $0.totalConnections += 1 }
                    self.scheduleStatsPublish(rule.id)
                    Task {
                        do {
                            let remote = try await self.openDirect(connection: connection,
                                                                   targetHost: rule.targetHost,
                                                                   targetPort: rule.targetPort)
                            Self.glue(local, remote, counter: counter) {
                                self.scheduleStatsPublish(rule.id)
                            }
                        } catch {
                            counter.mutate { $0.failedConnections += 1 }
                            self.recordConnectionError(rule.id, error: error)
                            local.close(promise: nil)
                        }
                    }
                }
            case "dynamic":
                channel = try await listen(port: rule.bindPort, host: rule.bindHost) { [weak self] local in
                    guard let self else { return }
                    counter.mutate { $0.totalConnections += 1 }
                    self.scheduleStatsPublish(rule.id)
                    let handler = SOCKS5ServerHandler(
                        openRemote: { host, port in
                            try await self.openDirect(connection: connection,
                                                      targetHost: host, targetPort: port)
                        },
                        onEstablished: { localChannel, remote, leftoverCount in
                            counter.mutate { $0.bytesUp += Int64(leftoverCount) }
                            Self.glue(localChannel, remote, counter: counter) {
                                self.scheduleStatsPublish(rule.id)
                            }
                        },
                        onFailed: { error in
                            counter.mutate { $0.failedConnections += 1 }
                            self.recordConnectionError(rule.id, error: error)
                        })
                    local.pipeline.addHandler(handler, position: .first).whenFailure { _ in
                        local.close(promise: nil)
                    }
                }
            case "remote":
                throw FreeshellError.unsupported(L10n.t("forward.remote.unsupported"))
            default:
                throw FreeshellError.unsupported(rule.kind)
            }
            listeners[rule.id] = channel
            activeRuleIDs.insert(rule.id)
            errorText = nil
            setStatus(rule.id, .running, error: nil)
            // 监听通道意外关闭（如系统回收）时如实标失败；主动 stop 时
            // listeners 已先移除，不会误报。
            channel.closeFuture.whenComplete { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async {
                    guard self.listeners[rule.id] === channel else { return }
                    self.listeners[rule.id] = nil
                    self.activeRuleIDs.remove(rule.id)
                    self.setStatus(rule.id, .failed,
                                   error: L10n.t("fwd.error.listenerClosed"))
                }
            }
        } catch {
            let message = Self.describeStartError(error)
            errorText = message
            setStatus(rule.id, .failed, error: message)
        }
    }

    @MainActor
    func stop(rule: ForwardRule) async {
        let channel = listeners[rule.id]
        listeners[rule.id] = nil
        activeRuleIDs.remove(rule.id)
        setStatus(rule.id, .stopped, error: state(for: rule).errorText)
        if let channel { try? await channel.close() }
    }

    @MainActor
    func stopAll() async {
        let channels = listeners
        listeners.removeAll()
        activeRuleIDs.removeAll()
        for id in channels.keys {
            setStatus(id, .stopped, error: ruleStates[id]?.errorText)
        }
        for (_, channel) in channels { try? await channel.close() }
    }

    /// 清零一条规则的统计与最近错误（运行中也可清，活跃连接数按当前值保留）。
    @MainActor
    func resetStats(rule: ForwardRule) {
        let counter = counter(for: rule.id)
        let active = counter.snapshot().activeConnections
        counter.reset()
        counter.mutate { $0.activeConnections = active }
        var current = state(for: rule)
        current.errorText = nil
        current.stats = counter.snapshot()
        ruleStates[rule.id] = current
    }

    // MARK: 状态/统计发布

    /// 仅主线程调用（start/stop 为 @MainActor，其余经 DispatchQueue.main）。
    private func setStatus(_ id: UUID, _ status: ForwardRunStatus, error: String?) {
        var current = ruleStates[id] ?? ForwardRuleState()
        current.status = status
        current.errorText = error
        current.stats = counter(for: id).snapshot()
        ruleStates[id] = current
    }

    private func counter(for id: UUID) -> ForwardCounter {
        if let existing = counters[id] { return existing }
        let created = ForwardCounter()
        counters[id] = created
        return created
    }

    /// 连接级失败：规则仍在运行，只记最近错误供界面显示。
    private func recordConnectionError(_ id: UUID, error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, var current = self.ruleStates[id] else { return }
            current.errorText = error.localizedDescription
            current.stats = self.counter(for: id).snapshot()
            self.ruleStates[id] = current
        }
    }

    /// 字节计数高频变化：合并到每 0.5s 至多发布一次快照，
    /// 且在入队前就节流，避免每块数据都往主队列塞 block。
    private func scheduleStatsPublish(_ id: UUID) {
        publishGate.lock()
        pendingPublishIDs.insert(id)
        if publishTimerActive {
            publishGate.unlock()
            return
        }
        publishTimerActive = true
        publishGate.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.publishGate.lock()
            let ids = self.pendingPublishIDs
            self.pendingPublishIDs.removeAll()
            self.publishTimerActive = false
            self.publishGate.unlock()
            for pendingID in ids { self.publishStats(pendingID) }
        }
    }

    /// 仅主线程调用（见 scheduleStatsPublish）。
    private func publishStats(_ id: UUID) {
        guard var current = ruleStates[id] else { return }
        current.stats = counter(for: id).snapshot()
        ruleStates[id] = current
    }

    private static func describeStartError(_ error: Error) -> String {
        let text = error.localizedDescription
        let haystack = (String(describing: error) + " " + text).lowercased()
        if haystack.contains("already in use") || haystack.contains("eaddrinuse") {
            return L10n.t("fwd.error.portInUse")
        }
        return text
    }

    private func openDirect(connection: SSHConnection, targetHost: String, targetPort: Int) async throws -> Channel {
        try await connection.client.createDirectTCPIPChannel(
            using: SSHChannelType.DirectTCPIP(
                targetHost: targetHost, targetPort: targetPort,
                originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0))
        ) { channel in channel.eventLoop.makeSucceededFuture(()) }
    }

    private func listen(port: Int, host: String,
                        onAccept: @escaping (Channel) -> Void) async throws -> Channel {
        if group == nil { group = MultiThreadedEventLoopGroup(numberOfThreads: 1) }
        let bootstrap = ServerBootstrap(group: group!)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .childChannelInitializer { channel in
                onAccept(channel)
                return channel.eventLoop.makeSucceededFuture(())
            }
            .childChannelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
        return try await bootstrap.bind(host: host.isEmpty ? "127.0.0.1" : host, port: port).get()
    }

    /// 双向胶合并计数：a=本机侧（入站记上行），b=远程侧（入站记下行）。
    fileprivate static func glue(_ a: Channel, _ b: Channel,
                                 counter: ForwardCounter,
                                 onStatsChanged: @escaping () -> Void) {
        counter.mutate { $0.activeConnections += 1 }
        onStatsChanged()
        let closeOnce = CloseOnce {
            counter.mutate { $0.activeConnections = max(0, $0.activeConnections - 1) }
            onStatsChanged()
        }
        let handlerA = GlueHandler(peer: b, onBytes: { count in
            counter.mutate { $0.bytesUp += Int64(count) }
            onStatsChanged()
        }, onClose: { closeOnce.run() })
        let handlerB = GlueHandler(peer: a, onBytes: { count in
            counter.mutate { $0.bytesDown += Int64(count) }
            onStatsChanged()
        }, onClose: { closeOnce.run() })
        a.pipeline.addHandler(handlerA).whenFailure { _ in
            closeOnce.run(); a.close(promise: nil); b.close(promise: nil)
        }
        b.pipeline.addHandler(handlerB).whenFailure { _ in
            closeOnce.run(); a.close(promise: nil); b.close(promise: nil)
        }
    }
}

/// 只执行一次的关闭回调（两侧 channelInactive 只扣一次活跃数）。
private final class CloseOnce {
    private let lock = NSLock()
    private var done = false
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    func run() {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        lock.unlock()
        action()
    }
}

final class GlueHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let peer: Channel
    private let onBytes: (Int) -> Void
    private let onClose: () -> Void
    init(peer: Channel, onBytes: @escaping (Int) -> Void, onClose: @escaping () -> Void) {
        self.peer = peer
        self.onBytes = onBytes
        self.onClose = onClose
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        onBytes(buffer.readableBytes)
        peer.writeAndFlush(buffer, promise: nil)
    }
    func channelInactive(context: ChannelHandlerContext) {
        onClose()
        peer.close(promise: nil)
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        onClose()
        peer.close(promise: nil)
        context.close(promise: nil)
    }
}

/// SOCKS5 服务端握手（no-auth + CONNECT，支持 IPv4/域名/IPv6），成功后与 direct-tcpip 通道胶合。
final class SOCKS5ServerHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private var buffer: [UInt8] = []
    private var stage = 0
    private let openRemote: (String, Int) async throws -> Channel
    /// (本机 channel, 远程 channel, 握手后已缓冲的载荷字节数)
    private let onEstablished: (Channel, Channel, Int) -> Void
    private let onFailed: (Error) -> Void
    init(openRemote: @escaping (String, Int) async throws -> Channel,
         onEstablished: @escaping (Channel, Channel, Int) -> Void,
         onFailed: @escaping (Error) -> Void) {
        self.openRemote = openRemote
        self.onEstablished = onEstablished
        self.onFailed = onFailed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        if let bytes = buf.readBytes(length: buf.readableBytes) {
            buffer.append(contentsOf: bytes)
        }
        process(context: context)
    }

    private func process(context: ChannelHandlerContext) {
        if stage == 0 {
            guard buffer.count >= 2 else { return }
            let methodCount = Int(buffer[1])
            guard buffer.count >= 2 + methodCount else { return }
            buffer.removeFirst(2 + methodCount)
            stage = 1
            var reply = context.channel.allocator.buffer(capacity: 2)
            reply.writeBytes([0x05, 0x00])
            context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
        }
        if stage == 1 {
            guard buffer.count >= 4 else { return }
            guard buffer[0] == 0x05, buffer[1] == 0x01 else {
                context.close(promise: nil)
                return
            }
            let atyp = buffer[3]
            var host: String?
            var consumed = 0
            switch atyp {
            case 0x01:
                guard buffer.count >= 10 else { return }
                host = buffer[4..<8].map(String.init).joined(separator: ".")
                consumed = 10
            case 0x03:
                guard buffer.count >= 5 else { return }
                let len = Int(buffer[4])
                guard buffer.count >= 5 + len + 2 else { return }
                host = String(bytes: buffer[5..<(5 + len)], encoding: .utf8)
                consumed = 5 + len + 2
            case 0x04:
                guard buffer.count >= 22 else { return }
                host = stride(from: 4, to: 20, by: 2).map {
                    String(format: "%02x%02x", buffer[$0], buffer[$0 + 1])
                }.joined(separator: ":")
                consumed = 22
            default:
                context.close(promise: nil)
                return
            }
            guard let host else { context.close(promise: nil); return }
            let port = Int(buffer[consumed - 2]) << 8 | Int(buffer[consumed - 1])
            let leftover = Array(buffer.dropFirst(consumed))
            buffer.removeAll()
            stage = 2
            let local = context.channel
            Task {
                do {
                    let remote = try await self.openRemote(host, port)
                    var reply = local.allocator.buffer(capacity: 10)
                    reply.writeBytes([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                    try await local.writeAndFlush(reply).get()
                    if !leftover.isEmpty {
                        var first = remote.allocator.buffer(capacity: leftover.count)
                        first.writeBytes(leftover)
                        remote.writeAndFlush(first, promise: nil)
                    }
                    // 移除握手 handler 后交给服务层胶合计数
                    try? await local.pipeline.removeHandler(self).get()
                    self.onEstablished(local, remote, leftover.count)
                } catch {
                    self.onFailed(error)
                    var reply = local.allocator.buffer(capacity: 10)
                    reply.writeBytes([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                    local.writeAndFlush(reply, promise: nil)
                    local.close(promise: nil)
                }
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
