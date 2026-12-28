import SwiftUI
import FreeshellKit

/// 一键部署公钥：生成/选用 Ed25519 密钥，用现有密码登录幂等追加到
/// 服务器 ~/.ssh/authorized_keys，随后验证密钥登录。
/// 只引导、绝不自动修改 sshd 配置；成功后提示可考虑关闭密码登录。
struct DeployKeyView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    var host: HostProfile
    @Environment(\.presentationMode) private var presentationMode

    @State private var selectedKeyID: UUID?
    @State private var generateNew = false
    @State private var password = ""
    @State private var switchAuthAfter = true
    @State private var busy = false
    @State private var resultText: String?
    @State private var errorText: String?

    private var ed25519Keys: [KeyProfile] {
        state.keys.filter { $0.kind == "ed25519" && !$0.publicKey.isEmpty }
    }

    private var hasStoredPassword: Bool {
        if let identity = state.identity(id: host.identityID),
           KeychainStore.shared.string(for: KeychainStore.identityPasswordAccount(identityID: identity.id)) != nil {
            return true
        }
        return KeychainStore.shared.string(for: KeychainStore.passwordAccount(hostID: host.id)) != nil
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text(lm.t("deploykey.title")),
                        footer: Text(lm.t("deploykey.footer"))) {
                    Text("\(resolvedUsername)@\(host.hostname):\(host.port)")
                        .foregroundColor(.secondary)
                    if ed25519Keys.isEmpty {
                        Text(lm.t("deploykey.nokey")).font(.caption).foregroundColor(.secondary)
                    } else {
                        Picker(lm.t("deploykey.key"), selection: $selectedKeyID) {
                            ForEach(ed25519Keys) { key in
                                Text(key.name).tag(Optional(key.id))
                            }
                        }
                        .disabled(generateNew)
                    }
                    Toggle(lm.t("deploykey.generate"), isOn: $generateNew)
                    SecureField(hasStoredPassword ? lm.t("deploykey.password.stored")
                                                  : lm.t("hosts.password"),
                                text: $password)
                    Toggle(lm.t("deploykey.switchauth"), isOn: $switchAuthAfter)
                }
                Section {
                    Button(action: deploy) {
                        if busy {
                            HStack { ProgressView(); Text(lm.t("deploykey.working")) }
                        } else {
                            Text(lm.t("deploykey.do"))
                        }
                    }
                    .disabled(busy || (!hasStoredPassword && password.isEmpty)
                              || (!generateNew && selectedKeyID == nil))
                }
                if let resultText {
                    Section(header: Text(lm.t("common.done"))) {
                        Text(resultText).font(.callout)
                        Text(lm.t("deploykey.hint.disablepassword"))
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                if let errorText {
                    Section(header: Text(lm.t("common.error"))) {
                        Text(errorText).font(.callout).foregroundColor(.red)
                    }
                }
            }
            .navigationBarTitle(lm.t("deploykey.title"), displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.close")) {
                presentationMode.wrappedValue.dismiss()
            })
            .onAppear {
                if selectedKeyID == nil {
                    selectedKeyID = ed25519Keys.first?.id
                }
                if ed25519Keys.isEmpty {
                    generateNew = true
                }
            }
        }
    }

    private var resolvedUsername: String {
        if host.authKind == "identity", let identity = state.identity(id: host.identityID),
           !identity.username.isEmpty {
            return identity.username
        }
        return host.username.isEmpty ? "root" : host.username
    }

    private func storedPassword() -> String? {
        if host.authKind == "identity", let identity = state.identity(id: host.identityID) {
            return KeychainStore.shared.string(
                for: KeychainStore.identityPasswordAccount(identityID: identity.id))
        }
        return KeychainStore.shared.string(for: KeychainStore.passwordAccount(hostID: host.id))
    }

    private func deploy() {
        busy = true
        resultText = nil
        errorText = nil
        Task {
            do {
                let message = try await runDeploy()
                await MainActor.run {
                    busy = false
                    resultText = message
                }
            } catch {
                await MainActor.run {
                    busy = false
                    errorText = deployErrorText(error)
                }
            }
        }
    }

    private func deployErrorText(_ error: Error) -> String {
        if let fsError = error as? FreeshellError {
            switch fsError {
            case .hostKeyUnknown, .hostKeyChanged:
                return lm.t("deploykey.error.hostkey")
            default:
                return fsError.localizedDescription
            }
        }
        return error.localizedDescription
    }

    /// 返回成功文案。流程：备密钥 → 密码登录追加公钥（幂等）→ 密钥登录验证。
    private func runDeploy() async throws -> String {
        // 1) 备密钥：生成新 Ed25519 或选用已有。
        let key: KeyProfile
        if generateNew {
            let generated = CredentialResolver.generateEd25519(comment: "freeshell")
            let profile = KeyProfile(
                name: "Ed25519 \(host.name.isEmpty ? host.hostname : host.name)",
                kind: "ed25519", publicKey: generated.publicKeyLine,
                fingerprint: generated.fingerprint, createdAt: Date())
            KeychainStore.shared.set(generated.privateKeyPEM,
                                     for: KeychainStore.privateKeyAccount(keyID: profile.id))
            await MainActor.run {
                state.keys.append(profile)
                state.save()
                selectedKeyID = profile.id
                generateNew = false
            }
            key = profile
        } else {
            guard let selectedKeyID, let existing = state.key(id: selectedKeyID) else {
                throw FreeshellError.missingCredential(L10n.t("credential.key"))
            }
            key = existing
        }
        let publicKeyLine = key.publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard publicKeyLine.hasPrefix("ssh-ed25519 ") else {
            throw FreeshellError.unsupported(L10n.t("deploykey.error.noted25519"))
        }

        // 2) 密码登录，幂等追加 authorized_keys（不重复、权限 700/600）。
        let effectivePassword = password.isEmpty ? (storedPassword() ?? "") : password
        guard !effectivePassword.isEmpty else {
            throw FreeshellError.missingCredential(L10n.t("credential.password"))
        }
        var passwordHost = host
        passwordHost.authKind = "password"
        passwordHost.identityID = nil
        passwordHost.username = resolvedUsername
        let connection = try await SSHConnector.connect(
            host: passwordHost, state: state, passwordOverride: effectivePassword)
        let script = Self.deployScript(publicKeyLine: publicKeyLine)
        let output: String
        do {
            output = try await connection.exec(script)
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
        let alreadyPresent = output.contains("FREESHELL_KEY_ALREADY")
        guard alreadyPresent || output.contains("FREESHELL_KEY_DEPLOYED") else {
            throw FreeshellError.message(
                L10n.tf("deploykey.error.remote", String(output.prefix(200))))
        }

        // 3) 验证密钥登录确实可用。
        var keyHost = host
        keyHost.authKind = "key"
        keyHost.identityID = nil
        keyHost.keyID = key.id
        keyHost.username = resolvedUsername
        let verifyConnection = try await SSHConnector.connect(host: keyHost, state: state)
        let verifyOutput: String
        do {
            verifyOutput = try await verifyConnection.exec("echo FREESHELL_VERIFY_OK")
        } catch {
            await verifyConnection.close()
            throw error
        }
        await verifyConnection.close()
        guard verifyOutput.contains("FREESHELL_VERIFY_OK") else {
            throw FreeshellError.message(L10n.t("deploykey.error.verify"))
        }

        // 4) 可选：把主机认证切换为这把密钥。
        if switchAuthAfter {
            await MainActor.run {
                if let idx = state.hosts.firstIndex(where: { $0.id == host.id }) {
                    state.hosts[idx].authKind = "key"
                    state.hosts[idx].keyID = key.id
                    state.hosts[idx].identityID = nil
                    state.hosts[idx].username = resolvedUsername
                    state.save()
                }
            }
        }
        return L10n.t(alreadyPresent ? "deploykey.success.already" : "deploykey.success")
    }

    /// 幂等部署脚本：目录 700、文件 600、整行去重。公钥行不含单引号，可安全单引号包裹。
    static func deployScript(publicKeyLine: String) -> String {
        """
        umask 077; mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh" && \
        touch "$HOME/.ssh/authorized_keys" && chmod 600 "$HOME/.ssh/authorized_keys" && \
        if grep -qxF '\(publicKeyLine)' "$HOME/.ssh/authorized_keys"; then echo FREESHELL_KEY_ALREADY; \
        else echo '\(publicKeyLine)' >> "$HOME/.ssh/authorized_keys" && echo FREESHELL_KEY_DEPLOYED; fi
        """
    }
}
