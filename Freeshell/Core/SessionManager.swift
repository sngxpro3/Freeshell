import Foundation
import SwiftUI
import UIKit
import Citadel
import NIO
import NIOSSH
import Network
import UserNotifications
import SwiftTerm
import FreeshellKit

/// 待用户确认的主机指纹（首次连接或指纹变更）。确认前连接被拒绝，绝不自动信任。
struct PendingHostKey: Equatable {
    /// 绑定的主机配置 id：确认时校验主机未被删/改端点，
    /// 防止旧指纹被确认到已改指向别台服务器的主机上。
    var hostID: UUID
    var hostname: String
    var port: Int
    var fingerprint: String
    var publicKey: String
    var changed: Bool
    var expectedFingerprint: String?
    var createdAt: Date = Date()
    /// 指纹确认有效期：放太久的待确认（期间服务器可能已换）
    /// 必须重新连接重新核对，不许隔夜点信任。
    var isExpired: Bool { Date().timeIntervalSince(createdAt) > 600 }
}

/// 终端内联图片条目（OSC 1337）：可展示图片或不支持占位。
/// 只存内存、随会话关闭清除；保留最近 20 条且图片数据总量封顶，
/// 避免远端刷图撑爆内存。
struct TerminalImageEntry: Identifiable {
    let id = UUID()
    var date = Date()
    var name: String?
    var widthSpec: String?
    var heightSpec: String?
    var preserveAspectRatio: Bool = true
    /// nil 表示不支持占位（unsupportedReason 说明原因）。
    var imageData: Data?
    var unsupportedReason: InlineImageUnsupportedReason?
}

/// 会话层给终端页的一次性提示（OSC 52 写入/拒绝等），id 区分重复文案。
struct TerminalNotice: Equatable {
    let id = UUID()
    var text: String
}

enum SessionState: Equatable {
    case idle
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case disconnected(String?)
}

/// 窗格终端视图弱引用盒（分屏/多窗口同会话多视图登记用）。
final class WeakTerminalViewBox {
    weak var view: TerminalView?
    init(_ view: TerminalView) { self.view = view }
}

/// 一个终端会话：持有 SSH 连接与 PTY，输出喂给 SwiftTerm，输入来自键盘条/软键盘。
final class TerminalSession: ObservableObject, Identifiable {
    let id: UUID
    /// 主机配置快照。断开复用会话时刷新为最新配置（liveHost），
    /// 避免改了地址/端口/启动命令后旧会话仍连旧端点；
    /// 已连接时不改（连接对象已绑定）。
    private(set) var host: HostProfile
    @Published var state: SessionState = .idle
    @Published var title: String
    @Published var lastError: String?
    /// 非 nil 表示连接因主机指纹未确认被拒绝，UI 应提供「信任并连接」。
    @Published var pendingHostKey: PendingHostKey?
    /// 登录提示（MOTD）折叠文本，非 nil 时终端顶部显示「登录提示 ›」条。
    @Published var loginBannerText: String?
    /// 会话往返延迟（毫秒，SSH exec 往返测量），未知为 nil。
    @Published var latencyMs: Double?
    /// 自动重连倒计时秒数，nil 表示不在等待重连。
    @Published var reconnectCountdown: Int?
    /// 网络切换提示类型："wifi" / "cellular" / "other"，短暂显示后自动清除。
    @Published var networkNoticeKind: String?
    /// OSC 7 上报的远端当前目录（联动 SFTP 打开位置）。
    @Published var currentDirectory: String?
    /// 是否处于 alternate screen（vim/tmux 全屏），预测回显硬禁用判定。
    @Published var alternateScreenActive = false
    /// 最近一条命令退出码（OSC 133 D），未知为 nil。
    @Published var lastExitCode: Int?
    /// 远端是否已启用 bracketed paste（DECSET 2004），粘贴包裹判定。
    @Published var bracketedPasteActive = false
    /// OSC 1337 内联图片条目（最近 20 条，含不支持占位）。
    @Published var inlineImages: [TerminalImageEntry] = []
    /// 最近一条终端提示（OSC 52 写入/超限等），终端页以 toast 显示。
    @Published var lastNotice: TerminalNotice?
    /// 延迟打点：本地入队→写完成毫秒 / 写完成→首个回显毫秒（与 exec RTT 分开）。
    @Published var localWriteMs: Double?
    @Published var echoMs: Double?
    /// 密码提示输入的密码（仅内存保留，供信任后重连；成功后写入 Keychain 并清除）。
    private var lastPasswordOverride: String?
    /// 最近一次连接用的 AppState（弱引用），供重连/网络恢复时使用。
    private(set) weak var lastAppState: AppState?
    /// 当前终端视图（弱引用），供键盘条修饰键/查找/收起键盘使用。
    /// 多窗口同会话时指向最近成为 key window 的那个视图。
    weak var terminalView: TerminalView?
    /// 项18：由恢复快照重建、尚未重连。恢复不自动连接/执行命令，
    /// 用户点重连后经 Keychain 凭据 + 生物识别门（主机开启时）连接，
    /// 并配合 tmux / 工作目录恢复现场（见 startPTY 启动序列）。
    @Published var restoredPendingReconnect = false
    @Published var restoredAt: Date?
    private var pendingRestoreDirectory: String?
    private var pendingRestoreTmuxSession: String?
    /// 最近活跃时间（恢复快照排序 / 上限淘汰用）。
    private(set) var lastActiveAt = Date()
    /// 恢复快照脏标记回调（SessionManager 节流落盘）。
    var onRestoreDirty: (() -> Void)?

    private(set) var connection: SSHConnection?
    /// 连接代次：每次 connect/断开/关闭递增。PTY、保活、探活、
    /// 重连、横幅超时、输入队列的异步回调都带代次校验，
    /// 旧连接的迟到回调绝不污染新连接状态。
    @Published private(set) var connectionGeneration: Int = 0
    /// 焦点窗格 id（分屏/多窗口时只有焦点窗格驱动 PTY 尺寸
    /// 与键盘条目标视图），nil 表示尚无窗格登记。
    private(set) var focusedPaneID: UUID?
    private var paneViews: [UUID: WeakTerminalViewBox] = [:]
    /// 连接状态变化回调（SessionManager 刷新广播/恢复快照）。
    var onConnectionStateChanged: (() -> Void)?
    private var writer: TTYStdinWriter?
    private var ptyTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    /// 重连调度代次（与连接代次分开：重连尝试本身会 bump
    /// 连接代次，不能用它判定调度是否被取代）。
    private var reconnectGeneration: Int = 0
    private var bannerTimeoutTask: Task<Void, Never>?
    private var userClosed = false
    var cols: Int = 80
    var rows: Int = 24
    /// 输出多路订阅（项12）：同一会话可在多个窗口 / 分屏同时显示，
    /// 每个 TerminalRepresentable 各订阅一份，互不抢占。
    private var outputSubscribers: [UUID: (ArraySlice<UInt8>) -> Void] = [:]

    func addOutputSubscriber(_ id: UUID, handler: @escaping (ArraySlice<UInt8>) -> Void) {
        outputSubscribers[id] = handler
    }

    func removeOutputSubscriber(_ id: UUID) {
        outputSubscribers[id] = nil
    }

    private func emitOutput(_ bytes: ArraySlice<UInt8>) {
        for handler in outputSubscribers.values { handler(bytes) }
    }
    /// 回滚环形缓冲（512KiB 定容），snapshot 供回放/复制/导出。
    private(set) var outputRing = ByteRingBuffer(capacity: 512 * 1024)
    var outputBuffer: [UInt8] { outputRing.snapshot() }

    /// 输出旁路扫描（BEL / OSC 7 / OSC 133 / alternate screen）。
    private let scanner = TerminalOutputScanner()
    private var commandStartedAt: Date?
    private var lastBellNotifyAt: Date?
    /// 串行发送队列：单消费者保序写 PTY，消除每键一个无序 Task。
    private var sendContinuation: AsyncStream<(inputGeneration: Int, connectionGeneration: Int, bytes: [UInt8])>.Continuation?
    private var sendTask: Task<Void, Never>?
    private var lastInputAt: Date?
    private var lastWriteDoneAt: Date?
    /// 预测回显对账器（实验性，默认关）。
    private var prediction = PredictedEchoReconciler()
    private var predictionSuspendedUntilEcho = false
    private var passwordPromptSuspected = false
    /// OSC 133 C/D 之间命令运行中：输入回显口径不同，禁用预测。
    private var commandRunning = false
    /// 输入队列代次/上限（断线前排队输入不灌进新连接）。
    private var inputQueue = TerminalInputQueuePolicy()
    private let inputQueueLock = NSLock()
    /// 探活连续失败计数与在途标记（防并发探活互相覆盖）。
    private var probeTracker = TerminalProbeFailureTracker(threshold: 3)
    private var probeInFlight = false
    private var lastPowerSavingEnabled: Bool?
    /// 网络提示代次：新提示不被旧提示的定时清除误清。
    private var networkNoticeGeneration: Int = 0
    /// 输入被丢弃提示节流（断开时打字不刷屏）。
    private var lastInputDroppedNoticeAt: Date?

    // MOTD 折叠捕获状态：连接初期暂扣输出，识别到 shell 提示符后
    // 把提示符之前的内容折叠为 loginBannerText，只把提示符起的内容喂终端。
    private var lastSentCols = 0
    private var lastSentRows = 0
    private var resizeWorkItem: DispatchWorkItem?
    private var bannerCapturing = false
    private var bannerBytes: [UInt8] = []

    init(host: HostProfile, restored: RestorableSessionSnapshot? = nil,
         restoredMarker: String? = nil) {
        self.id = restored?.id ?? UUID()
        self.host = host
        if let restored, !restored.title.isEmpty {
            self.title = restored.title
        } else {
            self.title = host.name.isEmpty ? host.hostname : host.name
        }
        if let restored {
            currentDirectory = restored.currentDirectory
            cols = restored.cols
            rows = restored.rows
            restoredPendingReconnect = true
            restoredAt = restored.lastActiveAt
            lastActiveAt = restored.lastActiveAt
            pendingRestoreDirectory = restored.currentDirectory
            pendingRestoreTmuxSession = restored.tmuxSession.isEmpty
                ? nil : restored.tmuxSession
            state = .disconnected(nil)
            if !restored.scrollbackText.isEmpty {
                // 回滚快照预载进环形缓冲：新终端视图 makeUIView 时
                // 会把 outputBuffer 喂入显示，resize / 重开窗口不丢。
                var text = restored.scrollbackText
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\n", with: "\r\n")
                if let restoredMarker, !restoredMarker.isEmpty {
                    text += "\r\n\u{1b}[2m--- \(restoredMarker) ---\u{1b}[0m\r\n"
                }
                outputRing.append(Array(text.utf8))
            }
        }
    }

    /// 生成恢复快照（无凭据）。回滚先截尾部字节再去 ANSI，
    /// 避免对 512KiB 全量跑正则；字符上限由 SessionRestorePolicy 再钳。
    func restoreSnapshot() -> RestorableSessionSnapshot {
        let tailBytes = Array(outputRing.snapshot().suffix(160_000))
        return RestorableSessionSnapshot(
            id: id, hostID: host.id, title: title,
            currentDirectory: currentDirectory,
            tmuxSession: pendingRestoreTmuxSession ?? host.tmuxSession,
            scrollbackText: Self.stripANSI(String(decoding: tailBytes, as: UTF8.self)),
            cols: cols, rows: rows,
            wasConnected: state == .connected,
            lastActiveAt: lastActiveAt)
    }

    var hostDisplayName: String {
        host.name.isEmpty ? host.hostname : host.name
    }

    /// 断开状态下刷新主机配置快照（liveHost）；已连接/连接中不改，
    /// 避免连接对象与展示配置不一致。
    func refreshHostProfile(_ profile: HostProfile) {
        guard profile.id == host.id, connection == nil,
              state != .connecting, state != .connected else { return }
        host = profile
    }

    /// 登记窗格视图并声明焦点：terminalView 始终指向焦点窗格，
    /// 键盘条/查找/粘贴不落到分屏另一侧或非 key 窗口的视图上。
    func registerPane(paneID: UUID, view: TerminalView, focused: Bool) {
        paneViews[paneID] = WeakTerminalViewBox(view)
        if focused {
            focusedPaneID = paneID
            terminalView = view
        } else if terminalView == nil {
            terminalView = view
        }
    }

    func unregisterPane(paneID: UUID, view: TerminalView) {
        paneViews[paneID] = nil
        if focusedPaneID == paneID { focusedPaneID = nil }
        if terminalView === view {
            terminalView = paneViews.values.compactMap { $0.view }.first
        }
    }

    func isFocusedPane(_ paneID: UUID) -> Bool {
        focusedPaneID == nil || focusedPaneID == paneID
    }

    /// 终端模式重置：断开/重连/关闭时清 alternate screen、
    /// bracketed paste、密码提示、预测与扫描器半截序列，
    /// 防止上一条连接的 vim/tmux 模式残留到新 shell
    ///（预测被永久禁用、粘贴误包裹等）。
    @MainActor
    func resetTerminalModes(clearBanner: Bool = false) {
        alternateScreenActive = false
        bracketedPasteActive = false
        passwordPromptSuspected = false
        commandRunning = false
        commandStartedAt = nil
        predictionSuspendedUntilEcho = false
        let rollback = prediction.rollback()
        if !rollback.isEmpty { emitOutput(ArraySlice(rollback)) }
        scanner.reset()
        if clearBanner { loginBannerText = nil }
    }

    /// 设置开关即时生效（终端打开期间改设置不等待重连）：
    /// OSC 52/内联图片短路、预测回显关闭回滚、MOTD 折叠关闭
    /// 放行暂扣输出、自动重连关闭取消倒计时、Live Activity
    /// 关闭立即结束、省电变化重启保活间隔。
    @MainActor
    func applySettingsChange(state appState: AppState) {
        lastAppState = appState
        refreshScannerOptions(appState: appState)
        if !appState.settings.predictiveEchoEnabled, !prediction.isEmpty {
            let rollback = prediction.rollback()
            if !rollback.isEmpty { emitOutput(ArraySlice(rollback)) }
        }
        if !appState.settings.collapseLoginBanner {
            flushBannerCaptureAsIs()
            loginBannerText = nil
        }
        if !appState.settings.autoReconnect, reconnectTask != nil {
            cancelReconnect()
        }
        if state == .connected,
           lastPowerSavingEnabled != appState.settings.powerSavingEnabled {
            lastPowerSavingEnabled = appState.settings.powerSavingEnabled
            startKeepalive()
        }
        updateLiveActivity(appState: appState)
    }

    private func refreshScannerOptions(appState: AppState) {
        scanner.options = TerminalOutputScanner.Options(
            clipboardWriteEnabled: appState.settings.osc52WriteEnabled,
            clipboardReadEnabled: appState.settings.osc52ReadEnabled,
            inlineImagesEnabled: appState.settings.inlineImagesEnabled)
    }

    @MainActor
    func connect(state appState: AppState, passwordOverride: String? = nil,
                 isReconnect: Bool = false) async throws {
        guard state != .connecting, state != .connected else { return }
        // 先用最新主机配置（地址/端口/启动命令可能已编辑）。
        if let live = appState.host(id: host.id) { refreshHostProfile(live) }
        userClosed = false
        lastAppState = appState
        reconnectCountdown = nil
        if !isReconnect {
            // 手动连接取代待执行的自动重连；重连循环自己调用
            // connect 时不能取消自己（会连带取消 SSH 握手）。
            reconnectGeneration += 1
            reconnectTask?.cancel()
            reconnectTask = nil
        }
        // 新代次：旧 PTY/保活/探活/排队输入全部作废，模式清零。
        connectionGeneration += 1
        let generation = connectionGeneration
        inputQueueLock.lock()
        _ = inputQueue.advanceGeneration()
        inputQueueLock.unlock()
        probeTracker.reset()
        resetTerminalModes(clearBanner: true)
        refreshScannerOptions(appState: appState)
        state = .connecting
        lastError = nil
        if let passwordOverride { lastPasswordOverride = passwordOverride }
        do {
            let conn = try await SSHConnector.connect(
                host: host, state: appState,
                passwordOverride: passwordOverride ?? lastPasswordOverride,
                skipBiometricGate: isReconnect)
            // 连接期间被关闭/新连接取代：关掉这条迟到连接，不落地。
            guard generation == connectionGeneration, !userClosed else {
                await conn.close()
                throw CancellationError()
            }
            connection = conn
            pendingHostKey = nil
            if let password = lastPasswordOverride, host.authKind == "password", host.identityID == nil {
                KeychainStore.shared.set(password, for: KeychainStore.passwordAccount(hostID: host.id))
            }
            lastPasswordOverride = nil
            appState.markConnected(host.id)
            appState.touchKnownHost(hostname: host.hostname, port: host.port)
            state = .connected
            WidgetSnapshotWriter.writeBasic(host: host, online: true, state: appState)
            lastActiveAt = Date()
            onRestoreDirty?()
            onConnectionStateChanged?()
            beginBannerCapture(enabled: appState.settings.collapseLoginBanner,
                               generation: generation)
            startPTY(appState: appState, generation: generation)
            lastPowerSavingEnabled = appState.settings.powerSavingEnabled
            startKeepalive(generation: generation)
            updateLiveActivity(appState: appState)
            Task { await self.measureLatency(generation: generation) }
        } catch {
            // 迟到失败不覆盖新连接状态、不种下过期指纹确认。
            guard generation == connectionGeneration, !userClosed else {
                throw error
            }
            if let fsError = error as? FreeshellError {
                switch fsError {
                case .hostKeyUnknown(let hostname, let port, let fingerprint, let publicKey):
                    pendingHostKey = PendingHostKey(hostID: host.id,
                                                    hostname: hostname, port: port,
                                                    fingerprint: fingerprint, publicKey: publicKey,
                                                    changed: false, expectedFingerprint: nil)
                case .hostKeyChanged(let hostname, let port, let fingerprint, let publicKey, let expected):
                    pendingHostKey = PendingHostKey(hostID: host.id,
                                                    hostname: hostname, port: port,
                                                    fingerprint: fingerprint, publicKey: publicKey,
                                                    changed: true, expectedFingerprint: expected)
                default:
                    break
                }
            }
            connection = nil
            writer = nil
            state = .disconnected(error.localizedDescription)
            WidgetSnapshotWriter.writeBasic(host: host, online: false, state: appState)
            lastError = error.localizedDescription
            onRestoreDirty?()
            onConnectionStateChanged?()
            updateLiveActivity(appState: appState)
            throw error
        }
    }

    /// 用户在会话层确认指纹后：校验未过期、主机未删/未改端点，
    /// 才写入已知主机并立即重连。
    @MainActor
    func trustPendingHostKey(state appState: AppState) async throws {
        guard let pending = pendingHostKey else { return }
        let live = appState.host(id: pending.hostID)
        guard !pending.isExpired, pending.hostID == host.id,
              let live, live.hostname == pending.hostname,
              live.port == pending.port else {
            pendingHostKey = nil
            throw FreeshellError.message(L10n.t("hostkey.expired"))
        }
        appState.trustHost(hostname: pending.hostname, port: pending.port,
                           fingerprint: pending.fingerprint,
                           publicKeyData: Data(pending.publicKey.utf8))
        pendingHostKey = nil
        try await connect(state: appState)
    }

    // MARK: - 登录提示（MOTD）折叠

    @MainActor
    private func beginBannerCapture(enabled: Bool, generation: Int) {
        bannerTimeoutTask?.cancel()
        bannerBytes = []
        loginBannerText = nil
        bannerCapturing = enabled
        guard enabled else { return }
        // 超时仍未识别到提示符：把暂扣内容原样喂回终端，不折叠（宁可不折叠也不吞输出）。
        bannerTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled else { return }
            await MainActor.run {
                guard self.connectionGeneration == generation else { return }
                self.flushBannerCaptureAsIs()
            }
        }
    }

    /// PTY 输出入口：折叠捕获期间先暂扣，识别提示符后分流；其余直达终端。
    @MainActor
    private func handleOutput(_ bytes: [UInt8]) {
        guard bannerCapturing else {
            deliver(bytes)
            return
        }
        bannerBytes.append(contentsOf: bytes)
        // 全屏程序（tmux/vim 等备用屏幕）或输出过大：放弃折叠，原样放行。
        if bannerBytes.count > 32 * 1024 || Self.containsAlternateScreen(bannerBytes) {
            flushBannerCaptureAsIs()
            return
        }
        if let split = Self.osc133PromptSplitIndex(in: bannerBytes)
            ?? Self.bannerSplitIndex(in: bannerBytes) {
            let banner = Array(bannerBytes[..<split])
            let rest = Array(bannerBytes[split...])
            bannerCapturing = false
            bannerBytes = []
            bannerTimeoutTask?.cancel()
            let text = Self.stripANSI(String(decoding: banner, as: UTF8.self))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // 只有足够长、多行的登录提示才值得折叠；一两行直接显示。
            if text.split(separator: "\n").count >= 3 || text.count > 160 {
                loginBannerText = text
                // 折叠的 MOTD 不喂终端，但其中的 OSC 52/1337 等事件
                // 不能丢：先旁路扫描 banner（与 rest 保持流顺序，
                // 扫描器跨段状态连续），过滤字节直接丢弃。
                handleScanEvents(scanner.scan(ArraySlice(banner)))
                deliver(rest)
            } else {
                deliver(banner + rest)
            }
        }
    }

    @MainActor
    private func flushBannerCaptureAsIs() {
        guard bannerCapturing else { return }
        bannerCapturing = false
        bannerTimeoutTask?.cancel()
        let bytes = bannerBytes
        bannerBytes = []
        if !bytes.isEmpty { deliver(bytes) }
    }

    @MainActor
    private func deliver(_ bytes: [UInt8]) {
        // OSC 52/1337 序列在扫描层剥掉：不进回滚环、不喂 SwiftTerm
        //（防其自带 clipboardCopy 绕过设置、base64 冲垮回滚）。
        // 开关每段输出前刷新，设置页改完下一段立即短路。
        if let appState = lastAppState {
            refreshScannerOptions(appState: appState)
        }
        let scanned = scanner.scanFiltering(ArraySlice(bytes))
        let filtered = scanned.filtered
        outputRing.append(filtered)
        // 延迟打点：写完成 -> 首个回显到达（近似网络回显耗时）。
        if let written = lastWriteDoneAt {
            echoMs = Date().timeIntervalSince(written) * 1000
            lastWriteDoneAt = nil
        }
        // PTY 有输出即连接活着，探活失败计数清零。
        probeTracker.reset()
        handleScanEvents(scanned.events)
        updatePasswordPromptHeuristic(filtered)
        lastActiveAt = Date()
        onRestoreDirty?()
        let visible = reconcilePrediction(with: filtered)
        if !visible.isEmpty {
            emitOutput(ArraySlice(visible))
        }
    }

    /// 扫描事件处理：目录联动、命令完成/BEL 通知、alternate screen 状态。
    @MainActor
    private func handleScanEvents(_ events: [TerminalOutputScanner.Event]) {
        guard let appState = lastAppState else { return }
        for event in events {
            switch event {
            case .currentDirectory(let path):
                if currentDirectory != path {
                    currentDirectory = path
                    onRestoreDirty?()
                }
            case .alternateScreen(let active):
                alternateScreenActive = active
                if active { rollbackPrediction() }
            case .commandExecuted:
                commandStartedAt = Date()
                commandRunning = true
                rollbackPrediction()
            case .commandFinished(let exitCode):
                commandRunning = false
                lastExitCode = exitCode
                let duration = commandStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                commandStartedAt = nil
                guard appState.settings.commandNotifyEnabled else { break }
                // 后台、长命令或失败时通知；前台短命令不打扰。
                let background = UIApplication.shared.applicationState != .active
                if background || duration >= 10 || (exitCode ?? 0) != 0 {
                    let codeText = exitCode.map { " (exit \($0))" } ?? ""
                    Notify.post(
                        title: L10n.tf("notify.command.done.title", hostDisplayName),
                        body: L10n.tf("notify.command.done.body",
                                      Int(duration.rounded())) + codeText,
                        identifier: "freeshell-cmd-\(id.uuidString)")
                }
            case .bell:
                guard appState.settings.commandNotifyEnabled else { break }
                // BEL 先行：节流 10 秒，后台才发通知，前台只靠震动（delegate）。
                let now = Date()
                if let last = lastBellNotifyAt, now.timeIntervalSince(last) < 10 { break }
                lastBellNotifyAt = now
                if UIApplication.shared.applicationState != .active {
                    Notify.post(title: L10n.tf("notify.bell.title", hostDisplayName),
                                body: L10n.t("notify.bell.body"),
                                identifier: "freeshell-bell-\(id.uuidString)")
                }
            case .notify(let title, let body):
                guard appState.settings.commandNotifyEnabled else { break }
                Notify.post(title: title.isEmpty ? hostDisplayName : title,
                            body: body,
                            identifier: "freeshell-osc777-\(id.uuidString)-\(UUID().uuidString)")
            case .promptStart, .commandStart:
                commandRunning = false
            case .bracketedPaste(let active):
                bracketedPasteActive = active
            case .clipboardWrite(let text):
                // 服务器写剪贴板：设置开关放行（默认开，兼容既有
                // tmux yank 行为），写入后明示提示，防静默替换
                // 用户刚复制的地址/命令而不自知。
                guard appState.settings.osc52WriteEnabled else { break }
                UIPasteboard.general.string = text
                postNotice(text.isEmpty
                    ? L10n.t("osc52.cleared")
                    : L10n.tf("osc52.written", text.count))
            case .clipboardQuery(let selection):
                // 服务器读剪贴板：默认关（远端程序可借此窃取手机
                // 剪贴板中的密码/地址）；开启时才回送，且只回本会话
                // 不广播，超 256KB 回送空载荷（见 OSC52Parser）。
                guard appState.settings.osc52ReadEnabled else { break }
                let text = UIPasteboard.general.string ?? ""
                send(OSC52Parser.responseBytes(selection: selection, text: text))
            case .clipboardRejected:
                postNotice(L10n.t("osc52.tooLarge"))
            case .inlineImage(let image):
                if appState.settings.inlineImagesEnabled {
                    appendInlineImage(TerminalImageEntry(
                        name: image.name, widthSpec: image.widthSpec,
                        heightSpec: image.heightSpec,
                        preserveAspectRatio: image.preserveAspectRatio,
                        imageData: image.data, unsupportedReason: nil))
                } else {
                    appendInlineImage(TerminalImageEntry(
                        name: image.name, widthSpec: image.widthSpec,
                        heightSpec: image.heightSpec,
                        preserveAspectRatio: image.preserveAspectRatio,
                        imageData: nil, unsupportedReason: .disabled))
                }
            case .inlineImageUnsupported(let reason):
                appendInlineImage(TerminalImageEntry(
                    imageData: nil, unsupportedReason: reason))
            }
        }
    }

    /// 发一条终端提示并在 3 秒后自动清除，避免终端页重新出现时
    /// onReceive 重放旧提示。
    @MainActor
    private func postNotice(_ text: String) {
        let notice = TerminalNotice(text: text)
        lastNotice = notice
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.lastNotice?.id == notice.id {
                self?.lastNotice = nil
            }
        }
    }

    /// 追加内联图片条目：最多保留最近 20 条，图片数据总量上限
    /// 20MB，超限从最旧开始淘汰（占位条目同样计入条数）。
    @MainActor
    private func appendInlineImage(_ entry: TerminalImageEntry) {
        // 连续同因占位（如内联图片关闭时远端刷图）合并为一条，
        // 不让占位挤掉真正的图片条目。
        if entry.imageData == nil,
           let last = inlineImages.last, last.imageData == nil,
           last.unsupportedReason == entry.unsupportedReason {
            return
        }
        inlineImages.append(entry)
        var totalBytes = inlineImages.reduce(0) { $0 + ($1.imageData?.count ?? 0) }
        while inlineImages.count > 20 || totalBytes > 20 * 1024 * 1024 {
            let removed = inlineImages.removeFirst()
            totalBytes -= removed.imageData?.count ?? 0
        }
    }

    func removeInlineImage(id: UUID) {
        inlineImages.removeAll { $0.id == id }
    }

    func clearInlineImages() {
        inlineImages.removeAll()
    }

    /// 密码提示启发式：最近输出含 password/passphrase/密码 时怀疑在输密码，
    /// 预测回显硬禁用，直到出现换行输出（登录完成/失败）解除。
    @MainActor
    private func updatePasswordPromptHeuristic(_ bytes: [UInt8]) {
        let text = String(decoding: bytes.suffix(512), as: UTF8.self).lowercased()
        if text.contains("password") || text.contains("passphrase")
            || text.contains("密码") || text.contains("口令") {
            passwordPromptSuspected = true
            // 已预测显示的字符必须擦除，不能只清队列留屏上。
            rollbackPrediction()
        } else if passwordPromptSuspected, bytes.contains(0x0A) {
            passwordPromptSuspected = false
        }
    }

    /// 预测回显对账（见 PredictedEchoReconciler）：回显分片、
    /// CJK 宽度、分叉回滚都在对账器内处理。
    @MainActor
    private func reconcilePrediction(with bytes: [UInt8]) -> [UInt8] {
        let visible = prediction.reconcile(with: bytes)
        if prediction.isEmpty {
            predictionSuspendedUntilEcho = false
        }
        return visible
    }

    @MainActor
    private func rollbackPrediction() {
        let rollback = prediction.rollback()
        if !rollback.isEmpty { emitOutput(ArraySlice(rollback)) }
    }

    /// 是否允许预测回显：设置开启 + 非 alternate screen +
    /// 非密码提示 + 非命令运行中 + 已连接。
    var predictionAllowed: Bool {
        guard let appState = lastAppState else { return false }
        return appState.settings.predictiveEchoEnabled
            && !alternateScreenActive
            && !passwordPromptSuspected
            && !commandRunning
            && !predictionSuspendedUntilEcho
            && state == .connected
    }

    /// 回滚纯文本（去 ANSI），供保存/分享。
    func scrollbackText() -> String {
        Self.stripANSI(String(decoding: outputRing.snapshot(), as: UTF8.self))
    }

    private static func containsAlternateScreen(_ bytes: [UInt8]) -> Bool {
        let text = String(decoding: bytes, as: UTF8.self)
        return text.contains("\u{1b}[?1049h") || text.contains("\u{1b}[?47h")
            || text.contains("\u{1b}[?1047h")
    }

    /// 在捕获字节里找 shell 提示符行的起始位置（字节偏移）。
    /// 提示符形如 `root@host:~# ` / `user@host:~$ `，且是最后一行。
    private static func bannerSplitIndex(in bytes: [UInt8]) -> Int? {
        // 找最后一个换行符，提示符在它之后。
        guard let lastNewline = bytes.lastIndex(of: 0x0a) else { return nil }
        let tail = Array(bytes[(lastNewline + 1)...])
        let tailText = stripANSI(String(decoding: tail, as: UTF8.self))
        guard isPromptLine(tailText) else { return nil }
        return lastNewline + 1
    }

    private static func isPromptLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 160 else { return false }
        // 裸提示符（root 的 #、sh 的 $、zsh 的 %、fish 的 >）。
        if ["#", "$", "%", ">"].contains(trimmed) { return true }
        guard trimmed.count >= 2,
              let last = trimmed.last, "#$>%".contains(last) else {
            return false
        }
        // 典型提示符包含 @ / 冒号路径 / 家目录或路径斜杠 / 方括号，
        // 避免把普通输出行误判为提示符。覆盖 zsh、fish 与自定义
        // PS1（如 [user@host dir]$、~/proj %）。
        return trimmed.contains("@") || trimmed.contains(":")
            || trimmed.contains("~") || trimmed.contains("/")
            || trimmed.contains("[")
    }

    /// OSC 133 A/B（shell integration 提示符开始）是比文本启发式
    /// 更可靠的 MOTD 分界：banner 为标记之前内容，标记起原样
    /// 喂终端（扫描器照常上报 promptStart/commandStart）。
    private static func osc133PromptSplitIndex(in bytes: [UInt8]) -> Int? {
        let markers: [[UInt8]] = [
            Array("\u{1B}]133;A".utf8), Array("\u{1B}]133;B".utf8),
        ]
        var earliest: Int?
        for marker in markers where bytes.count >= marker.count {
            for start in 0...(bytes.count - marker.count) {
                if Array(bytes[start..<(start + marker.count)]) == marker {
                    if earliest == nil || start < earliest! {
                        earliest = start
                    }
                    break
                }
            }
        }
        return earliest
    }

    static func stripANSI(_ text: String) -> String {
        var result = text
        // CSI 序列与 OSC 序列、回车。
        result = result.replacingOccurrences(
            of: "\u{1b}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        result = result.replacingOccurrences(
            of: "\u{1b}\\][^\u{07}\u{1b}]*(\u{07}|\u{1b}\\\\)", with: "", options: .regularExpression)
        // DCS/APC/SOS/PM 字符串序列（sixel/kitty graphics/tmux
        // passthrough）与字符集序列，导出/回滚文本不留载荷残渣。
        result = result.replacingOccurrences(
            of: "\u{1b}[P_^X][^\u{1b}]*(\u{1b}\\\\)?", with: "", options: .regularExpression)
        result = result.replacingOccurrences(
            of: "\u{1b}[ -/]*[0-~]", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "\r", with: "")
        return result
    }

    // MARK: - PTY / 保活 / 延迟

    private func startPTY(appState: AppState, generation: Int) {
        guard let connection else { return }
        ptyTask?.cancel()
        ptyTask = Task { [weak self] in
            guard let self else { return }
            let request = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true, term: "xterm-256color",
                terminalCharacterWidth: max(self.cols, 10),
                terminalRowHeight: max(self.rows, 5),
                terminalPixelWidth: 0, terminalPixelHeight: 0,
                terminalModes: SSHTerminalModes([:]))
            do {
                try await connection.client.withPTY(request) { inbound, outbound in
                    // 旧代次 PTY 迟到就绪：不接管 writer、不发启动序列。
                    guard self.connectionGeneration == generation,
                          !self.userClosed else { return }
                    self.writer = outbound
                    self.lastSentCols = request.terminalCharacterWidth
                    self.lastSentRows = request.terminalRowHeight
                    // 启动序列：默认目录 → tmux attach → 启动命令。
                    // 项18 恢复重连例外：不执行主机启动命令（不自动执行
                    // 命令）；有 tmux 只 attach（远端现场含工作目录），
                    // 无 tmux 只 cd 回快照工作目录。
                    var startup: [String] = []
                    if self.restoredPendingReconnect {
                        let tmux = self.pendingRestoreTmuxSession
                            ?? self.host.tmuxSession
                        if !tmux.isEmpty {
                            startup.append("tmux new-session -A -s \(Self.shellQuoted(tmux))")
                        } else if let directory = self.pendingRestoreDirectory
                                    ?? (self.host.defaultDirectory.isEmpty
                                        ? nil : self.host.defaultDirectory) {
                            startup.append("cd \(Self.shellQuoted(directory))")
                        }
                        // @Published 清除回主线程，避免后台发布警告。
                        Task { @MainActor in
                            self.restoredPendingReconnect = false
                            self.pendingRestoreDirectory = nil
                            self.pendingRestoreTmuxSession = nil
                        }
                    } else {
                        if !self.host.defaultDirectory.isEmpty {
                            startup.append("cd \(Self.shellQuoted(self.host.defaultDirectory))")
                        }
                        if !self.host.tmuxSession.isEmpty {
                            startup.append("tmux new-session -A -s \(Self.shellQuoted(self.host.tmuxSession))")
                        }
                        if !self.host.startupCommand.isEmpty {
                            startup.append(self.host.startupCommand)
                        }
                    }
                    if !startup.isEmpty {
                        let line = startup.joined(separator: "; ") + "\n"
                        try? await outbound.write(ByteBuffer(string: line))
                    }
                    for try await output in inbound {
                        switch output {
                        case .stdout(let buffer), .stderr(let buffer):
                            let bytes = Array(buffer.readableBytesView)
                            await MainActor.run {
                                guard self.connectionGeneration == generation
                                else { return }
                                self.handleOutput(bytes)
                            }
                        }
                    }
                    // PTY 正常结束（远端关闭 shell）：视为断开。
                    await MainActor.run {
                        self.handleUnexpectedDisconnect(
                            appState: appState, generation: generation,
                            reason: L10n.t("terminal.disconnected.remote"))
                    }
                }
            } catch {
                await MainActor.run {
                    self.handleUnexpectedDisconnect(
                        appState: appState, generation: generation,
                        reason: error.localizedDescription)
                }
            }
        }
    }

    @MainActor
    private func handleUnexpectedDisconnect(appState: AppState,
                                            generation: Int? = nil,
                                            reason: String) {
        if let generation, generation != connectionGeneration { return }
        guard !userClosed, state == .connected || state == .connecting else { return }
        flushBannerCaptureAsIs()
        // 断开即新代次：排队输入、探活、保活、横幅超时全部作废，
        // 终端模式清零（alternate screen/bracketed paste 不残留）。
        connectionGeneration += 1
        inputQueueLock.lock()
        _ = inputQueue.advanceGeneration()
        inputQueueLock.unlock()
        keepaliveTask?.cancel()
        keepaliveTask = nil
        bannerTimeoutTask?.cancel()
        resizeWorkItem?.cancel()
        lastSentCols = 0
        lastSentRows = 0
        probeTracker.reset()
        resetTerminalModes()
        connection = nil
        writer = nil
        latencyMs = nil
        state = .disconnected(reason)
        WidgetSnapshotWriter.writeBasic(host: host, online: false, state: appState)
        lastError = reason
        onRestoreDirty?()
        onConnectionStateChanged?()
        notifyDisconnected(appState: appState, reason: reason)
        updateLiveActivity(appState: appState)
        scheduleReconnect(appState: appState)
    }

    private func startKeepalive(generation: Int? = nil) {
        let generation = generation ?? connectionGeneration
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                // 省电模式或系统低电量时保活/延迟测量降频，减少 exec 通道抢占。
                let saving = (self?.lastAppState?.settings.powerSavingEnabled ?? false)
                    || ProcessInfo.processInfo.isLowPowerModeEnabled
                let interval: UInt64 = saving ? 60_000_000_000 : 15_000_000_000
                try? await Task.sleep(nanoseconds: interval)
                guard let self, self.connectionGeneration == generation,
                      let connection = self.connection else { return }
                if !connection.isConnected {
                    // 客户端已明确断开：连续确认后走断开流程，
                    // 不让状态栏永远显示「已连接」。
                    let dead = await MainActor.run {
                        self.probeTracker.record(success: false)
                    }
                    if dead {
                        await MainActor.run {
                            if let appState = self.lastAppState {
                                self.handleUnexpectedDisconnect(
                                    appState: appState, generation: generation,
                                    reason: L10n.t("terminal.disconnected.network"))
                            }
                        }
                        return
                    }
                    continue
                }
                await self.measureLatency(generation: generation)
            }
        }
    }

    /// 用一条 SSH exec 往返测量会话延迟并刷新状态展示。
    /// 在途去重（保活/网络切换/连接完成并发调用只跑一条），
    /// 6 秒超时（半开连接 exec 可能永不返回），失败计入
    /// 连续失败计数但单次失败不断开。返回是否探活成功。
    @MainActor
    @discardableResult
    func measureLatency(generation: Int? = nil) async -> Bool {
        let generation = generation ?? connectionGeneration
        guard generation == connectionGeneration,
              let connection, connection.isConnected else {
            if generation == connectionGeneration { latencyMs = nil }
            return false
        }
        guard !probeInFlight else { return latencyMs != nil }
        probeInFlight = true
        defer { probeInFlight = false }
        let start = Date()
        let succeeded = await Self.probeExec(connection: connection,
                                             timeoutSeconds: 6)
        guard generation == connectionGeneration, !userClosed else {
            return false
        }
        if succeeded {
            latencyMs = Date().timeIntervalSince(start) * 1000
            probeTracker.record(success: true)
        } else {
            latencyMs = nil
            // exec 通道失败可能只是 MaxSessions/通道抢占，
            // PTY 还活着时绝不因探活失败断开；只有客户端
            // 本身已断开且连续失败达阈值才走断开流程。
            let dead = probeTracker.record(success: false)
            if dead, !connection.isConnected, let appState = lastAppState {
                handleUnexpectedDisconnect(
                    appState: appState, generation: generation,
                    reason: L10n.t("terminal.disconnected.network"))
                return false
            }
        }
        if let appState = lastAppState {
            updateLiveActivity(appState: appState)
        }
        return succeeded
    }

    /// 带超时的 exec 探活：超时放弃等待（底层任务迟到完成
    /// 结果被丢弃），不让半开连接把探活永久挂住。
    private static func probeExec(connection: SSHConnection,
                                  timeoutSeconds: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func resume(_ value: Bool) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            Task {
                do {
                    _ = try await connection.exec("true",
                                                  maxResponseSize: 1024)
                    resume(true)
                } catch {
                    resume(false)
                }
            }
            Task {
                try? await Task.sleep(
                    nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                resume(false)
            }
        }
    }

    // MARK: - 自动重连（倒计时 + 可取消）

    @MainActor
    func scheduleReconnect(appState: AppState) {
        guard appState.settings.autoReconnect, !userClosed,
              pendingHostKey == nil else { return }
        reconnectTask?.cancel()
        reconnectGeneration += 1
        let generation = reconnectGeneration
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            var attempt = 0
            while !Task.isCancelled, !self.userClosed, attempt < 8 {
                // 期间手动连接/关闭/新调度已接管：旧循环退出，
                // 不覆盖新状态、不重复发起连接。
                guard self.reconnectGeneration == generation else { return }
                attempt += 1
                let delay = Int(min(pow(2.0, Double(attempt)), 30.0))
                await MainActor.run {
                    guard self.reconnectGeneration == generation else { return }
                    self.state = .reconnecting(attempt: attempt)
                    self.updateLiveActivity(appState: appState)
                }
                // 逐秒倒计时，UI 显示剩余秒数并可取消。
                var remaining = delay
                while remaining > 0, !Task.isCancelled, !self.userClosed,
                      self.reconnectGeneration == generation {
                    let current = remaining
                    await MainActor.run {
                        guard self.reconnectGeneration == generation else { return }
                        self.reconnectCountdown = current
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    remaining -= 1
                }
                await MainActor.run {
                    if self.reconnectGeneration == generation {
                        self.reconnectCountdown = nil
                    }
                }
                if Task.isCancelled || self.userClosed
                    || self.reconnectGeneration != generation { return }
                // 设置中途关掉自动重连：立即停，不再发起连接。
                guard appState.settings.autoReconnect else { break }
                do {
                    try await self.connect(state: appState, isReconnect: true)
                    return
                } catch {
                    // 指纹未确认/已变更：停自动重连，等用户在会话层确认，避免无限循环。
                    if self.pendingHostKey != nil { break }
                    continue
                }
            }
            await MainActor.run {
                guard self.reconnectGeneration == generation else { return }
                self.reconnectCountdown = nil
                if !self.userClosed, self.state != .connected {
                    self.state = .disconnected(self.lastError)
                    self.updateLiveActivity(appState: appState)
                }
            }
        }
    }

    /// 用户取消自动重连：停倒计时，保持断开状态，可手动重连。
    @MainActor
    func cancelReconnect() {
        reconnectGeneration += 1
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectCountdown = nil
        if state != .connected, state != .connecting {
            state = .disconnected(lastError)
        }
        if let appState = lastAppState {
            updateLiveActivity(appState: appState)
        }
    }

    // MARK: - 网络切换恢复

    /// Wi-Fi / 蜂窝等网络路径变化时由 SessionManager 调用。
    @MainActor
    func handleNetworkChange(kind: String) {
        guard let appState = lastAppState, !userClosed else { return }
        networkNoticeKind = kind
        networkNoticeGeneration += 1
        let noticeGeneration = networkNoticeGeneration
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await MainActor.run {
                // 只清自己那条提示，新提示不被旧定时误清。
                if self?.networkNoticeGeneration == noticeGeneration {
                    self?.networkNoticeKind = nil
                }
            }
        }
        switch state {
        case .connected:
            // 已连接：连续探活 3 次全失败才判定半开连接已死，
            // 单次抖动（切网瞬间通道抢占）不断开。
            let generation = connectionGeneration
            Task { [weak self] in
                guard let self else { return }
                for attempt in 0..<3 {
                    if attempt > 0 {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                    guard self.connectionGeneration == generation,
                          self.state == .connected, !self.userClosed else {
                        return
                    }
                    if await self.measureLatency(generation: generation) {
                        return
                    }
                }
                await MainActor.run {
                    guard self.connectionGeneration == generation,
                          self.state == .connected else { return }
                    self.handleUnexpectedDisconnect(
                        appState: appState, generation: generation,
                        reason: L10n.t("terminal.disconnected.network"))
                }
            }
        case .disconnected, .reconnecting:
            // 已断开且允许自动重连：不等倒计时，立即重试。
            guard appState.settings.autoReconnect, pendingHostKey == nil else { return }
            reconnectGeneration += 1
            reconnectTask?.cancel()
            reconnectTask = nil
            reconnectCountdown = nil
            Task { try? await self.connect(state: appState, isReconnect: true) }
        default:
            break
        }
    }

    // MARK: - 断开通知 / Live Activity

    private func notifyDisconnected(appState: AppState, reason: String) {
        guard appState.settings.disconnectNotifyEnabled else { return }
        Notify.post(title: L10n.tf("notify.disconnected.title", hostDisplayName),
                    body: reason,
                    identifier: "freeshell-disconnected-\(id.uuidString)")
    }

    @MainActor
    func updateLiveActivity(appState: AppState) {
        let statusText: String
        let connected: Bool
        switch state {
        case .connected:
            statusText = L10n.t("terminal.connected")
            connected = true
        case .connecting:
            statusText = L10n.t("terminal.connecting")
            connected = false
        case .reconnecting(let attempt):
            statusText = L10n.tf("terminal.reconnecting", attempt)
            connected = false
        case .disconnected:
            statusText = L10n.t("terminal.disconnected")
            connected = false
        case .idle:
            LiveActivityManager.shared.end(sessionID: id)
            return
        }
        LiveActivityManager.shared.startOrUpdate(
            hostID: host.id, hostName: hostDisplayName, statusText: statusText,
            latencyMs: latencyMs.map { Int($0.rounded()) }, connected: connected,
            enabled: appState.settings.liveActivityEnabled, sessionID: id)
    }

    // MARK: - 输入 / 尺寸 / 关闭

    /// 输入直发入口：入队到单消费者串行队列保序写 PTY（不再每键一个无序 Task）。
    /// 键盘条/片段/粘贴/软键盘统一经 TerminalView.send 进 delegate 再到这里，
    /// 以触发 SwiftTerm 的立即显示窗口（150ms 内回显不等帧率节流）。
    /// 断开/空闲时输入直接丢弃并节流提示，绝不排队灌进下一次
    /// 连接；队列带代次与字节/条数上限（见 TerminalInputQueuePolicy）。
    /// - Returns: 是否已入队。
    @discardableResult
    func send(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty else { return false }
        guard state == .connected || state == .connecting else {
            notifyInputDropped()
            return false
        }
        if bannerCapturing {
            Task { @MainActor in self.flushBannerCaptureAsIs() }
        }
        inputQueueLock.lock()
        let generation = inputQueue.generation
        let accepted = inputQueue.enqueue(byteCount: bytes.count)
        inputQueueLock.unlock()
        guard accepted else {
            notifyInputDropped()
            return false
        }
        lastInputAt = Date()
        // 先入队成功再预测显示，避免预测了却没发出去的字符。
        maybePredictEcho(bytes)
        ensureSendLoop()
        sendContinuation?.yield((inputGeneration: generation,
                                 connectionGeneration: connectionGeneration,
                                 bytes: bytes))
        return true
    }

    private func notifyInputDropped() {
        let now = Date()
        if let last = lastInputDroppedNoticeAt,
           now.timeIntervalSince(last) < 3 { return }
        lastInputDroppedNoticeAt = now
        Task { @MainActor in
            self.postNotice(L10n.t("terminal.input.dropped"))
        }
    }

    private func ensureSendLoop() {
        guard sendTask == nil else { return }
        let stream = AsyncStream<(inputGeneration: Int, connectionGeneration: Int, bytes: [UInt8])> { continuation in
            sendContinuation = continuation
        }
        sendTask = Task { [weak self] in
            for await item in stream {
                guard let self else { continue }
                self.inputQueueLock.lock()
                let currentGeneration = self.inputQueue.generation
                self.inputQueueLock.unlock()
                // 旧代次排队输入（断线前敲的）一律丢弃。
                guard item.inputGeneration == currentGeneration,
                      !self.userClosed else { continue }
                defer {
                    self.inputQueueLock.lock()
                    self.inputQueue.dequeue(byteCount: item.bytes.count,
                                            generation: item.inputGeneration)
                    self.inputQueueLock.unlock()
                }
                // writer 尚未就绪（连接中）时短暂等待，避免丢首批输入；
                // 等待期间代次变化（断开/关闭）立即放弃。
                var waited = 0
                while self.writer == nil, waited < 40, !self.userClosed,
                      self.state == .connecting || self.state == .connected {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    waited += 1
                    self.inputQueueLock.lock()
                    let generationNow = self.inputQueue.generation
                    self.inputQueueLock.unlock()
                    if generationNow != item.inputGeneration { break }
                }
                self.inputQueueLock.lock()
                let generationAfterWait = self.inputQueue.generation
                self.inputQueueLock.unlock()
                guard generationAfterWait == item.inputGeneration,
                      let writer = self.writer else { continue }
                let start = Date()
                do {
                    try await writer.write(ByteBuffer(bytes: item.bytes))
                } catch {
                    // 写失败即连接已死：走断开+自动重连，不静默吞输入。
                    await MainActor.run {
                        if let appState = self.lastAppState {
                            self.handleUnexpectedDisconnect(
                                appState: appState,
                                generation: item.connectionGeneration,
                                reason: error.localizedDescription)
                        }
                    }
                    continue
                }
                await MainActor.run {
                    guard self.connectionGeneration == item.connectionGeneration
                    else { return }
                    self.localWriteMs = Date().timeIntervalSince(start) * 1000
                    self.lastWriteDoneAt = Date()
                }
            }
        }
    }

    /// 实验性预测回显：可打印文本（含 CJK/IME 整段提交）、
    /// 非 alternate screen、非密码提示、非命令运行中时先本地
    /// 显示，服务器回显到达后对账（见 PredictedEchoReconciler）。
    /// 控制键（Ctrl-C/退格/回车等）先回滚未对账预测再发送，
    /// 避免预测字符与控制效果叠加错位。
    private func maybePredictEcho(_ bytes: [UInt8]) {
        if bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }) {
            if !prediction.isEmpty {
                Task { @MainActor in self.rollbackPrediction() }
            }
            return
        }
        guard predictionAllowed else { return }
        if prediction.predict(bytes) {
            if prediction.pendingByteCount > 64 {
                // 预测积压过多说明回显异常：回滚并暂停预测，
                // 直到下一次输出到达再恢复。
                let rollback = prediction.rollback()
                predictionSuspendedUntilEcho = true
                emitOutput(ArraySlice(rollback))
                return
            }
            emitOutput(ArraySlice(bytes))
        }
    }

    func send(text: String) {
        send(Array(text.utf8))
    }

    /// resize（旋转 / 折叠展开 / Stage Manager 拖拽 / 外接屏）：
    /// 只更新行列并节流发送 PTY window-change，绝不重连、不清回滚，
    /// 会话与远端进程（尤其 tmux）不受影响。拖拽中的中间尺寸合并，
    /// 停稳 120ms 后发最终尺寸；与上次已发相同则跳过。
    /// 分屏/多窗口时只有焦点窗格驱动 PTY 尺寸，另一窗格的
    /// sizeChanged 不抢尺寸（否则两窗格尺寸来回抖动）。
    func resize(cols: Int, rows: Int, paneID: UUID? = nil) {
        if let paneID, !isFocusedPane(paneID) { return }
        let clampedCols = min(max(cols, 10), 1000)
        let clampedRows = min(max(rows, 5), 500)
        self.cols = clampedCols
        self.rows = clampedRows
        guard writer != nil else { return }
        scheduleResizeSend(retry: false)
    }

    private func scheduleResizeSend(retry: Bool) {
        resizeWorkItem?.cancel()
        let generation = connectionGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.connectionGeneration == generation,
                  let writer = self.writer else { return }
            guard self.cols != self.lastSentCols
                    || self.rows != self.lastSentRows else { return }
            let targetCols = self.cols
            let targetRows = self.rows
            Task {
                do {
                    try await writer.changeSize(cols: targetCols, rows: targetRows,
                                                 pixelWidth: 0, pixelHeight: 0)
                    await MainActor.run {
                        guard self.connectionGeneration == generation else { return }
                        // 成功后才记已发尺寸；期间尺寸又变则补发最终值。
                        self.lastSentCols = targetCols
                        self.lastSentRows = targetRows
                        if self.cols != targetCols || self.rows != targetRows {
                            self.scheduleResizeSend(retry: false)
                        }
                    }
                } catch {
                    // 发送失败不记已发，稍后重试一次（旧实现先记
                    // 已发再忽略失败，尺寸永远对不上）。
                    await MainActor.run {
                        guard self.connectionGeneration == generation,
                              !retry else { return }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            self.scheduleResizeSend(retry: true)
                        }
                    }
                }
            }
        }
        resizeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: workItem)
    }

    @MainActor
    func close() async {
        userClosed = true
        connectionGeneration += 1
        reconnectGeneration += 1
        inputQueueLock.lock()
        _ = inputQueue.advanceGeneration()
        inputQueueLock.unlock()
        reconnectTask?.cancel()
        reconnectTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        ptyTask?.cancel()
        ptyTask = nil
        bannerTimeoutTask?.cancel()
        bannerTimeoutTask = nil
        resizeWorkItem?.cancel()
        resizeWorkItem = nil
        lastSentCols = 0
        lastSentRows = 0
        sendContinuation?.finish()
        sendContinuation = nil
        sendTask?.cancel()
        sendTask = nil
        resetTerminalModes(clearBanner: true)
        inlineImages.removeAll()
        bannerCapturing = false
        bannerBytes = []
        reconnectCountdown = nil
        networkNoticeKind = nil
        latencyMs = nil
        pendingHostKey = nil
        lastPasswordOverride = nil
        LiveActivityManager.shared.end(sessionID: id)
        await connection?.close()
        connection = nil
        writer = nil
        state = .idle
        onConnectionStateChanged?()
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// 多会话管理 + 网络变化感知。
final class SessionManager: ObservableObject {
    @Published var sessions: [TerminalSession] = []
    @Published var activeSessionID: UUID? {
        didSet { if oldValue != activeSessionID { scheduleRestoreSave() } }
    }
    /// 分屏第二会话（与 active 并排显示），nil 表示单会话。
    @Published var splitSessionID: UUID? {
        didSet { if oldValue != splitSessionID { scheduleRestoreSave() } }
    }
    /// 广播模式：输入同时发往所有已连接会话。默认关，UI 必须醒目标识防误发。
    @Published var broadcastEnabled = false
    private let pathMonitor = NWPathMonitor()
    private var lastPathStatus: NWPath.Status?
    private var lastInterfaceKind: String?
    private weak var appState: AppState?
    // 项18 恢复持久化状态
    private var restoreSaveWorkItem: DispatchWorkItem?
    private var restoreSavePending = false
    private var didAttemptRestore = false
    /// 用户在设置页清除恢复数据后暂停落盘，直到显式新建/关闭会话
    /// 或重新开启开关，避免刚清完就被后台保存写回。
    private var restoreSaveSuppressed = false

    init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let kind = Self.interfaceKind(of: path)
            let previousStatus = self.lastPathStatus
            let previousKind = self.lastInterfaceKind
            self.lastPathStatus = path.status
            self.lastInterfaceKind = kind
            guard previousStatus != nil, path.status == .satisfied else { return }
            // 网络恢复或接口类型变化（Wi-Fi ↔ 蜂窝）：通知各会话恢复/探活。
            if previousStatus != .satisfied || (previousKind != nil && previousKind != kind) {
                DispatchQueue.main.async {
                    for session in self.sessions {
                        session.handleNetworkChange(kind: kind)
                    }
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "freeshell.pathmonitor"))
    }

    private static func interfaceKind(of path: NWPath) -> String {
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "wired" }
        return "other"
    }

    /// 打开会话。默认重复连接同主机时聚焦已有已连接/连接中
    /// 会话，不再叠一条新连接；显式「新会话/分屏新建」传
    /// allowDuplicate=true。已断开会话复用并刷新主机配置。
    @MainActor
    func openSession(host: HostProfile, state: AppState,
                     passwordOverride: String? = nil,
                     activate: Bool = true,
                     allowDuplicate: Bool = false) async throws -> TerminalSession {
        appState = state
        restoreSaveSuppressed = false
        if !allowDuplicate,
           let existing = sessions.last(where: {
               $0.host.id == host.id
                   && ($0.state == .connected || $0.state == .connecting)
           }) {
            attachRestoreTracking(existing)
            if activate { activeSessionID = existing.id }
            return existing
        }
        // 复用同主机已断开的会话（如指纹待确认的会话），避免每次尝试都堆一个新会话。
        let session: TerminalSession
        if !allowDuplicate,
           let existing = sessions.last(where: {
               $0.host.id == host.id && $0.connection == nil
                   && $0.state != .connecting && $0.state != .connected
           }) {
            existing.refreshHostProfile(host)
            session = existing
        } else {
            session = TerminalSession(host: host)
            sessions.append(session)
        }
        attachRestoreTracking(session)
        do {
            try await session.connect(state: state, passwordOverride: passwordOverride)
        } catch {
            // 连接失败（含指纹待确认）会话仍在列表里，同样留恢复快照。
            scheduleRestoreSave(immediate: true)
            refreshBroadcastState()
            throw error
        }
        scheduleRestoreSave(immediate: true)
        refreshBroadcastState()
        // 连接成功后才切到会话页：失败（含指纹待确认）时留在当前页，
        // 保证主机页的信任 Alert 能正常弹出。
        if activate { activeSessionID = session.id }
        return session
    }

    @MainActor
    func closeSession(_ session: TerminalSession) async {
        restoreSaveSuppressed = false
        await session.close()
        sessions.removeAll { $0.id == session.id }
        if splitSessionID == session.id { splitSessionID = nil }
        if activeSessionID == session.id {
            activeSessionID = sessions.last?.id
        }
        refreshBroadcastState()
        // 用户显式关闭的会话不进恢复列表，立即落盘（含空列表）。
        scheduleRestoreSave(immediate: true)
    }

    /// 设置变化广播到全部会话（开关即时生效，见
    /// TerminalSession.applySettingsChange）。
    @MainActor
    func applySettingsChange(state: AppState) {
        appState = state
        for session in sessions {
            session.applySettingsChange(state: state)
        }
        refreshBroadcastState()
    }

    /// 已连接会话不足 2 个时广播自动关闭，避免第二条会话
    /// 日后连上时在用户不知情下被广播输入。
    func refreshBroadcastState() {
        if broadcastEnabled, broadcastTargetCount < 2 {
            broadcastEnabled = false
        }
    }

    // MARK: - 会话恢复（项18）

    private func attachRestoreTracking(_ session: TerminalSession) {
        session.onRestoreDirty = { [weak self] in
            self?.scheduleRestoreSave()
        }
        session.onConnectionStateChanged = { [weak self] in
            self?.refreshBroadcastState()
            self?.scheduleRestoreSave()
        }
    }

    /// 启动时恢复会话列表：只重建已断开占位（主机已删除则跳过），
    /// 绝不自动连接、绝不自动执行命令；用户点重连才走
    /// Keychain 凭据 + 生物识别门 + tmux/工作目录恢复。
    /// - Returns: 恢复的会话数。
    @MainActor
    @discardableResult
    func restoreSessions(state: AppState) -> Int {
        appState = state
        guard !didAttemptRestore else { return 0 }
        didAttemptRestore = true
        guard state.settings.sessionRestoreEnabled,
              let archive = SessionRestoreStore.load() else { return 0 }
        var restoredCount = 0
        for snapshot in archive.sessions {
            guard !sessions.contains(where: { $0.id == snapshot.id }),
                  let host = state.host(id: snapshot.hostID) else { continue }
            let session = TerminalSession(
                host: host, restored: snapshot,
                restoredMarker: L10n.t("session.restore.marker"))
            attachRestoreTracking(session)
            sessions.append(session)
            restoredCount += 1
        }
        if let active = archive.activeSessionID,
           sessions.contains(where: { $0.id == active }) {
            activeSessionID = active
        }
        if let split = archive.splitSessionID,
           split != activeSessionID,
           sessions.contains(where: { $0.id == split }) {
            splitSessionID = split
        }
        return restoredCount
    }

    /// 节流落盘：输出高频触发时合并，2.5 秒后写一次；
    /// immediate 用于进后台 / 会话增删等必须马上落盘的时机。
    func scheduleRestoreSave(immediate: Bool = false) {
        guard let appState, appState.settings.sessionRestoreEnabled,
              !restoreSaveSuppressed else { return }
        if immediate {
            restoreSaveWorkItem?.cancel()
            restoreSavePending = false
            saveRestoreSnapshotNow()
            return
        }
        // 已有待落盘任务则不顺延：持续输出时也能每 2.5 秒落一次，
        // 被杀时最多丢最近约 2.5 秒输出。
        guard !restoreSavePending else { return }
        restoreSavePending = true
        let workItem = DispatchWorkItem { [weak self] in
            self?.restoreSavePending = false
            self?.saveRestoreSnapshotNow()
        }
        restoreSaveWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: workItem)
    }

    func saveRestoreSnapshotNow() {
        guard let appState, appState.settings.sessionRestoreEnabled,
              !restoreSaveSuppressed else { return }
        let archive = SessionRestoreArchive(
            savedAt: Date(),
            sessions: sessions.map { $0.restoreSnapshot() },
            activeSessionID: activeSessionID,
            splitSessionID: splitSessionID)
        SessionRestoreStore.save(archive)
    }

    /// 设置页清除恢复数据：删沙盒 JSON 并暂停落盘（见 suppressed 说明）。
    func clearRestoreData() {
        restoreSaveWorkItem?.cancel()
        restoreSavePending = false
        restoreSaveSuppressed = true
        SessionRestoreStore.clear()
    }

    /// 重新开启恢复开关后恢复落盘并立即保存当前会话。
    func resumeRestoreSaving(state: AppState) {
        appState = state
        restoreSaveSuppressed = false
        scheduleRestoreSave(immediate: true)
    }

    func session(id: UUID?) -> TerminalSession? {
        sessions.first { $0.id == id }
    }

    /// 广播输入到除来源外的已连接会话（来源会话由其 TerminalView 正常发送）。
    func broadcast(_ bytes: [UInt8], from source: TerminalSession) {
        guard broadcastEnabled, broadcastTargetCount >= 2 else { return }
        for session in sessions where session.id != source.id && session.state == .connected {
            session.send(bytes)
        }
    }

    var broadcastTargetCount: Int {
        sessions.filter { $0.state == .connected }.count
    }
}
