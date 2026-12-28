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
