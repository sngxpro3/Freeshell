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
    var language: String = "system" // system / zh-Hans / en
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
    }
}

struct AppData: Codable {
    var hosts: [HostProfile] = []
    var identities: [IdentityProfile] = []
    var keys: [KeyProfile] = []
    var snippets: [Snippet] = []
    var knownHosts: [KnownHost] = []
    var settings: AppSettings = AppSettings()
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

    private var dataURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return dir.appendingPathComponent("freeshell-data.json")
    }

    init() {
        load()
        if snippets.isEmpty {
            // 默认片段按系统语言种子化；之后是用户数据，不随界面语言切换改名。
            let zh = (Locale.preferredLanguages.first ?? "en").hasPrefix("zh")
            snippets = [
                Snippet(name: zh ? "查看磁盘" : "Disk Usage", command: "df -h", group: zh ? "系统" : "System", variables: []),
                Snippet(name: zh ? "查看内存" : "Memory", command: "free -h", group: zh ? "系统" : "System", variables: []),
                Snippet(name: zh ? "Docker 容器" : "Docker Containers", command: "docker ps -a", group: "Docker", variables: []),
                Snippet(name: zh ? "跟随日志" : "Tail Log", command: "tail -f {{path}}", group: zh ? "日志" : "Logs", variables: ["path"]),
                Snippet(name: zh ? "重启服务" : "Restart Service", command: "systemctl restart {{service}}", group: zh ? "系统" : "System", variables: ["service"])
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
        let code: String
        switch settings.language {
        case "zh-Hans": code = "zh-Hans"
        case "en": code = "en"
        default:
            code = (Locale.preferredLanguages.first ?? "en").hasPrefix("zh") ? "zh-Hans" : "en"
        }
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        return .main
    }

    func load() {
        guard let data = try? Data(contentsOf: dataURL),
              let decoded = try? JSONDecoder().decode(AppData.self, from: data) else { return }
        hosts = decoded.hosts
        identities = decoded.identities
        keys = decoded.keys
        snippets = decoded.snippets
        knownHosts = decoded.knownHosts
        settings = decoded.settings
    }

    func save() {
        let data = AppData(hosts: hosts, identities: identities, keys: keys,
                           snippets: snippets, knownHosts: knownHosts, settings: settings)
        guard let encoded = try? JSONEncoder().encode(data) else { return }
        let tmp = dataURL.appendingPathExtension("tmp")
        try? encoded.write(to: tmp, options: .atomic)
        _ = try? FileManager.default.replaceItemAt(dataURL, withItemAt: tmp)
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
        knownHosts.first { $0.hostKey == "\(hostname):\(port)" }
    }
    func trustHost(hostname: String, port: Int, fingerprint: String, publicKeyData: Data) {
        let key = "\(hostname):\(port)"
        knownHosts.removeAll { $0.hostKey == key }
        knownHosts.append(KnownHost(hostKey: key, fingerprint: fingerprint,
                                    publicKeyData: publicKeyData, firstSeen: Date()))
        save()
    }
    func markConnected(_ hostID: UUID) {
        if let idx = hosts.firstIndex(where: { $0.id == hostID }) {
            hosts[idx].lastConnectedAt = Date()
            save()
        }
    }
}
