import SwiftUI
import UIKit
import SwiftTerm
import FreeshellKit

/// 带 ⌘ 快捷键的终端视图：⌘T 新会话、⌘W 关闭、⌘1-9 切会话（外接键盘）。
final class FreeshellTerminalView: TerminalView {
    var onNewSession: (() -> Void)?
    var onCloseSession: (() -> Void)?
    var onSelectSession: ((Int) -> Void)?

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        commands.append(UIKeyCommand(input: "t", modifierFlags: .command,
                                     action: #selector(handleNewSession)))
        commands.append(UIKeyCommand(input: "w", modifierFlags: .command,
                                     action: #selector(handleCloseSession)))
        for digit in 1...9 {
            commands.append(UIKeyCommand(input: String(digit), modifierFlags: .command,
                                         action: #selector(handleSelectSession(_:))))
        }
        return commands
    }

    @objc private func handleNewSession() { onNewSession?() }
    @objc private func handleCloseSession() { onCloseSession?() }
    @objc private func handleSelectSession(_ sender: UIKeyCommand) {
        if let input = sender.input, let digit = Int(input) {
            onSelectSession?(digit - 1)
        }
    }
}

/// SwiftTerm 终端视图包装：输出喂入、输入回调、尺寸变化重算（折叠/横竖屏/分屏）。
struct TerminalRepresentable: UIViewRepresentable {
    var session: TerminalSession
    var theme: TerminalTheme
    var fontSize: Double
    var fontName: String = ""
    var cursorShape: String = "block"
    var cursorBlink: Bool = true
    /// 输入广播回调（多会话广播开启时由父视图转发到其他会话）。
    var onBroadcast: (([UInt8]) -> Void)?
    var onNewSession: (() -> Void)?
    var onCloseSession: (() -> Void)?
    var onSelectSession: ((Int) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    func makeUIView(context: Context) -> FreeshellTerminalView {
        let view = FreeshellTerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        context.coordinator.onBroadcast = onBroadcast
        applyTheme(to: view, coordinator: context.coordinator, force: true)
        view.font = terminalFont(size: fontSize)
        view.inputAccessoryView = nil
        context.coordinator.terminalView = view
        session.terminalView = view
        session.onOutput = { [weak view] bytes in
            view?.feed(byteArray: bytes)
        }
        if !session.outputBuffer.isEmpty {
            view.feed(byteArray: ArraySlice(session.outputBuffer))
        }
        applyCursorStyle(to: view, coordinator: context.coordinator, force: true)
        DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        return view
    }

    func updateUIView(_ view: FreeshellTerminalView, context: Context) {
        context.coordinator.onBroadcast = onBroadcast
        view.onNewSession = onNewSession
        view.onCloseSession = onCloseSession
        view.onSelectSession = onSelectSession
        applyTheme(to: view, coordinator: context.coordinator, force: false)
        applyCursorStyle(to: view, coordinator: context.coordinator, force: false)
        let font = terminalFont(size: fontSize)
        if view.font.pointSize != font.pointSize || view.font.fontName != font.fontName {
            view.font = font
        }
        if session.terminalView !== view {
            session.terminalView = view
            session.onOutput = { [weak view] bytes in
                view?.feed(byteArray: bytes)
            }
        }
    }

    private func terminalFont(size: Double) -> UIFont {
        if !fontName.isEmpty, let font = UIFont(name: fontName, size: CGFloat(size)) {
            return font
        }
        return UIFont.monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
    }

    /// 主题真正应用到已打开会话：
    /// - SwiftTerm iOS 的默认背景由 layer.backgroundColor 绘制，
    ///   只设 nativeBackgroundColor 不更新 layer（旧版主题不生效根因之一）；
    /// - installColors 安装 16 色 ANSI 调色板并清属性缓存强制重绘；
    /// - 光标色与光标内文字色一并设置。仅主题变化时执行，避免冲掉 OSC 配色。
    private func applyTheme(to view: TerminalView, coordinator: Coordinator, force: Bool) {
        guard force || coordinator.appliedTheme != theme else { return }
        coordinator.appliedTheme = theme
        view.installColors(theme.ansiColors)
        view.nativeBackgroundColor = theme.background
        view.nativeForegroundColor = theme.foreground
        view.backgroundColor = theme.background
        view.layer.backgroundColor = theme.background.cgColor
        view.caretColor = theme.cursor
        view.caretTextColor = theme.background
        view.setNeedsDisplay()
    }

    /// 光标形状/闪烁：经 DECSCUSR 本地序列切换（不发往服务器）。
    private func applyCursorStyle(to view: TerminalView, coordinator: Coordinator, force: Bool) {
        let key = "\(cursorShape)-\(cursorBlink)"
        guard force || coordinator.appliedCursorKey != key else { return }
        coordinator.appliedCursorKey = key
        let code: Int
        switch (cursorShape, cursorBlink) {
        case ("underline", true): code = 3
        case ("underline", false): code = 4
        case ("bar", true): code = 5
        case ("bar", false): code = 6
        case (_, false): code = 2
        default: code = 1
        }
        view.feed(byteArray: ArraySlice(Array("\u{1B}[\(code) q".utf8)))
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let session: TerminalSession
        weak var terminalView: TerminalView?
        var onBroadcast: (([UInt8]) -> Void)?
        var appliedTheme: TerminalTheme?
        var appliedCursorKey: String?
        init(session: TerminalSession) { self.session = session }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            session.resize(cols: newCols, rows: newRows)
        }
        func setTerminalTitle(source: TerminalView, title: String) {
            DispatchQueue.main.async { self.session.title = title }
        }
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            // OSC 7 目录联动：会话层扫描器也会上报，这里双保险。
            if let directory, !directory.isEmpty {
                DispatchQueue.main.async { self.session.currentDirectory = directory }
            }
        }
        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let bytes = Array(data)
            session.send(bytes)
            onBroadcast?(bytes)
        }
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link), url.scheme == "http" || url.scheme == "https" {
                UIApplication.shared.open(url)
            }
        }
        func bell(source: TerminalView) {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
        func clipboardCopy(source: TerminalView, content: Data) {
            if let text = String(data: content, encoding: .utf8) {
                UIPasteboard.general.string = text
            }
        }
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

// MARK: - 键盘条布局（核心键顺序可自定义，设置页共用此定义）

enum KeyboardBarLayout {
    /// 核心键默认顺序（id 列表）。用户自定义顺序存 AppSettings.keyboardBarOrder。
    static let defaultCoreOrder = ["esc", "ctrl", "alt", "tab",
                                   "left", "down", "up", "right", "home", "end"]
    /// 符号行（横向滚动，顺序固定）。
    static let symbolKeys = ["PgUp", "PgDn", "|", "~", "/", "-", "_", ":", ";",
                             "$", "#", "@", "%", "^", "&", "*", "(", ")", "[", "]",
                             "{", "}", "<", ">", "=", "+", "\\", "`", "'", "\"",
                             ",", ".", "?", "!"]

    static func label(for id: String) -> String {
        switch id {
        case "esc": return "Esc"
        case "ctrl": return "Ctrl"
        case "alt": return "Alt"
        case "tab": return "Tab"
        case "left": return "←"
        case "down": return "↓"
        case "up": return "↑"
        case "right": return "→"
        case "home": return "Home"
        case "end": return "End"
        default: return id
        }
    }

    /// 按用户顺序返回核心键 id：过滤未知 id、补齐缺失 id，保证全部可达。
    static func coreOrder(saved: [String]) -> [String] {
        var result = saved.filter { defaultCoreOrder.contains($0) }
        for id in defaultCoreOrder where !result.contains(id) {
            result.append(id)
        }
        return result
    }
}

struct TerminalScreen: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var session: TerminalSession
    /// 在主机详情页内嵌时由父视图提供：切到监控 / 文件分段。独立会话页为 nil，走弹窗。
    var onOpenMonitor: (() -> Void)?
    var onOpenSFTP: (() -> Void)?

    @State private var fontSize: Double = 13
    @State private var pinchBaseFont: Double?
    @State private var ctrlActive = false
    @State private var altActive = false
    @State private var showSnippets = false
    @State private var showBanner = false
    @State private var showFind = false
    @State private var findText = ""
    @State private var findSummary = ""
    @State private var showFontSheet = false
    @State private var showMonitorSheet = false
    @State private var showSFTPSheet = false
    @State private var showDeployKey = false
    @State private var toastText: String?
    @State private var showScrollbackShare = false
    @State private var showShellIntegrationConfirm = false

    var theme: TerminalTheme {
        let liveHost = state.host(id: session.host.id) ?? session.host
        return TerminalTheme.resolved(hostThemeID: liveHost.themeID,
                                      globalThemeID: state.settings.defaultThemeID,
                                      custom: state.settings.customThemes)
    }

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            if let banner = session.loginBannerText, !banner.isEmpty {
                bannerBar
            }
            if showFind {
                findBar
            }
            ZStack(alignment: .bottom) {
                TerminalRepresentable(
                    session: session, theme: theme, fontSize: fontSize,
                    fontName: state.settings.fontName,
                    cursorShape: state.settings.cursorShape,
                    cursorBlink: state.settings.cursorBlink,
                    onBroadcast: { bytes in sessions.broadcast(bytes, from: session) },
                    onNewSession: { newSessionSameHost() },
                    onCloseSession: { Task { await sessions.closeSession(session) } },
                    onSelectSession: { index in
                        if sessions.sessions.indices.contains(index) {
                            sessions.activeSessionID = sessions.sessions[index].id
                        }
                    })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, CGFloat(state.settings.terminalHorizontalPadding))
                    .padding(.bottom, 6)
                    .background(Color(theme.background))
                    .simultaneousGesture(pinchGesture)
                if let toastText {
                    Text(toastText)
                        .font(.caption)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.black.opacity(0.75))
                        .foregroundColor(.white)
                        .cornerRadius(8)
                        .padding(.bottom, 14)
                }
            }
            keyboardBar
        }
        .navigationBarTitle(session.title, displayMode: .inline)
        .navigationBarItems(trailing: HStack(spacing: 16) {
            Button(action: { showSnippets = true }) {
                Image(systemName: "list.bullet.rectangle")
            }
            Menu {
                Button(action: { showFind = true }) {
                    Label(lm.t("terminal.find"), systemImage: "magnifyingglass")
                }
                Button(action: copyLine) {
                    Label(lm.t("terminal.copyline"), systemImage: "doc.on.doc")
                }
                Button(action: { showFontSheet = true }) {
                    Label(lm.t("terminal.fontsize"), systemImage: "textformat.size")
                }
                Button(action: openMonitor) {
                    Label(lm.t("detail.monitor"), systemImage: "chart.bar")
                }
                Button(action: openSFTP) {
                    Label(lm.t("detail.files"), systemImage: "folder")
                }
                Button(action: { showDeployKey = true }) {
                    Label(lm.t("deploykey.title"), systemImage: "key")
                }
                Button(action: { showScrollbackShare = true }) {
                    Label(lm.t("terminal.scrollback.share"), systemImage: "square.and.arrow.up")
                }
                Button(action: newSessionSameHost) {
                    Label(lm.t("terminal.session.new"), systemImage: "plus.rectangle.on.rectangle")
                }
                Button(action: toggleSplit) {
                    Label(lm.t(sessions.splitSessionID == nil
                                ? "terminal.split.open" : "terminal.split.close"),
                          systemImage: "rectangle.split.2x1")
                }
                Button(action: { sessions.broadcastEnabled.toggle() }) {
                    Label(lm.t(sessions.broadcastEnabled
                                ? "terminal.broadcast.off" : "terminal.broadcast.on"),
                          systemImage: "antenna.radiowaves.left.and.right")
                }
                Button(action: { showShellIntegrationConfirm = true }) {
                    Label(lm.t("terminal.shellintegration"), systemImage: "terminal")
                }
                Button(action: dismissKeyboard) {
                    Label(lm.t("terminal.keyboard.dismiss"), systemImage: "keyboard.chevron.compact.down")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        })
        .sheet(isPresented: $showSnippets) {
            SnippetPickerView { command in
                sendInput(Array((command + "\n").utf8))
                showSnippets = false
            }
            .environmentObject(state)
            .environmentObject(lm)
        }
        .sheet(isPresented: $showBanner) {
            bannerSheet
        }
        .sheet(isPresented: $showFontSheet) {
            fontSheet
        }
        .sheet(isPresented: $showMonitorSheet) {
            SessionMonitorSheet(session: session)
                .environmentObject(state).environmentObject(lm)
        }
        .sheet(isPresented: $showSFTPSheet) {
            SessionSFTPSheet(session: session)
                .environmentObject(state).environmentObject(lm)
        }
        .sheet(isPresented: $showScrollbackShare) {
            ShareSheet(items: [scrollbackFileURL()])
        }
        .alert(isPresented: $showShellIntegrationConfirm) {
            Alert(title: Text(lm.t("terminal.shellintegration.title")),
                  message: Text(lm.t("terminal.shellintegration.message")),
                  primaryButton: .default(Text(lm.t("terminal.shellintegration.install"))) {
                      sendInput(Array(ShellIntegration.installCommand.utf8))
                  },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))))
        }
        .sheet(isPresented: $showDeployKey) {
            DeployKeyView(host: session.host)
                .environmentObject(state).environmentObject(lm)
        }
        .onAppear {
            fontSize = session.host.fontSize > 0 ? session.host.fontSize : state.settings.defaultFontSize
            if state.settings.keepScreenAwake {
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .terminalViewControlModifierReset)) { _ in
            ctrlActive = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .terminalViewMetaModifierReset)) { _ in
            altActive = false
        }
    }

    // MARK: - 状态栏 / 登录提示条 / 查找栏

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(session.state == .connected ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(statusText).font(.caption).foregroundColor(.secondary)
                    .lineLimit(2)
                Spacer()
                if case .reconnecting = session.state {
                    Button(lm.t("terminal.reconnect.cancel")) {
                        session.cancelReconnect()
                    }
                    .font(.caption)
                } else if session.state != .connected && session.pendingHostKey == nil {
                    Button(lm.t("terminal.reconnect")) {
                        Task { try? await session.connect(state: state) }
                    }
                    .font(.caption)
                }
            }
            if sessions.broadcastEnabled {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(lm.tf("terminal.broadcast.warning", sessions.broadcastTargetCount))
                        .font(.caption.bold())
                    Spacer()
                    Button(lm.t("terminal.broadcast.off")) {
                        sessions.broadcastEnabled = false
                    }
                    .font(.caption.bold())
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.red)
                .cornerRadius(8)
            }
            if state.settings.latencyHUDEnabled {
                Text(latencyHUDText)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if let kind = session.networkNoticeKind {
                Text(lm.t("terminal.network.changed.\(kind)"))
                    .font(.caption2).foregroundColor(.accentColor)
            }
            if let pending = session.pendingHostKey {
                // 会话层指纹确认：首次连接核对指纹；指纹变更强警告。确认后写入已知主机并重连。
                Text(lm.tf(pending.changed ? "hostkey.changed.message" : "hostkey.unknown.message",
                           pending.hostname, pending.fingerprint))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(pending.changed ? .red : .orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button(lm.t("hostkey.trust")) {
                    Task { try? await session.trustPendingHostKey(state: state) }
                }
                .font(.caption.bold())
                .disabled(session.state == .connecting)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08))
    }

    /// 延迟打点：本地写耗时 / 回显耗时 / exec RTT 三者分开显示。
    private var latencyHUDText: String {
        func fmt(_ value: Double?) -> String {
            value.map { String(format: "%.0fms", $0) } ?? "--"
        }
        return lm.tf("terminal.latency.hud", fmt(session.localWriteMs),
                     fmt(session.echoMs), fmt(session.latencyMs))
    }

    private var statusText: String {
        switch session.state {
        case .connected:
            if let ms = session.latencyMs {
                return lm.tf("terminal.connected.latency", Int(ms.rounded()))
            }
            return lm.t("terminal.connected")
        case .connecting: return lm.t("terminal.connecting")
        case .reconnecting(let attempt):
            if let countdown = session.reconnectCountdown {
                return lm.tf("terminal.reconnecting.countdown", attempt, countdown)
            }
            return lm.tf("terminal.reconnecting", attempt)
        case .disconnected(let message): return message ?? lm.t("terminal.disconnected")
        case .idle: return lm.t("terminal.idle")
        }
    }

    private var bannerBar: some View {
        Button(action: { showBanner = true }) {
            HStack(spacing: 6) {
                Image(systemName: "text.alignleft")
                Text(lm.t("terminal.banner.collapsed"))
                Spacer()
                Image(systemName: "chevron.right").font(.caption2)
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.secondary.opacity(0.12))
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var bannerSheet: some View {
        NavigationView {
            ScrollView {
                Text(session.loginBannerText ?? "")
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .textSelectionCompat()
            }
            .navigationBarTitle(lm.t("terminal.banner.title"), displayMode: .inline)
            .navigationBarItems(
                leading: Button(lm.t("common.close")) { showBanner = false },
                trailing: Button(lm.t("terminal.banner.copy")) {
                    UIPasteboard.general.string = session.loginBannerText ?? ""
                    showToast(lm.t("terminal.copied"))
                })
        }
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundColor(.secondary)
            TextField(lm.t("terminal.find.placeholder"), text: $findText, onCommit: { findNext() })
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .font(.callout)
            if !findSummary.isEmpty {
                Text(findSummary).font(.caption).foregroundColor(.secondary)
            }
            Button(action: findPrevious) {
                Image(systemName: "chevron.up")
            }
            Button(action: findNext) {
                Image(systemName: "chevron.down")
            }
            Button(action: closeFind) {
                Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(UIColor.secondarySystemBackground))
    }

    private func findNext() {
        guard !findText.isEmpty, let view = session.terminalView else { return }
        _ = view.findNext(findText)
        updateFindSummary()
    }

    private func findPrevious() {
        guard !findText.isEmpty, let view = session.terminalView else { return }
        _ = view.findPrevious(findText)
        updateFindSummary()
    }

    private func updateFindSummary() {
        guard let view = session.terminalView else { return }
        let summary = view.searchMatchSummary(findText)
        findSummary = summary.total == 0
            ? lm.t("terminal.find.none")
            : "\(summary.index)/\(summary.total)"
    }

    private func closeFind() {
        session.terminalView?.clearSearch()
        showFind = false
        findSummary = ""
    }

    // MARK: - 字号（捏合 + 滑杆，按主机记住）

    private var pinchGesture: some Gesture {
        MagnificationGesture()
            .onChanged { scale in
                if pinchBaseFont == nil { pinchBaseFont = fontSize }
                let base = pinchBaseFont ?? fontSize
                fontSize = min(24, max(9, (base * Double(scale) * 2).rounded() / 2))
            }
            .onEnded { _ in
                pinchBaseFont = nil
                saveFontSizeForHost()
            }
    }

    private var fontSheet: some View {
        NavigationView {
            Form {
                Section(header: Text(lm.t("terminal.fontsize")),
                        footer: Text(lm.t("terminal.fontsize.footer"))) {
                    HStack {
                        Text("A").font(.system(size: 11))
                        Slider(value: Binding(
                            get: { fontSize },
                            set: { fontSize = ($0 * 2).rounded() / 2 }),
                               in: 9...24, step: 0.5)
                        Text("A").font(.system(size: 20))
                    }
                    Text(lm.tf("settings.fontsize", Int(fontSize.rounded())))
                        .foregroundColor(.secondary)
                }
            }
            .navigationBarTitle(lm.t("terminal.fontsize"), displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.done")) {
                saveFontSizeForHost()
                showFontSheet = false
            })
        }
    }

    private func saveFontSizeForHost() {
        if let idx = state.hosts.firstIndex(where: { $0.id == session.host.id }) {
            state.hosts[idx].fontSize = fontSize
            state.save()
        }
    }

    // MARK: - 终端内入口

    private func openMonitor() {
        if let onOpenMonitor {
            onOpenMonitor()
        } else {
            showMonitorSheet = true
        }
    }

    private func openSFTP() {
        if let onOpenSFTP {
            onOpenSFTP()
        } else {
            showSFTPSheet = true
        }
    }

    private func dismissKeyboard() {
        session.terminalView?.resignFirstResponder()
    }

    /// 复制整行：有选区复制选区，否则复制输出最后一行非空行。
    private func copyLine() {
        if let view = session.terminalView, view.hasActiveSelection {
            let selected = view.selection.getSelectedText()
            if !selected.isEmpty {
                UIPasteboard.general.string = selected
                showToast(lm.t("terminal.copied"))
                return
            }
        }
        let text = TerminalSession.stripANSI(String(decoding: session.outputBuffer, as: UTF8.self))
        let lastLine = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        if let lastLine {
            UIPasteboard.general.string = lastLine
            showToast(lm.t("terminal.copied"))
        }
    }

    private func scrollbackFileURL() -> URL {
        let name = "freeshell-scrollback-\(session.hostDisplayName).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? session.scrollbackText().write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func showToast(_ text: String) {
        toastText = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastText == text { toastText = nil }
        }
    }

    // MARK: - 键盘条

    private var keyboardBar: some View {
        VStack(spacing: 0) {
            // 核心行：弹性等宽，全部键（含 End）始终完整可见，不被切掉。
            HStack(spacing: 5) {
                ForEach(KeyboardBarLayout.coreOrder(saved: state.settings.keyboardBarOrder), id: \.self) { id in
                    coreKey(id)
                }
                Button(action: dismissKeyboard) {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.secondary.opacity(0.15))
                        .cornerRadius(7)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel(lm.t("terminal.keyboard.dismiss"))
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            // 符号行：横向滚动，右缘渐隐 + 箭头提示可滚动。
            ZStack(alignment: .trailing) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(KeyboardBarLayout.symbolKeys, id: \.self) { symbol in
                            keyButton(symbol) { sendSymbol(symbol) }
                        }
                        keyButton("C-c") { sendInput([0x03]) }
                        keyButton("C-d") { sendInput([0x04]) }
                        keyButton("C-z") { sendInput([0x1a]) }
                        keyButton("C-l") { sendInput([0x0c]) }
                        keyButton(lm.t("terminal.paste")) {
                            if let text = UIPasteboard.general.string {
                                sendInput(Array(text.utf8))
                            }
                        }
                        // 给渐隐提示留出滚动余量，最后一键也能完整露出。
                        Color.clear.frame(width: 22, height: 1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                HStack(spacing: 0) {
                    LinearGradient(gradient: Gradient(colors: [
                        Color(UIColor.secondarySystemBackground).opacity(0),
                        Color(UIColor.secondarySystemBackground)]),
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: 26)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.trailing, 3)
                        .background(Color(UIColor.secondarySystemBackground))
                }
                .allowsHitTesting(false)
            }
        }
        .background(Color(UIColor.secondarySystemBackground))
    }

    @ViewBuilder
    private func coreKey(_ id: String) -> some View {
        switch id {
        case "ctrl":
            toggleButton("Ctrl", active: ctrlActive) { setCtrl(!ctrlActive) }
        case "alt":
            toggleButton("Alt", active: altActive) { setAlt(!altActive) }
        case "left", "down", "up", "right":
            RepeatKeyButton(label: KeyboardBarLayout.label(for: id)) {
                sendModified(Array(arrowSequence(id).utf8))
            }
        default:
            keyButton(KeyboardBarLayout.label(for: id), flexible: true, pressDown: true) {
                sendModified(coreSequence(id))
            }
        }
    }

    private func arrowSequence(_ id: String) -> String {
        switch id {
        case "left": return "\u{1b}[D"
        case "down": return "\u{1b}[B"
        case "up": return "\u{1b}[A"
        default: return "\u{1b}[C"
        }
    }

    private func coreSequence(_ id: String) -> [UInt8] {
        switch id {
        case "esc": return [0x1b]
        case "tab": return [0x09]
        case "home": return Array("\u{1b}[H".utf8)
        case "end": return Array("\u{1b}[F".utf8)
        default: return []
        }
    }

    private func sendSymbol(_ symbol: String) {
        switch symbol {
        case "PgUp": sendModified(Array("\u{1b}[5~".utf8))
        case "PgDn": sendModified(Array("\u{1b}[6~".utf8))
        default: sendModified(Array(symbol.utf8))
        }
    }

    /// Ctrl/Alt 粘滞：同步 SwiftTerm 修饰键，软键盘下一个字符也生效；高亮显示。
    private func setCtrl(_ active: Bool) {
        ctrlActive = active
        session.terminalView?.controlModifier = active
    }

    private func setAlt(_ active: Bool) {
        altActive = active
        session.terminalView?.metaModifier = active
    }

    private func sendModified(_ bytes: [UInt8]) {
        var out = bytes
        if ctrlActive, out.count == 1 {
            let byte = out[0]
            if byte >= 0x61 && byte <= 0x7a { out = [byte - 0x60] }
            else if byte >= 0x41 && byte <= 0x5a { out = [byte - 0x40] }
            setCtrl(false)
        }
        if altActive {
            out = [0x1b] + out
            setAlt(false)
        }
        sendInput(out)
    }

    /// 统一输入入口：经 TerminalView.send 触发 SwiftTerm 立即显示窗口
    /// （消除 150ms 窗口外回显被帧率节流延迟），delegate 再转发到会话串行队列。
    private func sendInput(_ bytes: [UInt8]) {
        if let view = session.terminalView {
            view.send(data: ArraySlice(bytes))
        } else {
            session.send(bytes)
            sessions.broadcast(bytes, from: session)
        }
    }

    private func newSessionSameHost() {
        let host = state.host(id: session.host.id) ?? session.host
        Task { _ = try? await sessions.openSession(host: host, state: state) }
    }

    /// 分屏开关：选另一个已连接会话并排显示；没有第二个会话时先新建同主机会话。
    private func toggleSplit() {
        if sessions.splitSessionID != nil {
            sessions.splitSessionID = nil
            return
        }
        if let other = sessions.sessions.first(where: { $0.id != session.id }) {
            sessions.splitSessionID = other.id
            sessions.activeSessionID = session.id
        } else {
            let host = state.host(id: session.host.id) ?? session.host
            Task {
                if let created = try? await sessions.openSession(
                    host: host, state: state, activate: false) {
                    await MainActor.run {
                        sessions.splitSessionID = created.id
                        sessions.activeSessionID = session.id
                    }
                }
            }
        }
    }

    /// 键盘条按键。核心行 pressDown=true 按下即发（消除松开触发的体感延迟）；
    /// 符号行在横向滚动区内保持松开触发，避免滚动时误发。
    @ViewBuilder
    private func keyButton(_ label: String, flexible: Bool = false,
                           pressDown: Bool = false,
                           action: @escaping () -> Void) -> some View {
        let content = Text(label)
            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, flexible ? 2 : 9)
            .padding(.vertical, 7)
            .frame(maxWidth: flexible ? .infinity : nil)
            .background(Color.secondary.opacity(0.15))
            .cornerRadius(7)
            .contentShape(Rectangle())
        if pressDown {
            PressDownKey(content: content, action: action)
        } else {
            Button(action: action) { content }
                .buttonStyle(PlainButtonStyle())
        }
    }

    private func toggleButton(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 2)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
                .background(active ? Color.accentColor : Color.secondary.opacity(0.15))
                .foregroundColor(active ? .white : .primary)
                .cornerRadius(7)
        }
        .buttonStyle(PlainButtonStyle())
    }
}

/// 按下即触发按键：touch-down 立即执行，不等松开。
struct PressDownKey<Content: View>: View {
    var content: Content
    var action: () -> Void
    @State private var pressed = false

    var body: some View {
        content
            .opacity(pressed ? 0.55 : 1)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pressed else { return }
                        pressed = true
                        action()
                    }
                    .onEnded { _ in pressed = false }
            )
    }
}

/// 长按连发按键（方向键）：按下先发一次，停顿后连发，松开停止。
struct RepeatKeyButton: View {
    var label: String
    var action: () -> Void
    @State private var timer: Timer?
    @State private var pressed = false

    var body: some View {
        Text(label)
            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .padding(.horizontal, 2)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(Color.secondary.opacity(pressed ? 0.35 : 0.15))
            .cornerRadius(7)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pressed else { return }
                        pressed = true
                        action()
                        let start = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { _ in
                            timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in
                                action()
                            }
                        }
                        timer = start
                    }
                    .onEnded { _ in
                        pressed = false
                        timer?.invalidate()
                        timer = nil
                    }
            )
    }
}

/// 独立会话页的监控弹窗（主机详情页内直接切分段，不走这里）。
struct SessionMonitorSheet: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var session: TerminalSession
    @StateObject private var monitor = MonitorService()
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            MonitorView(service: monitor, connection: session.connection)
                .navigationBarTitle(lm.t("detail.monitor"), displayMode: .inline)
                .navigationBarItems(trailing: Button(lm.t("common.close")) {
                    presentationMode.wrappedValue.dismiss()
                })
        }
        .onAppear {
            if let connection = session.connection {
                monitor.start(connection: connection, host: session.host, state: state)
            }
        }
        .onDisappear { monitor.stop() }
    }
}

/// 独立会话页的 SFTP 弹窗。
struct SessionSFTPSheet: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var session: TerminalSession
    @StateObject private var sftp = SFTPService()
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            SFTPView(service: sftp, hostID: session.host.id)
                .environmentObject(state)
                .navigationBarTitle(lm.t("detail.files"), displayMode: .inline)
                .navigationBarItems(trailing: Button(lm.t("common.close")) {
                    presentationMode.wrappedValue.dismiss()
                })
        }
        .onAppear {
            if let connection = session.connection {
                Task { await sftp.attach(connection: connection, initialPath: session.currentDirectory) }
            }
        }
    }
}

extension View {
    /// iOS 15+ 文本可选，iOS 14 退化为普通文本。
    @ViewBuilder
    func textSelectionCompat() -> some View {
        if #available(iOS 15.0, *) {
            self.textSelection(.enabled)
        } else {
            self
        }
    }
}
struct SnippetPickerView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    var onPick: (String) -> Void
    @State private var variableValues: [String: String] = [:]
    @State private var pendingSnippet: Snippet?

    var body: some View {
        NavigationView {
            List {
                ForEach(state.snippets) { snippet in
                    Button(action: {
                        let vars = DefaultSnippetEngine().variables(in: snippet.command)
                        if vars.isEmpty {
                            onPick(snippet.command)
                        } else {
                            pendingSnippet = snippet
                            variableValues = Dictionary(uniqueKeysWithValues: vars.map { ($0, "") })
                        }
                    }) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snippet.name).foregroundColor(.primary)
                            if !snippet.detail.isEmpty {
                                Text(snippet.detail).font(.caption).foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Text(snippet.command).font(.caption).foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .navigationBarTitle(lm.t("snippets.title"), displayMode: .inline)
            .sheet(item: $pendingSnippet) { snippet in
                NavigationView {
                    Form {
                        Section(header: Text(snippet.command)) {
                            ForEach(DefaultSnippetEngine().variables(in: snippet.command), id: \.self) { name in
                                HStack {
                                    Text(name)
                                    TextField(name, text: Binding(
                                        get: { variableValues[name] ?? "" },
                                        set: { variableValues[name] = $0 }))
                                        .autocapitalization(.none)
                                        .disableAutocorrection(true)
                                }
                            }
                        }
                        Section {
                            Button(lm.t("common.send")) {
                                onPick(DefaultSnippetEngine().render(snippet.command, values: variableValues))
                                pendingSnippet = nil
                            }
                        }
                    }
                    .navigationBarTitle(snippet.name, displayMode: .inline)
                }
            }
        }
    }
}
