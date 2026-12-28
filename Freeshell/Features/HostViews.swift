import SwiftUI
import FreeshellKit

struct HostListView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
    @EnvironmentObject var lm: LanguageManager
    @State private var search = ""
    @State private var showAdd = false
    @State private var editingHost: HostProfile?
    @State private var connectingHost: HostProfile?
    @State private var alertText: String?
    @State private var hostKeyPrompt: HostKeyPrompt?
    @State private var passwordPromptHost: HostProfile?
    @State private var passwordInput = ""
    @State private var pingResults: [UUID: Double] = [:]
    @State private var showImport = false
    @State private var deployKeyHost: HostProfile?
    @State private var importText = ""

    struct HostKeyPrompt: Identifiable {
        let id = UUID()
        var host: HostProfile
        var fingerprint: String
        var publicKey: String
        var changed: Bool
        var passwordOverride: String?
        var savePassword: Bool = false
    }

    var filtered: [HostProfile] {
        let sorted = state.hosts.sorted {
            ($0.isFavorite ? 0 : 1, $0.sortIndex, $0.name.lowercased()) <
            ($1.isFavorite ? 0 : 1, $1.sortIndex, $1.name.lowercased())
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
                    EmptyStateView(icon: "server.rack",
                                   title: lm.t("hosts.empty.title"),
                                   message: lm.t("hosts.empty.message"))
                } else {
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
                                }
                            }
                        }
                        ForEach(state.groups, id: \.self) { group in
                            let hosts = filtered.filter { ($0.group.isEmpty ? "__default__" : $0.group) == group }
                            if !hosts.isEmpty {
                                Section(header: Text(group == "__default__" ? lm.t("hosts.group.default") : group)) {
                                    ForEach(hosts) { host in
                                        hostRow(host)
                                    }
                                    .onDelete { offsets in
                                        for index in offsets { deleteHost(hosts[index]) }
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(InsetGroupedListStyle())
                }
            }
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
            .sheet(item: $deployKeyHost) { host in
                DeployKeyView(host: host)
                    .environmentObject(state).environmentObject(lm)
            }
            .alert(item: $hostKeyPrompt) { prompt in
                Alert(
                    title: Text(prompt.changed ? lm.t("hostkey.changed.title") : lm.t("hostkey.unknown.title")),
                    message: Text(lm.tf(prompt.changed ? "hostkey.changed.message" : "hostkey.unknown.message",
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
                                let password = passwordInput
                                passwordInput = ""
                                passwordPromptHost = nil
                                connect(host, passwordOverride: password, savePassword: true)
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
    }

    private func hostRow(_ host: HostProfile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: host.isFavorite ? "star.fill" : "server.rack")
                .foregroundColor(host.isFavorite ? .yellow : .accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name.isEmpty ? host.hostname : host.name)
                    .font(.headline).lineLimit(1)
                Text("\(host.username.isEmpty ? "root" : host.username)@\(host.hostname):\(host.port)")
                    .font(.caption).foregroundColor(.secondary).lineLimit(1)
                if !host.tags.isEmpty {
                    Text(host.tags.joined(separator: " · "))
                        .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let ping = pingResults[host.id] {
                Text(String(format: "%.0f ms", ping))
                    .font(.caption2)
                    .foregroundColor(ping < 100 ? .green : (ping < 300 ? .orange : .red))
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
        .contentShape(Rectangle())
        .onTapGesture { connect(host) }
        .contextMenu {
            Button(action: { connect(host) }) {
                Label(lm.t("hosts.connect"), systemImage: "terminal")
            }
            Button(action: { editingHost = host }) {
                Label(lm.t("common.edit"), systemImage: "pencil")
            }
            Button(action: {
                if let idx = state.hosts.firstIndex(where: { $0.id == host.id }) {
                    state.hosts[idx].isFavorite.toggle()
                    state.save()
                }
            }) {
                Label(host.isFavorite ? lm.t("hosts.unfavorite") : lm.t("hosts.favorite"),
                      systemImage: "star")
            }
            Button(action: {
                var copy = host
                copy.id = UUID()
                copy.name = host.name + " copy"
                state.hosts.append(copy)
                state.save()
            }) {
                Label(lm.t("hosts.duplicate"), systemImage: "doc.on.doc")
            }
            Button(action: { deployKeyHost = host }) {
                Label(lm.t("deploykey.title"), systemImage: "key")
            }
            Button(action: { ping(host) }) {
                Label(lm.t("hosts.ping"), systemImage: "antenna.radiowaves.left.and.right")
            }
            Button(action: { deleteHost(host) }) {
                Label(lm.t("common.delete"), systemImage: "trash")
            }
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
                    Button(lm.t("hosts.import.do")) {
                        let parsed = SSHConfigParser.hostProfiles(from: SSHConfigParser.parse(importText))
                        for host in parsed where !state.hosts.contains(where: {
                            $0.hostname == host.hostname && $0.port == host.port && $0.username == host.username
                        }) {
                            state.hosts.append(host)
                        }
                        state.save()
                        importText = ""
                        showImport = false
                    }
                }
            }
            .navigationBarTitle(lm.t("hosts.import.sshconfig"), displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.cancel")) { showImport = false })
        }
    }

    private func deleteHost(_ host: HostProfile) {
        state.hosts.removeAll { $0.id == host.id }
        KeychainStore.shared.delete(KeychainStore.passwordAccount(hostID: host.id))
        state.save()
    }

    private func ping(_ host: HostProfile) {
        Task {
            if let ms = await PingService.measure(host: host.hostname, port: host.port) {
                await MainActor.run { pingResults[host.id] = ms }
            }
        }
    }

    private func pingAll() {
        for host in state.hosts { ping(host) }
    }

    private func connect(_ host: HostProfile, passwordOverride: String? = nil, savePassword: Bool = false) {
        if passwordOverride == nil, host.authKind == "password",
           (KeychainStore.shared.string(for: KeychainStore.passwordAccount(hostID: host.id)) ?? "").isEmpty {
            passwordPromptHost = host
            return
        }
        connectingHost = host
        Task {
            do {
                _ = try await sessions.openSession(host: host, state: state,
                                                   passwordOverride: passwordOverride)
                if savePassword, let passwordOverride {
                    KeychainStore.shared.set(passwordOverride,
                                             for: KeychainStore.passwordAccount(hostID: host.id))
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
                    case .hostKeyChanged(_, _, let fingerprint, let publicKey, _):
                        hostKeyPrompt = HostKeyPrompt(host: host, fingerprint: fingerprint,
                                                      publicKey: publicKey, changed: true,
                                                      passwordOverride: passwordOverride,
                                                      savePassword: savePassword)
                    default:
                        alertText = error.localizedDescription
                    }
                }
            } catch {
                await MainActor.run {
                    connectingHost = nil
                    alertText = error.localizedDescription
                }
            }
        }
    }
}

