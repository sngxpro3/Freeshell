import Foundation

/// Widget 快照读写：优先 App Group 容器（group.com.sngxpro3.freeshell），
/// 容器不可用（未配 entitlement / macOS 测试）时降级到 Documents。
/// 主 App 写入后自行调用 WidgetCenter.reloadAllTimelines()（iOS 14+，不在 Kit 内做）。
public final class WidgetSnapshotStore {
    /// 契约 App Group。
    public static let defaultAppGroupID = "group.com.sngxpro3.freeshell"
    public static let defaultFileName = "widget-snapshot.json"

    public let appGroupID: String
    public let fileName: String
    private let fileManager: FileManager
    private let overrideDirectory: URL?

    /// - Parameter overrideDirectory: 显式指定目录时优先使用（测试/预览用），
    ///   isAppGroupAvailable 仍如实反映 App Group 是否可用。
    public init(appGroupID: String = WidgetSnapshotStore.defaultAppGroupID,
                fileName: String = WidgetSnapshotStore.defaultFileName,
                overrideDirectory: URL? = nil,
                fileManager: FileManager = .default) {
        self.appGroupID = appGroupID
        self.fileName = fileName
        self.overrideDirectory = overrideDirectory
        self.fileManager = fileManager
    }

    /// App Group 容器是否可用。
    public var isAppGroupAvailable: Bool {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil
    }

    /// 实际使用的目录：override > App Group > Documents。
    public var directoryURL: URL {
        if let overrideDirectory = overrideDirectory { return overrideDirectory }
        if let group = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return group
        }
        return fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
    }

    public var fileURL: URL { directoryURL.appendingPathComponent(fileName) }

    /// 原子写入快照。
    public func save(_ snapshot: WidgetSnapshot) throws {
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: nil)
            let data = try JSONCoding.makeEncoder().encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
            // 快照含主机名/地址：权限收紧，仅本用户可读写。
            try? fileManager.setAttributes([.posixPermissions: 0o600],
                                           ofItemAtPath: fileURL.path)
        } catch {
            throw FreeshellKitError.ioFailure(file: fileName)
        }
    }

    /// 读取快照；文件不存在或损坏时返回 nil（Widget 显示空状态）。
    public func load() -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return nil }
        return try? JSONCoding.makeDecoder().decode(WidgetSnapshot.self, from: data)
    }

    /// 移除指定主机条目（删主机/覆盖导入后清理，避免小组件残留已删主机）。
    public func removeHosts(ids: Set<UUID>) {
        guard var snapshot = load() else { return }
        let before = snapshot.hosts.count
        snapshot.hosts.removeAll { ids.contains($0.id) }
        if snapshot.hosts.count != before {
            snapshot.generatedAt = Date()
            try? save(snapshot)
        }
    }

    /// 只保留指定主机条目（覆盖导入后与现存主机对齐）。
    public func retainHosts(ids: Set<UUID>) {
        guard var snapshot = load() else { return }
        let before = snapshot.hosts.count
        snapshot.hosts.removeAll { !ids.contains($0.id) }
        if snapshot.hosts.count != before {
            snapshot.generatedAt = Date()
            try? save(snapshot)
        }
    }

    /// 删除快照文件（不存在时静默成功）。
    public func clear() throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        do {
            try fileManager.removeItem(at: fileURL)
        } catch {
            throw FreeshellKitError.ioFailure(file: fileName)
        }
    }
}
