import Foundation
import Security
import FreeshellKit

/// 凭据只存 Keychain：密码、私钥、密码短语、同步密码、PIN 哈希。
/// 永不写入 JSON 配置、永不打日志。
final class KeychainStore {
    static let shared = KeychainStore()
    private let service = "com.sngxpro3.freeshell"

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    @discardableResult
    func set(_ value: String, for account: String) -> Bool {
        set(Data(value.utf8), for: account)
    }

    /// update-or-add：先更新已有条目，不存在才新增；并发下新增撞
    /// errSecDuplicateItem 时回退更新。旧实现先删后加，进程被杀/加失败
    /// 会把原凭据弄丢。
    @discardableResult
    func set(_ data: Data, for account: String) -> Bool {
        let query = baseQuery(account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary,
                                         attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }
        var addQuery = query
        for (key, value) in attributes { addQuery[key] = value }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess { return true }
        if addStatus == errSecDuplicateItem {
            return SecItemUpdate(query as CFDictionary,
                                 attributes as CFDictionary) == errSecSuccess
        }
        return false
    }

    func data(for account: String) -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    func string(for account: String) -> String? {
        data(for: account).flatMap { String(data: $0, encoding: .utf8) }
    }

    @discardableResult
    func delete(_ account: String) -> Bool {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - 账号命名
    static func passwordAccount(hostID: UUID) -> String { "host-password-\(hostID.uuidString)" }
    static func identityPasswordAccount(identityID: UUID) -> String { "identity-password-\(identityID.uuidString)" }
    static func privateKeyAccount(keyID: UUID) -> String { "private-key-\(keyID.uuidString)" }
    static func keyPassphraseAccount(keyID: UUID) -> String { "key-passphrase-\(keyID.uuidString)" }
    static func proxyPasswordAccount(host: String, port: Int) -> String {
        "proxy-password-\(host)-\(port)"
    }
    static func proxyPasswordAccount(hostID: UUID) -> String {
        "proxy-password-host-\(hostID.uuidString)"
    }
    static let pinHashAccount = "app-pin-hash"
    static let pinAttemptsAccount = "app-pin-attempts"
    static let webDAVPasswordAccount = "webdav-password"
    static let exportPasswordHintAccount = "export-password-hint"
}

/// 应用 PIN 校验：慢 KDF（PBKDF2+盐）+ 失败退避（状态存 Keychain，
/// 重启 App 不清零）。旧版裸 SHA256 记录校验成功后自动迁移为 v2。
enum PinVerifier {
    enum Result: Equatable {
        case success
        case wrong
        case locked(until: Date)
        case notSet
    }

    private struct Attempts: Codable {
        var failures: Int = 0
        var lockedUntil: TimeInterval = 0
    }

    static var isSet: Bool {
        KeychainStore.shared.string(for: KeychainStore.pinHashAccount) != nil
    }

    /// 设置/更换 PIN（调用方负责先校验当前 PIN 或生物识别）。
    @discardableResult
    static func setPIN(_ pin: String) -> Bool {
        guard pin.count >= 4, pin.allSatisfy({ $0.isNumber }),
              let record = PinKDF.makeRecord(pin: pin) else { return false }
        guard KeychainStore.shared.set(record, for: KeychainStore.pinHashAccount)
        else { return false }
        resetAttempts()
        return true
    }

    static func verify(_ pin: String, now: Date = Date()) -> Result {
        guard let record = KeychainStore.shared.string(
            for: KeychainStore.pinHashAccount) else { return .notSet }
        var attempts = loadAttempts()
        if attempts.lockedUntil > now.timeIntervalSince1970 {
            return .locked(until: Date(timeIntervalSince1970: attempts.lockedUntil))
        }
        if PinKDF.verify(pin: pin, record: record) {
            if PinKDF.isLegacyRecord(record),
               let migrated = PinKDF.makeRecord(pin: pin) {
                KeychainStore.shared.set(migrated,
                                         for: KeychainStore.pinHashAccount)
            }
            resetAttempts()
            return .success
        }
        attempts.failures += 1
        let backoff = PinKDF.backoffSeconds(failures: attempts.failures)
        attempts.lockedUntil = backoff > 0
            ? now.timeIntervalSince1970 + backoff : 0
        saveAttempts(attempts)
        if backoff > 0 {
            return .locked(until: Date(timeIntervalSince1970: attempts.lockedUntil))
        }
        return .wrong
    }

    private static func loadAttempts() -> Attempts {
        guard let data = KeychainStore.shared.data(
                for: KeychainStore.pinAttemptsAccount),
              let decoded = try? JSONDecoder().decode(Attempts.self, from: data)
        else { return Attempts() }
        return decoded
    }

    private static func saveAttempts(_ attempts: Attempts) {
        if let data = try? JSONEncoder().encode(attempts) {
            KeychainStore.shared.set(data, for: KeychainStore.pinAttemptsAccount)
        }
    }

    private static func resetAttempts() {
        KeychainStore.shared.delete(KeychainStore.pinAttemptsAccount)
    }
}
