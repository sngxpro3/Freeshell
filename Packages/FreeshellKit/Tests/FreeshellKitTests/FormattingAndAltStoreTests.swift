import XCTest
@testable import FreeshellKit

final class FormattingAndAltStoreTests: XCTestCase {
    private let zh = Locale(identifier: "zh-Hans")
    private let en = Locale(identifier: "en_US")

    func testBytes() {
        XCTAssertEqual(FreeshellFormat.bytes(UInt64(512), locale: en), "512 B")
        XCTAssertEqual(FreeshellFormat.bytes(UInt64(1536), locale: en), "1.5 KB")
        XCTAssertEqual(FreeshellFormat.bytes(UInt64(1024 * 1024), locale: zh), "1 MB")
    }

    func testRateAndPercent() {
        XCTAssertEqual(FreeshellFormat.rate(bytesPerSecond: 1536, locale: en), "1.5 KB/s")
        XCTAssertEqual(FreeshellFormat.percent(42.4, locale: en), "42%")
        XCTAssertEqual(FreeshellFormat.percent(42.5, fractionDigits: 1, locale: zh), "42.5%")
    }

    func testDurationChinese() {
        XCTAssertEqual(FreeshellFormat.duration(seconds: 90061, locale: zh), "1 天 1 小时")
        XCTAssertEqual(FreeshellFormat.duration(seconds: 90061, locale: zh, compact: true), "1天1小时")
        XCTAssertEqual(FreeshellFormat.duration(seconds: 45, locale: zh), "45 秒")
    }

    func testDurationEnglish() {
        XCTAssertEqual(FreeshellFormat.duration(seconds: 90061, locale: en), "1 day 1 hour")
        XCTAssertEqual(FreeshellFormat.duration(seconds: 90061, locale: en, compact: true), "1d 1h")
        XCTAssertEqual(FreeshellFormat.duration(seconds: 120, locale: en), "2 minutes")
    }

    func testAltStoreSourceJSON() throws {
        let source = AltStoreSource.freeshell(version: "1.0.0", buildVersion: "1",
                                              downloadURL: "https://example.com/Freeshell.ipa",
                                              size: 12_345_678)
        let data = try source.jsonData()
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(object?["name"] as? String, "Freeshell")
        XCTAssertEqual(object?["identifier"] as? String, "com.sngxpro3.freeshell.source")
        let apps = object?["apps"] as? [[String: Any]]
        XCTAssertEqual(apps?.first?["bundleIdentifier"] as? String, "com.sngxpro3.freeshell")
        let versions = apps?.first?["versions"] as? [[String: Any]]
        XCTAssertEqual(versions?.first?["version"] as? String, "1.0.0")
        XCTAssertEqual(versions?.first?["minOSVersion"] as? String, "14.0")
        XCTAssertEqual(versions?.first?["size"] as? Int, 12_345_678)
        // size 未知时省略字段，JSON 仍合法且可回读。
        let noSize = AltStoreSource.freeshell(version: "1.0.1", buildVersion: "2",
                                              downloadURL: "https://example.com/Freeshell.ipa")
        let noSizeData = try noSize.jsonData()
        let noSizeObject = try JSONSerialization.jsonObject(with: noSizeData) as? [String: Any]
        let noSizeVersions = (noSizeObject?["apps"] as? [[String: Any]])?.first?["versions"] as? [[String: Any]]
        XCTAssertNil(noSizeVersions?.first?["size"])
        XCTAssertEqual(try JSONDecoder().decode(AltStoreSource.self, from: noSizeData), noSize)
        // 可回读为结构体。
        let decoded = try JSONDecoder().decode(AltStoreSource.self, from: data)
        XCTAssertEqual(decoded, source)
    }
}
