import Foundation
import SwiftUI
import FreeshellKit
#if canImport(WidgetKit)
import WidgetKit
#endif

/// 监控采样：SSH exec 通道定时跑脚本读 /proc，服务器零安装。
/// 输出格式与 FreeshellKit.MonitorParser 约定一致。
enum MonitorScript {
    static let script = """
    echo ===META===
    echo "hostname=$(hostname)"
    echo "kernel=$(uname -r)"
    echo "os=$(. /etc/os-release 2>/dev/null; echo ${PRETTY_NAME:-Linux})"
    echo "uptime=$(cut -d. -f1 /proc/uptime)"
    echo "load=$(cut -d' ' -f1-3 /proc/loadavg)"
    echo "procs=$(ls -d /proc/[0-9]* 2>/dev/null | wc -l)"
    echo ===CPU1===
    grep -E '^cpu[0-9]* ' /proc/stat
    sleep 0.5
    echo ===CPU2===
    grep -E '^cpu[0-9]* ' /proc/stat
    echo ===MEM===
    awk '/^MemTotal:/{print "mem_total_kb="$2} /^MemAvailable:/{print "mem_available_kb="$2} /^SwapTotal:/{print "swap_total_kb="$2} /^SwapFree:/{print "swap_free_kb="$2}' /proc/meminfo
    echo ===DISK===
    df -Pk / | awk 'NR==2{print "disk_mount="$6; print "disk_total_kb="$2; print "disk_used_kb="$3}'
    echo ===NET===
    awk 'NR>2 && $1!="lo:" {rx+=$2; tx+=$10} END{print "net_rx_bytes="rx; print "net_tx_bytes="tx}' /proc/net/dev
    echo ===PS===
    ps -eo pid=,pcpu=,pmem=,comm= --sort=-pcpu 2>/dev/null | head -15 | awk '{printf "%s|%s|%s|%s\\n",$1,$2,$3,$4}'
    echo ===DOCKER===
    docker ps -a --format '{{.ID}}|{{.Names}}|{{.Image}}|{{.Status}}|{{.State}}' 2>/dev/null | head -30
    echo ===SERVICES===
    systemctl list-units --type=service --no-legend --plain --no-pager 2>/dev/null | head -40 | awk '{printf "%s|%s|%s|%s\\n",$1,$2,$3,$4}'
    echo ===PORTS===
    ss -tlnH 2>/dev/null | awk '{n=split($4,a,":"); print a[n]}' | sort -un | head -60
    echo ===END===
    """
}

final class MonitorService: ObservableObject {
    @Published var snapshot: MonitorSnapshot?
    @Published var errorText: String?
    @Published var isSampling = false
    private var task: Task<Void, Never>?
    private var previous: MonitorSnapshot?

    @MainActor
    func start(connection: SSHConnection, host: HostProfile, state: AppState) {
        stop()
        isSampling = true
        task = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let output = try await connection.exec(MonitorScript.script)
                    let snap = MonitorParser.parse(output, previous: self.previous)
                    self.previous = snap
                    await MainActor.run {
                        self.snapshot = snap
                        self.errorText = nil
                        WidgetSnapshotWriter.write(host: host, snapshot: snap, online: true, state: state)
                    }
                } catch {
                    await MainActor.run { self.errorText = error.localizedDescription }
                }
                let interval = max(state.settings.monitorIntervalSeconds, 1)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        isSampling = false
    }

    func dockerAction(connection: SSHConnection, containerID: String, action: String) async throws {
        let allowed = ["start", "stop", "restart"]
        guard allowed.contains(action) else { return }
        _ = try await connection.exec("docker \(action) \(TerminalSession.shellQuoted(containerID))")
    }

    func serviceAction(connection: SSHConnection, service: String, action: String) async throws {
        let allowed = ["start", "stop", "restart"]
        guard allowed.contains(action) else { return }
        _ = try await connection.exec("systemctl \(action) \(TerminalSession.shellQuoted(service))")
    }
}

/// 把监控快照写入 App Group，供小组件信息面板读取；同时刷新小组件时间线。
enum WidgetSnapshotWriter {
    static func write(host: HostProfile, snapshot: MonitorSnapshot?, online: Bool, state: AppState) {
        var current = WidgetSnapshotStore().load() ?? WidgetSnapshot(generatedAt: Date(), hosts: [])
        let entry = WidgetHostSnapshot(
            id: host.id,
            name: host.name.isEmpty ? host.hostname : host.name,
            hostname: host.hostname,
            online: online,
            cpuPercent: snapshot?.cpuTotalPercent,
            memoryPercent: snapshot.flatMap { s in
                s.memoryTotal > 0 ? Double(s.memoryUsed) / Double(s.memoryTotal) * 100 : nil
            },
            diskPercent: snapshot.flatMap { s in
                s.diskTotal > 0 ? Double(s.diskUsed) / Double(s.diskTotal) * 100 : nil
            },
            load1: snapshot?.load1,
            uptimeSeconds: snapshot?.uptimeSeconds,
            netRxRate: snapshot?.netRxRate,
            netTxRate: snapshot?.netTxRate,
            updatedAt: Date())
        current.hosts.removeAll { $0.id == host.id }
        current.hosts.insert(entry, at: 0)
        // 收藏与最近优先，保留全部已采样主机供大尺寸小组件展示
        let order = state.hosts.sorted {
            ($0.isFavorite ? 0 : 1, $0.sortIndex) < ($1.isFavorite ? 0 : 1, $1.sortIndex)
        }.map { $0.id }
        current.hosts.sort {
            (order.firstIndex(of: $0.id) ?? 999) < (order.firstIndex(of: $1.id) ?? 999)
        }
        current.generatedAt = Date()
        try? WidgetSnapshotStore().save(current)
        #if canImport(WidgetKit)
        if #available(iOS 14.0, *) {
            WidgetCenter.shared.reloadAllTimelines()
        }
        #endif
    }
}
