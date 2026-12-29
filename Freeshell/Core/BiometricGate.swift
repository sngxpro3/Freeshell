import Foundation
import UIKit
import LocalAuthentication
import CryptoKit
import FreeshellKit

/// 每主机生物识别门：主机开启 requireBiometrics 后，任何连接路径
/// （主机列表 / 详情 / 深链 / 小组件 / 快捷指令 / 批量 / 诊断 / 部署公钥）
/// 都在 SSHConnector 入口统一拦截。Face ID/Touch ID 成功放行；
/// 不可用或失败时回退 App PIN（已设置时）或设备密码；取消即中止连接，
/// 绝不绕过。凭据不经过本流程，只做身份确认。
/// 同一主机 5 分钟内已确认过则免重复（指纹信任后重连、同主机新会话），
/// 自动重连由调用方显式豁免，避免后台弹脸。
enum BiometricGate {
    private static var lastVerified: [UUID: Date] = [:]
    private static let graceSeconds: Double = 300
    private static let lock = NSLock()

    static func verify(host: HostProfile) async throws {
        guard host.requireBiometrics else { return }
        lock.lock()
        let last = lastVerified[host.id]
        lock.unlock()
        if let last, Date().timeIntervalSince(last) < graceSeconds { return }

        let name = host.name.isEmpty ? host.hostname : host.name
        let reason = L10n.tf("host.biometrics.reason", name)
        let context = LAContext()
        context.localizedCancelTitle = L10n.t("common.cancel")
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                     error: &error) {
            let ok = await evaluate(context, .deviceOwnerAuthenticationWithBiometrics,
                                    reason: reason)
            if ok {
                markVerified(host.id)
                return
            }
            // 生物识别失败/取消：有 PIN 走 PIN，否则走设备密码；都不行中止。
        }
        if KeychainStore.shared.string(for: KeychainStore.pinHashAccount) != nil {
            if await promptPIN(hostName: name) {
                markVerified(host.id)
                return
            }
            throw FreeshellError.message(L10n.t("host.biometrics.cancelled"))
        }
        let passcodeContext = LAContext()
        if passcodeContext.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            let ok = await evaluate(passcodeContext, .deviceOwnerAuthentication,
                                    reason: reason)
            if ok {
                markVerified(host.id)
                return
            }
        }
        throw FreeshellError.message(L10n.t("host.biometrics.unavailable"))
    }

    private static func markVerified(_ id: UUID) {
        lock.lock()
        lastVerified[id] = Date()
        lock.unlock()
    }

    private static func evaluate(_ context: LAContext, _ policy: LAPolicy,
                                 reason: String) async -> Bool {
        await withCheckedContinuation { continuation in
            context.evaluatePolicy(policy, localizedReason: reason) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }

    /// PIN 回退：顶层弹窗输入，与应用锁同一 PIN 哈希校验。
    @MainActor
    private static func promptPIN(hostName: String) async -> Bool {
        guard let presenter = topViewController() else { return false }
        return await withCheckedContinuation { continuation in
            let alert = UIAlertController(
                title: L10n.tf("host.biometrics.pin.title", hostName),
                message: L10n.t("host.biometrics.pin.message"),
                preferredStyle: .alert)
            alert.addTextField { field in
                field.isSecureTextEntry = true
                field.keyboardType = .numberPad
                field.placeholder = L10n.t("lock.pin")
            }
            alert.addAction(UIAlertAction(title: L10n.t("common.cancel"),
                                          style: .cancel) { _ in
                continuation.resume(returning: false)
            })
            alert.addAction(UIAlertAction(title: L10n.t("lock.unlock"),
                                          style: .default) { _ in
                let pin = alert.textFields?.first?.text ?? ""
                let hash = SHA256.hash(data: Data(pin.utf8))
                let encoded = Data(hash).base64EncodedString()
                continuation.resume(
                    returning: encoded
                        == KeychainStore.shared.string(for: KeychainStore.pinHashAccount))
            })
            presenter.present(alert, animated: true)
        }
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
            ?? scenes.flatMap { $0.windows }.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
