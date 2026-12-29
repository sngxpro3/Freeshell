import Foundation
import Citadel
import NIO
import NIOSSH
import Crypto
import FreeshellKit
import Network

enum FreeshellError: LocalizedError {
    case hostKeyUnknown(hostname: String, port: Int, fingerprint: String, publicKey: String)
    case hostKeyChanged(hostname: String, port: Int, fingerprint: String, publicKey: String, expected: String)
    case authFailed
    case missingCredential(String)
    case unsupported(String)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .hostKeyUnknown(let h, let p, let fp, _):
            return L10n.tf("error.hostkey.unknown", h, p, fp)
        case .hostKeyChanged(let h, let p, let fp, _, let expected):
            return L10n.tf("error.hostkey.changed", h, p, expected, fp)
        case .authFailed:
            return L10n.t("error.auth.failed")
        case .missingCredential(let what):
            return L10n.tf("error.credential.missing", what)
        case .unsupported(let what):
            return L10n.tf("error.unsupported", what)
        case .message(let text):
            return text
        }
    }
}

/// 主机指纹 TOFU 校验：首次连接捕获指纹并拒绝，UI 确认后写入已知主机再重连；
/// 指纹变更强警告并拒绝。绝不 acceptAnything。
final class HostKeyValidatorDelegate: NIOSSHClientServerAuthenticationDelegate {
    let hostname: String
    let port: Int
    let expectedFingerprint: String?
    private(set) var capturedFingerprint: String?
    private(set) var capturedPublicKey: String?
    private(set) var mismatch = false

    init(hostname: String, port: Int, expectedFingerprint: String?) {
        self.hostname = hostname
        self.port = port
        self.expectedFingerprint = expectedFingerprint
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let openSSH = String(openSSHPublicKey: hostKey)
        capturedPublicKey = openSSH
        let blob = openSSH.split(separator: " ").dropFirst().first.flatMap { Data(base64Encoded: String($0)) } ?? Data()
        let digest = SHA256.hash(data: blob)
        let fingerprint = "SHA256:" + Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        capturedFingerprint = fingerprint
        if let expected = expectedFingerprint {
            if expected == fingerprint {
                validationCompletePromise.succeed(())
            } else {
                mismatch = true
                validationCompletePromise.fail(FreeshellError.hostKeyChanged(
                    hostname: hostname, port: port, fingerprint: fingerprint,
                    publicKey: openSSH, expected: expected))
            }
        } else {
            validationCompletePromise.fail(FreeshellError.hostKeyUnknown(
                hostname: hostname, port: port, fingerprint: fingerprint, publicKey: openSSH))
        }
    }
}

/// 凭据解析：主机直连密码/密钥，或引用身份（身份复用）。
enum CredentialResolver {
    static func authMethod(host: HostProfile, state: AppState,
                           passwordOverride: String? = nil) throws -> SSHAuthenticationMethod {
        var username = host.username
        var authKind = host.authKind
        var keyID = host.keyID
        var passwordAccount = KeychainStore.passwordAccount(hostID: host.id)

        if authKind == "identity", let identity = state.identity(id: host.identityID) {
            username = identity.username
            authKind = identity.authKind
            keyID = identity.keyID
            passwordAccount = KeychainStore.identityPasswordAccount(identityID: identity.id)
        }
        if username.isEmpty { username = "root" }

        switch authKind {
        case "key":
            guard let keyID, let key = state.key(id: keyID) else {
                throw FreeshellError.missingCredential(L10n.t("credential.key"))
            }
            guard let pem = KeychainStore.shared.string(for: KeychainStore.privateKeyAccount(keyID: keyID)) else {
                throw FreeshellError.missingCredential(L10n.t("credential.privatekey"))
            }
            let passphrase = KeychainStore.shared.string(for: KeychainStore.keyPassphraseAccount(keyID: keyID))
            let decryptionKey = passphrase.flatMap { $0.isEmpty ? nil : Data($0.utf8) }
            switch key.kind {
            case "ed25519":
                let privateKey = try Curve25519.Signing.PrivateKey(sshEd25519: pem, decryptionKey: decryptionKey)
                return .ed25519(username: username, privateKey: privateKey)
            case "rsa":
                let privateKey = try Insecure.RSA.PrivateKey(sshRsa: pem, decryptionKey: decryptionKey)
                return .rsa(username: username, privateKey: privateKey)
            case "ecdsa":
                // Citadel 0.9.2 无 OpenSSH 格式 ECDSA 解析器；支持 PEM（PKCS#8/SEC1）导入的 P-256
                if let privateKey = try? P256.Signing.PrivateKey(pemRepresentation: pem) {
                    return .p256(username: username, privateKey: privateKey)
                }
                throw FreeshellError.unsupported(L10n.t("credential.ecdsa.openssh"))
            default:
                throw FreeshellError.unsupported(key.kind)
            }
        default: // password
            let password = passwordOverride ?? KeychainStore.shared.string(for: passwordAccount) ?? ""
            if password.isEmpty {
                throw FreeshellError.missingCredential(L10n.t("credential.password"))
            }
            return .passwordBased(username: username, password: password)
        }
    }

    /// 生成 Ed25519 密钥对：私钥 OpenSSH 格式存 Keychain，返回公钥行与指纹。
    static func generateEd25519(comment: String) -> (privateKeyPEM: String, publicKeyLine: String, fingerprint: String) {
        let privateKey = Curve25519.Signing.PrivateKey()
        let pem = privateKey.makeSSHRepresentation(comment: comment)
        var blob = Data()
        func sshString(_ data: Data) {
            var len = UInt32(data.count).bigEndian
            withUnsafeBytes(of: &len) { blob.append(contentsOf: $0) }
            blob.append(data)
        }
        sshString(Data("ssh-ed25519".utf8))
        sshString(privateKey.publicKey.rawRepresentation)
        let line = "ssh-ed25519 \(blob.base64EncodedString()) \(comment)"
        let digest = SHA256.hash(data: blob)
        let fingerprint = "SHA256:" + Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return (pem, line, fingerprint)
    }

    static func fingerprint(ofPublicKeyLine line: String) -> String {
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return "" }
        let digest = SHA256.hash(data: blob)
        return "SHA256:" + Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    static func detectKeyKind(pem: String) -> String {
        if pem.contains("OPENSSH PRIVATE KEY") {
            // OpenSSH 格式需解码才能区分；按常见顺序尝试由调用方完成，这里只做粗判
            return "openssh"
        }
        if pem.contains("RSA PRIVATE KEY") { return "rsa" }
        if pem.contains("EC PRIVATE KEY") { return "ecdsa" }
        return "unknown"
    }
}

/// 一条已建立的 SSH 连接（Citadel 实现 SSHTransport 语义）。
final class SSHConnection {
    let client: SSHClient
    let host: HostProfile
    private var jumpConnection: SSHConnection?
    private(set) var isClosed = false

    init(client: SSHClient, host: HostProfile, jumpConnection: SSHConnection? = nil) {
        self.client = client
        self.host = host
        self.jumpConnection = jumpConnection
    }

    var isConnected: Bool { client.isConnected && !isClosed }

    func exec(_ command: String, maxResponseSize: Int = 4 * 1024 * 1024) async throws -> String {
        let buffer = try await client.executeCommand(command, maxResponseSize: maxResponseSize, mergeStreams: false)
        return String(buffer: buffer)
    }

    func close() async {
        isClosed = true
        try? await client.close()
        await jumpConnection?.close()
        jumpConnection = nil
    }
}

enum SSHConnector {
    /// 建立连接：直连 / 经 SOCKS5·HTTP 代理 / 经跳板机（可多级，递归）。
    static func connect(host: HostProfile, state: AppState,
                        passwordOverride: String? = nil,
                        visited: Set<UUID> = [],
                        skipBiometricGate: Bool = false) async throws -> SSHConnection {
        // 每主机生物识别统一拦截（自动重连由会话层显式豁免）。
        if !skipBiometricGate {
            try await BiometricGate.verify(host: host)
        }
        guard !visited.contains(host.id) else {
            throw FreeshellError.message(L10n.t("error.jump.loop"))
        }
        guard NetworkEndpointPolicy.isValidPort(host.port),
              !host.hostname.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw FreeshellError.message(L10n.t("error.proxy.invalid"))
        }
        let auth = try CredentialResolver.authMethod(host: host, state: state, passwordOverride: passwordOverride)
        let expected = state.knownHost(hostname: host.hostname, port: host.port)?.fingerprint
        let validator = HostKeyValidatorDelegate(hostname: host.hostname, port: host.port,
                                                 expectedFingerprint: expected)
        let hostKeyValidator = SSHHostKeyValidator.custom(validator)
        let algorithms = SSHAlgorithms.all

        do {
            if let jumpID = host.jumpHostID, let jumpHost = state.host(id: jumpID) {
                let jump = try await connect(host: jumpHost, state: state,
                                             visited: visited.union([host.id]))
                let channel = try await jump.client.createDirectTCPIPChannel(
                    using: SSHChannelType.DirectTCPIP(
                        targetHost: host.hostname, targetPort: host.port,
                        originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0))
                ) { _ in jump.client.eventLoop.makeSucceededFuture(()) }
                let client = try await SSHClient.connect(
                    on: channel, authenticationMethod: auth,
                    hostKeyValidator: hostKeyValidator, algorithms: algorithms)
                return SSHConnection(client: client, host: host, jumpConnection: jump)
            }

            if let proxy = host.proxy, !proxy.host.isEmpty {
                let channel = try await ProxyDialer.dial(proxy: proxy,
                                                         targetHost: host.hostname,
                                                         targetPort: host.port,
                                                         hostID: host.id)
                let client = try await SSHClient.connect(
                    on: channel, authenticationMethod: auth,
                    hostKeyValidator: hostKeyValidator, algorithms: algorithms)
                return SSHConnection(client: client, host: host)
            }

            let client = try await SSHClient.connect(
                host: host.hostname, port: host.port,
                authenticationMethod: auth, hostKeyValidator: hostKeyValidator,
                reconnect: .never, algorithms: algorithms,
                connectTimeout: .seconds(20))
            return SSHConnection(client: client, host: host)
        } catch let error as FreeshellError {
            throw error
        } catch {
            // 指纹校验失败时 Citadel 可能包装错误；用捕获信息还原为可确认的错误
            if let fingerprint = validator.capturedFingerprint,
               let publicKey = validator.capturedPublicKey {
                if validator.mismatch, let expected {
                    throw FreeshellError.hostKeyChanged(hostname: host.hostname, port: host.port,
                                                        fingerprint: fingerprint, publicKey: publicKey,
                                                        expected: expected)
                }
                if expected == nil {
                    throw FreeshellError.hostKeyUnknown(hostname: host.hostname, port: host.port,
                                                        fingerprint: fingerprint, publicKey: publicKey)
                }
            }
            throw error
        }
    }
}

/// 经 SOCKS5 / HTTP CONNECT 代理拨号，返回可交给 Citadel 的 NIO Channel。
enum ProxyDialer {
    /// 代理密码按主机隔离的 Keychain 账号（新）；
    /// 旧账号按代理 host:port 命名，不同主机共用同一代理时会串密码，
    /// 读取时回退旧账号并迁移到新账号，写入方应改用本账号。
    static func proxyPasswordAccount(hostID: UUID) -> String {
        "proxy-password-host-\(hostID.uuidString)"
    }

    private static func proxyPassword(hostID: UUID?, proxy: ProxyConfig) -> String {
        if let hostID {
            if let password = KeychainStore.shared.string(
                for: proxyPasswordAccount(hostID: hostID)) {
                return password
            }
            let legacy = KeychainStore.shared.string(
                for: "proxy-password-\(proxy.host)-\(proxy.port)")
            if let legacy, !legacy.isEmpty {
                KeychainStore.shared.set(
                    legacy, for: proxyPasswordAccount(hostID: hostID))
                return legacy
            }
            return ""
        }
        return KeychainStore.shared.string(
            for: "proxy-password-\(proxy.host)-\(proxy.port)") ?? ""
    }

    static func dial(proxy: ProxyConfig, targetHost: String, targetPort: Int,
                     hostID: UUID? = nil) async throws -> Channel {
        // 端口/主机/类型先校验：非法端口进 UInt8 移位会截断或崩溃，
        // 未知代理类型不能默默当 SOCKS5。
        guard NetworkEndpointPolicy.isValidPort(proxy.port),
              NetworkEndpointPolicy.isValidPort(targetPort),
              !proxy.host.trimmingCharacters(in: .whitespaces).isEmpty,
              proxy.host.rangeOfCharacter(
                from: .whitespacesAndNewlines) == nil,
              !targetHost.trimmingCharacters(in: .whitespaces).isEmpty,
              proxy.kind == "socks5" || proxy.kind == "http" else {
            throw FreeshellError.message(L10n.t("error.proxy.invalid"))
        }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .connectTimeout(.seconds(20))
        let channel: Channel
        do {
            channel = try await bootstrap.connect(host: proxy.host,
                                                  port: proxy.port).get()
        } catch {
            group.shutdownGracefully(queue: .global()) { _ in }
            throw error
        }
        channel.closeFuture.whenComplete { _ in
            group.shutdownGracefully(queue: .global()) { _ in }
        }
        // 握手字节流：多读的 leftover（与代理应答同包到达的 SSH
        // banner）保留并在 Citadel 装好 SSH handler 后重放进 pipeline，
        // 不再丢弃；握手整体 20 秒超时，防代理假死挂住连接。
        let stream = ProxyByteStream()
        do {
            try await channel.pipeline.addHandler(stream).get()
            stream.armTimeout(on: channel, seconds: 20)
            if proxy.kind == "http" {
                try await httpConnect(channel: channel, stream: stream,
                                      proxy: proxy, targetHost: targetHost,
                                      targetPort: targetPort, hostID: hostID)
            } else {
                try await socks5Connect(channel: channel, stream: stream,
                                        proxy: proxy, targetHost: targetHost,
                                        targetPort: targetPort, hostID: hostID)
            }
        } catch {
            try? await channel.close()
            throw error
        }
        stream.releaseLeftover(on: channel)
        return channel
    }

    /// 代理握手字节流 handler：缓冲全部入站字节供 readExactly 消费，
    /// 握手后把 leftover 按序重放给下游 SSH handler 再自移除。
    private final class ProxyByteStream: ChannelInboundHandler,
                                         RemovableChannelHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        private var buffer: [UInt8] = []
        private var waiter: (count: Int, promise: EventLoopPromise<[UInt8]>)?
        private var failure: Error?
        private var passthrough = false
        private var replayed = false
        private var context: ChannelHandlerContext?
        private var timeoutTask: Scheduled<Void>?
        private var replayDeadline: Date?

        func handlerAdded(context: ChannelHandlerContext) {
            self.context = context
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            self.context = context
            if replayed {
                context.fireChannelRead(data)
                return
            }
            var buf = unwrapInboundIn(data)
            if let bytes = buf.readBytes(length: buf.readableBytes) {
                buffer.append(contentsOf: bytes)
            }
            if passthrough {
                scheduleReplay()
            } else {
                fulfillWaiter()
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            fail(FreeshellError.message(L10n.t("error.proxy.closed")))
            context.fireChannelInactive()
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            fail(error)
            if replayed { context.fireErrorCaught(error) }
        }

        private func fail(_ error: Error) {
            if failure == nil { failure = error }
            if let waiter {
                self.waiter = nil
                waiter.promise.fail(error)
            }
        }

        private func fulfillWaiter() {
            guard let waiter, buffer.count >= waiter.count else { return }
            self.waiter = nil
            let bytes = Array(buffer.prefix(waiter.count))
            buffer.removeFirst(waiter.count)
            waiter.promise.succeed(bytes)
        }

        func readExactly(on channel: Channel, count: Int) async throws -> [UInt8] {
            if count == 0 { return [] }
            let promise = channel.eventLoop.makePromise(of: [UInt8].self)
            channel.eventLoop.execute { [self] in
                if let failure {
                    promise.fail(failure)
                } else if buffer.count >= count {
                    let bytes = Array(buffer.prefix(count))
                    buffer.removeFirst(count)
                    promise.succeed(bytes)
                } else if waiter != nil {
                    promise.fail(FreeshellError.message(
                        L10n.t("error.proxy.closed")))
                } else {
                    waiter = (count, promise)
                }
            }
            return try await promise.futureResult.get()
        }

        func armTimeout(on channel: Channel, seconds: Int64) {
            channel.eventLoop.execute { [self] in
                timeoutTask = channel.eventLoop.scheduleTask(
                    in: .seconds(seconds)) { [self] in
                    guard !passthrough else { return }
                    fail(FreeshellError.message(L10n.t("error.proxy.timeout")))
                    channel.close(promise: nil)
                }
            }
        }

        /// 握手完成：等 Citadel 把 NIOSSHHandler 装进 pipeline 后，
        /// 把 leftover 重放给它并移除自身；等待期间新到字节继续
        /// 按序缓冲，不丢不乱序。超时则直接重放（连接自会失败）。
        func releaseLeftover(on channel: Channel) {
            channel.eventLoop.execute { [self] in
                passthrough = true
                timeoutTask?.cancel()
                timeoutTask = nil
                replayDeadline = Date().addingTimeInterval(25)
                scheduleReplay()
            }
        }

        private func scheduleReplay() {
            guard passthrough, !replayed, let context else { return }
            let channel = context.channel
            channel.pipeline.context(handlerType: NIOSSHHandler.self)
                .whenComplete { [self] result in
                    switch result {
                    case .success:
                        replay()
                    case .failure:
                        if let replayDeadline, Date() > replayDeadline {
                            replay()
                        } else {
                            channel.eventLoop.scheduleTask(
                                in: .milliseconds(10)) { [self] in
                                scheduleReplay()
                            }
                        }
                    }
                }
        }

        private func replay() {
            guard !replayed, let context else { return }
            replayed = true
            if !buffer.isEmpty {
                var buf = context.channel.allocator
                    .buffer(capacity: buffer.count)
                buf.writeBytes(buffer)
                buffer.removeAll()
                context.fireChannelRead(wrapInboundIn(buf))
            }
            _ = context.pipeline.removeHandler(self)
        }
    }

    private static func write(_ channel: Channel, _ bytes: [UInt8]) async throws {
        var buffer = channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        try await channel.writeAndFlush(buffer).get()
    }

    private static func socks5Connect(channel: Channel, stream: ProxyByteStream,
                                      proxy: ProxyConfig,
                                      targetHost: String, targetPort: Int,
                                      hostID: UUID?) async throws {
        let username = proxy.username
        let password = proxyPassword(hostID: hostID, proxy: proxy)
        guard NetworkEndpointPolicy.socks5FieldFits(username),
              NetworkEndpointPolicy.socks5FieldFits(password),
              NetworkEndpointPolicy.socks5FieldFits(targetHost) else {
            throw FreeshellError.message(L10n.t("error.proxy.invalid"))
        }
        let methods: [UInt8] = username.isEmpty ? [0x00] : [0x00, 0x02]
        try await write(channel, [0x05, UInt8(methods.count)] + methods)
        let greeting = try await stream.readExactly(on: channel, count: 2)
        guard greeting[0] == 0x05, greeting[1] != 0xFF else {
            throw FreeshellError.message(L10n.t("error.proxy.socks5"))
        }
        if greeting[1] == 0x02 {
            guard !username.isEmpty else {
                throw FreeshellError.message(L10n.t("error.proxy.auth"))
            }
            let user = Array(username.utf8), pass = Array(password.utf8)
            try await write(channel, [0x01, UInt8(user.count)] + user
                            + [UInt8(pass.count)] + pass)
            let auth = try await stream.readExactly(on: channel, count: 2)
            guard auth[0] == 0x01, auth[1] == 0x00 else {
                throw FreeshellError.message(L10n.t("error.proxy.auth"))
            }
        } else if greeting[1] != 0x00 {
            throw FreeshellError.message(L10n.t("error.proxy.socks5"))
        }
        var request: [UInt8] = [0x05, 0x01, 0x00]
        if let ipv4 = IPv4Address(targetHost) {
            request += [0x01] + Array(ipv4.rawValue)
        } else if let ipv6 = IPv6Address(targetHost) {
            request += [0x04] + Array(ipv6.rawValue)
        } else {
            let hostBytes = Array(targetHost.utf8)
            request += [0x03, UInt8(hostBytes.count)] + hostBytes
        }
        request += [UInt8(targetPort >> 8), UInt8(targetPort & 0xff)]
        try await write(channel, request)
        let head = try await stream.readExactly(on: channel, count: 4)
        guard head[0] == 0x05, head[1] == 0x00, head[2] == 0x00 else {
            throw FreeshellError.message(L10n.t("error.proxy.socks5"))
        }
        switch head[3] {
        case 0x01: _ = try await stream.readExactly(on: channel, count: 6)
        case 0x03:
            let len = try await stream.readExactly(on: channel, count: 1)
            _ = try await stream.readExactly(on: channel,
                                             count: Int(len[0]) + 2)
        case 0x04: _ = try await stream.readExactly(on: channel, count: 18)
        default: throw FreeshellError.message(L10n.t("error.proxy.socks5"))
        }
    }

    private static func httpConnect(channel: Channel, stream: ProxyByteStream,
                                    proxy: ProxyConfig,
                                    targetHost: String, targetPort: Int,
                                    hostID: UUID?) async throws {
        guard let authority = NetworkEndpointPolicy.httpAuthority(
            host: targetHost, port: targetPort) else {
            throw FreeshellError.message(L10n.t("error.proxy.invalid"))
        }
        let password = proxyPassword(hostID: hostID, proxy: proxy)
        guard NetworkEndpointPolicy.headerValueIsSafe(proxy.username),
              NetworkEndpointPolicy.headerValueIsSafe(password) else {
            throw FreeshellError.message(L10n.t("error.proxy.invalid"))
        }
        var request = "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n"
        if !proxy.username.isEmpty {
            let token = Data("\(proxy.username):\(password)".utf8)
                .base64EncodedString()
            request += "Proxy-Authorization: Basic \(token)\r\n"
        }
        request += "\r\n"
        try await write(channel, Array(request.utf8))
        // 读到 \r\n\r\n 为止；多读字节留在 stream 缓冲作 leftover。
        var received: [UInt8] = []
        while received.count < 8192 {
            let chunk = try await stream.readExactly(on: channel, count: 1)
            received.append(contentsOf: chunk)
            if received.count >= 4,
               Array(received.suffix(4)) == [13, 10, 13, 10] { break }
        }
        let text = String(bytes: received, encoding: .utf8) ?? ""
        let statusLine = text.split(separator: "\r\n").first.map(String.init) ?? ""
        let statusCode = statusLine.split(separator: " ")
            .dropFirst().first.map(String.init)
        guard statusCode == "200" else {
            throw FreeshellError.message(L10n.t("error.proxy.http"))
        }
    }
}
