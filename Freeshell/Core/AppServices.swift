import Foundation
import FreeshellKit

/// App 内查更新：查 GitHub Release 最新版并与当前版本比较。
enum UpdateChecker {
    struct ReleaseInfo: Equatable {
        var version: String
        var name: String
        var pageURL: URL
        var notes: String
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static var currentBuild: String? {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }

    static func check() async throws -> ReleaseInfo? {
        let url = URL(string:
            "https://api.github.com/repos/sngxpro3/Freeshell/releases/latest")!
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        // iOS 14 兼容：不用 URLSession.data(for:)（iOS 15+）。
        let (data, response): (Data, URLResponse) =
            try await withCheckedThrowingContinuation { continuation in
                URLSession.shared.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: FreeshellError.message(
                            L10n.t("update.check.failed")))
                    }
                }.resume()
            }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw FreeshellError.message(L10n.t("update.check.failed"))
        }
        struct Payload: Decodable {
            var tag_name: String
            var name: String?
            var html_url: String
            var body: String?
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        let version = payload.tag_name.hasPrefix("v")
            ? String(payload.tag_name.dropFirst()) : payload.tag_name
        guard VersionComparison.isNewer(
                candidate: version, than: currentVersion,
                candidateBuild: nil, currentBuild: currentBuild),
              let pageURL = URL(string: payload.html_url) else {
            return nil
        }
        return ReleaseInfo(version: version,
                           name: payload.name ?? payload.tag_name,
                           pageURL: pageURL,
                           notes: payload.body ?? "")
    }

    /// 语义版本比较（1.0.3 > 1.0.2）。
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }
}

/// 签名到期估算：优先解析 embedded.mobileprovision 的 ExpirationDate，
/// 无描述文件（TrollStore/企业签等）时用首次启动日期 + 设置有效期估算。
enum SigningExpiry {
    static func expirationDate(validityDays: Int) -> Date? {
        if let date = provisionExpirationDate() {
            return date
        }
        let key = "freeshell.firstLaunchDate"
        let defaults = UserDefaults.standard
        let firstLaunch: Date
        if let stored = defaults.object(forKey: key) as? Date {
            firstLaunch = stored
        } else {
            firstLaunch = Date()
            defaults.set(firstLaunch, forKey: key)
        }
        return Calendar.current.date(byAdding: .day, value: validityDays,
                                     to: firstLaunch)
    }

    static func daysRemaining(validityDays: Int) -> Int? {
        guard let expiry = expirationDate(validityDays: validityDays) else { return nil }
        let seconds = expiry.timeIntervalSinceNow
        return Int(ceil(seconds / 86400))
    }

    /// embedded.mobileprovision 是 CMS 签名包裹的 plist，提取 XML 段解析。
    private static func provisionExpirationDate() -> Date? {
        guard let url = Bundle.main.url(forResource: "embedded",
                                        withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else {
            return nil
        }
        let xml = String(text[start.lowerBound..<end.upperBound])
        guard let xmlData = xml.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(
                from: xmlData, options: [], format: nil) as? [String: Any],
              let expiry = plist["ExpirationDate"] as? Date else {
            return nil
        }
        return expiry
    }

    /// 到期前 2 天内发本地通知提醒重签（每天最多一次）。
    static func notifyIfNeeded(settings: AppSettings) {
        guard settings.signingNotifyEnabled,
              let days = daysRemaining(validityDays: settings.signingValidityDays),
              days <= 2 else { return }
        let key = "freeshell.signingNotifyDay"
        let today = Calendar.current.startOfDay(for: Date())
        if let last = UserDefaults.standard.object(forKey: key) as? Date,
           Calendar.current.isDate(last, inSameDayAs: today) {
            return
        }
        UserDefaults.standard.set(today, forKey: key)
        Notify.post(title: L10n.t("signing.expiry.title"),
                    body: days <= 0
                        ? L10n.t("signing.expiry.expired")
                        : L10n.tf("signing.expiry.body", days),
                    identifier: "freeshell-signing-expiry")
    }
}
