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
    /// 每规则启停代次：stop 后迟到的 start 完成不得复活规则。
    private var generations: [UUID: GenerationCounter] = [:]
    private let generationLock = NSLock()
    /// 子连接登记（本机侧 + 远程侧）：stop 必须连子连接一起关，
    /// 只关监听会让已建立的转发继续跑。NIO 线程与主线程共用，锁保护。
    private let childLock = NSLock()
    private var children: [UUID: [UUID: (local: Channel, remote: Channel?)]] = [:]
    /// 统计发布节流门（NIO 线程与主线程共用，锁保护）。
    private let publishGate = NSLock()
    private var pendingPublishIDs: Set<UUID> = []
    private var publishTimerActive = false

    func state(for rule: ForwardRule) -> ForwardRuleState {
        ruleStates[rule.id] ?? ForwardRuleState()
    }

    /// 非回环绑定是否需要用户确认（UI 在启动前据此弹确认，
    /// 确认后以 allowNonLoopback: true 调用 start）。
    static func requiresNonLoopbackConfirmation(rule: ForwardRule) -> Bool {
        NetworkEndpointPolicy.requiresNonLoopbackConfirmation(
            bindHost: rule.bindHost)
    }

    /// 只启动 enabled 的规则（enabled 字段落实到行为，
    /// 不再是存了不用）。
    @MainActor
    func startEnabled(rules: [ForwardRule], connection: SSHConnection,
                      allowNonLoopback: Bool = false) async {
        for rule in rules where rule.enabled {
            await start(rule: rule, connection: connection,
                        allowNonLoopback: allowNonLoopback)
        }
    }

    @MainActor
    func start(rule: ForwardRule, connection: SSHConnection,
               allowNonLoopback: Bool = false) async {
        guard state(for: rule).status != .running,
              state(for: rule).status != .starting else { return }
        switch NetworkEndpointPolicy.validateForward(
            kind: rule.kind, enabled: rule.enabled,
            bindHost: rule.bindHost, bindPort: rule.bindPort,
            targetHost: rule.targetHost, targetPort: rule.targetPort,
            allowNonLoopback: allowNonLoopback) {
        case .ok:
            break
        case .disabled:
            setStatus(rule.id, .stopped, error: L10n.t("fwd.status.disabled"))
            return
        case .invalidBindPort:
            let message = L10n.t("fwd.error.invalidPort")
            errorText = message
            setStatus(rule.id, .failed, error: message)
            return
        case .invalidTarget:
            let message = L10n.t("fwd.error.invalidTarget")
            errorText = message
            setStatus(rule.id, .failed, error: message)
            return
        case .needsNonLoopbackConfirmation:
            // 默认拒绝把转发暴露到局域网；UI 确认后带
            // allowNonLoopback: true 重调。
            let message = L10n.t("fwd.error.nonLoopback")
            errorText = message
            setStatus(rule.id, .failed, error: message)
            return
        }
        generationLock.lock()
        var generation = generations[rule.id] ?? GenerationCounter()
        let token = generation.begin()
        generations[rule.id] = generation
        generationLock.unlock()
        setStatus(rule.id, .starting, error: nil)
        let counter = counter(for: rule.id)
        do {
            let channel: Channel
            switch rule.kind {
            case "local":
                channel = try await listen(port: rule.bindPort, host: rule.bindHost) { [weak self] local in
                    guard let self else { local.close(promise: nil); return }
                    counter.mutate { $0.totalConnections += 1 }
                    self.scheduleStatsPublish(rule.id)
                    let childID = UUID()
                    self.registerChild(ruleID: rule.id, childID: childID,
                                       local: local)
                    // 首包缓冲：direct 通道建立前本机先发的数据
                    // 先进缓冲 handler，胶合后按序刷给远程，不丢首包。
                    let buffer = FirstPacketBufferHandler()
                    local.pipeline.addHandler(buffer, position: .first)
                        .whenComplete { result in
                            if case .failure = result {
                                self.unregisterChild(ruleID: rule.id,
                                                     childID: childID)
                                local.close(promise: nil)
                                return
                            }
                            _ = local.setOption(ChannelOptions.autoRead,
                                                value: true)
                        }
                    Task {
                        do {
                            let (remote, remoteBuffer) = try await self.openDirect(
                                connection: connection,
                                targetHost: rule.targetHost,
                                targetPort: rule.targetPort)
                            self.registerRemote(ruleID: rule.id,
                                                childID: childID,
                                                remote: remote)
                            guard self.isCurrentGeneration(rule.id, token) else {
                                local.close(promise: nil)
                                remote.close(promise: nil)
                                self.unregisterChild(ruleID: rule.id,
                                                     childID: childID)
                                return
                            }
                            await Self.glue(local, remote,
                                            bufferA: buffer,
                                            bufferB: remoteBuffer,
                                            counter: counter,
                                            onStatsChanged: {
                                                self.scheduleStatsPublish(rule.id)
                                            },
                                            onClose: {
                                                self.unregisterChild(
                                                    ruleID: rule.id,
                                                    childID: childID)
                                            })
                        } catch {
                            counter.mutate { $0.failedConnections += 1 }
                            self.recordConnectionError(rule.id, error: error)
                            self.unregisterChild(ruleID: rule.id,
                                                 childID: childID)
                            local.close(promise: nil)
                        }
                    }
                }
            case "dynamic":
                channel = try await listen(port: rule.bindPort, host: rule.bindHost) { [weak self] local in
                    guard let self else { local.close(promise: nil); return }
                    counter.mutate { $0.totalConnections += 1 }
                    self.scheduleStatsPublish(rule.id)
                    let childID = UUID()
                    self.registerChild(ruleID: rule.id, childID: childID,
                                       local: local)
                    let handler = SOCKS5ServerHandler(
                        openRemote: { host, port in
                            try await self.openDirect(connection: connection,
                                                      targetHost: host,
                                                      targetPort: port)
                        },
                        onEstablished: { localChannel, remote, leftover,
                                         remoteBuffer, socksHandler in
                            self.registerRemote(ruleID: rule.id,
                                                childID: childID,
                                                remote: remote)
                            guard self.isCurrentGeneration(rule.id, token) else {
                                localChannel.close(promise: nil)
                                remote.close(promise: nil)
                                self.unregisterChild(ruleID: rule.id,
                                                     childID: childID)
                                return
                            }
                            Task {
                                await Self.glue(localChannel, remote,
                                                initialFromA: leftover,
                                                bufferB: remoteBuffer,
                                                counter: counter,
                                                onStatsChanged: {
                                                    self.scheduleStatsPublish(rule.id)
                                                },
                                                onClose: {
                                                    self.unregisterChild(
                                                        ruleID: rule.id,
                                                        childID: childID)
                                                })
                                // 胶合装好后才移除握手 handler 并恢复读，
                                // 握手后数据不落入无 handler 的空窗。
                                _ = try? await localChannel.pipeline
                                    .removeHandler(socksHandler).get()
                                _ = localChannel.setOption(
                                    ChannelOptions.autoRead, value: true)
                            }
                        },
                        onFailed: { error in
                            counter.mutate { $0.failedConnections += 1 }
                            self.recordConnectionError(rule.id, error: error)
                            self.unregisterChild(ruleID: rule.id,
                                                 childID: childID)
                        })
                    local.pipeline.addHandler(handler, position: .first)
                        .whenComplete { result in
                            if case .failure = result {
                                self.unregisterChild(ruleID: rule.id,
                                                     childID: childID)
                                local.close(promise: nil)
                                return
                            }
                            _ = local.setOption(ChannelOptions.autoRead,
                                                value: true)
                        }
                }
            case "remote":
                throw FreeshellError.unsupported(L10n.t("forward.remote.unsupported"))
            default:
                throw FreeshellError.unsupported(rule.kind)
            }
            // starting 期间被 stop：代次已失效，关掉刚绑好的监听，
            // 不得标记 running 复活。
            guard isCurrentGeneration(rule.id, token) else {
                try? await channel.close()
                return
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
            guard isCurrentGeneration(rule.id, token) else { return }
            let message = Self.describeStartError(error)
            errorText = message
            setStatus(rule.id, .failed, error: message)
        }
    }

    @MainActor
    func stop(rule: ForwardRule) async {
        invalidateGeneration(rule.id)
        let channel = listeners[rule.id]
        listeners[rule.id] = nil
        activeRuleIDs.remove(rule.id)
        setStatus(rule.id, .stopped, error: state(for: rule).errorText)
        if let channel { try? await channel.close() }
        closeChildren(ruleID: rule.id)
    }

    @MainActor
    func stopAll() async {
        let ids = Set(listeners.keys)
            .union(ruleStates.keys)
            .union(children.keys)
        for id in ids { invalidateGeneration(id) }
        let channels = listeners
        listeners.removeAll()
        activeRuleIDs.removeAll()
        for id in ids {
            setStatus(id, .stopped, error: ruleStates[id]?.errorText)
        }
        for (_, channel) in channels { try? await channel.close() }
        for id in ids { closeChildren(ruleID: id) }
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

    // MARK: 代次 / 子连接登记

    @MainActor
    private func invalidateGeneration(_ id: UUID) {
        generationLock.lock()
        var generation = generations[id] ?? GenerationCounter()
        _ = generation.begin()
        generations[id] = generation
        generationLock.unlock()
    }

    private func isCurrentGeneration(_ id: UUID, _ token: UInt64) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generations[id]?.isCurrent(token) ?? false
    }

    private func registerChild(ruleID: UUID, childID: UUID, local: Channel) {
        childLock.lock()
        children[ruleID, default: [:]][childID] = (local, nil)
        childLock.unlock()
    }

    private func registerRemote(ruleID: UUID, childID: UUID, remote: Channel) {
        childLock.lock()
        if let existing = children[ruleID]?[childID] {
            children[ruleID]?[childID] = (existing.local, remote)
        }
        childLock.unlock()
    }

    private func unregisterChild(ruleID: UUID, childID: UUID) {
        childLock.lock()
        children[ruleID]?.removeValue(forKey: childID)
        childLock.unlock()
    }

    private func closeChildren(ruleID: UUID) {
        childLock.lock()
        let pairs = children.removeValue(forKey: ruleID) ?? [:]
        childLock.unlock()
        for (_, pair) in pairs {
            pair.local.close(promise: nil)
            pair.remote?.close(promise: nil)
        }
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

    /// 开 direct-tcpip 通道并预装首包缓冲：远程先发的 banner
    /// 在胶合前先进缓冲，不丢。
    private func openDirect(connection: SSHConnection, targetHost: String,
                            targetPort: Int)
        async throws -> (Channel, FirstPacketBufferHandler) {
        let buffer = FirstPacketBufferHandler()
        let channel = try await connection.client.createDirectTCPIPChannel(
            using: SSHChannelType.DirectTCPIP(
                targetHost: targetHost, targetPort: targetPort,
                originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0))
        ) { channel in
            channel.pipeline.addHandler(buffer)
        }
        _ = channel.setOption(ChannelOptions.allowRemoteHalfClosure,
                              value: true)
        _ = channel.setOption(ChannelOptions.writeBufferWaterMark,
                              value: WriteBufferWaterMark(low: 32 * 1024,
                                                          high: 64 * 1024))
        return (channel, buffer)
    }

    private func listen(port: Int, host: String,
                        onAccept: @escaping (Channel) -> Void) async throws -> Channel {
        if group == nil { group = MultiThreadedEventLoopGroup(numberOfThreads: 1) }
        let bootstrap = ServerBootstrap(group: group!)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            // autoRead 先关：首包 handler 装好前数据留在内核缓冲，
            // 装好后由 onAccept 打开，不丢首包。
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelOption(ChannelOptions.writeBufferWaterMark,
                                value: WriteBufferWaterMark(low: 32 * 1024,
                                                            high: 64 * 1024))
            .childChannelInitializer { channel in
                onAccept(channel)
                return channel.eventLoop.makeSucceededFuture(())
            }
            .childChannelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
        return try await bootstrap.bind(
            host: host.isEmpty ? "127.0.0.1" : host, port: port).get()
    }

    /// 双向胶合并计数：a=本机侧（入站记上行），b=远程侧（入站记下行）。
    /// 先装胶合 handler，再按序刷首包缓冲，最后移除缓冲 handler；
    /// 缓冲 handler 在胶合前排在 pipeline 前面消费入站，不会与胶合重复。
    fileprivate static func glue(_ a: Channel, _ b: Channel,
                                 bufferA: FirstPacketBufferHandler? = nil,
                                 bufferB: FirstPacketBufferHandler? = nil,
                                 initialFromA: [ByteBuffer] = [],
                                 counter: ForwardCounter,
                                 onStatsChanged: @escaping () -> Void,
                                 onClose: @escaping () -> Void) async {
        counter.mutate { $0.activeConnections += 1 }
        onStatsChanged()
        guard a.isActive, b.isActive else {
            counter.mutate {
                $0.activeConnections = max(0, $0.activeConnections - 1)
            }
            a.close(promise: nil)
            b.close(promise: nil)
            onClose()
            return
        }
        let pair = GluePair(a: a, b: b, counter: counter,
                            onStatsChanged: onStatsChanged, onClose: onClose)
        do {
            try await a.pipeline.addHandler(pair.handlerA).get()
            try await b.pipeline.addHandler(pair.handlerB).get()
        } catch {
            pair.finish()
            a.close(promise: nil)
            b.close(promise: nil)
            return
        }
        // 刷首包：a 侧缓冲 → b（上行），b 侧缓冲 → a（下行）。
        var initialA = initialFromA
        if let bufferA {
            initialA += await bufferA.drain(on: a)
            _ = try? await a.pipeline.removeHandler(bufferA).get()
        }
        for chunk in initialA {
            counter.mutate { $0.bytesUp += Int64(chunk.readableBytes) }
            b.writeAndFlush(chunk, promise: nil)
        }
        if let bufferB {
            let initialB = await bufferB.drain(on: b)
            _ = try? await b.pipeline.removeHandler(bufferB).get()
            for chunk in initialB {
                counter.mutate { $0.bytesDown += Int64(chunk.readableBytes) }
                a.writeAndFlush(chunk, promise: nil)
            }
        }
        onStatsChanged()
        _ = a.setOption(ChannelOptions.autoRead, value: true)
        _ = b.setOption(ChannelOptions.autoRead, value: true)
        a.read()
        b.read()
    }
}

/// 首包缓冲 handler：胶合前收集入站字节（上限 1MB，超限停读
/// 让内核缓冲兜底），胶合后 drain 按序刷给对端。
final class FirstPacketBufferHandler: ChannelInboundHandler,
                                      RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private var buffers: [ByteBuffer] = []
    private var bufferedBytes = 0
    private let cap = 1024 * 1024

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        bufferedBytes += buffer.readableBytes
        buffers.append(buffer)
        if bufferedBytes >= cap {
            _ = context.channel.setOption(ChannelOptions.autoRead,
                                          value: false)
        }
    }

    /// 在 channel 的 eventLoop 上取走全部缓冲，与 channelRead 串行，
    /// 不丢不重。
    func drain(on channel: Channel) async -> [ByteBuffer] {
        let promise = channel.eventLoop.makePromise(of: [ByteBuffer].self)
        channel.eventLoop.execute { [self] in
            let drained = buffers
            buffers = []
            bufferedBytes = 0
            promise.succeed(drained)
        }
        return (try? await promise.futureResult.get()) ?? []
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// 一对胶合通道的状态机：背压（对端不可写停读本端，可写恢复）、
/// 半关闭（inputClosed 只关对端写侧，反向数据继续）、
/// 活跃计数只扣一次。
private final class GluePair {
    let a: Channel
    let b: Channel
    private let counter: ForwardCounter
    private let onStatsChanged: () -> Void
    private let onClose: () -> Void
    private let lock = NSLock()
    private var finished = false
    private var inputClosedA = false
    private var inputClosedB = false
    private(set) var handlerA: GlueHandler!
    private(set) var handlerB: GlueHandler!

    init(a: Channel, b: Channel, counter: ForwardCounter,
         onStatsChanged: @escaping () -> Void,
         onClose: @escaping () -> Void) {
        self.a = a
        self.b = b
        self.counter = counter
        self.onStatsChanged = onStatsChanged
        self.onClose = onClose
        handlerA = GlueHandler(
            peer: b,
            onBytes: { [weak self] count in
                self?.counter.mutate { $0.bytesUp += Int64(count) }
                self?.onStatsChanged()
            },
            onInputClosed: { [weak self] in self?.inputClosed(isA: true) },
            onInactive: { [weak self] in self?.inactive(isA: true) },
            onError: { [weak self] in self?.fail() })
        handlerB = GlueHandler(
            peer: a,
            onBytes: { [weak self] count in
                self?.counter.mutate { $0.bytesDown += Int64(count) }
                self?.onStatsChanged()
            },
            onInputClosed: { [weak self] in self?.inputClosed(isA: false) },
            onInactive: { [weak self] in self?.inactive(isA: false) },
            onError: { [weak self] in self?.fail() })
        // handler 强持有 pair 防胶合后 pair 被释放；
        // finish 时断开引用环。
        handlerA.owner = self
        handlerB.owner = self
    }

    private func inputClosed(isA: Bool) {
        lock.lock()
        if isA { inputClosedA = true } else { inputClosedB = true }
        let both = inputClosedA && inputClosedB
        lock.unlock()
        // 半关闭：只给对端发 EOF，对端仍可回数据。
        let peer = isA ? b : a
        peer.close(mode: .output, promise: nil)
        if both {
            a.close(promise: nil)
            b.close(promise: nil)
            finish()
        }
    }

    private func inactive(isA: Bool) {
        let peer = isA ? b : a
        if peer.isActive { peer.close(promise: nil) }
        finish()
    }

    private func fail() {
        a.close(promise: nil)
        b.close(promise: nil)
        finish()
    }

    func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        counter.mutate { $0.activeConnections = max(0, $0.activeConnections - 1) }
        onStatsChanged()
        onClose()
        handlerA.owner = nil
        handlerB.owner = nil
    }
}

final class GlueHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let peer: Channel
    var owner: AnyObject?
    private let onBytes: (Int) -> Void
    private let onInputClosed: () -> Void
    private let onInactive: () -> Void
    private let onError: () -> Void
    init(peer: Channel, onBytes: @escaping (Int) -> Void,
         onInputClosed: @escaping () -> Void,
         onInactive: @escaping () -> Void,
         onError: @escaping () -> Void) {
        self.peer = peer
        self.onBytes = onBytes
        self.onInputClosed = onInputClosed
        self.onInactive = onInactive
        self.onError = onError
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        onBytes(buffer.readableBytes)
        let promise = peer.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenFailure { [weak self] _ in
            self?.onError()
        }
        peer.writeAndFlush(buffer, promise: promise)
        // 背压：对端写缓冲满则停读本端，对端可写时由
        // channelWritabilityChanged 恢复，避免无界堆积。
        if !peer.isWritable {
            _ = context.channel.setOption(ChannelOptions.autoRead,
                                          value: false)
        }
    }
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            _ = peer.setOption(ChannelOptions.autoRead, value: true)
            peer.read()
        }
        context.fireChannelWritabilityChanged()
    }
    func channelInboundEventTriggered(context: ChannelHandlerContext,
                                      event: Any) {
        if let channelEvent = event as? ChannelEvent,
           channelEvent == .inputClosed {
            onInputClosed()
        } else {
            context.fireChannelInboundEventTriggered(event)
        }
    }
    func channelInactive(context: ChannelHandlerContext) {
        onInactive()
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        onError()
        context.close(promise: nil)
    }
}

/// SOCKS5 服务端握手（no-auth + CONNECT，支持 IPv4/域名/IPv6），成功后与 direct-tcpip 通道胶合。
/// 校验：版本、方法（必须含 no-auth）、命令（仅 CONNECT）、保留位、
/// 地址类型、端口；握手后/连接中到达的载荷进 leftover 缓冲按序刷出。
final class SOCKS5ServerHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private var buffer: [UInt8] = []
    private var stage = 0
    private var finished = false
    private let openRemote: (String, Int) async throws
        -> (Channel, FirstPacketBufferHandler)
    /// (本机 channel, 远程 channel, 握手后已缓冲载荷, 远程首包缓冲, 自身)
    private let onEstablished: (Channel, Channel, [ByteBuffer],
                                FirstPacketBufferHandler,
                                SOCKS5ServerHandler) -> Void
    private let onFailed: (Error) -> Void
    init(openRemote: @escaping (String, Int) async throws
            -> (Channel, FirstPacketBufferHandler),
         onEstablished: @escaping (Channel, Channel, [ByteBuffer],
                                    FirstPacketBufferHandler,
                                    SOCKS5ServerHandler) -> Void,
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
        // 握手/连接阶段缓冲上限，防恶意客户端无界堆积。
        if buffer.count > 1024 * 1024 {
            fail(context: context, replyCode: 0x01)
            return
        }
        process(context: context)
    }

    private func fail(context: ChannelHandlerContext, replyCode: UInt8?) {
        guard !finished else { return }
        finished = true
        if let replyCode {
            var reply = context.channel.allocator.buffer(capacity: 10)
            if stage == 0 {
                reply.writeBytes([0x05, replyCode])
            } else {
                reply.writeBytes([0x05, replyCode, 0x00, 0x01,
                                  0, 0, 0, 0, 0, 0])
            }
            context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
        }
        onFailed(FreeshellError.message(L10n.t("error.proxy.socks5")))
        context.close(promise: nil)
    }

    private func process(context: ChannelHandlerContext) {
        if stage == 0 {
            guard buffer.count >= 2 else { return }
            guard buffer[0] == 0x05 else {
                fail(context: context, replyCode: nil)
                return
            }
            let methodCount = Int(buffer[1])
            guard methodCount > 0 else {
                fail(context: context, replyCode: 0xFF)
                return
            }
            guard buffer.count >= 2 + methodCount else { return }
            let methods = Array(buffer[2..<(2 + methodCount)])
            guard methods.contains(0x00) else {
                fail(context: context, replyCode: 0xFF)
                return
            }
            buffer.removeFirst(2 + methodCount)
            stage = 1
            var reply = context.channel.allocator.buffer(capacity: 2)
            reply.writeBytes([0x05, 0x00])
            context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
        }
        if stage == 1 {
            guard buffer.count >= 4 else { return }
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
                guard len > 0 else {
                    fail(context: context, replyCode: 0x01)
                    return
                }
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
                fail(context: context, replyCode: 0x08)
                return
            }
            guard let host, !host.isEmpty else {
                fail(context: context, replyCode: 0x01)
                return
            }
            let port = Int(buffer[consumed - 2]) << 8 | Int(buffer[consumed - 1])
            let replyCode = NetworkEndpointPolicy.socks5ServerReplyCode(
                version: buffer[0], command: buffer[1], reserved: buffer[2],
                addressType: atyp, port: port)
            guard replyCode == 0x00 else {
                fail(context: context, replyCode: replyCode)
                return
            }
            let leftover = Array(buffer.dropFirst(consumed))
            buffer = leftover
            stage = 2
            // 连接远程期间停读：已读字节在 buffer 里按序保留，
            // 未读的留在内核，胶合后恢复读，不丢不乱序。
            _ = context.channel.setOption(ChannelOptions.autoRead,
                                          value: false)
            let local = context.channel
            Task {
                do {
                    let (remote, remoteBuffer) = try await self.openRemote(host, port)
                    var reply = local.allocator.buffer(capacity: 10)
                    reply.writeBytes([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                    try await local.writeAndFlush(reply).get()
                    // 取走连接期间缓冲的全部载荷（含首包 leftover）。
                    let payload = await self.takeBufferedPayload(on: local)
                    self.onEstablished(local, remote, payload,
                                       remoteBuffer, self)
                } catch {
                    self.failFromTask(local: local, error: error)
                }
            }
        }
        // stage == 2：数据继续进 buffer，takeBufferedPayload 取走。
    }

    private func takeBufferedPayload(on channel: Channel) async -> [ByteBuffer] {
        let promise = channel.eventLoop.makePromise(of: [ByteBuffer].self)
        channel.eventLoop.execute { [self] in
            finished = true
            if buffer.isEmpty {
                promise.succeed([])
            } else {
                var chunk = channel.allocator.buffer(capacity: buffer.count)
                chunk.writeBytes(buffer)
                buffer.removeAll()
                promise.succeed([chunk])
            }
        }
        return (try? await promise.futureResult.get()) ?? []
    }

    private func failFromTask(local: Channel, error: Error) {
        local.eventLoop.execute { [self] in
            guard !finished else { return }
            finished = true
            onFailed(error)
            var reply = local.allocator.buffer(capacity: 10)
            reply.writeBytes([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            local.writeAndFlush(reply, promise: nil)
            local.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !finished {
            finished = true
            onFailed(FreeshellError.message(L10n.t("error.proxy.closed")))
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !finished {
            finished = true
            onFailed(error)
        }
        context.close(promise: nil)
    }
}
