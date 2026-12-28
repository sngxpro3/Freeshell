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
    @StateObject private var sftp = SFTPService()
    @StateObject private var monitor = MonitorService()
    @StateObject private var forwarding = ForwardingService()

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $segment) {
                Text(lm.t("detail.terminal")).tag(0)
                Text(lm.t("detail.files")).tag(1)
                Text(lm.t("detail.monitor")).tag(2)
                Text(lm.t("detail.forward")).tag(3)
            }
            .pickerStyle(SegmentedPickerStyle())
            .padding(10)

            if let session, session.state == .connected || segment == 0 {
                Group {
                    if segment == 0 {
                        TerminalScreen(session: session, onOpenMonitor: { segment = 2 }, onOpenSFTP: { segment = 1 })
                    } else if segment == 1 {
                        SFTPView(service: sftp, hostID: host.id)
                            .environmentObject(state)
                    } else if segment == 2 {
                        MonitorView(service: monitor, connection: session.connection)
                    } else {
                        ForwardView(host: host, service: forwarding, connection: session.connection)
                    }
                }
            } else {
                connectPlaceholder
            }
        }
        .navigationBarTitle(host.name.isEmpty ? host.hostname : host.name, displayMode: .inline)
        .onAppear {
            if let existing = sessions.sessions.first(where: { $0.host.id == host.id }) {
                session = existing
                attachServices(existing)
            }
        }
        .onDisappear {
            monitor.stop()
        }
        .onChange(of: segment) { newSegment in
            // 监控分段可见时全量采样；停在终端分段时轻量采样降抢占。
            monitor.fullMode = newSegment == 2
            if newSegment == 1, let session {
                // OSC 7 目录联动：SFTP 打开到终端当前目录。
                Task { await sftp.openDirectory(session.currentDirectory) }
            }
        }
        .sheet(isPresented: $showDeployKey) {
            DeployKeyView(host: host)
                .environmentObject(state).environmentObject(lm)
        }
        .alert(isPresented: Binding(get: { errorText != nil },
                                     set: { if !$0 { errorText = nil } })) {
            Alert(title: Text(lm.t("common.error")), message: Text(errorText ?? ""),
                  dismissButton: .default(Text(lm.t("common.ok"))))
        }
    }

    private var connectPlaceholder: some View {
        VStack(spacing: 16) {
            Image(systemName: "terminal").font(.largeTitle).foregroundColor(.secondary)
            Text("\(host.username.isEmpty ? "root" : host.username)@\(host.hostname):\(host.port)")
                .foregroundColor(.secondary)
            if let pending = session?.pendingHostKey {
                Text(lm.tf(pending.changed ? "hostkey.changed.message" : "hostkey.unknown.message",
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
                .disabled(connecting)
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
            Spacer()
        }
        .padding(.top, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func connect() {
        connecting = true
        Task {
            do {
                let newSession = try await sessions.openSession(host: host, state: state, activate: false)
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

    private func attachServices(_ session: TerminalSession) {
        guard let connection = session.connection else { return }
        Task { await sftp.attach(connection: connection,
                                 initialPath: session.currentDirectory) }
        if host.monitorEnabled {
            monitor.start(connection: connection, host: host, state: state)
        }
    }
}

struct ForwardView: View {
    @EnvironmentObject var lm: LanguageManager
    var host: HostProfile
    @ObservedObject var service: ForwardingService
    var connection: SSHConnection?

    var body: some View {
        List {
            if host.forwards.isEmpty {
                EmptyStateView(icon: "arrow.left.arrow.right",
                               title: lm.t("forward.empty.title"),
                               message: lm.t("forward.empty.message"))
            }
            ForEach(host.forwards) { rule in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(summary(rule)).font(.body)
                        Text(rule.kind == "remote" ? lm.t("forward.remote.unsupported") : lm.t("forward.hint"))
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    if service.activeRuleIDs.contains(rule.id) {
                        Button(lm.t("forward.stop")) {
                            Task { await service.stop(rule: rule) }
                        }
                        .foregroundColor(.red)
                    } else {
                        Button(lm.t("forward.start")) {
                            if let connection {
                                Task { await service.start(rule: rule, connection: connection) }
                            }
                        }
                        .disabled(connection == nil || rule.kind == "remote")
                    }
                }
            }
            if let error = service.errorText {
                Text(error).font(.caption).foregroundColor(.red)
            }
        }
        .listStyle(InsetGroupedListStyle())
    }

    private func summary(_ rule: ForwardRule) -> String {
        switch rule.kind {
        case "local": return "\(lm.t("forward.local")) \(rule.bindHost):\(rule.bindPort) → \(rule.targetHost):\(rule.targetPort)"
        case "dynamic": return "\(lm.t("forward.dynamic")) \(rule.bindHost):\(rule.bindPort)"
        case "remote": return "\(lm.t("forward.remote")) \(rule.bindPort) → \(rule.targetHost):\(rule.targetPort)"
        default: return rule.kind
        }
    }
}
