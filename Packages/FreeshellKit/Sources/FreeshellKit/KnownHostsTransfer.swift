import Foundation
import CryptoKit

/// 已知主机导入/导出（脱敏：只有主机名、端口、指纹、算法与时间，
/// 不含公钥本体以外的任何凭据；公钥本身是公开信息）。
public struct KnownHostsTransfer: Codable, Equatable {
    public var version: Int
    public var exportedAt: Date
    public var hosts: [KnownHost]

    public init(version: Int = 1, exportedAt: Date = Date(), hosts: [KnownHost] = []) {
        self.version = version
        self.exportedAt = exportedAt
        self.hosts = hosts
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    /// 解析导入内容：支持本格式 JSON，也支持 OpenSSH known_hosts 文本行
    /// （host[,host2] algorithm base64key；哈希主机名 |1|… 无法还原，跳过）。
    /// 指纹由公钥 blob 的 SHA256 计算，与 App 内 TOFU 指纹口径一致。
    public static func parse(_ data: Data) throws -> [KnownHost] {
        if let decoded = try? JSONDecoder.iso8601.decode(KnownHostsTransfer.self, from: data) {
            return decoded.hosts.filter { !$0.hostKey.isEmpty && !$0.fingerprint.isEmpty }
        }
        if let list = try? JSONDecoder.iso8601.decode([KnownHost].self, from: data) {
            return list.filter { !$0.hostKey.isEmpty && !$0.fingerprint.isEmpty }
        }
        let text = String(decoding: data, as: UTF8.self)
        var result: [KnownHost] = []
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: " ").map(String.init)
            let knownAlgorithms = ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256",
                                   "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
                                   "sk-ssh-ed25519@openssh.com",
                                   "sk-ecdsa-sha2-nistp256@openssh.com"]
            guard parts.count >= 3, !parts[0].hasPrefix("|"),
                  knownAlgorithms.contains(parts[1]),
                  let keyBlob = Data(base64Encoded: parts[2]),
                  keyBlob.count >= 16 else { continue }
            let fingerprint = "SHA256:" + Data(SHA256.hash(data: keyBlob)).base64EncodedString()
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
            var inheritedPort = 22
            for entry in parts[0].split(separator: ",") {
                var hostname = String(entry)
                var port = inheritedPort
                if hostname.hasPrefix("["), let close = hostname.firstIndex(of: "]") {
                    let rest = hostname[hostname.index(after: close)...]
                    if rest.hasPrefix(":"), let parsed = Int(rest.dropFirst()) {
                        port = parsed
                    }
                    hostname = String(hostname[hostname.index(after: hostname.startIndex)..<close])
                    inheritedPort = port
                }
                guard !hostname.isEmpty else { continue }
                let publicKeyLine = "\(parts[1]) \(parts[2])"
                result.append(KnownHost(
                    hostKey: KnownHost.makeHostKey(hostname: hostname, port: port),
                    fingerprint: fingerprint,
                    publicKeyData: Data(publicKeyLine.utf8),
                    algorithm: parts[1]))
            }
        }
        if result.isEmpty { throw KnownHostsTransferError.unrecognized }
        return result
    }
}

public enum KnownHostsTransferError: Error {
    case unrecognized
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// 导入合并结果：新增、相同跳过、冲突（同 hostKey 不同指纹，需用户决定）。
public struct KnownHostsMergeResult: Equatable {
    public var merged: [KnownHost]
    public var added: Int
    public var skippedIdentical: Int
    public var conflicts: [KnownHost]
}

public enum KnownHostsMerger {
    /// 合并导入记录：新主机直接加入；指纹相同跳过；指纹不同列入冲突，
    /// 默认保留本地（不静默覆盖信任记录），由 UI 让用户逐条决定。
    public static func merge(existing: [KnownHost],
                             imported: [KnownHost]) -> KnownHostsMergeResult {
        var merged = existing
        var added = 0
        var skipped = 0
        var conflicts: [KnownHost] = []
        for candidate in imported {
            if let index = merged.firstIndex(where: { $0.hostKey == candidate.hostKey }) {
                if merged[index].fingerprint == candidate.fingerprint {
                    skipped += 1
                } else {
                    conflicts.append(candidate)
                }
            } else {
                merged.append(candidate)
                added += 1
            }
        }
        return KnownHostsMergeResult(merged: merged, added: added,
                                     skippedIdentical: skipped, conflicts: conflicts)
    }

    /// 用户确认后用导入记录覆盖冲突项。
    public static func applyingConflicts(_ conflicts: [KnownHost],
                                         to existing: [KnownHost]) -> [KnownHost] {
        var result = existing
        for conflict in conflicts {
            result.removeAll { $0.hostKey == conflict.hostKey }
            result.append(conflict)
        }
        return result
    }
}

/// 监控历史导出（CSV / JSON），纯函数便于单测。
public enum MonitorHistoryExport {
    public static func csv(_ history: [MonitorSnapshot]) -> String {
        var lines = ["timestamp,cpu_percent,memory_percent,disk_percent,"
            + "net_rx_rate_bps,net_tx_rate_bps,load1,load5,load15,process_count"]
        let formatter = ISO8601DateFormatter()
        for snap in history {
            let memory = percent(used: snap.memoryUsed, total: snap.memoryTotal)
            let disk = percent(used: snap.diskUsed, total: snap.diskTotal)
            lines.append([
                formatter.string(from: snap.timestamp),
                format(snap.cpuTotalPercent), format(memory), format(disk),
                format(snap.netRxRate), format(snap.netTxRate),
                format(snap.load1), format(snap.load5), format(snap.load15),
                String(snap.processCount),
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func json(_ history: [MonitorSnapshot]) throws -> Data {
        struct Record: Encodable {
            var timestamp: String
            var cpuPercent: Double
            var memoryPercent: Double
            var diskPercent: Double
            var netRxRateBps: Double
            var netTxRateBps: Double
            var load1: Double
            var load5: Double
            var load15: Double
            var processCount: Int
        }
        let formatter = ISO8601DateFormatter()
        let records = history.map { snap in
            Record(timestamp: formatter.string(from: snap.timestamp),
                   cpuPercent: snap.cpuTotalPercent,
                   memoryPercent: percent(used: snap.memoryUsed, total: snap.memoryTotal),
                   diskPercent: percent(used: snap.diskUsed, total: snap.diskTotal),
                   netRxRateBps: snap.netRxRate, netTxRateBps: snap.netTxRate,
                   load1: snap.load1, load5: snap.load5, load15: snap.load15,
                   processCount: snap.processCount)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(records)
    }

    static func percent(used: UInt64, total: UInt64) -> Double {
        total > 0 ? Double(used) / Double(total) * 100 : 0
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}

/// 一次阈值突破（供告警汇总合并成一条通知，防刷屏）。
public struct MonitorBreach: Equatable {
    public var kind: String
    public var value: Double
    public var threshold: Double
    public init(kind: String, value: Double, threshold: Double) {
        self.kind = kind; self.value = value; self.threshold = threshold
    }
}

public enum MonitorAlertAggregator {
    /// 从快照算出全部突破项（CPU / 内存 / 磁盘）。
    public static func breaches(snapshot: MonitorSnapshot,
                                cpuThreshold: Double,
                                memoryThreshold: Double,
                                diskThreshold: Double,
                                cpuLabel: String = "CPU",
                                memoryLabel: String = "Memory",
                                diskLabel: String = "Disk") -> [MonitorBreach] {
        var result: [MonitorBreach] = []
        if snapshot.cpuTotalPercent >= cpuThreshold {
            result.append(MonitorBreach(kind: cpuLabel,
                                        value: snapshot.cpuTotalPercent,
                                        threshold: cpuThreshold))
        }
        let memory = MonitorHistoryExport.percent(used: snapshot.memoryUsed,
                                                  total: snapshot.memoryTotal)
        if snapshot.memoryTotal > 0, memory >= memoryThreshold {
            result.append(MonitorBreach(kind: memoryLabel, value: memory,
                                        threshold: memoryThreshold))
        }
        let disk = MonitorHistoryExport.percent(used: snapshot.diskUsed,
                                                total: snapshot.diskTotal)
        if snapshot.diskTotal > 0, disk >= diskThreshold {
            result.append(MonitorBreach(kind: diskLabel, value: disk,
                                        threshold: diskThreshold))
        }
        return result
    }

    /// 冷却判定：同一主机汇总通知在冷却期内只发一条。
    public static func shouldNotify(lastNotifiedAt: Date?, now: Date,
                                    cooldownSeconds: Double) -> Bool {
        guard let lastNotifiedAt else { return true }
        return now.timeIntervalSince(lastNotifiedAt) >= cooldownSeconds
    }
}

/// 危险命令判定（批量片段与自定义监控卡片共用口径）。
public enum DangerousCommand {
    private static let patterns = [
        "rm -rf", "rm -fr", "mkfs", "dd if=", "shutdown", "reboot",
        "poweroff", "halt", "kill -9", "killall", "chmod 777",
        "chmod -r 777", "> /dev/sd", "fdisk", "parted", "wipefs",
        "systemctl stop", "systemctl disable", "docker rm", "docker rmi",
        "docker system prune", "iptables -f", "ufw disable",
    ]

    public static func isDangerous(_ command: String) -> Bool {
        !matchedPatterns(in: command).isEmpty
    }

    /// 命中的危险模式标签（保序），供粘贴保护预览里明示风险来源。
    public static func matchedPatterns(in command: String) -> [String] {
        let lowered = command.lowercased()
        return patterns.filter { lowered.contains($0) }
    }
}
