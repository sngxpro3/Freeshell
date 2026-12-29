import XCTest
@testable import FreeshellKit

final class SessionRestoreTests: XCTestCase {
    private func snapshot(host: UUID = UUID(), title: String = "web",
                          scrollback: String = "hello\n",
                          lastActiveAt: Date = Date()) -> RestorableSessionSnapshot {
        RestorableSessionSnapshot(hostID: host, title: title,
                                  currentDirectory: "/srv/app",
                                  tmuxSession: "main",
                                  scrollbackText: scrollback,
                                  cols: 120, rows: 40, wasConnected: true,
                                  lastActiveAt: lastActiveAt)
    }

    func testRoundTripPreservesSessionsAndSelection() throws {
        let a = snapshot(title: "a")
        let b = snapshot(title: "b")
        let archive = SessionRestoreArchive(sessions: [a, b],
                                            activeSessionID: b.id,
                                            splitSessionID: a.id)
        let decoded = try SessionRestorePolicy.decode(
            SessionRestorePolicy.encode(archive))
        XCTAssertEqual(decoded.sessions.map { $0.id }, [a.id, b.id])
        XCTAssertEqual(decoded.activeSessionID, b.id)
        XCTAssertEqual(decoded.splitSessionID, a.id)
        XCTAssertEqual(decoded.sessions[0].currentDirectory, "/srv/app")
        XCTAssertEqual(decoded.sessions[0].tmuxSession, "main")
    }

    func testEncodedJSONContainsNoCredentialFields() throws {
        let data = try SessionRestorePolicy.encode(
            SessionRestoreArchive(sessions: [snapshot()]))
        let text = String(decoding: data, as: UTF8.self).lowercased()
        for forbidden in ["password", "privatekey", "passphrase", "secret", "token"] {
            XCTAssertFalse(text.contains(forbidden), "snapshot leaked \(forbidden)")
        }
    }

    func testScrollbackPerSessionCapKeepsTail() {
        let long = (0..<9000).map { "line-\($0)" }.joined(separator: "\n")
        let archive = SessionRestorePolicy.sanitize(
            SessionRestoreArchive(sessions: [snapshot(scrollback: long)]))
        let text = archive.sessions[0].scrollbackText
        XCTAssertLessThanOrEqual(
            text.count, SessionRestorePolicy.maxScrollbackCharactersPerSession)
        XCTAssertTrue(text.hasSuffix("line-8999"))
        XCTAssertFalse(text.contains("line-0\n"))
    }

    func testTotalScrollbackCapPrefersNewest() {
        let chunk = String(repeating: "x", count: 40_000)
        let now = Date()
        let sessions = (0..<8).map { index in
            snapshot(title: "s\(index)", scrollback: chunk,
                     lastActiveAt: now.addingTimeInterval(Double(index)))
        }
        let archive = SessionRestorePolicy.sanitize(
            SessionRestoreArchive(sessions: sessions))
        let total = archive.sessions.reduce(0) { $0 + $1.scrollbackText.count }
        XCTAssertLessThanOrEqual(
            total, SessionRestorePolicy.maxTotalScrollbackCharacters)
        // 最近活跃的保留完整，最旧的被截断。
        XCTAssertEqual(archive.sessions.last?.scrollbackText.count, 40_000)
        XCTAssertLessThan(archive.sessions.first?.scrollbackText.count ?? 0, 40_000)
        // 条目本身不因回滚截断而丢失。
        XCTAssertEqual(archive.sessions.count, 8)
    }

    func testMaxSessionsKeepsMostRecentAndOrder() {
        let now = Date()
        let sessions = (0..<20).map { index in
            snapshot(title: "s\(index)",
                     lastActiveAt: now.addingTimeInterval(Double(index)))
        }
        let archive = SessionRestorePolicy.sanitize(
            SessionRestoreArchive(sessions: sessions))
        XCTAssertEqual(archive.sessions.count, SessionRestorePolicy.maxSessions)
        XCTAssertEqual(archive.sessions.first?.title, "s8")
        XCTAssertEqual(archive.sessions.last?.title, "s19")
    }

    func testDedupeAndDanglingSelectionCleared() {
        let host = UUID()
        let old = snapshot(host: host, title: "old",
                           lastActiveAt: Date(timeIntervalSince1970: 100))
        var newer = snapshot(host: host, title: "new",
                             lastActiveAt: Date(timeIntervalSince1970: 200))
        newer.id = old.id
        let archive = SessionRestorePolicy.sanitize(SessionRestoreArchive(
            sessions: [old, newer], activeSessionID: UUID(),
            splitSessionID: old.id))
        XCTAssertEqual(archive.sessions.count, 1)
        XCTAssertEqual(archive.sessions[0].title, "new")
        XCTAssertNil(archive.activeSessionID)
        XCTAssertEqual(archive.splitSessionID, old.id)
    }

    func testSplitEqualToActiveClearedAndSizesClamped() {
        var session = snapshot()
        session.cols = 3
        session.rows = 9999
        let archive = SessionRestorePolicy.sanitize(SessionRestoreArchive(
            sessions: [session], activeSessionID: session.id,
            splitSessionID: session.id))
        XCTAssertNil(archive.splitSessionID)
        XCTAssertEqual(archive.sessions[0].cols, 10)
        XCTAssertEqual(archive.sessions[0].rows, 500)
    }

    func testDecodeToleratesMissingFields() throws {
        let json = #"{"sessions":[{"hostID":"\#(UUID().uuidString)"}]}"#
        let archive = try SessionRestorePolicy.decode(Data(json.utf8))
        XCTAssertEqual(archive.sessions.count, 1)
        XCTAssertEqual(archive.sessions[0].cols, 80)
        XCTAssertEqual(archive.sessions[0].scrollbackText, "")
    }
}
