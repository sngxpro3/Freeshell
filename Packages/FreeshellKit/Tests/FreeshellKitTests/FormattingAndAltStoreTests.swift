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

    func testDurationTraditionalChinese() {
        let zhHant = Locale(identifier: "zh-Hant")
        XCTAssertEqual(FreeshellFormat.duration(seconds: 90061, locale: zhHant), "1 天 1 小時")
        XCTAssertEqual(FreeshellFormat.duration(seconds: 90061, locale: zhHant, compact: true), "1天1小時")
        XCTAssertEqual(FreeshellFormat.duration(seconds: 120, locale: zhHant), "2 分鐘")
        XCTAssertTrue(FreeshellFormat.isTraditionalChinese(Locale(identifier: "zh-TW")))
        XCTAssertTrue(FreeshellFormat.isTraditionalChinese(Locale(identifier: "zh-HK")))
        XCTAssertFalse(FreeshellFormat.isTraditionalChinese(zh))
        XCTAssertFalse(FreeshellFormat.isTraditionalChinese(en))
    }

    func testEffectiveLanguageCode() {
        // 手动选择优先于系统偏好。
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "zh-Hant", preferredLanguages: ["en-US"]), "zh-Hant")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "zh-Hans", preferredLanguages: ["zh-Hant-TW"]), "zh-Hans")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "en", preferredLanguages: ["zh-Hant-TW"]), "en")
        // 跟随系统：繁体地区/脚本匹配 zh-Hant，其余中文匹配 zh-Hans。
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["zh-Hant-TW"]), "zh-Hant")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["zh-TW"]), "zh-Hant")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["zh-HK"]), "zh-Hant")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["zh-MO"]), "zh-Hant")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["zh-Hans-CN"]), "zh-Hans")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["zh-CN"]), "zh-Hans")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["zh"]), "zh-Hans")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["en-US"]), "en")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["ja-JP", "zh-Hant-TW"]), "zh-Hant")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: ["ja-JP"]), "en")
        XCTAssertEqual(SharedSettings.effectiveLanguageCode(selection: "system", preferredLanguages: []), "en")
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
