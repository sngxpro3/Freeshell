import SwiftUI
import UIKit
import Combine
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

/// 待确认外部动作的 alert item 包装（绑定主机/来源/过期）。
struct PendingActionConfirmItem: Identifiable {
    let id = UUID()
    var action: PendingTerminalAction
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
    /// 应用锁未解锁时暂存外部动作，解锁后才确认处理，
    /// 防锁屏下被外部链接触发连接；带过期，隔太久解锁不执行。
    @State private var deferredAction: PendingTerminalAction?
    /// 待用户确认的外部动作（深链/快捷指令/小组件）：
    /// 确认框明示目标主机、端点、来源与命令，确认后才派发。
    @State private var pendingActionConfirm: PendingActionConfirmItem?
    @State private var showPendingExpired = false
    @State private var clipboardClearWorkItem: DispatchWorkItem?
    @State private var updateCheckInFlight = false
    /// 前台 Intent 待办轮询：App 已在前台时快捷指令写入
    /// 待办不会触发 scenePhase/onAppear，靠 1 秒轮询消费
    ///（仅 key scene + 已解锁时真正消费，见 consumePendingAction）。
    private static let pendingPollTimer = Timer.publish(
        every: 1, on: .main, in: .common).autoconnect()
    /// 全局一次性初始化（字体/签名提醒/查更新/会话恢复）只跑首个窗口。
    private static var didGlobalSetup = false

    var body: some View {
        ZStack {
            // 切语言不重建根视图：旧实现 .id(effectiveCode) 会
            // 销毁导航栈/Tab/终端状态把用户踢回主机列表；
            // LanguageManager 是 ObservableObject，文案自动刷新。
            RootView(sceneID: sceneID, windowIntent: $windowIntent)
                .environmentObject(state)
                .environmentObject(sessions)
                .environmentObject(languageManager)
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
        .alert(item: $pendingActionConfirm) { item in
            pendingActionAlert(item.action)
        }
        .alert(isPresented: $showPendingExpired) {
            Alert(title: Text(languageManager.t("common.error")),
                  message: Text(languageManager.t("pending.action.expired")),
                  dismissButton: .default(
                    Text(languageManager.t("common.ok"))))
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
                // 项18：恢复会话列表（只建已断开占位，不自动连接/执行）。
                sessions.restoreSessions(state: state)
            }
            if !state.settings.appLockEnabled { unlocked = true }
            checkUpdatesInBackground()
            consumePendingAction()
            claimWindowIntent()
        }
        .onOpenURL { url in
            handleDeepLink(url)
        }
        .onReceive(Self.pendingPollTimer) { _ in
            consumePendingAction()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didBecomeActiveNotification)) { _ in
            consumePendingAction()
            claimWindowIntent()
        }
        .onChange(of: unlocked) { isUnlocked in
            if isUnlocked {
                if let action = deferredAction {
                    deferredAction = nil
                    presentPendingAction(action)
                }
                consumePendingAction()
            }
        }
        .onChange(of: intentStore.revision) { _ in
            claimWindowIntent()
        }
        .onChange(of: state.settings.language) { language in
            // 切语言即时同步且不重建导航（见上方 RootView 说明）。
            languageManager.language = language
            SharedSettings.setLanguage(language)
        }
        .onChange(of: state.settings) { settings in
            sessions.applySettingsChange(state: state)
            if !settings.keepScreenAwake {
                TerminalAwakeCounter.shared.reset()
            }
            if !settings.appLockEnabled { unlocked = true }
            if settings.autoCheckUpdatesEnabled {
                checkUpdatesInBackground()
            }
            if scenePhase == .background {
                scheduleClipboardClear()
            } else {
                cancelClipboardClear()
            }
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background:
                showPrivacyCover = true
                if state.settings.appLockEnabled {
                    unlocked = false
                }
                scheduleClipboardClear()
                // 项18：进后台立即落盘恢复快照，防被杀丢最近输出。
                sessions.scheduleRestoreSave(immediate: true)
            case .inactive:
                showPrivacyCover = true
            case .active:
                showPrivacyCover = false
                // 回前台取消剪贴板清除计时（用户正在使用不误清），
                // 并消费前台期间到达的 Intent 待办、按期查更新。
                cancelClipboardClear()
                consumePendingAction()
                claimWindowIntent()
                checkUpdatesInBackground()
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

    /// 本窗口是否为 key scene（多窗口时待办只由 key 窗口消费，
    /// 确认框不弹到后台窗口）。
    private var isKeyScene: Bool {
        guard let sceneID else { return false }
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains {
                $0.session.persistentIdentifier == sceneID
                    && $0.windows.contains { $0.isKeyWindow }
            }
    }

    /// 自动查更新（默认关）：开启时/回前台时按 6 小时间隔检查，
    /// 发现新版发本地通知，同版本只提醒一次；在途去重。
    private func checkUpdatesInBackground() {
        guard state.settings.autoCheckUpdatesEnabled,
              !updateCheckInFlight else { return }
        let lastKey = "freeshell.lastUpdateCheckAt"
        let last = UserDefaults.standard.double(forKey: lastKey)
        guard Date().timeIntervalSince1970 - last > 6 * 3600 else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970,
                                  forKey: lastKey)
        updateCheckInFlight = true
        Task {
            defer { updateCheckInFlight = false }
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

    /// 快捷指令/控制中心/小组件待执行动作：绑定主机与来源、
    /// 先确认再派发。应用锁未解锁/非 key 窗口/已有确认框时
    /// 不消费（待办留在共享区，解锁/切回后由轮询再处理）。
    private func consumePendingAction() {
        if state.settings.appLockEnabled && !unlocked { return }
        guard scenePhase == .active, isKeyScene,
              pendingActionConfirm == nil else { return }
        // 小组件/Live Activity 断开待办优先：只断开，绝不误连。
        if let action = LiveActivityManager.shared.consumePendingWidgetAction(),
           action.kind == .disconnect,
           let uuid = UUID(uuidString: action.hostID),
           let session = sessions.sessions.first(where: { $0.host.id == uuid }) {
            Task { await sessions.closeSession(session) }
            return
        }
        guard let action = SharedSettings.consumePendingAction(),
              let uuid = UUID(uuidString: action.hostID),
              state.host(id: uuid) != nil else { return }
        let command = action.command.flatMap {
            $0.isEmpty ? nil : String($0.prefix(8192))
        }
        presentPendingAction(PendingTerminalAction(
            hostID: uuid, command: command, source: .external))
    }

    private func handleDeepLink(_ url: URL) {
        // freeshell://host/<uuid>、connect/<uuid>，或 run/<uuid>?command=…
        guard url.scheme == "freeshell" else { return }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let last = parts.last, let uuid = UUID(uuidString: last),
              state.host(id: uuid) != nil else { return }
        var command: String?
        if url.host == "run",
           let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
               .queryItems?.first(where: { $0.name == "command" })?.value,
           !value.isEmpty {
            command = String(value.prefix(8192))
        }
        let action = PendingTerminalAction(hostID: uuid, command: command,
                                           source: .deepLink)
        if state.settings.appLockEnabled && !unlocked {
            deferredAction = action
            return
        }
        presentPendingAction(action)
    }

    /// 呈现外部动作确认：过期/主机已删直接丢弃并提示，
    /// 不静默执行也不静默吞掉。
    private func presentPendingAction(_ action: PendingTerminalAction) {
        guard !action.isExpired(), state.host(id: action.hostID) != nil else {
            showPendingExpired = true
            return
        }
        pendingActionConfirm = PendingActionConfirmItem(action: action)
    }

    private func pendingActionAlert(_ action: PendingTerminalAction) -> Alert {
        let host = state.host(id: action.hostID)
        let hostName = host.map {
            $0.name.isEmpty ? $0.hostname : $0.name
        } ?? action.hostID.uuidString
        let endpoint = host.map { "\($0.hostname):\($0.port)" } ?? "-"
        let source = languageManager.t(
            "deeplink.source.\(action.source.rawValue)")
        let message: String
        if let command = action.command, !command.isEmpty {
            message = languageManager.tf(
                "deeplink.confirm.command.message",
                hostName, endpoint, source, command)
        } else {
            message = languageManager.tf(
                "deeplink.confirm.message", hostName, endpoint, source)
        }
        return Alert(
            title: Text(languageManager.t("deeplink.confirm.title")),
            message: Text(message),
            primaryButton: .default(
                Text(languageManager.t("common.confirm"))) {
                // 确认时复核过期与主机绑定（确认框停留期间可能过期/删主机）。
                guard action.isValid(for: action.hostID),
                      state.host(id: action.hostID) != nil else {
                    showPendingExpired = true
                    return
                }
                state.pendingCommand = action.command
                state.pendingDeepLinkHostID = action.hostID
            },
            secondaryButton: .cancel(
                Text(languageManager.t("common.cancel"))))
    }

    /// 剪贴板自动清除：只在进后台时计时，回前台/改设置取消
    /// 旧计时重排；清除前校验 changeCount，用户新复制不误清。
    private func scheduleClipboardClear() {
        cancelClipboardClear()
        let seconds = state.settings.clipboardAutoClearSeconds
        guard seconds > 0, UIPasteboard.general.hasStrings else { return }
        let changeCount = UIPasteboard.general.changeCount
        let workItem = DispatchWorkItem {
            if UIPasteboard.general.changeCount == changeCount {
                UIPasteboard.general.string = ""
            }
        }
        clipboardClearWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds),
                                      execute: workItem)
    }

    private func cancelClipboardClear() {
        clipboardClearWorkItem?.cancel()
        clipboardClearWorkItem = nil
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
        .onChange(of: sessions.splitSessionID) { splitID in
            // 分屏关闭/换会话后焦点不指向不存在的窗格。
            if splitID == nil {
                focusedPaneID = nil
            } else if focusedPaneID != sessions.activeSessionID,
                      focusedPaneID != splitID {
                focusedPaneID = sessions.activeSessionID
            }
        }
        .onChange(of: sessions.sessions.count) { _ in
            if let focusedPaneID,
               sessions.session(id: focusedPaneID) == nil {
                self.focusedPaneID = sessions.activeSessionID
            }
            sessions.refreshBroadcastState()
        }
    }

    /// 意图打开会话的隐藏导航链接（列表行点击走行内 NavigationLink）。
    @ViewBuilder
    private var sessionNavigationLink: some View {
        if let session = sessions.session(id: selectedSessionID) {
            NavigationLink(
                destination: TerminalScreen(session: session)
                    .id(session.id)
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
            Button(action: {
                if sessions.broadcastEnabled {
                    sessions.broadcastEnabled = false
                } else if sessions.broadcastTargetCount >= 2 {
                    sessions.broadcastEnabled = true
                }
            }) {
                HStack(spacing: 4) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                    if sessions.broadcastEnabled {
                        // 窄屏只留计数，避免警告长文案挤压导航栏
                        // 监控/文件胶囊与标题；完整文案走无障碍标签
                        // 与状态栏红色警告条。
                        Text(sizeClass == .compact
                             ? "\(sessions.broadcastTargetCount)"
                             : lm.tf("terminal.broadcast.warning",
                                     sessions.broadcastTargetCount))
                            .font(.caption.bold())
                    }
                }
                .foregroundColor(sessions.broadcastEnabled ? .red : .accentColor)
                .accessibilityLabel(sessions.broadcastEnabled
                    ? lm.tf("terminal.broadcast.warning",
                            sessions.broadcastTargetCount)
                    : lm.t("terminal.broadcast.on"))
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
        // 焦点确定化：focusedPaneID 未定/失效时以主窗格为焦点，
        // 不再出现「两窗格都算焦点」的瞬间（双键盘条、双双抢
        // 第一响应者与 PTY 尺寸）；onAppear 再落盘该焦点。
        let effectiveFocusedID =
            (focusedPaneID == primary.id || focusedPaneID == secondary.id)
            ? focusedPaneID! : primary.id
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(lm.t("terminal.split.title")).font(.caption.bold())
                Spacer()
                // 窄屏（折叠竖屏/分屏小窗）交换/关闭收为图标，
                // 给导航栏监控/文件胶囊与标题留空间；宽屏文字。
                if sizeClass == .compact {
                    Button(action: swapSplitPanes) {
                        Image(systemName: "arrow.left.arrow.right")
                    }
                    .accessibilityLabel(lm.t("terminal.split.swap"))
                    Button(action: { sessions.splitSessionID = nil }) {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel(lm.t("terminal.split.close"))
                } else {
                    Button(lm.t("terminal.split.swap"),
                           action: swapSplitPanes)
                        .font(.caption)
                    Button(lm.t("terminal.split.close")) {
                        sessions.splitSessionID = nil
                    }
                    .font(.caption)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.secondary.opacity(0.1))
            GeometryReader { geo in
                let sideBySide = geo.size.width >= 680
                    && geo.size.width >= geo.size.height * 0.85
                // 两窗格恒为 ZStack 的同两个子视图、只改 frame/
                // offset：旋转/折叠展开/Stage Manager 拖拽跨过
                // 并排阈值时不重建 TerminalScreen（查找/字号/
                // 弹窗/键盘条状态不丢、输出不重放），只换布局。
                ZStack(alignment: .topLeading) {
                    splitPane(primary, focusedID: effectiveFocusedID)
                        .frame(width: sideBySide
                               ? (geo.size.width - 1) / 2 : geo.size.width,
                               height: sideBySide
                               ? geo.size.height
                               : (geo.size.height - 1) / 2)
                    Rectangle()
                        .fill(Color.secondary.opacity(0.35))
                        .frame(width: sideBySide ? 1 : geo.size.width,
                               height: sideBySide ? geo.size.height : 1)
                        .offset(x: sideBySide
                                ? (geo.size.width - 1) / 2 : 0,
                                y: sideBySide
                                ? 0 : (geo.size.height - 1) / 2)
                        .allowsHitTesting(false)
                    splitPane(secondary, focusedID: effectiveFocusedID)
                        .frame(width: sideBySide
                               ? (geo.size.width - 1) / 2 : geo.size.width,
                               height: sideBySide
                               ? geo.size.height
                               : (geo.size.height - 1) / 2)
                        .offset(x: sideBySide
                                ? (geo.size.width + 1) / 2 : 0,
                                y: sideBySide
                                ? 0 : (geo.size.height + 1) / 2)
                }
            }
        }
        .onAppear {
            if focusedPaneID != primary.id, focusedPaneID != secondary.id {
                focusedPaneID = primary.id
            }
        }
    }

    private func swapSplitPanes() {
        let old = sessions.activeSessionID
        sessions.activeSessionID = sessions.splitSessionID
        sessions.splitSessionID = old
    }

    private func splitPane(_ session: TerminalSession,
                           focusedID: UUID) -> some View {
        let isFocused = focusedID == session.id
        return TerminalScreen(
            session: session,
            showsKeyboardBar: TerminalKeyboardBarVisibility
                .splitPaneShowsKeyboardBar(focusedPaneID: focusedID,
                                           paneID: session.id),
            // 只有焦点窗格声明导航栏（标题+监控/文件/菜单一份），
            // 非焦点窗格不声明，避免导航项合并重复与拥挤。
            showsNavigationBarItems: isFocused,
            // paneID 不下发：每窗格用自身唯一 id，同一会话在
            // 另一窗口同时打开时不共用窗格身份抢 PTY 尺寸。
            isFocusedPane: isFocused)
            .id(session.id)
            .environmentObject(state).environmentObject(sessions)
            .environmentObject(lm)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .stroke(Color.accentColor.opacity(
                        isFocused ? 0.55 : 0),
                            lineWidth: 1.5)
                    .allowsHitTesting(false))
            .simultaneousGesture(TapGesture().onEnded {
                // 只切焦点（键盘条/导航按钮归属），不改 active，
                // 避免窗格左右互换。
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
                                .id(session.id)
                                .environmentObject(state)
                                .environmentObject(sessions)
                                .environmentObject(lm)) {
                    // 行视图单独观察会话：状态点/延迟/标题/目录
                    // 随会话 @Published 即时刷新，不等列表重建。
                    SessionRowView(session: session,
                                   isSplit: sessions.splitSessionID == session.id)
                        .environmentObject(state)
                        .environmentObject(lm)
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

struct SessionRowView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var session: TerminalSession
    var isSplit: Bool

    var body: some View {
        let liveHost = state.host(id: session.host.id) ?? session.host
        HStack(spacing: 10) {
            Circle()
                .fill(session.state == .connected ? Color.green : Color.orange)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(liveHost.name.isEmpty
                     ? liveHost.hostname : liveHost.name)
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
                if let pending = session.pendingHostKey {
                    Text(pending.isExpired
                         ? lm.t("hostkey.expired")
                         : lm.t("hostkey.unknown.title"))
                        .font(.caption2.bold())
                        .foregroundColor(.orange)
                }
            }
            Spacer()
            if isSplit {
                Image(systemName: "rectangle.split.2x1")
                    .foregroundColor(.accentColor)
            }
            if session.state == .connected, let ms = session.latencyMs {
                Text("\(Int(ms.rounded())) ms")
                    .font(.caption2).foregroundColor(.secondary)
            }
        }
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
            // 生物识别不可用且无 PIN 时不得自动放行（B02）。
            if KeychainStore.shared.string(for: KeychainStore.pinHashAccount) == nil {
                errorText = lm.t("lock.unavailable")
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
        switch PinVerifier.verify(pin) {
        case .success:
            pin = ""
            onUnlock()
        case .locked(let until):
            let seconds = max(1, Int(until.timeIntervalSinceNow.rounded()))
            errorText = lm.tf("settings.pin.locked", seconds)
            pin = ""
        case .wrong, .notSet:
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
