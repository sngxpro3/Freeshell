import Foundation
import Security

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

    @discardableResult
    func set(_ data: Data, for account: String) -> Bool {
        var query = baseQuery(account)
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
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

    func delete(_ account: String) {
        SecItemDelete(baseQuery(account) as CFDictionary)
    }

    // MARK: - 账号命名
    static func passwordAccount(hostID: UUID) -> String { "host-password-\(hostID.uuidString)" }
    static func identityPasswordAccount(identityID: UUID) -> String { "identity-password-\(identityID.uuidString)" }
    static func privateKeyAccount(keyID: UUID) -> String { "private-key-\(keyID.uuidString)" }
    static func keyPassphraseAccount(keyID: UUID) -> String { "key-passphrase-\(keyID.uuidString)" }
    static let pinHashAccount = "app-pin-hash"
    static let webDAVPasswordAccount = "webdav-password"
    static let exportPasswordHintAccount = "export-password-hint"
}
