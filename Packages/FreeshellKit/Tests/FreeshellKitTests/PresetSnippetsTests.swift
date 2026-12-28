import XCTest
@testable import FreeshellKit

final class PresetSnippetsTests: XCTestCase {
    private func resolve(_ key: String) -> String { key }

    func testCatalogCountAndUniqueness() {
        XCTAssertEqual(PresetSnippets.all.count, 13)
        XCTAssertEqual(Set(PresetSnippets.all.map { $0.id }).count, PresetSnippets.all.count)
        XCTAssertEqual(Set(PresetSnippets.all.map { $0.command }).count, PresetSnippets.all.count)
        let keys = PresetSnippets.all.flatMap { [$0.nameKey, $0.detailKey] }
        XCTAssertEqual(Set(keys).count, keys.count)
        for preset in PresetSnippets.all {
            XCTAssertTrue(preset.nameKey.hasPrefix("snippet.preset."))
            XCTAssertTrue(preset.detailKey.hasPrefix("snippet.preset."))
            XCTAssertTrue(preset.groupKey.hasPrefix("snippet.preset.group."))
        }
    }

    func testCatalogDoesNotDuplicateLegacyPresets() {
        // 首版已播种的 5 条默认片段命令，预置目录不得与之重复（如 docker ps -a）。
        let legacy: Set<String> = ["df -h", "free -h", "docker ps -a",
                                   "tail -f {{path}}", "systemctl restart {{service}}"]
        for preset in PresetSnippets.all {
            XCTAssertFalse(legacy.contains(preset.command), preset.command)
        }
    }

    func testMergeSeedsAllForFreshInstall() {
        let merged = PresetSnippets.merge(into: [], seededIDs: [], resolve: resolve)
        XCTAssertEqual(merged.added, 13)
        XCTAssertEqual(merged.snippets.count, 13)
        XCTAssertEqual(merged.seededIDs.count, 13)
        // 变量占位符在播种时已提取。
        let portProcess = merged.snippets.first { $0.command == "ss -tulnp | grep {{port}}" }
        XCTAssertEqual(portProcess?.variables, ["port"])
        let dockerLogs = merged.snippets.first { $0.command.hasPrefix("docker logs") }
        XCTAssertEqual(dockerLogs?.variables, ["container"])
    }

    func testMergePreservesExistingUserSnippets() {
        let custom = Snippet(name: "mine", command: "echo hi", group: "x")
        let merged = PresetSnippets.merge(into: [custom], seededIDs: [], resolve: resolve)
        XCTAssertEqual(merged.snippets.first, custom)
        XCTAssertEqual(merged.snippets.count, 14)
    }

    func testMergeSkipsSameCommandUserSnippet() {
        let custom = Snippet(name: "ports", command: "ss -tulnp", group: "x")
        let merged = PresetSnippets.merge(into: [custom], seededIDs: [], resolve: resolve)
        XCTAssertEqual(merged.added, 12)
        XCTAssertEqual(merged.snippets.filter { $0.command == "ss -tulnp" }.count, 1)
        XCTAssertEqual(merged.seededIDs.count, 13)
    }

    func testMergeIsIdempotentAndDoesNotResurrectDeleted() {
        let first = PresetSnippets.merge(into: [], seededIDs: [], resolve: resolve)
        // 用户删掉一条预置后再次启动：不补回、不重复。
        var remaining = first.snippets
        remaining.removeFirst()
        let second = PresetSnippets.merge(into: remaining, seededIDs: first.seededIDs, resolve: resolve)
        XCTAssertEqual(second.added, 0)
        XCTAssertEqual(second.snippets.count, 12)
    }

    func testMergeSkipsPresetAlreadyImportedByID() {
        let preset = PresetSnippets.all[0]
        let imported = Snippet(id: preset.id, name: "imported", command: preset.command)
        let merged = PresetSnippets.merge(into: [imported], seededIDs: [], resolve: resolve)
        XCTAssertEqual(merged.snippets.filter { $0.id == preset.id }.count, 1)
        XCTAssertEqual(merged.snippets.first?.name, "imported")
    }
}
