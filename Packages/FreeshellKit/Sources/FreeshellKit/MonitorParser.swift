import Foundation

// MARK: - 监控采样格式（定版，主 App 按 sampleScript 执行，解析器按此解析）
//
// 输出为分段 KEY=VALUE，段头 ===NAME===，以 ===END=== 收尾：
//   ===META===    hostname= / kernel= / os= / uptime=秒 / load=1 5 15 / procs=进程数
//   ===CPU1===    每行 "cpu" 或 "cpuN" 后跟 /proc/stat 原始计数（第一次采样）
//   ===CPU2===    0.5 秒后第二次采样，格式同上；解析器用两次差值算总/每核百分比
//   ===MEM===     mem_total_kb= mem_available_kb= swap_total_kb= swap_free_kb=
//   ===DISK===    disk_mount= disk_total_kb= disk_used_kb=
//   ===NET===     net_rx_bytes= net_tx_bytes=（非 lo 接口累计合计；速率结合 previous 快照算）
//   ===PS===      每行 pid|pcpu|pmem|command
//   ===DOCKER===  每行 id|name|image|status|state（无 docker 时整段为空）
//   ===SERVICES=== 每行 name|load|active|sub
//   ===PORTS===   每行一个监听端口号
//   ===END===
// 解析容错：缺段/坏行不崩，对应字段给 0 / 空。

/// 监控采样输出解析器。
public enum MonitorParser {

    /// 主 App 在远端 exec 的采样脚本（POSIX sh，兼容主流 Linux 发行版）。
    /// 只读系统信息，不写文件；docker/systemctl/ss 不存在时对应段为空。
    public static let sampleScript = """
    echo '===META==='
    echo "hostname=$(hostname 2>/dev/null)"
    echo "kernel=$(uname -r 2>/dev/null)"
    os_name=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | head -n 1 | tr -d '"')
    echo "os=$os_name"
    echo "uptime=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
    echo "load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
    echo "procs=$(ps -e --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    echo '===CPU1==='
    grep '^cpu' /proc/stat 2>/dev/null
    sleep 0.5
    echo '===CPU2==='
    grep '^cpu' /proc/stat 2>/dev/null
    echo '===MEM==='
    awk '/^MemTotal:/{print "mem_total_kb="$2} /^MemAvailable:/{print "mem_available_kb="$2} /^SwapTotal:/{print "swap_total_kb="$2} /^SwapFree:/{print "swap_free_kb="$2}' /proc/meminfo 2>/dev/null
    echo '===DISK==='
    df -Pk / 2>/dev/null | awk 'NR==2{print "disk_mount="$6; print "disk_total_kb="$2; print "disk_used_kb="$3}'
    echo '===NET==='
    awk 'NR>2{gsub(/:/," ",$1); if($1!="lo"){rx+=$2; tx+=$10}} END{printf "net_rx_bytes=%d\\nnet_tx_bytes=%d\\n", rx, tx}' /proc/net/dev 2>/dev/null
    echo '===PS==='
    ps -eo pid=,pcpu=,pmem=,comm= --sort=-pcpu 2>/dev/null | head -n 20 | awk '{printf "%s|%s|%s|%s\\n", $1, $2, $3, $4}'
    echo '===DOCKER==='
    if command -v docker >/dev/null 2>&1; then docker ps -a --format '{{.ID}}|{{.Names}}|{{.Image}}|{{.Status}}|{{.State}}' 2>/dev/null; fi
    echo '===SERVICES==='
    if command -v systemctl >/dev/null 2>&1; then systemctl list-units --type=service --no-legend --plain 2>/dev/null | awk '{print $1"|"$2"|"$3"|"$4}'; fi
    echo '===PORTS==='
    if command -v ss >/dev/null 2>&1; then ss -tlnH 2>/dev/null | awk '{n=split($4,a,":"); print a[n]}' | sort -un; elif command -v netstat >/dev/null 2>&1; then netstat -tln 2>/dev/null | awk 'NR>2{n=split($4,a,":"); print a[n]}' | sort -un; fi
    echo '===END==='
    """

    /// 解析采样输出。previous 为上次快照（算网络速率），now 为本次采样时刻（测试可注入）。
    public static func parse(_ text: String, previous: MonitorSnapshot? = nil, now: Date = Date()) -> MonitorSnapshot {
        var snapshot = MonitorSnapshot(timestamp: now)
        let sections = splitSections(text)

        if let meta = sections["META"] {
            let kv = keyValues(meta)
            snapshot.hostname = kv["hostname"] ?? ""
            snapshot.kernel = kv["kernel"] ?? ""
            snapshot.osName = kv["os"] ?? ""
            snapshot.uptimeSeconds = Double(kv["uptime"] ?? "") ?? 0
            let loads = (kv["load"] ?? "").split(separator: " ").compactMap { Double($0) }
            if loads.count > 0 { snapshot.load1 = loads[0] }
            if loads.count > 1 { snapshot.load5 = loads[1] }
            if loads.count > 2 { snapshot.load15 = loads[2] }
            snapshot.processCount = Int(kv["procs"] ?? "") ?? 0
        }

        let cpu1 = parseCPULines(sections["CPU1"] ?? [])
        let cpu2 = parseCPULines(sections["CPU2"] ?? [])
        if let first = cpu1["cpu"], let second = cpu2["cpu"] {
            snapshot.cpuTotalPercent = cpuPercent(from: first, to: second)
        }
        let coreNames = cpu2.keys.filter { $0 != "cpu" }.sorted { coreIndex($0) < coreIndex($1) }
        snapshot.cpuPerCore = coreNames.compactMap { name in
            guard let first = cpu1[name], let second = cpu2[name] else { return nil }
            return cpuPercent(from: first, to: second)
        }

        if let mem = sections["MEM"] {
            let kv = keyValues(mem)
            let totalKB = UInt64(kv["mem_total_kb"] ?? "") ?? 0
            let availableKB = UInt64(kv["mem_available_kb"] ?? "") ?? 0
            let swapTotalKB = UInt64(kv["swap_total_kb"] ?? "") ?? 0
            let swapFreeKB = UInt64(kv["swap_free_kb"] ?? "") ?? 0
            snapshot.memoryTotal = totalKB * 1024
            snapshot.memoryUsed = (totalKB >= availableKB ? totalKB - availableKB : 0) * 1024
            snapshot.swapTotal = swapTotalKB * 1024
            snapshot.swapUsed = (swapTotalKB >= swapFreeKB ? swapTotalKB - swapFreeKB : 0) * 1024
        }

        if let disk = sections["DISK"] {
            let kv = keyValues(disk)
            snapshot.diskMount = kv["disk_mount"] ?? "/"
            snapshot.diskTotal = (UInt64(kv["disk_total_kb"] ?? "") ?? 0) * 1024
            snapshot.diskUsed = (UInt64(kv["disk_used_kb"] ?? "") ?? 0) * 1024
        }

        if let net = sections["NET"] {
            let kv = keyValues(net)
            snapshot.netRxBytes = UInt64(kv["net_rx_bytes"] ?? "") ?? 0
            snapshot.netTxBytes = UInt64(kv["net_tx_bytes"] ?? "") ?? 0
        }
        if let previous = previous {
            let dt = now.timeIntervalSince(previous.timestamp)
            if dt > 0 {
                if snapshot.netRxBytes >= previous.netRxBytes {
                    snapshot.netRxRate = Double(snapshot.netRxBytes - previous.netRxBytes) / dt
                }
                if snapshot.netTxBytes >= previous.netTxBytes {
                    snapshot.netTxRate = Double(snapshot.netTxBytes - previous.netTxBytes) / dt
                }
            }
        }

        snapshot.processes = (sections["PS"] ?? []).compactMap { line in
            let parts = splitPipe(line, expected: 4)
            guard parts.count == 4, let pid = Int(parts[0]) else { return nil }
            return ProcessInfo(pid: pid,
                               cpuPercent: Double(parts[1]) ?? 0,
                               memoryPercent: Double(parts[2]) ?? 0,
                               command: parts[3])
        }
        if snapshot.processCount == 0 { snapshot.processCount = snapshot.processes.count }

        snapshot.docker = (sections["DOCKER"] ?? []).compactMap { line in
            let parts = splitPipe(line, expected: 5)
            guard parts.count == 5 else { return nil }
            return DockerContainer(id: parts[0], name: parts[1], image: parts[2], status: parts[3], state: parts[4])
        }

        snapshot.services = (sections["SERVICES"] ?? []).compactMap { line in
            let parts = splitPipe(line, expected: 4)
            guard parts.count == 4 else { return nil }
            return ServiceInfo(name: parts[0], loadState: parts[1], activeState: parts[2], subState: parts[3])
        }

        var seenPorts = Set<Int>()
        snapshot.listeningPorts = (sections["PORTS"] ?? [])
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 > 0 && $0 <= 65535 && seenPorts.insert($0).inserted }
            .sorted()

        return snapshot
    }

    // MARK: - 内部

    /// 按 ===NAME=== 切段；段外内容忽略，===END=== 后忽略。
    static func splitSections(_ text: String) -> [String: [String]] {
        var sections: [String: [String]] = [:]
        var current: String? = nil
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("==="), line.hasSuffix("==="), line.count > 6 {
                let name = String(line.dropFirst(3).dropLast(3)).uppercased()
                if name == "END" { break }
                current = name
                if sections[name] == nil { sections[name] = [] }
                continue
            }
            guard let name = current, !line.isEmpty else { continue }
            sections[name, default: []].append(line)
        }
        return sections
    }

    /// KEY=VALUE 行转字典（值可含 =，只切第一个）。
    static func keyValues(_ lines: [String]) -> [String: String] {
        var result: [String: String] = [:]
        for line in lines {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if result[key] == nil { result[key] = value }
        }
        return result
    }

    /// 解析 /proc/stat cpu 行：名字 -> 计数数组。
    static func parseCPULines(_ lines: [String]) -> [String: [UInt64]] {
        var result: [String: [UInt64]] = [:]
        for line in lines {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let name = parts.first, name.hasPrefix("cpu"), parts.count >= 5 else { continue }
            result[name] = parts.dropFirst().map { UInt64($0) ?? 0 }
        }
        return result
    }

    /// 两次计数差算忙碌百分比：busy = total - (idle + iowait)。
    static func cpuPercent(from first: [UInt64], to second: [UInt64]) -> Double {
        func totals(_ counts: [UInt64]) -> (total: UInt64, idle: UInt64) {
            let total = counts.reduce(0, +)
            let idle = (counts.count > 3 ? counts[3] : 0) + (counts.count > 4 ? counts[4] : 0)
            return (total, idle)
        }
        let a = totals(first), b = totals(second)
        guard b.total > a.total else { return 0 }
        let totalDiff = Double(b.total - a.total)
        let idleDiff = Double(b.idle >= a.idle ? b.idle - a.idle : 0)
        let percent = (1 - idleDiff / totalDiff) * 100
        return min(100, max(0, percent))
    }

    private static func coreIndex(_ name: String) -> Int {
        Int(name.dropFirst(3)) ?? Int.max
    }

    /// 按 | 切分到期望段数：多余的 | 并入倒数第二段（docker status）或最后一段（ps command）。
    /// 实现：先全切，若段数多于 expected，把中间多余部分合并进第 expected-1 段（0 基 expected-2 之后全部再切尾）。
    static func splitPipe(_ line: String, expected: Int) -> [String] {
        let parts = line.split(separator: "|", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard parts.count > expected, expected >= 2 else { return parts }
        // 保留前 expected-1 段，其余合并为最后一段（ps 的 command 含 | 时正确；
        // docker 的 status 含 | 时会并入 state，属可接受的容错降级）。
        return Array(parts.prefix(expected - 1)) + [parts.dropFirst(expected - 1).joined(separator: "|")]
    }
}
