import Foundation
import FreeshellKit

/// 会话恢复快照的沙盒存储（项18）：Application Support/Freeshell/
/// session-restore.json，原子写。内容经 SessionRestorePolicy 清洗，
/// 只含主机 id / 标题 / 工作目录 / tmux 名 / 回滚纯文本，
/// 绝不含密码、私钥或任何凭据（凭据只在 Keychain）。
enum SessionRestoreStore {
    private static var fileURL: URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Freeshell", isDirectory: true)
            .appendingPathComponent("session-restore.json")
    }

    static func save(_ archive: SessionRestoreArchive) {
        let url = fileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: nil)
            let data = try SessionRestorePolicy.encode(archive)
            try data.write(to: url, options: [.atomic])
            // 回滚文本可能含命令输出：0600 + 首次解锁后文件保护。
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600,
                 .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path)
        } catch {
            // 保存失败不打扰用户：下一次触发（输出节流 / 进后台）会重试。
        }
    }

    static func load() -> SessionRestoreArchive? {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            return nil
        }
        return try? SessionRestorePolicy.decode(data)
    }

    /// 清除已保存的恢复数据（设置页「清除恢复数据」/ 关闭恢复开关时）。
    static func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    static var hasSavedData: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }
}
