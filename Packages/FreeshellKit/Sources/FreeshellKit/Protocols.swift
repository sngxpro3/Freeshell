import Foundation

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
