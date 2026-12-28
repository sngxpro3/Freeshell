import XCTest
@testable import FreeshellKit

final class SnippetEngineTests: XCTestCase {
    private let engine = DefaultSnippetEngine()

    func testExtractVariablesOrderedUnique() {
        let vars = engine.variables(in: "ssh {{user}}@{{ host }} -p {{port}} # {{user}}")
        XCTAssertEqual(vars, ["user", "host", "port"])
    }

    func testRenderReplacesValues() {
        let rendered = engine.render("systemctl restart {{service}}",
                                     values: ["service": "nginx"])
        XCTAssertEqual(rendered, "systemctl restart nginx")
    }

    func testRenderKeepsMissingPlaceholder() {
        let rendered = engine.render("echo {{a}} {{b}}", values: ["a": "1"])
        XCTAssertEqual(rendered, "echo 1 {{b}}")
        XCTAssertEqual(engine.unresolvedVariables(in: "echo {{a}} {{b}}", values: ["a": "1"]), ["b"])
    }

    func testNoVariables() {
        XCTAssertTrue(engine.variables(in: "ls -la").isEmpty)
        XCTAssertEqual(engine.render("ls -la", values: [:]), "ls -la")
    }

    func testRefreshedSnippetFillsVariables() {
        let snippet = engine.refreshed(Snippet(name: "t", command: "tail -f {{path}}"))
        XCTAssertEqual(snippet.variables, ["path"])
    }
}
