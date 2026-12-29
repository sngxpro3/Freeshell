import Foundation
import Network
import NIO
import NIOSSH
import FreeshellKit

// MARK: - 连接诊断（项5）
//
// 一键分阶段诊断：DNS → TCP →（代理握手）→ SSH banner → 跳板逐跳
// （每跳完整 SSH 登录 + 经该跳到下一跳的 TCP/banner）→ 目标认证。
// 认证阶段用现有凭据真实登录一次并立即关闭；Citadel 0.9.2 不暴露
// kex/auth 分相位耗时，故认证阶段耗时为完整建连耗时，banner 阶段
// 单独给出握手起点耗时，不做估算拆分。
// 隐私：detail/banner 只在界面内显示；复制报告（redactedReport）
// 只含阶段名、状态、耗时与错误类别，不含主机地址、用户名、指纹、
// banner 或任何凭据。日志不写服务器信息。

/// 诊断失败类别（复制报告只输出类别，不输出原始错误文本）。
enum DiagFailure: String {
    case dns
    case tcpRefused
    case tcpTimeout
    case tcpUnreachable
    case tcpOther
    case bannerTimeout
    case bannerInvalid
    case proxy
    case jump
    case hostKeyUnknown
    case hostKeyChanged
    case authPassword
    case authKey
    case authOther
    case missingCredential
    case unsupported
    case timeout
    case cancelled
    case unknown

    var labelKey: String { "diag.fail.\(rawValue)" }
    var adviceKey: String { "diag.advice.\(rawValue)" }
}

enum DiagStepStatus {
    case pending, running, ok, failed, skipped
}

struct DiagStep: Identifiable {
    let id: String
    /// 阶段名 key；titleArg 非空时以 %d 格式化（跳数，不含主机名，
    /// 保证复制报告脱敏）。
    let titleKey: String
    var titleArg: Int?
    var status: DiagStepStatus = .pending
    var durationMs: Double?
    /// 界面内细节（如目标 host:port、解析结果、banner），不进复制报告。
    var detail: String?
    var failure: DiagFailure?

    func title(_ lm: LanguageManager) -> String {
        if let titleArg { return lm.tf(titleKey, titleArg) }
        return lm.t(titleKey)
    }
}

private enum DiagProbeError: Error {
    case failure(DiagFailure, String?)
}

/// 一次性 continuation 盒：超时/取消与正常完成竞速，只 resume 一次；
/// 先到的结果在 continuation 就绪前先存下（取消可能先于挂起发生）。
private final class ContinuationBox<T> {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?
    private var finished = false

    func set(_ cont: CheckedContinuation<T, Error>) {
        lock.lock()
        if let pending {
            self.pending = nil
            lock.unlock()
            cont.resume(with: pending)
        } else {
            continuation = cont
            lock.unlock()
        }
    }

    /// 返回 true 表示本次结果被采用；false 表示已先被超时/取消抢占。
    @discardableResult
    func resume(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        guard !finished else { lock.unlock(); return false }
        finished = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            pending = result
            lock.unlock()
        }
        return true
    }
}

@MainActor
final class ConnectionDiagnostics: ObservableObject {
    @Published private(set) var steps: [DiagStep] = []
    @Published private(set) var isRunning = false
    @Published private(set) var hasRun = false
    private var task: Task<Void, Never>?
    private var generation = 0

    // 各阶段超时（秒）。认证阶段内含 Citadel 自身 20s 建连超时，外层略宽。
    private enum Timeout {
        static let dns: TimeInterval = 5
        static let tcp: TimeInterval = 8
        static let banner: TimeInterval = 8
        static let proxy: TimeInterval = 12
        static let connect: TimeInterval = 25
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        isRunning = false
    }

    func run(host: HostProfile, state: AppState) {
        // 已在跑则不重复启动（防连点重复登录触发 fail2ban）；
        // 取消后可立即重跑，旧任务结果按代次丢弃。
        guard !isRunning else { return }
        generation += 1
        let gen = generation
        isRunning = true
        hasRun = true
        task = Task { [weak self] in
            guard let self else { return }
            await self.execute(host: host, state: state)
            if self.generation == gen {
                self.isRunning = false
                self.task = nil
            }
        }
    }

    // MARK: 流程

    private func execute(host: HostProfile, state: AppState) async {
        // 链：outermost … target。跳板缺失/成环直接判失败，
        // 绝不把目标当直连继续诊断（与连接语义一致）。
        let chain: [HostProfile]
        switch JumpChainResolver.resolve(host: host, hosts: state.hosts) {
        case .success(let resolved):
            chain = resolved
        case .failure:
            steps = [DiagStep(id: "chain", titleKey: "diag.step.chain",
                              status: .failed, failure: .jump)]
            return
        }

        // 与 SSHConnector 语义一致：有跳板时目标自身代理不生效，
        // 只有最外层一跳（无跳板者）的代理生效。
        let outermost = chain[0]
        let proxy = (outermost.proxy?.host.isEmpty == false) ? outermost.proxy : nil
        let endpointHost = proxy?.host ?? outermost.hostname
        let endpointPort = proxy?.port ?? outermost.port

        var planned: [DiagStep] = [
            DiagStep(id: "dns", titleKey: "diag.step.dns"),
            DiagStep(id: "tcp", titleKey: "diag.step.tcp"),
        ]
        if proxy != nil {
            planned.append(DiagStep(id: "proxy", titleKey: "diag.step.proxy"))
        }
        planned.append(chain.count > 1
            ? DiagStep(id: "banner", titleKey: "diag.step.bannerHop", titleArg: 1)
            : DiagStep(id: "banner", titleKey: "diag.step.banner"))
        if chain.count > 1 {
            for index in 0..<(chain.count - 1) {
                planned.append(DiagStep(id: "jumpAuth-\(index)",
                                        titleKey: "diag.step.jumpAuth", titleArg: index + 1))
                planned.append(DiagStep(id: "jumpBanner-\(index)",
                                        titleKey: "diag.step.jumpBanner", titleArg: index + 2))
            }
        }
        planned.append(DiagStep(id: "auth", titleKey: "diag.step.auth"))
        steps = planned

        do {
            // 1) DNS（最外层可达端点：代理或最外层跳板/目标）。
            //    内层主机名由跳板/代理侧解析，本地解析结果无意义，不测。
            try await runStep("dns") {
                let detail = try await Self.resolveDNS(host: endpointHost, timeout: Timeout.dns)
                return (detail, nil)
            }
            try Task.checkCancellation()

            // 2) TCP + 3) banner：无代理时同一条 NWConnection 测两段；
            //    有代理时 TCP 只测到代理，banner 经代理隧道另测。
            if let proxy {
                try await runStep("tcp") {
                    let ms = try await Self.tcpProbe(host: endpointHost, port: endpointPort,
                                                     timeout: Timeout.tcp)
                    return ("\(endpointHost):\(endpointPort)", ms)
                }
                try await runStep("proxy", classify: { _ in .proxy }) {
                    let start = Date()
                    let channel = try await Self.withTimeout(Timeout.proxy, failure: .proxy) {
                        try await ProxyDialer.dial(proxy: proxy, targetHost: outermost.hostname,
                                                   targetPort: outermost.port)
                    }
                    try? await channel.close()
                    return (L10n.tf("diag.detail.proxyKind", proxy.kind),
                            Date().timeIntervalSince(start) * 1000)
                }
                try await runStep("banner", classify: { _ in .proxy }) {
                    let start = Date()
                    let channel = try await Self.withTimeout(Timeout.proxy, failure: .proxy) {
                        try await ProxyDialer.dial(proxy: proxy, targetHost: outermost.hostname,
                                                   targetPort: outermost.port)
                    }
                    defer { channel.close(promise: nil) }
                    let banner = try await Self.readBanner(channel: channel, timeout: Timeout.banner)
                    return (banner, Date().timeIntervalSince(start) * 1000)
                }
            } else {
                // TCP 段结果先落行，banner 段随后；探针失败时按阶段归因。
                markRunning("tcp")
                let tcpStart = Date()
                do {
                    let result = try await Self.tcpBannerProbe(
                        host: endpointHost, port: endpointPort,
                        tcpTimeout: Timeout.tcp, bannerTimeout: Timeout.banner,
                        onTCP: { [weak self] ms in
                            Task { @MainActor in
                                self?.markOK("tcp", durationMs: ms,
                                             detail: "\(endpointHost):\(endpointPort)")
                                self?.markRunning("banner")
                            }
                        })
                    markOK("tcp", durationMs: result.tcpMs,
                           detail: "\(endpointHost):\(endpointPort)")
                    markOK("banner", durationMs: result.bannerMs, detail: result.banner)
                } catch let error as DiagProbeError {
                    // TCP 已建连（行已记成功）时失败归 banner 段，否则归 TCP 段。
                    if case .failure(let failure, let detail) = error,
                       steps.first(where: { $0.id == "tcp" })?.status == .ok {
                        markFailed("banner", failure: failure, detail: detail,
                                   durationMs: Date().timeIntervalSince(tcpStart) * 1000)
                    } else if Task.isCancelled {
                        markFailed("tcp", failure: .cancelled, detail: nil,
                                   durationMs: Date().timeIntervalSince(tcpStart) * 1000)
                    } else {
                        markFailed("tcp", error: error,
                                   durationMs: Date().timeIntervalSince(tcpStart) * 1000)
                    }
                    throw error
                } catch {
                    // 取消等非探针错误：归到当前正在跑的阶段。
                    let runningID = steps.first(where: { $0.status == .running })?.id ?? "tcp"
                    markFailed(runningID, failure: Task.isCancelled ? .cancelled : .unknown,
                               detail: nil,
                               durationMs: Date().timeIntervalSince(tcpStart) * 1000)
                    throw error
                }
            }
            try Task.checkCancellation()

            // 4) 认证去重：先做一次完整目标登录（经全部跳板/代理）。
            // 成功即证明每跳登录与下一跳可达，不再逐跳重复登录
            // （旧流程跳板登录两次，fail2ban/限流风险翻倍）；
            // 失败才逐跳隔离定位，且目标不再二次登录。
            if chain.count > 1 {
                for index in 0..<(chain.count - 1) {
                    markRunning("jumpAuth-\(index)")
                }
                markRunning("auth")
                let authStart = Date()
                do {
                    let connection = try await Self.connectWithTimeout(
                        host: host, state: state, timeout: Timeout.connect)
                    await connection.close()
                    let ms = Date().timeIntervalSince(authStart) * 1000
                    for index in 0..<(chain.count - 1) {
                        markOK("jumpAuth-\(index)", durationMs: ms, detail: nil)
                        markOK("jumpBanner-\(index)", durationMs: ms, detail: nil)
                    }
                    markOK("auth", durationMs: ms,
                           detail: L10n.t("diag.detail.authOK"))
                } catch {
                    let authError = error
                    // 逐跳隔离：定位是哪一跳坏了。
                    for index in 0..<(chain.count - 1) {
                        let hop = chain[index]
                        let next = chain[index + 1]
                        var hopConnection: SSHConnection?
                        try await runStep("jumpAuth-\(index)", classify: { error in
                            Self.classify(error, host: hop, state: state, isJump: true,
                                                  hasProxy: index == 0 && proxy != nil)
                        }) {
                            let start = Date()
                            let connection = try await Self.connectWithTimeout(
                                host: hop, state: state, timeout: Timeout.connect)
                            hopConnection = connection
                            return ("\(hop.hostname):\(hop.port)",
                                    Date().timeIntervalSince(start) * 1000)
                        }
                        guard let connection = hopConnection else {
                            throw DiagProbeError.failure(.jump, nil)
                        }
                        do {
                            try await runStep("jumpBanner-\(index)") {
                                let start = Date()
                                let channel: Channel
                                do {
                                    channel = try await Self.withTimeout(Timeout.banner, failure: .jump) {
                                        try await connection.client.createDirectTCPIPChannel(
                                            using: SSHChannelType.DirectTCPIP(
                                                targetHost: next.hostname, targetPort: next.port,
                                                originatorAddress: try SocketAddress(
                                                    ipAddress: "127.0.0.1", port: 0))
                                        ) { _ in connection.client.eventLoop.makeSucceededFuture(()) }
                                    }
                                } catch let error as DiagProbeError {
                                    throw error
                                } catch {
                                    throw DiagProbeError.failure(
                                        .jump, DiagnosticRedactor.redact(
                                            error.localizedDescription))
                                }
                                defer { channel.close(promise: nil) }
                                let banner = try await Self.readBanner(channel: channel,
                                                                       timeout: Timeout.banner)
                                return (banner, Date().timeIntervalSince(start) * 1000)
                            }
                        } catch {
                            await connection.close()
                            throw error
                        }
                        await connection.close()
                        try Task.checkCancellation()
                    }
                    // 跳板全通但目标登录失败：用首次完整登录的错误归因，
                    // 不再重复登录目标。
                    markFailed("auth",
                               failure: Self.classify(
                                   authError, host: host, state: state,
                                   isJump: false, hasProxy: false),
                               detail: DiagnosticRedactor.redact(
                                   authError.localizedDescription),
                               durationMs: Date().timeIntervalSince(authStart) * 1000)
                    throw authError
                }
            } else {
                // 5) 无跳板目标认证：完整连接后立即关闭（只登录一次）。
                try await runStep("auth", classify: { error in
                    Self.classify(error, host: host, state: state, isJump: false,
                                                  hasProxy: proxy != nil)
                }) {
                    let start = Date()
                    let connection = try await Self.connectWithTimeout(
                        host: host, state: state, timeout: Timeout.connect)
                    await connection.close()
                    return (L10n.t("diag.detail.authOK"),
                            Date().timeIntervalSince(start) * 1000)
                }
            }
        } catch {
            // 失败/取消后未执行的阶段标 skipped；取消单独归类到正在跑的阶段。
            let cancelled = Task.isCancelled
            for index in steps.indices {
                switch steps[index].status {
                case .pending:
                    steps[index].status = .skipped
                case .running:
                    steps[index].status = .failed
                    if steps[index].failure == nil {
                        steps[index].failure = cancelled ? .cancelled : .unknown
                    }
                default:
                    break
                }
            }
        }
    }

    // MARK: 阶段记账

    /// 执行一个阶段：work 返回 (detail, durationMs?)，durationMs 为 nil 时自动计时。
    private func runStep(_ id: String,
                         classify: ((Error) -> DiagFailure)? = nil,
                         work: () async throws -> (String?, Double?)) async throws {
        markRunning(id)
        let start = Date()
        do {
            let (detail, ms) = try await work()
            markOK(id, durationMs: ms ?? Date().timeIntervalSince(start) * 1000, detail: detail)
        } catch {
            let ms = Date().timeIntervalSince(start) * 1000
            if Task.isCancelled {
                markFailed(id, failure: .cancelled, detail: nil, durationMs: ms)
            } else if let probe = error as? DiagProbeError, case .failure(let failure, let detail) = probe {
                markFailed(id, failure: failure, detail: detail, durationMs: ms)
            } else {
                markFailed(id, failure: classify?(error) ?? .unknown,
                           detail: DiagnosticRedactor.redact(error.localizedDescription), durationMs: ms)
            }
            throw error
        }
    }

    private func markRunning(_ id: String) {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[index].status = .running
    }

    private func markOK(_ id: String, durationMs: Double, detail: String?) {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[index].status = .ok
        steps[index].durationMs = durationMs
        steps[index].detail = detail
    }

    private func markFailed(_ id: String, failure: DiagFailure, detail: String?, durationMs: Double) {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[index].status = .failed
        steps[index].failure = failure
        steps[index].detail = detail
        steps[index].durationMs = durationMs
    }

    private func markFailed(_ id: String, error: DiagProbeError, durationMs: Double) {
        if case .failure(let failure, let detail) = error {
            markFailed(id, failure: failure, detail: detail, durationMs: durationMs)
        }
    }

    // MARK: 脱敏报告

    /// 复制用报告：仅阶段名/状态/耗时/错误类别。
    /// 不含主机地址、用户名、端口、指纹、banner 与原始错误文本。
    func redactedReport(_ lm: LanguageManager) -> String {
        var lines = [lm.t("diag.report.title")]
        for step in steps {
            var line: String
            switch step.status {
            case .ok: line = "[OK] \(step.title(lm))"
            case .failed: line = "[FAIL] \(step.title(lm))"
            case .skipped: line = "[SKIP] \(step.title(lm))"
            case .pending, .running: line = "[--] \(step.title(lm))"
            }
            if let ms = step.durationMs {
                line += String(format: " %.0f ms", ms)
            }
            if let failure = step.failure {
                line += " — \(lm.t(failure.labelKey))"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: 错误分类

    private nonisolated static func classify(_ error: Error, host: HostProfile,
                                 state: AppState, isJump: Bool, hasProxy: Bool) -> DiagFailure {
        if error is CancellationError { return .cancelled }
        if let probe = error as? DiagProbeError, case .failure(let failure, _) = probe {
            return failure
        }
        if let fsError = error as? FreeshellError {
            switch fsError {
            case .hostKeyUnknown: return .hostKeyUnknown
            case .hostKeyChanged: return .hostKeyChanged
            case .missingCredential: return .missingCredential
            case .unsupported: return .unsupported
            case .authFailed: return authFailureKind(host: host, state: state)
            case .message:
                // 代理拨号错误以 message 形式抛出；配置了生效代理时优先归代理类。
                if hasProxy { return .proxy }
                return isJump ? .jump : .unknown
            }
        }
        // Citadel/NIOSSH 未公开稳定错误类型，按类型名+描述做启发式分类。
        let haystack = (String(describing: error) + " " + error.localizedDescription).lowercased()
        if haystack.contains("auth") || haystack.contains("permission denied")
            || haystack.contains("password") || haystack.contains("publickey")
            || haystack.contains("keyboard-interactive") {
            return authFailureKind(host: host, state: state)
        }
        if haystack.contains("timed out") || haystack.contains("timeout") { return .timeout }
        if haystack.contains("refused") { return .tcpRefused }
        if haystack.contains("host key") || haystack.contains("fingerprint") {
            return .hostKeyUnknown
        }
        return isJump ? .jump : .authOther
    }

    private nonisolated static func authFailureKind(host: HostProfile, state: AppState) -> DiagFailure {
        var kind = host.authKind
        if kind == "identity", let identity = state.identity(id: host.identityID) {
            kind = identity.authKind
        }
        return kind == "key" ? .authKey : .authPassword
    }

    // MARK: 探针（nonisolated，可取消/超时）

    private nonisolated static func withTimeout<T>(_ seconds: TimeInterval, failure: DiagFailure,
                                       work: @escaping () async throws -> T) async throws -> T {
        let box = ContinuationBox<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                box.set(cont)
                Task {
                    do { box.resume(.success(try await work())) }
                    catch { box.resume(.failure(error)) }
                }
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    box.resume(.failure(DiagProbeError.failure(failure, nil)))
                }
            }
        } onCancel: {
            box.resume(.failure(CancellationError()))
        }
    }

    /// 完整 SSH 连接（带超时/取消）：被抢占后迟到的连接立即关闭，不留会话。
    private nonisolated static func connectWithTimeout(host: HostProfile, state: AppState,
                                           timeout: TimeInterval) async throws -> SSHConnection {
        let box = ContinuationBox<SSHConnection>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SSHConnection, Error>) in
                box.set(cont)
                Task { @MainActor in
                    do {
                        let connection = try await SSHConnector.connect(host: host, state: state)
                        if !box.resume(.success(connection)) {
                            await connection.close()
                        }
                    } catch {
                        box.resume(.failure(error))
                    }
                }
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    box.resume(.failure(DiagProbeError.failure(.timeout, nil)))
                }
            }
        } onCancel: {
            box.resume(.failure(CancellationError()))
        }
    }

    /// DNS 解析（getaddrinfo，后台队列；超时/取消后底层调用自行结束被丢弃）。
    private nonisolated static func resolveDNS(host: String, timeout: TimeInterval) async throws -> String {
        if IPv4Address(host) != nil || IPv6Address(host) != nil {
            return L10n.t("diag.detail.ipLiteral")
        }
        let box = ContinuationBox<String>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                box.set(cont)
                DispatchQueue.global(qos: .userInitiated).async {
                    var hints = addrinfo()
                    hints.ai_family = AF_UNSPEC
                    hints.ai_socktype = SOCK_STREAM
                    var result: UnsafeMutablePointer<addrinfo>?
                    let code = getaddrinfo(host, nil, &hints, &result)
                    defer { if let result { freeaddrinfo(result) } }
                    guard code == 0, let first = result else {
                        box.resume(.failure(DiagProbeError.failure(
                            .dns, String(cString: gai_strerror(code)))))
                        return
                    }
                    var addresses: [String] = []
                    var node: UnsafeMutablePointer<addrinfo>? = first
                    while let current = node {
                        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen,
                                       &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                            let ip = String(cString: buffer)
                            if !addresses.contains(ip) { addresses.append(ip) }
                        }
                        node = current.pointee.ai_next
                    }
                    box.resume(.success(L10n.tf("diag.detail.resolved",
                                                addresses.count,
                                                addresses.first ?? "")))
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    box.resume(.failure(DiagProbeError.failure(.dns, nil)))
                }
            }
        } onCancel: {
            box.resume(.failure(CancellationError()))
        }
    }

    /// 纯 TCP 建连耗时（代理端点用）。
    private nonisolated static func tcpProbe(host: String, port: Int, timeout: TimeInterval) async throws -> Double {
        let box = ContinuationBox<Double>()
        let start = Date()
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 22,
                                      using: .tcp)
        let queue = DispatchQueue(label: "freeshell.diag.tcp")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Double, Error>) in
                box.set(cont)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        box.resume(.success(Date().timeIntervalSince(start) * 1000))
                        connection.cancel()
                    case .failed(let error):
                        box.resume(.failure(DiagProbeError.failure(
                            classifyNW(error), DiagnosticRedactor.redact(error.localizedDescription))))
                    case .waiting(let error):
                        // waiting 可能自愈；仅记录，超时时按此归因。
                        if case .posix(let code) = error,
                           code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                            box.resume(.failure(DiagProbeError.failure(
                                classifyNW(error), DiagnosticRedactor.redact(error.localizedDescription))))
                            connection.cancel()
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    box.resume(.failure(DiagProbeError.failure(.tcpTimeout, nil)))
                    connection.cancel()
                }
            }
        } onCancel: {
            box.resume(.failure(CancellationError()))
            connection.cancel()
        }
    }

    /// 直连 TCP+banner 一条连接两段计时；TCP 建连瞬间经 onTCP 回报。
    private nonisolated static func tcpBannerProbe(host: String, port: Int,
                                       tcpTimeout: TimeInterval,
                                       bannerTimeout: TimeInterval,
                                       onTCP: @escaping (Double) -> Void)
        async throws -> (tcpMs: Double, banner: String, bannerMs: Double) {
        let box = ContinuationBox<(Double, String, Double)>()
        let start = Date()
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 22,
                                      using: .tcp)
        let queue = DispatchQueue(label: "freeshell.diag.banner")
        var readyAt: Date?
        var received = Data()

        func receiveMore() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                if let data, !data.isEmpty { received.append(data) }
                if let banner = sshBannerLine(from: received) {
                    let now = Date()
                    box.resume(.success(((readyAt ?? start).timeIntervalSince(start) * 1000, banner,
                                         now.timeIntervalSince(readyAt ?? start) * 1000)))
                    connection.cancel()
                    return
                }
                if received.count > 8192 {
                    box.resume(.failure(DiagProbeError.failure(.bannerInvalid, nil)))
                    connection.cancel()
                    return
                }
                if isComplete || error != nil {
                    box.resume(.failure(DiagProbeError.failure(
                        received.isEmpty ? .bannerTimeout : .bannerInvalid, nil)))
                    connection.cancel()
                    return
                }
                receiveMore()
            }
        }

        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (cont: CheckedContinuation<(Double, String, Double), Error>) in
                box.set(cont)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        readyAt = Date()
                        onTCP(readyAt!.timeIntervalSince(start) * 1000)
                        queue.asyncAfter(deadline: .now() + bannerTimeout) {
                            box.resume(.failure(DiagProbeError.failure(.bannerTimeout, nil)))
                            connection.cancel()
                        }
                        receiveMore()
                    case .failed(let error):
                        box.resume(.failure(DiagProbeError.failure(
                            classifyNW(error), DiagnosticRedactor.redact(error.localizedDescription))))
                    case .waiting(let error):
                        if case .posix(let code) = error,
                           code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                            box.resume(.failure(DiagProbeError.failure(
                                classifyNW(error), DiagnosticRedactor.redact(error.localizedDescription))))
                            connection.cancel()
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + tcpTimeout) {
                    if readyAt == nil {
                        box.resume(.failure(DiagProbeError.failure(.tcpTimeout, nil)))
                        connection.cancel()
                    }
                }
            }
        } onCancel: {
            box.resume(.failure(CancellationError()))
            connection.cancel()
        }
        return (result.0, result.1, result.2)
    }

    /// 从 NIO channel 读 SSH banner（代理隧道/跳板 direct-tcpip 用）。
    private nonisolated static func readBanner(channel: Channel, timeout: TimeInterval) async throws -> String {
        let box = ContinuationBox<String>()
        let handler = BannerCollector(box: box)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                box.set(cont)
                channel.pipeline.addHandler(handler).whenFailure { error in
                    box.resume(.failure(DiagProbeError.failure(.bannerInvalid,
                                                               DiagnosticRedactor.redact(error.localizedDescription))))
                }
                _ = channel.eventLoop.scheduleTask(in: .milliseconds(Int64(timeout * 1000))) {
                    box.resume(.failure(DiagProbeError.failure(.bannerTimeout, nil)))
                    channel.close(promise: nil)
                }
            }
        } onCancel: {
            box.resume(.failure(CancellationError()))
            channel.close(promise: nil)
        }
    }

    private final class BannerCollector: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        private var received = Data()
        private let box: ContinuationBox<String>
        init(box: ContinuationBox<String>) { self.box = box }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                received.append(contentsOf: bytes)
            }
            if let banner = ConnectionDiagnostics.sshBannerLine(from: received) {
                box.resume(.success(banner))
            } else if received.count > 8192 {
                box.resume(.failure(DiagProbeError.failure(.bannerInvalid, nil)))
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            box.resume(.failure(DiagProbeError.failure(
                received.isEmpty ? .bannerTimeout : .bannerInvalid, nil)))
            context.fireChannelInactive()
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            box.resume(.failure(DiagProbeError.failure(.bannerInvalid,
                                                       DiagnosticRedactor.redact(error.localizedDescription))))
            context.close(promise: nil)
        }
    }

    /// RFC 4253：版本行前可有其他行；找到 SSH- 开头的行即为 banner。
    fileprivate nonisolated static func sshBannerLine(from data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("SSH-") {
                return String(trimmed.prefix(120))
            }
        }
        return nil
    }

    private nonisolated static func classifyNW(_ error: NWError) -> DiagFailure {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return .tcpRefused
            case .ETIMEDOUT: return .tcpTimeout
            case .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN: return .tcpUnreachable
            default: return .tcpOther
            }
        case .dns:
            return .dns
        default:
            return .tcpOther
        }
    }
}
