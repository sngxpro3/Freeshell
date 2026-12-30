import SwiftUI
import LocalAuthentication
import UniformTypeIdentifiers
import UserNotifications
import FreeshellKit

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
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
    @State private var currentPIN = ""
    @State private var confirmPIN = ""
    @State private var notifyPermission: Notify.Permission = .unknown
    @State private var showSyncForceConfirm = false
    @State private var showThemePicker = false
    @State private var showFontPicker = false
    @State private var showQRShare = false
    @State private var showQRScan = false
    @State private var qrHostID: UUID?
    @State private var pendingBundle: ExportBundle?
    @State private var pendingConflicts: [SyncConflict] = []
    @State private var conflictResolutions: [String: Bool] = [:]
    @State private var updateInfo: UpdateChecker.ReleaseInfo?
    @State private var checkingUpdate = false
    @State private var showClearRestoreConfirm = false
    @State private var widgetCheckTick = 0

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 12) {
                        FSIconTile(systemName: "terminal.fill", tint: .accentColor, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Freeshell").font(.headline)
                            Text(lm.t("ui.settings.hero.subtitle"))
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            FSPillBadge(text: appVersionText)
                            Text(lm.tf("ui.settings.hosts.count", state.hosts.count))
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section(header: FSSectionHeader(title: lm.t("settings.language"),
                                                icon: "globe", tint: .blue)) {
                    Picker(lm.t("settings.language"), selection: Binding(
                        get: { state.settings.language },
                        set: { value in
                            state.settings.language = value
                            state.save()
                            lm.language = value
                            SharedSettings.setLanguage(value)
                        })) {
                        Text(lm.t("settings.language.system")).tag("system")
                        Text("简体中文").tag("zh-Hans")
                        Text("繁體中文").tag("zh-Hant")
                        Text("English").tag("en")
                    }
                }
                Section(header: FSSectionHeader(title: lm.t("settings.security"), icon: "lock.shield", tint: .green)) {
                    Toggle(lm.t("settings.applock"), isOn: Binding(
                        get: { state.settings.appLockEnabled },
                        set: { setAppLock($0) }))
                    Toggle(lm.t("settings.biometrics"), isOn: Binding(
                        get: { state.settings.lockWithBiometrics },
                        set: { value in
                            // 关生物识别且无 PIN 时应用锁将无路可解，拒绝。
                            if !value, state.settings.appLockEnabled,
                               !PinVerifier.isSet {
                                alertText = lm.t("settings.applock.needAuth")
                                return
                            }
                            state.settings.lockWithBiometrics = value
                            state.save()
                        }))
                    if PinVerifier.isSet {
                        SecureField(lm.t("settings.pin.current"), text: $currentPIN)
                            .keyboardType(.numberPad)
                    }
                    HStack {
                        SecureField(lm.t("settings.pin.new"), text: $newPIN)
                            .keyboardType(.numberPad)
                        Button(lm.t("common.save")) { savePIN() }
                    }
                    SecureField(lm.t("settings.pin.confirm"), text: $confirmPIN)
                        .keyboardType(.numberPad)
                    if let saveError = state.lastSaveError {
                        Text(saveError).font(.caption).foregroundColor(.red)
                    }
                    if state.recoveredFromCorruption {
                        Text(lm.t("settings.data.recovered"))
                            .font(.caption).foregroundColor(.orange)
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
                Section(header: FSSectionHeader(title: lm.t("settings.terminal"), icon: "terminal", tint: .accentColor)) {
                    Picker(lm.t("settings.theme"), selection: Binding(
                        get: { state.settings.defaultThemeID },
                        set: { state.settings.defaultThemeID = $0; state.save() })) {
                        ForEach(TerminalTheme.all(custom: state.settings.customThemes)) { theme in
                            Text(theme.label(lm)).tag(theme.id)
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
                    Text(lm.tf("settings.monitor.interval.note",
                               Int(MonitorTiming.effectiveInterval(
                                   base: state.settings.monitorIntervalSeconds,
                                   fullMode: true,
                                   powerSaving: state.settings.powerSavingEnabled)),
                               Int(MonitorTiming.effectiveInterval(
                                   base: state.settings.monitorIntervalSeconds,
                                   fullMode: false,
                                   powerSaving: state.settings.powerSavingEnabled))))
                        .font(.caption).foregroundColor(.secondary)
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
                    Picker(lm.t("settings.cursor.shape"), selection: Binding(
                        get: { state.settings.cursorShape },
                        set: { state.settings.cursorShape = $0; state.save() })) {
                        Text(lm.t("settings.cursor.block")).tag("block")
                        Text(lm.t("settings.cursor.bar")).tag("bar")
                        Text(lm.t("settings.cursor.underline")).tag("underline")
                    }
                    Toggle(lm.t("settings.cursor.blink"), isOn: Binding(
                        get: { state.settings.cursorBlink },
                        set: { state.settings.cursorBlink = $0; state.save() }))
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(lm.t("settings.font.import"))
                            Text(state.settings.fontName.isEmpty
                                 ? lm.t("settings.font.system")
                                 : state.settings.fontName)
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        if !state.settings.fontName.isEmpty {
                            Button(lm.t("settings.font.reset")) {
                                state.settings.fontName = ""
                                state.save()
                            }
                            .font(.caption)
                        }
                        Button(lm.t("settings.import.do")) { showFontPicker = true }
                    }
                    Button(action: { showThemePicker = true }) {
                        Label(lm.t("settings.theme.import"), systemImage: "paintpalette")
                    }
                    if !state.settings.customThemes.isEmpty {
                        ForEach(state.settings.customThemes) { theme in
                            HStack {
                                Text(theme.name).lineLimit(1)
                                Spacer()
                                Button(action: { deleteCustomTheme(theme) }) {
                                    Image(systemName: "trash").foregroundColor(.red)
                                }
                            }
                        }
                    }
                    Toggle(lm.t("settings.predictive.echo"), isOn: Binding(
                        get: { state.settings.predictiveEchoEnabled },
                        set: { state.settings.predictiveEchoEnabled = $0; state.save() }))
                    Text(lm.t("settings.predictive.echo.note"))
                        .font(.caption).foregroundColor(.secondary)
                    Toggle(lm.t("settings.latency.hud"), isOn: Binding(
                        get: { state.settings.latencyHUDEnabled },
                        set: { state.settings.latencyHUDEnabled = $0; state.save() }))
                    Toggle(lm.t("settings.command.notify"), isOn: Binding(
                        get: { state.settings.commandNotifyEnabled },
                        set: { value in
                            state.settings.commandNotifyEnabled = value
                            state.save()
                            if value {
                                Notify.requestAuthorization { granted in
                                    notifyPermission = granted ? .authorized : .denied
                                    if !granted {
                                        alertText = lm.t("notify.permission.denied")
                                    }
                                }
                            }
                        }))
                    Toggle(lm.t("settings.paste.protection"), isOn: Binding(
                        get: { state.settings.pasteProtectionEnabled },
                        set: { state.settings.pasteProtectionEnabled = $0; state.save() }))
                    Text(lm.t("settings.paste.protection.note"))
                        .font(.caption).foregroundColor(.secondary)
                    Toggle(lm.t("settings.paste.bracketed"), isOn: Binding(
                        get: { state.settings.bracketedPasteEnabled },
                        set: { state.settings.bracketedPasteEnabled = $0; state.save() }))
                    Text(lm.t("settings.paste.bracketed.note"))
                        .font(.caption).foregroundColor(.secondary)
                    Toggle(lm.t("settings.osc52.write"), isOn: Binding(
                        get: { state.settings.osc52WriteEnabled },
                        set: { state.settings.osc52WriteEnabled = $0; state.save() }))
                    Text(lm.t("settings.osc52.write.note"))
                        .font(.caption).foregroundColor(.secondary)
                    Toggle(lm.t("settings.osc52.read"), isOn: Binding(
                        get: { state.settings.osc52ReadEnabled },
                        set: { state.settings.osc52ReadEnabled = $0; state.save() }))
                    Text(lm.t("settings.osc52.read.note"))
                        .font(.caption).foregroundColor(.secondary)
                    Stepper(value: Binding(
                        get: { state.settings.sftpEditLimitMB },
                        set: { state.settings.sftpEditLimitMB =
                            SFTPTransferPolicy.clampedEditLimitMB($0); state.save() }),
                            in: SFTPTransferPolicy.editLimitMinMB...SFTPTransferPolicy.editLimitMaxMB,
                            step: 1) {
                        Text(lm.tf("settings.sftp.edit.limit",
                                   state.settings.sftpEditLimitMB))
                    }
                    Text(lm.t("settings.sftp.edit.limit.note"))
                        .font(.caption).foregroundColor(.secondary)
                    Toggle(lm.t("settings.inline.images"), isOn: Binding(
                        get: { state.settings.inlineImagesEnabled },
                        set: { state.settings.inlineImagesEnabled = $0; state.save() }))
                    Text(lm.t("settings.inline.images.note"))
                        .font(.caption).foregroundColor(.secondary)
                }
                Section(header: FSSectionHeader(title: lm.t("settings.connection"),
                                                icon: "antenna.radiowaves.left.and.right",
                                                tint: Color(red: 0.0, green: 0.58, blue: 0.55)),
                        footer: Text(lm.t("settings.background.note"))) {
                    Toggle(lm.t("settings.liveactivity"), isOn: Binding(
                        get: { state.settings.liveActivityEnabled },
                        set: { state.settings.liveActivityEnabled = $0; state.save() }))
                    Toggle(lm.t("settings.hosts.recentfirst"), isOn: Binding(
                        get: { state.settings.hostsRecentFirst },
                        set: { state.settings.hostsRecentFirst = $0; state.save() }))
                    Toggle(lm.t("settings.powersaving"), isOn: Binding(
                        get: { state.settings.powerSavingEnabled },
                        set: { state.settings.powerSavingEnabled = $0; state.save() }))
                    Toggle(lm.t("settings.monitor.alerts"), isOn: Binding(
                        get: { state.settings.monitorAlertsEnabled },
                        set: { state.settings.monitorAlertsEnabled = $0; state.save() }))
                    if state.settings.monitorAlertsEnabled {
                        Stepper(value: Binding(
                            get: { state.settings.monitorCPUAlertPercent },
                            set: { state.settings.monitorCPUAlertPercent = $0; state.save() }),
                                in: 50...100, step: 5) {
                            Text(lm.tf("settings.monitor.alert.cpu",
                                       Int(state.settings.monitorCPUAlertPercent)))
                        }
                        Stepper(value: Binding(
                            get: { state.settings.monitorMemoryAlertPercent },
                            set: { state.settings.monitorMemoryAlertPercent = $0; state.save() }),
                                in: 50...100, step: 5) {
                            Text(lm.tf("settings.monitor.alert.memory",
                                       Int(state.settings.monitorMemoryAlertPercent)))
                        }
                        Stepper(value: Binding(
                            get: { state.settings.monitorDiskAlertPercent },
                            set: { state.settings.monitorDiskAlertPercent = $0; state.save() }),
                                in: 50...100, step: 5) {
                            Text(lm.tf("settings.monitor.alert.disk",
                                       Int(state.settings.monitorDiskAlertPercent)))
                        }
                        Stepper(value: Binding(
                            get: { state.settings.monitorAlertCooldownMinutes },
                            set: { state.settings.monitorAlertCooldownMinutes = $0; state.save() }),
                                in: 1...120, step: 5) {
                            Text(lm.tf("settings.monitor.alert.cooldown",
                                       Int(state.settings.monitorAlertCooldownMinutes)))
                        }
                    }
                    HStack {
                        Text(lm.t("notify.permission.status"))
                        Spacer()
                        Text(lm.t(notifyPermissionTextKey))
                            .foregroundColor(.secondary)
                    }
                    Toggle(lm.t("settings.disconnect.notify"), isOn: Binding(
                        get: { state.settings.disconnectNotifyEnabled },
                        set: { value in
                            state.settings.disconnectNotifyEnabled = value
                            state.save()
                            if value {
                                Notify.requestAuthorization { granted in
                                    notifyPermission = granted ? .authorized : .denied
                                    if !granted {
                                        alertText = lm.t("notify.permission.denied")
                                    }
                                }
                            }
                        }))
                }
                Section(header: FSSectionHeader(title: lm.t("settings.widget.title"),
                                                icon: "square.grid.2x2.fill",
                                                tint: .orange)) {
                    // 小组件自检：App Group 可用性/当前组/快照时间与主机数。
                    // widgetCheckTick 仅用于手动重新检测后刷新本区。
                    HStack {
                        Text(lm.t("settings.widget.group.status"))
                        Spacer()
                        Text(lm.t(widgetGroupAvailable
                                  ? "settings.widget.group.available"
                                  : "settings.widget.group.unavailable"))
                            .foregroundColor(widgetGroupAvailable ? .green : .red)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text(lm.t("settings.widget.group.current"))
                        Spacer()
                        Text(widgetGroupID ?? lm.t("settings.widget.group.none"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text(lm.t("settings.widget.snapshot.updated"))
                        Spacer()
                        Text(widgetSnapshotUpdatedText)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text(lm.t("settings.widget.title"))
                        Spacer()
                        Text(lm.tf("settings.widget.snapshot.hosts",
                                   widgetSnapshotHostCount))
                            .foregroundColor(.secondary)
                    }
                    Button(lm.t("settings.widget.refresh")) {
                        AppGroupResolver.resolve(forceRefresh: true)
                        widgetCheckTick += 1
                    }
                    if !widgetGroupAvailable {
                        Text(lm.t("settings.widget.help"))
                            .font(.caption).foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section(header: FSSectionHeader(title: lm.t("settings.restore.title"),
                                                icon: "clock.arrow.circlepath",
                                                tint: .purple),
                        footer: Text(lm.t("settings.restore.note"))) {
                    Toggle(lm.t("settings.restore.enabled"), isOn: Binding(
                        get: { state.settings.sessionRestoreEnabled },
                        set: { enabled in
                            state.settings.sessionRestoreEnabled = enabled
                            state.save()
                            if enabled {
                                sessions.resumeRestoreSaving(state: state)
                            } else {
                                // 关闭即清除已保存快照，不留回滚文本。
                                sessions.clearRestoreData()
                            }
                        }))
                    Button(action: { showClearRestoreConfirm = true }) {
                        Label(lm.t("settings.restore.clear"),
                              systemImage: "trash")
                            .foregroundColor(.red)
                    }
                    Text(lm.tf("settings.restore.saved",
                               sessions.sessions.count))
                        .font(.caption).foregroundColor(.secondary)
                }
                Section(header: FSSectionHeader(title: lm.t("settings.shortcuts.title"),
                                                icon: "keyboard", tint: .gray),
                        footer: Text(lm.t("settings.shortcuts.note"))) {
                    ForEach(shortcutRows, id: \.0) { row in
                        HStack {
                            Text(row.0)
                                .font(.system(.caption, design: .monospaced))
                                .frame(width: 92, alignment: .leading)
                            Text(lm.t(row.1)).font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                        }
                    }
                    if WindowIntentStore.supportsMultipleWindows {
                        Button(action: { WindowIntentStore.open(.hosts) }) {
                            Label(lm.t("window.open.new"),
                                  systemImage: "plus.rectangle.on.rectangle")
                        }
                    }
                }
                Section(header: FSSectionHeader(title: lm.t("keys.title"), icon: "key.fill", tint: .orange)) {
                    Button(action: { showKeys = true }) {
                        Label(lm.t("settings.keys.identities"), systemImage: "key")
                    }
                    NavigationLink(destination: KnownHostsView()
                                    .environmentObject(state).environmentObject(lm)) {
                        Label(lm.t("knownhosts.title"), systemImage: "checkmark.shield")
                    }
                }
                Section(header: FSSectionHeader(title: lm.t("settings.backup"),
                                                icon: "archivebox.fill", tint: .purple),
                        footer: Text(lm.t("settings.backup.footer"))) {
                    Text(lm.t("settings.export.scope"))
                        .font(.caption).foregroundColor(.secondary)
                    SecureField(lm.t("settings.export.password"), text: $exportPassword)
                    Toggle(lm.t("settings.export.secrets"), isOn: $includeSecrets)
                    Button(lm.t("settings.export.do")) { exportConfig() }
                        .disabled(exportPassword.count < 8)
                    SecureField(lm.t("settings.import.password"), text: $importPassword)
                    Toggle(lm.t("settings.import.merge"), isOn: $importMerge)
                    Button(lm.t("settings.import.do")) { showImportPicker = true }
                        .disabled(importPassword.isEmpty)
                    if !state.hosts.isEmpty {
                        Picker(lm.t("qr.share.host"), selection: $qrHostID) {
                            Text(lm.t("common.none")).tag(UUID?.none)
                            ForEach(state.hosts) { host in
                                Text(host.name.isEmpty ? host.hostname : host.name)
                                    .tag(Optional(host.id))
                            }
                        }
                        Button(action: { showQRShare = true }) {
                            Label(lm.t("qr.share"), systemImage: "qrcode")
                        }
                        .disabled(qrHostID == nil)
                    }
                    Button(action: { showQRScan = true }) {
                        Label(lm.t("qr.scan"), systemImage: "qrcode.viewfinder")
                    }
                    Text(lm.t("qr.note"))
                        .font(.caption).foregroundColor(.secondary)
                    if !state.configHistory.isEmpty {
                        NavigationLink(destination: ConfigHistoryView()
                                        .environmentObject(state).environmentObject(lm)) {
                            Label(lm.t("sync.history"), systemImage: "clock.arrow.circlepath")
                        }
                    }
                }
                Section(header: FSSectionHeader(title: lm.t("settings.sync"),
                                                icon: "arrow.triangle.2.circlepath", tint: .blue),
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
                Section(header: FSSectionHeader(title: lm.t("settings.dependency.title"), icon: "puzzlepiece.fill", tint: .gray)) {
                ForEach(["settings.dependency.2fa", "settings.dependency.remote",
                         "settings.dependency.agent", "settings.dependency.mosh"],
                        id: \.self) { key in
                    HStack(alignment: .top) {
                        Image(systemName: "nosign").foregroundColor(.secondary)
                        Text(lm.t(key)).font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            Section(header: FSSectionHeader(title: lm.t("settings.about"), icon: "info.circle.fill", tint: .accentColor)) {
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
                    HStack {
                        Button(lm.t("update.check")) { checkUpdate() }
                            .disabled(checkingUpdate)
                        if checkingUpdate { ProgressView() }
                        Spacer()
                        if let updateInfo {
                            Link(lm.tf("update.available.body", updateInfo.version),
                                 destination: updateInfo.pageURL)
                                .font(.caption)
                        }
                    }
                    Toggle(lm.t("update.auto"), isOn: Binding(
                        get: { state.settings.autoCheckUpdatesEnabled },
                        set: { state.settings.autoCheckUpdatesEnabled = $0; state.save() }))
                    HStack {
                        Text(lm.t("signing.expiry"))
                        Spacer()
                        Text(signingExpiryText).foregroundColor(.secondary)
                    }
                    Picker(lm.t("signing.validity"), selection: Binding(
                        get: { state.settings.signingValidityDays },
                        set: { state.settings.signingValidityDays = $0; state.save() })) {
                        Text(lm.tf("signing.validity.days", 7)).tag(7)
                        Text(lm.tf("signing.validity.days", 365)).tag(365)
                    }
                    Toggle(lm.t("signing.notify"), isOn: Binding(
                        get: { state.settings.signingNotifyEnabled },
                        set: { state.settings.signingNotifyEnabled = $0; state.save() }))
                    Button(action: exportDiagnostics) {
                        Label(lm.t("diagnostics.export"), systemImage: "stethoscope")
                    }
                    NavigationLink(destination: LicensesView().environmentObject(lm)) {
                        Text(lm.t("settings.licenses"))
                    }
                    Text(lm.t("settings.privacy.note"))
                        .font(.caption).foregroundColor(.secondary)
                }
                AboutChannelSection()
                    .environmentObject(lm)
            }
            .fsContentWidth(820)
            .background(FSDesign.pageBackground.edgesIgnoringSafeArea(.all))
            .navigationBarTitle(lm.t("settings.title"))
            .sheet(isPresented: $showKeys) {
                NavigationView {
                    KeysView()
                        .environmentObject(state).environmentObject(lm)
                        .navigationBarTitle(lm.t("settings.keys.identities"), displayMode: .inline)
                        .navigationBarItems(trailing: Button(lm.t("common.close")) { showKeys = false })
                }
            }
            .sheet(item: $shareURL, onDismiss: {
                if let shareURL { try? FileManager.default.removeItem(at: shareURL) }
                shareURL = nil
            }) { url in ShareSheet(items: [url]) }
            .sheet(isPresented: $showThemePicker) {
                DocumentPicker(contentTypes: [.text, .json, .data]) { url in
                    showThemePicker = false
                    importTheme(from: url)
                }
            }
            .sheet(isPresented: $showFontPicker) {
                DocumentPicker(contentTypes: [.font]) { url in
                    showFontPicker = false
                    if let name = FontImporter.importFont(from: url) {
                        state.settings.fontName = name
                        state.save()
                        infoText = lm.tf("settings.font.imported", name)
                    } else {
                        alertText = lm.t("settings.font.import.failed")
                    }
                }
            }
            .sheet(isPresented: $showQRShare) {
                qrShareSheet
            }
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
            .sheet(isPresented: Binding(get: { pendingBundle != nil },
                                         set: { if !$0 { pendingBundle = nil } })) {
                conflictSheet
            }
            .sheet(isPresented: $showImportPicker) {
                DocumentPicker(contentTypes: [.data]) { url in
                    showImportPicker = false
                    if let data = try? Data(contentsOf: url) {
                        doImport(data: data)
                    } else {
                        alertText = lm.t("error.import.invalid")
                        importPassword = ""
                    }
                }
            }
            .alert(isPresented: $showClearRestoreConfirm) {
                Alert(title: Text(lm.t("settings.restore.clear.title")),
                      message: Text(lm.t("settings.restore.clear.message")),
                      primaryButton: .destructive(Text(lm.t("common.delete"))) {
                          sessions.clearRestoreData()
                          infoText = lm.t("settings.restore.cleared")
                      },
                      secondaryButton: .cancel(Text(lm.t("common.cancel"))))
            }
            .alert(isPresented: $showSyncForceConfirm) {
                Alert(title: Text(lm.t("sync.conflict.remoteChanged.title")),
                      message: Text(lm.t("sync.conflict.remoteChanged.message")),
                      primaryButton: .destructive(Text(lm.t("sync.conflict.forceUpload"))) {
                          syncUpload(force: true)
                      },
                      secondaryButton: .cancel(Text(lm.t("common.cancel"))) {
                          syncPassword = ""
                      })
            }
            .alert(isPresented: Binding(get: { alertText != nil || infoText != nil },
                                         set: { if !$0 { alertText = nil; infoText = nil } })) {
                Alert(title: Text(alertText != nil ? lm.t("common.error") : lm.t("common.done")),
                      message: Text(alertText ?? infoText ?? ""),
                      dismissButton: .default(Text(lm.t("common.ok"))))
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            Notify.permissionStatus { notifyPermission = $0 }
        }
        .onDisappear {
            // 离开设置页清掉全部密码类 State，不长期驻留内存。
            exportPassword = ""; importPassword = ""
            webDAVPassword = ""; syncPassword = ""
            newPIN = ""; currentPIN = ""; confirmPIN = ""
            pendingImportData = nil
        }
    }


    // MARK: - 小组件自检

    private var widgetGroupAvailable: Bool {
        _ = widgetCheckTick
        return AppGroupResolver.isAppGroupAvailable
    }

    private var widgetGroupID: String? {
        _ = widgetCheckTick
        return AppGroupResolver.selectedGroupID
    }

    private var widgetSnapshot: WidgetSnapshot? {
        _ = widgetCheckTick
        return WidgetSnapshotStore().load()
    }

    private var widgetSnapshotHostCount: Int {
        widgetSnapshot?.hosts.count ?? 0
    }

    private var widgetSnapshotUpdatedText: String {
        guard let generatedAt = widgetSnapshot?.generatedAt else {
            return lm.t("settings.widget.snapshot.never")
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: generatedAt)
    }

    private var notifyPermissionTextKey: String {
        switch notifyPermission {
        case .authorized, .provisional, .ephemeral:
            return "notify.permission.authorized"
        case .denied: return "notify.permission.denied.short"
        case .notDetermined: return "notify.permission.notDetermined"
        case .unknown: return "notify.permission.unknown"
        }
    }

    /// 应用锁开启校验：必须已有 PIN，或生物识别可用且已开启，
    /// 否则锁屏无路可解（旧实现可开锁后被生物识别不可用直接放行）。
    private func setAppLock(_ enabled: Bool) {
        if enabled {
            var error: NSError?
            let biometricOK = state.settings.lockWithBiometrics
                && LAContext().canEvaluatePolicy(
                    .deviceOwnerAuthentication, error: &error)
            guard PinVerifier.isSet || biometricOK else {
                alertText = lm.t("settings.applock.needAuth")
                return
            }
        } else if PinVerifier.isSet {
            // 关闭应用锁需先验当前 PIN（防借用手机者直接关锁）。
            guard verifyCurrentPIN() else { return }
        }
        state.settings.appLockEnabled = enabled
        state.save()
    }

    private func verifyCurrentPIN() -> Bool {
        switch PinVerifier.verify(currentPIN) {
        case .success:
            currentPIN = ""
            return true
        case .locked(let until):
            currentPIN = ""
            alertText = lm.tf("settings.pin.locked",
                              max(1, Int(until.timeIntervalSinceNow.rounded(.up))))
            return false
        case .wrong, .notSet:
            currentPIN = ""
            alertText = lm.t("lock.pin.wrong")
            return false
        }
    }

    private func savePIN() {
        defer { newPIN = ""; confirmPIN = "" }
        guard newPIN.count >= 4, newPIN.allSatisfy({ $0.isNumber }) else {
            alertText = lm.t("settings.pin.invalid")
            return
        }
        guard newPIN == confirmPIN else {
            alertText = lm.t("settings.pin.mismatch")
            return
        }
        if PinVerifier.isSet, !verifyCurrentPIN() { return }
        guard PinVerifier.setPIN(newPIN) else {
            alertText = lm.t("settings.keychain.failed")
            return
        }
        infoText = lm.t("settings.pin.saved")
    }

    /// 外接键盘快捷键清单（与 TerminalScreen / RootView 实现保持一致）。
    private var shortcutRows: [(String, String)] {
        [
            ("⌘N", "settings.shortcuts.newWindow"),
            ("⌘⇧N", "settings.shortcuts.newWindowHosts"),
            ("⌘T", "settings.shortcuts.newSession"),
            ("⌘W", "settings.shortcuts.closeSession"),
            ("⌘1-9", "settings.shortcuts.switchSession"),
            ("⌘F", "settings.shortcuts.find"),
            ("⌘,", "settings.shortcuts.settings"),
            ("⌘D", "settings.shortcuts.split"),
            ("⌘E", "settings.shortcuts.snippets"),
            ("⌘+ / ⌘-", "settings.shortcuts.fontSize"),
            ("⌘0", "settings.shortcuts.fontReset"),
            ("⌘⇧H", "settings.shortcuts.hosts"),
            ("⌘⇧S", "settings.shortcuts.snippetsTab")
        ]
    }

    private func exportConfig() {
        defer { exportPassword = "" }
        do {
            let data = try ExportImport.encryptedExport(state: state, password: exportPassword,
                                                        includeSecrets: includeSecrets)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("freeshell-backup.bin")
            try data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
            shareURL = url
        } catch {
            alertText = LocalizedErrorText.text(for: error)
        }
    }

    private func doImport(data: Data) {
        defer { importPassword = ""; pendingImportData = nil }
        do {
            let bundle = try ExportImport.decodeEncrypted(
                data: data, password: importPassword)
            if importMerge {
                let conflicts = ExportImport.conflicts(bundle: bundle, state: state)
                if !conflicts.isEmpty {
                    pendingConflicts = conflicts
                    conflictResolutions = Dictionary(uniqueKeysWithValues:
                        conflicts.map { ($0.id, $0.defaultKeepRemote) })
                    pendingBundle = bundle
                    return
                }
            }
            ExportImport.apply(bundle: bundle, to: state, merge: importMerge)
            infoText = lm.t("settings.import.done")
        } catch {
            alertText = LocalizedErrorText.text(for: error)
        }
    }

    private func stashWebDAVPassword() -> Bool {
        guard !webDAVPassword.isEmpty else { return true }
        let ok = KeychainStore.shared.set(
            webDAVPassword, for: KeychainStore.webDAVPasswordAccount)
        webDAVPassword = ""
        if !ok { alertText = lm.t("settings.keychain.failed") }
        return ok
    }

    private func syncUpload(force: Bool = false) {
        guard stashWebDAVPassword() else { syncPassword = ""; return }
        syncBusy = true
        let password = syncPassword
        Task {
            do {
                if state.settings.syncKind == "webdav" {
                    try await SyncService.webDAVUpload(
                        state: state, password: password, force: force)
                } else {
                    try SyncService.iCloudUpload(
                        state: state, password: password, force: force)
                }
                await MainActor.run {
                    syncBusy = false; syncPassword = ""
                    infoText = lm.t("settings.sync.upload.done")
                }
            } catch SyncConflictError.remoteChanged {
                await MainActor.run {
                    syncBusy = false
                    // 保留 syncPassword 供确认后 force 上传，取消时清除。
                    showSyncForceConfirm = true
                }
            } catch {
                await MainActor.run {
                    syncBusy = false; syncPassword = ""
                    alertText = LocalizedErrorText.text(for: error)
                }
            }
        }
    }

    private func syncDownload() {
        guard stashWebDAVPassword() else { syncPassword = ""; return }
        syncBusy = true
        let password = syncPassword
        Task {
            do {
                let bundle: ExportBundle
                if state.settings.syncKind == "webdav" {
                    bundle = try await SyncService.webDAVFetchBundle(
                        state: state, password: password)
                } else {
                    bundle = try SyncService.iCloudFetchBundle(password: password)
                }
                await MainActor.run {
                    syncBusy = false; syncPassword = ""
                    let conflicts = ExportImport.conflicts(bundle: bundle, state: state)
                    if conflicts.isEmpty {
                        ExportImport.apply(bundle: bundle, to: state, merge: true,
                                           historySource: "sync-download")
                        infoText = lm.t("settings.sync.download.done")
                    } else {
                        pendingConflicts = conflicts
                        conflictResolutions = Dictionary(uniqueKeysWithValues:
                            conflicts.map { ($0.id, $0.defaultKeepRemote) })
                        pendingBundle = bundle
                    }
                }
            } catch {
                await MainActor.run {
                    syncBusy = false; syncPassword = ""
                    alertText = LocalizedErrorText.text(for: error)
                }
            }
        }
    }

    private var conflictSheet: some View {
        NavigationView {
            List {
                Section(header: Text(lm.t("sync.conflict.title")),
                        footer: Text(lm.t("sync.conflict.footer"))) {
                    ForEach(pendingConflicts) { conflict in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(conflict.displayName).bold()
                            if let local = conflict.localUpdatedAt {
                                Text(lm.tf("sync.conflict.local", dateText(local)))
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            if let remote = conflict.remoteUpdatedAt {
                                Text(lm.tf("sync.conflict.remote", dateText(remote)))
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            Picker("", selection: Binding(
                                get: { conflictResolutions[conflict.id] ?? conflict.defaultKeepRemote },
                                set: { conflictResolutions[conflict.id] = $0 })) {
                                Text(lm.t("sync.conflict.keep.local")).tag(false)
                                Text(lm.t("sync.conflict.keep.remote")).tag(true)
                            }
                            .pickerStyle(SegmentedPickerStyle())
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationBarTitle(lm.t("sync.conflict.title"), displayMode: .inline)
            .navigationBarItems(
                leading: Button(lm.t("common.cancel")) { pendingBundle = nil },
                trailing: Button(lm.t("common.confirm")) {
                    if let bundle = pendingBundle {
                        ExportImport.apply(bundle: bundle, to: state, merge: true,
                                           resolutions: conflictResolutions,
                                           historySource: "sync-download")
                        infoText = lm.t("settings.sync.download.done")
                    }
                    pendingBundle = nil
                })
        }
    }

    private func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - 主题/字体/二维码/更新/诊断

    private func importTheme(from url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count <= 1024 * 1024,
              let palette = ThemeImportParser.parse(data: data,
                                                    fileName: url.lastPathComponent)
        else {
            alertText = lm.t("settings.theme.import.failed")
            return
        }
        state.settings.customThemes.removeAll { $0.id == palette.id }
        state.settings.customThemes.append(palette)
        state.settings.defaultThemeID = palette.id
        state.save()
        infoText = lm.tf("settings.theme.imported", palette.name)
    }

    private func deleteCustomTheme(_ theme: TerminalThemePalette) {
        state.settings.customThemes.removeAll { $0.id == theme.id }
        if state.settings.defaultThemeID == theme.id {
            state.settings.defaultThemeID = "midnight"
        }
        state.save()
    }

    @ViewBuilder
    private var qrShareSheet: some View {
        NavigationView {
            VStack(spacing: 16) {
                if let host = state.host(id: qrHostID),
                   let payload = try? ExportImport.qrPayload(for: host),
                   let image = QRCode.image(for: payload) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 260, height: 260)
                    Text(host.name.isEmpty ? host.hostname : host.name)
                        .font(.headline)
                }
                Text(lm.t("qr.note"))
                    .font(.caption).foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Spacer()
            }
            .padding(.top, 32)
            .navigationBarTitle(lm.t("qr.share"), displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.close")) {
                showQRShare = false
            })
        }
    }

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

    private func checkUpdate() {
        checkingUpdate = true
        Task {
            do {
                let release = try await UpdateChecker.check()
                await MainActor.run {
                    checkingUpdate = false
                    updateInfo = release
                    if release == nil {
                        infoText = lm.t("update.latest")
                    }
                }
            } catch {
                await MainActor.run {
                    checkingUpdate = false
                    alertText = LocalizedErrorText.text(for: error)
                }
            }
        }
    }

    private var signingExpiryText: String {
        guard let days = SigningExpiry.daysRemaining(
            validityDays: state.settings.signingValidityDays) else {
            return "--"
        }
        return days <= 0 ? lm.t("signing.expiry.expired")
            : lm.tf("signing.expiry.days", days)
    }

    private func exportDiagnostics() {
        let text = ExportImport.diagnostics(state: state, sessions: sessions)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("freeshell-diagnostics.txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
            shareURL = url
        } catch {
            alertText = LocalizedErrorText.text(for: error)
        }
    }

    private var appVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }

    private func exportAltStore() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.3"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        // size 在 App 内无法得知，省略该字段（仓库 altstore-source.json 带真实大小）。
        let source = AltStoreSource.freeshell(
            version: version, buildVersion: build,
            downloadURL: "https://github.com/sngxpro3/Freeshell/releases/download/v\(version)/Freeshell.ipa",
            iconURL: "https://raw.githubusercontent.com/sngxpro3/Freeshell/main/docs/icon.png",
            website: "https://github.com/sngxpro3/Freeshell")
        do {
            let data = try source.jsonData()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("altstore-source.json")
            try data.write(to: url, options: [.atomic])
            shareURL = url
        } catch {
            alertText = LocalizedErrorText.text(for: error)
        }
    }
}

struct KnownHostsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @State private var shareURL: URL?
    @State private var showImportPicker = false
    @State private var showClearConfirm = false
    @State private var deleteTarget: KnownHost?
    @State private var pendingConflicts: [KnownHost] = []
    @State private var infoText: String?
    @State private var alertText: String?

    var body: some View {
        List {
            Section(footer: Text(lm.t("knownhosts.footer"))) {
                if state.knownHosts.isEmpty {
                    Text(lm.t("knownhosts.empty"))
                        .font(.caption).foregroundColor(.secondary)
                }
                ForEach(state.knownHosts.sorted { $0.hostname < $1.hostname },
                        id: \.hostKey) { known in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("\(known.hostname):\(known.port)")
                                .font(.subheadline.weight(.medium))
                            if !known.algorithm.isEmpty {
                                Text(known.algorithm)
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                            Spacer()
                            Button(action: { deleteTarget = known }) {
                                Image(systemName: "trash").foregroundColor(.red)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        Text(known.fingerprint)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(dateLine(known))
                            .font(.caption2).foregroundColor(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
            Section {
                Button(action: exportKnownHosts) {
                    Label(lm.t("knownhosts.export"), systemImage: "square.and.arrow.up")
                }
                .disabled(state.knownHosts.isEmpty)
                Button(action: { showImportPicker = true }) {
                    Label(lm.t("knownhosts.import"), systemImage: "square.and.arrow.down")
                }
                if !state.knownHosts.isEmpty {
                    Button(action: { showClearConfirm = true }) {
                        Label(lm.t("knownhosts.clear"), systemImage: "trash")
                            .foregroundColor(.red)
                    }
                }
            }
        }
        .listStyle(InsetGroupedListStyle())
        .navigationBarTitle(lm.t("knownhosts.title"), displayMode: .inline)
        .sheet(item: $shareURL) { url in ShareSheet(items: [url]) }
        .sheet(isPresented: $showImportPicker) {
            DocumentPicker(contentTypes: [.json, .text, .data]) { url in
                showImportPicker = false
                importKnownHosts(from: url)
            }
        }
        .alert(item: $deleteTarget) { known in
            Alert(title: Text(lm.t("knownhosts.delete.title")),
                  message: Text(lm.tf("knownhosts.delete.message", known.hostKey)),
                  primaryButton: .destructive(Text(lm.t("common.delete"))) {
                      state.knownHosts.removeAll { $0.hostKey == known.hostKey }
                      state.save()
                  },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))))
        }
        .alert(isPresented: $showClearConfirm) {
            Alert(title: Text(lm.t("knownhosts.clear.title")),
                  message: Text(lm.t("knownhosts.clear.message")),
                  primaryButton: .destructive(Text(lm.t("knownhosts.clear"))) {
                      state.knownHosts.removeAll()
                      state.save()
                  },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))))
        }
        .sheet(isPresented: Binding(get: { !pendingConflicts.isEmpty },
                                     set: { if !$0 { pendingConflicts = [] } })) {
            conflictSheet
        }
        .alert(isPresented: Binding(get: { alertText != nil || infoText != nil },
                                     set: { if !$0 { alertText = nil; infoText = nil } })) {
            Alert(title: Text(alertText != nil ? lm.t("common.error") : lm.t("common.done")),
                  message: Text(alertText ?? infoText ?? ""),
                  dismissButton: .default(Text(lm.t("common.ok"))))
        }
    }

    private func dateLine(_ known: KnownHost) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        var text = lm.tf("knownhosts.firstseen", formatter.string(from: known.firstSeen))
        if let lastSeen = known.lastSeen {
            text += " · " + lm.tf("knownhosts.lastseen", formatter.string(from: lastSeen))
        }
        return text
    }

    private func exportKnownHosts() {
        do {
            let data = try KnownHostsTransfer(hosts: state.knownHosts).jsonData()
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("freeshell-known-hosts.json")
            try data.write(to: url)
            shareURL = url
        } catch {
            alertText = LocalizedErrorText.text(for: error)
        }
    }

    private func importKnownHosts(from url: URL) {
        guard let data = try? Data(contentsOf: url), data.count <= 2 * 1024 * 1024 else {
            alertText = lm.t("knownhosts.import.failed")
            return
        }
        do {
            let imported = try KnownHostsTransfer.parse(data)
            let result = KnownHostsMerger.merge(existing: state.knownHosts,
                                                imported: imported)
            state.knownHosts = result.merged
            state.save()
            if result.conflicts.isEmpty {
                infoText = lm.tf("knownhosts.import.done",
                                 result.added, result.skippedIdentical)
            } else {
                pendingConflicts = result.conflicts
                infoText = nil
            }
        } catch {
            alertText = lm.t("knownhosts.import.failed")
        }
    }

    /// 导入冲突：同主机指纹不同，逐条新旧对比，用户决定保留本地或用导入覆盖。
    private var conflictSheet: some View {
        NavigationView {
            List {
                Section(header: Text(lm.t("knownhosts.conflict.title")),
                        footer: Text(lm.t("knownhosts.conflict.footer"))) {
                    ForEach(pendingConflicts, id: \.hostKey) { conflict in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(conflict.hostKey).font(.subheadline.weight(.medium))
                            Text(lm.tf("knownhosts.conflict.local",
                                       state.knownHosts.first {
                                           $0.hostKey == conflict.hostKey
                                       }?.fingerprint ?? "-"))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.secondary)
                            Text(lm.tf("knownhosts.conflict.imported", conflict.fingerprint))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.orange)
                            HStack(spacing: 16) {
                                Button(lm.t("knownhosts.conflict.keep")) {
                                    pendingConflicts.removeAll {
                                        $0.hostKey == conflict.hostKey
                                    }
                                }
                                Button(lm.t("knownhosts.conflict.replace")) {
                                    state.knownHosts = KnownHostsMerger
                                        .applyingConflicts([conflict], to: state.knownHosts)
                                    state.save()
                                    pendingConflicts.removeAll {
                                        $0.hostKey == conflict.hostKey
                                    }
                                }
                                .foregroundColor(.red)
                            }
                            .font(.caption.bold())
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationBarTitle(lm.t("knownhosts.conflict.title"), displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.done")) {
                pendingConflicts = []
            })
        }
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

/// 配置版本历史：同步/导入前自动留档，可恢复任意一份。
struct ConfigHistoryView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @State private var restoreTarget: ConfigSnapshot?
    @State private var errorText: String?

    var body: some View {
        List {
            ForEach(state.configHistory) { snapshot in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dateText(snapshot.date))
                        Text(lm.t("sync.history.source.\(snapshot.source)"))
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(lm.t("sync.history.restore")) {
                        restoreTarget = snapshot
                    }
                }
            }
            .onDelete { offsets in
                state.configHistory.remove(atOffsets: offsets)
                state.save()
            }
        }
        .listStyle(InsetGroupedListStyle())
        .navigationBarTitle(lm.t("sync.history"), displayMode: .inline)
        .alert(item: $restoreTarget) { snapshot in
            Alert(title: Text(lm.t("sync.history.restore.title")),
                  message: Text(lm.tf("sync.history.restore.message",
                                       dateText(snapshot.date))),
                  primaryButton: .destructive(Text(lm.t("sync.history.restore"))) {
                      do {
                          try ExportImport.restore(snapshot: snapshot, to: state)
                      } catch {
                          errorText = LocalizedErrorText.text(for: error)
                      }
                  },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))))
        }
    }

    private func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
