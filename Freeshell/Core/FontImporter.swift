import Foundation
import UIKit
import CoreText

/// 字体导入：把用户选的字体文件复制到 Documents/Fonts 并注册，
/// 启动时重新注册全部已导入字体。返回 PostScript 名供 UIFont(name:) 使用。
enum FontImporter {
    static var fontsDirectory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory,
                                           in: .userDomainMask).first!
            .appendingPathComponent("Fonts")
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        return dir
    }

    /// 注册 Documents/Fonts 下全部字体（App 启动时调用）。
    static func registerSavedFonts() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: fontsDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            register(fileURL: file)
        }
    }

    @discardableResult
    static func register(fileURL: URL) -> String? {
        var error: Unmanaged<CFError>?
        let ok = CTFontManagerRegisterFontsForURL(fileURL as CFURL, .process, &error)
        guard ok || error == nil else {
            // 已注册过也会报错，继续尝试取名字。
            _ = error?.takeRetainedValue()
        }
        guard let data = try? Data(contentsOf: fileURL),
              let provider = CGDataProvider(data: data as CFData),
              let cgFont = CGFont(provider),
              let postScriptName = cgFont.postScriptName as String? else {
            return nil
        }
        return postScriptName
    }

    /// 导入字体文件：复制进沙盒并注册，返回 PostScript 名。
    static func importFont(from url: URL) -> String? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let destination = fontsDirectory.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: destination)
        guard (try? FileManager.default.copyItem(at: url, to: destination)) != nil else {
            return nil
        }
        return register(fileURL: destination)
    }
}
