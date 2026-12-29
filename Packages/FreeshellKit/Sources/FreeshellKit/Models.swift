import Foundation

// MARK: - 模型层
// 全部类型按共享契约定义：Codable、Equatable、公开 memberwise init、合理默认值。
// 解码时对缺失字段回退默认值，方便旧版本 JSON 向前兼容。
// 注意：密码、私钥本体永不进入这些模型，只存 Keychain（见 CredentialStore）。

extension KeyedDecodingContainer {
    /// 缺失或为 null 时返回默认值。
    func value<T: Decodable>(_ key: Key, default defaultValue: T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? defaultValue
    }
}

/// 认证方式（HostProfile.authKind / IdentityProfile.authKind 的取值）。
public enum AuthKind: String, Codable, Equatable, CaseIterable {
    case password
    case key
    case identity
}

/// 代理类型（ProxyConfig.kind 的取值）。
public enum ProxyKind: String, Codable, Equatable, CaseIterable {
    case socks5
    case http
}

/// 端口转发类型（ForwardRule.kind 的取值）。
public enum ForwardKind: String, Codable, Equatable, CaseIterable {
    case local
    case remote
    case dynamic
}

/// 密钥类型（KeyProfile.kind 的取值）。
public enum KeyKind: String, Codable, Equatable, CaseIterable {
    case ed25519
    case rsa
    case ecdsa
}

/// 代理配置。密码不存这里，走 CredentialStore / Keychain。
public struct ProxyConfig: Codable, Equatable {
    /// socks5 / http，见 ProxyKind。
    public var kind: String
    public var host: String
    public var port: Int
    public var username: String

    public init(kind: String = ProxyKind.socks5.rawValue, host: String = "", port: Int = 1080, username: String = "") {
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
    }

    private enum CodingKeys: String, CodingKey { case kind, host, port, username }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.value(.kind, default: ProxyKind.socks5.rawValue)
        host = try c.value(.host, default: "")
        port = try c.value(.port, default: 1080)
        username = try c.value(.username, default: "")
    }
}

/// 一条端口转发规则。
public struct ForwardRule: Identifiable, Codable, Equatable {
    public var id: UUID
    /// local / remote / dynamic，见 ForwardKind。
    public var kind: String
    public var bindHost: String
    public var bindPort: Int
    public var targetHost: String
    public var targetPort: Int
    public var enabled: Bool

    public init(id: UUID = UUID(),
                kind: String = ForwardKind.local.rawValue,
                bindHost: String = "127.0.0.1",
                bindPort: Int = 0,
                targetHost: String = "",
                targetPort: Int = 0,
                enabled: Bool = true) {
        self.id = id
        self.kind = kind
        self.bindHost = bindHost
        self.bindPort = bindPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey { case id, kind, bindHost, bindPort, targetHost, targetPort, enabled }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        kind = try c.value(.kind, default: ForwardKind.local.rawValue)
        bindHost = try c.value(.bindHost, default: "127.0.0.1")
        bindPort = try c.value(.bindPort, default: 0)
        targetHost = try c.value(.targetHost, default: "")
        targetPort = try c.value(.targetPort, default: 0)
        enabled = try c.value(.enabled, default: true)
    }
}

/// 一台 SSH 主机的完整配置（不含任何秘密）。
public struct HostProfile: Identifiable, Codable, Equatable {
    public var id: UUID
    public var name: String
    public var hostname: String
    public var port: Int
    public var username: String
    public var group: String
    public var tags: [String]
    public var isFavorite: Bool
    public var lastConnectedAt: Date?
    public var identityID: UUID?
    /// password / key / identity，见 AuthKind。
    public var authKind: String
    public var keyID: UUID?
    /// 连接后自动执行的命令，可空。
    public var startupCommand: String
    /// 连接后 cd 到的目录，可空。
    public var defaultDirectory: String
    /// tmux 会话名，可空表示不用 tmux。
    public var tmuxSession: String
    public var themeID: String
    /// 跳板机（另一台 HostProfile 的 id），可空。
    public var jumpHostID: UUID?
    public var proxy: ProxyConfig?
    public var forwards: [ForwardRule]
    public var monitorEnabled: Bool
    /// 连接前要求 Face ID/Touch ID（失败回退 PIN/设备密码），默认关。
    public var requireBiometrics: Bool
    /// 按主机记住的终端字号，0 表示用全局默认。
    public var fontSize: Double
    public var sortIndex: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(),
                name: String = "",
                hostname: String = "",
                port: Int = 22,
                username: String = "",
                group: String = "",
                tags: [String] = [],
                isFavorite: Bool = false,
                lastConnectedAt: Date? = nil,
                identityID: UUID? = nil,
                authKind: String = AuthKind.password.rawValue,
                keyID: UUID? = nil,
                startupCommand: String = "",
                defaultDirectory: String = "",
                tmuxSession: String = "",
                themeID: String = "",
                jumpHostID: UUID? = nil,
                proxy: ProxyConfig? = nil,
                forwards: [ForwardRule] = [],
                monitorEnabled: Bool = true,
                requireBiometrics: Bool = false,
                fontSize: Double = 0,
                sortIndex: Int = 0,
                createdAt: Date = Date(),
                updatedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.port = port
        self.username = username
        self.group = group
        self.tags = tags
        self.isFavorite = isFavorite
        self.lastConnectedAt = lastConnectedAt
        self.identityID = identityID
        self.authKind = authKind
        self.keyID = keyID
        self.startupCommand = startupCommand
        self.defaultDirectory = defaultDirectory
        self.tmuxSession = tmuxSession
        self.themeID = themeID
        self.jumpHostID = jumpHostID
        self.proxy = proxy
        self.forwards = forwards
        self.monitorEnabled = monitorEnabled
        self.requireBiometrics = requireBiometrics
        self.fontSize = fontSize
        self.sortIndex = sortIndex
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, hostname, port, username, group, tags, isFavorite, lastConnectedAt
        case identityID, authKind, keyID, startupCommand, defaultDirectory, tmuxSession
        case themeID, jumpHostID, proxy, forwards, monitorEnabled, requireBiometrics, fontSize, sortIndex, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "")
        hostname = try c.value(.hostname, default: "")
        port = try c.value(.port, default: 22)
        username = try c.value(.username, default: "")
        group = try c.value(.group, default: "")
        tags = try c.value(.tags, default: [String]())
        isFavorite = try c.value(.isFavorite, default: false)
        lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        identityID = try c.decodeIfPresent(UUID.self, forKey: .identityID)
        authKind = try c.value(.authKind, default: AuthKind.password.rawValue)
        keyID = try c.decodeIfPresent(UUID.self, forKey: .keyID)
        startupCommand = try c.value(.startupCommand, default: "")
        defaultDirectory = try c.value(.defaultDirectory, default: "")
        tmuxSession = try c.value(.tmuxSession, default: "")
        themeID = try c.value(.themeID, default: "")
        jumpHostID = try c.decodeIfPresent(UUID.self, forKey: .jumpHostID)
        proxy = try c.decodeIfPresent(ProxyConfig.self, forKey: .proxy)
        forwards = try c.value(.forwards, default: [ForwardRule]())
        monitorEnabled = try c.value(.monitorEnabled, default: true)
        requireBiometrics = try c.value(.requireBiometrics, default: false)
        fontSize = try c.value(.fontSize, default: 0)
        sortIndex = try c.value(.sortIndex, default: 0)
        createdAt = try c.value(.createdAt, default: Date())
        updatedAt = try c.value(.updatedAt, default: Date())
    }
}

/// 可复用的身份（用户名 + 认证方式），多台主机可共用。
public struct IdentityProfile: Identifiable, Codable, Equatable {
    public var id: UUID
    public var name: String
    public var username: String
    /// password / key，见 AuthKind。
    public var authKind: String
    public var keyID: UUID?

    public init(id: UUID = UUID(),
                name: String = "",
                username: String = "",
                authKind: String = AuthKind.password.rawValue,
                keyID: UUID? = nil) {
        self.id = id
        self.name = name
        self.username = username
        self.authKind = authKind
        self.keyID = keyID
    }

    private enum CodingKeys: String, CodingKey { case id, name, username, authKind, keyID }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "")
        username = try c.value(.username, default: "")
        authKind = try c.value(.authKind, default: AuthKind.password.rawValue)
        keyID = try c.decodeIfPresent(UUID.self, forKey: .keyID)
    }
}

/// 密钥的公开信息。私钥本体只存 Keychain，不进 JSON。
public struct KeyProfile: Identifiable, Codable, Equatable {
    public var id: UUID
    public var name: String
    /// ed25519 / rsa / ecdsa，见 KeyKind。
    public var kind: String
    /// OpenSSH 格式公钥一行文本。
    public var publicKey: String
    /// SHA256 指纹，如 "SHA256:..."。
    public var fingerprint: String
    public var createdAt: Date

    public init(id: UUID = UUID(),
                name: String = "",
                kind: String = KeyKind.ed25519.rawValue,
                publicKey: String = "",
                fingerprint: String = "",
                createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.kind = kind
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey { case id, name, kind, publicKey, fingerprint, createdAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "")
        kind = try c.value(.kind, default: KeyKind.ed25519.rawValue)
        publicKey = try c.value(.publicKey, default: "")
        fingerprint = try c.value(.fingerprint, default: "")
        createdAt = try c.value(.createdAt, default: Date())
    }
}

/// 命令片段，command 里可用 {{变量名}} 占位。
public struct Snippet: Identifiable, Codable, Equatable {
    public var id: UUID
    public var name: String
    public var command: String
    public var group: String
    /// command 中提取出的变量名（有序去重），保存时由 SnippetEngine 填充。
    public var variables: [String]
    /// 一行说明（预置片段播种时按语言填充；用户片段可为空）。
    public var detail: String

    public init(id: UUID = UUID(), name: String = "", command: String = "", group: String = "",
                variables: [String] = [], detail: String = "") {
        self.id = id
        self.name = name
        self.command = command
        self.group = group
        self.variables = variables
        self.detail = detail
    }

    private enum CodingKeys: String, CodingKey { case id, name, command, group, variables, detail }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "")
        command = try c.value(.command, default: "")
        group = try c.value(.group, default: "")
        variables = try c.value(.variables, default: [String]())
        detail = try c.value(.detail, default: "")
    }
}

/// 已信任的主机公钥记录（TOFU）。
public struct KnownHost: Identifiable, Codable, Equatable {
    /// "host:port" 形式的键。
    public var hostKey: String
    public var fingerprint: String
    public var publicKeyData: Data
    public var firstSeen: Date
    /// 主机密钥算法（如 ssh-ed25519），由公钥行解析；旧数据为空。
    public var algorithm: String
    /// 最近一次成功连接确认时间；旧数据为 nil。
    public var lastSeen: Date?

    public var id: String { hostKey }

    public init(hostKey: String, fingerprint: String = "", publicKeyData: Data = Data(),
                firstSeen: Date = Date(), algorithm: String = "", lastSeen: Date? = nil) {
        self.hostKey = hostKey
        self.fingerprint = fingerprint
        self.publicKeyData = publicKeyData
        self.firstSeen = firstSeen
        self.algorithm = algorithm.isEmpty
            ? KnownHost.algorithm(fromPublicKeyData: publicKeyData) : algorithm
        self.lastSeen = lastSeen
    }

    /// hostKey 拆主机名（最后一个冒号前，兼容 IPv6 字面量）。
    public var hostname: String {
        guard let idx = hostKey.lastIndex(of: ":") else { return hostKey }
        return String(hostKey[..<idx])
    }
    /// hostKey 拆端口。
    public var port: Int {
        guard let idx = hostKey.lastIndex(of: ":") else { return 22 }
        return Int(hostKey[hostKey.index(after: idx)...]) ?? 22
    }
    /// 从 OpenSSH 公钥行（"ssh-ed25519 AAAA... comment"）取算法名。
    public static func algorithm(fromPublicKeyData data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        let first = text.split(separator: " ").first.map(String.init) ?? ""
        let known = ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256",
                     "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
                     "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com"]
        return known.contains(first) ? first : ""
    }

    /// 由主机名与端口拼 hostKey。
    public static func makeHostKey(hostname: String, port: Int) -> String {
        "\(hostname.lowercased()):\(port)"
    }

    private enum CodingKeys: String, CodingKey { case hostKey, fingerprint, publicKeyData, firstSeen, algorithm, lastSeen }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostKey = try c.value(.hostKey, default: "")
        fingerprint = try c.value(.fingerprint, default: "")
        publicKeyData = try c.value(.publicKeyData, default: Data())
        firstSeen = try c.value(.firstSeen, default: Date())
        algorithm = try c.value(.algorithm, default: "")
        if algorithm.isEmpty {
            algorithm = KnownHost.algorithm(fromPublicKeyData: publicKeyData)
        }
        lastSeen = try c.decodeIfPresent(Date.self, forKey: .lastSeen)
    }
}

/// 自定义监控命令卡片：用户配置命令，监控页周期采样展示结果。
public struct CustomMonitorCard: Identifiable, Codable, Equatable {
    public var id: UUID
    public var title: String
    public var command: String
    /// 采样间隔秒（下限由 UI/服务钳制，省电模式自动拉长）。
    public var intervalSeconds: Double
    public init(id: UUID = UUID(), title: String = "", command: String = "",
                intervalSeconds: Double = 30) {
        self.id = id; self.title = title; self.command = command
        self.intervalSeconds = intervalSeconds
    }
    private enum CodingKeys: String, CodingKey { case id, title, command, intervalSeconds }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        title = try c.value(.title, default: "")
        command = try c.value(.command, default: "")
        intervalSeconds = try c.value(.intervalSeconds, default: 30)
    }
}

// MARK: - Widget 快照

/// Widget 读取的整体快照（主 App 写入 App Group 容器）。
public struct WidgetSnapshot: Codable, Equatable {
    public var generatedAt: Date
    public var hosts: [WidgetHostSnapshot]

    public init(generatedAt: Date = Date(), hosts: [WidgetHostSnapshot] = []) {
        self.generatedAt = generatedAt
        self.hosts = hosts
    }

    private enum CodingKeys: String, CodingKey { case generatedAt, hosts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try c.value(.generatedAt, default: Date())
        hosts = try c.value(.hosts, default: [WidgetHostSnapshot]())
    }
}

/// Widget 里单台主机的状态摘要。指标缺失时为 nil，Widget 显示占位符。
public struct WidgetHostSnapshot: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var hostname: String
    public var online: Bool
    public var cpuPercent: Double?
    public var memoryPercent: Double?
    public var diskPercent: Double?
    public var load1: Double?
    public var uptimeSeconds: Double?
    /// 字节/秒。
    public var netRxRate: Double?
    /// 字节/秒。
    public var netTxRate: Double?
    public var updatedAt: Date

    public init(id: UUID = UUID(),
                name: String = "",
                hostname: String = "",
                online: Bool = false,
                cpuPercent: Double? = nil,
                memoryPercent: Double? = nil,
                diskPercent: Double? = nil,
                load1: Double? = nil,
                uptimeSeconds: Double? = nil,
                netRxRate: Double? = nil,
                netTxRate: Double? = nil,
                updatedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.online = online
        self.cpuPercent = cpuPercent
        self.memoryPercent = memoryPercent
        self.diskPercent = diskPercent
        self.load1 = load1
        self.uptimeSeconds = uptimeSeconds
        self.netRxRate = netRxRate
        self.netTxRate = netTxRate
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, hostname, online, cpuPercent, memoryPercent, diskPercent
        case load1, uptimeSeconds, netRxRate, netTxRate, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "")
        hostname = try c.value(.hostname, default: "")
        online = try c.value(.online, default: false)
        cpuPercent = try c.decodeIfPresent(Double.self, forKey: .cpuPercent)
        memoryPercent = try c.decodeIfPresent(Double.self, forKey: .memoryPercent)
        diskPercent = try c.decodeIfPresent(Double.self, forKey: .diskPercent)
        load1 = try c.decodeIfPresent(Double.self, forKey: .load1)
        uptimeSeconds = try c.decodeIfPresent(Double.self, forKey: .uptimeSeconds)
        netRxRate = try c.decodeIfPresent(Double.self, forKey: .netRxRate)
        netTxRate = try c.decodeIfPresent(Double.self, forKey: .netTxRate)
        updatedAt = try c.value(.updatedAt, default: Date())
    }
}

// MARK: - 监控快照

/// 单个进程的采样行。注意与 Foundation.ProcessInfo 同名，模块外引用请写 FreeshellKit.ProcessInfo。
public struct ProcessInfo: Codable, Equatable, Identifiable {
    public var pid: Int
    public var cpuPercent: Double
    public var memoryPercent: Double
    public var command: String

    public var id: Int { pid }

    public init(pid: Int = 0, cpuPercent: Double = 0, memoryPercent: Double = 0, command: String = "") {
        self.pid = pid
        self.cpuPercent = cpuPercent
        self.memoryPercent = memoryPercent
        self.command = command
    }

    private enum CodingKeys: String, CodingKey { case pid, cpuPercent, memoryPercent, command }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.value(.pid, default: 0)
        cpuPercent = try c.value(.cpuPercent, default: 0)
        memoryPercent = try c.value(.memoryPercent, default: 0)
        command = try c.value(.command, default: "")
    }
}

/// Docker 容器采样行。
public struct DockerContainer: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var image: String
    /// 人类可读状态，如 "Up 3 days"。
    public var status: String
    /// running / exited / paused 等。
    public var state: String

    public init(id: String = "", name: String = "", image: String = "", status: String = "", state: String = "") {
        self.id = id
        self.name = name
        self.image = image
        self.status = status
        self.state = state
    }

    private enum CodingKeys: String, CodingKey { case id, name, image, status, state }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: "")
        name = try c.value(.name, default: "")
        image = try c.value(.image, default: "")
        status = try c.value(.status, default: "")
        state = try c.value(.state, default: "")
    }
}

/// systemd 服务采样行。
public struct ServiceInfo: Codable, Equatable, Identifiable {
    public var name: String
    public var loadState: String
    public var activeState: String
    public var subState: String

    public var id: String { name }

    public init(name: String = "", loadState: String = "", activeState: String = "", subState: String = "") {
        self.name = name
        self.loadState = loadState
        self.activeState = activeState
        self.subState = subState
    }

    private enum CodingKeys: String, CodingKey { case name, loadState, activeState, subState }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.value(.name, default: "")
        loadState = try c.value(.loadState, default: "")
        activeState = try c.value(.activeState, default: "")
        subState = try c.value(.subState, default: "")
    }
}

/// 一次监控采样的解析结果。字节类字段单位均为字节，百分比为 0...100。
public struct MonitorSnapshot: Codable, Equatable {
    public var timestamp: Date
    public var cpuTotalPercent: Double
    public var cpuPerCore: [Double]
    public var memoryUsed: UInt64
    public var memoryTotal: UInt64
    public var swapUsed: UInt64
    public var swapTotal: UInt64
    public var diskUsed: UInt64
    public var diskTotal: UInt64
    public var diskMount: String
    /// 非 lo 接口累计接收字节。
    public var netRxBytes: UInt64
    /// 非 lo 接口累计发送字节。
    public var netTxBytes: UInt64
    /// 字节/秒，由与上次采样的差值算出；无上次采样时为 0。
    public var netRxRate: Double
    public var netTxRate: Double
    public var load1: Double
    public var load5: Double
    public var load15: Double
    public var uptimeSeconds: Double
    public var hostname: String
    public var kernel: String
    public var osName: String
    public var processCount: Int
    public var processes: [ProcessInfo]
    public var docker: [DockerContainer]
    public var services: [ServiceInfo]
    public var listeningPorts: [Int]

    public init(timestamp: Date = Date(),
                cpuTotalPercent: Double = 0,
                cpuPerCore: [Double] = [],
                memoryUsed: UInt64 = 0,
                memoryTotal: UInt64 = 0,
                swapUsed: UInt64 = 0,
                swapTotal: UInt64 = 0,
                diskUsed: UInt64 = 0,
                diskTotal: UInt64 = 0,
                diskMount: String = "/",
                netRxBytes: UInt64 = 0,
                netTxBytes: UInt64 = 0,
                netRxRate: Double = 0,
                netTxRate: Double = 0,
                load1: Double = 0,
                load5: Double = 0,
                load15: Double = 0,
                uptimeSeconds: Double = 0,
                hostname: String = "",
                kernel: String = "",
                osName: String = "",
                processCount: Int = 0,
                processes: [ProcessInfo] = [],
                docker: [DockerContainer] = [],
                services: [ServiceInfo] = [],
                listeningPorts: [Int] = []) {
        self.timestamp = timestamp
        self.cpuTotalPercent = cpuTotalPercent
        self.cpuPerCore = cpuPerCore
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.swapUsed = swapUsed
        self.swapTotal = swapTotal
        self.diskUsed = diskUsed
        self.diskTotal = diskTotal
        self.diskMount = diskMount
        self.netRxBytes = netRxBytes
        self.netTxBytes = netTxBytes
        self.netRxRate = netRxRate
        self.netTxRate = netTxRate
        self.load1 = load1
        self.load5 = load5
        self.load15 = load15
        self.uptimeSeconds = uptimeSeconds
        self.hostname = hostname
        self.kernel = kernel
        self.osName = osName
        self.processCount = processCount
        self.processes = processes
        self.docker = docker
        self.services = services
        self.listeningPorts = listeningPorts
    }

    /// 内存使用百分比 0...100，总量为 0 时返回 nil。
    public var memoryPercent: Double? {
        guard memoryTotal > 0 else { return nil }
        return Double(memoryUsed) / Double(memoryTotal) * 100
    }

    /// 磁盘使用百分比 0...100，总量为 0 时返回 nil。
    public var diskPercent: Double? {
        guard diskTotal > 0 else { return nil }
        return Double(diskUsed) / Double(diskTotal) * 100
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp, cpuTotalPercent, cpuPerCore, memoryUsed, memoryTotal, swapUsed, swapTotal
        case diskUsed, diskTotal, diskMount, netRxBytes, netTxBytes, netRxRate, netTxRate
        case load1, load5, load15, uptimeSeconds, hostname, kernel, osName, processCount
        case processes, docker, services, listeningPorts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try c.value(.timestamp, default: Date())
        cpuTotalPercent = try c.value(.cpuTotalPercent, default: 0)
        cpuPerCore = try c.value(.cpuPerCore, default: [Double]())
        memoryUsed = try c.value(.memoryUsed, default: 0)
        memoryTotal = try c.value(.memoryTotal, default: 0)
        swapUsed = try c.value(.swapUsed, default: 0)
        swapTotal = try c.value(.swapTotal, default: 0)
        diskUsed = try c.value(.diskUsed, default: 0)
        diskTotal = try c.value(.diskTotal, default: 0)
        diskMount = try c.value(.diskMount, default: "/")
        netRxBytes = try c.value(.netRxBytes, default: 0)
        netTxBytes = try c.value(.netTxBytes, default: 0)
        netRxRate = try c.value(.netRxRate, default: 0)
        netTxRate = try c.value(.netTxRate, default: 0)
        load1 = try c.value(.load1, default: 0)
        load5 = try c.value(.load5, default: 0)
        load15 = try c.value(.load15, default: 0)
        uptimeSeconds = try c.value(.uptimeSeconds, default: 0)
        hostname = try c.value(.hostname, default: "")
        kernel = try c.value(.kernel, default: "")
        osName = try c.value(.osName, default: "")
        processCount = try c.value(.processCount, default: 0)
        processes = try c.value(.processes, default: [ProcessInfo]())
        docker = try c.value(.docker, default: [DockerContainer]())
        services = try c.value(.services, default: [ServiceInfo]())
        listeningPorts = try c.value(.listeningPorts, default: [Int]())
    }
}

/// 同步 / 导出用的整体数据包。不含任何秘密（密码与私钥永不进此包）。
public struct SyncPayload: Codable, Equatable {
    public var exportedAt: Date
    public var hosts: [HostProfile]
    public var identities: [IdentityProfile]
    public var keys: [KeyProfile]
    public var snippets: [Snippet]
    public var knownHosts: [KnownHost]

    public init(exportedAt: Date = Date(),
                hosts: [HostProfile] = [],
                identities: [IdentityProfile] = [],
                keys: [KeyProfile] = [],
                snippets: [Snippet] = [],
                knownHosts: [KnownHost] = []) {
        self.exportedAt = exportedAt
        self.hosts = hosts
        self.identities = identities
        self.keys = keys
        self.snippets = snippets
        self.knownHosts = knownHosts
    }

    private enum CodingKeys: String, CodingKey { case exportedAt, hosts, identities, keys, snippets, knownHosts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exportedAt = try c.value(.exportedAt, default: Date())
        hosts = try c.value(.hosts, default: [HostProfile]())
        identities = try c.value(.identities, default: [IdentityProfile]())
        keys = try c.value(.keys, default: [KeyProfile]())
        snippets = try c.value(.snippets, default: [Snippet]())
        knownHosts = try c.value(.knownHosts, default: [KnownHost]())
    }
}
