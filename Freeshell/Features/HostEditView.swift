import SwiftUI
import FreeshellKit

struct HostEditView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    var host: HostProfile?
    var onDone: () -> Void

    @State private var name = ""
    @State private var hostname = ""
    @State private var port = "22"
    @State private var username = "root"
    @State private var group = ""
    @State private var tags = ""
    @State private var isFavorite = false
    @State private var authKind = "password"
    @State private var password = ""
    @State private var identityID: UUID?
    @State private var keyID: UUID?
    @State private var startupCommand = ""
    @State private var defaultDirectory = ""
    @State private var tmuxSession = ""
    @State private var themeID = ""
    @State private var jumpHostID: UUID?
    @State private var useProxy = false
    @State private var proxyKind = "socks5"
    @State private var proxyHost = ""
    @State private var proxyPort = "1080"
    @State private var proxyUsername = ""
    @State private var proxyPassword = ""
    @State private var monitorEnabled = true
    @State private var requireBiometrics = false
    @State private var forwards: [ForwardRule] = []

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text(lm.t("host.edit.basic"))) {
                    field(lm.t("host.name"), text: $name)
                    field(lm.t("host.hostname"), text: $hostname, keyboard: .URL)
                    field(lm.t("host.port"), text: $port, keyboard: .numberPad)
                    field(lm.t("host.username"), text: $username)
                    field(lm.t("host.group"), text: $group)
                    field(lm.t("host.tags"), text: $tags)
                    Toggle(lm.t("hosts.favorite"), isOn: $isFavorite)
                    Toggle(lm.t("host.monitor"), isOn: $monitorEnabled)
                    Toggle(lm.t("host.biometrics"), isOn: $requireBiometrics)
                    if requireBiometrics {
                        Text(lm.t("host.biometrics.note"))
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                Section(header: Text(lm.t("host.auth"))) {
                    Picker(lm.t("host.auth.kind"), selection: $authKind) {
                        Text(lm.t("host.auth.password")).tag("password")
                        Text(lm.t("host.auth.key")).tag("key")
                        Text(lm.t("host.auth.identity")).tag("identity")
                    }
                    if authKind == "password" {
                        SecureField(host == nil ? lm.t("hosts.password") : lm.t("host.password.keep"),
                                    text: $password)
                    } else if authKind == "key" {
                        Picker(lm.t("keys.title"), selection: $keyID) {
                            Text(lm.t("common.none")).tag(UUID?.none)
                            ForEach(state.keys) { key in
                                Text(key.name).tag(Optional(key.id))
                            }
                        }
                        if state.keys.isEmpty {
                            Text(lm.t("keys.empty.hint")).font(.caption).foregroundColor(.secondary)
                        }
                    } else {
                        Picker(lm.t("identities.title"), selection: $identityID) {
                            Text(lm.t("common.none")).tag(UUID?.none)
                            ForEach(state.identities) { identity in
                                Text(identity.name).tag(Optional(identity.id))
                            }
                        }
                    }
                }
                Section(footer: Text(lm.t("host.auth.2fa.note"))) {
                    HStack {
                        Text(lm.t("host.auth.2fa")).foregroundColor(.secondary)
                        Spacer()
                        Text(lm.t("host.auth.2fa.unsupported"))
                            .font(.caption).foregroundColor(.orange)
                    }
                    .disabled(true)
                }
                Section(header: Text(lm.t("host.session"))) {
                    field(lm.t("host.defaultdir"), text: $defaultDirectory)
                    field(lm.t("host.tmux"), text: $tmuxSession)
                    field(lm.t("host.startup"), text: $startupCommand)
                    Picker(lm.t("settings.theme"), selection: $themeID) {
                        Text(lm.t("theme.followglobal")).tag("")
                        ForEach(TerminalTheme.all(custom: state.settings.customThemes)) { theme in
                            Text(theme.label(lm)).tag(theme.id)
                        }
                    }
                }
                Section(header: Text(lm.t("host.network"))) {
                    Picker(lm.t("host.jump"), selection: $jumpHostID) {
                        Text(lm.t("common.none")).tag(UUID?.none)
                        ForEach(state.hosts.filter { $0.id != host?.id }) { other in
                            Text(other.name.isEmpty ? other.hostname : other.name).tag(Optional(other.id))
                        }
                    }
                    Toggle(lm.t("host.proxy"), isOn: $useProxy)
                    if useProxy {
                        Picker(lm.t("host.proxy.kind"), selection: $proxyKind) {
                            Text("SOCKS5").tag("socks5")
                            Text("HTTP CONNECT").tag("http")
                        }
                        field(lm.t("host.proxy.host"), text: $proxyHost)
                        field(lm.t("host.proxy.port"), text: $proxyPort, keyboard: .numberPad)
                        field(lm.t("host.username"), text: $proxyUsername)
                        SecureField(lm.t("hosts.password"), text: $proxyPassword)
                    }
                }
                Section(header: Text(lm.t("forward.title"))) {
                    ForEach(forwards) { rule in
                        HStack {
                            Text(forwardSummary(rule)).font(.caption)
                            Spacer()
                            Button(action: { forwards.removeAll { $0.id == rule.id } }) {
                                Image(systemName: "minus.circle").foregroundColor(.red)
                            }
                        }
                    }
                    Menu {
                        Button(lm.t("forward.local")) {
                            forwards.append(ForwardRule(kind: "local", bindHost: "127.0.0.1",
                                                        bindPort: 8080, targetHost: "127.0.0.1",
                                                        targetPort: 80, enabled: true))
                        }
                        Button(lm.t("forward.dynamic")) {
                            forwards.append(ForwardRule(kind: "dynamic", bindHost: "127.0.0.1",
                                                        bindPort: 1080, targetHost: "",
                                                        targetPort: 0, enabled: true))
                        }
                        Button(lm.t("forward.remote")) {
                            forwards.append(ForwardRule(kind: "remote", bindHost: "127.0.0.1",
                                                        bindPort: 8080, targetHost: "127.0.0.1",
                                                        targetPort: 80, enabled: true))
                        }
                    } label: {
                        Label(lm.t("forward.add"), systemImage: "plus")
                    }
                    ForEach(Array(forwards.enumerated()), id: \.element.id) { index, _ in
                        ForwardRuleEditor(rule: $forwards[index])
                    }
                }
            }
            .navigationBarTitle(host == nil ? lm.t("host.add") : lm.t("host.edit"), displayMode: .inline)
            .navigationBarItems(
                leading: Button(lm.t("common.cancel")) { onDone() },
                trailing: Button(lm.t("common.save")) { save() }
                    .disabled(hostname.trimmingCharacters(in: .whitespaces).isEmpty))
            .onAppear(perform: load)
        }
    }

    private func field(_ label: String, text: Binding<String>,
                       keyboard: UIKeyboardType = .default) -> some View {
        HStack {
            Text(label).frame(width: 110, alignment: .leading)
            TextField(label, text: text)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .keyboardType(keyboard)
        }
    }

    private func forwardSummary(_ rule: ForwardRule) -> String {
        switch rule.kind {
        case "local": return "L \(rule.bindPort) → \(rule.targetHost):\(rule.targetPort)"
        case "dynamic": return "D SOCKS5 :\(rule.bindPort)"
        case "remote": return "R \(rule.bindPort) → \(rule.targetHost):\(rule.targetPort)"
        default: return rule.kind
        }
    }

    private func load() {
        guard let host else { return }
        name = host.name
        hostname = host.hostname
        port = String(host.port)
        username = host.username
        group = host.group
        tags = host.tags.joined(separator: ",")
        isFavorite = host.isFavorite
        authKind = host.authKind
        identityID = host.identityID
        keyID = host.keyID
        startupCommand = host.startupCommand
        defaultDirectory = host.defaultDirectory
        tmuxSession = host.tmuxSession
        themeID = host.themeID
        jumpHostID = host.jumpHostID
        monitorEnabled = host.monitorEnabled
        requireBiometrics = host.requireBiometrics
        forwards = host.forwards
        if let proxy = host.proxy {
            useProxy = true
            proxyKind = proxy.kind
            proxyHost = proxy.host
            proxyPort = String(proxy.port)
            proxyUsername = proxy.username
        }
    }

    private func save() {
        var profile = host ?? HostProfile(name: "", hostname: "", port: 22, username: "root",
                                          group: "", tags: [], isFavorite: false,
                                          lastConnectedAt: nil, identityID: nil,
                                          authKind: "password", keyID: nil,
                                          startupCommand: "", defaultDirectory: "",
                                          tmuxSession: "", themeID: "",
                                          jumpHostID: nil, proxy: nil, forwards: [],
                                          monitorEnabled: true, sortIndex: state.hosts.count,
                                          createdAt: Date(), updatedAt: Date())
        profile.name = name.trimmingCharacters(in: .whitespaces)
        profile.hostname = hostname.trimmingCharacters(in: .whitespaces)
        profile.port = Int(port) ?? 22
        profile.username = username.trimmingCharacters(in: .whitespaces)
        profile.group = group.trimmingCharacters(in: .whitespaces)
        profile.tags = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        profile.isFavorite = isFavorite
        profile.authKind = authKind
        profile.identityID = identityID
        profile.keyID = keyID
        profile.startupCommand = startupCommand
        profile.defaultDirectory = defaultDirectory
        profile.tmuxSession = tmuxSession
        profile.themeID = themeID
        profile.jumpHostID = jumpHostID
        profile.monitorEnabled = monitorEnabled
        profile.requireBiometrics = requireBiometrics
        profile.forwards = forwards
        profile.proxy = useProxy && !proxyHost.isEmpty
            ? ProxyConfig(kind: proxyKind, host: proxyHost,
                          port: Int(proxyPort) ?? 1080, username: proxyUsername)
            : nil
        profile.updatedAt = Date()

        if let idx = state.hosts.firstIndex(where: { $0.id == profile.id }) {
            state.hosts[idx] = profile
        } else {
            state.hosts.append(profile)
        }
        if !password.isEmpty {
            KeychainStore.shared.set(password, for: KeychainStore.passwordAccount(hostID: profile.id))
        }
        if useProxy, !proxyPassword.isEmpty {
            KeychainStore.shared.set(proxyPassword,
                                     for: "proxy-password-\(proxyHost)-\(Int(proxyPort) ?? 1080)")
        }
        state.save()
        onDone()
    }
}

struct ForwardRuleEditor: View {
    @EnvironmentObject var lm: LanguageManager
    @Binding var rule: ForwardRule
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(rule.kind == "local" ? lm.t("forward.local")
                 : rule.kind == "dynamic" ? lm.t("forward.dynamic") : lm.t("forward.remote"))
                .font(.caption).foregroundColor(.secondary)
            HStack {
                Text(lm.t("forward.bindport")).font(.caption)
                TextField("8080", text: Binding(get: { String(rule.bindPort) },
                                                set: { rule.bindPort = Int($0) ?? rule.bindPort }))
                    .keyboardType(.numberPad)
            }
            if rule.kind != "dynamic" {
                HStack {
                    Text(lm.t("forward.target")).font(.caption)
                    TextField("127.0.0.1", text: $rule.targetHost)
                        .autocapitalization(.none).disableAutocorrection(true)
                    TextField("80", text: Binding(get: { String(rule.targetPort) },
                                                  set: { rule.targetPort = Int($0) ?? rule.targetPort }))
                        .keyboardType(.numberPad)
                        .frame(width: 70)
                }
            }
            if rule.kind == "remote" {
                Text(lm.t("forward.remote.unsupported"))
                    .font(.caption2).foregroundColor(.orange)
            }
        }
    }
}
