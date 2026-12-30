import XCTest
@testable import FreeshellKit

final class SecuritySyncPolicyTests: XCTestCase {
    func testVersionComparisonBuildTiebreak() {
        XCTAssertTrue(VersionComparison.isNewer(candidate: "v1.0.9", than: "1.0.8"))
        XCTAssertFalse(VersionComparison.isNewer(candidate: "1.0.8", than: "1.0.8"))
        XCTAssertTrue(VersionComparison.isNewer(
            candidate: "1.0.8", than: "1.0.8",
            candidateBuild: "10", currentBuild: "9"))
        XCTAssertFalse(VersionComparison.isNewer(
            candidate: "1.0.8+9", than: "1.0.8", currentBuild: "9"))
        XCTAssertFalse(VersionComparison.isNewer(candidate: "1.0.7", than: "1.0.8"))
    }

    func testWidgetFreshnessPerHost() {
        let now = Date()
        let fresh = WidgetHostSnapshot(online: true, updatedAt: now.addingTimeInterval(-60))
        let stale = WidgetHostSnapshot(online: true, updatedAt: now.addingTimeInterval(-3600))
        let offline = WidgetHostSnapshot(online: false, updatedAt: now)
        XCTAssertTrue(fresh.effectiveOnline(now: now))
        XCTAssertFalse(stale.effectiveOnline(now: now))
        XCTAssertTrue(stale.isStale(now: now))
        XCTAssertFalse(offline.effectiveOnline(now: now))
    }

    func testPendingExpiry() {
        let now = Date()
        XCTAssertFalse(PendingActionPolicy.isExpired(
            createdAt: now.addingTimeInterval(-60), now: now))
        XCTAssertTrue(PendingActionPolicy.isExpired(
            createdAt: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(PendingActionPolicy.isExpired(
            createdAt: now.addingTimeInterval(3600), now: now))
    }

    func testDiagnosticRedactor() {
        let text = "connect root@192.168.1.10:22 failed password=hunter2 "
            + "SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCD "
            + "https://example.com/path /Users/alice/.ssh/id_ed25519"
        let redacted = DiagnosticRedactor.redact(text, secrets: ["hunter2"])
        XCTAssertFalse(redacted.contains("192.168.1.10"))
        XCTAssertFalse(redacted.contains("hunter2"))
        XCTAssertFalse(redacted.contains("alice"))
        XCTAssertFalse(redacted.contains("example.com"))
        XCTAssertFalse(redacted.contains("root@"))
    }

    func testSanitizedHostStripsExecutable() {
        var host = HostProfile(name: "a", hostname: "h.example.com", port: 99999,
                               username: "root", identityID: UUID(),
                               authKind: "bogus", keyID: UUID(),
                               startupCommand: "rm -rf /", tmuxSession: "x",
                               jumpHostID: UUID())
        host.proxy = ProxyConfig(kind: "bogus", host: "p.example.com",
                                 port: 0, username: "secret-user")
        host.forwards = [ForwardRule(kind: "bogus", bindPort: 8080,
                                     targetHost: "t", targetPort: 80)]
        let stripped = ImportValidation.sanitizedHost(host, stripExecutable: true)
        XCTAssertEqual(stripped.port, 22)
        XCTAssertEqual(stripped.authKind, "password")
        XCTAssertTrue(stripped.startupCommand.isEmpty)
        XCTAssertTrue(stripped.tmuxSession.isEmpty)
        XCTAssertTrue(stripped.forwards.isEmpty)
        XCTAssertNil(stripped.jumpHostID)
        XCTAssertNil(stripped.identityID)
        XCTAssertNil(stripped.keyID)
        XCTAssertEqual(stripped.proxy?.username, "")
        XCTAssertEqual(stripped.proxy?.kind, "socks5")
        XCTAssertEqual(stripped.proxy?.port, 1080)
        let kept = ImportValidation.sanitizedHost(host, stripExecutable: false)
        XCTAssertEqual(kept.startupCommand, "rm -rf /")
        XCTAssertEqual(kept.forwards.count, 1)
    }

    func testSecretAccountWhitelist() {
        let hostID = UUID(), identityID = UUID(), keyID = UUID()
        XCTAssertTrue(ImportValidation.isAllowedSecretAccount(
            "host-password-\(hostID.uuidString)",
            hostIDs: [hostID], identityIDs: [], keyIDs: [], proxyEndpoints: []))
        XCTAssertTrue(ImportValidation.isAllowedSecretAccount(
            "proxy-password-proxy.example.com-1080",
            hostIDs: [], identityIDs: [], keyIDs: [],
            proxyEndpoints: ["proxy.example.com-1080"]))
        // 绝不允许覆盖 PIN / WebDAV 等其他账户。
        XCTAssertFalse(ImportValidation.isAllowedSecretAccount(
            "app-pin-hash", hostIDs: [hostID], identityIDs: [identityID],
            keyIDs: [keyID], proxyEndpoints: []))
        XCTAssertFalse(ImportValidation.isAllowedSecretAccount(
            "webdav-password", hostIDs: [hostID], identityIDs: [],
            keyIDs: [], proxyEndpoints: []))
        XCTAssertFalse(ImportValidation.isAllowedSecretAccount(
            "host-password-\(UUID().uuidString)",
            hostIDs: [hostID], identityIDs: [], keyIDs: [], proxyEndpoints: []))
    }

    func testPinKDFAndBackoff() {
        let record = PinKDF.makeRecord(pin: "123456", iterations: 10_000)
        XCTAssertNotNil(record)
        XCTAssertTrue(PinKDF.verify(pin: "123456", record: record!))
        XCTAssertFalse(PinKDF.verify(pin: "000000", record: record!))
        XCTAssertFalse(PinKDF.isLegacyRecord(record!))
        XCTAssertEqual(PinKDF.backoffSeconds(failures: 2), 0)
        XCTAssertEqual(PinKDF.backoffSeconds(failures: 3), 30)
        XCTAssertEqual(PinKDF.backoffSeconds(failures: 4), 60)
        XCTAssertEqual(PinKDF.backoffSeconds(failures: 100), 15 * 60)
    }

    func testJumpChainMissingAndLoop() {
        let jump = HostProfile(name: "jump", hostname: "jump.example.com")
        var target = HostProfile(name: "target", hostname: "10.0.0.1",
                                 jumpHostID: jump.id)
        guard case .success(let chain) = JumpChainResolver.resolve(
            host: target, hosts: [jump, target]) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(chain.map { $0.id }, [jump.id, target.id])
        guard case .failure(.missingJumpHost) = JumpChainResolver.resolve(
            host: target, hosts: [target]) else {
            return XCTFail("expected missing")
        }
        var a = HostProfile(name: "a", hostname: "a")
        var b = HostProfile(name: "b", hostname: "b")
        a.jumpHostID = b.id; b.jumpHostID = a.id
        target = a
        guard case .failure(.loop) = JumpChainResolver.resolve(
            host: target, hosts: [a, b]) else {
            return XCTFail("expected loop")
        }
    }

    func testPingTargetViaJumpAndProxy() {
        var jump = HostProfile(name: "jump", hostname: "jump.example.com", port: 2222)
        let target = HostProfile(name: "t", hostname: "10.0.0.1",
                                 jumpHostID: jump.id)
        let viaJump = PingTargetResolver.target(host: target, hosts: [jump, target])
        XCTAssertEqual(viaJump?.host, "jump.example.com")
        XCTAssertEqual(viaJump?.port, 2222)
        XCTAssertEqual(viaJump?.viaJump, true)
        jump.proxy = ProxyConfig(host: "proxy.example.com", port: 1080)
        let viaProxy = PingTargetResolver.target(host: target, hosts: [jump, target])
        XCTAssertEqual(viaProxy?.host, "proxy.example.com")
        XCTAssertEqual(viaProxy?.viaProxy, true)
        XCTAssertNil(PingTargetResolver.target(host: target, hosts: [target]))
    }

    func testMonitorTiming() {
        XCTAssertEqual(MonitorTiming.effectiveInterval(
            base: 2, fullMode: true, powerSaving: false), 2)
        XCTAssertEqual(MonitorTiming.effectiveInterval(
            base: 2, fullMode: false, powerSaving: false), 60)
        XCTAssertEqual(MonitorTiming.effectiveInterval(
            base: 2, fullMode: true, powerSaving: true), 6)
        XCTAssertEqual(MonitorTiming.customEffectiveInterval(
            base: 5, powerSaving: true), 30)
        XCTAssertEqual(MonitorTiming.staleAfter(effectiveInterval: 2), 30)
        XCTAssertEqual(MonitorTiming.staleAfter(effectiveInterval: 20), 60)
    }

    func testSharedPendingAtomicExpiry() {
        // App Group 不可用环境下 defaults 为 nil，读写应静默不崩；
        // 可用时验证过期丢弃。
        SharedSettings.setPendingAction(
            hostID: UUID().uuidString, command: "df -h",
            now: Date().addingTimeInterval(-3600))
        XCTAssertNil(SharedSettings.consumePendingAction())
        let id = UUID().uuidString
        SharedSettings.setPendingAction(hostID: id, command: nil)
        if UserDefaults(suiteName: WidgetSnapshotStore.defaultAppGroupID) != nil {
            XCTAssertEqual(SharedSettings.consumePendingAction()?.hostID, id)
            XCTAssertNil(SharedSettings.consumePendingAction())
        }
    }
}
