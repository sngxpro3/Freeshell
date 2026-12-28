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

struct TerminalScreen: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var session: TerminalSession
    @State private var fontSize: Double = 13
    @State private var ctrlActive = false
    @State private var altActive = false
    @State private var showSnippets = false

    var theme: TerminalTheme {
        TerminalTheme.theme(id: session.host.themeID.isEmpty ? state.settings.defaultThemeID : session.host.themeID)
    }

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            TerminalRepresentable(session: session, theme: theme, fontSize: fontSize)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(theme.background))
            keyboardBar
        }
        .navigationBarTitle(session.title, displayMode: .inline)
        .navigationBarItems(trailing: HStack(spacing: 14) {
            Button(action: { fontSize = max(9, fontSize - 1) }) {
                Image(systemName: "textformat.size.smaller")
            }
            Button(action: { fontSize = min(24, fontSize + 1) }) {
                Image(systemName: "textformat.size.larger")
            }
            Button(action: { showSnippets = true }) {
                Image(systemName: "list.bullet.rectangle")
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
        .onAppear {
            fontSize = state.settings.defaultFontSize
            if state.settings.keepScreenAwake {
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(session.state == .connected ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(statusText).font(.caption).foregroundColor(.secondary)
                Spacer()
                if session.state != .connected && session.pendingHostKey == nil {
                    Button(lm.t("terminal.reconnect")) {
                        Task { try? await session.connect(state: state) }
                    }
                    .font(.caption)
                }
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
        case .connected: return lm.t("terminal.connected")
        case .connecting: return lm.t("terminal.connecting")
        case .reconnecting(let attempt): return lm.tf("terminal.reconnecting", attempt)
        case .disconnected(let message): return message ?? lm.t("terminal.disconnected")
        case .idle: return lm.t("terminal.idle")
        }
    }

    private var keyboardBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                keyButton("Esc") { sendModified([0x1b]) }
                toggleButton("Ctrl", active: ctrlActive) { ctrlActive.toggle() }
                toggleButton("Alt", active: altActive) { altActive.toggle() }
                keyButton("Tab") { sendModified([0x09]) }
                keyButton("←") { sendModified(Array("\u{1b}[D".utf8)) }
                keyButton("↓") { sendModified(Array("\u{1b}[B".utf8)) }
                keyButton("↑") { sendModified(Array("\u{1b}[A".utf8)) }
                keyButton("→") { sendModified(Array("\u{1b}[C".utf8)) }
                keyButton("Home") { sendModified(Array("\u{1b}[H".utf8)) }
                keyButton("End") { sendModified(Array("\u{1b}[F".utf8)) }
                keyButton("PgUp") { sendModified(Array("\u{1b}[5~".utf8)) }
                keyButton("PgDn") { sendModified(Array("\u{1b}[6~".utf8)) }
                keyButton("C-c") { session.send([0x03]) }
                keyButton("C-d") { session.send([0x04]) }
                keyButton("C-z") { session.send([0x1a]) }
                keyButton("C-l") { session.send([0x0c]) }
                keyButton("|") { sendModified(Array("|".utf8)) }
                keyButton("/") { sendModified(Array("/".utf8)) }
                keyButton("-") { sendModified(Array("-".utf8)) }
                keyButton("~") { sendModified(Array("~".utf8)) }
                keyButton(lm.t("terminal.paste")) {
                    if let text = UIPasteboard.general.string {
                        session.send(text: text)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(UIColor.secondarySystemBackground))
    }

    private func sendModified(_ bytes: [UInt8]) {
        var out = bytes
        if ctrlActive, out.count == 1 {
            let byte = out[0]
            if byte >= 0x61 && byte <= 0x7a { out = [byte - 0x60] }
            else if byte >= 0x41 && byte <= 0x5a { out = [byte - 0x40] }
            ctrlActive = false
        }
        if altActive {
            out = [0x1b] + out
            altActive = false
        }
        session.send(out)
    }

    private func keyButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.secondary.opacity(0.15))
                .cornerRadius(7)
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func toggleButton(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(active ? Color.accentColor : Color.secondary.opacity(0.15))
                .foregroundColor(active ? .white : .primary)
                .cornerRadius(7)
        }
        .buttonStyle(PlainButtonStyle())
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
