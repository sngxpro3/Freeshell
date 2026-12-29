import SwiftUI
import FreeshellKit

struct MonitorView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @ObservedObject var service: MonitorService
    var connection: SSHConnection?
    @State private var pendingDanger: DangerAction?
    @State private var shareURL: URL?
    @State private var editingCard: CustomMonitorCard?
    @State private var showCardEditor = false
    @State private var actionErrorText: String?

    struct DangerAction: Identifiable {
        let id = UUID()
        var title: String
        var run: () -> Void
    }

    var body: some View {
        ScrollView {
            if let snap = service.snapshot {
                VStack(spacing: 14) {
                    header(snap)
                    if service.isStale(state: state) || service.errorText != nil {
                        Label(service.errorText ?? lm.t("monitor.stale"),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundColor(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    LazyVGrid(columns: metricColumns, spacing: 12) {
                        MetricCard(title: "CPU",
                                   value: String(format: "%.1f%%", snap.cpuTotalPercent),
                                   percent: snap.cpuTotalPercent,
                                   subtitle: lm.tf("monitor.load", snap.load1, snap.load5, snap.load15),
                                   icon: "cpu", tint: .green)
                        MetricCard(title: lm.t("monitor.memory"),
                                   value: percentText(used: snap.memoryUsed, total: snap.memoryTotal),
                                   percent: percent(used: snap.memoryUsed, total: snap.memoryTotal),
                                   subtitle: "\(FreeshellFormat.bytes(snap.memoryUsed)) / \(FreeshellFormat.bytes(snap.memoryTotal))",
                                   icon: "memorychip", tint: .blue)
                        MetricCard(title: "Swap",
                                   value: percentText(used: snap.swapUsed, total: snap.swapTotal),
                                   percent: percent(used: snap.swapUsed, total: snap.swapTotal),
                                   subtitle: "\(FreeshellFormat.bytes(snap.swapUsed)) / \(FreeshellFormat.bytes(snap.swapTotal))",
                                   icon: "arrow.up.arrow.down", tint: .purple)
                        MetricCard(title: lm.t("monitor.disk"),
                                   value: percentText(used: snap.diskUsed, total: snap.diskTotal),
                                   percent: percent(used: snap.diskUsed, total: snap.diskTotal),
                                   subtitle: "\(snap.diskMount) · \(FreeshellFormat.bytes(snap.diskUsed)) / \(FreeshellFormat.bytes(snap.diskTotal))",
                                   icon: "internaldrive", tint: .orange)
                        MetricCard(title: lm.t("monitor.network"),
                                   value: "↓ \(FreeshellFormat.rate(bytesPerSecond: snap.netRxRate))",
                                   percent: nil,
                                   subtitle: "↑ \(FreeshellFormat.rate(bytesPerSecond: snap.netTxRate))",
                                   icon: "antenna.radiowaves.left.and.right",
                                   tint: Color(red: 0.0, green: 0.58, blue: 0.55))
                        MetricCard(title: lm.t("monitor.uptime"),
                                   value: FreeshellFormat.duration(seconds: snap.uptimeSeconds, locale: Locale(identifier: lm.effectiveCode)),
                                   percent: nil,
                                   subtitle: lm.tf("monitor.processes.count", snap.processCount),
                                   icon: "clock", tint: .pink)
                    }

                    if service.history.count >= 2 {
                        section(title: lm.t("monitor.trend"), icon: "chart.bar", tint: .green) {
                            trendRow(label: "CPU",
                                     values: service.history.map { $0.cpuTotalPercent },
                                     color: .green)
                            trendRow(label: lm.t("monitor.memory"),
                                     values: service.history.map {
                                         percent(used: $0.memoryUsed, total: $0.memoryTotal)
                                     },
                                     color: .blue)
                            trendRow(label: lm.t("monitor.disk"),
                                     values: service.history.map {
                                         percent(used: $0.diskUsed, total: $0.diskTotal)
                                     },
                                     color: .orange)
                        }
                    }

                    customCardsSection
                    exportSection

                    if !snap.cpuPerCore.isEmpty {
                        section(title: lm.t("monitor.cpu.cores"), icon: "cpu", tint: .green) {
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
                        section(title: lm.t("monitor.processes"), icon: "list.bullet", tint: .blue) {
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
                        section(title: "Docker", icon: "shippingbox", tint: .blue) {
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
                        section(title: lm.t("monitor.services"), icon: "gearshape", tint: .orange) {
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
                        section(title: lm.t("monitor.ports"), icon: "number", tint: .purple) {
                            Text(snap.listeningPorts.map(String.init).joined(separator: ", "))
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(16)
                .fsContentWidth(900)
            } else if !service.boundHostMonitorEnabled && !service.isSampling {
                EmptyStateView(icon: "exclamationmark.triangle",
                               title: lm.t("ui.monitor.empty.title"),
                               message: lm.t("monitor.disabled"))
                    .padding(.top, 48)
                    .fsContentWidth(560)
            } else if let errorText = service.errorText {
                EmptyStateView(icon: "exclamationmark.triangle",
                               title: lm.t("ui.monitor.empty.title"),
                               message: errorText)
                    .padding(.top, 48)
                    .fsContentWidth(560)
            } else {
                VStack(spacing: 14) {
                    ProgressView()
                    Text(lm.t("monitor.sampling"))
                        .font(.subheadline).foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Text(lm.t("ui.monitor.empty.message"))
                        .font(.caption).foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .fsCard(padding: 24)
                .padding(16)
                .padding(.top, 32)
                .fsContentWidth(560)
            }
        }
        .background(FSDesign.pageBackground.edgesIgnoringSafeArea(.all))
        .sheet(item: $shareURL) { url in ShareSheet(items: [url]) }
        .sheet(isPresented: $showCardEditor) {
            CustomMonitorCardEditor(card: editingCard) { saved in
                if let index = state.settings.customMonitorCards
                    .firstIndex(where: { $0.id == saved.id }) {
                    state.settings.customMonitorCards[index] = saved
                } else {
                    state.settings.customMonitorCards.append(saved)
                }
                state.save()
                showCardEditor = false
            }
            .environmentObject(lm)
        }
        .alert(item: $pendingDanger) { danger in
            Alert(title: Text(lm.t("common.danger.confirm.title")),
                  message: Text(danger.title),
                  primaryButton: .destructive(Text(lm.t("common.confirm"))) { danger.run() },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))))
        }
        .alert(isPresented: Binding(
            get: { actionErrorText != nil },
            set: { if !$0 { actionErrorText = nil } })) {
            Alert(title: Text(lm.t("common.error")),
                  message: Text(actionErrorText ?? ""),
                  dismissButton: .default(Text(lm.t("common.ok"))))
        }
    }


    /// 自定义监控命令卡片：结果由 MonitorService 周期采样填充。
    private var customCardsSection: some View {
        section(title: lm.t("monitor.custom.title"), icon: "terminal", tint: .purple) {
            if state.settings.customMonitorCards.isEmpty {
                Text(lm.t("monitor.custom.empty"))
                    .font(.caption).foregroundColor(.secondary)
            }
            ForEach(state.settings.customMonitorCards) { card in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(card.title.isEmpty ? card.command : card.title)
                            .font(.subheadline.weight(.medium)).lineLimit(1)
                        Spacer()
                        if let updated = service.customUpdatedAt[card.id] {
                            Text(timeText(updated))
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        Menu {
                            Button(lm.t("common.edit")) {
                                editingCard = card
                                showCardEditor = true
                            }
                            Button(lm.t("common.delete")) {
                                state.settings.customMonitorCards
                                    .removeAll { $0.id == card.id }
                                service.pruneCustomCards(validIDs: Set(
                                    state.settings.customMonitorCards.map { $0.id }))
                                state.save()
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                    Text(card.command)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary).lineLimit(1)
                    Text(lm.tf("monitor.custom.interval.effective",
                               Int(MonitorTiming.customEffectiveInterval(
                                   base: card.intervalSeconds,
                                   powerSaving: state.settings.powerSavingEnabled))))
                        .font(.caption2).foregroundColor(.secondary)
                    if let cardError = service.customErrors[card.id] {
                        Text(cardError).font(.caption2).foregroundColor(.red)
                    }
                    Text(service.customResults[card.id]
                         ?? lm.t("monitor.custom.waiting"))
                        .font(.system(.caption, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 2)
            }
            Button(action: {
                editingCard = nil
                showCardEditor = true
            }) {
                Label(lm.t("monitor.custom.add"), systemImage: "plus")
                    .font(.caption.bold())
            }
        }
    }

    /// 历史数据导出 CSV / JSON 分享。
    private var exportSection: some View {
        section(title: lm.t("monitor.export.title"), icon: "square.and.arrow.up",
                tint: Color(red: 0.0, green: 0.58, blue: 0.55)) {
            HStack(spacing: 16) {
                Button(lm.t("monitor.export.csv")) { exportHistory(json: false) }
                Button(lm.t("monitor.export.json")) { exportHistory(json: true) }
                Spacer()
                Text(lm.tf("monitor.export.count", service.history.count))
                    .font(.caption).foregroundColor(.secondary)
            }
            .font(.caption.bold())
            .disabled(service.history.isEmpty)
        }
    }

    private func exportHistory(json: Bool) {
        do {
            let data: Data
            let name: String
            if json {
                data = try MonitorHistoryExport.json(service.history)
                name = "freeshell-monitor-history.json"
            } else {
                data = Data(MonitorHistoryExport.csv(service.history).utf8)
                name = "freeshell-monitor-history.csv"
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(name)
            try data.write(to: url)
            shareURL = url
        } catch {
            actionErrorText = LocalizedErrorText.text(for: error)
        }
    }

    private func trendRow(label: String, values: [Double], color: Color) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).frame(width: 52, alignment: .leading)
            Sparkline(values: values, color: color)
                .frame(height: 28)
            Text(String(format: "%.0f%%", values.last ?? 0))
                .font(.caption).frame(width: 44, alignment: .trailing)
        }
    }

    /// 小屏双列、宽屏（iPad / Duo 展开）自适应多列。
    private var metricColumns: [GridItem] {
        horizontalSizeClass == .regular
            ? [GridItem(.adaptive(minimum: 170, maximum: 280), spacing: 12)]
            : [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
    }

    private func header(_ snap: MonitorSnapshot) -> some View {
        HStack(spacing: 12) {
            FSIconTile(systemName: "waveform", tint: .green, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(snap.hostname).font(.headline).lineLimit(1)
                Text("\(snap.osName) · \(snap.kernel)")
                    .font(.caption).foregroundColor(.secondary).lineLimit(2)
            }
            Spacer()
            FSPillBadge(text: lm.tf("monitor.updated", timeText(snap.timestamp)),
                        tint: .green)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fsCard(padding: 14)
    }

    private func section<Content: View>(title: String, icon: String, tint: Color,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            FSSectionHeader(title: title, icon: icon, tint: tint)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fsCard(padding: 14)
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
        let run: () -> Void = {
            Task {
                do {
                    try await service.dockerAction(
                        connection: connection, containerID: container.id,
                        action: action)
                } catch {
                    await MainActor.run {
                        actionErrorText = LocalizedErrorText.text(for: error)
                    }
                }
            }
        }
        if action == "start" {
            run()
        } else {
            pendingDanger = DangerAction(
                title: lm.tf("monitor.danger.docker", action, container.name), run: run)
        }
    }
    private func serviceAction(_ svc: ServiceInfo, _ action: String) {
        guard let connection else { return }
        let run: () -> Void = {
            Task {
                do {
                    try await service.serviceAction(
                        connection: connection, service: svc.name, action: action)
                } catch {
                    await MainActor.run {
                        actionErrorText = LocalizedErrorText.text(for: error)
                    }
                }
            }
        }
        if action == "start" {
            run()
        } else {
            pendingDanger = DangerAction(
                title: lm.tf("monitor.danger.service", action, svc.name), run: run)
        }
    }
}

/// 监控曲线（迷你折线，0-100% 标度）。
struct Sparkline: View {
    var values: [Double]
    var color: Color

    var body: some View {
        GeometryReader { geo in
            Path { path in
                guard values.count >= 2 else { return }
                let stepX = geo.size.width / CGFloat(values.count - 1)
                for (index, value) in values.enumerated() {
                    let x = CGFloat(index) * stepX
                    let y = geo.size.height
                        - CGFloat(min(max(value, 0), 100)) / 100 * geo.size.height
                    if index == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
            }
            .stroke(color, lineWidth: 1.5)
        }
    }
}

/// 自定义监控卡片编辑：标题/命令/间隔；危险命令保存前二次确认。
struct CustomMonitorCardEditor: View {
    @EnvironmentObject var lm: LanguageManager
    @Environment(\.presentationMode) private var presentationMode
    var card: CustomMonitorCard?
    var onSave: (CustomMonitorCard) -> Void
    @State private var title = ""
    @State private var command = ""
    @State private var intervalSeconds: Double = 30
    @State private var showDangerConfirm = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField(lm.t("monitor.custom.name"), text: $title)
                    TextField(lm.t("monitor.custom.command"), text: $command)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(.body, design: .monospaced))
                    Stepper(value: $intervalSeconds, in: 10...600, step: 10) {
                        Text(lm.tf("monitor.custom.interval", Int(intervalSeconds)))
                    }
                }
                Section(footer: Text(lm.t("monitor.custom.note"))) {
                    if DangerousCommand.isDangerous(command) {
                        Label(lm.t("monitor.custom.danger"),
                              systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundColor(.orange)
                    }
                }
            }
            .navigationBarTitle(lm.t(card == nil
                ? "monitor.custom.add" : "monitor.custom.edit"), displayMode: .inline)
            .navigationBarItems(
                leading: Button(lm.t("common.cancel")) {
                    presentationMode.wrappedValue.dismiss()
                },
                trailing: Button(lm.t("common.save")) { save() }
                    .disabled(command.trimmingCharacters(in: .whitespaces).isEmpty))
            .onAppear {
                if let card {
                    title = card.title
                    command = card.command
                    intervalSeconds = card.intervalSeconds
                }
            }
            .alert(isPresented: $showDangerConfirm) {
                Alert(title: Text(lm.t("common.danger.confirm.title")),
                      message: Text(lm.t("monitor.custom.danger.confirm")),
                      primaryButton: .destructive(Text(lm.t("common.confirm"))) {
                          commit()
                      },
                      secondaryButton: .cancel(Text(lm.t("common.cancel"))))
            }
        }
    }

    private func save() {
        if DangerousCommand.isDangerous(command) {
            showDangerConfirm = true
        } else {
            commit()
        }
    }

    private func commit() {
        var saved = card ?? CustomMonitorCard()
        saved.title = title.trimmingCharacters(in: .whitespaces)
        saved.command = command.trimmingCharacters(in: .whitespaces)
        saved.intervalSeconds = intervalSeconds
        onSave(saved)
    }
}
