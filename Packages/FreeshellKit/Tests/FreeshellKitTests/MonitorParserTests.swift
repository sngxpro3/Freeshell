import XCTest
@testable import FreeshellKit

final class MonitorParserTests: XCTestCase {

    private let sample = """
    ===META===
    hostname=testbox
    kernel=6.8.0-test
    os=Debian GNU/Linux 12
    uptime=90061.5
    load=0.52 0.48 0.40
    procs=142
    ===CPU1===
    cpu  100 0 100 800 0 0 0 0 0 0
    cpu0 60 0 40 400 0 0 0 0 0 0
    cpu1 40 0 60 400 0 0 0 0 0 0
    ===CPU2===
    cpu  150 0 150 900 0 0 0 0 0 0
    cpu0 90 0 60 450 0 0 0 0 0 0
    cpu1 60 0 90 450 0 0 0 0 0 0
    ===MEM===
    mem_total_kb=16384000
    mem_available_kb=8192000
    swap_total_kb=2097152
    swap_free_kb=1048576
    ===DISK===
    disk_mount=/
    disk_total_kb=102400000
    disk_used_kb=51200000
    ===NET===
    net_rx_bytes=2000000
    net_tx_bytes=1000000
    ===PS===
    1234|25.5|3.2|nginx
    567|10.0|1.0|postgres
    ===DOCKER===
    abc123|web|nginx:latest|Up 3 days|running
    def456|db|postgres:16|Exited (0) 2 hours ago|exited
    ===SERVICES===
    ssh.service|loaded|active|running
    cron.service|loaded|inactive|dead
    ===PORTS===
    22
    443
    22
    8080
    ===END===
    """

    func testFullSample() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let snap = MonitorParser.parse(sample, now: now)
        XCTAssertEqual(snap.hostname, "testbox")
        XCTAssertEqual(snap.kernel, "6.8.0-test")
        XCTAssertEqual(snap.osName, "Debian GNU/Linux 12")
        XCTAssertEqual(snap.uptimeSeconds, 90061.5, accuracy: 0.001)
        XCTAssertEqual(snap.load1, 0.52, accuracy: 0.001)
        XCTAssertEqual(snap.load15, 0.40, accuracy: 0.001)
        XCTAssertEqual(snap.processCount, 142)
        // CPU 总：busy 差 100 / total 差 200 = 50%
        XCTAssertEqual(snap.cpuTotalPercent, 50, accuracy: 0.001)
        XCTAssertEqual(snap.cpuPerCore.count, 2)
        XCTAssertEqual(snap.cpuPerCore[0], 50, accuracy: 0.001)
        XCTAssertEqual(snap.memoryTotal, 16_384_000 * 1024)
        XCTAssertEqual(snap.memoryUsed, 8_192_000 * 1024)
        XCTAssertEqual(snap.swapUsed, 1_048_576 * 1024)
        XCTAssertEqual(snap.diskMount, "/")
        XCTAssertEqual(snap.diskPercent ?? 0, 50, accuracy: 0.001)
        XCTAssertEqual(snap.netRxBytes, 2_000_000)
        XCTAssertEqual(snap.netRxRate, 0) // 无 previous 时速率为 0
        XCTAssertEqual(snap.processes.count, 2)
        XCTAssertEqual(snap.processes[0].pid, 1234)
        XCTAssertEqual(snap.processes[0].command, "nginx")
        XCTAssertEqual(snap.docker.count, 2)
        XCTAssertEqual(snap.docker[0].state, "running")
        XCTAssertEqual(snap.services.count, 2)
        XCTAssertEqual(snap.services[0].activeState, "active")
        XCTAssertEqual(snap.listeningPorts, [22, 443, 8080]) // 去重排序
    }

    func testNetworkRateWithPrevious() {
        let now = Date(timeIntervalSince1970: 1_700_000_010)
        var previous = MonitorSnapshot(timestamp: Date(timeIntervalSince1970: 1_700_000_000))
        previous.netRxBytes = 1_000_000
        previous.netTxBytes = 500_000
        let snap = MonitorParser.parse(sample, previous: previous, now: now)
        XCTAssertEqual(snap.netRxRate, 100_000, accuracy: 0.001) // 1MB / 10s
        XCTAssertEqual(snap.netTxRate, 50_000, accuracy: 0.001)
    }

    func testCounterResetGivesZeroRate() {
        let now = Date(timeIntervalSince1970: 1_700_000_010)
        var previous = MonitorSnapshot(timestamp: Date(timeIntervalSince1970: 1_700_000_000))
        previous.netRxBytes = 9_999_999_999 // 比当前大，视为计数器重置
        let snap = MonitorParser.parse(sample, previous: previous, now: now)
        XCTAssertEqual(snap.netRxRate, 0)
    }

    func testMissingSectionsTolerated() {
        let snap = MonitorParser.parse("===META===\nhostname=only\n===END===\n")
        XCTAssertEqual(snap.hostname, "only")
        XCTAssertEqual(snap.cpuTotalPercent, 0)
        XCTAssertTrue(snap.processes.isEmpty)
        XCTAssertTrue(snap.docker.isEmpty)
        XCTAssertTrue(snap.listeningPorts.isEmpty)
        XCTAssertNil(snap.memoryPercent)
    }

    func testGarbageInput() {
        let snap = MonitorParser.parse("not a sample\nat all\n")
        XCTAssertEqual(snap.hostname, "")
        XCTAssertEqual(snap.processCount, 0)
    }

    func testCommandContainingPipe() {
        let text = "===PS===\n42|1.5|0.5|sh -c echo a|b\n===END==="
        let snap = MonitorParser.parse(text)
        XCTAssertEqual(snap.processes.count, 1)
        XCTAssertEqual(snap.processes[0].command, "sh -c echo a|b")
    }
}
