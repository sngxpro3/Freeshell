import SwiftUI
import UIKit
import LocalAuthentication
import CryptoKit
import FreeshellKit

@main
struct FreeshellApp: App {
    @StateObject private var state = AppState()
    @StateObject private var sessions = SessionManager()
    @StateObject private var languageManager = LanguageManager()
    @Environment(\.scenePhase) private var scenePhase
    @State private var unlocked = false
    @State private var showPrivacyCover = false

    var body: some Scene {
        WindowGroup {
            ZStack {
                RootView()
                    .environmentObject(state)
                    .environmentObject(sessions)
                    .environmentObject(languageManager)
                    .id(languageManager.effectiveCode)
                if state.settings.appLockEnabled && !unlocked {
                    AppLockView {
                        unlocked = true
                    }
                    .environmentObject(state)
                    .environmentObject(languageManager)
                }
                if showPrivacyCover {
                    PrivacyCoverView()
                        .environmentObject(languageManager)
                }
            }
            .onAppear {
                L10n.manager = languageManager
                languageManager.language = state.settings.language
                // 小组件语言跟随 App 内选择（App Group 共享）。
                SharedSettings.setLanguage(state.settings.language)
                FontImporter.registerSavedFonts()
                SigningExpiry.notifyIfNeeded(settings: state.settings)
                if state.settings.autoCheckUpdatesEnabled {
                    checkUpdatesInBackground()
                }
                consumePendingAction()
                if !state.settings.appLockEnabled { unlocked = true }
            }
            .onOpenURL { url in
                handleDeepLink(url)
            }
            .onChange(of: scenePhase) { phase in
                switch phase {
                case .background, .inactive:
                    showPrivacyCover = true
                    if phase == .background, state.settings.appLockEnabled {
                        unlocked = false
                    }
                    scheduleClipboardClear()
                case .active:
                    showPrivacyCover = false
                    consumePendingAction()
                @unknown default:
                    break
                }
            }
        }
    }

    /// 自动查更新（默认关）：发现新版发本地通知，同版本只提醒一次。
    private func checkUpdatesInBackground() {
        Task {
            guard let release = try? await UpdateChecker.check() else { return }
            let key = "freeshell.notifiedUpdateVersion"
            guard UserDefaults.standard.string(forKey: key) != release.version
            else { return }
            UserDefaults.standard.set(release.version, forKey: key)
            Notify.post(title: L10n.t("update.available.title"),
                        body: L10n.tf("update.available.body", release.version),
                        identifier: "freeshell-update-\(release.version)")
        }
    }

    /// 快捷指令/控制中心待执行动作：连接指定主机（可带命令）。
    private func consumePendingAction() {
        // 小组件/Live Activity 断开待办优先：只断开，绝不误连。
        if let action = LiveActivityManager.shared.consumePendingWidgetAction(),
           action.kind == .disconnect,
           let uuid = UUID(uuidString: action.hostID),
           let session = sessions.sessions.first(where: { $0.host.id == uuid }) {
            Task { await sessions.closeSession(session) }
            return
        }
        guard let action = SharedSettings.consumePendingAction(),
              let uuid = UUID(uuidString: action.hostID) else { return }
        state.pendingCommand = action.command
        state.pendingDeepLinkHostID = uuid
    }

    private func handleDeepLink(_ url: URL) {
        // freeshell://host/<uuid>、connect/<uuid>，或 run/<uuid>?command=…（低版本小组件片段）
        guard url.scheme == "freeshell" else { return }
        let parts = url.pathComponents.filter { $0 != "/" }
        if url.host == "run",
           let command = URLComponents(url: url, resolvingAgainstBaseURL: false)?
               .queryItems?.first(where: { $0.name == "command" })?.value,
           !command.isEmpty {
            state.pendingCommand = command
        }
        if let last = parts.last, let uuid = UUID(uuidString: last) {
            state.pendingDeepLinkHostID = uuid
        }
    }

    private func scheduleClipboardClear() {
        let seconds = state.settings.clipboardAutoClearSeconds
        guard seconds > 0, UIPasteboard.general.hasStrings else { return }
        let changeCount = UIPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) {
            if UIPasteboard.general.changeCount == changeCount {
                UIPasteboard.general.string = ""
            }
        }
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {}

struct RootView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
    @EnvironmentObject var lm: LanguageManager
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            HostListView()
                .tabItem { Label(lm.t("tab.hosts"), systemImage: "server.rack") }
                .tag(0)
            SessionsView()
                .tabItem {
                    Label(lm.t("tab.sessions"), systemImage: "terminal")
                }
                .badgeCompat(sessions.sessions.count)
                .tag(1)
            SnippetsView()
                .tabItem { Label(lm.t("tab.snippets"), systemImage: "list.bullet.rectangle") }
                .tag(2)
            SettingsView()
                .tabItem { Label(lm.t("tab.settings"), systemImage: "gearshape") }
                .tag(3)
        }
        .onChange(of: sessions.activeSessionID) { id in
            if id != nil { tab = 1 }
        }
        .onChange(of: state.pendingDeepLinkHostID) { id in
            if id != nil { tab = 0 }
        }
    }
}

extension View {
    @ViewBuilder
    func badgeCompat(_ count: Int) -> some View {
        if #available(iOS 15.0, *), count > 0 {
            self.badge(count)
        } else {
            self
        }
    }
}

struct SessionsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
    @EnvironmentObject var lm: LanguageManager
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        NavigationView {
            Group {
                if let primary = sessions.session(id: sessions.activeSessionID),
                   let secondary = sessions.session(id: sessions.splitSessionID),
                   primary.id != secondary.id {
                    splitView(primary: primary, secondary: secondary)
                } else if sessions.sessions.isEmpty {
                    EmptyStateView(icon: "terminal",
                                   title: lm.t("sessions.empty.title"),
                                   message: lm.t("sessions.empty.message"))
                } else {
                    sessionList
                }
            }
            .navigationBarTitle(lm.t("tab.sessions"))
            .navigationBarItems(trailing: broadcastToggle)
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    /// 广播开关（醒目标识防误发）：开启时红色高亮并显示目标数。
    @ViewBuilder
    private var broadcastToggle: some View {
        if sessions.sessions.count > 1 {
            Button(action: { sessions.broadcastEnabled.toggle() }) {
                HStack(spacing: 4) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                    if sessions.broadcastEnabled {
                        Text(lm.tf("terminal.broadcast.warning",
                                   sessions.broadcastTargetCount))
                            .font(.caption.bold())
                    }
                }
                .foregroundColor(sessions.broadcastEnabled ? .red : .accentColor)
            }
        }
    }

    /// 分屏双会话：宽屏左右并排，窄屏上下堆叠（Duo 折叠/展开自适应）。
    @ViewBuilder
    private func splitView(primary: TerminalSession,
                           secondary: TerminalSession) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(lm.t("terminal.split.title")).font(.caption.bold())
                Spacer()
                Button(lm.t("terminal.split.swap")) {
                    let old = sessions.activeSessionID
                    sessions.activeSessionID = sessions.splitSessionID
                    sessions.splitSessionID = old
                }
                .font(.caption)
                Button(lm.t("terminal.split.close")) {
                    sessions.splitSessionID = nil
                }
                .font(.caption)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.secondary.opacity(0.1))
            if sizeClass == .regular {
                HStack(spacing: 1) {
                    TerminalScreen(session: primary)
                        .environmentObject(state).environmentObject(sessions)
                        .environmentObject(lm)
                    Divider()
                    TerminalScreen(session: secondary)
                        .environmentObject(state).environmentObject(sessions)
                        .environmentObject(lm)
                }
            } else {
                VStack(spacing: 1) {
                    TerminalScreen(session: primary)
                        .environmentObject(state).environmentObject(sessions)
                        .environmentObject(lm)
                    Divider()
                    TerminalScreen(session: secondary)
                        .environmentObject(state).environmentObject(sessions)
                        .environmentObject(lm)
                }
            }
        }
    }

    private var sessionList: some View {
        List {
            if sessions.broadcastEnabled {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(lm.tf("terminal.broadcast.warning",
                               sessions.broadcastTargetCount))
                        .font(.caption.bold())
                }
                .foregroundColor(.red)
            }
            ForEach(sessions.sessions) { session in
                NavigationLink(destination: TerminalScreen(session: session)
                                .environmentObject(state)
                                .environmentObject(sessions)
                                .environmentObject(lm)) {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(session.state == .connected ? Color.green : Color.orange)
                            .frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.host.name.isEmpty
                                 ? session.host.hostname : session.host.name)
                            Text(session.title).font(.caption)
                                .foregroundColor(.secondary).lineLimit(1)
                            if let directory = session.currentDirectory {
                                Text(directory).font(.caption2)
                                    .foregroundColor(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        if sessions.splitSessionID == session.id {
                            Image(systemName: "rectangle.split.2x1")
                                .foregroundColor(.accentColor)
                        }
                        if session.state == .connected, let ms = session.latencyMs {
                            Text("\(Int(ms.rounded())) ms")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }
                .contextMenu {
                    Button(action: {
                        sessions.activeSessionID = session.id
                        if let other = sessions.sessions.first(where: {
                            $0.id != session.id
                        }) {
                            sessions.splitSessionID = other.id
                        }
                    }) {
                        Label(lm.t("terminal.split.open"),
                              systemImage: "rectangle.split.2x1")
                    }
                    Button(action: {
                        Task { await sessions.closeSession(session) }
                    }) {
                        Label(lm.t("terminal.session.close"), systemImage: "xmark.circle")
                    }
                }
            }
            .onDelete { offsets in
                for index in offsets {
                    let session = sessions.sessions[index]
                    Task { await sessions.closeSession(session) }
                }
            }
        }
        .listStyle(InsetGroupedListStyle())
    }
}

struct AppLockView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    var onUnlock: () -> Void
    @State private var pin = ""
    @State private var errorText: String?

    var body: some View {
        ZStack {
            Color(UIColor.systemBackground).ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "lock.shield").font(.largeTitle).foregroundColor(.accentColor)
                Text("Freeshell").font(.title).bold()
                Text(lm.t("lock.message")).foregroundColor(.secondary)
                if KeychainStore.shared.string(for: KeychainStore.pinHashAccount) != nil {
                    SecureField(lm.t("lock.pin"), text: $pin)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.center)
                        .frame(width: 180)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                    Button(lm.t("lock.unlock")) { checkPIN() }
                }
                if state.settings.lockWithBiometrics {
                    Button(lm.t("lock.biometrics")) { authenticate() }
                }
                if let errorText {
                    Text(errorText).font(.caption).foregroundColor(.red)
                }
            }
            .padding(32)
        }
        .onAppear {
            if state.settings.lockWithBiometrics { authenticate() }
        }
    }

    private func authenticate() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            if KeychainStore.shared.string(for: KeychainStore.pinHashAccount) == nil {
                onUnlock()
            }
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: lm.t("lock.reason")) { success, _ in
            DispatchQueue.main.async {
                if success { onUnlock() }
            }
        }
    }

    private func checkPIN() {
        let hash = SHA256.hash(data: Data(pin.utf8))
        let encoded = Data(hash).base64EncodedString()
        if encoded == KeychainStore.shared.string(for: KeychainStore.pinHashAccount) {
            pin = ""
            onUnlock()
        } else {
            errorText = lm.t("lock.pin.wrong")
            pin = ""
        }
    }
}

struct PrivacyCoverView: View {
    @EnvironmentObject var lm: LanguageManager
    var body: some View {
        ZStack {
            Color(red: 0.05, green: 0.07, blue: 0.10).ignoresSafeArea()
            VStack(spacing: 10) {
                Text("Freeshell").font(.title).bold()
                    .foregroundColor(Color(red: 0.18, green: 0.83, blue: 0.55))
                Text(lm.t("app.tagline")).font(.caption).foregroundColor(.gray)
            }
        }
    }
}
