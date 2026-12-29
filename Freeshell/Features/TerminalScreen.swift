import SwiftUI
import UIKit
import Combine
import ImageIO
import SwiftTerm
import FreeshellKit

/// 带 ⌘ 快捷键的终端视图（外接键盘，项12）：⌘N 新窗口打开本会话
/// （不支持多窗口时回退同主机新会话）、⌘T 新会话、⌘W 关闭、
/// ⌘1-9 切会话、⌘F 查找、⌘, 设置、⌘D 分屏、⌘E 片段、
/// ⌘+/⌘-/⌘0 字号。刻意不占用 ⌘C/⌘V/⌘A（SwiftTerm 复制粘贴全选）
/// 与 Ctrl 系终端控制键，互不冲突。
/// 另接管：滚动手感调优、OSC 8 链接点按、长按菜单（复制/粘贴/分享/SFTP）、
/// 查找全部命中高亮覆盖层。选区拖拽手柄为 SwiftTerm 内置（双击选词/三击选行/
/// 长按 Select 后出现，拖动 start/end 手柄经 panSelectionHandler 扩展选区），
/// 这里只统一手柄与选区配色，不重复实现。
final class FreeshellTerminalView: TerminalView {
    var onNewSession: (() -> Void)?
    var onCloseSession: (() -> Void)?
    var onSelectSession: ((Int) -> Void)?
    var onNewWindow: (() -> Void)?
    var onFind: (() -> Void)?
    var onOpenSettings: ((String?) -> Void)?
    var onToggleSplit: (() -> Void)?
    var onSnippets: (() -> Void)?
    var onFontSizeDelta: ((Double) -> Void)?
    var onFontSizeReset: (() -> Void)?
    /// 长按回调（point 为内容坐标）。SwiftTerm 内置长按菜单只有
    /// Copy/Paste/Select/Select All，且 showContextMenu 每次清空 menuItems、
    /// canPerformAction 非 open 无法在应用模块覆写，自定义项（分享/SFTP）
    /// 塞不进去，故禁用内置长按手势、改由宿主弹菜单；无选区时菜单里
    /// 的「选择文本」再走 showStandardContextMenu 保留内置选词流程。
    var onLongPress: ((CGPoint) -> Void)?
    /// 粘贴入口拦截（编辑菜单/Cmd+V/长按菜单/符号行粘贴键统一经
    /// paste(_:) 进来）：宿主做粘贴保护判定后自行发送，不走
    /// SwiftTerm 自带 paste（其 bracketed 包裹与保护确认无法协调）。
    var onPasteRequest: (() -> Void)?

    private let searchOverlay = SearchHighlightOverlayView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureFeel()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureFeel()
    }

    private func configureFeel() {
        // 平滑滚动：TerminalView 本身是 UIScrollView 且按子行偏移绘制。
        // 减速率介于 .normal(0.998) 与 .fast(0.99) 之间，甩动后更快停稳、
        // 不易冲过头；方向锁定防斜向漂移；状态栏点按不跳回顶部；
        // 内容宽恰为 cols×cellW，横向指示条只是噪声，关掉。
        decelerationRate = UIScrollView.DecelerationRate(rawValue: 0.994)
        isDirectionalLockEnabled = true
        scrollsToTop = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = true
        delaysContentTouches = false
        // OSC 8：默认 linkHighlightMode=.hover 时点按判定要求 hover 高亮
        // 命中，触屏永远触发不了 requestOpenLink。.always 让显式链接
        // 常显下划线且点按即开；代价是普通文本 URL（implicit）不再可点
        // （SwiftTerm 该模式下 implicit 永不通过点按判定），故 linkReporting
        // 同步收为 .explicit，避免悬停下划线却点不开的假象。
        linkHighlightMode = .always
        linkReporting = .explicit
        selectionHandleColor = .systemBlue
        // 禁用 SwiftTerm 内置长按（setupGestures 里唯一一个
        // UILongPressGestureRecognizer），换自有长按走宿主菜单。
        for recognizer in gestureRecognizers ?? []
        where recognizer is UILongPressGestureRecognizer {
            recognizer.isEnabled = false
        }
        let longPress = UILongPressGestureRecognizer(
            target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.5
        addGestureRecognizer(longPress)
        searchOverlay.isUserInteractionEnabled = false
        searchOverlay.isHidden = true
        searchOverlay.backgroundColor = .clear
        addSubview(searchOverlay)
    }

    override func paste(_ sender: Any?) {
        if let onPasteRequest {
            onPasteRequest()
        } else {
            super.paste(sender)
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        _ = becomeFirstResponder()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onLongPress?(recognizer.location(in: self))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        positionSearchOverlay()
    }

    override var contentOffset: CGPoint {
        didSet { positionSearchOverlay() }
    }

    /// 覆盖层只覆盖可视区（frame 跟随 contentOffset），避免回滚很长时
    /// 整幅内容尺寸的 backing store 爆内存；绘制时按 cell 坐标换算。
    private func positionSearchOverlay() {
        guard !searchOverlay.isHidden else { return }
        // 字号/行列变化后 cell 几何随之更新，高亮不漂移。
        let size = cellSize
        if searchOverlay.cellSize != size {
            searchOverlay.cellSize = size
            searchOverlay.setNeedsDisplay()
        }
        if knownCols > 0 { searchOverlay.cols = knownCols }
        let frame = CGRect(origin: contentOffset, size: bounds.size)
        if searchOverlay.frame != frame {
            searchOverlay.frame = frame
            searchOverlay.setNeedsDisplay()
        }
        if subviews.last !== searchOverlay {
            bringSubviewToFront(searchOverlay)
        }
    }

    /// 最近一次 sizeChanged 的行列数（Coordinator 写入），供精确反推 cell 尺寸。
    var knownCols = 0
    var knownRows = 0

    /// cell 尺寸：cellDimension 为 SwiftTerm internal。优先用
    /// getOptimalFrameSize()（= cellW×cols, cellH×rows）除以已知行列数
    /// 精确反推——字体推导的微小误差在深回滚处会按行数累积漂移；
    /// 尚无行列数时才按 computeFontDimensions 同法由字体推导兜底。
    var cellSize: CGSize {
        if knownCols > 0, knownRows > 0 {
            let optimal = getOptimalFrameSize()
            if optimal.width > 0, optimal.height > 0 {
                return CGSize(width: optimal.width / CGFloat(knownCols),
                              height: optimal.height / CGFloat(knownRows))
            }
        }
        let scale = max(window?.screen.scale ?? UIScreen.main.scale, 1)
        let width = "W".size(withAttributes: [.font: font]).width
        let height = ceil((font.ascender - font.descender + font.leading) * lineSpacing)
        return CGSize(width: max(1, (width * scale).rounded() / scale),
                      height: max(1, ceil(height * scale) / scale))
    }

    /// 枚举全部命中并高亮。SwiftTerm 无「全部命中位置」公开 API
    /// （search/findAll 均为 internal），但 findNext 会回绕且把命中写进
    /// 公开的 selection，故循环 findNext(scrollToResult:false) 记录
    /// start/end 直到回到起点：用的是其自身 buffer 搜索，位置精确；
    /// 完整一圈后选区与搜索状态恰好恢复到调用前。记录上限与
    /// searchMatchSummary 的 1000 一致；超限/超时则恢复选区到起点
    /// （lastResult 可能陈旧，但下一次 findNext 以当前选区为锚，不受影响）。
    /// - Returns: 排序后的命中、当前命中 1-based 序号、是否截断。
    @discardableResult
    func collectAndHighlightMatches(term: String, limit: Int = 1000)
        -> (total: Int, current: Int, truncated: Bool) {
        guard !term.isEmpty else {
            clearSearchHighlights()
            return (0, 0, false)
        }
        // 锚点必须是真命中（输出刷新后旧选区可能已错位），否则先跳到
        // 下一个真命中作为起点；无命中则清高亮。
        let anchorIsMatch = hasActiveSelection
            && selection.getSelectedText().lowercased() == term.lowercased()
        if !anchorIsMatch {
            guard findNext(term, scrollToResult: false) else {
                clearSearchHighlights()
                return (0, 0, false)
            }
        }
        let initial = (start: selection.start, end: selection.end)
        var matches: [(start: Position, end: Position)] = [initial]
        var truncated = false
        var completedCycle = false
        let deadline = Date().addingTimeInterval(0.3)
        var iterations = 0
        while iterations < 20000 {
            iterations += 1
            guard findNext(term, scrollToResult: false) else { break }
            let match = (start: selection.start, end: selection.end)
            if match.start == initial.start && match.end == initial.end {
                completedCycle = true
                break
            }
            if matches.count < limit {
                matches.append(match)
            } else {
                truncated = true
            }
            if iterations % 64 == 0 && Date() > deadline { break }
        }
        if !completedCycle {
            // 未走完一圈（截断/超时/异常）：选区恢复到起点，
            // 高亮只画已枚举部分。
            truncated = true
            setSelectionRange(start: initial.start, end: initial.end)
        }
        let sorted = matches.sorted {
            ($0.start.row, $0.start.col) < ($1.start.row, $1.start.col)
        }
        let current = (sorted.firstIndex {
            $0.start == initial.start && $0.end == initial.end
        } ?? 0) + 1
        searchOverlay.matches = sorted
        searchOverlay.currentStart = initial.start
        searchOverlay.cellSize = cellSize
        searchOverlay.cols = max(1, Int((contentSize.width / cellSize.width).rounded()))
        searchOverlay.isHidden = sorted.isEmpty
        positionSearchOverlay()
        searchOverlay.setNeedsDisplay()
        return (sorted.count, current, truncated)
    }

    func clearSearchHighlights() {
        searchOverlay.matches = []
        searchOverlay.isHidden = true
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        func add(_ input: String, _ action: Selector) {
            commands.append(UIKeyCommand(input: input, modifierFlags: .command,
                                         action: action))
        }
        add("n", #selector(handleNewWindow))
        add("t", #selector(handleNewSession))
        add("w", #selector(handleCloseSession))
        add("f", #selector(handleFind))
        add(",", #selector(handleOpenSettings))
        add("d", #selector(handleToggleSplit))
        add("e", #selector(handleSnippets))
        add("+", #selector(handleFontBigger))
        add("=", #selector(handleFontBigger))
        add("-", #selector(handleFontSmaller))
        add("0", #selector(handleFontReset))
        for digit in 1...9 {
            commands.append(UIKeyCommand(input: String(digit), modifierFlags: .command,
                                         action: #selector(handleSelectSession(_:))))
        }
        return commands
    }

    @objc private func handleNewWindow() {
        // 门控在宿主：支持多窗口开新窗口，否则回退同主机新会话。
        if let onNewWindow { onNewWindow() } else { onNewSession?() }
    }
    @objc private func handleNewSession() { onNewSession?() }
    @objc private func handleCloseSession() { onCloseSession?() }
    @objc private func handleFind() { onFind?() }
    @objc private func handleOpenSettings() {
        onOpenSettings?(window?.windowScene?.session.persistentIdentifier)
    }
    @objc private func handleToggleSplit() { onToggleSplit?() }
    @objc private func handleSnippets() { onSnippets?() }
    @objc private func handleFontBigger() { onFontSizeDelta?(1) }
    @objc private func handleFontSmaller() { onFontSizeDelta?(-1) }
    @objc private func handleFontReset() { onFontSizeReset?() }
    @objc private func handleSelectSession(_ sender: UIKeyCommand) {
        if let input = sender.input, let digit = Int(input) {
            onSelectSession?(digit - 1)
        }
    }
}

/// 查找命中高亮覆盖层：按 buffer cell 坐标绘制，当前命中更深一档，
/// 其余命中半透明黄。只画与可视行相交的命中。
final class SearchHighlightOverlayView: UIView {
    var matches: [(start: Position, end: Position)] = []
    var currentStart: Position?
    var cellSize = CGSize(width: 1, height: 1)
    var cols = 80

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(),
              cellSize.width > 0, cellSize.height > 0 else { return }
        // frame.origin 即 contentOffset，内容坐标减去它得本地坐标。
        let offset = frame.origin
        let firstRow = Int(offset.y / cellSize.height) - 1
        let lastRow = Int((offset.y + bounds.height) / cellSize.height) + 1
        for match in matches where match.end.row >= firstRow && match.start.row <= lastRow {
            let isCurrent = match.start == currentStart
            context.setFillColor((isCurrent
                ? UIColor.systemOrange.withAlphaComponent(0.55)
                : UIColor.systemYellow.withAlphaComponent(0.38)).cgColor)
            // 跨行命中逐行画段：首行 start.col→行尾，末行 0→end.col。
            for row in match.start.row...match.end.row {
                let fromCol = row == match.start.row ? match.start.col : 0
                let toCol = row == match.end.row ? match.end.col : cols
                guard toCol > fromCol else { continue }
                let cellRect = CGRect(
                    x: CGFloat(fromCol) * cellSize.width - offset.x,
                    y: CGFloat(row) * cellSize.height - offset.y,
                    width: CGFloat(toCol - fromCol) * cellSize.width,
                    height: cellSize.height)
                context.fill(cellRect)
            }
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
    var onNewWindow: (() -> Void)?
    var onFind: (() -> Void)?
    var onOpenSettings: ((String?) -> Void)?
    var onToggleSplit: (() -> Void)?
    var onSnippets: (() -> Void)?
    var onFontSizeDelta: ((Double) -> Void)?
    var onFontSizeReset: (() -> Void)?
    var onLongPress: ((CGPoint) -> Void)?
    /// 新输出到达（查找高亮防抖刷新用）。
    var onOutputActivity: (() -> Void)?
    /// OSC 8 file:// 链接 → 在 SFTP 打开该路径。
    var onOpenFilePath: ((String) -> Void)?
    var onLinkFailed: (() -> Void)?
    var onPasteRequest: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    func makeUIView(context: Context) -> FreeshellTerminalView {
        let view = FreeshellTerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        context.coordinator.onBroadcast = onBroadcast
        context.coordinator.onOpenFilePath = onOpenFilePath
        context.coordinator.onLinkFailed = onLinkFailed
        view.onLongPress = onLongPress
        view.onPasteRequest = onPasteRequest
        wireKeyCommands(view)
        applyTheme(to: view, coordinator: context.coordinator, force: true)
        view.font = terminalFont(size: fontSize)
        view.inputAccessoryView = nil
        context.coordinator.terminalView = view
        session.terminalView = view
        subscribe(view: view, coordinator: context.coordinator)
        if !session.outputBuffer.isEmpty {
            view.feed(byteArray: ArraySlice(session.outputBuffer))
        }
        applyCursorStyle(to: view, coordinator: context.coordinator, force: true)
        DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        return view
    }

    func updateUIView(_ view: FreeshellTerminalView, context: Context) {
        context.coordinator.onBroadcast = onBroadcast
        context.coordinator.onOpenFilePath = onOpenFilePath
        context.coordinator.onLinkFailed = onLinkFailed
        view.onLongPress = onLongPress
        view.onPasteRequest = onPasteRequest
        wireKeyCommands(view)
        applyTheme(to: view, coordinator: context.coordinator, force: false)
        applyCursorStyle(to: view, coordinator: context.coordinator, force: false)
        let font = terminalFont(size: fontSize)
        if view.font.pointSize != font.pointSize || view.font.fontName != font.fontName {
            view.font = font
        }
        // 多窗口同会话：terminalView 指向 key window 的视图，
        // 非焦点窗口的 update 不抢占键盘条/查找目标。
        if view.window?.isKeyWindow == true || session.terminalView == nil {
            session.terminalView = view
        }
        subscribe(view: view, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ view: FreeshellTerminalView,
                                coordinator: Coordinator) {
        coordinator.session.removeOutputSubscriber(coordinator.subscriberID)
        if coordinator.session.terminalView === view {
            coordinator.session.terminalView = nil
        }
    }

    private func wireKeyCommands(_ view: FreeshellTerminalView) {
        view.onNewSession = onNewSession
        view.onCloseSession = onCloseSession
        view.onSelectSession = onSelectSession
        view.onNewWindow = onNewWindow
        view.onFind = onFind
        view.onOpenSettings = onOpenSettings
        view.onToggleSplit = onToggleSplit
        view.onSnippets = onSnippets
        view.onFontSizeDelta = onFontSizeDelta
        view.onFontSizeReset = onFontSizeReset
    }

    /// 输出多路订阅：每个终端视图一份，窗口关闭时 dismantle 注销。
    private func subscribe(view: FreeshellTerminalView, coordinator: Coordinator) {
        let onOutputActivity = onOutputActivity
        session.addOutputSubscriber(coordinator.subscriberID) { [weak view] bytes in
            view?.feed(byteArray: bytes)
            onOutputActivity?()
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
        // 选区/手柄配色跟随主题光标色；滚动指示条按背景明暗选黑白
        //（SwiftTerm 默认 indicatorStyle=.white，浅色主题下看不见）。
        view.selectedTextBackgroundColor = theme.cursor.withAlphaComponent(0.45)
        view.selectedTextForegroundColor = theme.foreground
        view.selectionHandleColor = theme.cursor
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        theme.background.getRed(&red, green: &green, blue: &blue, alpha: nil)
        let luminance = 0.299 * red + 0.587 * green + 0.114 * blue
        view.indicatorStyle = luminance > 0.5 ? .black : .white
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
        let subscriberID = UUID()
        weak var terminalView: TerminalView?
        var onBroadcast: (([UInt8]) -> Void)?
        var onOpenFilePath: ((String) -> Void)?
        var onLinkFailed: (() -> Void)?
        var appliedTheme: TerminalTheme?
        var appliedCursorKey: String?
        init(session: TerminalSession) { self.session = session }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            if let view = source as? FreeshellTerminalView {
                view.knownCols = newCols
                view.knownRows = newRows
            }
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
        /// OSC 8 点按（linkHighlightMode=.always 后触屏可达）：
        /// http/https/mailto/tel/sms 交系统打开；file:// 转 SFTP 打开
        /// 该路径；其余 scheme 一律不打开（远端输出不可信，防任意
        /// URL scheme 跳转），并提示失败。
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let url = URL(string: link), let scheme = url.scheme?.lowercased() else {
                onLinkFailed?()
                return
            }
            switch scheme {
            case "http", "https", "mailto", "tel", "sms":
                UIApplication.shared.open(url) { [weak self] success in
                    if !success { self?.onLinkFailed?() }
                }
            case "file":
                let path = url.path.removingPercentEncoding ?? url.path
                if path.isEmpty {
                    onLinkFailed?()
                } else {
                    onOpenFilePath?(path)
                }
            default:
                onLinkFailed?()
            }
        }
        func bell(source: TerminalView) {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
        // OSC 52 / OSC 1337 已在会话层扫描器解析并从字节流剥离，
        // 设置开关与大小限制都在那里执行；SwiftTerm 自带回调若再
        // 写剪贴板会绕过开关与上限，故这里一律不处理（查询响应
        // 同样只由扫描器路径按开关回送）。
        func clipboardCopy(source: TerminalView, content: Data) {}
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

/// 按机型记忆的终端/键盘条布局偏好：以「设备型号 + 屏幕尺寸」为 key
/// 存 UserDefaults，换机/分屏尺寸变化互不串扰。系统键盘高度本身不可
/// 设置恢复，只记录并用于首次决定命令条默认显隐；真正恢复的是字号
///（主机未单独设字号时）与键盘条行数（命令条/符号行显隐）。
struct TerminalDevicePrefs: Codable {
    var fontSize: Double?
    var commandBarVisible: Bool?
    var symbolRowVisible: Bool?
    var keyboardHeight: Double?

    static var storageKey: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let model = withUnsafeBytes(of: &systemInfo.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let bounds = UIScreen.main.bounds
        let width = Int(max(bounds.width, bounds.height))
        let height = Int(min(bounds.width, bounds.height))
        return "freeshell.devicePrefs.\(model).\(width)x\(height)"
    }

    static func load() -> TerminalDevicePrefs {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let prefs = try? JSONDecoder().decode(TerminalDevicePrefs.self, from: data)
        else { return TerminalDevicePrefs() }
        return prefs
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

/// 待确认粘贴（粘贴保护预览 sheet 的 item）。
struct PendingPaste: Identifiable {
    let id = UUID()
    var text: String
    var assessment: PasteGuard.Assessment
}

struct TerminalScreen: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var sessions: SessionManager
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var session: TerminalSession
    /// 在主机详情页内嵌时由父视图提供：切到监控 / 文件分段。独立会话页为 nil，走弹窗。
    var onOpenMonitor: (() -> Void)?
    var onOpenSFTP: (() -> Void)?
    /// 分屏非焦点窗格隐藏键盘条（项12），默认显示。
    var showsKeyboardBar: Bool = true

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
    // 长按菜单 / 分享 / SFTP 定向打开
    @State private var showTermMenu = false
    @State private var termMenuPoint = CGPoint.zero
    @State private var termMenuSelection = ""
    @State private var showSelectionShare = false
    @State private var sftpInitialPath: String?
    // 键盘条进化：命令条/符号行显隐（按机型记忆）、最近片段
    @State private var devicePrefs = TerminalDevicePrefs()
    @State private var showCommandBar = false
    @State private var showSymbolRow = true
    @State private var recentSnippetIDs: [String] = []
    @State private var findRefreshWorkItem: DispatchWorkItem?
    // 粘贴保护预览 / 内联图片详情
    @State private var pendingPaste: PendingPaste?
    @State private var selectedImageEntry: TerminalImageEntry?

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
                    },
                    onNewWindow: { openInNewWindow() },
                    onFind: { showFind = true },
                    onOpenSettings: { sceneID in
                        var info: [String: Any] = [:]
                        if let sceneID { info["sceneID"] = sceneID }
                        NotificationCenter.default.post(
                            name: .freeshellOpenSettings, object: nil,
                            userInfo: info)
                    },
                    onToggleSplit: { toggleSplit() },
                    onSnippets: { showSnippets = true },
                    onFontSizeDelta: { delta in
                        fontSize = min(24, max(9, fontSize + delta))
                        saveFontSizeForHost()
                    },
                    onFontSizeReset: {
                        fontSize = state.settings.defaultFontSize
                        saveFontSizeForHost()
                    },
                    onLongPress: { point in presentTermMenu(at: point) },
                    onOutputActivity: { scheduleFindRefresh() },
                    onOpenFilePath: { path in openSFTPPath(path) },
                    onLinkFailed: { showToast(lm.t("term.link.failed")) },
                    onPasteRequest: { requestPaste() })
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
            if !session.inlineImages.isEmpty {
                inlineImageStrip
            }
            // 快捷菜单只挂载一份（v1.0.7 修重复两遍）：判定走
            // TerminalKeyboardBarVisibility，分屏非焦点窗格为 0 份。
            if TerminalKeyboardBarVisibility.isVisible(
                showsKeyboardBar: showsKeyboardBar) {
                keyboardBar
            }
        }
        .navigationBarTitle(session.title, displayMode: .inline)
        .navigationBarItems(trailing: HStack(spacing: 12) {
            // SFTP 主入口外置右上方（v1.0.7）：图标+文字胶囊，
            // 不只藏在大菜单里；点按直达当前会话 SFTP（OSC 7 目录）。
            Button(action: openSFTP) {
                HStack(spacing: 4) {
                    Image(systemName: "folder.fill")
                    Text(lm.t("sftp.entry")).font(.caption.bold())
                }
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.16))
                .cornerRadius(999)
            }
            .accessibilityLabel(lm.t("sftp.entry"))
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
                if WindowIntentStore.supportsMultipleWindows {
                    Button(action: openInNewWindow) {
                        Label(lm.t("window.open.session"),
                              systemImage: "rectangle.on.rectangle")
                    }
                    Button(action: {
                        WindowIntentStore.open(.host(session.host.id))
                    }) {
                        Label(lm.t("window.open.host"),
                              systemImage: "plus.rectangle.on.rectangle")
                    }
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
                Button(action: { setCommandBarVisible(!showCommandBar) }) {
                    Label(lm.t(showCommandBar
                                ? "kbd.commandbar.hide" : "kbd.commandbar.show"),
                          systemImage: "command")
                }
                Button(action: { setSymbolRowVisible(!showSymbolRow) }) {
                    Label(lm.t(showSymbolRow
                                ? "kbd.symbolrow.hide" : "kbd.symbolrow.show"),
                          systemImage: "textformat.abc")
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
                recordRecentSnippet(command: command)
                sendInput(Array((command + "\n").utf8))
                showSnippets = false
            }
            .environmentObject(state)
            .environmentObject(lm)
        }
        .sheet(item: $pendingPaste) { pending in
            pastePreviewSheet(pending)
        }
        .sheet(item: $selectedImageEntry) { entry in
            InlineImageDetailView(entry: entry) {
                session.removeInlineImage(id: entry.id)
                selectedImageEntry = nil
            }
            .environmentObject(lm)
        }
        .sheet(isPresented: $showSelectionShare) {
            ShareSheet(items: [termMenuSelection])
        }
        .actionSheet(isPresented: $showTermMenu) { termMenuSheet }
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
            SessionSFTPSheet(session: session, initialPath: sftpInitialPath)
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
            // 按机型恢复：字号（主机单独设过则以主机为准）与键盘条行数。
            devicePrefs = TerminalDevicePrefs.load()
            fontSize = session.host.fontSize > 0
                ? session.host.fontSize
                : (devicePrefs.fontSize ?? state.settings.defaultFontSize)
            if let visible = devicePrefs.commandBarVisible {
                showCommandBar = visible
            } else if let keyboardHeight = devicePrefs.keyboardHeight {
                // 首次：键盘较矮（大屏/横屏）时默认展开命令条。
                showCommandBar = keyboardHeight < Double(UIScreen.main.bounds.height) * 0.42
            }
            showSymbolRow = devicePrefs.symbolRowVisible ?? true
            recentSnippetIDs = UserDefaults.standard
                .stringArray(forKey: "freeshell.kbd.recentSnippetIDs") ?? []
            if state.settings.keepScreenAwake {
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            findRefreshWorkItem?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { note in
            // 记录本机键盘高度（系统高度不可恢复，仅作布局记忆/默认行数依据）。
            if let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
               abs((devicePrefs.keyboardHeight ?? 0) - Double(frame.height)) > 1 {
                devicePrefs.keyboardHeight = Double(frame.height)
                devicePrefs.save()
            }
        }
        .onReceive(session.$lastNotice.compactMap { $0 }) { notice in
            showToast(notice.text)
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
            if session.restoredPendingReconnect {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                    Text(lm.t("session.restore.banner"))
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(lm.t("terminal.reconnect")) {
                        Task { try? await session.connect(state: state) }
                    }
                    .font(.caption.bold())
                }
                .foregroundColor(.orange)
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
                Text(pending.changed
                           ? lm.tf("hostkey.changed.compare", pending.hostname,
                                   pending.expectedFingerprint ?? "-", pending.fingerprint)
                           : lm.tf("hostkey.unknown.message",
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
        .fsContentWidth(1100)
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
        .onChange(of: findText) { _ in
            // 词变了旧高亮/计数即失效，清掉等下一次查找重建。
            findSummary = ""
            (session.terminalView as? FreeshellTerminalView)?.clearSearchHighlights()
        }
    }

    private func findNext() {
        guard !findText.isEmpty, let view = session.terminalView else { return }
        _ = view.findNext(findText)
        refreshFindHighlights()
    }

    private func findPrevious() {
        guard !findText.isEmpty, let view = session.terminalView else { return }
        _ = view.findPrevious(findText)
        refreshFindHighlights()
    }

    /// 枚举并高亮全部命中（当前命中深一档），计数与高亮同源；
    /// 枚举不可用（无命中）时回退 SwiftTerm 自带计数。
    private func refreshFindHighlights() {
        guard let view = session.terminalView as? FreeshellTerminalView else { return }
        let result = view.collectAndHighlightMatches(term: findText)
        if result.total == 0 {
            findSummary = lm.t("terminal.find.none")
        } else {
            findSummary = "\(result.current)/\(result.total)\(result.truncated ? "+" : "")"
        }
    }

    /// 查找打开期间新输出会让命中位置漂移：防抖后以当前选区为锚
    /// 重新枚举高亮（不滚动视图、不打断阅读）。
    private func scheduleFindRefresh() {
        guard showFind, !findText.isEmpty else { return }
        findRefreshWorkItem?.cancel()
        let workItem = DispatchWorkItem { refreshFindHighlights() }
        findRefreshWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: workItem)
    }

    private func closeFind() {
        findRefreshWorkItem?.cancel()
        if let view = session.terminalView as? FreeshellTerminalView {
            view.clearSearchHighlights()
        }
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
        // 同时记为本机字号偏好：新主机/未单独设字号的主机按此恢复。
        devicePrefs.fontSize = fontSize
        devicePrefs.save()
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
        sftpInitialPath = nil
        if let onOpenSFTP {
            onOpenSFTP()
        } else {
            showSFTPSheet = true
        }
    }

    /// 在 SFTP 打开指定路径（长按选中路径 / OSC 8 file://）。
    /// 弹窗模式走 initialPath 参数；内嵌分段模式回调无路径参数，
    /// 借 session.currentDirectory 传递（下一次 OSC 7 上报会校正）。
    private func openSFTPPath(_ path: String) {
        if let onOpenSFTP {
            session.currentDirectory = path
            onOpenSFTP()
        } else {
            sftpInitialPath = path
            showSFTPSheet = true
        }
    }

    // MARK: - 长按菜单（复制/粘贴/分享/在 SFTP 打开）

    private func presentTermMenu(at point: CGPoint) {
        termMenuPoint = point
        if let view = session.terminalView, view.hasActiveSelection {
            termMenuSelection = view.selection.getSelectedText()
        } else {
            termMenuSelection = ""
        }
        showTermMenu = true
    }

    private var termMenuSheet: ActionSheet {
        var buttons: [ActionSheet.Button] = []
        let selection = termMenuSelection
        if !selection.isEmpty {
            buttons.append(.default(Text(lm.t("term.menu.copy"))) {
                UIPasteboard.general.string = selection
                showToast(lm.t("terminal.copied"))
            })
            buttons.append(.default(Text(lm.t("term.menu.share"))) {
                showSelectionShare = true
            })
            if let target = Self.sftpTarget(selectedText: selection,
                                             cwd: session.currentDirectory) {
                buttons.append(.default(Text(lm.t("term.menu.openSFTPPath"))) {
                    openSFTPPath(target)
                })
            }
        } else {
            // 无选区：借 SwiftTerm 标准菜单完成选词（其内部 lastLongSelect
            // 只有走 showStandardContextMenu 才会正确设置）。
            buttons.append(.default(Text(lm.t("term.menu.select"))) {
                session.terminalView?.showStandardContextMenu(at: termMenuPoint)
            })
        }
        buttons.append(.default(Text(lm.t("term.menu.paste"))) {
            // 统一走粘贴保护入口（与符号行粘贴键、Cmd+V 一致）。
            session.terminalView?.becomeFirstResponder()
            requestPaste()
        })
        buttons.append(.default(Text(lm.t("term.menu.selectall"))) {
            session.terminalView?.selectAll(nil)
        })
        if selection.isEmpty || Self.sftpTarget(selectedText: selection,
                                                cwd: session.currentDirectory) == nil {
            if let cwd = session.currentDirectory, !cwd.isEmpty {
                buttons.append(.default(Text(lm.t("term.menu.openSFTPCwd"))) {
                    openSFTPPath(cwd)
                })
            }
        }
        buttons.append(.cancel(Text(lm.t("common.cancel"))))
        let title = selection.isEmpty
            ? lm.t("term.menu.title")
            : String(selection.prefix(60))
        return ActionSheet(title: Text(title), buttons: buttons)
    }

    /// 选中文本像路径时解析为 SFTP 目标目录：去引号/尾随标点，
    /// 相对路径按 OSC 7 cwd 拼接并词法归一，~/ 转相对家目录，
    /// 末段带扩展名视为文件打开其父目录（SFTP attach 打开文件路径
    /// 会失败回退家目录，父目录更接近意图）。不像路径返回 nil。
    static func sftpTarget(selectedText: String, cwd: String?) -> String? {
        var text = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("\n"), !text.contains(" ") else { return nil }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()[]{}<>"))
        while let last = text.last, ",;:".contains(last) { text.removeLast() }
        let looksLikePath = text.hasPrefix("/") || text.hasPrefix("~/")
            || text.hasPrefix("./") || text.hasPrefix("../") || text.contains("/")
        guard looksLikePath else { return nil }
        var path: String
        if text.hasPrefix("~/") {
            path = String(text.dropFirst(2))
        } else if text.hasPrefix("/") {
            path = text
        } else if let cwd, !cwd.isEmpty {
            path = cwd.hasSuffix("/") ? cwd + text : cwd + "/" + text
        } else {
            path = text
        }
        // 词法归一 ./ 与 ../（不访问远端）。
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { _ = parts.popLast(); continue }
            parts.append(String(part))
        }
        let isAbsolute = path.hasPrefix("/")
        var normalized = (isAbsolute ? "/" : "") + parts.joined(separator: "/")
        if normalized.isEmpty { normalized = isAbsolute ? "/" : "." }
        // 末段像文件（带扩展名且非 . / ..）→ 打开父目录。
        if let last = parts.last, last.contains("."),
           !last.hasPrefix("."), parts.count > 1 {
            parts.removeLast()
            normalized = (isAbsolute ? "/" : "") + parts.joined(separator: "/")
            if normalized.isEmpty { normalized = isAbsolute ? "/" : "." }
        }
        return normalized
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

    // MARK: - 粘贴保护（多行/危险先预览确认，单行普通不打扰）

    /// 全部粘贴入口（符号行粘贴键、长按菜单、编辑菜单/Cmd+V 经
    /// FreeshellTerminalView.paste 拦截）统一到这里判定。
    private func requestPaste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showToast(lm.t("paste.empty"))
            return
        }
        let assessment = PasteGuard.assess(text)
        if state.settings.pasteProtectionEnabled,
           assessment.requiresConfirmation {
            pendingPaste = PendingPaste(text: text, assessment: assessment)
        } else {
            performPaste(text)
        }
    }

    /// 真正发送粘贴内容：设置开启且远端已启用 DECSET 2004 时
    /// bracketed 包裹（防逐行执行、剥伪造终止符），否则原样发送。
    /// 经 sendInput 走 TerminalView.send，广播行为与旧 paste 一致。
    private func performPaste(_ text: String) {
        let bracketed = state.settings.bracketedPasteEnabled
            && session.bracketedPasteActive
        sendInput(PasteGuard.encodeForTerminal(text, bracketed: bracketed))
    }

    private func pasteReasonText(_ reason: PasteGuard.Reason) -> String {
        switch reason {
        case .multiline(let lineCount):
            return lm.tf("paste.confirm.multiline", lineCount)
        case .trailingNewline:
            return lm.t("paste.confirm.trailing")
        case .dangerous(let patterns):
            return lm.tf("paste.confirm.dangerous",
                         patterns.joined(separator: ", "))
        case .controlCharacters:
            return lm.t("paste.confirm.control")
        case .veryLarge(let characterCount):
            return lm.tf("paste.confirm.large", characterCount)
        }
    }

    private func pastePreviewSheet(_ pending: PendingPaste) -> some View {
        let bracketed = state.settings.bracketedPasteEnabled
            && session.bracketedPasteActive
        return NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(pending.assessment.reasons.enumerated()),
                        id: \.offset) { pair in
                    Label(pasteReasonText(pair.element),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundColor(pending.assessment.isDangerous
                                         ? .red : .orange)
                }
                ScrollView {
                    Text(String(pending.text.prefix(4000)))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelectionCompat()
                }
                .padding(10)
                .background(Color(UIColor.secondarySystemBackground))
                .cornerRadius(8)
                if pending.text.count > 4000 {
                    Text(lm.tf("paste.confirm.preview.truncated",
                               pending.text.count))
                        .font(.caption).foregroundColor(.secondary)
                }
                Text(lm.t(bracketed
                          ? "paste.confirm.bracketed.note"
                          : "paste.confirm.raw.note"))
                    .font(.caption).foregroundColor(.secondary)
                HStack(spacing: 12) {
                    Button(lm.t("common.cancel")) { pendingPaste = nil }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.secondary.opacity(0.15))
                        .cornerRadius(8)
                    Button(action: {
                        let text = pending.text
                        pendingPaste = nil
                        session.terminalView?.becomeFirstResponder()
                        performPaste(text)
                    }) {
                        Text(lm.t("paste.confirm.action"))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(pending.assessment.isDangerous
                                        ? Color.red : Color.accentColor)
                            .cornerRadius(8)
                    }
                }
                .buttonStyle(PlainButtonStyle())
            }
            .padding(16)
            .navigationBarTitle(lm.t("paste.confirm.title"),
                                displayMode: .inline)
        }
    }

    // MARK: - 内联图片条（OSC 1337，条目展示不遮挡终端/查找/MOTD）

    private var inlineImageStrip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(session.inlineImages) { entry in
                        Button(action: { selectedImageEntry = entry }) {
                            inlineImageThumbnail(entry)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            Button(action: { session.clearInlineImages() }) {
                Image(systemName: "trash")
                    .foregroundColor(.secondary)
                    .padding(.trailing, 10)
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel(lm.t("image.strip.clear"))
        }
        .background(Color(UIColor.secondarySystemBackground).opacity(0.6))
    }

    @ViewBuilder
    private func inlineImageThumbnail(_ entry: TerminalImageEntry) -> some View {
        VStack(spacing: 2) {
            if let data = entry.imageData,
               let thumbnail = InlineImageThumbnail.make(data: data) {
                Image(uiImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: entry.preserveAspectRatio
                                 ? .fit : .fill)
                    .frame(width: 52, height: 40)
                    .clipped()
                    .cornerRadius(6)
            } else {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.system(size: 20))
                    .foregroundColor(.secondary)
                    .frame(width: 52, height: 40)
                    .background(Color.secondary.opacity(0.12))
                    .cornerRadius(6)
            }
            Text(entry.name ?? lm.t("image.placeholder"))
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 56)
        }
    }

    // MARK: - 键盘条

    private var keyboardBar: some View {
        VStack(spacing: 0) {
            if showCommandBar {
                commandBar
            }
            // 核心行：弹性等宽，全部键（含 End）始终完整可见，不被切掉。
            HStack(spacing: 5) {
                ForEach(KeyboardBarLayout.coreOrder(saved: state.settings.keyboardBarOrder), id: \.self) { id in
                    coreKey(id)
                }
                // 命令条开关入口（与导航菜单开关同步，按机型记忆）。
                Button(action: { setCommandBarVisible(!showCommandBar) }) {
                    Image(systemName: "command")
                        .font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(showCommandBar
                                    ? Color.accentColor.opacity(0.35)
                                    : Color.secondary.opacity(0.15))
                        .cornerRadius(7)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel(lm.t("kbd.commandbar.toggle"))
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
            if showSymbolRow {
                symbolRow
            } else {
                Color.clear.frame(height: 6)
            }
        }
        // 宽屏（iPad / 外接屏）键盘条限宽居中，核心键不被拉得过宽；
        // 终端本体仍全宽以获得更多列数。
        .frame(maxWidth: 920)
        .frame(maxWidth: .infinity)
        .background(Color(UIColor.secondarySystemBackground))
    }

    /// 常用命令一键条：最近用过的片段置顶，其余按片段顺序补齐；
    /// 只放无变量片段（带变量的仍走片段选择器填值），点按即发送
    /// 命令+回车。发送走 sendInput（广播/预测回显路径不变），
    /// 不叠加 Ctrl/Alt 粘滞修饰（命令为字面文本，修饰状态保留给
    /// 下一个软键盘字符，与片段选择器行为一致）。
    private var commandBar: some View {
        // UIKit UIScrollView 承载整行横向滚动：右端不再放可点击
        // 箭头（旧版箭头压在片段按钮上，点箭头想滚动等于点按钮，
        // 实测误触约九成），只保留不可交互边缘渐隐；片段按钮松手
        // 且位移小于阈值才触发、滑动取消，全部片段可滑到可点。
        ZStack(alignment: .trailing) {
            if commandBarSnippets.isEmpty {
                Text(lm.t("kbd.commandbar.empty"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollableKeyBar(items: commandBarSnippets.map { snippet in
                    ScrollableKeyBar.Item(
                        title: String((snippet.name.isEmpty
                            ? snippet.command : snippet.name).prefix(18))) {
                        recordRecentSnippet(id: snippet.id)
                        sendInput(Array((snippet.command + "\n").utf8))
                    }
                })
                .frame(height: 38)
                keyBarEdgeFade
            }
        }
    }

    /// 一键条/符号行右缘渐隐：纯视觉提示，isUserInteractionEnabled
    /// 等价的 allowsHitTesting(false) 保证触摸直达其下滚动区；
    /// 不放箭头图标，避免诱导点按误触其下按键。
    private var keyBarEdgeFade: some View {
        LinearGradient(gradient: Gradient(colors: [
            Color(UIColor.secondarySystemBackground).opacity(0),
            Color(UIColor.secondarySystemBackground)]),
                       startPoint: .leading, endPoint: .trailing)
            .frame(width: 26)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var commandBarSnippets: [Snippet] {
        let usable = state.snippets.filter { $0.variables.isEmpty }
        let recent = recentSnippetIDs.compactMap { id in
            usable.first { $0.id.uuidString == id }
        }
        let rest = usable.filter { snippet in
            !recent.contains { $0.id == snippet.id }
        }
        return Array((recent + rest).prefix(16))
    }

    private func recordRecentSnippet(command: String) {
        if let snippet = state.snippets.first(where: { $0.command == command }) {
            recordRecentSnippet(id: snippet.id)
        }
    }

    private func recordRecentSnippet(id: UUID) {
        recentSnippetIDs.removeAll { $0 == id.uuidString }
        recentSnippetIDs.insert(id.uuidString, at: 0)
        recentSnippetIDs = Array(recentSnippetIDs.prefix(16))
        UserDefaults.standard.set(recentSnippetIDs,
                                  forKey: "freeshell.kbd.recentSnippetIDs")
    }

    private func setCommandBarVisible(_ visible: Bool) {
        showCommandBar = visible
        devicePrefs.commandBarVisible = visible
        devicePrefs.save()
    }

    private func setSymbolRowVisible(_ visible: Bool) {
        showSymbolRow = visible
        devicePrefs.symbolRowVisible = visible
        devicePrefs.save()
    }

    /// 符号行：横向滚动，右缘只有不可交互渐隐提示可滚动（无箭头
    /// 按钮，避免用户点箭头想滚动却点中其下按键误触）。按键松手
    /// 且位移小于阈值才触发，滑动取消（见 ScrollableKeyBar）。
    private var symbolRow: some View {
        // 与命令条同一 UIKit 滚动条：横滑与点按系统仲裁，右缘渐隐提示。
        ZStack(alignment: .trailing) {
            ScrollableKeyBar(items: symbolBarItems)
                .frame(height: 38)
            keyBarEdgeFade
        }
    }

    private var symbolBarItems: [ScrollableKeyBar.Item] {
        var items = KeyboardBarLayout.symbolKeys.map { symbol in
            ScrollableKeyBar.Item(title: symbol) { sendSymbol(symbol) }
        }
        items.append(ScrollableKeyBar.Item(title: "C-c") { sendInput([0x03]) })
        items.append(ScrollableKeyBar.Item(title: "C-d") { sendInput([0x04]) })
        items.append(ScrollableKeyBar.Item(title: "C-z") { sendInput([0x1a]) })
        items.append(ScrollableKeyBar.Item(title: "C-l") { sendInput([0x0c]) })
        items.append(ScrollableKeyBar.Item(title: lm.t("terminal.paste")) {
            requestPaste()
        })
        return items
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

    /// ⌘N / 菜单：在新窗口打开本会话（同一会话对象，输出多路订阅）；
    /// 不支持多窗口（iPhone）时回退同主机新会话。
    private func openInNewWindow() {
        if !WindowIntentStore.open(.session(session.id)) {
            newSessionSameHost()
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
    /// 滚动区内 scrollPress=true 走 ScrollPressKey：松手且位移
    /// 小于阈值才发，横滑滚动取消不误发（符号行/命令条实际走
    /// UIKit ScrollableKeyBar，口径一致）。
    @ViewBuilder
    private func keyButton(_ label: String, flexible: Bool = false,
                           pressDown: Bool = false,
                           scrollPress: Bool = false,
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
        } else if scrollPress {
            ScrollPressKey(content: content, action: action)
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

/// UIKit 横向滚动按键条（命令一键条/符号行）：整行 UIScrollView
/// 横向滚动，右端留白让最后一键能完整滑出渐隐区可点。
/// 按键为 KeyBarButton：松手且位移小于阈值才触发，滑动即取消，
/// 与滚动手势双保险，杜绝想滚动却误触片段/符号。
struct ScrollableKeyBar: UIViewRepresentable {
    struct Item {
        var title: String
        var action: () -> Void
    }
    var items: [Item]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        // 延迟把触摸交给按键：横滑意图明确时滚动接管并取消按键
        // 触摸；快速点按在松手时补发 began/ended，不丢键。
        scrollView.delaysContentTouches = true
        scrollView.canCancelContentTouches = true
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 5
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 8),
            // 右端留白 38pt > 渐隐宽 26pt：最后一键可完整滑到
            // 渐隐区之外点按，不被渐隐遮住标题。
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -38),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -2),
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor, constant: -8),
        ])
        context.coordinator.stack = stack
        context.coordinator.rebuild(items: items)
        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.rebuild(items: items)
    }

    final class Coordinator: NSObject {
        weak var stack: UIStackView?
        private var actions: [() -> Void] = []
        private var titles: [String] = []

        func rebuild(items: [Item]) {
            guard let stack else { return }
            let newTitles = items.map { $0.title }
            actions = items.map { $0.action }
            guard newTitles != titles else { return }
            titles = newTitles
            for view in stack.arrangedSubviews {
                stack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            for (index, item) in items.enumerated() {
                let button = KeyBarButton(type: .system)
                button.setTitle(item.title, for: .normal)
                button.titleLabel?.font = .monospacedSystemFont(ofSize: 12.5, weight: .medium)
                button.setTitleColor(.label, for: .normal)
                button.backgroundColor = UIColor.secondaryLabel.withAlphaComponent(0.15)
                button.layer.cornerRadius = 7
                button.contentEdgeInsets = UIEdgeInsets(top: 7, left: 9, bottom: 7, right: 9)
                button.onTap = { [weak self] in
                    guard let self, self.actions.indices.contains(index) else { return }
                    self.actions[index]()
                }
                stack.addArrangedSubview(button)
            }
        }
    }
}

/// 滚动条内按键：只在松手且手指位移小于阈值（10pt）时触发；
/// 位移超阈值判定为滚动意图立即取消高亮且松手不触发；
/// touchesCancelled（滚动接管）同样不触发。不用 UIButton 的
/// touchUpInside，避免滚动起步/边缘回弹时误发。
final class KeyBarButton: UIButton {
    var onTap: (() -> Void)?
    private var touchStartInWindow: CGPoint?
    private var touchCancelledByMove = false
    private static let moveThreshold: CGFloat = 10

    private func setPressedVisual(_ pressed: Bool) {
        backgroundColor = UIColor.secondaryLabel
            .withAlphaComponent(pressed ? 0.35 : 0.15)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchStartInWindow = touches.first?.location(in: window)
        touchCancelledByMove = false
        setPressedVisual(true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let start = touchStartInWindow,
              let current = touches.first?.location(in: window) else { return }
        if hypot(current.x - start.x, current.y - start.y)
            > Self.moveThreshold {
            touchCancelledByMove = true
            setPressedVisual(false)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        defer {
            touchStartInWindow = nil
            touchCancelledByMove = false
            setPressedVisual(false)
        }
        guard !touchCancelledByMove,
              let start = touchStartInWindow,
              let end = touches.first?.location(in: window),
              hypot(end.x - start.x, end.y - start.y) <= Self.moveThreshold,
              let local = touches.first?.location(in: self),
              bounds.insetBy(dx: -6, dy: -6).contains(local) else { return }
        onTap?()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchStartInWindow = nil
        touchCancelledByMove = false
        setPressedVisual(false)
    }

    /// VoiceOver 双击激活不走触摸序列，单独放行。
    override func accessibilityActivate() -> Bool {
        onTap?()
        return true
    }
}

/// 横向滚动区内按键（SwiftUI 版，保留给非 UIKit 滚动区复用）：
/// 只给按压视觉反馈，松手且位移小于阈值才触发，滑动超阈值
/// 取消——与 ScrollableKeyBar 的 KeyBarButton 同一口径，
/// 不再按下/定时触发，避免滚动起步误发。
struct ScrollPressKey<Content: View>: View {
    var content: Content
    var action: () -> Void
    @State private var pressed = false
    @State private var cancelled = false

    var body: some View {
        content
            .opacity(pressed ? 0.55 : 1)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if abs(value.translation.width) > 10
                            || abs(value.translation.height) > 14 {
                            cancelled = true
                            pressed = false
                        } else if !cancelled {
                            pressed = true
                        }
                    }
                    .onEnded { value in
                        if !cancelled
                            && abs(value.translation.width) <= 10
                            && abs(value.translation.height) <= 14 {
                            action()
                        }
                        pressed = false
                        cancelled = false
                    }
            )
            .onDisappear {
                pressed = false
                cancelled = false
            }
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
            monitor.fullMode = true
            if let connection = session.connection {
                monitor.start(connection: connection, host: session.host, state: state)
            }
        }
        .onDisappear { monitor.stop() }
    }
}

/// 独立会话页的 SFTP 弹窗。initialPath 非 nil 时打开指定路径
///（长按选中路径 / OSC 8 file://），否则按 OSC 7 当前目录打开。
struct SessionSFTPSheet: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var session: TerminalSession
    var initialPath: String?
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
                Task {
                    await sftp.attach(connection: connection,
                                      initialPath: initialPath ?? session.currentDirectory)
                }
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

/// 内联图片缩略图：ImageIO 降采样解码，避免条目渲染时全尺寸
/// 解码数 MB 图片卡顿/爆内存。
enum InlineImageThumbnail {
    static func make(data: Data, maxPixelSize: Int = 160) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return UIImage(data: data) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }

    /// 按魔数猜扩展名（分享落临时文件用）。
    static func fileExtension(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 4, Array(bytes[0..<4]) == [0x89, 0x50, 0x4E, 0x47] {
            return "png"
        }
        if bytes.count >= 3, Array(bytes[0..<3]) == [0xFF, 0xD8, 0xFF] {
            return "jpg"
        }
        if bytes.count >= 3,
           String(decoding: bytes[0..<3], as: UTF8.self) == "GIF" {
            return "gif"
        }
        return "img"
    }
}

/// 保存到相册的回调桥（UIImageWriteToSavedPhotosAlbum 需要
/// NSObject target/selector）。
final class PhotoLibrarySaver: NSObject {
    var onFinish: ((Bool) -> Void)?
    func save(_ image: UIImage) {
        UIImageWriteToSavedPhotosAlbum(
            image, self,
            #selector(image(_:didFinishSavingWithError:contextInfo:)), nil)
    }
    @objc private func image(_ image: UIImage,
                             didFinishSavingWithError error: Error?,
                             contextInfo: UnsafeRawPointer) {
        onFinish?(error == nil)
    }
}

/// 内联图片详情：放大查看、保存到相册、分享、移除；
/// 不支持占位显示原因。图片数据只在内存，不自动落盘。
struct InlineImageDetailView: View {
    @EnvironmentObject var lm: LanguageManager
    @Environment(\.presentationMode) private var presentationMode
    var entry: TerminalImageEntry
    var onRemove: () -> Void
    @State private var showShare = false
    @State private var statusText: String?
    @State private var saver = PhotoLibrarySaver()

    var body: some View {
        NavigationView {
            VStack(spacing: 14) {
                if let data = entry.imageData, let image = UIImage(data: data) {
                    ScrollView([.vertical, .horizontal], showsIndicators: false) {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: entry.preserveAspectRatio
                                         ? .fit : .fill)
                            .frame(maxWidth: UIScreen.main.bounds.width - 32)
                    }
                    if let name = entry.name {
                        Text(name).font(.caption).foregroundColor(.secondary)
                    }
                    Text(lm.tf("image.meta.size",
                               ByteCountFormatter.string(
                                   fromByteCount: Int64(data.count),
                                   countStyle: .file)))
                        .font(.caption).foregroundColor(.secondary)
                    if let width = entry.widthSpec, let height = entry.heightSpec {
                        Text(lm.tf("image.meta.dimensions", width, height))
                            .font(.caption).foregroundColor(.secondary)
                    }
                    HStack(spacing: 12) {
                        Button(action: { saveToPhotos(image) }) {
                            Label(lm.t("image.save"),
                                  systemImage: "square.and.arrow.down")
                        }
                        Button(action: { showShare = true }) {
                            Label(lm.t("image.share"),
                                  systemImage: "square.and.arrow.up")
                        }
                    }
                } else {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 44))
                        .foregroundColor(.secondary)
                    Text(lm.t(unsupportedReasonKey))
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    if let name = entry.name {
                        Text(name).font(.caption).foregroundColor(.secondary)
                    }
                }
                if let statusText {
                    Text(statusText).font(.caption).foregroundColor(.secondary)
                }
                Button(action: onRemove) {
                    Label(lm.t("image.remove"), systemImage: "trash")
                        .foregroundColor(.red)
                }
                Spacer()
            }
            .padding(16)
            .navigationBarTitle(entry.name ?? lm.t("image.detail.title"),
                                displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.close")) {
                presentationMode.wrappedValue.dismiss()
            })
            .sheet(isPresented: $showShare) {
                if let url = shareFileURL() {
                    ShareSheet(items: [url])
                }
            }
        }
    }

    private var unsupportedReasonKey: String {
        switch entry.unsupportedReason {
        case .tooLarge: return "image.unsupported.tooLarge"
        case .downloadOnly: return "image.unsupported.downloadOnly"
        case .multipart: return "image.unsupported.multipart"
        case .disabled: return "image.unsupported.disabled"
        case .unsupportedFormat, .none:
            return "image.unsupported.unsupportedFormat"
        }
    }

    private func saveToPhotos(_ image: UIImage) {
        saver.onFinish = { success in
            statusText = lm.t(success ? "image.saved" : "image.save.failed")
        }
        saver.save(image)
    }

    private func shareFileURL() -> URL? {
        guard let data = entry.imageData else { return nil }
        let ext = InlineImageThumbnail.fileExtension(for: data)
        let base = entry.name.map {
            ($0 as NSString).deletingPathExtension
        } ?? "terminal-image"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(base).\(ext)")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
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
