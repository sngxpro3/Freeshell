import SwiftUI
import CryptoKit
import UserNotifications
import FreeshellKit

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @State private var showKeys = false
    @State private var exportPassword = ""
    @State private var includeSecrets = false
    @State private var shareURL: URL?
    @State private var showImportPicker = false
    @State private var importPassword = ""
    @State private var importMerge = true
    @State private var pendingImportData: Data?
    @State private var alertText: String?
    @State private var infoText: String?
    @State private var webDAVPassword = ""
    @State private var syncPassword = ""
    @State private var syncBusy = false
    @State private var newPIN = ""

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text(lm.t("settings.language"))) {
                    Picker(lm.t("settings.language"), selection: Binding(
                        get: { state.settings.language },
                        set: { value in
                            state.settings.language = value
                            state.save()
                            lm.language = value
                        })) {
                        Text(lm.t("settings.language.system")).tag("system")
                        Text("简体中文").tag("zh-Hans")
                        Text("English").tag("en")
                    }
                }
                Section(header: Text(lm.t("settings.security"))) {
                    Toggle(lm.t("settings.applock"), isOn: Binding(
                        get: { state.settings.appLockEnabled },
                        set: { state.settings.appLockEnabled = $0; state.save() }))
                    Toggle(lm.t("settings.biometrics"), isOn: Binding(
                        get: { state.settings.lockWithBiometrics },
                        set: { state.settings.lockWithBiometrics = $0; state.save() }))
                    HStack {
                        SecureField(lm.t("settings.pin.new"), text: $newPIN)
                            .keyboardType(.numberPad)
                        Button(lm.t("common.save")) {
                            if newPIN.count >= 4 {
                                let hash = SHA256.hash(data: Data(newPIN.utf8))
                                KeychainStore.shared.set(Data(hash).base64EncodedString(),
                                                         for: KeychainStore.pinHashAccount)
                                newPIN = ""
                                infoText = lm.t("settings.pin.saved")
                            }
                        }
                    }
                    Picker(lm.t("settings.clipboard"), selection: Binding(
                        get: { state.settings.clipboardAutoClearSeconds },
                        set: { state.settings.clipboardAutoClearSeconds = $0; state.save() })) {
                        Text(lm.t("common.off")).tag(0)
                        Text("30s").tag(30)
                        Text("60s").tag(60)
                        Text("300s").tag(300)
                    }
                }
                Section(header: Text(lm.t("settings.terminal"))) {
                    Picker(lm.t("settings.theme"), selection: Binding(
                        get: { state.settings.defaultThemeID },
                        set: { state.settings.defaultThemeID = $0; state.save() })) {
                        ForEach(TerminalTheme.all) { theme in
                            Text(lm.t(theme.nameKey)).tag(theme.id)
                        }
                    }
                    Stepper(value: Binding(
                        get: { state.settings.defaultFontSize },
                        set: { state.settings.defaultFontSize = $0; state.save() }),
                            in: 9...24, step: 1) {
                        Text(lm.tf("settings.fontsize", Int(state.settings.defaultFontSize)))
                    }
                    Toggle(lm.t("settings.keepawake"), isOn: Binding(
                        get: { state.settings.keepScreenAwake },
                        set: { state.settings.keepScreenAwake = $0; state.save() }))
                    Toggle(lm.t("settings.autoreconnect"), isOn: Binding(
                        get: { state.settings.autoReconnect },
                        set: { state.settings.autoReconnect = $0; state.save() }))
                    Stepper(value: Binding(
                        get: { state.settings.monitorIntervalSeconds },
                        set: { state.settings.monitorIntervalSeconds = $0; state.save() }),
                            in: 1...10, step: 1) {
                        Text(lm.tf("settings.monitor.interval", Int(state.settings.monitorIntervalSeconds)))
                    }
                    Toggle(lm.t("settings.collapsebanner"), isOn: Binding(
                        get: { state.settings.collapseLoginBanner },
                        set: { state.settings.collapseLoginBanner = $0; state.save() }))
                    Stepper(value: Binding(
                        get: { state.settings.terminalHorizontalPadding },
                        set: { state.settings.terminalHorizontalPadding = $0; state.save() }),
                            in: 0...16, step: 2) {
                        Text(lm.tf("settings.terminal.padding",
                                   Int(state.settings.terminalHorizontalPadding)))
                    }
                    NavigationLink(destination: KeyboardBarOrderView()
                                    .environmentObject(state).environmentObject(lm)) {
                        Label(lm.t("settings.keyboardbar.order"), systemImage: "keyboard")
                    }
                }
                Section(header: Text(lm.t("settings.connection")),
                        footer: Text(lm.t("settings.background.note"))) {
                    Toggle(lm.t("settings.liveactivity"), isOn: Binding(
                        get: { state.settings.liveActivityEnabled },
                        set: { state.settings.liveActivityEnabled = $0; state.save() }))
                    Toggle(lm.t("settings.disconnect.notify"), isOn: Binding(
                        get: { state.settings.disconnectNotifyEnabled },
                        set: { value in
                            state.settings.disconnectNotifyEnabled = value
                            state.save()
                            if value {
                                UNUserNotificationCenter.current()
                                    .requestAuthorization(options: [.alert, .sound]) { _, _ in }
                            }
                        }))
                }
                Section(header: Text(lm.t("keys.title"))) {
                    Button(action: { showKeys = true }) {
                        Label(lm.t("settings.keys.identities"), systemImage: "key")
                    }
                    NavigationLink(destination: KnownHostsView()
                                    .environmentObject(state).environmentObject(lm)) {
                        Label(lm.t("knownhosts.title"), systemImage: "checkmark.shield")
                    }
                }
                Section(header: Text(lm.t("settings.backup")),
                        footer: Text(lm.t("settings.backup.footer"))) {
                    SecureField(lm.t("settings.export.password"), text: $exportPassword)
                    Toggle(lm.t("settings.export.secrets"), isOn: $includeSecrets)
                    Button(lm.t("settings.export.do")) { exportConfig() }
                        .disabled(exportPassword.count < 8)
                    SecureField(lm.t("settings.import.password"), text: $importPassword)
                    Toggle(lm.t("settings.import.merge"), isOn: $importMerge)
                    Button(lm.t("settings.import.do")) { showImportPicker = true }
                        .disabled(importPassword.isEmpty)
                }
                Section(header: Text(lm.t("settings.sync")),
                        footer: Text(lm.t("settings.sync.footer"))) {
                    Picker(lm.t("settings.sync.kind"), selection: Binding(
                        get: { state.settings.syncKind },
                        set: { state.settings.syncKind = $0; state.save() })) {
                        Text(lm.t("common.off")).tag("none")
                        Text("WebDAV").tag("webdav")
                        Text("iCloud").tag("icloud")
                    }
                    if state.settings.syncKind == "webdav" {
                        TextField("https://example.com/dav", text: Binding(
                            get: { state.settings.webDAVURL },
                            set: { state.settings.webDAVURL = $0; state.save() }))
                            .autocapitalization(.none).disableAutocorrection(true)
                            .keyboardType(.URL)
                        TextField(lm.t("host.username"), text: Binding(
                            get: { state.settings.webDAVUsername },
                            set: { state.settings.webDAVUsername = $0; state.save() }))
                            .autocapitalization(.none).disableAutocorrection(true)
                        SecureField(lm.t("hosts.password"), text: $webDAVPassword)
                    }
                    if state.settings.syncKind != "none" {
                        SecureField(lm.t("settings.sync.password"), text: $syncPassword)
                        HStack {
                            Button(lm.t("settings.sync.upload")) { syncUpload() }
                            Spacer()
                            Button(lm.t("settings.sync.download")) { syncDownload() }
                            if syncBusy { ProgressView() }
                        }
                        .disabled(syncPassword.count < 8 || syncBusy)
                    }
                }
                Section(header: Text(lm.t("settings.about"))) {
                    HStack {
                        Text(lm.t("settings.version"))
                        Spacer()
                        Text(appVersionText).foregroundColor(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Button(lm.t("settings.altstore.export")) { exportAltStore() }
                        Text(lm.t("settings.altstore.export.note"))
                            .font(.caption).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    NavigationLink(destination: LicensesView().environmentObject(lm)) {
                        Text(lm.t("settings.licenses"))
                    }
                    Text(lm.t("settings.privacy.note"))
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .navigationBarTitle(lm.t("settings.title"))
            .sheet(isPresented: $showKeys) {
                NavigationView {
                    KeysView()
                        .environmentObject(state).environmentObject(lm)
                        .navigationBarTitle(lm.t("settings.keys.identities"), displayMode: .inline)
                        .navigationBarItems(trailing: Button(lm.t("common.close")) { showKeys = false })
                }
            }
            .sheet(item: $shareURL) { url in ShareSheet(items: [url]) }
            .sheet(isPresented: $showImportPicker) {
                DocumentPicker { url in
                    showImportPicker = false
                    if let data = try? Data(contentsOf: url) {
                        pendingImportData = data
                        doImport(data: data)
                    }
                }
            }
            .alert(isPresented: Binding(get: { alertText != nil || infoText != nil },
                                         set: { if !$0 { alertText = nil; infoText = nil } })) {
                Alert(title: Text(alertText != nil ? lm.t("common.error") : lm.t("common.done")),
                      message: Text(alertText ?? infoText ?? ""),
                      dismissButton: .default(Text(lm.t("common.ok"))))
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func exportConfig() {
        do {
            let data = try ExportImport.encryptedExport(state: state, password: exportPassword,
                                                        includeSecrets: includeSecrets)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("freeshell-backup.bin")
            try data.write(to: url)
            shareURL = url
        } catch {
            alertText = error.localizedDescription
        }
    }

    private func doImport(data: Data) {
        do {
            try ExportImport.importEncrypted(data: data, password: importPassword,
                                             state: state, merge: importMerge)
            infoText = lm.t("settings.import.done")
        } catch {
            alertText = error.localizedDescription
        }
    }

    private func syncUpload() {
        if !webDAVPassword.isEmpty {
            KeychainStore.shared.set(webDAVPassword, for: KeychainStore.webDAVPasswordAccount)
            webDAVPassword = ""
        }
        syncBusy = true
        Task {
            do {
                if state.settings.syncKind == "webdav" {
                    try await SyncService.webDAVUpload(state: state, password: syncPassword)
                } else {
                    try SyncService.iCloudUpload(state: state, password: syncPassword)
                }
                await MainActor.run { syncBusy = false; infoText = lm.t("settings.sync.upload.done") }
            } catch {
                await MainActor.run { syncBusy = false; alertText = error.localizedDescription }
            }
        }
    }

    private func syncDownload() {
        if !webDAVPassword.isEmpty {
            KeychainStore.shared.set(webDAVPassword, for: KeychainStore.webDAVPasswordAccount)
            webDAVPassword = ""
        }
        syncBusy = true
        Task {
            do {
                if state.settings.syncKind == "webdav" {
                    try await SyncService.webDAVDownload(state: state, password: syncPassword, merge: true)
                } else {
                    try SyncService.iCloudDownload(state: state, password: syncPassword, merge: true)
                }
                await MainActor.run { syncBusy = false; infoText = lm.t("settings.sync.download.done") }
            } catch {
                await MainActor.run { syncBusy = false; alertText = error.localizedDescription }
            }
        }
    }

    private var appVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }

    private func exportAltStore() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.2"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        // size 在 App 内无法得知，省略该字段（仓库 altstore-source.json 带真实大小）。
        let source = AltStoreSource.freeshell(
            version: version, buildVersion: build,
            downloadURL: "https://github.com/sngxpro3/Freeshell/releases/download/v\(version)/Freeshell.ipa",
            iconURL: "https://raw.githubusercontent.com/sngxpro3/Freeshell/main/docs/icon.png",
            website: "https://github.com/sngxpro3/Freeshell")
        if let data = try? source.jsonData() {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("altstore-source.json")
            try? data.write(to: url)
            shareURL = url
        }
    }
}

struct KnownHostsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    var body: some View {
        List {
            ForEach(state.knownHosts, id: \.hostKey) { known in
                VStack(alignment: .leading, spacing: 3) {
                    Text(known.hostKey)
                    Text(known.fingerprint).font(.caption2).foregroundColor(.secondary)
                }
            }
            .onDelete { offsets in
                state.knownHosts.remove(atOffsets: offsets)
                state.save()
            }
        }
        .listStyle(InsetGroupedListStyle())
        .navigationBarTitle(lm.t("knownhosts.title"), displayMode: .inline)
    }
}

struct LicensesView: View {
    @EnvironmentObject var lm: LanguageManager
    var body: some View {
        List {
            Section(header: Text(lm.t("settings.licenses"))) {
                licenseRow("Citadel 0.9.2", "MIT License · © 2022 Orlandos")
                licenseRow("SwiftTerm 1.21.0", "MIT License · © Miguel de Icaza")
                licenseRow("SwiftNIO / swift-nio-ssh", "Apache License 2.0 · Apple / SwiftNIO contributors")
                licenseRow("swift-crypto", "Apache License 2.0 · Apple")
                licenseRow("BigInt", "MIT License · Károly Lőrentey")
                licenseRow("swift-log", "Apache License 2.0 · Apple")
            }
            Section(footer: Text(lm.t("settings.licenses.footer"))) {
                Text(lm.t("settings.licenses.note")).font(.caption)
            }
        }
        .listStyle(InsetGroupedListStyle())
        .navigationBarTitle(lm.t("settings.licenses"), displayMode: .inline)
    }
    private func licenseRow(_ name: String, _ license: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
            Text(license).font(.caption).foregroundColor(.secondary)
        }
    }
}


/// 键盘条核心键顺序编辑：拖动排序，保存到设置；可一键恢复默认。
struct KeyboardBarOrderView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @State private var order: [String] = []

    var body: some View {
        List {
            Section(footer: Text(lm.t("settings.keyboardbar.order.footer"))) {
                ForEach(order, id: \.self) { id in
                    HStack {
                        Image(systemName: "line.3.horizontal").foregroundColor(.secondary)
                        Text(KeyboardBarLayout.label(for: id))
                            .font(.system(.body, design: .monospaced))
                    }
                }
                .onMove { indices, newOffset in
                    order.move(fromOffsets: indices, toOffset: newOffset)
                    state.settings.keyboardBarOrder = order
                    state.save()
                }
            }
            Section {
                Button(lm.t("settings.keyboardbar.order.reset")) {
                    order = KeyboardBarLayout.defaultCoreOrder
                    state.settings.keyboardBarOrder = []
                    state.save()
                }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationBarTitle(lm.t("settings.keyboardbar.order"), displayMode: .inline)
        .onAppear {
            order = KeyboardBarLayout.coreOrder(saved: state.settings.keyboardBarOrder)
        }
    }
}
