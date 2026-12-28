import Foundation
import Network
import FreeshellKit

/// 配置导出包：主机/身份/密钥元数据/片段/已知主机。
/// 凭据本体默认不导出；用户勾选时才把 Keychain 里的密码/私钥一并加密打包。
struct ExportBundle: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()
    var hosts: [HostProfile] = []
    var identities: [IdentityProfile] = []
    var keys: [KeyProfile] = []
    var snippets: [Snippet] = []
    var knownHosts: [KnownHost] = []
    var secrets: [String: String] = [:] // keychain account -> value，仅加密包内
}

enum ExportImport {
    static func makeBundle(state: AppState, includeSecrets: Bool) -> ExportBundle {
        var bundle = ExportBundle(hosts: state.hosts, identities: state.identities,
                                  keys: state.keys, snippets: state.snippets,
                                  knownHosts: state.knownHosts)
        if includeSecrets {
            for host in state.hosts {
                let account = KeychainStore.passwordAccount(hostID: host.id)
                if let value = KeychainStore.shared.string(for: account) {
                    bundle.secrets[account] = value
                }
            }
            for identity in state.identities {
                let account = KeychainStore.identityPasswordAccount(identityID: identity.id)
                if let value = KeychainStore.shared.string(for: account) {
                    bundle.secrets[account] = value
                }
            }
            for key in state.keys {
                for account in [KeychainStore.privateKeyAccount(keyID: key.id),
                                KeychainStore.keyPassphraseAccount(keyID: key.id)] {
                    if let value = KeychainStore.shared.string(for: account) {
                        bundle.secrets[account] = value
                    }
                }
            }
        }
        return bundle
    }

    static func encryptedExport(state: AppState, password: String, includeSecrets: Bool) throws -> Data {
        let bundle = makeBundle(state: state, includeSecrets: includeSecrets)
        let json = try JSONEncoder().encode(bundle)
        return try CryptoBox.encrypt(json, password: password)
    }

    static func apply(bundle: ExportBundle, to state: AppState, merge: Bool) {
        if merge {
            func mergeByID<T: Identifiable>(_ existing: [T], _ incoming: [T]) -> [T] where T.ID == UUID {
                var result = existing
                for item in incoming {
                    if let idx = result.firstIndex(where: { $0.id == item.id }) {
                        result[idx] = item
                    } else {
                        result.append(item)
                    }
                }
                return result
            }
            state.hosts = mergeByID(state.hosts, bundle.hosts)
            state.identities = mergeByID(state.identities, bundle.identities)
            state.keys = mergeByID(state.keys, bundle.keys)
            state.snippets = mergeByID(state.snippets, bundle.snippets)
            for known in bundle.knownHosts where !state.knownHosts.contains(where: { $0.hostKey == known.hostKey }) {
                state.knownHosts.append(known)
            }
        } else {
            state.hosts = bundle.hosts
            state.identities = bundle.identities
            state.keys = bundle.keys
            state.snippets = bundle.snippets
            state.knownHosts = bundle.knownHosts
        }
        for (account, value) in bundle.secrets {
            KeychainStore.shared.set(value, for: account)
        }
        state.save()
    }

    static func importEncrypted(data: Data, password: String, state: AppState, merge: Bool) throws {
        let json = try CryptoBox.decrypt(data, password: password)
        let bundle = try JSONDecoder().decode(ExportBundle.self, from: json)
        apply(bundle: bundle, to: state, merge: merge)
    }
}

/// 同步：WebDAV 真实路径（加密包 PUT/GET）+ iCloud 键值存储（加密包，适合小配置）。
/// SyncProvider 接口在 FreeshellKit 预留，这里是两个实现。
enum SyncService {
    private static func dataTask(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            URLSession.shared.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let http = response as? HTTPURLResponse {
                    continuation.resume(returning: (data ?? Data(), http))
                } else {
                    continuation.resume(throwing: FreeshellError.message(L10n.t("sync.badresponse")))
                }
            }.resume()
        }
    }

    private static func webDAVRequest(state: AppState, method: String) throws -> URLRequest {
        let base = state.settings.webDAVURL.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: base.hasSuffix("/") ? base + "freeshell-backup.bin" : base + "/freeshell-backup.bin") else {
            throw FreeshellError.message(L10n.t("sync.webdav.url"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let username = state.settings.webDAVUsername
        let password = KeychainStore.shared.string(for: KeychainStore.webDAVPasswordAccount) ?? ""
        if !username.isEmpty {
            let token = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func webDAVUpload(state: AppState, password: String) async throws {
        let data = try ExportImport.encryptedExport(state: state, password: password, includeSecrets: true)
        var request = try webDAVRequest(state: state, method: "PUT")
        request.httpBody = data
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, http) = try await dataTask(request)
        guard (200..<300).contains(http.statusCode) else {
            throw FreeshellError.message(L10n.tf("sync.http.error", http.statusCode))
        }
    }

    static func webDAVDownload(state: AppState, password: String, merge: Bool) async throws {
        let request = try webDAVRequest(state: state, method: "GET")
        let (data, http) = try await dataTask(request)
        guard http.statusCode == 200 else {
            throw FreeshellError.message(L10n.tf("sync.http.error", http.statusCode))
        }
        try ExportImport.importEncrypted(data: data, password: password, state: state, merge: merge)
    }

    static func iCloudUpload(state: AppState, password: String) throws {
        let data = try ExportImport.encryptedExport(state: state, password: password, includeSecrets: true)
        guard data.count < 900_000 else {
            throw FreeshellError.message(L10n.t("sync.icloud.toolarge"))
        }
        NSUbiquitousKeyValueStore.default.set(data, forKey: "freeshell-backup")
        NSUbiquitousKeyValueStore.default.synchronize()
    }

    static func iCloudDownload(state: AppState, password: String, merge: Bool) throws {
        NSUbiquitousKeyValueStore.default.synchronize()
        guard let data = NSUbiquitousKeyValueStore.default.data(forKey: "freeshell-backup") else {
            throw FreeshellError.message(L10n.t("sync.icloud.empty"))
        }
        try ExportImport.importEncrypted(data: data, password: password, state: state, merge: merge)
    }
}

/// TCP 延迟测量（Ping 替代：iOS 无 ICMP 权限，用 TCP 建连耗时）。
enum PingService {
    static func measure(host: String, port: Int, timeout: TimeInterval = 3) async -> Double? {
        await withCheckedContinuation { continuation in
            let start = Date()
            let connection = NWConnection(host: NWEndpoint.Host(host),
                                          port: NWEndpoint.Port(rawValue: UInt16(port)) ?? 22,
                                          using: .tcp)
            var resumed = false
            let queue = DispatchQueue(label: "freeshell.ping")
            connection.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume(returning: Date().timeIntervalSince(start) * 1000)
                    connection.cancel()
                case .failed, .cancelled:
                    resumed = true
                    continuation.resume(returning: nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: nil)
                connection.cancel()
            }
        }
    }
}
