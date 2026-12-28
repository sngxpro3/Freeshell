import XCTest
@testable import FreeshellKit

final class SSHConfigParserTests: XCTestCase {

    func testBasicHost() {
        let text = """
        Host web
            HostName example.com
            Port 2222
            User alice
            IdentityFile ~/.ssh/id_ed25519
        """
        let entries = SSHConfigParser.parse(text)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].aliases, ["web"])
        XCTAssertEqual(entries[0].hostName, "example.com")
        XCTAssertEqual(entries[0].port, 2222)
        XCTAssertEqual(entries[0].user, "alice")
        XCTAssertTrue(entries[0].identityFile?.hasSuffix("/.ssh/id_ed25519") ?? false)
    }

    func testWildcardDefaultsMergedAndNotReturned() {
        let text = """
        Host *
            User defaultuser
            Port 2200
            ServerAliveInterval 60

        Host db
            HostName db.internal
            User bob
        """
        let entries = SSHConfigParser.parse(text)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].user, "bob")          // 具体值优先
        XCTAssertEqual(entries[0].port, 2200)           // 通配符补缺
        XCTAssertEqual(entries[0].extra["serveraliveinterval"], "60")
    }

    func testEqualsSyntaxCommentsAndCaseInsensitiveKeys() {
        let text = """
        # comment line
        host=app
            hostname = app.example.com # trailing comment
            USER=carol
            ProxyJump bastion
        """
        let entries = SSHConfigParser.parse(text)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].aliases, ["app"])
        XCTAssertEqual(entries[0].hostName, "app.example.com")
        XCTAssertEqual(entries[0].user, "carol")
        XCTAssertEqual(entries[0].proxyJump, "bastion")
    }

    func testMatchBlockSkippedAndMultipleAliases() {
        let text = """
        Host alpha beta
            HostName alpha.example.com

        Match user bob
            HostName should-not-appear.example.com

        Host gamma
            HostName gamma.example.com
        """
        let entries = SSHConfigParser.parse(text)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].aliases, ["alpha", "beta"])
        XCTAssertEqual(entries[1].hostName, "gamma.example.com")
    }

    func testHostProfilesConversion() {
        let entries = SSHConfigParser.parse("""
        Host keyed
            HostName keyed.example.com
            IdentityFile ~/.ssh/id_rsa
        Host plain
        """)
        let profiles = SSHConfigParser.hostProfiles(from: entries)
        XCTAssertEqual(profiles.count, 2)
        XCTAssertEqual(profiles[0].authKind, "key")
        XCTAssertEqual(profiles[0].port, 22)
        XCTAssertEqual(profiles[1].hostname, "plain")   // 无 HostName 时用别名
        XCTAssertEqual(profiles[1].authKind, "password")
    }

    func testEmptyInput() {
        XCTAssertTrue(SSHConfigParser.parse("").isEmpty)
        XCTAssertTrue(SSHConfigParser.parse("# only comments\n").isEmpty)
    }
}
