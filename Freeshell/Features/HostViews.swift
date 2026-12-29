import SwiftUI
import FreeshellKit

struct HostListView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
    @EnvironmentObject var lm: LanguageManager
    /// 新窗口意图要求打开的主机详情（RootView 下发）。
    @Binding var openHostID: UUID?
    @State private var search = ""
    @State private var showAdd = false
    @State private var editingHost: HostProfile?
    @State private var connectingHost: HostProfile?
    @State private var alertText: String?
    @State private var hostKeyPrompt: HostKeyPrompt?
    @State private var passwordPromptHost: HostProfile?
    @State private var passwordInput = ""
    @State private var pingResults: [UUID: Double] = [:]
    @State private var pingGeneration: [UUID: Int] = [:]
    @State private var showImport = false
    @State private var deployKeyHost: HostProfile?
    @State private var diagnosticsHost: HostProfile? // 项5 诊断入口
    @State private var importText = ""
    @State private var deleteTarget: HostProfile?
    @State private var showQRScan = false
    @State private var infoText: String?
    /// 深链/小组件待执行命令：连接成功后先确认再发送，防外部链接自动执行。
    @State private var pendingCommandConfirm: (session: TerminalSession, command: String)?

    struct HostKeyPrompt: Identifiable {
        let id = UUID()
        var host: HostProfile
        var fingerprint: String
        var publicKey: String
        var changed: Bool
        var expectedFingerprint: String?
        var passwordOverride: String?
        var savePassword: Bool = false
    }

    var filtered: [HostProfile] {
        let recentFirst = state.settings.hostsRecentFirst
        let sorted = state.hosts.sorted { a, b in
            if a.isFavorite != b.isFavorite { return a.isFavorite }
            if recentFirst {
                let aDate = a.lastConnectedAt ?? .distantPast
                let bDate = b.lastConnectedAt ?? .distantPast
                if aDate != bDate { return aDate > bDate }
            }
            if a.sortIndex != b.sortIndex { return a.sortIndex < b.sortIndex }
            return a.name.lowercased() < b.name.lowercased()
        }
        guard !search.isEmpty else { return sorted }
        let q = search.lowercased()
        return sorted.filter {
            $0.name.lowercased().contains(q) || $0.hostname.lowercased().contains(q) ||
            $0.group.lowercased().contains(q) || $0.tags.joined(separator: " ").lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationView {
            Group {
                if state.hosts.isEmpty {
                    onboardingView
                } else {
                    hostListView
                }
            }
            .background(FSDesign.pageBackground.edgesIgnoringSafeArea(.all))
            .background(openHostNavigationLink)
            .navigationBarTitle("Freeshell")
            .navigationBarItems(
                leading: Menu {
                    Button(action: { showImport = true }) {
                        Label(lm.t("hosts.import.sshconfig"), systemImage: "square.and.arrow.down")
                    }
                    Button(action: pingAll) {
                        Label(lm.t("hosts.pingall"), systemImage: "antenna.radiowaves.left.and.right")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                },
                trailing: Button(action: { showAdd = true }) {
                    Image(systemName: "plus")
                })
            .sheet(isPresented: $showAdd) {
                HostEditView(host: nil) { showAdd = false }
                    .environmentObject(state).environmentObject(lm)
            }
            .sheet(item: $editingHost) { host in
                HostEditView(host: host) { editingHost = nil }
                    .environmentObject(state).environmentObject(lm)
            }
            .sheet(isPresented: $showImport) { importSheet }
            .sheet(isPresented: $showQRScan) {
                NavigationView {
                    QRScannerView(deniedText: lm.t("qr.camera.denied")) { payload in
                        showQRScan = false
                        importQRHost(payload)
                    }
                    .navigationBarTitle(lm.t("qr.scan"), displayMode: .inline)
                    .navigationBarItems(trailing: Button(lm.t("common.cancel")) {
                        showQRScan = false
                    })
                }
            }
            .alert(isPresented: Binding(get: { infoText != nil },
                                         set: { if !$0 { infoText = nil } })) {
                Alert(title: Text(lm.t("common.done")), message: Text(infoText ?? ""),
                      dismissButton: .default(Text(lm.t("common.ok"))))
            }
            .sheet(item: $deployKeyHost) { host in
                DeployKeyView(host: host)
                    .environmentObject(state).environmentObject(lm)
            }
            .sheet(item: $diagnosticsHost) { host in // 项5 诊断入口
                DiagnosticsView(host: host)
                    .environmentObject(state).environmentObject(lm)
            }
            .alert(item: $hostKeyPrompt) { prompt in
                Alert(
                    title: Text(prompt.changed ? lm.t("hostkey.changed.title") : lm.t("hostkey.unknown.title")),
                    message: Text(prompt.changed
                        ? lm.tf("hostkey.changed.compare", prompt.host.hostname,
                                prompt.expectedFingerprint ?? "-", prompt.fingerprint)
                        : lm.tf("hostkey.unknown.message",
                                prompt.host.hostname, prompt.fingerprint)),
                    primaryButton: .default(Text(lm.t("hostkey.trust"))) {
                        state.trustHost(hostname: prompt.host.hostname, port: prompt.host.port,
                                        fingerprint: prompt.fingerprint,
                                        publicKeyData: Data(prompt.publicKey.utf8))
                        connect(prompt.host, passwordOverride: prompt.passwordOverride,
                                savePassword: prompt.savePassword)
                    },
                    secondaryButton: .cancel(Text(lm.t("common.cancel"))))
            }
            .alert(isPresented: Binding(get: { alertText != nil },
                                         set: { if !$0 { alertText = nil } })) {
                Alert(title: Text(lm.t("common.error")), message: Text(alertText ?? ""),
                      dismissButton: .default(Text(lm.t("common.ok"))))
            }
            .sheet(item: $passwordPromptHost) { host in
                NavigationView {
                    Form {
                        Section(header: Text(lm.tf("hosts.password.prompt", host.hostname))) {
                            SecureField(lm.t("hosts.password"), text: $passwordInput)
                        }
                        Section {
                            Button(lm.t("hosts.connect")) {
                                var password = passwordInput
                                passwordInput = ""
                                passwordPromptHost = nil
                                connect(host, passwordOverride: password, savePassword: true)
                                password = ""
                            }
                            Button(lm.t("common.cancel")) {
                                passwordInput = ""
                                passwordPromptHost = nil
                            }
                        }
                    }
                    .navigationBarTitle(lm.t("hosts.connect"), displayMode: .inline)
                }
            }
            .onChange(of: state.pendingDeepLinkHostID) { hostID in
                if let host = state.host(id: hostID) {
                    state.pendingDeepLinkHostID = nil
                    connect(host)
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            loadPersistedPings()
            if !state.settings.powerSavingEnabled {
                pingAll()
            }
        }
        .alert(isPresented: Binding(
            get: { pendingCommandConfirm != nil },
            set: { if !$0 { pendingCommandConfirm = nil } })) {
            Alert(title: Text(lm.t("common.danger.confirm.title")),
                  message: Text(lm.tf("deeplink.command.confirm",
                                       pendingCommandConfirm?.command ?? "")),
                  primaryButton: .destructive(Text(lm.t("common.confirm"))) {
                      if let pending = pendingCommandConfirm {
                          pending.session.send(text: pending.command + "\n")
                      }
                      pendingCommandConfirm = nil
                  },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))) {
                      pendingCommandConfirm = nil
                  })
        }
        .alert(item: $deleteTarget) { host in
            Alert(title: Text(lm.t("common.danger.confirm.title")),
                  message: Text(lm.tf("hosts.delete.confirm",
                                       host.name.isEmpty ? host.hostname : host.name)),
                  primaryButton: .destructive(Text(lm.t("common.delete"))) {
                      deleteHost(host)
                  },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))))
        }
    }

    private var hostListView: some View {
            List {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                        TextField(lm.t("hosts.search"), text: $search)
                            .autocapitalization(.none).disableAutocorrection(true)
                        if !search.isEmpty {
                            Button(action: { search = "" }) {
                                Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                            }
                            .buttonStyle(PlainButtonStyle())
                            .accessibilityLabel(lm.t("ui.hosts.search.clear"))
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(SwiftUI.Color(.tertiarySystemFill))
                    .cornerRadius(10)
                }
                if filtered.isEmpty {
                    Section {
                        EmptyStateView(icon: "magnifyingglass",
                                       title: lm.t("ui.hosts.search.empty.title"),
                                       message: lm.t("ui.hosts.search.empty.message"),
                                       actionTitle: lm.t("ui.hosts.search.clear")) {
                            search = ""
                        }
                    }
                }
                ForEach(state.groups, id: \.self) { group in
                    let hosts = filtered.filter { ($0.group.isEmpty ? "__default__" : $0.group) == group }
                    if !hosts.isEmpty {
                        Section(header: FSSectionHeader(
                            title: group == "__default__" ? lm.t("hosts.group.default") : group,
                            icon: group == "__default__" ? "server.rack" : "folder.fill")) {
                            ForEach(hosts) { host in
                                hostRowWithSwipe(host)
                            }
                            .onDelete { offsets in
                                for index in offsets { deleteHost(hosts[index]) }
                            }
                        }
                    }
                }
            }
            .listStyle(InsetGroupedListStyle())
            .fsContentWidth(820)
    }

    /// 左滑快捷操作：连接/收藏/编辑/删除（iOS 15+ swipeActions，低版本保留长按菜单）。
    @ViewBuilder
    private func hostRowWithSwipe(_ host: HostProfile) -> some View {
        if #available(iOS 15.0, *) {
            hostRow(host)
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button(action: { connect(host) }) {
                        Label(lm.t("hosts.connect"), systemImage: "terminal")
                    }
                    .tint(.green)
                    Button(action: { toggleFavorite(host) }) {
                        Label(lm.t(host.isFavorite ? "hosts.unfavorite" : "hosts.favorite"),
                              systemImage: "star")
                    }
                    .tint(.yellow)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive, action: { deleteTarget = host }) {
                        Label(lm.t("common.delete"), systemImage: "trash")
                    }
                    Button(action: { editingHost = host }) {
                        Label(lm.t("common.edit"), systemImage: "pencil")
                    }
                    .tint(.blue)
                    Button(action: { ping(host) }) {
                        Label(lm.t("hosts.ping"), systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .tint(.gray)
                }
        } else {
            hostRow(host)
        }
    }

    /// 意图打开主机详情的隐藏导航链接（新窗口打开主机用）。
    @ViewBuilder
    private var openHostNavigationLink: some View {
        if let host = state.host(id: openHostID) {
            NavigationLink(
                destination: HostDetailView(host: host)
                    .environmentObject(state)
                    .environmentObject(sessions)
                    .environmentObject(lm),
                isActive: Binding(
                    get: { openHostID != nil },
                    set: { if !$0 { openHostID = nil } })) {
                EmptyView()
            }
            .frame(width: 0, height: 0)
            .opacity(0)
        }
    }

    private func toggleFavorite(_ host: HostProfile) {
        if let idx = state.hosts.firstIndex(where: { $0.id == host.id }) {
            state.hosts[idx].isFavorite.toggle()
            state.save()
        }
    }

    /// 上次延迟持久化（带时间戳）：超过 24 小时或主机已删的记录丢弃。
    private func loadPersistedPings() {
        guard pingResults.isEmpty,
              let raw = UserDefaults.standard.dictionary(forKey: "freeshell.lastPings.v2")
        else { return }
        let validIDs = Set(state.hosts.map { $0.id })
        for (key, value) in raw {
            guard let id = UUID(uuidString: key), validIDs.contains(id),
                  let entry = value as? [String: Double],
                  let ms = entry["ms"], let at = entry["at"],
                  Date().timeIntervalSince1970 - at < 24 * 3600 else { continue }
            pingResults[id] = ms
        }
    }

    private func persistPings() {
        let now = Date().timeIntervalSince1970
        let validIDs = Set(state.hosts.map { $0.id })
        let raw = Dictionary(uniqueKeysWithValues:
            pingResults.filter { validIDs.contains($0.key) }
                .map { ($0.key.uuidString, ["ms": $0.value, "at": now]) })
        UserDefaults.standard.set(raw, forKey: "freeshell.lastPings.v2")
        UserDefaults.standard.removeObject(forKey: "freeshell.lastPings")
    }

    private func hostRow(_ host: HostProfile) -> some View {
        HStack(spacing: 12) {
            FSIconTile(systemName: host.isFavorite ? "star.fill" : "server.rack",
                       tint: host.isFavorite ? .orange : .accentColor, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name.isEmpty ? host.hostname : host.name)
                    .font(.headline).lineLimit(1)
                Text("\(host.username.isEmpty ? "root" : host.username)@\(host.hostname):\(host.port)")
                    .font(.caption).foregroundColor(.secondary).lineLimit(1)
                if !host.tags.isEmpty {
                    Text(host.tags.joined(separator: " · "))
                        .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
                if let last = host.lastConnectedAt {
                    Text(lm.tf("hosts.lastconnected", relativeTime(last)))
                        .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let ping = pingResults[host.id] {
                FSPillBadge(text: String(format: "%.0f ms", ping),
                            tint: ping < 100 ? .green : (ping < 300 ? .orange : .red))
            }
            if connectingHost?.id == host.id {
                ProgressView()
            }
            NavigationLink(destination: HostDetailView(host: host)
                            .environmentObject(state)
                            .environmentObject(sessions)
                            .environmentObject(lm)) {
                EmptyView()
            }
            .frame(width: 0)
            .opacity(0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { connect(host) }
        .contextMenu {
            Button(action: { connect(host) }) {
                Label(lm.t("hosts.connect"), systemImage: "terminal")
            }
            if WindowIntentStore.supportsMultipleWindows {
                Button(action: { WindowIntentStore.open(.host(host.id)) }) {
                    Label(lm.t("window.open.host"),
                          systemImage: "plus.rectangle.on.rectangle")
                }
            }
            Button(action: { editingHost = host }) {
                Label(lm.t("common.edit"), systemImage: "pencil")
            }
            Button(action: { toggleFavorite(host) }) {
                Label(host.isFavorite ? lm.t("hosts.unfavorite") : lm.t("hosts.favorite"),
                      systemImage: "star")
            }
            Button(action: {
                var copy = host
                copy.id = UUID()
                copy.lastConnectedAt = nil
                copy.createdAt = Date()
                copy.updatedAt = Date()
                copy.name = host.name + " copy"
                state.hosts.append(copy)
                state.save()
            }) {
                Label(lm.t("hosts.duplicate"), systemImage: "doc.on.doc")
            }
            Button(action: { deployKeyHost = host }) {
                Label(lm.t("deploykey.title"), systemImage: "key")
            }
            Button(action: { diagnosticsHost = host }) { // 项5 诊断入口
                Label(lm.t("diag.title"), systemImage: "waveform.path.ecg")
            }
            Button(action: { ping(host) }) {
                Label(lm.t("hosts.ping"), systemImage: "antenna.radiowaves.left.and.right")
            }
            Button(action: { deleteTarget = host }) {
                Label(lm.t("common.delete"), systemImage: "trash")
            }
        }
    }

    /// 首次引导：无主机时给出添加 / 导入 / 扫码三条路径，老用户有主机后不再出现。
    private var onboardingView: some View {
        ScrollView {
            VStack(spacing: 14) {
                EmptyStateView(icon: "server.rack",
                               title: lm.t("hosts.empty.title"),
                               message: lm.t("hosts.empty.message"))
                FSActionRow(icon: "plus.circle.fill", tint: .accentColor,
                            title: lm.t("ui.hosts.add.title"),
                            subtitle: lm.t("ui.hosts.add.subtitle")) {
                    showAdd = true
                }
                FSActionRow(icon: "square.and.arrow.down.fill", tint: SwiftUI.Color(red: 0.0, green: 0.58, blue: 0.55),
                            title: lm.t("hosts.import.sshconfig"),
                            subtitle: lm.t("ui.hosts.import.subtitle")) {
                    showImport = true
                }
                FSActionRow(icon: "qrcode.viewfinder", tint: .purple,
                            title: lm.t("qr.scan"),
                            subtitle: lm.t("ui.hosts.scan.subtitle")) {
                    showQRScan = true
                }
                Label(lm.t("ui.hosts.onboarding.note"), systemImage: "lock.shield")
                    .font(.caption).foregroundColor(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            }
            .padding(16)
            .fsContentWidth(560)
        }
    }

    /// 扫码导入主机（与设置页同一解析路径，二维码不含凭据）。
    private func importQRHost(_ payload: String) {
        do {
            let host = try ExportImport.host(fromQRPayload: payload)
            state.hosts.append(host)
            state.save()
            infoText = lm.tf("qr.imported",
                             host.name.isEmpty ? host.hostname : host.name)
        } catch {
            alertText = LocalizedErrorText.text(for: error)
        }
    }

    private var importSheet: some View {
        NavigationView {
            Form {
                Section(header: Text(lm.t("hosts.import.sshconfig")),
                        footer: Text(lm.t("hosts.import.sshconfig.footer"))) {
                    TextEditor(text: $importText).frame(minHeight: 180)
                }
                Section {
                    Button(lm.t("hosts.import.do")) { importSSHConfig() }
                }
            }
            .navigationBarTitle(lm.t("hosts.import.sshconfig"), displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.cancel")) { showImport = false })
        }
    }

    /// ssh_config 导入：白名单清洗、重复计数反馈、ProxyJump 别名匹配。
    private func importSSHConfig() {
        let entries = SSHConfigParser.parse(String(importText.prefix(1_000_000)))
        var added: [HostProfile] = []
        var skipped = 0
        var unresolvedJump = 0
        for entry in entries {
            let alias = entry.aliases.first ?? ""
            guard !alias.isEmpty, alias != "*" else { skipped += 1; continue }
            var host = ImportValidation.sanitizedHost(
                HostProfile(name: alias, hostname: entry.hostName ?? alias,
                            port: entry.port ?? 22, username: entry.user ?? "",
                            authKind: entry.identityFile != nil
                                ? AuthKind.key.rawValue : AuthKind.password.rawValue),
                stripExecutable: true)
            host.authKind = entry.identityFile != nil
                ? AuthKind.key.rawValue : AuthKind.password.rawValue
            let duplicate = (state.hosts + added).contains {
                $0.hostname == host.hostname && $0.port == host.port
                    && $0.username == host.username
            }
            if duplicate || host.hostname.isEmpty { skipped += 1; continue }
            added.append(host)
        }
        let byAlias = Dictionary((state.hosts + added).map { ($0.name, $0.id) },
                                 uniquingKeysWith: { first, _ in first })
        for entry in entries {
            guard let jumpAlias = entry.proxyJump?.split(separator: ",").first
                    .map({ $0.trimmingCharacters(in: .whitespaces) }),
                  !jumpAlias.isEmpty else { continue }
            let hostPart = jumpAlias.split(separator: "@").last.map(String.init) ?? jumpAlias
            let aliasOnly = hostPart.split(separator: ":").first.map(String.init) ?? hostPart
            let alias = entry.aliases.first ?? ""
            guard let idx = added.firstIndex(where: { $0.name == alias }) else { continue }
            if let jumpID = byAlias[aliasOnly], jumpID != added[idx].id {
                added[idx].jumpHostID = jumpID
            } else { unresolvedJump += 1 }
        }
        state.hosts.append(contentsOf: added)
        state.save()
        importText = ""
        showImport = false
        infoText = lm.tf("hosts.import.done", added.count, skipped)
            + (unresolvedJump > 0
                ? "\n" + lm.tf("hosts.import.jump.unresolved", unresolvedJump) : "")
    }

    private func relativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: lm.effectiveCode)
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func deleteHost(_ host: HostProfile) {
        state.deleteHost(id: host.id)
        pingResults[host.id] = nil
        pingGeneration[host.id] = nil
        persistPings()
    }

    private func ping(_ host: HostProfile) {
        if let error = state.jumpChainError(for: host) {
            alertText = error
            return
        }
        let generation = (pingGeneration[host.id] ?? 0) + 1
        pingGeneration[host.id] = generation
        Task {
            let ms = await PingService.measure(host: host, hosts: state.hosts)
            await MainActor.run {
                guard pingGeneration[host.id] == generation else { return }
                pingResults[host.id] = ms
                persistPings()
            }
        }
    }

    private func pingAll() {
        // 分批启动（每批 8 台间隔 0.5s），避免同时开几十条 TCP。
        for (index, host) in state.hosts.enumerated() {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Double(index / 8) * 0.5) { ping(host) }
        }
    }

    private func connect(_ host: HostProfile, passwordOverride: String? = nil, savePassword: Bool = false) {
        if let error = state.jumpChainError(for: host) {
            alertText = error
            return
        }
        if passwordOverride == nil, host.authKind == "password",
           (KeychainStore.shared.string(for: KeychainStore.passwordAccount(hostID: host.id)) ?? "").isEmpty {
            passwordPromptHost = host
            return
        }
        connectingHost = host
        Task {
            do {
                let session = try await sessions.openSession(
                    host: host, state: state, passwordOverride: passwordOverride)
                if let command = state.pendingCommand {
                    state.pendingCommand = nil
                    // 深链派发前已确认主机+来源+命令，此处直接发送，
                    // 不再二次确认（B14/B15）。
                    await MainActor.run {
                        session.send(text: command + "\n")
                    }
                }
                if savePassword, let passwordOverride,
                   !KeychainStore.shared.set(passwordOverride,
                       for: KeychainStore.passwordAccount(hostID: host.id)) {
                    await MainActor.run { alertText = lm.t("settings.keychain.failed") }
                }
                await MainActor.run { connectingHost = nil }
            } catch let error as FreeshellError {
                await MainActor.run {
                    connectingHost = nil
                    switch error {
                    case .hostKeyUnknown(_, _, let fingerprint, let publicKey):
                        hostKeyPrompt = HostKeyPrompt(host: host, fingerprint: fingerprint,
                                                      publicKey: publicKey, changed: false,
                                                      passwordOverride: passwordOverride,
                                                      savePassword: savePassword)
                    case .hostKeyChanged(_, _, let fingerprint, let publicKey, let expected):
                        hostKeyPrompt = HostKeyPrompt(host: host, fingerprint: fingerprint,
                                                      publicKey: publicKey, changed: true,
                                                      expectedFingerprint: expected,
                                                      passwordOverride: passwordOverride,
                                                      savePassword: savePassword)
                    default:
                        alertText = LocalizedErrorText.text(for: error)
                    }
                }
            } catch {
                await MainActor.run {
                    connectingHost = nil
                    alertText = LocalizedErrorText.text(for: error)
                }
            }
        }
    }
}

