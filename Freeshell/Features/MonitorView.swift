import SwiftUI
import FreeshellKit

struct MonitorView: View {
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var service: MonitorService
    var connection: SSHConnection?

    var body: some View {
        ScrollView {
            if let snap = service.snapshot {
                VStack(spacing: 14) {
                    header(snap)
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        MetricCard(title: "CPU",
                                   value: String(format: "%.1f%%", snap.cpuTotalPercent),
                                   percent: snap.cpuTotalPercent,
                                   subtitle: lm.tf("monitor.load", snap.load1, snap.load5, snap.load15))
                        MetricCard(title: lm.t("monitor.memory"),
                                   value: percentText(used: snap.memoryUsed, total: snap.memoryTotal),
                                   percent: percent(used: snap.memoryUsed, total: snap.memoryTotal),
                                   subtitle: "\(FreeshellFormat.bytes(snap.memoryUsed)) / \(FreeshellFormat.bytes(snap.memoryTotal))")
                        MetricCard(title: "Swap",
                                   value: percentText(used: snap.swapUsed, total: snap.swapTotal),
                                   percent: percent(used: snap.swapUsed, total: snap.swapTotal),
                                   subtitle: "\(FreeshellFormat.bytes(snap.swapUsed)) / \(FreeshellFormat.bytes(snap.swapTotal))")
                        MetricCard(title: lm.t("monitor.disk"),
                                   value: percentText(used: snap.diskUsed, total: snap.diskTotal),
                                   percent: percent(used: snap.diskUsed, total: snap.diskTotal),
                                   subtitle: "\(snap.diskMount) · \(FreeshellFormat.bytes(snap.diskUsed)) / \(FreeshellFormat.bytes(snap.diskTotal))")
                        MetricCard(title: lm.t("monitor.network"),
                                   value: "↓ \(FreeshellFormat.rate(bytesPerSecond: snap.netRxRate))",
                                   percent: nil,
                                   subtitle: "↑ \(FreeshellFormat.rate(bytesPerSecond: snap.netTxRate))")
                        MetricCard(title: lm.t("monitor.uptime"),
                                   value: FreeshellFormat.duration(seconds: snap.uptimeSeconds),
                                   percent: nil,
                                   subtitle: lm.tf("monitor.processes.count", snap.processCount))
                    }

                    if !snap.cpuPerCore.isEmpty {
                        section(title: lm.t("monitor.cpu.cores")) {
                            ForEach(Array(snap.cpuPerCore.enumerated()), id: \.offset) { index, value in
                                HStack(spacing: 8) {
                                    Text("CPU\(index)").font(.caption).frame(width: 52, alignment: .leading)
                                    PercentBar(percent: value)
                                    Text(String(format: "%.0f%%", value))
                                        .font(.caption).frame(width: 44, alignment: .trailing)
                                }
                            }
                        }
                    }

                    if !snap.processes.isEmpty {
                        section(title: lm.t("monitor.processes")) {
                            ForEach(snap.processes.prefix(10)) { process in
                                HStack {
                                    Text("\(process.pid)").font(.caption).foregroundColor(.secondary)
                                        .frame(width: 56, alignment: .leading)
                                    Text(process.command).lineLimit(1)
                                    Spacer()
                                    Text(String(format: "%.1f%%", process.cpuPercent))
                                        .font(.caption)
                                    Text(String(format: "%.1f%%", process.memoryPercent))
                                        .font(.caption).foregroundColor(.secondary)
                                }
                            }
                        }
                    }

                    if !snap.docker.isEmpty {
                        section(title: "Docker") {
                            ForEach(snap.docker) { container in
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(container.state == "running" ? Color.green : Color.gray)
                                        .frame(width: 8, height: 8)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(container.name).lineLimit(1)
                                        Text("\(container.image) · \(container.status)")
                                            .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Menu {
                                        Button(lm.t("common.start")) { docker(container, "start") }
                                        Button(lm.t("common.stop")) { docker(container, "stop") }
                                        Button(lm.t("common.restart")) { docker(container, "restart") }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                    }
                                }
                            }
                        }
                    }

                    if !snap.services.isEmpty {
                        section(title: lm.t("monitor.services")) {
                            ForEach(snap.services.prefix(20)) { svc in
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(svc.activeState == "active" ? Color.green : Color.gray)
                                        .frame(width: 8, height: 8)
                                    Text(svc.name).lineLimit(1)
                                    Spacer()
                                    Text("\(svc.activeState)/\(svc.subState)")
                                        .font(.caption2).foregroundColor(.secondary)
                                    Menu {
                                        Button(lm.t("common.start")) { serviceAction(svc, "start") }
                                        Button(lm.t("common.stop")) { serviceAction(svc, "stop") }
                                        Button(lm.t("common.restart")) { serviceAction(svc, "restart") }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                    }
                                }
                            }
                        }
                    }

                    if !snap.listeningPorts.isEmpty {
                        section(title: lm.t("monitor.ports")) {
                            Text(snap.listeningPorts.map(String.init).joined(separator: ", "))
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(14)
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(service.errorText ?? lm.t("monitor.sampling"))
                        .font(.subheadline).foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(40)
            }
        }
    }

    private func header(_ snap: MonitorSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(snap.hostname).font(.headline)
            Text("\(snap.osName) · \(snap.kernel)")
                .font(.caption).foregroundColor(.secondary).lineLimit(2)
            Text(lm.tf("monitor.updated", timeText(snap.timestamp)))
                .font(.caption2).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(12)
    }

    private func percent(used: UInt64, total: UInt64) -> Double {
        total == 0 ? 0 : Double(used) / Double(total) * 100
    }
    private func percentText(used: UInt64, total: UInt64) -> String {
        String(format: "%.1f%%", percent(used: used, total: total))
    }
    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
    private func docker(_ container: DockerContainer, _ action: String) {
        guard let connection else { return }
        Task { try? await service.dockerAction(connection: connection, containerID: container.id, action: action) }
    }
    private func serviceAction(_ svc: ServiceInfo, _ action: String) {
        guard let connection else { return }
        Task { try? await service.serviceAction(connection: connection, service: svc.name, action: action) }
    }
}
