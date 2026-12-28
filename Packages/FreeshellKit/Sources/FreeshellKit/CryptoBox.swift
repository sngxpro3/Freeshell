import Foundation
import CryptoKit
import CommonCrypto
import Security

/// 加密导出：AES-256-GCM + PBKDF2-HMAC-SHA256 强 KDF。
///
/// 文件格式（大端）：
///   魔数 "FSHB" (4B) | 版本 (1B, 当前 1) | PBKDF2 迭代数 (4B) | 盐长度 (1B) | 盐 (16B) |
///   AES.GCM sealed box combined（nonce 12B + 密文 + tag 16B）
/// 解密时校验魔数/版本/长度，GCM tag 校验失败（密码错或被篡改）抛 cryptoAuthenticationFailed。
public enum CryptoBox {
    /// 当前格式版本。
    public static let currentVersion: UInt8 = 1
    /// 默认 PBKDF2 迭代数（≥210000，兼顾 iOS 设备耗时）。
    public static let defaultIterations = 310_000
    /// 解密时允许的迭代数上限，防恶意文件造成超长 KDF。
    static let maxIterations = 5_000_000
    static let magic: [UInt8] = Array("FSHB".utf8)
    static let saltLength = 16
    static let keyLength = 32

    /// 加密任意数据。
    public static func encrypt(_ data: Data, password: String, iterations: Int = defaultIterations) throws -> Data {
        guard !password.isEmpty else { throw FreeshellKitError.cryptoEmptyPassword }
        let salt = try randomBytes(count: saltLength)
        let key = try deriveKey(password: password, salt: salt, iterations: iterations)
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(data, using: SymmetricKey(data: key))
        } catch {
            throw FreeshellKitError.cryptoAuthenticationFailed
        }
        guard let combined = sealed.combined else { throw FreeshellKitError.cryptoInvalidFormat }

        var out = Data()
        out.append(contentsOf: magic)
        out.append(currentVersion)
        var iterationsBE = UInt32(iterations).bigEndian
        withUnsafeBytes(of: &iterationsBE) { out.append(contentsOf: $0) }
        out.append(UInt8(salt.count))
        out.append(salt)
        out.append(combined)
        return out
    }

    /// 解密。格式不对抛 cryptoInvalidFormat，版本不支持抛 cryptoUnsupportedVersion，
    /// 密码错误/数据篡改抛 cryptoAuthenticationFailed。
    public static func decrypt(_ data: Data, password: String) throws -> Data {
        guard !password.isEmpty else { throw FreeshellKitError.cryptoEmptyPassword }
        let bytes = [UInt8](data)
        // 头部最小长度：魔数4 + 版本1 + 迭代4 + 盐长1 = 10。
        guard bytes.count > 10, Array(bytes[0..<4]) == magic else {
            throw FreeshellKitError.cryptoInvalidFormat
        }
        let version = bytes[4]
        guard version == currentVersion else {
            throw FreeshellKitError.cryptoUnsupportedVersion(Int(version))
        }
        let iterations = Int(bytes[5]) << 24 | Int(bytes[6]) << 16 | Int(bytes[7]) << 8 | Int(bytes[8])
        guard iterations >= 10_000, iterations <= maxIterations else {
            throw FreeshellKitError.cryptoInvalidFormat
        }
        let saltLen = Int(bytes[9])
        let headerLength = 10 + saltLen
        // sealed combined 至少 nonce12 + tag16。
        guard saltLen >= 8, bytes.count > headerLength + 28 else {
            throw FreeshellKitError.cryptoInvalidFormat
        }
        let salt = Data(bytes[10..<headerLength])
        let combined = Data(bytes[headerLength...])
        let key = try deriveKey(password: password, salt: salt, iterations: iterations)
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: SymmetricKey(data: key))
        } catch {
            throw FreeshellKitError.cryptoAuthenticationFailed
        }
    }

    /// 加密 Codable 值（先 JSON 编码，日期 ISO8601）。
    public static func encrypt<T: Encodable>(_ value: T, password: String, iterations: Int = defaultIterations) throws -> Data {
        let json = try JSONCoding.makeEncoder().encode(value)
        return try encrypt(json, password: password, iterations: iterations)
    }

    /// 解密并解码为 Codable 值。
    public static func decrypt<T: Decodable>(_ type: T.Type, from data: Data, password: String) throws -> T {
        let json = try decrypt(data, password: password)
        do {
            return try JSONCoding.makeDecoder().decode(type, from: json)
        } catch {
            throw FreeshellKitError.cryptoInvalidFormat
        }
    }

    /// 判断数据是否像 Freeshell 加密导出（只看魔数）。
    public static func isEncryptedExport(_ data: Data) -> Bool {
        data.count > 4 && Array([UInt8](data.prefix(4))) == magic
    }

    // MARK: - 内部

    static func deriveKey(password: String, salt: Data, iterations: Int) throws -> Data {
        var derived = [UInt8](repeating: 0, count: keyLength)
        let status: Int32 = password.withCString { passwordPtr in
            salt.withUnsafeBytes { rawBuffer in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     passwordPtr,
                                     password.utf8.count,
                                     rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                     salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                     UInt32(iterations),
                                     &derived,
                                     derived.count)
            }
        }
        guard status == kCCSuccess else { throw FreeshellKitError.cryptoAuthenticationFailed }
        return Data(derived)
    }

    static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw FreeshellKitError.cryptoRandomFailure }
        return Data(bytes)
    }
}
