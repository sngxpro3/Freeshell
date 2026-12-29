import SwiftUI
import UIKit
import LocalAuthentication
import CryptoKit
import FreeshellKit

@main
struct FreeshellApp: App {
    /// 多窗口共享同一份状态（项12）：每个 scene 都是 WindowRootView，
    /// 会话对象全 App 一份，新窗口打开同一会话不复制连接。
    @StateObject private var env = AppEnvironment.shared

    var body: some Scene {
        WindowGroup {
            WindowRootView(state: env.state, sessions: env.sessions,
                           languageManager: env.languageManager)
        }
    }
}

/// 单个窗口的根视图：应用锁 / 隐私遮罩 / scenePhase 都是每窗口独立，
/// 共享状态经 environmentObject 下发。
struct WindowRootView: View {
    @ObservedObject var state: AppState
    @ObservedObject var sessions: SessionManager
    @ObservedObject var languageManager: LanguageManager
    @ObservedObject private var intentStore = WindowIntentStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var unlocked = false
    @State private var showPrivacyCover = false
    @State private var sceneID: String?
    @State private var windowIntent: WindowIntent?
    /// 全局一次性初始化（字体/签名提醒/查更新/会话恢复）只跑首个窗口。
    private static var didGlobalSetup = false

    var body: some View {
        ZStack {
            RootView(sceneID: sceneID, windowIntent: $windowIntent)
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
            SceneProbe { id in
                sceneID = id
                claimWindowIntent()
            }
            .frame(width: 0, height: 0)
        }
        .onAppear {
            L10n.manager = languageManager
            languageManager.language = state.settings.language
            // 小组件语言跟随 App 内选择（App Group 共享）。
            SharedSettings.setLanguage(state.settings.language)
            if !Self.didGlobalSetup {
                Self.didGlobalSetup = true
                FontImporter.registerSavedFonts()
                SigningExpiry.notifyIfNeeded(settings: state.settings)
                if state.settings.autoCheckUpdatesEnabled {
                    checkUpdatesInBackground()
                }
                // 项18：恢复会话列表（只建已断开占位，不自动连接/执行）。
                sessions.restoreSessions(state: state)
            }
            consumePendingAction()
            if !state.settings.appLockEnabled { unlocked = true }
            claimWindowIntent()
        }
        .onOpenURL { url in
            handleDeepLink(url)
        }
        .onChange(of: intentStore.revision) { _ in
            claimWindowIntent()
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background, .inactive:
                showPrivacyCover = true
                if phase == .background, state.settings.appLockEnabled {
                    unlocked = false
                }
                scheduleClipboardClear()
                // 项18：进后台立即落盘恢复快照，防被杀丢最近输出。
                sessions.scheduleRestoreSave(immediate: true)
            case .active:
                showPrivacyCover = false
                consumePendingAction()
            @unknown default:
                break
            }
        }
    }

    private func claimWindowIntent() {
        if let intent = intentStore.consume(sceneID: sceneID) {
            windowIntent = intent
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

/// 多窗口 scene 委托（项12）：登记新窗口意图、给 Stage Manager /
/// 外接屏一个合理的最小窗口尺寸（不限制最大，resize 自由）。
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        if let windowScene = scene as? UIWindowScene {
            windowScene.sizeRestrictions?.minimumSize = CGSize(width: 320, height: 480)
        }
        for activity in connectionOptions.userActivities {
            WindowIntentStore.shared.register(
                activity: activity, sceneID: session.persistentIdentifier)
        }
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        WindowIntentStore.shared.register(
            activity: userActivity, sceneID: scene.session.persistentIdentifier)
    }
}

struct RootView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
    @EnvironmentObject var lm: LanguageManager
    var sceneID: String?
    @Binding var windowIntent: WindowIntent?
    @State private var tab = 0
    @State private var openHostID: UUID?
    @State private var sessionToOpen: UUID?

    var body: some View {
        TabView(selection: $tab) {
            HostListView(openHostID: $openHostID)
                .tabItem { Label(lm.t("tab.hosts"), systemImage: "server.rack") }
                .tag(0)
            SessionsView(sessionToOpen: $sessionToOpen)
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
        .background(globalShortcuts)
        .onAppear { applyWindowIntent() }
        .onChange(of: windowIntent) { _ in applyWindowIntent() }
        .onChange(of: sessions.activeSessionID) { id in
            if id != nil { tab = 1 }
        }
        .onChange(of: state.pendingDeepLinkHostID) { id in
            if id != nil { tab = 0 }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .freeshellOpenSettings)) { note in
            // ⌘, 只作用于发出快捷键的窗口（多窗口不串扰）。
            if let target = note.userInfo?["sceneID"] as? String,
               let sceneID, target != sceneID {
                return
            }
            tab = 3
        }
    }

    /// 全局外接键盘快捷键（终端内另有 ⌘N/⌘F/⌘T/⌘W/⌘1-9 等，
    /// 见 FreeshellTerminalView.keyCommands；此处不与之重叠）：
    /// ⌘, 设置、⌘⇧N 新窗口（门控）、⌘⇧H 主机页、⌘⇧S 片段页。
    private var globalShortcuts: some View {
        Group {
            Button("") { tab = 3 }
                .keyboardShortcut(",", modifiers: .command)
            if WindowIntentStore.supportsMultipleWindows {
                Button("") { WindowIntentStore.open(.hosts) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            Button("") { tab = 0 }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Button("") { tab = 2 }
                .keyboardShortcut("s", modifiers: [.command, .shift])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func applyWindowIntent() {
        guard let intent = windowIntent else { return }
        windowIntent = nil
        switch intent {
        case .hosts:
            tab = 0
        case .host(let id):
            tab = 0
            openHostID = id
        case .session(let id):
            tab = 1
            sessions.activeSessionID = id
            sessionToOpen = id
        case .settings:
            tab = 3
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
    /// 新窗口意图要求直接打开的会话（RootView 下发，消费后清零）。
    @Binding var sessionToOpen: UUID?
    @State private var selectedSessionID: UUID?
    /// 分屏焦点窗格：只有焦点窗格显示键盘条，避免双条占高。
    @State private var focusedPaneID: UUID?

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
            .background(sessionNavigationLink)
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onChange(of: sessionToOpen) { id in
            if let id {
                selectedSessionID = id
                sessionToOpen = nil
            }
        }
    }

    /// 意图打开会话的隐藏导航链接（列表行点击走行内 NavigationLink）。
    @ViewBuilder
    private var sessionNavigationLink: some View {
        if let session = sessions.session(id: selectedSessionID) {
            NavigationLink(
                destination: TerminalScreen(session: session)
                    .environmentObject(state)
                    .environmentObject(sessions)
                    .environmentObject(lm),
                isActive: Binding(
                    get: { selectedSessionID != nil },
                    set: { if !$0 { selectedSessionID = nil } })) {
                EmptyView()
            }
            .frame(width: 0, height: 0)
            .opacity(0)
        }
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

    /// 分屏双会话（项12）：按实际窗口尺寸而非仅 sizeClass 决策——
    /// Stage Manager 窄窗 / Duo 折叠竖屏上下堆叠，展开横屏 / iPad /
    /// 外接屏左右并排；resize 只换布局，会话对象与回滚不变。
    /// 键盘条只出现在焦点窗格（点按切换），窄高时不被双条挤压。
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
            GeometryReader { geo in
                let sideBySide = geo.size.width >= 680
                    && geo.size.width >= geo.size.height * 0.85
                if sideBySide {
                    HStack(spacing: 1) {
                        splitPane(primary)
                        Divider()
                        splitPane(secondary)
                    }
                } else {
                    VStack(spacing: 1) {
                        splitPane(primary)
                        Divider()
                        splitPane(secondary)
                    }
                }
            }
        }
        .onAppear {
            if focusedPaneID == nil { focusedPaneID = primary.id }
        }
    }

    private func splitPane(_ session: TerminalSession) -> some View {
        TerminalScreen(session: session,
                       showsKeyboardBar: TerminalKeyboardBarVisibility
                           .splitPaneShowsKeyboardBar(
                               focusedPaneID: focusedPaneID,
                               paneID: session.id))
            .environmentObject(state).environmentObject(sessions)
            .environmentObject(lm)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .stroke(Color.accentColor.opacity(
                        focusedPaneID == session.id ? 0.55 : 0),
                            lineWidth: 1.5)
                    .allowsHitTesting(false))
            .simultaneousGesture(TapGesture().onEnded {
                // 只切焦点（键盘条归属），不改 active，避免窗格左右互换。
                focusedPaneID = session.id
            })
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
                            if session.restoredPendingReconnect {
                                Text(lm.t("session.restore.badge"))
                                    .font(.caption2.bold())
                                    .foregroundColor(.orange)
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
                    if session.state != .connected {
                        Button(action: {
                            Task { try? await session.connect(state: state) }
                        }) {
                            Label(lm.t("terminal.reconnect"),
                                  systemImage: "arrow.clockwise")
                        }
                    }
                    if WindowIntentStore.supportsMultipleWindows {
                        Button(action: {
                            WindowIntentStore.open(.session(session.id))
                        }) {
                            Label(lm.t("window.open.session"),
                                  systemImage: "rectangle.on.rectangle")
                        }
                    }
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
        .fsContentWidth(820)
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
