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
    /// 自定义卡片失败文案（与上次成功结果分开，不覆盖好数据）。
    @Published var customErrors: [UUID: String] = [:]
    /// 当前绑定主机与最近成功采样时间（stale 判定/卡片绑定）。
    @Published private(set) var boundHostID: UUID?
    @Published private(set) var boundHostMonitorEnabled = true
    @Published private(set) var lastSuccessAt: Date?
    /// 代次：每次 start/stop 递增，旧连接迟到结果一律丢弃，
    /// 防切主机/重连后旧采样写进新主机页面与小组件。
    private var generation = 0
    private var boundHost: HostProfile?
    private var boundState: AppState?

    /// 快照是否已过期（超过有效间隔 3 倍且至少 30 秒无成功采样）。
    func isStale(now: Date = Date(), state: AppState) -> Bool {
        guard snapshot != nil else { return false }
        let interval = WidgetSamplingPolicy.interval(
            base: state.settings.monitorIntervalSeconds, fullMode: fullMode,
            powerSaving: state.settings.powerSavingEnabled
                || ProcessInfo.processInfo.isLowPowerModeEnabled)
        guard let lastSuccessAt else { return true }
        return now.timeIntervalSince(lastSuccessAt)
            > WidgetSamplingPolicy.staleAfter(effectiveInterval: interval)
    }
    /// 全量模式（监控页可见时）：高频采样、重脚本每轮跑；否则低频采样（WidgetSamplingPolicy）。
    var fullMode = false
    private var task: Task<Void, Never>?
    private var previous: MonitorSnapshot?
    private var round = 0
    private var lastWidgetReload: Date?
    private var lastAlertAt: Date?
    private var lastCustomSample: [UUID: Date] = [:]

    /// monitorEnabled 语义：关闭时自动采样不启动；用户显式打开监控页
    /// 时传 explicit=true 才采样（详情页自动挂载传 false）。
    @MainActor
    func start(connection: SSHConnection, host: HostProfile, state: AppState,
               explicit: Bool = false) {
        stop()
        boundHostID = host.id
        boundHostMonitorEnabled = host.monitorEnabled
        boundHost = host
        boundState = state
        // 连接成功即写基础快照（主机名/在线），不依赖打开监控页采样；
        // 指标由随后低频采样补齐。monitorEnabled 只管采样，不管在线状态。
        WidgetSnapshotWriter.writeBasic(host: host, online: true, state: state)
        guard host.monitorEnabled || explicit else {
            snapshot = nil
            history = []
            errorText = nil
            return
        }
        generation += 1
        let gen = generation
        isSampling = true
        round = 0
        previous = nil
        snapshot = nil
        history = []
        errorText = nil
        lastSuccessAt = nil
        customResults = [:]
        customUpdatedAt = [:]
        customErrors = [:]
        lastCustomSample = [:]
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
                    let output = try await Self.execWithTimeout(
                        connection: connection, command: MonitorScript.script,
                        timeout: 20)
                    guard self.isCurrent(gen) else { return }
                    var snap = MonitorParser.parse(output, previous: self.previous)
                    // 重脚本低频合并：监控页每轮，非监控页每 10 轮
                    // （低频采样下约 10 分钟），其余沿用上帧重数据。
                    if WidgetSamplingPolicy.shouldRunHeavyScript(
                        round: self.round, fullMode: self.fullMode) {
                        if let heavy = try? await Self.execWithTimeout(
                            connection: connection,
                            command: MonitorScript.heavyScript, timeout: 20) {
                            guard self.isCurrent(gen) else { return }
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
                    guard self.isCurrent(gen) else { return }
                    self.previous = snap
                    await MainActor.run {
                        guard self.isCurrent(gen) else { return }
                        self.snapshot = snap
                        self.history.append(snap)
                        if self.history.count > 60 {
                            self.history.removeFirst(self.history.count - 60)
                        }
                        self.errorText = nil
                        self.lastSuccessAt = Date()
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
                    guard self.isCurrent(gen), !Task.isCancelled else { return }
                    await MainActor.run {
                        guard self.isCurrent(gen) else { return }
                        self.errorText = LocalizedErrorText.text(for: error)
                        // 采样失败即把小组件标离线，不让旧 online 冒充实时。
                        WidgetSnapshotWriter.write(host: host, snapshot: self.snapshot,
                                                   online: false, state: state)
                    }
                }
                guard self.isCurrent(gen) else { return }
                // 自定义卡片：仅监控页全量模式采样，不与交互输入抢占；
                // 按卡片间隔到期才跑，省电模式拉长 3 倍。
                if self.fullMode {
                    await self.sampleCustomCards(connection: connection,
                                                 state: state, generation: gen)
                }
                // 监控页高频不变；非监控页低频 60 秒、省电/低电量
                // 180 秒，只为小组件供数，不抢终端通道。
                let interval = WidgetSamplingPolicy.interval(
                    base: state.settings.monitorIntervalSeconds,
                    fullMode: self.fullMode,
                    powerSaving: state.settings.powerSavingEnabled
                        || ProcessInfo.processInfo.isLowPowerModeEnabled)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    private func isCurrent(_ gen: Int) -> Bool {
        gen == generation && !Task.isCancelled
    }

    /// exec 超时竞速：continuation 先到先得，超时抛错进入失败路径，
    /// 迟到结果丢弃（不用 TaskGroup，它会等子任务结束使超时失效）。
    private static func execWithTimeout(connection: SSHConnection,
                                        command: String,
                                        timeout: TimeInterval,
                                        maxResponseSize: Int = 4 * 1024 * 1024)
        async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ result: Result<String, Error>) {
                lock.lock()
                guard !resumed else { lock.unlock(); return }
                resumed = true
                lock.unlock()
                continuation.resume(with: result)
            }
            Task {
                do {
                    finish(.success(try await connection.exec(
                        command, maxResponseSize: maxResponseSize)))
                } catch {
                    finish(.failure(error))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.failure(FreeshellError.message(
                    L10n.t("error.network.timeout"))))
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
    private func sampleCustomCards(connection: SSHConnection, state: AppState,
                                   generation gen: Int) async {
        let powerSaving = state.settings.powerSavingEnabled
            || ProcessInfo.processInfo.isLowPowerModeEnabled
        // 采样开始时快照卡片定义；执行期间卡片被编辑/删除则结果作废，
        // 防旧命令输出写进新卡片。
        for card in state.settings.customMonitorCards
        where !card.command.trimmingCharacters(in: .whitespaces).isEmpty {
            guard isCurrent(gen) else { return }
            let interval = MonitorTiming.customEffectiveInterval(
                base: card.intervalSeconds, powerSaving: powerSaving)
            if let last = lastCustomSample[card.id],
               Date().timeIntervalSince(last) < interval {
                continue
            }
            lastCustomSample[card.id] = Date()
            do {
                let output = try await Self.execWithTimeout(
                    connection: connection, command: card.command,
                    timeout: 30, maxResponseSize: 64 * 1024)
                guard isCurrent(gen),
                      state.settings.customMonitorCards.first(
                        where: { $0.id == card.id }) == card else { continue }
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run {
                    guard self.isCurrent(gen) else { return }
                    self.customResults[card.id] = String(trimmed.prefix(2000))
                    self.customUpdatedAt[card.id] = Date()
                    self.customErrors[card.id] = nil
                }
            } catch {
                guard isCurrent(gen), !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.isCurrent(gen) else { return }
                    // 失败单独记错误，保留上次成功结果供对照。
                    self.customErrors[card.id] = LocalizedErrorText.text(for: error)
                    self.customUpdatedAt[card.id] = Date()
                }
            }
        }
    }

    /// 卡片删除后清理残留结果。
    func pruneCustomCards(validIDs: Set<UUID>) {
        customResults = customResults.filter { validIDs.contains($0.key) }
        customUpdatedAt = customUpdatedAt.filter { validIDs.contains($0.key) }
        customErrors = customErrors.filter { validIDs.contains($0.key) }
        lastCustomSample = lastCustomSample.filter { validIDs.contains($0.key) }
    }

    /// - Parameter markWidgetOffline: 停止即把小组件标离线（断开/切主机）。
    ///   仅页面消失、会话仍连接时整合方可传 false，避免误标离线。
    func stop(markWidgetOffline: Bool = true) {
        generation += 1
        task?.cancel()
        task = nil
        isSampling = false
        // 停止采样（断开/切主机）即把小组件标离线并刷新，
        // 不等 30 秒节流窗口；从未采样成功也标（基础快照已写在线）。
        if markWidgetOffline, let host = boundHost, let state = boundState {
            WidgetSnapshotWriter.write(host: host, snapshot: snapshot,
                                       online: false, state: state)
        }
        boundHost = nil
        boundState = nil
    }

    func dockerAction(connection: SSHConnection, containerID: String, action: String) async throws {
        let allowed = ["start", "stop", "restart"]
        guard allowed.contains(action) else {
            throw FreeshellError.message(L10n.t("monitor.action.failed"))
        }
        _ = try await connection.exec("docker \(action) \(TerminalSession.shellQuoted(containerID))")
    }

    func serviceAction(connection: SSHConnection, service: String, action: String) async throws {
        let allowed = ["start", "stop", "restart"]
        guard allowed.contains(action) else {
            throw FreeshellError.message(L10n.t("monitor.action.failed"))
        }
        _ = try await connection.exec("systemctl \(action) \(TerminalSession.shellQuoted(service))")
    }
}

/// 把监控快照写入 App Group，供小组件信息面板读取；同时刷新小组件时间线。
/// 组 ID 由 Kit 自动适配证书授权组（AppGroupResolver），此处不写死。
///
/// 整合点（SessionManager/AppState 不在本文件改动范围，由父级接入）：
/// - 保存/删除/导入主机后：`WidgetSnapshotWriter.syncSavedHosts(state: state,
///   onlineHostIDs: <当前已连接主机 id 集合>)`（未知在线集合时传 nil，
///   只同步名单不改在线标记）；
/// - 连接成功：`WidgetSnapshotWriter.writeBasic(host: host, online: true, state: state)`
///   （MonitorService.start 已调用，会话层直连路径可再调一次，幂等）；
/// - 断开/连接失败：`WidgetSnapshotWriter.writeBasic(host: host, online: false, state: state)`。
enum WidgetSnapshotWriter {
    /// 基础快照：主机名/在线状态，不依赖监控页采样。
    static func writeBasic(host: HostProfile, online: Bool, state: AppState) {
        let order = state.hosts.sorted {
            ($0.isFavorite ? 0 : 1, $0.sortIndex) < ($1.isFavorite ? 0 : 1, $1.sortIndex)
        }.map { $0.id }
        WidgetSnapshotStore().upsertBasicHost(
            host, online: online,
            validHostIDs: Set(state.hosts.map { $0.id }), order: order)
        reloadTimelines()
    }

    /// 同步全部已保存主机名单为基础快照（保存/删除/导入主机后）。
    static func syncSavedHosts(state: AppState,
                               onlineHostIDs: Set<UUID>? = nil) {
        WidgetSnapshotStore().syncBasicHosts(
            state.hosts, onlineHostIDs: onlineHostIDs)
        reloadTimelines()
    }

    static func reloadTimelines() {
        #if canImport(WidgetKit)
        if #available(iOS 14.0, *) {
            WidgetCenter.shared.reloadAllTimelines()
        }
        #endif
    }

    static func write(host: HostProfile, snapshot: MonitorSnapshot?, online: Bool, state: AppState) {
        var current = WidgetSnapshotStore().load() ?? WidgetSnapshot(generatedAt: Date(), hosts: [])
        // 无新采样（断开/失败）时保留已有指标供对照，只改在线状态。
        let existing = current.hosts.first { $0.id == host.id }
        var entry = WidgetHostSnapshot(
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
        if snapshot == nil, let existing = existing {
            entry.cpuPercent = existing.cpuPercent
            entry.memoryPercent = existing.memoryPercent
            entry.diskPercent = existing.diskPercent
            entry.load1 = existing.load1
            entry.uptimeSeconds = existing.uptimeSeconds
            entry.netRxRate = existing.netRxRate
            entry.netTxRate = existing.netTxRate
        }
        // 已删主机条目一并清掉，不残留小组件。
        let validIDs = Set(state.hosts.map { $0.id })
        current.hosts.removeAll { $0.id == host.id || !validIDs.contains($0.id) }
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
        reloadTimelines()
    }
}
