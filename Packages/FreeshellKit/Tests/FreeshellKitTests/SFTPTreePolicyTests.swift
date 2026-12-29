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

    func testExpansionChainFromRootToCurrent() {
        XCTAssertEqual(SFTPTreePolicy.expansionChain(for: "/opt/tgbot"),
                       ["/", "/opt", "/opt/tgbot"])
        XCTAssertEqual(SFTPTreePolicy.expansionChain(for: "/"), ["/"])
    }

    /// 回归：当前目录 /opt 时树须显示根下全部兄弟目录；
    /// 点上箭头回根后仍显示全部顶层目录，不只剩 opt>tgbot。
    func testVisibleRowsShowAllRootSiblingsAfterNavigateUp() {
        let children: [String: [String]] = [
            "/": ["/etc", "/home", "/opt", "/root", "/usr", "/var"],
            "/opt": ["/opt/tgbot"],
        ]
        let dirs: Set<String> = ["/etc", "/home", "/opt", "/root",
                                 "/usr", "/var", "/opt/tgbot"]
        // 在 /opt：展开链 / + /opt，兄弟目录全部可见。
        var expanded: Set<String> = ["/"]
        expanded.formUnion(SFTPTreePolicy.expansionChain(for: "/opt"))
        var rows = SFTPTreePolicy.visibleRowPaths(
            childrenByParent: children, expanded: expanded,
            isDirectory: { dirs.contains($0) })
        XCTAssertEqual(rows.map { $0.path },
                       ["/etc", "/home", "/opt", "/opt/tgbot",
                        "/root", "/usr", "/var"])
        XCTAssertEqual(rows.first { $0.path == "/opt/tgbot" }?.depth, 1)
        // 回根 /：展开链只剩根，顶层目录一个不少。
        expanded.formUnion(SFTPTreePolicy.expansionChain(for: "/"))
        rows = SFTPTreePolicy.visibleRowPaths(
            childrenByParent: children, expanded: expanded,
            isDirectory: { dirs.contains($0) })
        for top in ["/etc", "/home", "/opt", "/root", "/usr", "/var"] {
            XCTAssertTrue(rows.contains { $0.path == top }, top)
        }
    }

    func testVisibleRowsCapAndCollapsed() {
        let children: [String: [String]] = [
            "/": ["/a", "/b"], "/a": ["/a/x"],
        ]
        let rows = SFTPTreePolicy.visibleRowPaths(
            childrenByParent: children, expanded: ["/"],
            isDirectory: { _ in true })
        XCTAssertEqual(rows.map { $0.path }, ["/a", "/b"])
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

extension SFTPTreePolicyTests {
    func testFlattenedEntryNamesExpandsAllBatchesAndDedupes() {
        let batches = [[".", "..", "etc", "home"], ["opt", "etc", "var"], []]
        XCTAssertEqual(SFTPTreePolicy.flattenedEntryNames(batches: batches),
                       ["etc", "home", "opt", "var"])
    }

    func testJoinAndParentPath() {
        XCTAssertEqual(SFTPTreePolicy.join(parent: "/", name: "etc"), "/etc")
        XCTAssertEqual(SFTPTreePolicy.join(parent: "/var/", name: "log"), "/var/log")
        XCTAssertEqual(SFTPTreePolicy.join(parent: "/var", name: "/etc"), "/etc")
        XCTAssertEqual(SFTPTreePolicy.parentPath(of: "/var/log"), "/var")
        XCTAssertEqual(SFTPTreePolicy.parentPath(of: "/var"), "/")
        XCTAssertEqual(SFTPTreePolicy.parentPath(of: "/"), "/")
        XCTAssertEqual(SFTPTreePolicy.parentPath(of: "a/b"), "a")
    }

    /// 树中重命名非当前目录文件：目标必须落在原父目录。
    func testRenamedPathUsesOriginalParentAndValidatesName() {
        XCTAssertEqual(
            SFTPTreePolicy.renamedPath(originalPath: "/opt/app/a.txt",
                                       newName: "b.txt"),
            "/opt/app/b.txt")
        XCTAssertEqual(
            SFTPTreePolicy.renamedPath(originalPath: "/a.txt", newName: "b.txt"),
            "/b.txt")
        XCTAssertNil(SFTPTreePolicy.renamedPath(originalPath: "/a.txt",
                                                newName: "../evil"))
        XCTAssertNil(SFTPTreePolicy.renamedPath(originalPath: "/a.txt",
                                                newName: "  "))
        XCTAssertNil(SFTPTreePolicy.renamedPath(originalPath: "/a.txt",
                                                newName: ".."))
    }

    func testPermissionTypeDetection() {
        XCTAssertTrue(SFTPTreePolicy.isDirectory(permissions: 0o040755))
        XCTAssertFalse(SFTPTreePolicy.isDirectory(permissions: 0o120777))
        XCTAssertTrue(SFTPTreePolicy.isSymlink(permissions: 0o120777))
        XCTAssertFalse(SFTPTreePolicy.isSymlink(permissions: 0o100644))
        XCTAssertFalse(SFTPTreePolicy.isDirectory(permissions: nil))
    }

    func testInvalidatedCacheKeysCoverAncestorsAndSubtree() {
        let cached: Set<String> = ["/", "/opt", "/opt/app", "/opt/app/sub",
                                   "/etc"]
        let invalidated = SFTPTreePolicy.invalidatedCacheKeys(
            afterMutating: "/opt/app", cachedKeys: cached)
        XCTAssertTrue(invalidated.isSuperset(of: ["/", "/opt", "/opt/app",
                                                  "/opt/app/sub"]))
        XCTAssertFalse(invalidated.contains("/etc"))
    }

    func testCollapsedExpansionKeepsOnlyRoot() {
        XCTAssertEqual(SFTPTreePolicy.collapsedExpansion(), ["/"])
    }

    func testGenerationCounterInvalidatesStaleTokens() {
        var counter = GenerationCounter()
        let first = counter.begin()
        XCTAssertTrue(counter.isCurrent(first))
        let second = counter.begin()
        XCTAssertFalse(counter.isCurrent(first))
        XCTAssertTrue(counter.isCurrent(second))
    }

    func testDownloadEOFValidation() {
        XCTAssertTrue(SFTPTransferPolicy.downloadIsComplete(
            receivedBytes: 100, expectedSize: 100, reachedEOF: true))
        XCTAssertFalse(SFTPTransferPolicy.downloadIsComplete(
            receivedBytes: 99, expectedSize: 100, reachedEOF: true))
        XCTAssertFalse(SFTPTransferPolicy.downloadIsComplete(
            receivedBytes: 100, expectedSize: 100, reachedEOF: false))
        XCTAssertTrue(SFTPTransferPolicy.downloadIsComplete(
            receivedBytes: 0, expectedSize: 0, reachedEOF: true))
    }

    func testResumeMetadataRequiresFullMatch() {
        let meta = ResumeMetadata(hostID: "h1", remotePath: "/a.bin",
                                  remoteSize: 1000, remoteModifiedAt: 1234,
                                  partialBytes: 400)
        XCTAssertTrue(meta.canResume(hostID: "h1", remotePath: "/a.bin",
                                     remoteSize: 1000, remoteModifiedAt: 1234,
                                     actualPartialBytes: 400))
        // 换主机 / 远端已改 / 部分大小对不上 / mtime 未知：都不许续传。
        XCTAssertFalse(meta.canResume(hostID: "h2", remotePath: "/a.bin",
                                      remoteSize: 1000, remoteModifiedAt: 1234,
                                      actualPartialBytes: 400))
        XCTAssertFalse(meta.canResume(hostID: "h1", remotePath: "/a.bin",
                                      remoteSize: 1001, remoteModifiedAt: 1234,
                                      actualPartialBytes: 400))
        XCTAssertFalse(meta.canResume(hostID: "h1", remotePath: "/a.bin",
                                      remoteSize: 1000, remoteModifiedAt: 9999,
                                      actualPartialBytes: 400))
        XCTAssertFalse(meta.canResume(hostID: "h1", remotePath: "/a.bin",
                                      remoteSize: 1000, remoteModifiedAt: nil,
                                      actualPartialBytes: 400))
        XCTAssertFalse(meta.canResume(hostID: "h1", remotePath: "/a.bin",
                                      remoteSize: 1000, remoteModifiedAt: 1234,
                                      actualPartialBytes: 401))
    }

    func testEditTruncationDetection() {
        XCTAssertTrue(SFTPTransferPolicy.editReadIsTruncated(
            bytesRead: 512 * 1024 + 1, maxBytes: 512 * 1024,
            remoteSize: 600 * 1024))
        XCTAssertTrue(SFTPTransferPolicy.editReadIsTruncated(
            bytesRead: 512 * 1024, maxBytes: 512 * 1024,
            remoteSize: 512 * 1024 + 1))
        XCTAssertFalse(SFTPTransferPolicy.editReadIsTruncated(
            bytesRead: 512 * 1024, maxBytes: 512 * 1024,
            remoteSize: 512 * 1024))
        XCTAssertFalse(SFTPTransferPolicy.editReadIsTruncated(
            bytesRead: 10, maxBytes: 512 * 1024, remoteSize: 10))
    }

    /// 排队项永远可见，已结束项只留最近几条。
    func testVisibleQueueIndicesKeepQueuedVisible() {
        let states = ["done", "done", "done", "done", "done",
                      "queued", "queued", "running", "paused"]
        XCTAssertEqual(SFTPTransferPolicy.visibleQueueIndices(states: states),
                       [0, 1, 2, 3, 5, 6, 7, 8])
    }

    func testEditLimitClampAndExceeds() {
        XCTAssertEqual(SFTPTransferPolicy.clampedEditLimitMB(0), 1)
        XCTAssertEqual(SFTPTransferPolicy.clampedEditLimitMB(5), 5)
        XCTAssertEqual(SFTPTransferPolicy.clampedEditLimitMB(99), 20)
        XCTAssertEqual(SFTPTransferPolicy.editLimitBytes(mb: 5), 5 * 1024 * 1024)
        XCTAssertFalse(SFTPTransferPolicy.exceedsEditLimit(
            fileSize: 5 * 1024 * 1024, limitMB: 5))
        XCTAssertTrue(SFTPTransferPolicy.exceedsEditLimit(
            fileSize: 5 * 1024 * 1024 + 1, limitMB: 5))
        XCTAssertFalse(SFTPTransferPolicy.exceedsEditLimit(
            fileSize: 600 * 1024, limitMB: 5))
        XCTAssertTrue(SFTPTransferPolicy.looksBinary(prefix: [65, 0, 66]))
        XCTAssertFalse(SFTPTransferPolicy.looksBinary(prefix: [65, 66, 10]))
    }

    func testIncrementalTreeUpdatePolicy() {
        XCTAssertEqual(SFTPTreeIncrementalPolicy.parentDirectoriesToReload(
            mutatedPaths: ["/opt/a/f.txt", "/opt/a/g.txt", "/etc/hosts"]),
            ["/opt/a", "/etc"])
        XCTAssertEqual(SFTPTreeIncrementalPolicy.parentDirectoriesToReload(
            mutatedPaths: ["/"]), ["/"])
        XCTAssertEqual(SFTPTreeIncrementalPolicy.cacheKeysToDropAfterDelete(
            deletedPath: "/opt/a",
            cachedKeys: ["/", "/opt", "/opt/a", "/opt/a/b", "/etc"]),
            ["/opt/a", "/opt/a/b"])
        let same = SFTPTreeIncrementalPolicy.mergedChildren(
            old: ["a", "b"], new: ["a", "b"])
        XCTAssertFalse(same.changed)
        let diff = SFTPTreeIncrementalPolicy.mergedChildren(
            old: ["a", "b"], new: ["a", "c"])
        XCTAssertTrue(diff.changed)
        XCTAssertEqual(diff.children, ["a", "c"])
    }

    func testDeletePolicyModesAndExitCode() {
        XCTAssertEqual(SFTPDeletePolicy.mode(path: "/", isDirectory: true,
                                             isSymlink: false), .refusedRoot)
        XCTAssertEqual(SFTPDeletePolicy.mode(path: "/opt/a", isDirectory: true,
                                             isSymlink: false), .directoryRecursive)
        XCTAssertEqual(SFTPDeletePolicy.mode(path: "/opt/link", isDirectory: true,
                                             isSymlink: true), .file)
        XCTAssertEqual(SFTPDeletePolicy.mode(path: "/opt/f", isDirectory: false,
                                             isSymlink: false), .file)
        XCTAssertEqual(SFTPDeletePolicy.currentPathAfterDelete(
            currentPath: "/opt/a/b", deletedPath: "/opt/a"), "/opt")
        XCTAssertEqual(SFTPDeletePolicy.currentPathAfterDelete(
            currentPath: "/etc", deletedPath: "/opt/a"), "/etc")
        XCTAssertEqual(SFTPDeletePolicy.execExitCode(from: "ok\n__FS_EXIT__:0"), 0)
        XCTAssertEqual(SFTPDeletePolicy.execExitCode(
            from: "rm: cannot remove: Permission denied\n__FS_EXIT__:1"), 1)
        XCTAssertNil(SFTPDeletePolicy.execExitCode(from: "no marker"))
    }

    func testPortAndSocksFieldValidation() {
        XCTAssertTrue(NetworkEndpointPolicy.isValidPort(22))
        XCTAssertFalse(NetworkEndpointPolicy.isValidPort(0))
        XCTAssertFalse(NetworkEndpointPolicy.isValidPort(65536))
        XCTAssertFalse(NetworkEndpointPolicy.isValidPort(-1))
        XCTAssertTrue(NetworkEndpointPolicy.socks5FieldFits(
            String(repeating: "a", count: 255)))
        XCTAssertFalse(NetworkEndpointPolicy.socks5FieldFits(
            String(repeating: "a", count: 256)))
    }

    func testHTTPAuthorityBracketsIPv6AndRejectsInjection() {
        XCTAssertEqual(NetworkEndpointPolicy.httpAuthority(
            host: "::1", port: 22), "[::1]:22")
        XCTAssertEqual(NetworkEndpointPolicy.httpAuthority(
            host: "example.com", port: 443), "example.com:443")
        XCTAssertNil(NetworkEndpointPolicy.httpAuthority(
            host: "a\r\nInjected: 1", port: 80))
        XCTAssertNil(NetworkEndpointPolicy.httpAuthority(host: "h", port: 0))
        XCTAssertFalse(NetworkEndpointPolicy.headerValueIsSafe("a\nb"))
    }

    func testLoopbackBindHostDetection() {
        for host in ["", "127.0.0.1", "127.5.0.9", "localhost",
                     "LOCALHOST.", "::1", "[::1]"] {
            XCTAssertTrue(NetworkEndpointPolicy.isLoopbackBindHost(host), host)
        }
        for host in ["0.0.0.0", "::", "192.168.1.5", "example.com",
                     "127.0.0.999"] {
            XCTAssertFalse(NetworkEndpointPolicy.isLoopbackBindHost(host), host)
        }
    }

    func testForwardValidation() {
        XCTAssertEqual(NetworkEndpointPolicy.validateForward(
            kind: "local", enabled: false, bindHost: "127.0.0.1",
            bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80,
            allowNonLoopback: false), .disabled)
        XCTAssertEqual(NetworkEndpointPolicy.validateForward(
            kind: "local", enabled: true, bindHost: "127.0.0.1",
            bindPort: 70000, targetHost: "127.0.0.1", targetPort: 80,
            allowNonLoopback: false), .invalidBindPort)
        XCTAssertEqual(NetworkEndpointPolicy.validateForward(
            kind: "local", enabled: true, bindHost: "127.0.0.1",
            bindPort: 8080, targetHost: "", targetPort: 80,
            allowNonLoopback: false), .invalidTarget)
        XCTAssertEqual(NetworkEndpointPolicy.validateForward(
            kind: "dynamic", enabled: true, bindHost: "0.0.0.0",
            bindPort: 1080, targetHost: "", targetPort: 0,
            allowNonLoopback: false), .needsNonLoopbackConfirmation)
        XCTAssertEqual(NetworkEndpointPolicy.validateForward(
            kind: "dynamic", enabled: true, bindHost: "0.0.0.0",
            bindPort: 1080, targetHost: "", targetPort: 0,
            allowNonLoopback: true), .ok)
    }

    func testSocks5ServerReplyCodes() {
        XCTAssertEqual(NetworkEndpointPolicy.socks5ServerReplyCode(
            version: 0x05, command: 0x01, reserved: 0, addressType: 0x03,
            port: 443), 0x00)
        XCTAssertEqual(NetworkEndpointPolicy.socks5ServerReplyCode(
            version: 0x05, command: 0x02, reserved: 0, addressType: 0x01,
            port: 443), 0x07)
        XCTAssertEqual(NetworkEndpointPolicy.socks5ServerReplyCode(
            version: 0x05, command: 0x01, reserved: 0, addressType: 0x09,
            port: 443), 0x08)
        XCTAssertEqual(NetworkEndpointPolicy.socks5ServerReplyCode(
            version: 0x05, command: 0x01, reserved: 0, addressType: 0x01,
            port: 0), 0x01)
    }
}
