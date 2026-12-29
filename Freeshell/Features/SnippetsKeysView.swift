import SwiftUI
import FreeshellKit
import Crypto
import Citadel

struct SnippetsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
    @EnvironmentObject var lm: LanguageManager
    @State private var editing: Snippet?
    @State private var showAdd = false
    @State private var batchSnippet: Snippet?
    @State private var batchResults: [(String, String)] = []
    @State private var batchRunning = false
    @State private var batchHostIDs: Set<UUID> = []
    @State private var batchVariables: [String: String] = [:]
    @State private var batchDangerConfirm = false
    // 项20 片段包分享 / 导入
    @State private var showSharePackage = false
    @State private var sharePreselectedIDs: Set<UUID>?
    @State private var showImportFile = false
    @State private var showImportScan = false
    @State private var pendingPackage: SnippetPackage?
    @State private var packageAlertText: String?
    @State private var packageInfoText: String?

    var body: some View {
        NavigationView {
            List {
                ForEach(state.snippets) { snippet in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snippet.name)
                        if !snippet.detail.isEmpty {
                            Text(snippet.detail).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }
                        Text(snippet.command).font(.caption).foregroundColor(.secondary).lineLimit(2)
                        if !snippet.group.isEmpty {
                            Text(snippet.group).font(.caption2).foregroundColor(.secondary)
                        }
                    }
                    .contextMenu {
                        Button(action: { editing = snippet }) {
                            Label(lm.t("common.edit"), systemImage: "pencil")
                        }
                        Button(action: {
                            sharePreselectedIDs = [snippet.id]
                            showSharePackage = true
                        }) {
                            Label(lm.t("snippets.package.share.one"),
                                  systemImage: "square.and.arrow.up")
                        }
                        Button(action: { prepareBatch(snippet) }) {
                            Label(lm.t("snippets.batch"), systemImage: "square.stack.3d.up")
                        }
                        Button(action: {
                            state.snippets.removeAll { $0.id == snippet.id }
                            state.save()
                        }) { Label(lm.t("common.delete"), systemImage: "trash") }
                    }
                }
                .onDelete { offsets in
                    state.snippets.remove(atOffsets: offsets)
                    state.save()
                }
            }
            .listStyle(InsetGroupedListStyle())
            .fsContentWidth(820)
            .navigationBarTitle(lm.t("snippets.title"))
            .navigationBarItems(trailing: Menu {
                Button(action: { showAdd = true }) {
                    Label(lm.t("snippets.add"), systemImage: "plus")
                }
                Button(action: {
                    sharePreselectedIDs = nil
                    showSharePackage = true
                }) {
                    Label(lm.t("snippets.package.share"),
                          systemImage: "square.and.arrow.up")
                }
                .disabled(state.snippets.isEmpty)
                Button(action: { showImportFile = true }) {
                    Label(lm.t("snippets.package.import.file"),
                          systemImage: "square.and.arrow.down")
                }
                Button(action: { showImportScan = true }) {
                    Label(lm.t("snippets.package.import.scan"),
                          systemImage: "qrcode.viewfinder")
                }
            } label: {
                Image(systemName: "plus")
            })
            .sheet(isPresented: $showSharePackage) {
                SnippetPackageShareView(preselectedIDs: sharePreselectedIDs) {
                    showSharePackage = false
                }
                .environmentObject(state).environmentObject(lm)
            }
            .sheet(isPresented: $showImportFile) {
                DocumentPicker(contentTypes: [.json, .text]) { url in
                    showImportFile = false
                    importPackageFile(url)
                }
            }
            .sheet(isPresented: $showImportScan) {
                NavigationView {
                    QRScannerView(deniedText: lm.t("qr.camera.denied")) { payload in
                        showImportScan = false
                        importPackageQRPayload(payload)
                    }
                    .navigationBarTitle(lm.t("snippets.package.import.scan"),
                                        displayMode: .inline)
                    .navigationBarItems(trailing: Button(lm.t("common.cancel")) {
                        showImportScan = false
                    })
                }
            }
            .sheet(isPresented: Binding(
                get: { pendingPackage != nil },
                set: { if !$0 { pendingPackage = nil } })) {
                if let pendingPackage {
                    SnippetImportPreviewView(package: pendingPackage) { summary in
                        self.pendingPackage = nil
                        if let summary {
                            // 等预览 sheet 关闭后再弹完成提示。
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                packageInfoText = lm.tf(
                                    "snippets.package.import.done",
                                    summary.added, summary.overwritten,
                                    summary.renamed, summary.skipped)
                            }
                        }
                    }
                    .environmentObject(state).environmentObject(lm)
                }
            }
            .alert(isPresented: Binding(
                get: { packageAlertText != nil || packageInfoText != nil },
                set: { if !$0 { packageAlertText = nil; packageInfoText = nil } })) {
                Alert(title: Text(packageAlertText != nil
                                  ? lm.t("common.error") : lm.t("common.done")),
                      message: Text(packageAlertText ?? packageInfoText ?? ""),
                      dismissButton: .default(Text(lm.t("common.ok"))))
            }
            .sheet(isPresented: $showAdd) {
                SnippetEditView(snippet: nil) { showAdd = false }
                    .environmentObject(state).environmentObject(lm)
            }
            .sheet(item: $editing) { snippet in
                SnippetEditView(snippet: snippet) { editing = nil }
                    .environmentObject(state).environmentObject(lm)
            }
            .sheet(item: $batchSnippet) { snippet in
                NavigationView {
                    Form {
                        Section(header: Text(lm.t("snippets.batch.hosts"))) {
                            ForEach(state.hosts) { host in
                                HStack {
                                    Image(systemName: batchHostIDs.contains(host.id)
                                          ? "checkmark.circle.fill" : "circle")
                                        .foregroundColor(.accentColor)
                                    Text(host.name.isEmpty ? host.hostname : host.name)
                                    Spacer()
                                    Text(host.hostname).font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if batchHostIDs.contains(host.id) {
                                        batchHostIDs.remove(host.id)
                                    } else {
                                        batchHostIDs.insert(host.id)
                                    }
                                }
                            }
                        }
                        let variables = DefaultSnippetEngine().variables(in: snippet.command)
                        if !variables.isEmpty {
                            Section(header: Text(lm.t("snippets.batch.variables"))) {
                                ForEach(variables, id: \.self) { name in
                                    HStack {
                                        Text(name)
                                        TextField(name, text: Binding(
                                            get: { batchVariables[name] ?? "" },
                                            set: { batchVariables[name] = $0 }))
                                            .autocapitalization(.none)
                                            .disableAutocorrection(true)
                                    }
                                }
                            }
                        }
                        Section(header: Text(lm.t("snippets.batch.preview"))) {
                            Text(renderedBatchCommand(snippet))
                                .font(.system(.caption, design: .monospaced))
                            if isDangerous(renderedBatchCommand(snippet)) {
                                Label(lm.t("snippets.batch.danger"),
                                      systemImage: "exclamationmark.triangle.fill")
                                    .foregroundColor(.red)
                                    .font(.caption)
                            }
                        }
                        Section {
                            Button(action: {
                                if isDangerous(renderedBatchCommand(snippet)) {
                                    batchDangerConfirm = true
                                } else {
                                    runBatch(snippet)
                                }
                            }) {
                                HStack {
                                    if batchRunning { ProgressView() }
                                    Text(lm.tf("snippets.batch.run", batchHostIDs.count))
                                }
                            }
                            .disabled(batchHostIDs.isEmpty || batchRunning)
                        }
                        if !batchResults.isEmpty {
                            Section(header: Text(lm.t("snippets.batch.results"))) {
                                ForEach(batchResults, id: \.0) { result in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(result.0).font(.headline)
                                        Text(result.1)
                                            .font(.system(.caption, design: .monospaced))
                                    }
                                }
                            }
                        }
                    }
                    .navigationBarTitle(snippet.name, displayMode: .inline)
                    .navigationBarItems(trailing: Button(lm.t("common.close")) {
                        batchSnippet = nil
                    })
                    .alert(isPresented: $batchDangerConfirm) {
                        Alert(title: Text(lm.t("common.danger.confirm.title")),
                              message: Text(lm.tf("snippets.batch.danger.confirm",
                                                   batchHostIDs.count)),
                              primaryButton: .destructive(Text(lm.t("common.confirm"))) {
                                  runBatch(snippet)
                              },
                              secondaryButton: .cancel(Text(lm.t("common.cancel"))))
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    /// 文件导入：JSON 片段包（或裸片段数组）→ 预览勾选。
    private func importPackageFile(_ url: URL) {
        guard let data = try? Data(contentsOf: url), data.count <= 2 * 1024 * 1024 else {
            packageAlertText = lm.t("snippets.package.import.invalid")
            return
        }
        do {
            pendingPackage = try SnippetPackageCodec.decodeFile(data)
        } catch {
            packageAlertText = lm.t("snippets.package.import.invalid")
        }
    }

    /// 扫码导入：只认片段包二维码，主机二维码在此明确拒绝。
    private func importPackageQRPayload(_ payload: String) {
        guard payload.count <= 16_384,
              SnippetPackageCodec.isSnippetQRPayload(payload) else {
            packageAlertText = lm.t("snippets.package.scan.invalid")
            return
        }
        do {
            pendingPackage = try SnippetPackageCodec.package(fromQRPayload: payload)
        } catch {
            packageAlertText = lm.t("snippets.package.import.invalid")
        }
    }

    private func prepareBatch(_ snippet: Snippet) {
        batchResults = []
        batchHostIDs = Set(state.hosts.map { $0.id })
        batchVariables = Dictionary(uniqueKeysWithValues:
            DefaultSnippetEngine().variables(in: snippet.command).map { ($0, "") })
        batchSnippet = snippet
    }

    private func renderedBatchCommand(_ snippet: Snippet) -> String {
        DefaultSnippetEngine().render(snippet.command, values: batchVariables)
    }

    /// 危险命令启发式：批量执行前必须二次确认。
    private func isDangerous(_ command: String) -> Bool {
        let lower = command.lowercased()
        let patterns = ["rm -rf", "rm -fr", "mkfs", "dd if=", "shutdown", "reboot",
                        "poweroff", "halt", "kill -9", "chmod -r 777",
                        "> /dev/", ":(){", "wipefs", "fdisk", "parted"]
        return patterns.contains { lower.contains($0) }
    }

    private func runBatch(_ snippet: Snippet) {
        batchResults = []
        batchRunning = true
        let command = renderedBatchCommand(snippet)
        let targets = state.hosts.filter { batchHostIDs.contains($0.id) }
        Task {
            for host in targets {
                if let jumpError = state.jumpChainError(for: host) {
                    await MainActor.run {
                        batchResults.append((host.name.isEmpty ? host.hostname : host.name,
                                             jumpError))
                    }
                    continue
                }
                do {
                    let connection = try await SSHConnector.connect(host: host, state: state)
                    let output = try await connection.exec(command)
                    await connection.close()
                    await MainActor.run {
                        batchResults.append((host.name.isEmpty ? host.hostname : host.name, output))
                    }
                } catch {
                    await MainActor.run {
                        batchResults.append((host.name.isEmpty ? host.hostname : host.name,
                                             LocalizedErrorText.text(for: error)))
                    }
                }
            }
            await MainActor.run { batchRunning = false }
        }
    }
}

struct SnippetEditView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    var snippet: Snippet?
    var onDone: () -> Void
    @State private var name = ""
    @State private var command = ""
    @State private var group = ""

    var body: some View {
        NavigationView {
            Form {
                TextField(lm.t("snippets.name"), text: $name)
                TextField(lm.t("snippets.group"), text: $group)
                Section(header: Text(lm.t("snippets.command")),
                        footer: Text(lm.t("snippets.command.footer"))) {
                    TextEditor(text: $command).frame(minHeight: 120)
                        .font(.system(.body, design: .monospaced))
                }
            }
            .navigationBarTitle(snippet == nil ? lm.t("snippets.add") : lm.t("snippets.edit"),
                                displayMode: .inline)
            .navigationBarItems(
                leading: Button(lm.t("common.cancel")) { onDone() },
                trailing: Button(lm.t("common.save")) {
                    let variables = DefaultSnippetEngine().variables(in: command)
                    if let snippet, let idx = state.snippets.firstIndex(where: { $0.id == snippet.id }) {
                        state.snippets[idx].name = name
                        state.snippets[idx].command = command
                        state.snippets[idx].group = group
                        state.snippets[idx].variables = variables
                    } else {
                        state.snippets.append(Snippet(name: name, command: command,
                                                      group: group, variables: variables))
                    }
                    state.save()
                    onDone()
                }.disabled(name.isEmpty || command.isEmpty))
            .onAppear {
                if let snippet {
                    name = snippet.name
                    command = snippet.command
                    group = snippet.group
                }
            }
        }
    }
}

struct KeysView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @State private var showGenerate = false
    @State private var generateName = ""
    @State private var showImport = false
    @State private var importName = ""
    @State private var importPEM = ""
    @State private var importPassphrase = ""
    @State private var alertText: String?
    @State private var showIdentityAdd = false
    @State private var identityName = ""
    @State private var identityUsername = "root"
    @State private var identityAuthKind = "password"
    @State private var identityPassword = ""
    @State private var identityKeyID: UUID?

    var body: some View {
        List {
            Section(header: Text(lm.t("keys.title"))) {
                ForEach(state.keys) { key in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Image(systemName: "key.fill").foregroundColor(.accentColor)
                            Text(key.name)
                            Spacer()
                            Text(key.kind).font(.caption).foregroundColor(.secondary)
                        }
                        Text(key.fingerprint).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        Text(key.publicKey).font(.caption2).foregroundColor(.secondary).lineLimit(2)
                    }
                    .contextMenu {
                        Button(action: { UIPasteboard.general.string = key.publicKey }) {
                            Label(lm.t("keys.copy.public"), systemImage: "doc.on.doc")
                        }
                        Button(action: { deleteKey(key) }) {
                            Label(lm.t("common.delete"), systemImage: "trash")
                        }
                    }
                }
                .onDelete { offsets in
                    for index in offsets { deleteKey(state.keys[index]) }
                }
                Button(action: { showGenerate = true }) {
                    Label(lm.t("keys.generate"), systemImage: "plus.circle")
                }
                Button(action: { showImport = true }) {
                    Label(lm.t("keys.import"), systemImage: "square.and.arrow.down")
                }
            }
            Section(header: Text(lm.t("identities.title"))) {
                ForEach(state.identities) { identity in
                    HStack {
                        Image(systemName: "person.crop.circle").foregroundColor(.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(identity.name)
                            Text("\(identity.username) · \(identity.authKind)")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .contextMenu {
                        Button(action: { deleteIdentity(identity) }) {
                            Label(lm.t("common.delete"), systemImage: "trash")
                        }
                    }
                }
                .onDelete { offsets in
                    for index in offsets { deleteIdentity(state.identities[index]) }
                }
                Button(action: { showIdentityAdd = true }) {
                    Label(lm.t("identities.add"), systemImage: "plus.circle")
                }
            }
        }
        .listStyle(InsetGroupedListStyle())
        .sheet(isPresented: $showGenerate) {
            NavigationView {
                Form {
                    TextField(lm.t("keys.name"), text: $generateName)
                    Section(footer: Text(lm.t("keys.generate.footer"))) {
                        Button(lm.t("keys.generate.do")) { generate() }
                    }
                }
                .navigationBarTitle(lm.t("keys.generate"), displayMode: .inline)
                .navigationBarItems(trailing: Button(lm.t("common.cancel")) { showGenerate = false })
            }
        }
        .sheet(isPresented: $showImport) {
            NavigationView {
                Form {
                    TextField(lm.t("keys.name"), text: $importName)
                    SecureField(lm.t("keys.passphrase"), text: $importPassphrase)
                    Section(header: Text(lm.t("keys.privatekey")),
                            footer: Text(lm.t("keys.import.footer"))) {
                        TextEditor(text: $importPEM).frame(minHeight: 160)
                            .font(.system(.caption, design: .monospaced))
                    }
                    Section {
                        Button(lm.t("keys.import.do")) { importKey() }
                            .disabled(importPEM.isEmpty)
                    }
                }
                .navigationBarTitle(lm.t("keys.import"), displayMode: .inline)
                .navigationBarItems(trailing: Button(lm.t("common.cancel")) { importPEM = ""; importPassphrase = ""; showImport = false })
            }
        }
        .sheet(isPresented: $showIdentityAdd) {
            NavigationView {
                Form {
                    TextField(lm.t("identities.name"), text: $identityName)
                    TextField(lm.t("host.username"), text: $identityUsername)
                        .autocapitalization(.none).disableAutocorrection(true)
                    Picker(lm.t("host.auth.kind"), selection: $identityAuthKind) {
                        Text(lm.t("host.auth.password")).tag("password")
                        Text(lm.t("host.auth.key")).tag("key")
                    }
                    if identityAuthKind == "password" {
                        SecureField(lm.t("hosts.password"), text: $identityPassword)
                    } else {
                        Picker(lm.t("keys.title"), selection: $identityKeyID) {
                            Text(lm.t("common.none")).tag(UUID?.none)
                            ForEach(state.keys) { key in
                                Text(key.name).tag(Optional(key.id))
                            }
                        }
                    }
                    Section {
                        Button(lm.t("common.save")) { saveIdentity() }
                            .disabled(identityName.isEmpty)
                    }
                }
                .navigationBarTitle(lm.t("identities.add"), displayMode: .inline)
                .navigationBarItems(trailing: Button(lm.t("common.cancel")) { identityPassword = ""; showIdentityAdd = false })
            }
        }
        .alert(isPresented: Binding(get: { alertText != nil },
                                     set: { if !$0 { alertText = nil } })) {
            Alert(title: Text(lm.t("common.error")), message: Text(alertText ?? ""),
                  dismissButton: .default(Text(lm.t("common.ok"))))
        }
    }

    private func generate() {
        let name = generateName.isEmpty ? "Ed25519" : generateName
        let generated = CredentialResolver.generateEd25519(comment: "freeshell")
        let profile = KeyProfile(name: name, kind: "ed25519",
                                 publicKey: generated.publicKeyLine,
                                 fingerprint: generated.fingerprint, createdAt: Date())
        guard KeychainStore.shared.set(generated.privateKeyPEM,
                                 for: KeychainStore.privateKeyAccount(keyID: profile.id))
        else {
            alertText = lm.t("settings.keychain.failed")
            return
        }
        state.keys.append(profile)
        state.save()
        generateName = ""
        showGenerate = false
    }

    private func importKey() {
        let pem = importPEM.trimmingCharacters(in: .whitespacesAndNewlines)
        let passphrase = importPassphrase.isEmpty ? nil : Data(importPassphrase.utf8)
        // 依次尝试 Ed25519 / RSA（OpenSSH 格式）/ ECDSA PEM，确定类型并验证可解析
        var kind: String?
        var publicKey = ""
        if let key = try? Curve25519.Signing.PrivateKey(sshEd25519: pem, decryptionKey: passphrase) {
            kind = "ed25519"
            var blob = Data()
            func sshString(_ data: Data) {
                var len = UInt32(data.count).bigEndian
                withUnsafeBytes(of: &len) { blob.append(contentsOf: $0) }
                blob.append(data)
            }
            sshString(Data("ssh-ed25519".utf8))
            sshString(key.publicKey.rawRepresentation)
            publicKey = "ssh-ed25519 \(blob.base64EncodedString())"
        } else if (try? Insecure.RSA.PrivateKey(sshRsa: pem, decryptionKey: passphrase)) != nil {
            kind = "rsa"
        } else if (try? P256.Signing.PrivateKey(pemRepresentation: pem)) != nil {
            kind = "ecdsa"
        }
        // ECDSA OpenSSH 格式：Citadel 暂不能用于认证，但可提取公钥先导入展示，
        // 认证时给出明确不支持提示（见 CredentialResolver）。
        if kind == nil,
           let line = PrivateKeyPublicExtractor.publicKeyLine(fromPrivateKeyText: pem),
           line.hasPrefix("ecdsa-") {
            kind = "ecdsa"
            publicKey = line
        }
        guard let kind else {
            alertText = lm.t("keys.import.invalid")
            return
        }
        if publicKey.isEmpty {
            publicKey = PrivateKeyPublicExtractor.publicKeyLine(
                fromPrivateKeyText: pem) ?? ""
        }
        let profile = KeyProfile(name: importName.isEmpty ? kind.uppercased() : importName,
                                 kind: kind, publicKey: publicKey,
                                 fingerprint: publicKey.isEmpty ? "" : CredentialResolver.fingerprint(ofPublicKeyLine: publicKey),
                                 createdAt: Date())
        guard KeychainStore.shared.set(pem, for: KeychainStore.privateKeyAccount(keyID: profile.id)),
              importPassphrase.isEmpty || KeychainStore.shared.set(
                  importPassphrase,
                  for: KeychainStore.keyPassphraseAccount(keyID: profile.id))
        else {
            alertText = lm.t("settings.keychain.failed")
            importPEM = ""; importPassphrase = ""
            return
        }
        state.keys.append(profile)
        state.save()
        importName = ""; importPEM = ""; importPassphrase = ""
        showImport = false
    }

    private func saveIdentity() {
        let identity = IdentityProfile(name: identityName, username: identityUsername,
                                       authKind: identityAuthKind, keyID: identityKeyID)
        if identityAuthKind == "password", !identityPassword.isEmpty,
           !KeychainStore.shared.set(identityPassword,
                                     for: KeychainStore.identityPasswordAccount(identityID: identity.id)) {
            alertText = lm.t("settings.keychain.failed")
            identityPassword = ""
            return
        }
        state.identities.append(identity)
        state.save()
        identityName = ""; identityPassword = ""; identityKeyID = nil
        showIdentityAdd = false
    }

    private func deleteKey(_ key: KeyProfile) {
        // 连同主机/身份引用一并清理（回退密码认证），不留悬空 keyID。
        state.deleteKey(id: key.id)
    }

    private func deleteIdentity(_ identity: IdentityProfile) {
        state.deleteIdentity(id: identity.id)
    }
}
