import Foundation
import NIO
import NIOSSH
import Citadel
import FreeshellKit

/// 端口转发：
/// - 本地转发（-L）：本机监听 → direct-tcpip 通道 → 目标。已实现。
/// - 动态转发（-D）：本机 SOCKS5 监听 → 按请求开 direct-tcpip。已实现（no-auth + CONNECT）。
/// - 远程转发（-R）：Citadel 0.9.2 未暴露 tcpip-forward 全局请求与 forwarded-tcpip 入站通道，
///   接口预留、如实报错，不做假 UI。
/// - Agent 转发：NIOSSH 0.3.2 不支持 auth-agent 通道，接口预留。
final class ForwardingService: ObservableObject {
    @Published var activeRuleIDs: Set<UUID> = []
    @Published var errorText: String?
    private var listeners: [UUID: Channel] = [:]
    private var group: MultiThreadedEventLoopGroup?

    @MainActor
    func start(rule: ForwardRule, connection: SSHConnection) async {
        guard !activeRuleIDs.contains(rule.id) else { return }
        do {
            switch rule.kind {
            case "local":
                let channel = try await listen(port: rule.bindPort, host: rule.bindHost) { [weak self] local in
                    guard let self else { return }
                    Task {
                        do {
                            let remote = try await self.openDirect(connection: connection,
                                                                   targetHost: rule.targetHost,
                                                                   targetPort: rule.targetPort)
                            Self.glue(local, remote)
                        } catch {
                            local.close(promise: nil)
                        }
                    }
                }
                listeners[rule.id] = channel
            case "dynamic":
                let channel = try await listen(port: rule.bindPort, host: rule.bindHost) { [weak self] local in
                    guard let self else { return }
                    let handler = SOCKS5ServerHandler { host, port in
                        try await self.openDirect(connection: connection, targetHost: host, targetPort: port)
                    }
                    local.pipeline.addHandler(handler, position: .first).whenFailure { _ in
                        local.close(promise: nil)
                    }
                }
                listeners[rule.id] = channel
            case "remote":
                throw FreeshellError.unsupported(L10n.t("forward.remote.unsupported"))
            default:
                throw FreeshellError.unsupported(rule.kind)
            }
            activeRuleIDs.insert(rule.id)
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    @MainActor
    func stop(rule: ForwardRule) async {
        if let channel = listeners[rule.id] {
            try? await channel.close()
            listeners[rule.id] = nil
        }
        activeRuleIDs.remove(rule.id)
    }

    @MainActor
    func stopAll() async {
        for (_, channel) in listeners { try? await channel.close() }
        listeners.removeAll()
        activeRuleIDs.removeAll()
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

    static func glue(_ a: Channel, _ b: Channel) {
        let handlerA = GlueHandler(peer: b)
        let handlerB = GlueHandler(peer: a)
        a.pipeline.addHandler(handlerA).whenFailure { _ in a.close(promise: nil); b.close(promise: nil) }
        b.pipeline.addHandler(handlerB).whenFailure { _ in a.close(promise: nil); b.close(promise: nil) }
    }
}

final class GlueHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let peer: Channel
    init(peer: Channel) { self.peer = peer }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        peer.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }
    func channelInactive(context: ChannelHandlerContext) {
        peer.close(promise: nil)
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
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
    init(openRemote: @escaping (String, Int) async throws -> Channel) {
        self.openRemote = openRemote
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
                    // 移除握手 handler 后胶合
                    try? await local.pipeline.removeHandler(self).get()
                    ForwardingService.glue(local, remote)
                } catch {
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
