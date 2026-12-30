import SwiftUI
import FreeshellKit

struct HostDetailView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
    @EnvironmentObject var lm: LanguageManager
    var host: HostProfile
    @State private var segment = 0
    @State private var session: TerminalSession?
    @State private var connecting = false
    @State private var errorText: String?
    @State private var showDeployKey = false
    @State private var showDiagnostics = false
    @StateObject private var sftp = SFTPService()
    @StateObject private var monitor = MonitorService()
    @StateObject private var forwarding = ForwardingService()
    /// 会话状态刷新 tick：session 是 @State 持有的对象，
    /// 其 @Published 变化不会自动刷新本视图，靠 objectWillChange
    /// 订阅递增 tick 强制重算（状态/指纹/连接变化即时可见）。
    @State private var sessionTick: Int = 0
    /// 已绑定服务的连接代次（重连后重绑 SFTP/监控，不对旧连接操作）。
    @State private var attachedGeneration: Int?
    /// SFTP 上次因分段切换打开的目录（cwd 未变不重置用户导航）。
    @State private var lastSFTPOpenedDirectory: String?
    @State private var sftpSegmentOpenedOnce = false

    /// 最新主机配置（编辑后立即生效）。
    var liveHost: HostProfile {
        state.host(id: host.id) ?? host
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $segment) {
                Text(lm.t("detail.terminal")).tag(0)
                Text(lm.t("detail.files")).tag(1)
                Text(lm.t("detail.monitor")).tag(2)
                Text(lm.t("detail.forward")).tag(3)
            }
            .pickerStyle(SegmentedPickerStyle())
            .frame(maxWidth: 640)
            .padding(10)

            if let session, session.state == .connected || segment == 0 {
                // 项12 宽屏（iPad 横屏 / Duo 展开 / 外接屏 ≥1024pt）：
                // 终端与监控/SFTP/转发并排，边看输出边操作；
                // 窄屏 / 折叠竖屏保持分段全屏。resize 只换布局，
                // 会话对象不变、不重连。
                GeometryReader { geo in
                    if geo.size.width >= 1024, segment != 0 {
                        HStack(spacing: 0) {
                            TerminalScreen(session: session,
                                           onOpenMonitor: { segment = 2 },
                                           onOpenSFTP: { segment = 1 })
                                .id(session.id)
                                .frame(width: geo.size.width * 0.56)
                            Divider()
                            detailPanel(session: session)
                                .frame(maxWidth: .infinity)
                        }
                    } else {
                        detailPanel(session: session)
                    }
                }
            } else {
                connectPlaceholder
            }
        }
        .navigationBarTitle(liveHost.name.isEmpty ? liveHost.hostname : liveHost.name, displayMode: .inline)
        .navigationBarItems(trailing: Button(action: { showDiagnostics = true }) {
            Image(systemName: "waveform.path.ecg")
        })
        .onAppear {
            if session?.host.id != host.id {
                session = nil
                attachedGeneration = nil
                sftpSegmentOpenedOnce = false
                lastSFTPOpenedDirectory = nil
            }
            if let existing = sessions.sessions.last(where: {
                $0.host.id == host.id
                    && ($0.state == .connected || $0.state == .connecting)
            }) ?? sessions.sessions.last(where: { $0.host.id == host.id }) {
                session = existing
                attachServices(existing)
            }
        }
        .onDisappear {
            monitor.stop(markWidgetOffline: false)
            attachedGeneration = nil
        }
        .background(sessionChangeObserver)
        .onChange(of: host.id) { _ in
            // 导航复用到另一主机：清旧会话绑定与分段状态。
            session = nil
            segment = 0
            attachedGeneration = nil
            sftpSegmentOpenedOnce = false
            lastSFTPOpenedDirectory = nil
            monitor.stop()
            if let existing = sessions.sessions.last(where: {
                $0.host.id == host.id
            }) {
                session = existing
                attachServices(existing)
            }
        }
        .onChange(of: liveHost.monitorEnabled) { enabled in
            if enabled, let session {
                attachServices(session, force: true)
            } else if !enabled {
                monitor.stop(markWidgetOffline: false)
            }
        }
        .onChange(of: segment) { newSegment in
            // 监控分段可见时全量采样；停在终端分段时轻量采样降抢占。
            monitor.fullMode = newSegment == 2
            if newSegment == 1, let session {
                // OSC 7 目录联动：首次进入或 cwd 已变化才打开到
                // 终端当前目录；cwd 未变时保留用户在 SFTP 的导航位置。
                if !sftpSegmentOpenedOnce
                    || lastSFTPOpenedDirectory != session.currentDirectory {
                    sftpSegmentOpenedOnce = true
                    lastSFTPOpenedDirectory = session.currentDirectory
                    Task { await sftp.openDirectory(session.currentDirectory) }
                }
            }
        }
        .sheet(isPresented: $showDeployKey) {
            DeployKeyView(host: liveHost)
                .environmentObject(state).environmentObject(lm)
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView(host: liveHost)
                .environmentObject(state).environmentObject(lm)
        }
        .alert(isPresented: Binding(get: { errorText != nil },
                                     set: { if !$0 { errorText = nil } })) {
            Alert(title: Text(lm.t("common.error")), message: Text(errorText ?? ""),
                  dismissButton: .default(Text(lm.t("common.ok"))))
        }
    }

    /// 订阅当前会话的 objectWillChange 刷新本页，并监听
    /// 连接代次变化重绑服务（重连后 SFTP/监控指向新连接）。
    @ViewBuilder
    private var sessionChangeObserver: some View {
        if let session {
            Color.clear
                .frame(width: 0, height: 0)
                .onReceive(session.objectWillChange) { _ in
                    sessionTick += 1
                    // objectWillChange 在 willSet 触发，延后一拍
                    // 再读 state/代次才是新值。
                    DispatchQueue.main.async {
                        if attachedGeneration != session.connectionGeneration,
                           session.state == .connected {
                            attachServices(session)
                        }
                        if session.state != .connected {
                            monitor.stop()
                            attachedGeneration = nil
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private func detailPanel(session: TerminalSession) -> some View {
        if segment == 0 {
            TerminalScreen(session: session, onOpenMonitor: { segment = 2 },
                           onOpenSFTP: { segment = 1 })
                .id(session.id)
        } else if segment == 1 {
            SFTPView(service: sftp, hostID: liveHost.id)
                .environmentObject(state)
        } else if segment == 2 {
            MonitorView(service: monitor, connection: session.connection)
        } else {
            ForwardView(host: liveHost, service: forwarding,
                        connection: session.connection)
        }
    }

    /// 未连接占位：可滚动 + 限宽居中。矮窗（横屏手机 / Duo
    /// 折叠横屏 / Stage Manager 矮窗）指纹长文案与按钮不再
    /// 被裁切，宽屏（iPad/展开）内容不横向拉满。
    private var connectPlaceholder: some View {
        ScrollView {
        VStack(spacing: 16) {
            Image(systemName: "terminal").font(.largeTitle).foregroundColor(.secondary)
            Text("\(liveHost.username.isEmpty ? "root" : liveHost.username)@\(liveHost.hostname):\(liveHost.port)")
                .foregroundColor(.secondary)
            if let pending = session?.pendingHostKey {
                Text("\(liveHost.name.isEmpty ? pending.hostname : liveHost.name) · \(pending.hostname):\(pending.port)")
                    .font(.caption.bold())
                    .foregroundColor(pending.changed ? .red : .orange)
                if pending.isExpired {
                    Text(lm.t("hostkey.expired"))
                        .font(.caption).foregroundColor(.red)
                }
                Text(pending.changed
                           ? lm.tf("hostkey.changed.compare", pending.hostname,
                                   pending.expectedFingerprint ?? "-", pending.fingerprint)
                           : lm.tf("hostkey.unknown.message",
                                   pending.hostname, pending.fingerprint))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(pending.changed ? .red : .orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button(action: trustAndConnect) {
                    Text(lm.t("hostkey.trust"))
                        .padding(.horizontal, 28).padding(.vertical, 10)
                }
                .buttonStyle(DefaultButtonStyle())
                .disabled(connecting || pending.isExpired)
            } else {
                Button(action: connect) {
                    if connecting {
                        ProgressView()
                    } else {
                        Text(lm.t("hosts.connect"))
                            .padding(.horizontal, 28).padding(.vertical, 10)
                    }
                }
                .buttonStyle(DefaultButtonStyle())
                .disabled(connecting)
            }
            Button(action: { showDeployKey = true }) {
                Label(lm.t("deploykey.title"), systemImage: "key")
            }
            .disabled(connecting)
            Button(action: { showDiagnostics = true }) {
                Label(lm.t("diag.title"), systemImage: "waveform.path.ecg")
            }
        }
        .padding(.top, 48)
        .padding(.bottom, 24)
        .padding(.horizontal, 16)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        }
    }

    private func connect() {
        // 已有已连接/连接中会话：聚焦复用，不叠新连接。
        if let existing = sessions.sessions.last(where: {
            $0.host.id == host.id
                && ($0.state == .connected || $0.state == .connecting)
        }) {
            session = existing
            attachServices(existing)
            return
        }
        connecting = true
        Task {
            do {
                let newSession = try await sessions.openSession(host: liveHost, state: state, activate: false)
                await MainActor.run {
                    session = newSession
                    connecting = false
                    attachServices(newSession)
                }
            } catch {
                await MainActor.run {
                    connecting = false
                    // 指纹待确认：留在详情页，终端横幅/占位区提供「信任并连接」，不再只弹错误。
                    if let existing = sessions.sessions.last(where: { $0.host.id == host.id }),
                       existing.pendingHostKey != nil {
                        session = existing
                    } else {
                        errorText = error.localizedDescription
                    }
                }
            }
        }
    }

    private func trustAndConnect() {
        guard let session else { return }
        connecting = true
        Task {
            do {
                try await session.trustPendingHostKey(state: state)
                await MainActor.run {
                    connecting = false
                    attachServices(session)
                }
            } catch {
                await MainActor.run {
                    connecting = false
                    if session.pendingHostKey == nil {
                        errorText = error.localizedDescription
                    }
                }
            }
        }
    }

    /// 绑定 SFTP/监控到当前连接：同一连接代次不重复 attach
    ///（重复 attach 会重置 SFTP 目录、重启监控采样）；
    /// 重连代次变化或 force（监控开关刚打开）才重绑。
    private func attachServices(_ session: TerminalSession,
                                force: Bool = false) {
        guard session.state == .connected,
              let connection = session.connection else { return }
        if !force, attachedGeneration == session.connectionGeneration {
            return
        }
        attachedGeneration = session.connectionGeneration
        sftpSegmentOpenedOnce = false
        lastSFTPOpenedDirectory = session.currentDirectory
        Task { await sftp.attach(connection: connection,
                                 initialPath: session.currentDirectory) }
        if liveHost.monitorEnabled {
            monitor.start(connection: connection, host: liveHost, state: state)
        } else {
            monitor.stop()
        }
    }
}

/// 转发管理器（项8）：统一列表显示类型、启停开关、运行状态、
/// 失败原因与流量统计；远程转发明确禁用并说明。
struct ForwardView: View {
    @EnvironmentObject var lm: LanguageManager
    var host: HostProfile
    @ObservedObject var service: ForwardingService
    var connection: SSHConnection?
    @State private var nonLoopbackRule: ForwardRule?

    var body: some View {
        List {
            if host.forwards.isEmpty {
                EmptyStateView(icon: "arrow.left.arrow.right",
                               title: lm.t("forward.empty.title"),
                               message: lm.t("forward.empty.message"))
            }
            if !host.forwards.isEmpty {
                Section(footer: Text(lm.t("forward.hint"))) {
                    ForEach(host.forwards) { rule in
                        ruleRow(rule)
                    }
                }
            }
        }
        .listStyle(InsetGroupedListStyle())
        .fsContentWidth(820)
        .alert(item: $nonLoopbackRule) { rule in
            Alert(title: Text(lm.t("common.danger.confirm.title")),
                  message: Text(lm.t("fwd.error.nonLoopback")),
                  primaryButton: .destructive(Text(lm.t("common.confirm"))) {
                      if let connection {
                          Task {
                              await service.start(rule: rule, connection: connection,
                                                  allowNonLoopback: true)
                          }
                      }
                  },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))))
        }
    }

    @ViewBuilder
    private func ruleRow(_ rule: ForwardRule) -> some View {
        let ruleState = service.state(for: rule)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor(ruleState.status))
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary(rule)).font(.body)
                    Text(statusText(rule, ruleState))
                        .font(.caption)
                        .foregroundColor(ruleState.status == .failed ? .red : .secondary)
                }
                Spacer()
                if ruleState.status == .starting {
                    ProgressView()
                }
                Toggle("", isOn: Binding(
                    get: { ruleState.status == .running || ruleState.status == .starting },
                    set: { on in
                        if on {
                            if ForwardingService.requiresNonLoopbackConfirmation(rule: rule) {
                                nonLoopbackRule = rule
                            } else if let connection {
                                Task { await service.start(rule: rule, connection: connection) }
                            }
                        } else {
                            Task { await service.stop(rule: rule) }
                        }
                    }))
                    .labelsHidden()
                    .disabled(rule.kind == "remote"
                              || ruleState.status == .starting
                              || (connection == nil && ruleState.status != .running))
            }
            if rule.kind == "remote" {
                Text(lm.t("forward.remote.unsupported"))
                    .font(.caption).foregroundColor(.orange)
            } else {
                Text(statsText(ruleState.stats))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                if let error = ruleState.errorText, !error.isEmpty {
                    Text(error).font(.caption).foregroundColor(.red)
                }
                if ruleState.stats.totalConnections > 0 || ruleState.errorText != nil {
                    Button(lm.t("fwd.stats.reset")) {
                        service.resetStats(rule: rule)
                    }
                    .font(.caption)
                }
            }
            if connection == nil, rule.kind != "remote", ruleState.status != .running {
                Text(lm.t("fwd.needsConnection"))
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func statusColor(_ status: ForwardRunStatus) -> Color {
        switch status {
        case .running: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return .gray
        }
    }

    private func statusText(_ rule: ForwardRule, _ ruleState: ForwardRuleState) -> String {
        if rule.kind == "remote" { return lm.t("fwd.status.disabled") }
        switch ruleState.status {
        case .running: return lm.t("fwd.status.running")
        case .starting: return lm.t("fwd.status.starting")
        case .stopped: return lm.t("fwd.status.stopped")
        case .failed: return lm.t("fwd.status.failed")
        }
    }

    private func statsText(_ stats: ForwardStats) -> String {
        lm.tf("fwd.stats.line",
              stats.totalConnections, stats.activeConnections, stats.failedConnections,
              Self.formatBytes(stats.bytesUp), Self.formatBytes(stats.bytesDown))
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }

    private func summary(_ rule: ForwardRule) -> String {
        switch rule.kind {
        case "local": return "\(lm.t("fwd.type.local")) \(rule.bindHost):\(rule.bindPort) → \(rule.targetHost):\(rule.targetPort)"
        case "dynamic": return "\(lm.t("fwd.type.socks5")) \(rule.bindHost):\(rule.bindPort)"
        case "remote": return "\(lm.t("fwd.type.remote")) \(rule.bindPort) → \(rule.targetHost):\(rule.targetPort)"
        default: return rule.kind
        }
    }
}
