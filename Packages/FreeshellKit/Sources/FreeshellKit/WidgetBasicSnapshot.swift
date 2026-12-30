import Foundation

/// 基础快照写入：保存主机 / 连接成功 / 断开时即可写主机名与在线状态，
/// 不依赖用户打开监控页采样。指标（CPU/内存等）仍由监控采样补齐；
/// 基础写入只动名字/地址/在线状态与时间，不编造指标。
///
/// 合并规则（纯函数可单测）：
/// - 已有条目保留其指标，但「离线 -> 在线」是新会话，旧指标已不代表
///   当前状态，清除后等低频采样补齐，避免旧指标冒充实时；
/// - 在线 -> 离线保留指标供对照（online=false 已明确标注）；
/// - 已删主机条目随 validHostIDs / sync 列表一并清掉，不残留小组件。
public extension WidgetSnapshotStore {

    // MARK: - 纯合并逻辑

    /// 把一台主机的基础状态合并进现有快照。
    static func mergingBasicHost(
        into snapshot: WidgetSnapshot?,
        host: HostProfile,
        online: Bool,
        validHostIDs: Set<UUID>? = nil,
        order: [UUID] = [],
        now: Date = Date()
    ) -> WidgetSnapshot {
        var result = snapshot ?? WidgetSnapshot(generatedAt: now, hosts: [])
        if let validHostIDs = validHostIDs {
            result.hosts.removeAll { !validHostIDs.contains($0.id) }
        }
        let existing = result.hosts.first { $0.id == host.id }
        let reconnected = online && existing != nil && existing?.online == false
        var entry = WidgetHostSnapshot(
            id: host.id,
            name: host.name.isEmpty ? host.hostname : host.name,
            hostname: host.hostname,
            online: online,
            updatedAt: now)
        if let existing = existing, !reconnected {
            entry.cpuPercent = existing.cpuPercent
            entry.memoryPercent = existing.memoryPercent
            entry.diskPercent = existing.diskPercent
            entry.load1 = existing.load1
            entry.uptimeSeconds = existing.uptimeSeconds
            entry.netRxRate = existing.netRxRate
            entry.netTxRate = existing.netTxRate
        }
        result.hosts.removeAll { $0.id == host.id }
        result.hosts.insert(entry, at: 0)
        if !order.isEmpty {
            result.hosts.sort {
                (order.firstIndex(of: $0.id) ?? Int.max)
                    < (order.firstIndex(of: $1.id) ?? Int.max)
            }
        }
        result.generatedAt = now
        return result
    }

    /// 把全部已保存主机同步为基础快照（保存/删除/导入主机后调用）。
    /// - Parameter onlineHostIDs: 当前已连接主机集合；nil 表示不改变
    ///   现有在线标记（仅同步主机名单时用，避免把已连接主机误标离线）。
    /// 排序：收藏优先，其次 sortIndex，与小组件展示顺序一致。
    static func mergingBasicHosts(
        into snapshot: WidgetSnapshot?,
        hosts: [HostProfile],
        onlineHostIDs: Set<UUID>? = nil,
        now: Date = Date()
    ) -> WidgetSnapshot {
        let existingByID = Dictionary(
            (snapshot?.hosts ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        let ordered = hosts.sorted {
            ($0.isFavorite ? 0 : 1, $0.sortIndex)
                < ($1.isFavorite ? 0 : 1, $1.sortIndex)
        }
        let entries = ordered.map { host -> WidgetHostSnapshot in
            let existing = existingByID[host.id]
            let online = onlineHostIDs?.contains(host.id)
                ?? existing?.online ?? false
            let reconnected = online && existing != nil
                && existing?.online == false && onlineHostIDs != nil
            var entry = WidgetHostSnapshot(
                id: host.id,
                name: host.name.isEmpty ? host.hostname : host.name,
                hostname: host.hostname,
                online: online,
                updatedAt: now)
            if let existing = existing, !reconnected {
                entry.cpuPercent = existing.cpuPercent
                entry.memoryPercent = existing.memoryPercent
                entry.diskPercent = existing.diskPercent
                entry.load1 = existing.load1
                entry.uptimeSeconds = existing.uptimeSeconds
                entry.netRxRate = existing.netRxRate
                entry.netTxRate = existing.netTxRate
            }
            return entry
        }
        return WidgetSnapshot(generatedAt: now, hosts: entries)
    }

    // MARK: - 落盘 API（调用方负责刷新小组件时间线）

    /// 写入单台主机基础状态（连接成功 online=true / 断开 false /
    /// 保存主机后按当前连接状态）。返回是否写盘成功；App Group
    /// 不可用时写降级目录并返回 true，小组件仍读不到——调用方应
    /// 另查 `isAppGroupAvailable` 做 UI 提示，不要把 true 当同步成功。
    @discardableResult
    func upsertBasicHost(_ host: HostProfile, online: Bool,
                         validHostIDs: Set<UUID>? = nil,
                         order: [UUID] = [],
                         now: Date = Date()) -> Bool {
        let merged = Self.mergingBasicHost(
            into: load(), host: host, online: online,
            validHostIDs: validHostIDs, order: order, now: now)
        do {
            try save(merged)
            return true
        } catch {
            return false
        }
    }

    /// 同步全部已保存主机名单为基础快照（保存/删除/导入后调用）。
    @discardableResult
    func syncBasicHosts(_ hosts: [HostProfile],
                        onlineHostIDs: Set<UUID>? = nil,
                        now: Date = Date()) -> Bool {
        let merged = Self.mergingBasicHosts(
            into: load(), hosts: hosts,
            onlineHostIDs: onlineHostIDs, now: now)
        do {
            try save(merged)
            return true
        } catch {
            return false
        }
    }
}
