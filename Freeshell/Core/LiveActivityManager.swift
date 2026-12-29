import Foundation

#if canImport(ActivityKit)
import ActivityKit
#endif

/// Live Activity 管理（iOS 16.1+ 门控，低版本与签名不支持时静默退化）。
///
/// 说明：
/// - 本地启动的 Live Activity 不需要推送证书；自签名（AltStore / SideStore /
///   TrollStore / 开发者证书）下能否显示取决于系统与签名方式，失败时静默
///   退化为无 Live Activity，不影响会话本身。
/// - iOS 不允许 App 在后台长期保活 SSH；Live Activity 只展示最近一次
///   已知状态，不代表连接在后台持续存活。回前台后会话会自动重连。
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    private init() {}

    /// hostID -> Activity（用 Any 存储以兼容 iOS 14 部署目标）。
    private var activities: [String: Any] = [:]

    var isSupported: Bool {
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            return ActivityAuthorizationInfo().areActivitiesEnabled
        }
        #endif
        return false
    }

    func startOrUpdate(hostID: UUID, hostName: String, statusText: String,
                       latencyMs: Int?, connected: Bool, enabled: Bool) {
        guard enabled else {
            end(hostID: hostID)
            return
        }
        #if canImport(ActivityKit)
        guard #available(iOS 16.1, *) else { return }
        let key = hostID.uuidString
        let state = SessionActivityAttributes.ContentState(
            statusText: statusText, latencyMs: latencyMs, connected: connected)
        if let existing = activities[key] as? Activity<SessionActivityAttributes> {
            Task { await existing.update(using: state) }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attributes = SessionActivityAttributes(hostID: key, hostName: hostName)
        do {
            let activity = try Activity.request(attributes: attributes, contentState: state)
            activities[key] = activity
        } catch {
            // 签名/系统不支持时静默退化，不打扰用户。
        }
        #endif
    }

    /// 消费小组件 / Live Activity 待办（项11）。
    ///
    /// 主 App 回前台时应先调用本方法：返回动作并广播通知，
    /// 会话层据此执行（disconnect 关闭对应会话；reconnect/snippet
    /// 已镜像旧待办通道，由既有连接逻辑执行，这里仅作通知）。
    /// 父级整合点：FreeshellApp.consumePendingAction 开头调用一次；
    /// 未接入前 disconnect 待办会在 10 分钟后过期，不会误执行。
    @discardableResult
    func consumePendingWidgetAction() -> SharedPendingAction? {
        guard let action = SharedPendingActionStore.consume() else {
            return nil
        }
        var userInfo: [String: Any] = [
            "kind": action.kind.rawValue,
            "hostID": action.hostID
        ]
        if let command = action.command { userInfo["command"] = command }
        NotificationCenter.default.post(
            name: .freeshellPendingWidgetAction, object: nil,
            userInfo: userInfo)
        if action.kind == .disconnect,
           let uuid = UUID(uuidString: action.hostID) {
            end(hostID: uuid)
        }
        return action
    }

    func end(hostID: UUID) {
        #if canImport(ActivityKit)
        guard #available(iOS 16.1, *) else { return }
        let key = hostID.uuidString
        guard let existing = activities.removeValue(forKey: key)
                as? Activity<SessionActivityAttributes> else { return }
        Task { await existing.end(dismissalPolicy: .immediate) }
        #endif
    }
}
