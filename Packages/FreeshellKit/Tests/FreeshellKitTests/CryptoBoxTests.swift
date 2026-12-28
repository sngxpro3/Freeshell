import XCTest
@testable import FreeshellKit

final class CryptoBoxTests: XCTestCase {
    // 测试用低迭代数加速；生产默认 310000。
    private let fastIterations = 20_000

    func testRoundTrip() throws {
        let plain = Data("hello freeshell".utf8)
        let encrypted = try CryptoBox.encrypt(plain, password: "correct horse", iterations: fastIterations)
        XCTAssertTrue(CryptoBox.isEncryptedExport(encrypted))
        XCTAssertNotEqual(encrypted, plain)
        let decrypted = try CryptoBox.decrypt(encrypted, password: "correct horse")
        XCTAssertEqual(decrypted, plain)
    }

    func testWrongPasswordThrows() throws {
        let encrypted = try CryptoBox.encrypt(Data("secret".utf8), password: "right", iterations: fastIterations)
        XCTAssertThrowsError(try CryptoBox.decrypt(encrypted, password: "wrong")) { error in
            XCTAssertEqual(error as? FreeshellKitError, .cryptoAuthenticationFailed)
        }
    }

    func testTamperedDataThrows() throws {
        var encrypted = try CryptoBox.encrypt(Data("secret".utf8), password: "pw", iterations: fastIterations)
        encrypted[encrypted.count - 1] ^= 0xFF
        XCTAssertThrowsError(try CryptoBox.decrypt(encrypted, password: "pw"))
    }

    func testInvalidFormatThrows() {
        XCTAssertThrowsError(try CryptoBox.decrypt(Data("plain text".utf8), password: "pw")) { error in
            XCTAssertEqual(error as? FreeshellKitError, .cryptoInvalidFormat)
        }
    }

    func testEmptyPasswordThrows() {
        XCTAssertThrowsError(try CryptoBox.encrypt(Data("x".utf8), password: "", iterations: fastIterations)) { error in
            XCTAssertEqual(error as? FreeshellKitError, .cryptoEmptyPassword)
        }
    }

    func testCodableRoundTrip() throws {
        let payload = SyncPayload(hosts: [HostProfile(name: "web", hostname: "example.com", username: "alice")],
                                  snippets: [Snippet(name: "logs", command: "tail -f {{path}}", variables: ["path"])])
        let encrypted = try CryptoBox.encrypt(payload, password: "pw", iterations: fastIterations)
        let restored = try CryptoBox.decrypt(SyncPayload.self, from: encrypted, password: "pw")
        XCTAssertEqual(restored.hosts.count, 1)
        XCTAssertEqual(restored.hosts[0].name, "web")
        XCTAssertEqual(restored.snippets[0].variables, ["path"])
    }

    func testSamePlaintextEncryptsDifferently() throws {
        let a = try CryptoBox.encrypt(Data("same".utf8), password: "pw", iterations: fastIterations)
        let b = try CryptoBox.encrypt(Data("same".utf8), password: "pw", iterations: fastIterations)
        XCTAssertNotEqual(a, b) // 随机盐 + 随机 nonce
    }
}
