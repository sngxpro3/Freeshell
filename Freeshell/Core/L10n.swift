import Foundation
import SwiftUI

/// 应用内双语：简体中文 + English，默认跟随系统，设置里可手动切换并立即生效。
/// iOS 14 兼容实现：zh-Hans.lproj / en.lproj 的 Localizable.strings + 自定义 bundle 查找。
final class LanguageManager: ObservableObject {
    @Published var language: String = "system" {
        didSet { rebuildBundle() }
    }
    private(set) var bundle: Bundle = .main

    init() { rebuildBundle() }

    var effectiveCode: String {
        switch language {
        case "zh-Hans": return "zh-Hans"
        case "en": return "en"
        default:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.hasPrefix("zh") ? "zh-Hans" : "en"
        }
    }

    private func rebuildBundle() {
        if let path = Bundle.main.path(forResource: effectiveCode, ofType: "lproj"),
           let b = Bundle(path: path) {
            bundle = b
        } else {
            bundle = .main
        }
        objectWillChange.send()
    }

    func t(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: nil)
    }

    func tf(_ key: String, _ args: CVarArg...) -> String {
        String(format: t(key), arguments: args)
    }
}

/// 全局取词入口。视图里通过 @EnvironmentObject 拿到 LanguageManager 后用 lm.t("key")，
/// 语言切换时根视图以 language 为 id 重建，全部文案立即生效。
enum L10n {
    static weak var manager: LanguageManager?
    static func t(_ key: String) -> String {
        manager?.t(key) ?? NSLocalizedString(key, comment: "")
    }
    static func tf(_ key: String, _ args: CVarArg...) -> String {
        String(format: t(key), arguments: args)
    }
}
