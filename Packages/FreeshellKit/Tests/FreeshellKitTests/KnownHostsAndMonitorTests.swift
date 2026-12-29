import XCTest
@testable import FreeshellKit

final class KnownHostsAndMonitorTests: XCTestCase {
    private func host(_ key: String, _ fingerprint: String) -> KnownHost {
        KnownHost(hostKey: key, fingerprint: fingerprint,
                  publicKeyData: Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI".utf8))
    }

    func testKnownHostParsing() {
        let known = host("[2001:db8::1]:2222", "SHA256:abc")
        // hostKey 形式为 host:port，IPv6 字面量靠最后一个冒号拆分。
        XCTAssertEqual(known.port, 2222)
        XCTAssertEqual(known.algorithm, "ssh-ed25519")
        let plain = host("example.com:22", "SHA256:abc")
        XCTAssertEqual(plain.hostname, "example.com")
        XCTAssertEqual(plain.port, 22)
    }

    func testTransferRoundTrip() throws {
        let transfer = KnownHostsTransfer(hosts: [host("a.example:22", "SHA256:aaa")])
        let parsed = try KnownHostsTransfer.parse(try transfer.jsonData())
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.fingerprint, "SHA256:aaa")
        XCTAssertEqual(parsed.first?.algorithm, "ssh-ed25519")
    }

    func testParseOpenSSHKnownHosts() throws {
        // 公钥 blob 为任意 base64，指纹应为其 SHA256。
        let blob = Data("fake-key-blob-for-test-0123456789".utf8).base64EncodedString()
        let text = """
        # comment
        example.com ssh-ed25519 \(blob)
        [other.example]:2222,alias.example ssh-rsa \(blob)
        |1|hashed ssh-ed25519 \(blob)
        """
        let parsed = try KnownHostsTransfer.parse(Data(text.utf8))
        XCTAssertEqual(parsed.map { $0.hostKey },
                       ["example.com:22", "other.example:2222", "alias.example:2222"])
        XCTAssertTrue(parsed.allSatisfy { $0.fingerprint.hasPrefix("SHA256:") })
        XCTAssertEqual(parsed.last?.algorithm, "ssh-rsa")
    }

    func testParseRejectsGarbage() {
        XCTAssertThrowsError(try KnownHostsTransfer.parse(Data("not a file".utf8)))
    }

    func testMergeConflictsKeepLocal() {
        let existing = [host("a.example:22", "SHA256:old")]
        let imported = [host("a.example:22", "SHA256:new"),
                        host("b.example:22", "SHA256:bbb"),
                        host("b.example:22", "SHA256:bbb")]
        let result = KnownHostsMerger.merge(existing: existing, imported: imported)
        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(result.skippedIdentical, 1)
        XCTAssertEqual(result.conflicts.map { $0.fingerprint }, ["SHA256:new"])
        XCTAssertEqual(result.merged.first { $0.hostKey == "a.example:22" }?.fingerprint,
                       "SHA256:old")
        let applied = KnownHostsMerger.applyingConflicts(result.conflicts,
                                                        to: result.merged)
        XCTAssertEqual(applied.first { $0.hostKey == "a.example:22" }?.fingerprint,
                       "SHA256:new")
    }

    func testMonitorExportCSVAndJSON() throws {
        var snap = MonitorSnapshot(timestamp: Date(timeIntervalSince1970: 0))
        snap.cpuTotalPercent = 42.5
        snap.memoryUsed = 50; snap.memoryTotal = 100
        snap.diskUsed = 90; snap.diskTotal = 100
        let csv = MonitorHistoryExport.csv([snap])
        XCTAssertTrue(csv.hasPrefix("timestamp,cpu_percent"))
        XCTAssertTrue(csv.contains("42.50,50.00,90.00"))
        let json = try MonitorHistoryExport.json([snap])
        let text = String(decoding: json, as: UTF8.self)
        XCTAssertTrue(text.contains("\"cpuPercent\""))
        XCTAssertTrue(text.contains("42.5"))
    }

    func testAlertAggregator() {
        var snap = MonitorSnapshot()
        snap.cpuTotalPercent = 95
        snap.memoryUsed = 95; snap.memoryTotal = 100
        snap.diskUsed = 10; snap.diskTotal = 100
        let breaches = MonitorAlertAggregator.breaches(
            snapshot: snap, cpuThreshold: 90, memoryThreshold: 90, diskThreshold: 90)
        XCTAssertEqual(breaches.map { $0.kind }, ["CPU", "Memory"])
        let now = Date()
        XCTAssertTrue(MonitorAlertAggregator.shouldNotify(
            lastNotifiedAt: nil, now: now, cooldownSeconds: 600))
        XCTAssertFalse(MonitorAlertAggregator.shouldNotify(
            lastNotifiedAt: now.addingTimeInterval(-60), now: now,
            cooldownSeconds: 600))
        XCTAssertTrue(MonitorAlertAggregator.shouldNotify(
            lastNotifiedAt: now.addingTimeInterval(-601), now: now,
            cooldownSeconds: 600))
    }

    func testDangerousCommand() {
        XCTAssertTrue(DangerousCommand.isDangerous("sudo rm -rf /tmp/x"))
        XCTAssertTrue(DangerousCommand.isDangerous("systemctl stop nginx"))
        XCTAssertFalse(DangerousCommand.isDangerous("df -h"))
        XCTAssertFalse(DangerousCommand.isDangerous("docker ps -a"))
    }

    func testHostProfileBiometricsDefaultAndRoundTrip() throws {
        var profile = HostProfile(hostname: "example.com")
        XCTAssertFalse(profile.requireBiometrics)
        profile.requireBiometrics = true
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(HostProfile.self, from: data)
        XCTAssertTrue(decoded.requireBiometrics)
        // 旧数据缺字段回退 false。
        let legacy = #"{"hostname":"old.example"}"#
        let old = try JSONDecoder().decode(HostProfile.self,
                                           from: Data(legacy.utf8))
        XCTAssertFalse(old.requireBiometrics)
    }

    func testCustomMonitorCardRoundTrip() throws {
        let card = CustomMonitorCard(title: "load", command: "uptime",
                                     intervalSeconds: 60)
        let data = try JSONEncoder().encode(card)
        let decoded = try JSONDecoder().decode(CustomMonitorCard.self, from: data)
        XCTAssertEqual(decoded, card)
    }
}
