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
/// - 活动按 sessionID 区分（同主机多会话互不覆盖）；调用方未传
///   sessionID 时回退 hostID（兼容旧调用点，整合后应传会话 id）。
///   更新带 staleDate，超时未更新系统自动标过期，不冒充实时。
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    private init() {}

    /// activityKey(sessionID 或 hostID) -> Activity（Any 存储兼容 iOS 14）。
    private var activities: [String: Any] = [:]
    /// activityKey -> hostID（按主机批量结束用）。
    private var hostByKey: [String: String] = [:]
    private let lock = NSLock()
    private static let staleAfterSeconds: TimeInterval = 15 * 60

    var isSupported: Bool {
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            return ActivityAuthorizationInfo().areActivitiesEnabled
        }
        #endif
        return false
    }

    func startOrUpdate(hostID: UUID, hostName: String, statusText: String,
                       latencyMs: Int?, connected: Bool, enabled: Bool,
                       sessionID: UUID? = nil) {
        let key = (sessionID ?? hostID).uuidString
        guard enabled else {
            end(key: key)
            return
        }
        #if canImport(ActivityKit)
        guard #available(iOS 16.1, *) else { return }
        let state = SessionActivityAttributes.ContentState(
            statusText: statusText, latencyMs: latencyMs, connected: connected)
        lock.lock()
        hostByKey[key] = hostID.uuidString
        let existing = activities[key] as? Activity<SessionActivityAttributes>
        lock.unlock()
        if let existing {
            update(existing, state: state)
            return
        }
        // App 重启后接管系统里遗留的同主机活动，避免重复新建；
        // 多余的重复活动直接结束，只留一个。
        let orphans = Activity<SessionActivityAttributes>.activities
            .filter { $0.attributes.hostID == hostID.uuidString }
        if let adopted = orphans.first {
            for extra in orphans.dropFirst() {
                Task { await extra.end(dismissalPolicy: .immediate) }
            }
            lock.lock()
            activities[key] = adopted
            lock.unlock()
            update(adopted, state: state)
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attributes = SessionActivityAttributes(hostID: hostID.uuidString,
                                                   hostName: hostName)
        do {
            let activity: Activity<SessionActivityAttributes>
            if #available(iOS 16.2, *) {
                activity = try Activity.request(
                    attributes: attributes,
                    content: ActivityContent(
                        state: state,
                        staleDate: Date().addingTimeInterval(
                            Self.staleAfterSeconds)))
            } else {
                activity = try Activity.request(attributes: attributes,
                                                contentState: state)
            }
            lock.lock()
            activities[key] = activity
            lock.unlock()
        } catch {
            // 签名/系统不支持时静默退化，不打扰用户。
        }
        #endif
    }

    #if canImport(ActivityKit)
    @available(iOS 16.1, *)
    private func update(_ activity: Activity<SessionActivityAttributes>,
                        state: SessionActivityAttributes.ContentState) {
        Task {
            if #available(iOS 16.2, *) {
                await activity.update(ActivityContent(
                    state: state,
                    staleDate: Date().addingTimeInterval(
                        Self.staleAfterSeconds)))
            } else {
                await activity.update(using: state)
            }
        }
    }
    #endif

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

    /// 结束指定会话的活动（整合后会话关闭应调用本方法）。
    func end(sessionID: UUID) {
        end(key: sessionID.uuidString)
    }

    /// 结束该主机的全部活动（含旧版按 hostID 建的）。
    func end(hostID: UUID) {
        lock.lock()
        let keys = hostByKey.filter { $0.value == hostID.uuidString }
            .map { $0.key } + [hostID.uuidString]
        lock.unlock()
        for key in Set(keys) { end(key: key) }
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            for activity in Activity<SessionActivityAttributes>.activities
            where activity.attributes.hostID == hostID.uuidString {
                Task { await activity.end(dismissalPolicy: .immediate) }
            }
        }
        #endif
    }

    private func end(key: String) {
        lock.lock()
        let existing = activities.removeValue(forKey: key)
        hostByKey[key] = nil
        lock.unlock()
        #if canImport(ActivityKit)
        guard #available(iOS 16.1, *),
              let activity = existing as? Activity<SessionActivityAttributes>
        else { return }
        Task { await activity.end(dismissalPolicy: .immediate) }
        #endif
    }
}
