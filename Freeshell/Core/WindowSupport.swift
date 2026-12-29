import Foundation
import SwiftUI
import UIKit

// MARK: - iPad / 外接屏多窗口（项12）
// Info.plist 已声明 UIApplicationSupportsMultipleScenes；这里补齐
// 「在新窗口打开主机 / 会话」入口与意图投递。全部入口以
// UIApplication.supportsMultipleScenes 门控（iPhone 上自动隐藏，
// iPad / Stage Manager / 外接屏可用），不改变单窗口行为。
// 会话对象由 AppEnvironment 共享，同一会话在两个窗口打开时
// 输出多路订阅（见 TerminalSession.addOutputSubscriber），resize
// 只发 PTY window-change，不重连、不丢会话。

/// 新窗口要打开的目标。
enum WindowIntent: Equatable {
    case hosts
    case host(UUID)
    case session(UUID)
    case settings
}

/// 全 App 共享状态容器：多场景下只创建一份，
/// 避免每个窗口各建一套 AppState / SessionManager 把会话拆散。
final class AppEnvironment: ObservableObject {
    static let shared = AppEnvironment()
    let state = AppState()
    let sessions = SessionManager()
    let languageManager = LanguageManager()
    private init() {}
}

/// 意图投递：requestSceneSessionActivation 带 token 的 NSUserActivity，
/// SceneDelegate 按 scene session 的 persistentIdentifier 登记，
/// SwiftUI 侧 SceneProbe 拿到本窗口标识后领取对应意图。
final class WindowIntentStore: ObservableObject {
    static let shared = WindowIntentStore()
    static let activityType = "com.sngxpro3.freeshell.window"

    @Published private(set) var revision = 0
    private var pendingByToken: [String: WindowIntent] = [:]
    private var intentBySceneID: [String: WindowIntent] = [:]
    private let lock = NSLock()

    private init() {}

    static var supportsMultipleWindows: Bool {
        UIApplication.shared.supportsMultipleScenes
    }

    /// 在新窗口打开目标；不支持多窗口时返回 false，调用方自行回退
    /// （如 ⌘N 在 iPhone 上退化为同主机新会话）。
    @discardableResult
    static func open(_ intent: WindowIntent) -> Bool {
        guard supportsMultipleWindows else { return false }
        let token = UUID().uuidString
        shared.lock.lock()
        shared.pendingByToken[token] = intent
        shared.lock.unlock()
        let activity = NSUserActivity(activityType: activityType)
        var info: [String: Any] = ["token": token]
        switch intent {
        case .hosts: info["kind"] = "hosts"
        case .host(let id): info["kind"] = "host"; info["id"] = id.uuidString
        case .session(let id): info["kind"] = "session"; info["id"] = id.uuidString
        case .settings: info["kind"] = "settings"
        }
        activity.userInfo = info
        UIApplication.shared.requestSceneSessionActivation(
            nil, userActivity: activity, options: nil) { _ in
                // 激活失败（系统拒绝 / 窗口数上限）：清掉待投递意图，
                // 不让它被之后任意新窗口误领。
                shared.lock.lock()
                shared.pendingByToken[token] = nil
                shared.lock.unlock()
            }
        return true
    }

    /// SceneDelegate 调用：把 userActivity 里的意图登记到该 scene。
    func register(activity: NSUserActivity?, sceneID: String) {
        guard let activity, activity.activityType == Self.activityType else { return }
        let info = activity.userInfo ?? [:]
        var intent: WindowIntent?
        if let token = info["token"] as? String {
            lock.lock()
            intent = pendingByToken.removeValue(forKey: token)
            lock.unlock()
        }
        if intent == nil {
            // token 已被消费 / 跨进程恢复时按 kind+id 直解。
            switch info["kind"] as? String {
            case "host":
                intent = (info["id"] as? String).flatMap(UUID.init(uuidString:))
                    .map(WindowIntent.host)
            case "session":
                intent = (info["id"] as? String).flatMap(UUID.init(uuidString:))
                    .map(WindowIntent.session)
            case "settings": intent = .settings
            case "hosts": intent = .hosts
            default: break
            }
        }
        guard let intent else { return }
        lock.lock()
        intentBySceneID[sceneID] = intent
        lock.unlock()
        DispatchQueue.main.async { self.revision += 1 }
    }

    /// SwiftUI 窗口领取本 scene 的意图（领取后清除，只生效一次）。
    func consume(sceneID: String?) -> WindowIntent? {
        guard let sceneID else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return intentBySceneID.removeValue(forKey: sceneID)
    }
}

extension Notification.Name {
    /// ⌘, 等快捷键请求切到设置页；userInfo["sceneID"] 限定目标窗口，
    /// 避免多窗口时所有窗口一起跳设置。
    static let freeshellOpenSettings = Notification.Name("freeshell.openSettings")
}

/// 探测本 SwiftUI 视图所在的 UIWindowScene 标识（persistentIdentifier），
/// 供多窗口意图领取与快捷键定向。视图挂到窗口后回调一次，标识变化再回调。
struct SceneProbe: UIViewRepresentable {
    var onSceneID: (String?) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onSceneID = onSceneID
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onSceneID = onSceneID
        view.report()
    }

    final class ProbeView: UIView {
        var onSceneID: ((String?) -> Void)?
        private var reported: String?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        func report() {
            let sceneID = window?.windowScene?.session.persistentIdentifier
            guard sceneID != reported else { return }
            reported = sceneID
            let callback = onSceneID
            DispatchQueue.main.async { callback?(sceneID) }
        }
    }
}
