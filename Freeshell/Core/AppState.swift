import Foundation
import SwiftUI
import FreeshellKit

struct AppSettings: Codable, Equatable {
    var appLockEnabled: Bool = false
    var lockWithBiometrics: Bool = true
    var clipboardAutoClearSeconds: Int = 0
    var defaultFontSize: Double = 13
    var defaultThemeID: String = "midnight"
    var keepScreenAwake: Bool = true
    var autoReconnect: Bool = true
    var monitorIntervalSeconds: Double = 2
    var webDAVURL: String = ""
    var webDAVUsername: String = ""
    var syncKind: String = "none" // none / webdav / icloud
    var language: String = "system" // system / zh-Hans / zh-Hant / en
    /// 登录提示（MOTD）折叠成一行，默认开。
    var collapseLoginBanner: Bool = true
    /// 终端左右内边距（pt）。
    var terminalHorizontalPadding: Double = 6
    /// 键盘条核心键顺序（key id 列表，空表示默认顺序）。
    var keyboardBarOrder: [String] = []
    /// iOS 16.1+ Live Activity 显示会话状态，默认开（低版本自动忽略）。
    var liveActivityEnabled: Bool = true
    /// 会话意外断开时发本地通知，默认开。
    var disconnectNotifyEnabled: Bool = true
    /// 导入的自定义终端主题（iTerm2 配色等），与内置主题共用结构。
    var customThemes: [TerminalThemePalette] = []
    /// 光标形状 block / bar / underline 与是否闪烁。
    var cursorShape: String = "block"
    var cursorBlink: Bool = true
    /// 导入字体名（空表示系统等宽字体）。
    var fontName: String = ""
    /// 实验性预测回显，默认关；密码输入与 alternate screen 时硬禁用。
    var predictiveEchoEnabled: Bool = false
    /// 命令完成通知（BEL / OSC 133），默认开。
    var commandNotifyEnabled: Bool = true
    /// 延迟打点显示（本地处理 vs 网络 RTT 采样），默认关。
    var latencyHUDEnabled: Bool = false
    /// 监控告警（CPU / 磁盘阈值），默认开。
    var monitorAlertsEnabled: Bool = true
    var monitorCPUAlertPercent: Double = 90
    var monitorDiskAlertPercent: Double = 90
    var monitorMemoryAlertPercent: Double = 90
    /// 监控告警汇总通知冷却（分钟），同主机冷却期内只发一条汇总。
    var monitorAlertCooldownMinutes: Double = 10
    /// 自定义监控命令卡片。
    var customMonitorCards: [CustomMonitorCard] = []
    /// 省电模式：降低监控采样、关闭保活加密流量、减少动画。
    var powerSavingEnabled: Bool = false
    /// 主机列表最近连接置顶。
    var hostsRecentFirst: Bool = true
    /// 自动检查更新（GitHub Release），默认关，手动检查始终可用。
    var autoCheckUpdatesEnabled: Bool = false
    /// 签名有效期天数（免费证书 7 天 / 开发者证书 365 天），用于到期提醒估算。
    var signingValidityDays: Int = 7
    var signingNotifyEnabled: Bool = true
    /// 粘贴保护：多行/危险命令粘贴前预览确认，默认开。
    var pasteProtectionEnabled: Bool = true
    /// bracketed paste：远端启用 DECSET 2004 时包裹粘贴内容，默认开。
    var bracketedPasteEnabled: Bool = true
    /// OSC 52 服务器写剪贴板，默认开（与 1.0.5 以前 SwiftTerm 自带
    /// 行为一致，避免 tmux yank 等既有工作流回归；现加 256KB 上限
    /// 与写入提示，可在设置关闭）。
    var osc52WriteEnabled: Bool = true
    /// OSC 52 服务器读剪贴板（查询响应），默认关：开启等于允许远端
    /// 程序读取手机剪贴板（可能含密码/地址），须用户显式开启。
    var osc52ReadEnabled: Bool = false
    /// OSC 1337 内联图片预览，默认开（单图 5MB、保留最近 20 张）。
    var inlineImagesEnabled: Bool = true
    /// 会话恢复（项18）：被杀/重启后恢复会话列表与回滚快照，默认开。
    /// 快照只存主机/目录/回滚纯文本，不含凭据，不自动连接或执行命令。
    var sessionRestoreEnabled: Bool = true
    /// SFTP 文本编辑大小上限（MB，默认 5，设置可调 1–20）。
    var sftpEditLimitMB: Int = SFTPTransferPolicy.editLimitDefaultMB

    init() {}

    // 自定义解码：旧版本 JSON 缺少新字段时回退默认值，避免升级后整份配置读不出来。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appLockEnabled = try c.decodeIfPresent(Bool.self, forKey: .appLockEnabled) ?? false
        lockWithBiometrics = try c.decodeIfPresent(Bool.self, forKey: .lockWithBiometrics) ?? true
        clipboardAutoClearSeconds = try c.decodeIfPresent(Int.self, forKey: .clipboardAutoClearSeconds) ?? 0
        defaultFontSize = try c.decodeIfPresent(Double.self, forKey: .defaultFontSize) ?? 13
        defaultThemeID = try c.decodeIfPresent(String.self, forKey: .defaultThemeID) ?? "midnight"
        keepScreenAwake = try c.decodeIfPresent(Bool.self, forKey: .keepScreenAwake) ?? true
        autoReconnect = try c.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? true
        monitorIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .monitorIntervalSeconds) ?? 2
        webDAVURL = try c.decodeIfPresent(String.self, forKey: .webDAVURL) ?? ""
        webDAVUsername = try c.decodeIfPresent(String.self, forKey: .webDAVUsername) ?? ""
        syncKind = try c.decodeIfPresent(String.self, forKey: .syncKind) ?? "none"
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? "system"
        collapseLoginBanner = try c.decodeIfPresent(Bool.self, forKey: .collapseLoginBanner) ?? true
        terminalHorizontalPadding = try c.decodeIfPresent(Double.self, forKey: .terminalHorizontalPadding) ?? 6
        keyboardBarOrder = try c.decodeIfPresent([String].self, forKey: .keyboardBarOrder) ?? []
        liveActivityEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveActivityEnabled) ?? true
        disconnectNotifyEnabled = try c.decodeIfPresent(Bool.self, forKey: .disconnectNotifyEnabled) ?? true
        customThemes = try c.decodeIfPresent([TerminalThemePalette].self, forKey: .customThemes) ?? []
        cursorShape = try c.decodeIfPresent(String.self, forKey: .cursorShape) ?? "block"
        cursorBlink = try c.decodeIfPresent(Bool.self, forKey: .cursorBlink) ?? true
        fontName = try c.decodeIfPresent(String.self, forKey: .fontName) ?? ""
        predictiveEchoEnabled = try c.decodeIfPresent(Bool.self, forKey: .predictiveEchoEnabled) ?? false
        commandNotifyEnabled = try c.decodeIfPresent(Bool.self, forKey: .commandNotifyEnabled) ?? true
        latencyHUDEnabled = try c.decodeIfPresent(Bool.self, forKey: .latencyHUDEnabled) ?? false
        monitorAlertsEnabled = try c.decodeIfPresent(Bool.self, forKey: .monitorAlertsEnabled) ?? true
        monitorCPUAlertPercent = try c.decodeIfPresent(Double.self, forKey: .monitorCPUAlertPercent) ?? 90
        monitorDiskAlertPercent = try c.decodeIfPresent(Double.self, forKey: .monitorDiskAlertPercent) ?? 90
        monitorMemoryAlertPercent = try c.decodeIfPresent(Double.self, forKey: .monitorMemoryAlertPercent) ?? 90
        monitorAlertCooldownMinutes = try c.decodeIfPresent(Double.self, forKey: .monitorAlertCooldownMinutes) ?? 10
        customMonitorCards = try c.decodeIfPresent([CustomMonitorCard].self, forKey: .customMonitorCards) ?? []
        powerSavingEnabled = try c.decodeIfPresent(Bool.self, forKey: .powerSavingEnabled) ?? false
        hostsRecentFirst = try c.decodeIfPresent(Bool.self, forKey: .hostsRecentFirst) ?? true
        autoCheckUpdatesEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoCheckUpdatesEnabled) ?? false
        signingValidityDays = try c.decodeIfPresent(Int.self, forKey: .signingValidityDays) ?? 7
        signingNotifyEnabled = try c.decodeIfPresent(Bool.self, forKey: .signingNotifyEnabled) ?? true
        pasteProtectionEnabled = try c.decodeIfPresent(Bool.self, forKey: .pasteProtectionEnabled) ?? true
        bracketedPasteEnabled = try c.decodeIfPresent(Bool.self, forKey: .bracketedPasteEnabled) ?? true
        osc52WriteEnabled = try c.decodeIfPresent(Bool.self, forKey: .osc52WriteEnabled) ?? true
        osc52ReadEnabled = try c.decodeIfPresent(Bool.self, forKey: .osc52ReadEnabled) ?? false
        inlineImagesEnabled = try c.decodeIfPresent(Bool.self, forKey: .inlineImagesEnabled) ?? true
        sessionRestoreEnabled = try c.decodeIfPresent(Bool.self, forKey: .sessionRestoreEnabled) ?? true
        sftpEditLimitMB = SFTPTransferPolicy.clampedEditLimitMB(
            try c.decodeIfPresent(Int.self, forKey: .sftpEditLimitMB)
                ?? SFTPTransferPolicy.editLimitDefaultMB)
    }
}

/// 配置版本历史快照（同步/导入前自动留档，可回滚）。不含凭据本体。
struct ConfigSnapshot: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var date: Date = Date()
    /// 来源：manual / sync-download / import / qr-import
    var source: String = "manual"
    /// 脱敏后的配置 JSON（主机/身份/片段/设置，不含密码与私钥）。
    var payload: String = ""
}

struct AppData: Codable {
    var hosts: [HostProfile] = []
    var identities: [IdentityProfile] = []
    var keys: [KeyProfile] = []
    var snippets: [Snippet] = []
    var knownHosts: [KnownHost] = []
    var settings: AppSettings = AppSettings()
    /// SFTP 目录收藏：hostID 字符串 -> 路径列表。
    var sftpFavorites: [String: [String]] = [:]
    /// 配置版本历史（最多保留 10 份）。
    var configHistory: [ConfigSnapshot] = []

    init() {}

    init(hosts: [HostProfile], identities: [IdentityProfile], keys: [KeyProfile],
         snippets: [Snippet], knownHosts: [KnownHost], settings: AppSettings,
         sftpFavorites: [String: [String]] = [:], configHistory: [ConfigSnapshot] = []) {
        self.hosts = hosts
        self.identities = identities
        self.keys = keys
        self.snippets = snippets
        self.knownHosts = knownHosts
        self.settings = settings
        self.sftpFavorites = sftpFavorites
        self.configHistory = configHistory
    }

    // 自定义解码：旧版本 JSON 缺少新字段时回退默认值。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hosts = try c.decodeIfPresent([HostProfile].self, forKey: .hosts) ?? []
        identities = try c.decodeIfPresent([IdentityProfile].self, forKey: .identities) ?? []
        keys = try c.decodeIfPresent([KeyProfile].self, forKey: .keys) ?? []
        snippets = try c.decodeIfPresent([Snippet].self, forKey: .snippets) ?? []
        knownHosts = try c.decodeIfPresent([KnownHost].self, forKey: .knownHosts) ?? []
        settings = try c.decodeIfPresent(AppSettings.self, forKey: .settings) ?? AppSettings()
        sftpFavorites = try c.decodeIfPresent([String: [String]].self, forKey: .sftpFavorites) ?? [:]
        configHistory = try c.decodeIfPresent([ConfigSnapshot].self, forKey: .configHistory) ?? []
    }
}

/// 全局状态：主机/身份/密钥元数据/片段/已知主机指纹/设置。
/// 凭据本体不在这里，只在 Keychain。
final class AppState: ObservableObject {
    @Published var hosts: [HostProfile] = []
    @Published var identities: [IdentityProfile] = []
    @Published var keys: [KeyProfile] = []
    @Published var snippets: [Snippet] = []
    @Published var knownHosts: [KnownHost] = []
    @Published var settings = AppSettings()
    @Published var pendingDeepLinkHostID: UUID?
    /// 快捷指令待发送命令（连接成功后发送一次）。
    var pendingCommand: String?
    @Published var sftpFavorites: [String: [String]] = [:]
    @Published var configHistory: [ConfigSnapshot] = []
    /// 最近一次落盘失败的本地化提示（设置页展示，成功保存后清除）。
    @Published var lastSaveError: String?
    /// 主数据损坏时已隔离备份的文件名（供设置页提示，不含路径）。
    @Published var recoveredFromCorruption = false

    private var dataURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return dir.appendingPathComponent("freeshell-data.json")
    }
    private var backupURL: URL { dataURL.appendingPathExtension("bak") }

    init() {
        load()
        if snippets.isEmpty {
            // 默认片段按有效语言种子化（手动选择优先，其次系统）；
            // 之后是用户数据，不随界面语言切换改名。
            let code = SharedSettings.effectiveLanguageCode(selection: settings.language)
            let names: (disk: String, memory: String, docker: String, log: String, restart: String, system: String, logs: String)
            switch code {
            case "zh-Hant":
                names = ("查看磁碟", "查看記憶體", "Docker 容器", "跟隨記錄", "重新啟動服務", "系統", "記錄")
            case "zh-Hans":
                names = ("查看磁盘", "查看内存", "Docker 容器", "跟随日志", "重启服务", "系统", "日志")
            default:
                names = ("Disk Usage", "Memory", "Docker Containers", "Tail Log", "Restart Service", "System", "Logs")
            }
            snippets = [
                Snippet(name: names.disk, command: "df -h", group: names.system, variables: []),
                Snippet(name: names.memory, command: "free -h", group: names.system, variables: []),
                Snippet(name: names.docker, command: "docker ps -a", group: "Docker", variables: []),
                Snippet(name: names.log, command: "tail -f {{path}}", group: names.logs, variables: ["path"]),
                Snippet(name: names.restart, command: "systemctl restart {{service}}", group: names.system, variables: ["service"])
            ]
            save()
        }
        seedPresetSnippets()
    }

    /// 预置片段版本化补种：新预置对老用户也会出现一次，不覆盖/不重复已有片段，
    /// 用户删掉的预置不补回。已播种 ID 存 UserDefaults，不进配置导出。
    private func seedPresetSnippets() {
        let defaults = UserDefaults.standard
        let key = "freeshell.presetSnippets.seededIDs"
        let seeded = Set((defaults.stringArray(forKey: key) ?? []).compactMap { UUID(uuidString: $0) })
        let bundle = presetLocalizationBundle()
        let merged = PresetSnippets.merge(into: snippets, seededIDs: seeded) { l10nKey in
            bundle.localizedString(forKey: l10nKey, value: l10nKey, table: nil)
        }
        if merged.seededIDs != seeded {
            defaults.set(merged.seededIDs.map { $0.uuidString }.sorted(), forKey: key)
        }
        if merged.added > 0 {
            snippets = merged.snippets
            save()
        }
    }

    /// 与 LanguageManager 相同的有效语言判定（设置优先，其次系统），供播种时解析文案。
    private func presetLocalizationBundle() -> Bundle {
        let code = SharedSettings.effectiveLanguageCode(selection: settings.language)
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        return .main
    }

    func load() {
        // 主文件 -> .bak 备份依次尝试；主文件存在但解码失败时先隔离
        // 备份损坏原件（.corrupt-<时间戳>），绝不直接覆盖丢失现场。
        let candidates = [dataURL, backupURL]
        var sawExistingFile = false
        for (index, url) in candidates.enumerated() {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                continue
            }
            sawExistingFile = true
            if let decoded = try? JSONDecoder().decode(AppData.self, from: data) {
                if index > 0 { recoveredFromCorruption = true }
                hosts = decoded.hosts
                identities = decoded.identities
                keys = decoded.keys
                snippets = decoded.snippets
                knownHosts = decoded.knownHosts
                settings = decoded.settings
                sftpFavorites = decoded.sftpFavorites
                configHistory = decoded.configHistory
                migrateHostThemesIfNeeded()
                return
            }
            quarantineCorruptFile(at: url)
            recoveredFromCorruption = true
        }
        if !sawExistingFile {
            // 全新安装没有旧数据需要迁移，直接标记，避免日后误迁显式选择。
            UserDefaults.standard.set(true, forKey: "freeshell.themeFollowGlobalMigrated.v1")
        }
    }

    private func quarantineCorruptFile(at url: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        let target = url.appendingPathExtension("corrupt-\(stamp)")
        try? FileManager.default.moveItem(at: url, to: target)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    /// 主题迁移（一次性）：旧版主机编辑强制把 themeID 写成 "midnight"，
    /// 导致全局主题对所有主机不生效。把这类强制默认值改回空（跟随全局）；
    /// 迁移后用户再显式选午夜不会被重复迁移（UserDefaults 标记）。
    private func migrateHostThemesIfNeeded() {
        let key = "freeshell.themeFollowGlobalMigrated.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        var changed = false
        for idx in hosts.indices where hosts[idx].themeID == "midnight" {
            hosts[idx].themeID = ""
            changed = true
        }
        if changed { save() }
    }

    /// 原子落盘：写前把现有主文件复制为 .bak（主文件损坏时回退），
    /// 文件权限 0600 + 首次解锁后保护（含主机地址与配置历史）。
    /// 返回是否成功；失败记 lastSaveError 供 UI 明示，不静默吞。
    @discardableResult
    func save() -> Bool {
        let data = AppData(hosts: hosts, identities: identities, keys: keys,
                           snippets: snippets, knownHosts: knownHosts, settings: settings,
                           sftpFavorites: sftpFavorites, configHistory: configHistory)
        guard let encoded = try? JSONEncoder().encode(data) else {
            lastSaveError = L10n.t("error.io_failure")
            return false
        }
        do {
            if FileManager.default.fileExists(atPath: dataURL.path) {
                try? FileManager.default.removeItem(at: backupURL)
                try? FileManager.default.copyItem(at: dataURL, to: backupURL)
                protectFile(at: backupURL)
            }
            try encoded.write(to: dataURL, options: [.atomic])
            protectFile(at: dataURL)
            lastSaveError = nil
            WidgetSnapshotWriter.syncSavedHosts(state: self)
            return true
        } catch {
            lastSaveError = LocalizedErrorText.text(for: error)
            return false
        }
    }

    private func protectFile(at url: URL) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600,
             .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path)
    }

    // MARK: - 删除清理（引用 / 凭据 / 小组件一并清）

    /// 删除主机：清密码与独占代理密码、其他主机的跳板引用、
    /// SFTP 收藏、待办引用、生物识别宽限与小组件条目。
    func deleteHost(id: UUID) {
        guard let host = host(id: id) else { return }
        hosts.removeAll { $0.id == id }
        for index in hosts.indices where hosts[index].jumpHostID == id {
            hosts[index].jumpHostID = nil
            hosts[index].updatedAt = Date()
        }
        KeychainStore.shared.delete(KeychainStore.passwordAccount(hostID: id))
        if let proxy = host.proxy,
           !hosts.contains(where: { $0.proxy?.host == proxy.host
               && $0.proxy?.port == proxy.port }) {
            KeychainStore.shared.delete(KeychainStore.proxyPasswordAccount(
                host: proxy.host, port: proxy.port))
        }
        sftpFavorites[id.uuidString] = nil
        if pendingDeepLinkHostID == id { pendingDeepLinkHostID = nil }
        BiometricGate.invalidate(hostID: id)
        WidgetSnapshotStore().removeHosts(ids: [id])
        save()
    }

    /// 删除密钥：清 Keychain 私钥/口令，并解除主机/身份引用
    /// （引用方回退密码认证，避免悬空 keyID 连接时才报错）。
    func deleteKey(id: UUID) {
        keys.removeAll { $0.id == id }
        KeychainStore.shared.delete(KeychainStore.privateKeyAccount(keyID: id))
        KeychainStore.shared.delete(KeychainStore.keyPassphraseAccount(keyID: id))
        for index in hosts.indices where hosts[index].keyID == id {
            hosts[index].keyID = nil
            if hosts[index].authKind == AuthKind.key.rawValue {
                hosts[index].authKind = AuthKind.password.rawValue
            }
            hosts[index].updatedAt = Date()
        }
        for index in identities.indices where identities[index].keyID == id {
            identities[index].keyID = nil
            if identities[index].authKind == AuthKind.key.rawValue {
                identities[index].authKind = AuthKind.password.rawValue
            }
        }
        save()
    }

    /// 删除身份：清身份密码，引用主机回退密码认证。
    func deleteIdentity(id: UUID) {
        identities.removeAll { $0.id == id }
        KeychainStore.shared.delete(
            KeychainStore.identityPasswordAccount(identityID: id))
        for index in hosts.indices where hosts[index].identityID == id {
            hosts[index].identityID = nil
            if hosts[index].authKind == AuthKind.identity.rawValue {
                hosts[index].authKind = AuthKind.password.rawValue
            }
            hosts[index].updatedAt = Date()
        }
        save()
    }

    /// 跳板链校验：缺失/成环返回本地化错误文案，nil 表示可连接。
    /// 连接入口（列表/批量/诊断/ping）统一先查，绝不静默直连。
    func jumpChainError(for host: HostProfile) -> String? {
        switch JumpChainResolver.resolve(host: host, hosts: hosts) {
        case .success:
            return nil
        case .failure(.loop):
            return L10n.t("error.jump.loop")
        case .failure(.missingJumpHost):
            return L10n.tf("error.jump.missing",
                           host.name.isEmpty ? host.hostname : host.name)
        }
    }

    // MARK: - 查询
    func host(id: UUID?) -> HostProfile? {
        guard let id else { return nil }
        return hosts.first { $0.id == id }
    }
    func identity(id: UUID?) -> IdentityProfile? {
        guard let id else { return nil }
        return identities.first { $0.id == id }
    }
    func key(id: UUID?) -> KeyProfile? {
        guard let id else { return nil }
        return keys.first { $0.id == id }
    }
    var groups: [String] {
        Array(Set(hosts.map { $0.group.isEmpty ? "__default__" : $0.group })).sorted()
    }
    func knownHost(hostname: String, port: Int) -> KnownHost? {
        knownHosts.first { $0.hostKey == KnownHost.makeHostKey(hostname: hostname, port: port) }
    }
    func trustHost(hostname: String, port: Int, fingerprint: String, publicKeyData: Data) {
        let key = KnownHost.makeHostKey(hostname: hostname, port: port)
        // 指纹变更后重新信任：保留首次信任时间，更新指纹与最近确认时间。
        let firstSeen = knownHosts.first { $0.hostKey == key }?.firstSeen ?? Date()
        knownHosts.removeAll { $0.hostKey == key }
        knownHosts.append(KnownHost(hostKey: key, fingerprint: fingerprint,
                                    publicKeyData: publicKeyData, firstSeen: firstSeen,
                                    lastSeen: Date()))
        save()
    }
    /// 成功连接后刷新已知主机的最近确认时间（不改指纹）。
    func touchKnownHost(hostname: String, port: Int) {
        let key = KnownHost.makeHostKey(hostname: hostname, port: port)
        guard let idx = knownHosts.firstIndex(where: { $0.hostKey == key }) else { return }
        knownHosts[idx].lastSeen = Date()
        save()
    }
    func markConnected(_ hostID: UUID) {
        if let idx = hosts.firstIndex(where: { $0.id == hostID }) {
            hosts[idx].lastConnectedAt = Date()
            save()
        }
    }
}

/// 错误本地化统一入口：Kit 错误按 localizationKey 取三语文案，
/// 系统错误只给类别文案（原始 localizedDescription 可能含地址/路径，
/// 且语言随系统而非 App 内选择，不直接展示）。
enum LocalizedErrorText {
    static func text(for error: Error) -> String {
        if let kitError = error as? FreeshellKitError {
            if case .cryptoUnsupportedVersion(let version) = kitError {
                return L10n.tf(kitError.localizationKey, version)
            }
            return L10n.t(kitError.localizationKey)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return L10n.t("error.network.offline")
            case .timedOut:
                return L10n.t("error.network.timeout")
            case .cannotFindHost, .dnsLookupFailed:
                return L10n.t("error.network.dns")
            case .userAuthenticationRequired, .userCancelledAuthentication:
                return L10n.t("error.network.auth")
            case .secureConnectionFailed, .serverCertificateUntrusted,
                 .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid:
                return L10n.t("error.network.tls")
            default:
                return L10n.t("error.network.generic")
            }
        }
        if error is DecodingError {
            return L10n.t("error.import.invalid")
        }
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription,
           // FreeshellError 等 App 内错误文案已本地化且不含原始系统文本。
           !(error is NSError) {
            return description
        }
        return L10n.t("common.error")
    }
}
