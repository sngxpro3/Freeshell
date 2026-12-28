import SwiftUI
import UIKit
import SwiftTerm
import FreeshellKit

/// SwiftTerm 终端视图包装：输出喂入、输入回调、尺寸变化重算（折叠/横竖屏/分屏）。
struct TerminalRepresentable: UIViewRepresentable {
    var session: TerminalSession
    var theme: TerminalTheme
    var fontSize: Double

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        view.nativeBackgroundColor = theme.background
        view.nativeForegroundColor = theme.foreground
        view.caretColor = theme.cursor
        view.font = UIFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular)
        view.inputAccessoryView = nil
        context.coordinator.terminalView = view
        session.terminalView = view
        session.onOutput = { [weak view] bytes in
            view?.feed(byteArray: bytes)
        }
        if !session.outputBuffer.isEmpty {
            view.feed(byteArray: ArraySlice(session.outputBuffer))
        }
        DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        view.nativeBackgroundColor = theme.background
        view.nativeForegroundColor = theme.foreground
        view.caretColor = theme.cursor
        let font = UIFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular)
        if view.font.pointSize != font.pointSize {
            view.font = font
        }
        if session.terminalView !== view {
            session.terminalView = view
        }
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let session: TerminalSession
        weak var terminalView: TerminalView?
        init(session: TerminalSession) { self.session = session }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            session.resize(cols: newCols, rows: newRows)
        }
        func setTerminalTitle(source: TerminalView, title: String) {
            DispatchQueue.main.async { self.session.title = title }
        }
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            session.send(Array(data))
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

    var theme: TerminalTheme {
        TerminalTheme.theme(id: session.host.themeID.isEmpty ? state.settings.defaultThemeID : session.host.themeID)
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
                TerminalRepresentable(session: session, theme: theme, fontSize: fontSize)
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
                Button(action: dismissKeyboard) {
                    Label(lm.t("terminal.keyboard.dismiss"), systemImage: "keyboard.chevron.compact.down")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        })
        .sheet(isPresented: $showSnippets) {
            SnippetPickerView { command in
                session.send(text: command + "\n")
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
                .environmentObject(lm)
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
                        keyButton("C-c") { session.send([0x03]) }
                        keyButton("C-d") { session.send([0x04]) }
                        keyButton("C-z") { session.send([0x1a]) }
                        keyButton("C-l") { session.send([0x0c]) }
                        keyButton(lm.t("terminal.paste")) {
                            if let text = UIPasteboard.general.string {
                                session.send(text: text)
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
            keyButton(KeyboardBarLayout.label(for: id), flexible: true) {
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
        session.send(out)
    }

    private func keyButton(_ label: String, flexible: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, flexible ? 2 : 9)
                .padding(.vertical, 7)
                .frame(maxWidth: flexible ? .infinity : nil)
                .background(Color.secondary.opacity(0.15))
                .cornerRadius(7)
        }
        .buttonStyle(PlainButtonStyle())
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
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var session: TerminalSession
    @StateObject private var sftp = SFTPService()
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            SFTPView(service: sftp)
                .navigationBarTitle(lm.t("detail.files"), displayMode: .inline)
                .navigationBarItems(trailing: Button(lm.t("common.close")) {
                    presentationMode.wrappedValue.dismiss()
                })
        }
        .onAppear {
            if let connection = session.connection {
                Task { await sftp.attach(connection: connection) }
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
