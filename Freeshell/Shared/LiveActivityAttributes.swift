import Foundation
import FreeshellKit

#if canImport(ActivityKit)
import ActivityKit

/// Live Activity 的共享属性定义：主 App 与小组件扩展共用同一份源码
/// （project.yml 把本文件同时编进两个 target），保证类型一致。
/// 仅 iOS 16.1+ 可用；最低系统仍是 iOS 14，调用方必须做可用性门控。
@available(iOS 16.1, iOSApplicationExtension 16.1, *)
struct SessionActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// 已由主 App 本地化的状态文案（已连接 / 重连中…）。
        var statusText: String
        /// 会话往返延迟（毫秒），未知为 nil。
        var latencyMs: Int?
        /// 是否处于已连接状态（决定指示点颜色与按钮组合）。
        var connected: Bool
    }

    var hostID: String
    var hostName: String
}
#endif

// MARK: - 共享待办动作（小组件 / Live Activity / 快捷指令 -> 主 App，项11）
//
// 原则：扩展进程绝不长连 SSH、不持有凭据。按钮意图只把动作写进
// App Group 待办并打开主 App，由主 App 在前台真正执行连接/断开/发命令。
//
// 与既有通道的兼容：
// - reconnect / snippet 同时镜像写入旧通道
//   SharedSettings.setPendingAction(hostID:command:)，现有主 App
//   （FreeshellApp.consumePendingAction + HostViews 连接逻辑）
//   无需改动即可执行：reconnect = 打开并连接该主机，
//   snippet = 连接后发送命令。
// - disconnect 没有旧通道对应物（旧通道只会连接），只写新待办；
//   主 App 需在 consumePendingAction 处先消费 SharedPendingActionStore，
//   命中 disconnect 时关闭对应会话（见 LiveActivityManager 的
//   consumePendingWidgetAction 与父级整合说明）。在主 App 接入前，
//   点断开只会打开 App，不会误连（本层会清掉同主机的旧待办）。
// - App Group 不可用（签名/ entitlement 失效）时 suite 为 nil，
//   所有读写静默失败不崩溃；按钮仍会打开主 App，用户可手动操作。

enum SharedPendingActionKind: String {
    case reconnect
    case snippet
    case disconnect
}

struct SharedPendingAction: Equatable {
    var kind: SharedPendingActionKind
    var hostID: String
    var command: String?
    var createdAt: Date
}

extension Notification.Name {
    /// 主 App 消费到小组件/Live Activity 待办时广播（userInfo 含
    /// kind / hostID / command），供会话层监听执行断开等动作。
    static let freeshellPendingWidgetAction =
        Notification.Name("freeshell.pendingWidgetAction")
}

enum SharedPendingActionStore {
    private static let kindKey = "freeshell.pendingAction.kind"
    private static let hostIDKey = "freeshell.pendingAction.hostID"
    private static let commandKey = "freeshell.pendingAction.command"
    private static let createdAtKey = "freeshell.pendingAction.createdAt"
    /// 小组件片段配置（主 App 可写入用户选定的片段；未写时用默认片段）。
    static let widgetSnippetNameKey = "freeshell.widgetSnippet.name"
    static let widgetSnippetCommandKey = "freeshell.widgetSnippet.command"
    /// 默认片段：只读、通用（磁盘用量）。
    static let defaultSnippetCommand = "df -h"
    /// 待办有效期：过期点击不执行，避免几天后打开 App 突然连/断。
    static let maxAge: TimeInterval = 10 * 60

    private static var defaults: UserDefaults? {
        UserDefaults(suiteName: WidgetSnapshotStore.defaultAppGroupID)
    }

    /// App Group 是否可用（签名失效退化判断，UI 可据此隐藏按钮文案承诺）。
    static var isAppGroupAvailable: Bool { defaults != nil }

    static func save(kind: SharedPendingActionKind, hostID: String,
                     command: String? = nil) {
        // hostID 必须是合法 UUID，拒绝任意字符串进入待办。
        guard UUID(uuidString: hostID) != nil else { return }
        let trimmedCommand = command.map {
            String($0.prefix(2000))
        }
        if let defaults {
            defaults.set(kind.rawValue, forKey: kindKey)
            defaults.set(hostID, forKey: hostIDKey)
            if let trimmedCommand, !trimmedCommand.isEmpty {
                defaults.set(trimmedCommand, forKey: commandKey)
            } else {
                defaults.removeObject(forKey: commandKey)
            }
            defaults.set(Date().timeIntervalSince1970, forKey: createdAtKey)
        }
        switch kind {
        case .reconnect:
            SharedSettings.setPendingAction(hostID: hostID, command: nil)
        case .snippet:
            SharedSettings.setPendingAction(hostID: hostID,
                                            command: trimmedCommand)
        case .disconnect:
            // 清掉同主机的旧待办，防止打开 App 后反而自动连接；
            // 其他主机的待办原样放回，不吞掉。
            if let legacy = SharedSettings.consumePendingAction(),
               legacy.hostID != hostID {
                SharedSettings.setPendingAction(hostID: legacy.hostID,
                                                command: legacy.command)
            }
        }
    }

    /// 查看待办（不清除）；过期返回 nil。
    static func peek() -> SharedPendingAction? {
        guard let defaults,
              let kindRaw = defaults.string(forKey: kindKey),
              let kind = SharedPendingActionKind(rawValue: kindRaw),
              let hostID = defaults.string(forKey: hostIDKey),
              UUID(uuidString: hostID) != nil else { return nil }
        let created = defaults.double(forKey: createdAtKey)
        let createdAt = created > 0
            ? Date(timeIntervalSince1970: created) : Date.distantPast
        guard Date().timeIntervalSince(createdAt) <= maxAge else { return nil }
        return SharedPendingAction(kind: kind, hostID: hostID,
                                   command: defaults.string(forKey: commandKey),
                                   createdAt: createdAt)
    }

    /// 取出并清除待办（主 App 前台消费时调用）。
    @discardableResult
    static func consume() -> SharedPendingAction? {
        let action = peek()
        if let defaults {
            defaults.removeObject(forKey: kindKey)
            defaults.removeObject(forKey: hostIDKey)
            defaults.removeObject(forKey: commandKey)
            defaults.removeObject(forKey: createdAtKey)
        }
        return action
    }

    /// 小组件要执行的片段：优先主 App 写入 App Group 的用户片段，
    /// 否则默认只读片段。name 为 nil 时 UI 用本地化默认名。
    static func widgetSnippet() -> (name: String?, command: String) {
        let name = defaults?.string(forKey: widgetSnippetNameKey)
        let command = defaults?.string(forKey: widgetSnippetCommandKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let command, !command.isEmpty {
            return (name, String(command.prefix(2000)))
        }
        return (nil, defaultSnippetCommand)
    }
}

// MARK: - 小组件 / Live Activity 意图（iOS 16/17 门控）
//
// 本文件同时编进主 App 与扩展：
// - WidgetReconnectIntent / WidgetRunSnippetIntent 供 iOS 17+
//   小组件 Button(intent:) 在扩展内执行（只写待办 + 打开 App）。
// - LiveActivityReconnectIntent / LiveActivityDisconnectIntent
//   供 iOS 17+ Live Activity 按钮（LiveActivityIntent 在主 App
//   进程执行，同样只写待办 + 打开 App，不在后台长连 SSH）。
// 低版本不注册这些意图：小组件退化深链，Live Activity 只显示状态。
// 编译器守卫：LiveActivityIntent 需 iOS 17 SDK（Xcode 15 / Swift 5.9），
// 旧 Xcode 编译时整段剔除，桌面小组件与旧版 Live Activity 照常。

#if canImport(AppIntents)
import AppIntents

@available(iOS 16.0, iOSApplicationExtension 16.0, *)
struct WidgetReconnectIntent: AppIntent {
    static var title: LocalizedStringResource = "widget.action.reconnect"
    static var description = IntentDescription("widget.action.reconnect.description")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "widget.action.host")
    var hostID: String

    init() { hostID = "" }
    init(hostID: String) { self.hostID = hostID }

    func perform() async throws -> some IntentResult {
        SharedPendingActionStore.save(kind: .reconnect, hostID: hostID)
        return .result()
    }
}

@available(iOS 16.0, iOSApplicationExtension 16.0, *)
struct WidgetRunSnippetIntent: AppIntent {
    static var title: LocalizedStringResource = "widget.action.snippet"
    static var description = IntentDescription("widget.action.snippet.description")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "widget.action.host")
    var hostID: String

    @Parameter(title: "widget.action.command")
    var command: String

    init() {
        hostID = ""
        command = SharedPendingActionStore.defaultSnippetCommand
    }

    init(hostID: String, command: String) {
        self.hostID = hostID
        self.command = command
    }

    func perform() async throws -> some IntentResult {
        SharedPendingActionStore.save(kind: .snippet, hostID: hostID,
                                      command: command)
        return .result()
    }
}

#if compiler(>=5.9)
@available(iOS 17.0, iOSApplicationExtension 17.0, *)
struct LiveActivityReconnectIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "widget.action.reconnect"
    static var description = IntentDescription("widget.action.reconnect.description")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "widget.action.host")
    var hostID: String

    init() { hostID = "" }
    init(hostID: String) { self.hostID = hostID }

    func perform() async throws -> some IntentResult {
        SharedPendingActionStore.save(kind: .reconnect, hostID: hostID)
        return .result()
    }
}

@available(iOS 17.0, iOSApplicationExtension 17.0, *)
struct LiveActivityDisconnectIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "widget.action.disconnect"
    static var description = IntentDescription("widget.action.disconnect.description")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "widget.action.host")
    var hostID: String

    init() { hostID = "" }
    init(hostID: String) { self.hostID = hostID }

    func perform() async throws -> some IntentResult {
        SharedPendingActionStore.save(kind: .disconnect, hostID: hostID)
        return .result()
    }
}
#endif
#endif
