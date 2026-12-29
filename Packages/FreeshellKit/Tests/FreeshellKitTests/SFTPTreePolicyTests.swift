import XCTest
@testable import FreeshellKit

final class SFTPTreePolicyTests: XCTestCase {
    func testBreadcrumbsFromRoot() {
        let crumbs = SFTPTreePolicy.breadcrumbs(for: "/var/log/app")
        XCTAssertEqual(crumbs.map { $0.name }, ["/", "var", "log", "app"])
        XCTAssertEqual(crumbs.map { $0.path },
                       ["/", "/var", "/var/log", "/var/log/app"])
    }

    func testBreadcrumbsNormalizeRelativeAndTrailingSlash() {
        XCTAssertEqual(SFTPTreePolicy.breadcrumbs(for: ".").map { $0.path }, ["/"])
        XCTAssertEqual(SFTPTreePolicy.breadcrumbs(for: "etc/").map { $0.path },
                       ["/", "/etc"])
        XCTAssertEqual(SFTPTreePolicy.breadcrumbs(for: "/").map { $0.path }, ["/"])
    }

    func testDepthAndAncestors() {
        XCTAssertEqual(SFTPTreePolicy.depth(of: "/"), 0)
        XCTAssertEqual(SFTPTreePolicy.depth(of: "/var/log"), 2)
        XCTAssertEqual(SFTPTreePolicy.ancestors(of: "/var/log"),
                       ["/", "/var", "/var/log"])
    }

    func testExpandLimits() {
        XCTAssertTrue(SFTPTreePolicy.canExpand(path: "/a/b/c"))
        let deep = "/" + Array(repeating: "a", count: SFTPTreePolicy.maxDepth)
            .joined(separator: "/")
        XCTAssertFalse(SFTPTreePolicy.canExpand(path: deep))
        XCTAssertTrue(SFTPTreePolicy.expandAllShouldDescend(path: "/", loadedNodes: 0))
        XCTAssertFalse(SFTPTreePolicy.expandAllShouldDescend(
            path: "/", loadedNodes: SFTPTreePolicy.expandAllMaxNodes))
        let atLimit = "/" + Array(repeating: "a",
                                  count: SFTPTreePolicy.expandAllMaxDepth)
            .joined(separator: "/")
        XCTAssertFalse(SFTPTreePolicy.expandAllShouldDescend(path: atLimit, loadedNodes: 0))
    }
}
