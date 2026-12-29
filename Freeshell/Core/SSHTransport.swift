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
                                                         targetPort: host.port)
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
    static func dial(proxy: ProxyConfig, targetHost: String, targetPort: Int) async throws -> Channel {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .connectTimeout(.seconds(20))
        let channel = try await bootstrap.connect(host: proxy.host, port: proxy.port).get()
        do {
            if proxy.kind == "http" {
                try await httpConnect(channel: channel, proxy: proxy, targetHost: targetHost, targetPort: targetPort)
            } else {
                try await socks5Connect(channel: channel, proxy: proxy, targetHost: targetHost, targetPort: targetPort)
            }
        } catch {
            try? await channel.close()
            throw error
        }
        return channel
    }

    private static func readExactly(_ channel: Channel, count: Int) async throws -> [UInt8] {
        // 用一次性 handler 收集字节；代理握手阶段数据量小
        let promise = channel.eventLoop.makePromise(of: [UInt8].self)
        let handler = ByteCollector(count: count, promise: promise)
        try await channel.pipeline.addHandler(handler).get()
        defer { _ = channel.pipeline.removeHandler(handler) }
        return try await promise.futureResult.get()
    }

    private final class ByteCollector: ChannelInboundHandler, RemovableChannelHandler {
        typealias InboundIn = ByteBuffer
        private var buffer: [UInt8] = []
        private let count: Int
        private let promise: EventLoopPromise<[UInt8]>
        private var done = false
        init(count: Int, promise: EventLoopPromise<[UInt8]>) {
            self.count = count
            self.promise = promise
        }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buf = unwrapInboundIn(data)
            if let bytes = buf.readBytes(length: buf.readableBytes) {
                buffer.append(contentsOf: bytes)
            }
            if buffer.count >= count, !done {
                done = true
                promise.succeed(Array(buffer.prefix(count)))
                // 多读的字节属于 SSH 流量，理论上代理握手后服务器不会先说话；丢弃多余部分
            }
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) {
            if !done { done = true; promise.fail(error) }
        }
        func channelInactive(context: ChannelHandlerContext) {
            if !done {
                done = true
                promise.fail(FreeshellError.message(L10n.t("error.proxy.closed")))
            }
            context.fireChannelInactive()
        }
    }

    private static func write(_ channel: Channel, _ bytes: [UInt8]) async throws {
        var buffer = channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        try await channel.writeAndFlush(buffer).get()
    }

    private static func socks5Connect(channel: Channel, proxy: ProxyConfig,
                                      targetHost: String, targetPort: Int) async throws {
        let username = proxy.username
        let password = KeychainStore.shared.string(for: "proxy-password-\(proxy.host)-\(proxy.port)") ?? ""
        let methods: [UInt8] = username.isEmpty ? [0x00] : [0x00, 0x02]
        try await write(channel, [0x05, UInt8(methods.count)] + methods)
        let greeting = try await readExactly(channel, count: 2)
        guard greeting[0] == 0x05 else { throw FreeshellError.message(L10n.t("error.proxy.socks5")) }
        if greeting[1] == 0x02 {
            let user = Array(username.utf8), pass = Array(password.utf8)
            try await write(channel, [0x01, UInt8(user.count)] + user + [UInt8(pass.count)] + pass)
            let auth = try await readExactly(channel, count: 2)
            guard auth[1] == 0x00 else { throw FreeshellError.message(L10n.t("error.proxy.auth")) }
        } else if greeting[1] != 0x00 {
            throw FreeshellError.message(L10n.t("error.proxy.socks5"))
        }
        var request: [UInt8] = [0x05, 0x01, 0x00]
        if let ipv4 = IPv4Address(targetHost) {
            request += [0x01] + Array(ipv4.rawValue)
        } else {
            let hostBytes = Array(targetHost.utf8)
            request += [0x03, UInt8(hostBytes.count)] + hostBytes
        }
        request += [UInt8(targetPort >> 8), UInt8(targetPort & 0xff)]
        try await write(channel, request)
        let head = try await readExactly(channel, count: 4)
        guard head[0] == 0x05, head[1] == 0x00 else {
            throw FreeshellError.message(L10n.t("error.proxy.socks5"))
        }
        switch head[3] {
        case 0x01: _ = try await readExactly(channel, count: 6)
        case 0x03:
            let len = try await readExactly(channel, count: 1)
            _ = try await readExactly(channel, count: Int(len[0]) + 2)
        case 0x04: _ = try await readExactly(channel, count: 18)
        default: throw FreeshellError.message(L10n.t("error.proxy.socks5"))
        }
    }

    private static func httpConnect(channel: Channel, proxy: ProxyConfig,
                                    targetHost: String, targetPort: Int) async throws {
        var request = "CONNECT \(targetHost):\(targetPort) HTTP/1.1\r\nHost: \(targetHost):\(targetPort)\r\n"
        if !proxy.username.isEmpty {
            let password = KeychainStore.shared.string(for: "proxy-password-\(proxy.host)-\(proxy.port)") ?? ""
            let token = Data("\(proxy.username):\(password)".utf8).base64EncodedString()
            request += "Proxy-Authorization: Basic \(token)\r\n"
        }
        request += "\r\n"
        try await write(channel, Array(request.utf8))
        // 读到 \r\n\r\n 为止
        var received: [UInt8] = []
        while received.count < 8192 {
            let chunk = try await readExactly(channel, count: 1)
            received.append(contentsOf: chunk)
            if received.count >= 4, Array(received.suffix(4)) == [13, 10, 13, 10] { break }
        }
        let text = String(bytes: received, encoding: .utf8) ?? ""
        guard text.contains(" 200") else {
            throw FreeshellError.message(L10n.t("error.proxy.http"))
        }
    }
}
