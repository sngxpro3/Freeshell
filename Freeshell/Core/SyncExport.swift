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

/// 同步冲突项：同 ID 主机本地与远端内容不同，需用户选择保留哪份。
struct SyncConflict: Identifiable, Equatable {
    var id: UUID
    var hostName: String
    var localUpdatedAt: Date
    var remoteUpdatedAt: Date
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

    /// 检测冲突：同 ID、内容不同（忽略 lastConnectedAt 差异）的主机。
    static func conflicts(bundle: ExportBundle, state: AppState) -> [SyncConflict] {
        bundle.hosts.compactMap { remote in
            guard let local = state.hosts.first(where: { $0.id == remote.id }) else {
                return nil
            }
            var localCopy = local
            var remoteCopy = remote
            localCopy.lastConnectedAt = nil
            remoteCopy.lastConnectedAt = nil
            guard localCopy != remoteCopy else { return nil }
            return SyncConflict(
                id: remote.id,
                hostName: remote.name.isEmpty ? remote.hostname : remote.name,
                localUpdatedAt: local.updatedAt,
                remoteUpdatedAt: remote.updatedAt)
        }
    }

    /// 应用导入包。merge 时主机按 updatedAt 新者胜，resolutions 可逐台覆盖
    /// （true=保留远端，false=保留本地）；应用前自动留版本历史快照。
    static func apply(bundle: ExportBundle, to state: AppState, merge: Bool,
                      resolutions: [UUID: Bool] = [:],
                      historySource: String = "import") {
        snapshotHistory(state: state, source: historySource)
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
            var mergedHosts = state.hosts
            for remote in bundle.hosts {
                if let idx = mergedHosts.firstIndex(where: { $0.id == remote.id }) {
                    let keepRemote = resolutions[remote.id]
                        ?? (remote.updatedAt >= mergedHosts[idx].updatedAt)
                    if keepRemote {
                        mergedHosts[idx] = remote
                    }
                } else {
                    mergedHosts.append(remote)
                }
            }
            state.hosts = mergedHosts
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
        let bundle = try decodeEncrypted(data: data, password: password)
        apply(bundle: bundle, to: state, merge: merge)
    }

    static func decodeEncrypted(data: Data, password: String) throws -> ExportBundle {
        let json = try CryptoBox.decrypt(data, password: password)
        return try JSONDecoder().decode(ExportBundle.self, from: json)
    }

    // MARK: - 版本历史

    /// 留档当前脱敏配置（不含凭据），最多保留 10 份。
    static func snapshotHistory(state: AppState, source: String) {
        let bundle = makeBundle(state: state, includeSecrets: false)
        guard let json = try? JSONEncoder().encode(bundle),
              let payload = String(data: json, encoding: .utf8) else { return }
        state.configHistory.insert(
            ConfigSnapshot(date: Date(), source: source, payload: payload), at: 0)
        if state.configHistory.count > 10 {
            state.configHistory.removeLast(state.configHistory.count - 10)
        }
    }

    /// 从版本历史恢复（覆盖式，恢复前再留一份当前快照）。
    static func restore(snapshot: ConfigSnapshot, to state: AppState) throws {
        guard let data = snapshot.payload.data(using: .utf8) else {
            throw FreeshellError.message(L10n.t("sync.history.invalid"))
        }
        let bundle = try JSONDecoder().decode(ExportBundle.self, from: data)
        apply(bundle: bundle, to: state, merge: false, historySource: "restore")
    }

    // MARK: - 二维码分享（脱敏单主机）

    /// 生成脱敏主机二维码载荷：不含密码/私钥/代理密码，扫码方需自行填凭据。
    static func qrPayload(for host: HostProfile) throws -> String {
        var sanitized = host
        sanitized.id = UUID()
        sanitized.lastConnectedAt = nil
        if sanitized.proxy != nil {
            sanitized.proxy?.username = ""
        }
        let json = try JSONEncoder().encode(sanitized)
        return "freeshell-host:" + json.base64EncodedString()
    }

    static func host(fromQRPayload payload: String) throws -> HostProfile {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("freeshell-host:"),
              let data = Data(base64Encoded: String(trimmed.dropFirst("freeshell-host:".count)))
        else {
            throw FreeshellError.message(L10n.t("qr.invalid"))
        }
        var host = try JSONDecoder().decode(HostProfile.self, from: data)
        host.id = UUID()
        host.updatedAt = Date()
        return host
    }

    // MARK: - 脱敏诊断导出

    /// 诊断信息：版本/系统/主机数/会话状态/设置开关，绝不含凭据与主机地址。
    static func diagnostics(state: AppState, sessions: SessionManager) -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        var lines = [
            "Freeshell diagnostics",
            "version: \(version) (\(build))",
            "iOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "hosts: \(state.hosts.count) identities: \(state.identities.count) keys: \(state.keys.count) snippets: \(state.snippets.count)",
            "theme: \(state.settings.defaultThemeID) customThemes: \(state.settings.customThemes.count)",
            "language: \(state.settings.language)",
            "powerSaving: \(state.settings.powerSavingEnabled) predictiveEcho: \(state.settings.predictiveEchoEnabled)",
            "monitorInterval: \(state.settings.monitorIntervalSeconds)s",
            "sessions: \(sessions.sessions.count)"
        ]
        for session in sessions.sessions {
            lines.append("- session state=\(session.state) latencyMs=\(session.latencyMs.map { Int($0) } ?? -1) altScreen=\(session.alternateScreenActive) error=\(session.lastError ?? "-")")
        }
        return lines.joined(separator: "\n")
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
        let bundle = try await webDAVFetchBundle(state: state, password: password)
        ExportImport.apply(bundle: bundle, to: state, merge: merge,
                           historySource: "sync-download")
    }

    static func webDAVFetchBundle(state: AppState, password: String) async throws -> ExportBundle {
        let request = try webDAVRequest(state: state, method: "GET")
        let (data, http) = try await dataTask(request)
        guard http.statusCode == 200 else {
            throw FreeshellError.message(L10n.tf("sync.http.error", http.statusCode))
        }
        return try ExportImport.decodeEncrypted(data: data, password: password)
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
        let bundle = try iCloudFetchBundle(password: password)
        ExportImport.apply(bundle: bundle, to: state, merge: merge,
                           historySource: "sync-download")
    }

    static func iCloudFetchBundle(password: String) throws -> ExportBundle {
        NSUbiquitousKeyValueStore.default.synchronize()
        guard let data = NSUbiquitousKeyValueStore.default.data(forKey: "freeshell-backup") else {
            throw FreeshellError.message(L10n.t("sync.icloud.empty"))
        }
        return try ExportImport.decodeEncrypted(data: data, password: password)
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
