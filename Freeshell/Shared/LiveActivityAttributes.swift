import Foundation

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
        /// 是否处于已连接状态（决定指示点颜色）。
        var connected: Bool
    }

    var hostID: String
    var hostName: String
}
#endif
