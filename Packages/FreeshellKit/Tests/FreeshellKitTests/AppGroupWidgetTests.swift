import XCTest
@testable import FreeshellKit

/// App Group 自动适配、基础快照、采样策略与空状态文案键三语存在性。
final class AppGroupWidgetTests: XCTestCase {

    // MARK: - 组选择纯逻辑

    func testSelectPrefersDefaultGroupWhenReadWrite() {
        let selected = AppGroupResolver.select(
            candidates: ["group.com.example.other",
                         WidgetSnapshotStore.defaultAppGroupID],
            readWrite: ["group.com.example.other",
                        WidgetSnapshotStore.defaultAppGroupID])
        XCTAssertEqual(selected, WidgetSnapshotStore.defaultAppGroupID)
    }

    func testSelectFallsBackToCertifiedGroupWhenDefaultUnauthorized() {
        // lcsign 场景：默认组未授权（不可读写），改用证书已授权组。
        let selected = AppGroupResolver.select(
            candidates: [WidgetSnapshotStore.defaultAppGroupID,
                         "group.com.example.freeshell"],
            readWrite: ["group.com.example.freeshell"])
        XCTAssertEqual(selected, "group.com.example.freeshell")
    }

    func testSelectIsDeterministicRegardlessOfCandidateOrder() {
        let candidates = ["group.zzz.example", "group.aaa.example",
                          "group.mmm.freeshell"]
        let readWrite = Set(candidates)
        let forward = AppGroupResolver.select(
            candidates: candidates, readWrite: readWrite)
        let reversed = AppGroupResolver.select(
            candidates: Array(candidates.reversed()), readWrite: readWrite)
        XCTAssertEqual(forward, reversed)
        // 含 freeshell 的组优先于字典序更小的无关组。
        XCTAssertEqual(forward, "group.mmm.freeshell")
    }

    func testSelectLexicographicAmongUnrelatedGroups() {
        let selected = AppGroupResolver.select(
            candidates: ["group.zzz.example", "group.aaa.example"],
            readWrite: ["group.zzz.example", "group.aaa.example"])
        XCTAssertEqual(selected, "group.aaa.example")
    }

    func testSelectReturnsNilWhenNothingReadWrite() {
        XCTAssertNil(AppGroupResolver.select(
            candidates: [WidgetSnapshotStore.defaultAppGroupID],
            readWrite: []))
        XCTAssertNil(AppGroupResolver.select(candidates: [], readWrite: []))
    }

    func testCandidateGroupsIncludeDefaultDerivedAndRemembered() {
        let candidates = AppGroupResolver.candidateGroups(
            certified: ["group.com.example.certified", "group.com.example.certified",
                        "bad group", ""],
            remembered: "group.com.example.remembered",
            bundleID: "com.example.freeshell.widget")
        XCTAssertTrue(candidates.contains("group.com.example.certified"))
        XCTAssertTrue(candidates.contains(WidgetSnapshotStore.defaultAppGroupID))
        XCTAssertTrue(candidates.contains("group.com.example.freeshell.widget"))
        XCTAssertTrue(candidates.contains("group.com.example.freeshell"))
        XCTAssertTrue(candidates.contains("group.com.example.remembered"))
        XCTAssertFalse(candidates.contains("bad group"))
        XCTAssertEqual(candidates.count, Set(candidates).count)
    }

    // MARK: - 描述文件解析

    func testParseProvisionEntitlementsGroups() {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>Entitlements</key><dict>
        <key>com.apple.security.application-groups</key>
        <array><string>group.com.example.one</string>\
        <string>group.com.example.two</string></array>
        </dict></dict></plist>
        """
        // 模拟 CMS 包裹：plist 前后有二进制噪声。
        var data = Data([0x30, 0x82, 0x00, 0x10])
        data.append(Data(plist.utf8))
        data.append(Data([0x00, 0xFF, 0x01]))
        XCTAssertEqual(
            AppGroupResolver.applicationGroups(fromProvisionData: data),
            ["group.com.example.one", "group.com.example.two"])
    }

    func testParseEntitlementsPlistDirectly() {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>com.apple.security.application-groups</key>
        <array><string>group.com.example.direct</string></array>
        </dict></plist>
        """
        XCTAssertEqual(
            AppGroupResolver.applicationGroups(
                fromProvisionData: Data(plist.utf8)),
            ["group.com.example.direct"])
    }

    func testParseGarbageReturnsEmpty() {
        XCTAssertEqual(
            AppGroupResolver.applicationGroups(
                fromProvisionData: Data("not a provision".utf8)),
            [])
        XCTAssertEqual(
            AppGroupResolver.applicationGroups(fromProvisionData: Data()),
            [])
    }

    // MARK: - 基础快照合并与落盘

    private func host(_ name: String, favorite: Bool = false,
                      sortIndex: Int = 0) -> HostProfile {
        HostProfile(name: name, hostname: "\(name).example.com",
                    isFavorite: favorite, sortIndex: sortIndex)
    }

    func testBasicHostOnlineWithoutMetrics() {
        let now = Date()
        let merged = WidgetSnapshotStore.mergingBasicHost(
            into: nil, host: host("web"), online: true, now: now)
        XCTAssertEqual(merged.hosts.count, 1)
        XCTAssertEqual(merged.hosts.first?.name, "web")
        XCTAssertEqual(merged.hosts.first?.online, true)
        XCTAssertNil(merged.hosts.first?.cpuPercent)
        XCTAssertEqual(merged.generatedAt, now)
    }

    func testBasicOfflinePreservesMetricsReconnectClearsThem() {
        let profile = host("web")
        let sampled = WidgetSnapshot(generatedAt: Date(), hosts: [
            WidgetHostSnapshot(id: profile.id, name: "web",
                               hostname: profile.hostname, online: true,
                               cpuPercent: 42, memoryPercent: 63)
        ])
        let offline = WidgetSnapshotStore.mergingBasicHost(
            into: sampled, host: profile, online: false)
        XCTAssertEqual(offline.hosts.first?.online, false)
        XCTAssertEqual(offline.hosts.first?.cpuPercent, 42)

        // 离线 -> 在线是新会话，旧指标清除，等低频采样补齐。
        let reconnected = WidgetSnapshotStore.mergingBasicHost(
            into: offline, host: profile, online: true)
        XCTAssertEqual(reconnected.hosts.first?.online, true)
        XCTAssertNil(reconnected.hosts.first?.cpuPercent)
    }

    func testSyncBasicHostsRemovesDeletedAndKeepsOnlineWhenUnspecified() {
        let web = host("web", sortIndex: 1)
        let db = host("db", favorite: true, sortIndex: 9)
        let gone = host("gone")
        let existing = WidgetSnapshot(generatedAt: Date(), hosts: [
            WidgetHostSnapshot(id: web.id, name: "web", online: true,
                               cpuPercent: 10),
            WidgetHostSnapshot(id: gone.id, name: "gone", online: true)
        ])
        let merged = WidgetSnapshotStore.mergingBasicHosts(
            into: existing, hosts: [web, db], onlineHostIDs: nil)
        // 已删主机移除；收藏优先排序；未指定在线集合时保留在线标记。
        XCTAssertEqual(merged.hosts.map { $0.id }, [db.id, web.id])
        XCTAssertEqual(merged.hosts.last?.online, true)
        XCTAssertEqual(merged.hosts.last?.cpuPercent, 10)
        XCTAssertEqual(merged.hosts.first?.online, false)

        let marked = WidgetSnapshotStore.mergingBasicHosts(
            into: merged, hosts: [web, db], onlineHostIDs: [db.id])
        XCTAssertEqual(marked.hosts.first?.online, true)
        XCTAssertEqual(marked.hosts.last?.online, false)
    }

    func testBasicSnapshotStoreWriteAndLoad() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("freeshell-widget-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetSnapshotStore(overrideDirectory: directory)
        let profile = host("web")
        XCTAssertTrue(store.upsertBasicHost(profile, online: true))
        XCTAssertEqual(store.load()?.hosts.first?.name, "web")
        XCTAssertEqual(store.load()?.hosts.first?.online, true)

        XCTAssertTrue(store.syncBasicHosts([profile], onlineHostIDs: []))
        XCTAssertEqual(store.load()?.hosts.first?.online, false)

        XCTAssertTrue(store.syncBasicHosts([]))
        XCTAssertEqual(store.load()?.hosts.count, 0)
    }

    // MARK: - 采样策略

    func testSamplingPolicyIntervals() {
        // 监控页高频不变。
        XCTAssertEqual(WidgetSamplingPolicy.interval(
            base: 2, fullMode: true, powerSaving: false), 2)
        XCTAssertEqual(WidgetSamplingPolicy.interval(
            base: 2, fullMode: true, powerSaving: true), 6)
        // 非监控页低频，省电再降频。
        XCTAssertEqual(WidgetSamplingPolicy.interval(
            base: 2, fullMode: false, powerSaving: false), 60)
        XCTAssertEqual(WidgetSamplingPolicy.interval(
            base: 2, fullMode: false, powerSaving: true), 180)
        XCTAssertTrue(WidgetSamplingPolicy.shouldRunHeavyScript(
            round: 3, fullMode: true))
        XCTAssertTrue(WidgetSamplingPolicy.shouldRunHeavyScript(
            round: 1, fullMode: false))
        XCTAssertFalse(WidgetSamplingPolicy.shouldRunHeavyScript(
            round: 2, fullMode: false))
    }

    // MARK: - 空状态 / 自检文案键三语存在

    func testWidgetLocalizationKeysExistInAllLanguages() throws {
        // Tests/FreeshellKitTests -> 仓库根目录（向上 4 级）。
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<4 { root = root.deletingLastPathComponent() }
        let languages = ["zh-Hans", "zh-Hant", "en"]
        for language in languages {
            let widgetStrings = root
                .appendingPathComponent("FreeshellWidget")
                .appendingPathComponent("\(language).lproj")
                .appendingPathComponent("Localizable.strings")
            let appStrings = root
                .appendingPathComponent("Freeshell/Resources")
                .appendingPathComponent("\(language).lproj")
                .appendingPathComponent("Localizable.strings")
            guard FileManager.default.fileExists(atPath: widgetStrings.path),
                  FileManager.default.fileExists(atPath: appStrings.path)
            else {
                throw XCTSkip("strings files not present in this checkout")
            }
            let widgetText = try String(contentsOf: widgetStrings,
                                        encoding: .utf8)
            for key in WidgetLocalizationKeys.emptyStateKeys {
                XCTAssertTrue(widgetText.contains("\"\(key)\""),
                              "\(language) widget strings missing \(key)")
            }
            let appText = try String(contentsOf: appStrings, encoding: .utf8)
            for key in WidgetLocalizationKeys.settingsSelfCheckKeys {
                XCTAssertTrue(appText.contains("\"\(key)\""),
                              "\(language) app strings missing \(key)")
            }
        }
    }
}
