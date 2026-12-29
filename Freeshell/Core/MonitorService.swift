import Foundation
import SwiftUI
import UIKit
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
    echo ===END===
    """

    /// 重脚本：进程/Docker/systemd/端口，非监控页低频采样降抢占。
    static let heavyScript = """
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
    /// 历史采样环（最多 60 帧），供监控曲线绘制。
    @Published var history: [MonitorSnapshot] = []
    @Published var errorText: String?
    @Published var isSampling = false
    /// 自定义监控卡片结果：cardID -> 输出文本（截断保存）。
    @Published var customResults: [UUID: String] = [:]
    @Published var customUpdatedAt: [UUID: Date] = [:]
    /// 全量模式（监控页可见时）：重脚本每轮跑；否则每 5 轮跑一次降抢占。
    var fullMode = false
    private var task: Task<Void, Never>?
    private var previous: MonitorSnapshot?
    private var round = 0
    private var lastWidgetReload: Date?
    private var lastAlertAt: Date?
    private var lastCustomSample: [UUID: Date] = [:]

    @MainActor
    func start(connection: SSHConnection, host: HostProfile, state: AppState) {
        stop()
        isSampling = true
        round = 0
        task = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                // 后台暂停采样省电（回前台自动继续）。
                if UIApplication.shared.applicationState == .background {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    continue
                }
                self.round += 1
                do {
                    let output = try await connection.exec(MonitorScript.script)
                    var snap = MonitorParser.parse(output, previous: self.previous)
                    // 重脚本低频合并：非全量模式每 5 轮一次，其余沿用上帧重数据。
                    if self.fullMode || self.round % 5 == 1 {
                        if let heavy = try? await connection.exec(MonitorScript.heavyScript) {
                            let heavySnap = MonitorParser.parse(heavy)
                            snap.processes = heavySnap.processes
                            snap.docker = heavySnap.docker
                            snap.services = heavySnap.services
                            snap.listeningPorts = heavySnap.listeningPorts
                            if snap.processCount == 0 {
                                snap.processCount = heavySnap.processCount
                            }
                        }
                    } else if let previous = self.previous {
                        snap.processes = previous.processes
                        snap.docker = previous.docker
                        snap.services = previous.services
                        snap.listeningPorts = previous.listeningPorts
                    }
                    self.previous = snap
                    await MainActor.run {
                        self.snapshot = snap
                        self.history.append(snap)
                        if self.history.count > 60 {
                            self.history.removeFirst(self.history.count - 60)
                        }
                        self.errorText = nil
                        self.checkAlerts(snap: snap, host: host, state: state)
                        // Widget 时间线刷新节流到 30 秒一次，避免每轮 reload。
                        if self.lastWidgetReload == nil
                            || Date().timeIntervalSince(self.lastWidgetReload!) > 30 {
                            self.lastWidgetReload = Date()
                            WidgetSnapshotWriter.write(host: host, snapshot: snap,
                                                       online: true, state: state)
                        }
                    }
                } catch {
                    await MainActor.run { self.errorText = error.localizedDescription }
                }
                // 自定义卡片：仅监控页全量模式采样，不与交互输入抢占；
                // 按卡片间隔到期才跑，省电模式拉长 3 倍。
                if self.fullMode {
                    await self.sampleCustomCards(connection: connection, state: state)
                }
                var interval = max(state.settings.monitorIntervalSeconds, 1)
                if state.settings.powerSavingEnabled
                    || ProcessInfo.processInfo.isLowPowerModeEnabled {
                    interval *= 3
                }
                if !self.fullMode {
                    interval = max(interval, 5)
                }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    /// CPU / 内存 / 磁盘阈值告警汇总：同主机全部突破合并成一条通知，
    /// 冷却期内不重复发，防刷屏（identifier 相同也会替换旧通知）。
    @MainActor
    private func checkAlerts(snap: MonitorSnapshot, host: HostProfile, state: AppState) {
        guard state.settings.monitorAlertsEnabled else { return }
        let breaches = MonitorAlertAggregator.breaches(
            snapshot: snap,
            cpuThreshold: state.settings.monitorCPUAlertPercent,
            memoryThreshold: state.settings.monitorMemoryAlertPercent,
            diskThreshold: state.settings.monitorDiskAlertPercent,
            memoryLabel: L10n.t("monitor.memory"),
            diskLabel: L10n.t("monitor.disk"))
        guard !breaches.isEmpty else { return }
        let cooldown = max(state.settings.monitorAlertCooldownMinutes, 1) * 60
        guard MonitorAlertAggregator.shouldNotify(
            lastNotifiedAt: lastAlertAt, now: Date(), cooldownSeconds: cooldown)
        else { return }
        lastAlertAt = Date()
        let hostName = host.name.isEmpty ? host.hostname : host.name
        let body = breaches.map {
            L10n.tf("monitor.alert.body", $0.kind,
                    Int($0.value.rounded()), Int($0.threshold.rounded()))
        }.joined(separator: "\n")
        Notify.post(
            title: L10n.tf("monitor.alert.title", hostName),
            body: body,
            identifier: "freeshell-monitor-\(host.id.uuidString)")
    }

    /// 自定义监控命令采样：到期卡片逐个 exec，结果截断展示；
    /// 失败显示错误文本，不影响主监控。后台已在主循环暂停。
    private func sampleCustomCards(connection: SSHConnection, state: AppState) async {
        let powerSaving = state.settings.powerSavingEnabled
            || ProcessInfo.processInfo.isLowPowerModeEnabled
        for card in state.settings.customMonitorCards
        where !card.command.trimmingCharacters(in: .whitespaces).isEmpty {
            var interval = max(card.intervalSeconds, 10)
            if powerSaving { interval *= 3 }
            if let last = lastCustomSample[card.id],
               Date().timeIntervalSince(last) < interval {
                continue
            }
            lastCustomSample[card.id] = Date()
            do {
                let output = try await connection.exec(
                    card.command, maxResponseSize: 64 * 1024)
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run {
                    self.customResults[card.id] = String(trimmed.prefix(2000))
                    self.customUpdatedAt[card.id] = Date()
                }
            } catch {
                await MainActor.run {
                    self.customResults[card.id] = error.localizedDescription
                    self.customUpdatedAt[card.id] = Date()
                }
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
