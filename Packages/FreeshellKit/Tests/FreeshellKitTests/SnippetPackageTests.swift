import XCTest
@testable import FreeshellKit

final class SnippetPackageTests: XCTestCase {
    private func snippet(_ name: String, _ command: String,
                         group: String = "") -> Snippet {
        Snippet(name: name, command: command, group: group,
                variables: DefaultSnippetEngine().variables(in: command))
    }

    func testFileRoundTripKeepsVariables() throws {
        let package = SnippetPackageCodec.makePackage(name: "ops", snippets: [
            snippet("Tail", "tail -f {{path}}", group: "Logs"),
            snippet("Disk", "df -h")
        ])
        let decoded = try SnippetPackageCodec.decodeFile(
            SnippetPackageCodec.encodeFile(package))
        XCTAssertEqual(decoded.name, "ops")
        XCTAssertEqual(decoded.snippets.count, 2)
        XCTAssertEqual(decoded.snippets[0].command, "tail -f {{path}}")
        XCTAssertEqual(decoded.snippets[0].variables, ["path"])
        XCTAssertEqual(decoded.snippets[0].group, "Logs")
    }

    func testDecodeBareArrayAndIgnoresCredentialFields() throws {
        let json = """
        [{"name":"A","command":"echo {{x}}","password":"hunter2",
          "privateKey":"PEM","variables":["bogus"]}]
        """
        let package = try SnippetPackageCodec.decodeFile(Data(json.utf8))
        XCTAssertEqual(package.snippets.count, 1)
        // variables 按命令重算，不信任包内声明；凭据字段被忽略。
        XCTAssertEqual(package.snippets[0].variables, ["x"])
        let reencoded = String(
            decoding: try SnippetPackageCodec.encodeFile(package), as: UTF8.self)
        XCTAssertFalse(reencoded.contains("hunter2"))
        XCTAssertFalse(reencoded.contains("PEM"))
    }

    func testDecodeRejectsGarbageAndEmpty() {
        XCTAssertThrowsError(try SnippetPackageCodec.decodeFile(Data("nope".utf8)))
        XCTAssertThrowsError(try SnippetPackageCodec.decodeFile(Data("[]".utf8)))
        XCTAssertThrowsError(try SnippetPackageCodec.encodeFile(
            SnippetPackageCodec.makePackage(name: "", snippets: [])))
    }

    func testQRRoundTrip() throws {
        let package = SnippetPackageCodec.makePackage(name: "", snippets: [
            snippet("Disk", "df -h")
        ])
        let payload = try SnippetPackageCodec.qrPayload(package)
        XCTAssertTrue(SnippetPackageCodec.isSnippetQRPayload(payload))
        XCTAssertLessThanOrEqual(payload.utf8.count,
                                 SnippetPackageCodec.maxQRPayloadBytes)
        let decoded = try SnippetPackageCodec.package(fromQRPayload: payload)
        XCTAssertEqual(decoded.snippets.map { $0.name }, ["Disk"])
    }

    func testQRTooLargeThrowsWithByteCount() {
        let many = (0..<60).map {
            snippet("Snippet number \($0)",
                    "echo some fairly long command text \($0) && ls -la /var/log")
        }
        let package = SnippetPackageCodec.makePackage(name: "", snippets: many)
        XCTAssertGreaterThan(SnippetPackageCodec.qrPayloadByteCount(package),
                             SnippetPackageCodec.maxQRPayloadBytes)
        XCTAssertThrowsError(try SnippetPackageCodec.qrPayload(package)) { error in
            guard case SnippetPackageError.tooLargeForQRCode(let count, let limit)
                    = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertGreaterThan(count, limit)
        }
    }

    func testAnalyzeDetectsNameCommandAndDuplicateConflicts() {
        let existing = [snippet("Disk", "df -h"), snippet("Mem", "free -h")]
        let incoming = [
            snippet("disk", "df -h /"),       // 重名（忽略大小写）
            snippet("Memory", "free -h"),      // 同命令
            snippet("Mem", "free -h"),         // 完全重复
            snippet("Uptime", "uptime"),       // 无冲突
            snippet("Uptime", "uptime")        // 包内自重复
        ]
        let items = SnippetImportPlanner.analyze(incoming: incoming,
                                                 existing: existing)
        XCTAssertEqual(items.map { $0.conflictKind },
                       [.sameName, .sameCommand, .duplicate, nil, .duplicate])
        XCTAssertEqual(items[0].existingName, "Disk")
    }

    func testApplySkipIsDefaultForConflicts() {
        let existing = [snippet("Disk", "df -h")]
        let incoming = [snippet("Disk", "df -h /"), snippet("Up", "uptime")]
        let (result, summary) = SnippetImportPlanner.apply(
            incoming: incoming,
            selectedIDs: Set(incoming.map { $0.id }),
            resolutions: [:], to: existing)
        XCTAssertEqual(result.map { $0.name }, ["Disk", "Up"])
        XCTAssertEqual(result[0].command, "df -h")
        XCTAssertEqual(summary.added, 1)
        XCTAssertEqual(summary.skipped, 1)
    }

    func testApplyOverwriteKeepsExistingID() {
        let existing = [snippet("Disk", "df -h")]
        let incoming = [snippet("Disk", "df -h {{mount}}")]
        let (result, summary) = SnippetImportPlanner.apply(
            incoming: incoming, selectedIDs: [incoming[0].id],
            resolutions: [incoming[0].id: .overwrite], to: existing)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].id, existing[0].id)
        XCTAssertEqual(result[0].command, "df -h {{mount}}")
        XCTAssertEqual(result[0].variables, ["mount"])
        XCTAssertEqual(summary.overwritten, 1)
    }

    func testApplyRenameGeneratesUniqueName() {
        let existing = [snippet("Disk", "df -h"), snippet("Disk (2)", "du -sh")]
        let incoming = [snippet("Disk", "df -h /")]
        let (result, summary) = SnippetImportPlanner.apply(
            incoming: incoming, selectedIDs: [incoming[0].id],
            resolutions: [incoming[0].id: .rename], to: existing)
        XCTAssertEqual(result.map { $0.name }, ["Disk", "Disk (2)", "Disk (3)"])
        XCTAssertNotEqual(result[2].id, incoming[0].id)
        XCTAssertEqual(summary.renamed, 1)
    }

    func testApplyRespectsSelectionAndBatchDuplicates() {
        let incoming = [snippet("A", "echo a"), snippet("A", "echo a"),
                        snippet("B", "echo b")]
        let (result, summary) = SnippetImportPlanner.apply(
            incoming: incoming,
            selectedIDs: [incoming[0].id, incoming[1].id],
            resolutions: [incoming[1].id: .rename], to: [])
        // B 未勾选不导入；第二个 A 与刚加入的第一个冲突，改名后加入。
        XCTAssertEqual(result.map { $0.name }, ["A", "A (2)"])
        XCTAssertEqual(summary.added, 1)
        XCTAssertEqual(summary.renamed, 1)
    }

    func testSanitizedDropsEmptyAndCapsCount() {
        var many = [snippet("Empty", "   ")]
        many += (0..<600).map { snippet("S\($0)", "echo \($0)") }
        let cleaned = SnippetPackageCodec.sanitized(many)
        XCTAssertEqual(cleaned.count, SnippetPackageCodec.maxSnippets)
        XCTAssertEqual(cleaned.first?.name, "S0")
    }
}
