import XCTest
@testable import FreeshellKit

final class JSONStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FreeshellKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testFileHostStoreRoundTrip() throws {
        let store = FileHostStore(directory: tempDir)
        let host = HostProfile(name: "web", hostname: "example.com", port: 2222, username: "alice",
                               group: "prod", tags: ["web"], isFavorite: true,
                               forwards: [ForwardRule(kind: "local", bindPort: 8080,
                                                      targetHost: "127.0.0.1", targetPort: 80)])
        try store.saveHosts([host])
        try store.saveSnippets([Snippet(name: "logs", command: "tail -f {{path}}", variables: ["path"])])
        try store.saveKnownHosts([KnownHost(hostKey: "example.com:2222", fingerprint: "SHA256:abc")])

        // 新实例从磁盘读回。
        let reopened = FileHostStore(directory: tempDir)
        let hosts = try reopened.loadHosts()
        XCTAssertEqual(hosts.count, 1)
        XCTAssertEqual(hosts[0].name, "web")
        XCTAssertEqual(hosts[0].port, 2222)
        XCTAssertEqual(hosts[0].forwards.first?.bindPort, 8080)
        XCTAssertEqual(try reopened.loadSnippets().first?.variables, ["path"])
        XCTAssertEqual(try reopened.loadKnownHosts().first?.fingerprint, "SHA256:abc")
        XCTAssertTrue(try reopened.loadIdentities().isEmpty)
    }

    func testCorruptedMainFallsBackToBackup() throws {
        let store = JSONFileStore(directory: tempDir)
        try store.save(["v1"], fileName: "items.json")
        try store.save(["v2"], fileName: "items.json") // 此时 .bak 为 v1
        // 模拟主文件损坏。
        try Data("{{{ not json".utf8).write(to: tempDir.appendingPathComponent("items.json"))
        let loaded = store.load([String].self, fileName: "items.json", defaultValue: [])
        XCTAssertEqual(loaded, ["v1"])
    }

    func testMissingFileReturnsDefault() {
        let store = JSONFileStore(directory: tempDir)
        XCTAssertEqual(store.load([String].self, fileName: "nope.json", defaultValue: ["d"]), ["d"])
    }

    func testPayloadSaveLoad() throws {
        let store = FileHostStore(directory: tempDir)
        let payload = SyncPayload(hosts: [HostProfile(name: "a", hostname: "a.example.com")],
                                  keys: [KeyProfile(name: "main", kind: "ed25519", fingerprint: "SHA256:x")])
        try store.savePayload(payload)
        let loaded = try store.loadPayload()
        XCTAssertEqual(loaded.hosts.first?.name, "a")
        XCTAssertEqual(loaded.keys.first?.kind, "ed25519")
    }

    func testWidgetSnapshotStoreFallbackDirectory() throws {
        let store = WidgetSnapshotStore(overrideDirectory: tempDir)
        XCTAssertNil(store.load())
        let snapshot = WidgetSnapshot(hosts: [WidgetHostSnapshot(name: "web", hostname: "example.com",
                                                                 online: true, cpuPercent: 42)])
        try store.save(snapshot)
        let loaded = store.load()
        XCTAssertEqual(loaded?.hosts.count, 1)
        XCTAssertEqual(loaded?.hosts.first?.cpuPercent, 42)
        try store.clear()
        XCTAssertNil(store.load())
    }

    func testModelDecodingToleratesMissingFields() throws {
        // 旧版本 JSON 只有少数字段时应回退默认值而非整体失败。
        let json = Data(#"{"name":"old","hostname":"old.example.com"}"#.utf8)
        let host = try JSONDecoder().decode(HostProfile.self, from: json)
        XCTAssertEqual(host.name, "old")
        XCTAssertEqual(host.port, 22)
        XCTAssertEqual(host.authKind, "password")
        XCTAssertTrue(host.forwards.isEmpty)
    }
}
