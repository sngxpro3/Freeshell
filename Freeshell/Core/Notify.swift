import Foundation
import UserNotifications

/// 本地通知统一入口（命令完成 / BEL / 断开 / 监控告警 / 签名到期）。
/// 权限语义：post 不再每次请求授权（已拒绝时系统不会再弹，静默丢弃
/// 只会让用户以为通知开着）；授权只在用户打开相关开关时请求，
/// 设置页可查当前状态并引导去系统设置。
enum Notify {
    enum Permission: Equatable {
        case notDetermined, denied, authorized, provisional, ephemeral, unknown
    }

    static func permissionStatus(completion: @escaping (Permission) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let permission: Permission
            switch settings.authorizationStatus {
            case .notDetermined: permission = .notDetermined
            case .denied: permission = .denied
            case .authorized: permission = .authorized
            case .provisional: permission = .provisional
            case .ephemeral: permission = .ephemeral
            @unknown default: permission = .unknown
            }
            DispatchQueue.main.async { completion(permission) }
        }
    }

    /// 用户显式打开通知类开关时调用；回调是否可用（拒绝时 UI 应提示）。
    static func requestAuthorization(completion: @escaping (Bool) -> Void) {
        permissionStatus { permission in
            switch permission {
            case .authorized, .provisional, .ephemeral:
                completion(true)
            case .denied:
                completion(false)
            case .notDetermined, .unknown:
                UNUserNotificationCenter.current().requestAuthorization(
                    options: [.alert, .sound, .badge]) { granted, _ in
                    DispatchQueue.main.async { completion(granted) }
                }
            }
        }
    }

    static func post(title: String, body: String, identifier: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                break
            case .notDetermined:
                // 尚未询问过：请求一次，获批后补发本次通知。
                center.requestAuthorization(options: [.alert, .sound, .badge]) {
                    granted, _ in
                    guard granted else { return }
                    add(center: center, title: title, body: body,
                        identifier: identifier)
                }
                return
            default:
                return
            }
            add(center: center, title: title, body: body, identifier: identifier)
        }
    }

    private static func add(center: UNUserNotificationCenter, title: String,
                            body: String, identifier: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier,
                                            content: content, trigger: nil)
        center.add(request, withCompletionHandler: nil)
    }
}
