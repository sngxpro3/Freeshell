import Foundation
import CommonCrypto
import Security

// MARK: - 错误类型
// 面向用户的文案不硬编码在 Kit 里：每个错误给出 localizationKey，
// 主 App 用自己的 Localizable.strings（简体中文 + English）映射；
// errorDescription 仅作英文兜底，方便日志与调试（不含任何秘密）。

/// FreeshellKit 统一错误。
public enum FreeshellKitError: Error, Equatable {
    /// 文件读写失败。关联值为文件名（不含完整路径，避免泄密）。
    case ioFailure(file: String)
    /// JSON 损坏且备份也不可用。
    case corruptedData(file: String)
    /// 加密导出数据格式不对（魔数/长度不符）。
    case cryptoInvalidFormat
    /// 加密导出数据版本不支持。
    case cryptoUnsupportedVersion(Int)
    /// 解密校验失败（密码错误或数据被篡改）。
    case cryptoAuthenticationFailed
    /// 密码为空，拒绝加密。
    case cryptoEmptyPassword
    /// 随机数生成失败。
    case cryptoRandomFailure
    /// App Group 容器不可用（未配置 entitlement 时）。
    case appGroupUnavailable
    /// 该传输方式尚未实现（如 Mosh 预留）。
    case transportNotImplemented(String)

    /// 本地化键，主 App 侧提供中英文案。
    public var localizationKey: String {
        switch self {
        case .ioFailure: return "error.io_failure"
        case .corruptedData: return "error.corrupted_data"
        case .cryptoInvalidFormat: return "error.crypto_invalid_format"
        case .cryptoUnsupportedVersion: return "error.crypto_unsupported_version"
        case .cryptoAuthenticationFailed: return "error.crypto_authentication_failed"
        case .cryptoEmptyPassword: return "error.crypto_empty_password"
        case .cryptoRandomFailure: return "error.crypto_random_failure"
        case .appGroupUnavailable: return "error.app_group_unavailable"
        case .transportNotImplemented: return "error.transport_not_implemented"
        }
    }
}

extension FreeshellKitError: LocalizedError {
    /// 英文兜底描述；正式 UI 请按 localizationKey 取本地化文案。
    public var errorDescription: String? {
        switch self {
        case .ioFailure(let file): return "Could not read or write \(file)."
        case .corruptedData(let file): return "\(file) is corrupted and no usable backup was found."
        case .cryptoInvalidFormat: return "This file is not a valid Freeshell encrypted export."
        case .cryptoUnsupportedVersion(let v): return "Unsupported export version \(v). Please update Freeshell."
        case .cryptoAuthenticationFailed: return "Decryption failed. Check the password or file integrity."
        case .cryptoEmptyPassword: return "Password must not be empty."
        case .cryptoRandomFailure: return "Secure random generation failed."
        case .appGroupUnavailable: return "App Group container is unavailable."
        case .transportNotImplemented(let kind): return "Transport \(kind) is not implemented yet."
        }
    }
}

// MARK: - 存储协议

/// 主机/身份/密钥元数据/片段/已知主机的持久化。文件实现见 FileHostStore。
/// 同步抛错接口；主 App 在 ObservableObject 里直接调用即可，量小无需异步。
public protocol HostStore: AnyObject {
    func loadHosts() throws -> [HostProfile]
    func saveHosts(_ hosts: [HostProfile]) throws
    func loadIdentities() throws -> [IdentityProfile]
    func saveIdentities(_ identities: [IdentityProfile]) throws
    func loadKeys() throws -> [KeyProfile]
    func saveKeys(_ keys: [KeyProfile]) throws
    func loadSnippets() throws -> [Snippet]
    func saveSnippets(_ snippets: [Snippet]) throws
    func loadKnownHosts() throws -> [KnownHost]
    func saveKnownHosts(_ knownHosts: [KnownHost]) throws
}

extension HostStore {
    /// 一次性读出全部数据（导出/同步用）。
    public func loadPayload() throws -> SyncPayload {
        SyncPayload(hosts: try loadHosts(),
                    identities: try loadIdentities(),
                    keys: try loadKeys(),
                    snippets: try loadSnippets(),
                    knownHosts: try loadKnownHosts())
    }

    /// 一次性写回全部数据（导入/同步用，整包覆盖）。
    public func savePayload(_ payload: SyncPayload) throws {
        try saveHosts(payload.hosts)
        try saveIdentities(payload.identities)
        try saveKeys(payload.keys)
        try saveSnippets(payload.snippets)
        try saveKnownHosts(payload.knownHosts)
    }
}

/// 秘密存储（主 App 用 Keychain 实现）。密码/私钥只经此协议进出，永不落 JSON、永不打日志。
public protocol CredentialStore: AnyObject {
    func savePassword(_ password: String, forHost hostID: UUID) throws
    func password(forHost hostID: UUID) throws -> String?
    func deletePassword(forHost hostID: UUID) throws

    func savePassword(_ password: String, forIdentity identityID: UUID) throws
    func password(forIdentity identityID: UUID) throws -> String?
    func deletePassword(forIdentity identityID: UUID) throws

    /// 保存私钥本体（OpenSSH/PEM 原始字节）与可选口令。
    func savePrivateKey(_ keyData: Data, passphrase: String?, forKey keyID: UUID) throws
    func privateKey(forKey keyID: UUID) throws -> (keyData: Data, passphrase: String?)?
    func deletePrivateKey(forKey keyID: UUID) throws

    /// 代理密码（按主机保存）。
    func saveProxyPassword(_ password: String, forHost hostID: UUID) throws
    func proxyPassword(forHost hostID: UUID) throws -> String?
    func deleteProxyPassword(forHost hostID: UUID) throws
}

/// 监控采样提供者。主 App 实现：在目标主机 exec 采样脚本（MonitorParser.sampleScript），
/// 把输出交给 MonitorParser.parse(_:previous:) 得到快照。
public protocol MonitorProvider: AnyObject {
    /// previous 为上次快照，用于算网络速率；首次传 nil。
    func snapshot(for host: HostProfile, previous: MonitorSnapshot?) async throws -> MonitorSnapshot
}

/// 同步提供者（iCloud / WebDAV 等，主 App 实现）。只同步 SyncPayload，不含秘密。
public protocol SyncProvider: AnyObject {
    /// 提供者标识，如 "icloud" / "webdav"。
    var providerID: String { get }
    var isAvailable: Bool { get }
    func push(_ payload: SyncPayload) async throws
    /// 远端无数据时返回 nil。
    func pull() async throws -> SyncPayload?
}

/// 片段变量引擎：提取 {{变量}} 并替换。默认实现见 DefaultSnippetEngine。
public protocol SnippetEngine {
    /// 按出现顺序提取去重后的变量名。
    func variables(in command: String) -> [String]
    /// 用 values 替换占位符；缺值的占位符原样保留。
    func render(_ command: String, values: [String: String]) -> String
}

extension SnippetEngine {
    public func render(snippet: Snippet, values: [String: String]) -> String {
        render(snippet.command, values: values)
    }

    /// 尚未填值的变量名。
    public func unresolvedVariables(in command: String, values: [String: String]) -> [String] {
        variables(in: command).filter { values[$0] == nil }
    }
}

// MARK: - SSH 传输抽象

/// 传输类型。mosh 仅预留枚举与协议位置，首版不做实现、不做假 UI。
public enum TransportKind: String, Codable, Equatable, CaseIterable {
    case ssh
    /// 预留：Mosh 传输，尚未实现。
    case mosh
}

/// 连接时用的认证材料（内存中短暂存在，不持久化、不打日志）。
public enum SSHAuthMethod {
    case password(String)
    /// 私钥原始字节 + 可选口令。
    case privateKey(Data, passphrase: String?)
    /// 无认证（极少数内网场景）。
    case none
}

/// 待确认的主机公钥（TOFU 校验回调入参）。
public struct HostKeyCandidate: Equatable {
    public var hostname: String
    public var port: Int
    /// SHA256 指纹。
    public var fingerprint: String
    public var publicKeyData: Data
    /// 是否与已存 KnownHost 不一致（疑似中间人，UI 必须强警告）。
    public var isMismatch: Bool

    public init(hostname: String, port: Int, fingerprint: String, publicKeyData: Data, isMismatch: Bool = false) {
        self.hostname = hostname
        self.port = port
        self.fingerprint = fingerprint
        self.publicKeyData = publicKeyData
        self.isMismatch = isMismatch
    }
}

/// 跳板机连接参数（单级；多级跳板由主 App 链式组合）。
public struct SSHJumpConfig {
    public var hostname: String
    public var port: Int
    public var username: String
    public var auth: SSHAuthMethod

    public init(hostname: String, port: Int = 22, username: String, auth: SSHAuthMethod) {
        self.hostname = hostname
        self.port = port
        self.username = username
        self.auth = auth
    }
}

/// 一次连接的全部参数。主 App 由 HostProfile + CredentialStore 组装。
public struct SSHConnectionConfig {
    public var hostname: String
    public var port: Int
    public var username: String
    public var auth: SSHAuthMethod
    public var jump: SSHJumpConfig?
    public var proxy: ProxyConfig?
    /// 代理密码（内存短暂存在）。
    public var proxyPassword: String?
    public var connectTimeout: TimeInterval
    /// 主机公钥校验回调：返回 true 才继续连接。nil 表示实现方按 KnownHost 自动判定。
    public var hostKeyVerifier: ((HostKeyCandidate) async -> Bool)?

    public init(hostname: String,
                port: Int = 22,
                username: String,
                auth: SSHAuthMethod,
                jump: SSHJumpConfig? = nil,
                proxy: ProxyConfig? = nil,
                proxyPassword: String? = nil,
                connectTimeout: TimeInterval = 15,
                hostKeyVerifier: ((HostKeyCandidate) async -> Bool)? = nil) {
        self.hostname = hostname
        self.port = port
        self.username = username
        self.auth = auth
        self.jump = jump
        self.proxy = proxy
        self.proxyPassword = proxyPassword
        self.connectTimeout = connectTimeout
        self.hostKeyVerifier = hostKeyVerifier
    }
}

/// 终端会话（PTY）。输出经 onOutput 回调推送（兼容 iOS 14，不依赖 AsyncStream）。
public protocol TerminalSession: AnyObject {
    var id: UUID { get }
    var isConnected: Bool { get }
    /// 远端输出回调，在实现方决定的队列上调用，UI 侧自行切主线程。
    var onOutput: ((Data) -> Void)? { get set }
    /// 会话结束回调，参数为可选错误。
    var onClose: ((Error?) -> Void)? { get set }
    func send(_ data: Data) async throws
    func send(text: String) async throws
    func resize(cols: Int, rows: Int) async throws
    func close() async
}

extension TerminalSession {
    public func send(text: String) async throws {
        try await send(Data(text.utf8))
    }
}

/// exec 通道结果。
public struct ExecResult: Equatable {
    public var exitCode: Int32?
    public var stdout: Data
    public var stderr: Data

    public init(exitCode: Int32? = nil, stdout: Data = Data(), stderr: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

/// SFTP 文件条目。
public struct SFTPFileEntry: Identifiable, Equatable {
    public var name: String
    public var path: String
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var size: UInt64
    public var modifiedAt: Date?
    /// 八进制权限串，如 "755"，未知为 nil。
    public var permissions: String?

    public var id: String { path }

    public init(name: String, path: String, isDirectory: Bool = false, isSymlink: Bool = false,
                size: UInt64 = 0, modifiedAt: Date? = nil, permissions: String? = nil) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.modifiedAt = modifiedAt
        self.permissions = permissions
    }
}

/// SFTP 客户端抽象。progress 回调参数为 0...1。
public protocol SFTPClient: AnyObject {
    func listDirectory(at path: String) async throws -> [SFTPFileEntry]
    func stat(at path: String) async throws -> SFTPFileEntry
    func download(at path: String, progress: ((Double) -> Void)?) async throws -> Data
    func upload(_ data: Data, to path: String, progress: ((Double) -> Void)?) async throws
    func remove(at path: String) async throws
    func rename(from sourcePath: String, to destinationPath: String) async throws
    func createDirectory(at path: String) async throws
    func close() async
}

/// 已建立的 SSH 连接：可开终端、exec、SFTP。
public protocol SSHSession: AnyObject {
    var id: UUID { get }
    var isConnected: Bool { get }
    func openTerminal(cols: Int, rows: Int, term: String) async throws -> TerminalSession
    func exec(_ command: String) async throws -> ExecResult
    func openSFTP() async throws -> SFTPClient
    func disconnect() async
}

/// SSH 传输工厂。主 App 用 Citadel 实现；Mosh 将来另加实现并以 TransportKind.mosh 区分。
public protocol SSHTransport: AnyObject {
    var kind: TransportKind { get }
    func connect(_ config: SSHConnectionConfig) async throws -> SSHSession
}

/// 端口转发服务。主 App 在已连接的 SSHSession 之上实现 local/remote/dynamic。
public protocol ForwardingService: AnyObject {
    var activeRuleIDs: [UUID] { get }
    func start(_ rule: ForwardRule, session: SSHSession) async throws
    func stop(ruleID: UUID) async
    func stopAll() async
}

// MARK: - 安全 / 同步 / 监控纯策略（可单测，不依赖 UI）

/// 版本比较：营销版本优先，同版本再比 build 号（数字）。
/// 候选可带 v 前缀与 +build 后缀（如 v1.0.8+9）；无法解析的段按 0。
public enum VersionComparison {
    public static func isNewer(candidate: String, than current: String,
                               candidateBuild: String? = nil,
                               currentBuild: String? = nil) -> Bool {
        let a = parse(candidate), b = parse(current)
        for i in 0..<max(a.parts.count, b.parts.count) {
            let x = i < a.parts.count ? a.parts[i] : 0
            let y = i < b.parts.count ? b.parts[i] : 0
            if x != y { return x > y }
        }
        let ab = candidateBuild.flatMap { Int($0) } ?? a.build ?? 0
        let bb = currentBuild.flatMap { Int($0) } ?? b.build ?? 0
        return ab > bb
    }
    private static func parse(_ raw: String) -> (parts: [Int], build: Int?) {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        var build: Int?
        if let plus = text.firstIndex(of: "+") {
            build = Int(text[text.index(after: plus)...])
            text = String(text[..<plus])
        }
        if let dash = text.firstIndex(of: "-") { text = String(text[..<dash]) }
        let parts = text.split(separator: ".").map { Int($0.filter { $0.isNumber }) ?? 0 }
        return (parts.isEmpty ? [0] : parts, build)
    }
}

/// 小组件/监控新鲜度：online 只是上次采样结论，过期必须显示离线/未知，
/// 不能因 generatedAt 被其他主机刷新而永久在线。
public enum WidgetFreshness {
    public static let onlineStaleAfter: TimeInterval = 10 * 60
    public static func isFresh(updatedAt: Date, now: Date = Date(),
                               staleAfter: TimeInterval = onlineStaleAfter) -> Bool {
        let age = now.timeIntervalSince(updatedAt)
        return age >= -60 && age <= staleAfter
    }
    public static func effectiveOnline(_ host: WidgetHostSnapshot, now: Date = Date()) -> Bool {
        host.online && isFresh(updatedAt: host.updatedAt, now: now)
    }
}

public extension WidgetHostSnapshot {
    func effectiveOnline(now: Date = Date()) -> Bool {
        WidgetFreshness.effectiveOnline(self, now: now)
    }
    func isStale(now: Date = Date()) -> Bool {
        !WidgetFreshness.isFresh(updatedAt: updatedAt, now: now)
    }
}

/// 待执行动作过期策略（小组件/快捷指令 -> 主 App）。
public enum PendingActionPolicy {
    public static let maxAge: TimeInterval = 10 * 60
    public static func isExpired(createdAt: Date, now: Date = Date(),
                                 maxAge: TimeInterval = maxAge) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        return age < -60 || age > maxAge
    }
}

/// 诊断脱敏：原始错误/banner/路径不得进入可分享报告。
public enum DiagnosticRedactor {
    public static func redact(_ text: String, secrets: [String] = []) -> String {
        var out = text
        for secret in secrets where secret.count >= 4 {
            out = out.replacingOccurrences(of: secret, with: "<redacted>")
        }
        let patterns: [(String, String)] = [
            (#"(?i)(password|passwd|passphrase|token|secret|authorization)\s*[:=]\s*\S+"#, "$1=<redacted>"),
            (#"(?i)basic\s+[A-Za-z0-9+/=]{8,}"#, "Basic <redacted>"),
            (#"SHA256:[A-Za-z0-9+/=]{16,}"#, "SHA256:<redacted>"),
            (#"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b"#, "<ip>"),
            (#"\b[0-9a-fA-F]{0,4}(?::[0-9a-fA-F]{0,4}){2,7}\b"#, "<ip>"),
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "<email>"),
            (#"\b[A-Za-z0-9_-]+@[A-Za-z0-9.-]+(?::\d+)?\b"#, "<user@host>"),
            (#"https?://[^\s]+"#, "<url>"),
            (#"/(?:Users|home|var|private|tmp)/[^\s:]+"#, "<path>"),
            (#"\b[A-Za-z0-9+/]{40,}={0,2}\b"#, "<redacted>"),
        ]
        for (pattern, replacement) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            out = regex.stringByReplacingMatches(
                in: out, range: NSRange(out.startIndex..., in: out),
                withTemplate: replacement)
        }
        return String(out.prefix(500))
    }
}

/// 导入清洗：不可信来源（二维码/ssh_config/片段包外的主机包）剥离可执行
/// 与悬空引用；加密备份保留功能字段但仍做范围钳制与白名单校验。
public enum ImportValidation {
    public static let maxHosts = 2000
    public static let maxIdentities = 500
    public static let maxKeys = 500
    public static let maxSnippets = 2000
    public static let maxKnownHosts = 5000
    public static let maxForwardsPerHost = 100

    private static func clamp(_ text: String, _ limit: Int) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
    }
    private static func validPort(_ port: Int, fallback: Int) -> Int {
        (1...65535).contains(port) ? port : fallback
    }

    /// stripExecutable=true 时清掉启动命令/tmux/转发/跳板/身份/密钥引用与代理用户名，
    /// 认证回退密码（凭据由接收方自行填写）。
    public static func sanitizedHost(_ host: HostProfile,
                                     stripExecutable: Bool) -> HostProfile {
        var h = host
        h.name = clamp(h.name, 200)
        h.hostname = clamp(h.hostname, 255)
        h.port = validPort(h.port, fallback: 22)
        h.username = clamp(h.username, 128)
        h.group = clamp(h.group, 100)
        h.tags = Array(h.tags.prefix(50).map { clamp($0, 50) }.filter { !$0.isEmpty })
        h.themeID = clamp(h.themeID, 100)
        h.defaultDirectory = clamp(h.defaultDirectory, 1024)
        h.fontSize = h.fontSize.isFinite ? min(max(h.fontSize, 0), 72) : 0
        if !AuthKind.allCases.map({ $0.rawValue }).contains(h.authKind) {
            h.authKind = AuthKind.password.rawValue
        }
        if var proxy = h.proxy {
            if !ProxyKind.allCases.map({ $0.rawValue }).contains(proxy.kind) {
                proxy.kind = ProxyKind.socks5.rawValue
            }
            proxy.host = clamp(proxy.host, 255)
            proxy.port = validPort(proxy.port, fallback: 1080)
            proxy.username = clamp(proxy.username, 128)
            h.proxy = proxy.host.isEmpty ? nil : proxy
        }
        h.forwards = Array(h.forwards.prefix(maxForwardsPerHost)).map { rule in
            var r = rule
            if !ForwardKind.allCases.map({ $0.rawValue }).contains(r.kind) {
                r.kind = ForwardKind.local.rawValue
            }
            r.bindHost = clamp(r.bindHost, 255)
            r.bindPort = validPort(r.bindPort, fallback: 0)
            r.targetHost = clamp(r.targetHost, 255)
            r.targetPort = validPort(r.targetPort, fallback: 0)
            return r
        }
        if stripExecutable {
            h.startupCommand = ""
            h.tmuxSession = ""
            h.defaultDirectory = ""
            h.forwards = []
            h.jumpHostID = nil
            h.identityID = nil
            h.keyID = nil
            h.authKind = AuthKind.password.rawValue
            h.proxy?.username = ""
            h.lastConnectedAt = nil
        } else {
            h.startupCommand = String(h.startupCommand.prefix(4096))
            h.tmuxSession = clamp(h.tmuxSession, 128)
        }
        if h.jumpHostID == h.id { h.jumpHostID = nil }
        return h
    }

    public static func sanitizedIdentity(_ identity: IdentityProfile) -> IdentityProfile {
        var i = identity
        i.name = clamp(i.name, 200)
        i.username = clamp(i.username, 128)
        if i.authKind != AuthKind.key.rawValue { i.authKind = AuthKind.password.rawValue }
        if i.authKind == AuthKind.password.rawValue { i.keyID = nil }
        return i
    }

    public static func sanitizedKey(_ key: KeyProfile) -> KeyProfile {
        var k = key
        k.name = clamp(k.name, 200)
        if !KeyKind.allCases.map({ $0.rawValue }).contains(k.kind) {
            k.kind = KeyKind.ed25519.rawValue
        }
        k.publicKey = String(k.publicKey.prefix(8192))
        k.fingerprint = clamp(k.fingerprint, 200)
        return k
    }

    public static func sanitizedSnippet(_ snippet: Snippet) -> Snippet {
        var s = snippet
        s.name = clamp(s.name, 200)
        s.command = String(s.command.prefix(8192))
        s.group = clamp(s.group, 100)
        s.detail = clamp(s.detail, 500)
        s.variables = Array(s.variables.prefix(50).map { clamp($0, 64) })
        return s
    }

    /// secrets 账户白名单：只允许包内实体对应的已知前缀，
    /// 绝不允许覆盖 PIN / WebDAV 密码等其他 Keychain 账户。
    public static func isAllowedSecretAccount(_ account: String,
                                              hostIDs: Set<UUID>,
                                              identityIDs: Set<UUID>,
                                              keyIDs: Set<UUID>,
                                              proxyEndpoints: Set<String>) -> Bool {
        func uuidSuffix(_ prefix: String) -> UUID? {
            guard account.hasPrefix(prefix) else { return nil }
            return UUID(uuidString: String(account.dropFirst(prefix.count)))
        }
        if let id = uuidSuffix("host-password-") { return hostIDs.contains(id) }
        if let id = uuidSuffix("identity-password-") { return identityIDs.contains(id) }
        if let id = uuidSuffix("private-key-") { return keyIDs.contains(id) }
        if let id = uuidSuffix("key-passphrase-") { return keyIDs.contains(id) }
        if account.hasPrefix("proxy-password-") {
            return proxyEndpoints.contains(String(account.dropFirst("proxy-password-".count)))
        }
        return false
    }
}

/// PIN 慢 KDF：PBKDF2-HMAC-SHA256 + 随机盐，记录格式 v2$迭代$盐$哈希。
/// 旧版裸 SHA256 base64 记录仍可校验（校验成功后由调用方迁移重写）。
public enum PinKDF {
    public static let iterations = 210_000
    public static func makeRecord(pin: String, iterations: Int = iterations) -> String? {
        var salt = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess,
              let hash = derive(pin: pin, salt: Data(salt), iterations: iterations)
        else { return nil }
        return "v2$\(iterations)$\(Data(salt).base64EncodedString())$\(hash.base64EncodedString())"
    }
    public static func isLegacyRecord(_ record: String) -> Bool {
        !record.hasPrefix("v2$")
    }
    public static func verify(pin: String, record: String) -> Bool {
        if record.hasPrefix("v2$") {
            let parts = record.split(separator: "$", omittingEmptySubsequences: false)
            guard parts.count == 4, let iter = Int(parts[1]),
                  (10_000...2_000_000).contains(iter),
                  let salt = Data(base64Encoded: String(parts[2])),
                  let expected = Data(base64Encoded: String(parts[3])),
                  let actual = derive(pin: pin, salt: salt, iterations: iter)
            else { return false }
            return constantTimeEqual(actual, expected)
        }
        // 旧记录：SHA256(pin) base64（仅兼容校验，成功后迁移）。
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        let bytes = Array(pin.utf8)
        bytes.withUnsafeBufferPointer { buf in
            _ = CC_SHA256(buf.baseAddress, CC_LONG(bytes.count), &digest)
        }
        guard let expected = Data(base64Encoded: record) else { return false }
        return constantTimeEqual(Data(digest), expected)
    }
    /// 连续失败退避秒数：第 1-2 次不锁，之后指数增长，上限 15 分钟。
    public static func backoffSeconds(failures: Int) -> TimeInterval {
        guard failures >= 3 else { return 0 }
        return min(pow(2.0, Double(failures - 3)) * 30, 15 * 60)
    }
    private static func derive(pin: String, salt: Data, iterations: Int) -> Data? {
        var derived = [UInt8](repeating: 0, count: 32)
        let status: Int32 = pin.withCString { pinPtr in
            salt.withUnsafeBytes { raw in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pinPtr, pin.utf8.count,
                                     raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                     salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                     UInt32(iterations), &derived, derived.count)
            }
        }
        return status == kCCSuccess ? Data(derived) : nil
    }
    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

/// 跳板链解析：缺失/成环必须显式报错，绝不静默直连目标。
public enum JumpChainError: Error, Equatable {
    case missingJumpHost(UUID)
    case loop
}
public enum JumpChainResolver {
    /// 返回 outermost...target；无跳板时只有目标本身。
    public static func resolve(host: HostProfile,
                               hosts: [HostProfile]) -> Result<[HostProfile], JumpChainError> {
        var chain = [host]
        var visited: Set<UUID> = [host.id]
        var cursor = host
        while let jumpID = cursor.jumpHostID {
            guard let jump = hosts.first(where: { $0.id == jumpID }) else {
                return .failure(.missingJumpHost(jumpID))
            }
            if visited.contains(jump.id) { return .failure(.loop) }
            visited.insert(jump.id)
            chain.insert(jump, at: 0)
            cursor = jump
        }
        return .success(chain)
    }
}

/// Ping 目标：有跳板/代理时只能测最外层可达端点，不能直连内网目标误报。
public enum PingTargetResolver {
    public struct Target: Equatable {
        public var host: String
        public var port: Int
        public var viaJump: Bool
        public var viaProxy: Bool
    }
    public static func target(host: HostProfile, hosts: [HostProfile]) -> Target? {
        guard case .success(let chain) = JumpChainResolver.resolve(host: host, hosts: hosts),
              let outermost = chain.first else { return nil }
        if let proxy = outermost.proxy, !proxy.host.isEmpty {
            return Target(host: proxy.host, port: proxy.port,
                          viaJump: chain.count > 1, viaProxy: true)
        }
        return Target(host: outermost.hostname, port: outermost.port,
                      viaJump: chain.count > 1, viaProxy: false)
    }
}

/// 监控有效间隔：与 MonitorService 实际调度一致，供 UI 明示。
public enum MonitorTiming {
    public static func effectiveInterval(base: Double, fullMode: Bool,
                                         powerSaving: Bool) -> Double {
        var interval = max(base.isFinite ? base : 2, 1)
        if powerSaving { interval *= 3 }
        if !fullMode { interval = max(interval, 5) }
        return interval
    }
    public static func customEffectiveInterval(base: Double, powerSaving: Bool) -> Double {
        max(base.isFinite ? base : 30, 10) * (powerSaving ? 3 : 1)
    }
    public static func staleAfter(effectiveInterval: Double) -> TimeInterval {
        max(effectiveInterval * 3, 30)
    }
}
