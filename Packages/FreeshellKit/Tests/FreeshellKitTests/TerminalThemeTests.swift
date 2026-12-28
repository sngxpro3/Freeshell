import XCTest
@testable import FreeshellKit

final class TerminalThemeTests: XCTestCase {
    func testResolveHostOverridesGlobal() {
        let resolved = TerminalThemeCatalog.resolve(hostThemeID: "dracula",
                                                    globalThemeID: "paper")
        XCTAssertEqual(resolved.id, "dracula")
    }

    func testResolveEmptyHostFollowsGlobal() {
        let resolved = TerminalThemeCatalog.resolve(hostThemeID: "",
                                                    globalThemeID: "matrix")
        XCTAssertEqual(resolved.id, "matrix")
    }

    func testResolveUnknownHostFallsBackToGlobal() {
        let resolved = TerminalThemeCatalog.resolve(hostThemeID: "deleted-import",
                                                    globalThemeID: "solarized")
        XCTAssertEqual(resolved.id, "solarized")
    }

    func testResolveUnknownGlobalFallsBackToMidnight() {
        let resolved = TerminalThemeCatalog.resolve(hostThemeID: "",
                                                    globalThemeID: "nope")
        XCTAssertEqual(resolved.id, "midnight")
    }

    func testBuiltInsAreValidAndComplete() {
        for theme in TerminalThemeCatalog.builtIns {
            XCTAssertTrue(theme.isValidForImport, theme.id)
            XCTAssertEqual(theme.ansiColors.count, 16, theme.id)
        }
    }

    func testCustomThemeOverridesBuiltInAndResolves() {
        var custom = TerminalThemeCatalog.builtIns[0]
        custom.background = "#112233"
        let resolved = TerminalThemeCatalog.resolve(hostThemeID: "midnight",
                                                    globalThemeID: "paper",
                                                    custom: [custom])
        XCTAssertEqual(resolved.background, "#112233")
    }

    func testPaletteCodableRoundTrip() throws {
        let palette = TerminalThemeCatalog.builtIns[1]
        let data = try JSONEncoder().encode(palette)
        let decoded = try JSONDecoder().decode(TerminalThemePalette.self, from: data)
        XCTAssertEqual(decoded, palette)
    }

    func testHostThemeIDPersistenceRoundTrip() throws {
        var host = HostProfile(name: "a", hostname: "example.com")
        host.themeID = ""
        var decoded = try JSONDecoder().decode(
            HostProfile.self, from: JSONEncoder().encode(host))
        XCTAssertEqual(decoded.themeID, "")
        host.themeID = "dracula"
        decoded = try JSONDecoder().decode(
            HostProfile.self, from: JSONEncoder().encode(host))
        XCTAssertEqual(decoded.themeID, "dracula")
    }

    func testHexNormalization() {
        XCTAssertEqual(TerminalThemePalette.normalizedHex("#abc"), "#AABBCC")
        XCTAssertEqual(TerminalThemePalette.normalizedHex("282a36"), "#282A36")
        XCTAssertEqual(TerminalThemePalette.normalizedHex("#282A36FF"), "#282A36")
        XCTAssertNil(TerminalThemePalette.normalizedHex("#12"))
        XCTAssertNil(TerminalThemePalette.normalizedHex("nothex"))
        let rgb = TerminalThemePalette.rgbComponents("#FF8000")
        XCTAssertEqual(rgb?.red, 255)
        XCTAssertEqual(rgb?.green, 128)
        XCTAssertEqual(rgb?.blue, 0)
    }
}

final class TerminalOutputScannerTests: XCTestCase {
    func testBellVsOSCTerminator() {
        let scanner = TerminalOutputScanner()
        XCTAssertEqual(scanner.scan(ArraySlice([0x07])), [.bell])
        // OSC 以 BEL 终止，不应误报响铃
        let osc = Array("\u{1B}]0;title\u{07}".utf8)
        XCTAssertEqual(scanner.scan(ArraySlice(osc)), [])
    }

    func testOSC7Directory() {
        let scanner = TerminalOutputScanner()
        let bytes = Array("\u{1B}]7;file://host/home/user/my%20dir\u{07}".utf8)
        XCTAssertEqual(scanner.scan(ArraySlice(bytes)),
                       [.currentDirectory("/home/user/my dir")])
    }

    func testOSC133LifecycleAcrossChunks() {
        let scanner = TerminalOutputScanner()
        var events: [TerminalOutputScanner.Event] = []
        events += scanner.scan(ArraySlice(Array("\u{1B}]133;A\u{07}prompt ".utf8)))
        events += scanner.scan(ArraySlice(Array("\u{1B}]133;B\u{07}ls\r\n".utf8)))
        events += scanner.scan(ArraySlice(Array("\u{1B}]133;C\u{07}output".utf8)))
        // D 分两段到达
        events += scanner.scan(ArraySlice(Array("\u{1B}]133;D;".utf8)))
        events += scanner.scan(ArraySlice(Array("3\u{07}".utf8)))
        XCTAssertEqual(events, [.promptStart, .commandStart, .commandExecuted,
                                .commandFinished(exitCode: 3)])
    }

    func testAlternateScreen() {
        let scanner = TerminalOutputScanner()
        XCTAssertEqual(scanner.scan(ArraySlice(Array("\u{1B}[?1049h".utf8))),
                       [.alternateScreen(active: true)])
        XCTAssertEqual(scanner.scan(ArraySlice(Array("\u{1B}[?1049l".utf8))),
                       [.alternateScreen(active: false)])
    }

    func testOSC777Notify() {
        let scanner = TerminalOutputScanner()
        let bytes = Array("\u{1B}]777;notify;Done;build ok\u{07}".utf8)
        XCTAssertEqual(scanner.scan(ArraySlice(bytes)),
                       [.notify(title: "Done", body: "build ok")])
    }
}

final class ByteRingBufferTests: XCTestCase {
    func testAppendAndWrap() {
        var ring = ByteRingBuffer(capacity: 8)
        ring.append([1, 2, 3, 4, 5])
        XCTAssertEqual(ring.snapshot(), [1, 2, 3, 4, 5])
        ring.append([6, 7, 8, 9, 10])
        XCTAssertEqual(ring.snapshot(), [3, 4, 5, 6, 7, 8, 9, 10])
        XCTAssertEqual(ring.count, 8)
    }

    func testOversizedAppendKeepsTail() {
        var ring = ByteRingBuffer(capacity: 4)
        ring.append([1, 2])
        ring.append([3, 4, 5, 6, 7, 8])
        XCTAssertEqual(ring.snapshot(), [5, 6, 7, 8])
    }
}

final class PrivateKeyPublicExtractorTests: XCTestCase {
    private func sshString(_ data: Data) -> Data {
        var length = UInt32(data.count).bigEndian
        var out = Data()
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(data)
        return out
    }

    func testOpenSSHBlobExtraction() {
        var publicBlob = sshString(Data("ssh-rsa".utf8))
        publicBlob += sshString(Data([0x01, 0x00, 0x01]))
        publicBlob += sshString(Data(repeating: 0xAB, count: 256))
        var der = Data("openssh-key-v1\0".utf8)
        der += sshString(Data("none".utf8))
        der += sshString(Data("none".utf8))
        der += sshString(Data())
        var nkeys = UInt32(1).bigEndian
        withUnsafeBytes(of: &nkeys) { der.append(contentsOf: $0) }
        der += sshString(publicBlob)
        der += sshString(Data(repeating: 0x00, count: 32))
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n"
            + der.base64EncodedString()
            + "\n-----END OPENSSH PRIVATE KEY-----"
        let line = PrivateKeyPublicExtractor.publicKeyLine(fromPrivateKeyText: pem)
        XCTAssertEqual(line, "ssh-rsa \(publicBlob.base64EncodedString())")
    }

    func testRSAPEMExtraction() {
        // SEQUENCE { INTEGER 0, INTEGER n=0xC001, INTEGER e=65537 }
        let der = Data([0x30, 0x0D,
                        0x02, 0x01, 0x00,
                        0x02, 0x03, 0x00, 0xC0, 0x01,
                        0x02, 0x03, 0x01, 0x00, 0x01])
        let pem = "-----BEGIN RSA PRIVATE KEY-----\n"
            + der.base64EncodedString()
            + "\n-----END RSA PRIVATE KEY-----"
        let line = PrivateKeyPublicExtractor.publicKeyLine(fromPrivateKeyText: pem)
        XCTAssertTrue(line?.hasPrefix("ssh-rsa ") ?? false)
    }
}
