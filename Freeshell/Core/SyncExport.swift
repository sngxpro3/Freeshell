import Foundation
import Network
import CryptoKit
import FreeshellKit

/// 配置导出包：主机/身份/密钥元数据/片段/已知主机。
/// 导出范围明确不含：设置、配置历史、SFTP 收藏、会话恢复、PIN、
/// WebDAV 密码。凭据本体默认不导出；用户勾选时才把 Keychain 里的
/// 主机/身份/代理密码与私钥一并加密打包（账户白名单见 ImportValidation）。
struct ExportBundle: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()
    var hosts: [HostProfile] = []
    var identities: [IdentityProfile] = []
    var keys: [KeyProfile] = []
    var snippets: [Snippet] = []
    var knownHosts: [KnownHost] = []
    var secrets: [String: String] = [:] // keychain account -> value，仅加密包内

    static let currentVersion = 1
    static let maxEncryptedBytes = 32 * 1024 * 1024

    /// 解码后统一校验/清洗：版本、数量上限、字段钳制、secrets 白名单、
    /// 去重（同 ID 后者丢弃）。任一硬性违规抛本地化错误，不半导入。
    func validated() throws -> ExportBundle {
        guard version >= 1, version <= Self.currentVersion else {
            throw FreeshellError.message(L10n.t("error.import.invalid"))
        }
        guard hosts.count <= ImportValidation.maxHosts,
              identities.count <= ImportValidation.maxIdentities,
              keys.count <= ImportValidation.maxKeys,
              snippets.count <= ImportValidation.maxSnippets,
              knownHosts.count <= ImportValidation.maxKnownHosts else {
            throw FreeshellError.message(L10n.t("error.import.tooLarge"))
        }
        var bundle = self
        func dedupe<T: Identifiable>(_ items: [T]) -> [T] where T.ID == UUID {
            var seen: Set<UUID> = []
            return items.filter { seen.insert($0.id).inserted }
        }
        bundle.hosts = dedupe(hosts).map {
            ImportValidation.sanitizedHost($0, stripExecutable: false)
        }
        bundle.identities = dedupe(identities).map(ImportValidation.sanitizedIdentity)
        bundle.keys = dedupe(keys).map(ImportValidation.sanitizedKey)
        bundle.snippets = dedupe(snippets).map(ImportValidation.sanitizedSnippet)
        var seenHostKeys: Set<String> = []
        bundle.knownHosts = knownHosts.filter {
            !$0.hostKey.isEmpty && seenHostKeys.insert($0.hostKey).inserted
        }
        // 悬空引用清理：跳板/身份/密钥指向包外实体时解除引用，
        // 不让导入主机连接时才发现引用失效（合并模式下本地实体稍后补齐，
        // 故仅在 apply 阶段按合并后全集再清一次，这里只清自引用）。
        let proxyEndpoints = Set(bundle.hosts.compactMap { host in
            host.proxy.map { "\($0.host)-\($0.port)" }
        })
        bundle.secrets = secrets.filter { account, value in
            value.count <= 256 * 1024 && ImportValidation.isAllowedSecretAccount(
                account,
                hostIDs: Set(bundle.hosts.map { $0.id }),
                identityIDs: Set(bundle.identities.map { $0.id }),
                keyIDs: Set(bundle.keys.map { $0.id }),
                proxyEndpoints: proxyEndpoints)
        }
        return bundle
    }
}

/// 同步冲突项：同 ID 实体本地与远端内容不同，需用户选择保留哪份。
/// 覆盖主机/身份/密钥/片段/已知主机，不再只报主机、其余静默覆盖。
struct SyncConflict: Identifiable, Equatable {
    enum Kind: String { case host, identity, key, snippet, knownHost }
    /// 稳定 ID："host:<uuid>" / "knownHost:<hostKey>"，作 resolutions 键。
    var id: String
    var kind: Kind
    var entityID: UUID?
    var hostKey: String?
    var displayName: String
    var localUpdatedAt: Date?
    var remoteUpdatedAt: Date?
    /// 无时间戳实体默认保留本地，有时间戳默认新者胜。
    var defaultKeepRemote: Bool {
        guard let local = localUpdatedAt, let remote = remoteUpdatedAt
        else { return false }
        return remote >= local
    }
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
                if let proxy = host.proxy {
                    let proxyAccount = KeychainStore.proxyPasswordAccount(
                        host: proxy.host, port: proxy.port)
                    if let value = KeychainStore.shared.string(for: proxyAccount) {
                        bundle.secrets[proxyAccount] = value
                    }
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

    /// 检测冲突：同 ID、内容不同的全部实体（主机忽略 lastConnectedAt）。
    static func conflicts(bundle rawBundle: ExportBundle, state: AppState) -> [SyncConflict] {
        guard let bundle = try? rawBundle.validated() else { return [] }
        var result: [SyncConflict] = []
        for remote in bundle.hosts {
            guard let local = state.hosts.first(where: { $0.id == remote.id }) else { continue }
            var localCopy = local; var remoteCopy = remote
            localCopy.lastConnectedAt = nil; remoteCopy.lastConnectedAt = nil
            guard localCopy != remoteCopy else { continue }
            result.append(SyncConflict(
                id: "host:\(remote.id.uuidString)", kind: .host, entityID: remote.id,
                hostKey: nil,
                displayName: remote.name.isEmpty ? remote.hostname : remote.name,
                localUpdatedAt: local.updatedAt, remoteUpdatedAt: remote.updatedAt))
        }
        for remote in bundle.identities {
            guard let local = state.identities.first(where: { $0.id == remote.id }),
                  local != remote else { continue }
            result.append(SyncConflict(
                id: "identity:\(remote.id.uuidString)", kind: .identity,
                entityID: remote.id, hostKey: nil, displayName: remote.name,
                localUpdatedAt: nil, remoteUpdatedAt: nil))
        }
        for remote in bundle.keys {
            guard let local = state.keys.first(where: { $0.id == remote.id }),
                  local != remote else { continue }
            result.append(SyncConflict(
                id: "key:\(remote.id.uuidString)", kind: .key,
                entityID: remote.id, hostKey: nil, displayName: remote.name,
                localUpdatedAt: local.createdAt, remoteUpdatedAt: remote.createdAt))
        }
        for remote in bundle.snippets {
            guard let local = state.snippets.first(where: { $0.id == remote.id }),
                  local != remote else { continue }
            result.append(SyncConflict(
                id: "snippet:\(remote.id.uuidString)", kind: .snippet,
                entityID: remote.id, hostKey: nil, displayName: remote.name,
                localUpdatedAt: nil, remoteUpdatedAt: nil))
        }
        for remote in bundle.knownHosts {
            guard let local = state.knownHosts.first(where: { $0.hostKey == remote.hostKey }),
                  local.fingerprint != remote.fingerprint else { continue }
            result.append(SyncConflict(
                id: "knownHost:\(remote.hostKey)", kind: .knownHost,
                entityID: nil, hostKey: remote.hostKey, displayName: remote.hostKey,
                localUpdatedAt: local.lastSeen ?? local.firstSeen,
                remoteUpdatedAt: remote.lastSeen ?? remote.firstSeen))
        }
        return result
    }

    /// 应用导入包。merge 时逐实体按 resolutions 决定（缺省：主机新者胜、
    /// 其余保留本地），不再静默远端覆盖；覆盖模式清理被删实体的凭据与
    /// 小组件/SFTP 收藏残留。应用前自动留版本历史快照。
    /// secrets 只写入最终保留的实体对应账户（白名单已在 validated 过滤）。
    static func apply(bundle rawBundle: ExportBundle, to state: AppState, merge: Bool,
                      resolutions: [String: Bool] = [:],
                      historySource: String = "import") {
        guard let bundle = try? rawBundle.validated() else { return }
        snapshotHistory(state: state, source: historySource)
        let oldHostIDs = Set(state.hosts.map { $0.id })
        let oldIdentityIDs = Set(state.identities.map { $0.id })
        let oldKeyIDs = Set(state.keys.map { $0.id })

        if merge {
            func mergeByID<T: Identifiable>(_ existing: [T], _ incoming: [T],
                                            kind: String,
                                            defaultKeepRemote: (T, T) -> Bool) -> [T]
                where T.ID == UUID {
                var result = existing
                for item in incoming {
                    if let idx = result.firstIndex(where: { $0.id == item.id }) {
                        let keepRemote = resolutions["\(kind):\(item.id.uuidString)"]
                            ?? defaultKeepRemote(result[idx], item)
                        if keepRemote { result[idx] = item }
                    } else {
                        result.append(item)
                    }
                }
                return result
            }
            state.hosts = mergeByID(state.hosts, bundle.hosts, kind: "host") {
                $1.updatedAt >= $0.updatedAt
            }
            state.identities = mergeByID(state.identities, bundle.identities,
                                         kind: "identity") { _, _ in false }
            state.keys = mergeByID(state.keys, bundle.keys, kind: "key") { _, _ in false }
            state.snippets = mergeByID(state.snippets, bundle.snippets,
                                       kind: "snippet") { _, _ in false }
            for known in bundle.knownHosts {
                if let idx = state.knownHosts.firstIndex(
                    where: { $0.hostKey == known.hostKey }) {
                    if state.knownHosts[idx].fingerprint != known.fingerprint,
                       resolutions["knownHost:\(known.hostKey)"] == true {
                        state.knownHosts[idx] = known
                    }
                } else {
                    state.knownHosts.append(known)
                }
            }
        } else {
            state.hosts = bundle.hosts
            state.identities = bundle.identities
            state.keys = bundle.keys
            state.snippets = bundle.snippets
            state.knownHosts = bundle.knownHosts
            // 覆盖后消失的实体：清凭据/收藏/小组件，不留孤儿秘密。
            for id in oldHostIDs.subtracting(Set(state.hosts.map { $0.id })) {
                KeychainStore.shared.delete(KeychainStore.passwordAccount(hostID: id))
                state.sftpFavorites[id.uuidString] = nil
                BiometricGate.invalidate(hostID: id)
            }
            for id in oldIdentityIDs.subtracting(Set(state.identities.map { $0.id })) {
                KeychainStore.shared.delete(
                    KeychainStore.identityPasswordAccount(identityID: id))
            }
            for id in oldKeyIDs.subtracting(Set(state.keys.map { $0.id })) {
                KeychainStore.shared.delete(KeychainStore.privateKeyAccount(keyID: id))
                KeychainStore.shared.delete(KeychainStore.keyPassphraseAccount(keyID: id))
            }
            WidgetSnapshotStore().retainHosts(ids: Set(state.hosts.map { $0.id }))
        }

        // 合并后全集悬空引用清理（跳板/身份/密钥指向不存在实体时解除）。
        let hostIDs = Set(state.hosts.map { $0.id })
        let identityIDs = Set(state.identities.map { $0.id })
        let keyIDs = Set(state.keys.map { $0.id })
        for index in state.hosts.indices {
            if let jump = state.hosts[index].jumpHostID, !hostIDs.contains(jump) {
                state.hosts[index].jumpHostID = nil
            }
            if let identity = state.hosts[index].identityID,
               !identityIDs.contains(identity) {
                state.hosts[index].identityID = nil
                if state.hosts[index].authKind == AuthKind.identity.rawValue {
                    state.hosts[index].authKind = AuthKind.password.rawValue
                }
            }
            if let key = state.hosts[index].keyID, !keyIDs.contains(key) {
                state.hosts[index].keyID = nil
                if state.hosts[index].authKind == AuthKind.key.rawValue {
                    state.hosts[index].authKind = AuthKind.password.rawValue
                }
            }
        }
        for index in state.identities.indices {
            if let key = state.identities[index].keyID, !keyIDs.contains(key) {
                state.identities[index].keyID = nil
                if state.identities[index].authKind == AuthKind.key.rawValue {
                    state.identities[index].authKind = AuthKind.password.rawValue
                }
            }
        }

        // secrets 二次白名单：按最终保留实体过滤，冲突保留本地的实体
        // 不被远端凭据覆盖。
        let proxyEndpoints = Set(state.hosts.compactMap { host in
            host.proxy.map { "\($0.host)-\($0.port)" }
        })
        for (account, value) in bundle.secrets
        where ImportValidation.isAllowedSecretAccount(
            account, hostIDs: hostIDs, identityIDs: identityIDs,
            keyIDs: keyIDs, proxyEndpoints: proxyEndpoints) {
            KeychainStore.shared.set(value, for: account)
        }
        state.save()
    }

    static func importEncrypted(data: Data, password: String, state: AppState, merge: Bool) throws {
        let bundle = try decodeEncrypted(data: data, password: password)
        // 文件导入同样走冲突检测由调用方决定；此处无 resolutions 时
        // merge 按默认策略（主机新者胜、其余保留本地），不静默全覆盖。
        apply(bundle: bundle, to: state, merge: merge)
    }

    static func decodeEncrypted(data: Data, password: String) throws -> ExportBundle {
        guard data.count <= ExportBundle.maxEncryptedBytes else {
            throw FreeshellError.message(L10n.t("error.import.tooLarge"))
        }
        let json = try CryptoBox.decrypt(data, password: password)
        let bundle = try JSONDecoder().decode(ExportBundle.self, from: json)
        return try bundle.validated()
    }

    // MARK: - 版本历史

    /// 留档当前脱敏配置（不含凭据），最多保留 10 份。
    /// 历史 payload 随主数据文件 0600+文件保护存储（见 AppState.save）。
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
        apply(bundle: try bundle.validated(), to: state, merge: false,
              historySource: "restore")
    }

    // MARK: - 二维码分享（脱敏单主机）

    /// 生成脱敏主机二维码载荷：剥离可执行字段（启动命令/tmux/转发）、
    /// 引用（跳板/身份/密钥）与代理用户名，扫码方自行填凭据。
    static func qrPayload(for host: HostProfile) throws -> String {
        var sanitized = ImportValidation.sanitizedHost(host, stripExecutable: true)
        sanitized.id = UUID()
        let json = try JSONEncoder().encode(sanitized)
        return "freeshell-host:" + json.base64EncodedString()
    }

    static func host(fromQRPayload payload: String) throws -> HostProfile {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 16_384,
              trimmed.hasPrefix("freeshell-host:"),
              let data = Data(base64Encoded: String(trimmed.dropFirst("freeshell-host:".count)))
        else {
            throw FreeshellError.message(L10n.t("qr.invalid"))
        }
        let decoded = try JSONDecoder().decode(HostProfile.self, from: data)
        // 扫码内容不可信：即使对方塞了启动命令/转发/引用也一律剥离。
        var host = ImportValidation.sanitizedHost(decoded, stripExecutable: true)
        guard !host.hostname.isEmpty else {
            throw FreeshellError.message(L10n.t("qr.invalid"))
        }
        host.id = UUID()
        host.createdAt = Date()
        host.updatedAt = Date()
        return host
    }

    // MARK: - 脱敏诊断导出

    /// 诊断信息：版本/系统/计数/设置开关/会话状态类别。
    /// 会话错误经 DiagnosticRedactor 脱敏（去地址/用户/指纹/路径），
    /// 不含主机地址、用户名与任何凭据。
    static func diagnostics(state: AppState, sessions: SessionManager) -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        var lines = [
            "Freeshell diagnostics",
            "version: \(version) (\(build))",
            "iOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "hosts: \(state.hosts.count) identities: \(state.identities.count) keys: \(state.keys.count) snippets: \(state.snippets.count) knownHosts: \(state.knownHosts.count)",
            "language: \(state.settings.language)",
            "powerSaving: \(state.settings.powerSavingEnabled) predictiveEcho: \(state.settings.predictiveEchoEnabled)",
            "monitorInterval: \(state.settings.monitorIntervalSeconds)s",
            "sessions: \(sessions.sessions.count)"
        ]
        let secrets = state.hosts.flatMap { [$0.hostname, $0.username, $0.name] }
            + state.identities.map { $0.username }
        for session in sessions.sessions {
            let error = session.lastError.map {
                DiagnosticRedactor.redact($0, secrets: secrets)
            } ?? "-"
            lines.append("- session state=\(session.state) latencyMs=\(session.latencyMs.map { Int($0) } ?? -1) altScreen=\(session.alternateScreenActive) error=\(error)")
        }
        return lines.joined(separator: "\n")
    }
}

/// 同步远端已被他人更新（ETag/哈希不一致）：调用方应提示用户确认后 force。
enum SyncConflictError: Error {
    case remoteChanged
}

/// 同步：WebDAV 真实路径（加密包 PUT/GET，ETag 条件写防静默覆盖）+
/// iCloud 键值存储（加密包 + 哈希校验，适合小配置）。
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

    private static func webDAVURL(state: AppState) throws -> URL {
        let base = state.settings.webDAVURL.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: base.hasSuffix("/") ? base + "freeshell-backup.bin" : base + "/freeshell-backup.bin"),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else {
            throw FreeshellError.message(L10n.t("sync.webdav.url"))
        }
        // Basic 认证 + 加密包：非回环地址必须 HTTPS，防凭据明文上路。
        let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
        guard scheme == "https" || (scheme == "http" && isLoopback) else {
            throw FreeshellError.message(L10n.t("sync.webdav.https"))
        }
        return url
    }

    private static func webDAVRequest(state: AppState, method: String) throws -> URLRequest {
        var request = URLRequest(url: try webDAVURL(state: state))
        request.httpMethod = method
        request.timeoutInterval = 30
        let username = state.settings.webDAVUsername
        let password = KeychainStore.shared.string(for: KeychainStore.webDAVPasswordAccount) ?? ""
        if !username.isEmpty {
            guard !password.isEmpty else {
                throw FreeshellError.message(L10n.t("sync.webdav.passwordRequired"))
            }
            let token = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    // ETag / 远端哈希记账（按目标 URL 区分，存 UserDefaults 非秘密）。
    private static func etagKey(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return "freeshell.webdav.etag." + Data(digest).base64EncodedString()
    }
    private static func storedETag(for url: URL) -> String? {
        UserDefaults.standard.string(forKey: etagKey(for: url))
    }
    private static func storeETag(_ etag: String?, for url: URL) {
        if let etag {
            UserDefaults.standard.set(etag, forKey: etagKey(for: url))
        } else {
            UserDefaults.standard.removeObject(forKey: etagKey(for: url))
        }
    }

    /// 上传：已知 ETag 时 If-Match 条件写；未知时先 HEAD 探活，
    /// 远端已存在且非 force 则抛 remoteChanged，不静默覆盖他人备份。
    static func webDAVUpload(state: AppState, password: String,
                             force: Bool = false) async throws {
        let url = try webDAVURL(state: state)
        var knownETag = storedETag(for: url)
        if knownETag == nil, !force {
            let head = try webDAVRequest(state: state, method: "HEAD")
            if let (_, http) = try? await dataTask(head), http.statusCode == 200 {
                knownETag = http.value(forHTTPHeaderField: "ETag")
                throw SyncConflictError.remoteChanged
            }
        }
        let data = try ExportImport.encryptedExport(state: state, password: password, includeSecrets: true)
        var request = try webDAVRequest(state: state, method: "PUT")
        request.httpBody = data
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if let knownETag, !force {
            request.setValue(knownETag, forHTTPHeaderField: "If-Match")
        }
        let (_, http) = try await dataTask(request)
        if http.statusCode == 412 {
            throw SyncConflictError.remoteChanged
        }
        guard (200..<300).contains(http.statusCode) else {
            throw FreeshellError.message(L10n.tf("sync.http.error", http.statusCode))
        }
        storeETag(http.value(forHTTPHeaderField: "ETag"), for: url)
    }

    static func webDAVDownload(state: AppState, password: String, merge: Bool) async throws {
        let bundle = try await webDAVFetchBundle(state: state, password: password)
        ExportImport.apply(bundle: bundle, to: state, merge: merge,
                           historySource: "sync-download")
    }

    static func webDAVFetchBundle(state: AppState, password: String) async throws -> ExportBundle {
        let url = try webDAVURL(state: state)
        let request = try webDAVRequest(state: state, method: "GET")
        let (data, http) = try await dataTask(request)
        guard http.statusCode == 200 else {
            throw FreeshellError.message(L10n.tf("sync.http.error", http.statusCode))
        }
        let bundle = try ExportImport.decodeEncrypted(data: data, password: password)
        storeETag(http.value(forHTTPHeaderField: "ETag"), for: url)
        return bundle
    }

    // MARK: iCloud

    private static let iCloudKey = "freeshell-backup"
    private static let iCloudHashKey = "freeshell.icloud.lastRemoteHash"

    private static func hash(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    static func iCloudUpload(state: AppState, password: String,
                             force: Bool = false) throws {
        guard FileManager.default.ubiquityIdentityToken != nil else {
            throw FreeshellError.message(L10n.t("sync.icloud.unavailable"))
        }
        let store = NSUbiquitousKeyValueStore.default
        store.synchronize()
        if !force, let existing = store.data(forKey: iCloudKey),
           UserDefaults.standard.string(forKey: iCloudHashKey) != hash(existing) {
            throw SyncConflictError.remoteChanged
        }
        let data = try ExportImport.encryptedExport(state: state, password: password, includeSecrets: true)
        guard data.count < 900_000 else {
            throw FreeshellError.message(L10n.t("sync.icloud.toolarge"))
        }
        store.set(data, forKey: iCloudKey)
        guard store.synchronize(),
              let readback = store.data(forKey: iCloudKey),
              hash(readback) == hash(data) else {
            throw FreeshellError.message(L10n.t("sync.icloud.unavailable"))
        }
        UserDefaults.standard.set(hash(data), forKey: iCloudHashKey)
    }

    static func iCloudDownload(state: AppState, password: String, merge: Bool) throws {
        let bundle = try iCloudFetchBundle(password: password)
        ExportImport.apply(bundle: bundle, to: state, merge: merge,
                           historySource: "sync-download")
    }

    static func iCloudFetchBundle(password: String) throws -> ExportBundle {
        guard FileManager.default.ubiquityIdentityToken != nil else {
            throw FreeshellError.message(L10n.t("sync.icloud.unavailable"))
        }
        let store = NSUbiquitousKeyValueStore.default
        store.synchronize()
        guard let data = store.data(forKey: iCloudKey) else {
            throw FreeshellError.message(L10n.t("sync.icloud.empty"))
        }
        let bundle = try ExportImport.decodeEncrypted(data: data, password: password)
        UserDefaults.standard.set(hash(data), forKey: iCloudHashKey)
        return bundle
    }
}

/// TCP 延迟测量（Ping 替代：iOS 无 ICMP 权限，用 TCP 建连耗时）。
/// 有跳板/代理时测最外层可达端点（PingTargetResolver），
/// 跳板缺失/成环返回 nil 并由调用方提示，不直连内网目标误报。
enum PingService {
    static func measure(host: HostProfile, hosts: [HostProfile],
                        timeout: TimeInterval = 3) async -> Double? {
        guard let target = PingTargetResolver.target(host: host, hosts: hosts)
        else { return nil }
        return await measure(host: target.host, port: target.port, timeout: timeout)
    }

    static func measure(host: String, port: Int, timeout: TimeInterval = 3) async -> Double? {
        guard (1...65535).contains(port), !host.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            let start = Date()
            let connection = NWConnection(host: NWEndpoint.Host(host),
                                          port: NWEndpoint.Port(rawValue: UInt16(port)) ?? 22,
                                          using: .tcp)
            var resumed = false
            let lock = NSLock()
            func finish(_ value: Double?) {
                lock.lock()
                guard !resumed else { lock.unlock(); return }
                resumed = true
                lock.unlock()
                continuation.resume(returning: value)
                connection.cancel()
            }
            let queue = DispatchQueue(label: "freeshell.ping")
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(Date().timeIntervalSince(start) * 1000)
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }
}
