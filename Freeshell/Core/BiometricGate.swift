import Foundation
import UIKit
import LocalAuthentication
import FreeshellKit

/// 每主机生物识别门：主机开启 requireBiometrics 后，任何连接路径
/// （主机列表 / 详情 / 深链 / 小组件 / 快捷指令 / 批量 / 诊断 / 部署公钥）
/// 都在 SSHConnector 入口统一拦截。Face ID/Touch ID 成功放行；
/// 不可用或失败时回退 App PIN（已设置时）或设备密码；取消即中止连接，
/// 绝不绕过。凭据不经过本流程，只做身份确认。
/// 同一主机 5 分钟内已确认过则免重复（指纹信任后重连、同主机新会话），
/// 自动重连由调用方显式豁免，避免后台弹脸。
/// 并发合并：同一主机同时多路连接只弹一次验证，其余等待同一结果；
/// 每次系统验证带超时，超时 invalidate 上下文后按失败回退/中止。
enum BiometricGate {
    private static var lastVerified: [UUID: Date] = [:]
    private static var inFlight: [UUID: Task<Void, Error>] = [:]
    private static let graceSeconds: Double = 300
    private static let evaluateTimeoutSeconds: Double = 60
    private static let lock = NSLock()

    static func verify(host: HostProfile) async throws {
        guard host.requireBiometrics else { return }
        lock.lock()
        let last = lastVerified[host.id]
        if let last, Date().timeIntervalSince(last) < graceSeconds {
            lock.unlock()
            return
        }
        if let existing = inFlight[host.id] {
            lock.unlock()
            try await existing.value
            return
        }
        let task = Task { try await performVerify(host: host) }
        inFlight[host.id] = task
        lock.unlock()
        defer {
            lock.lock()
            inFlight[host.id] = nil
            lock.unlock()
        }
        try await task.value
    }

    /// 主机被删除/关闭生物识别/凭据变更时清掉宽限期。
    static func invalidate(hostID: UUID) {
        lock.lock()
        lastVerified[hostID] = nil
        lock.unlock()
    }

    private static func performVerify(host: HostProfile) async throws {
        let name = host.name.isEmpty ? host.hostname : host.name
        let reason = L10n.tf("host.biometrics.reason", name)
        let context = LAContext()
        context.localizedCancelTitle = L10n.t("common.cancel")
        context.touchIDAuthenticationAllowableReuseDuration = 0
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
        if PinVerifier.isSet {
            switch await promptPIN(hostName: name) {
            case .success:
                markVerified(host.id)
                return
            case .locked(let until):
                let seconds = max(1, Int(until.timeIntervalSinceNow.rounded(.up)))
                throw FreeshellError.message(
                    L10n.tf("settings.pin.locked", seconds))
            case .wrong, .notSet:
                throw FreeshellError.message(L10n.t("host.biometrics.cancelled"))
            }
        }
        let passcodeContext = LAContext()
        passcodeContext.localizedCancelTitle = L10n.t("common.cancel")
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

    /// 带超时的系统验证：超时后 invalidate，迟到的回调被丢弃。
    private static func evaluate(_ context: LAContext, _ policy: LAPolicy,
                                 reason: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let gate = ResumeOnce()
            context.evaluatePolicy(policy, localizedReason: reason) { success, _ in
                if gate.claim() { continuation.resume(returning: success) }
            }
            DispatchQueue.global().asyncAfter(
                deadline: .now() + evaluateTimeoutSeconds) {
                if gate.claim() {
                    context.invalidate()
                    continuation.resume(returning: false)
                }
            }
        }
    }

    private final class ResumeOnce {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    /// PIN 回退：顶层弹窗输入，与应用锁同一慢 KDF + 退避校验。
    @MainActor
    private static func promptPIN(hostName: String) async -> PinVerifier.Result {
        guard let presenter = topViewController() else { return .wrong }
        return await withCheckedContinuation { continuation in
            let gate = ResumeOnce()
            func finish(_ result: PinVerifier.Result) {
                if gate.claim() { continuation.resume(returning: result) }
            }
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
                alert.textFields?.first?.text = ""
                finish(.wrong)
            })
            alert.addAction(UIAlertAction(title: L10n.t("lock.unlock"),
                                          style: .default) { _ in
                var pin = alert.textFields?.first?.text ?? ""
                alert.textFields?.first?.text = ""
                let result = PinVerifier.verify(pin)
                pin = ""
                finish(result)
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
