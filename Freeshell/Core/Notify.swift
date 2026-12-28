import Foundation
import UserNotifications

/// 本地通知统一入口（命令完成 / BEL / 断开 / 监控告警 / 签名到期）。
enum Notify {
    static func post(title: String, body: String, identifier: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(identifier: identifier,
                                                content: content, trigger: nil)
            center.add(request, withCompletionHandler: nil)
        }
    }
}
