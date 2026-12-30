import Foundation

/// Widget 快照读写：写入证书已授权的 App Group 容器（运行时自动适配，
/// 见 AppGroupResolver，不再写死 group.com.sngxpro3.freeshell）；
/// 无可用组时降级到 Documents 并以 isAppGroupAvailable=false 明示，
/// 供设置页自检提示——此时小组件读不到快照，不要假装同步成功。
/// 主 App 写入后自行调用 WidgetCenter.reloadAllTimelines()（iOS 14+，
/// 不在 Kit 内做）。
public final class WidgetSnapshotStore {
    /// 契约默认 App Group（候选之一；证书未授权时自动改用已授权组）。
    public static let defaultAppGroupID = "group.com.sngxpro3.freeshell"
    public static let defaultFileName = "widget-snapshot.json"

    /// 显式指定组时用该组；nil 时运行时自动适配（默认）。
    private let explicitAppGroupID: String?
    public let fileName: String
    private let fileManager: FileManager
    private let overrideDirectory: URL?

    /// - Parameters:
    ///   - appGroupID: 显式指定组（测试/特殊场景）；nil 自动适配证书授权组。
    ///   - overrideDirectory: 显式指定目录时优先使用（测试/预览用），
    ///     isAppGroupAvailable 仍如实反映 App Group 是否可用。
    public init(appGroupID: String? = nil,
                fileName: String = WidgetSnapshotStore.defaultFileName,
                overrideDirectory: URL? = nil,
                fileManager: FileManager = .default) {
        self.explicitAppGroupID = appGroupID
        self.fileName = fileName
        self.overrideDirectory = overrideDirectory
        self.fileManager = fileManager
    }

    /// 实际使用的 App Group；nil 表示无可用组（降级中）。
    /// 显式指定时原样返回（可用性另查 isAppGroupAvailable）。
    public var appGroupID: String? {
        explicitAppGroupID ?? AppGroupResolver.selectedGroupID
    }

    /// App Group 容器是否可读写（实际探测，不只看 containerURL 非空）。
    public var isAppGroupAvailable: Bool {
        if let explicitAppGroupID = explicitAppGroupID {
            return AppGroupResolver.probeReadWrite(
                groupID: explicitAppGroupID, fileManager: fileManager)
        }
        return AppGroupResolver.isAppGroupAvailable
    }

    /// 实际使用的目录：override > 可用 App Group > Documents（降级）。
    public var directoryURL: URL {
        if let overrideDirectory = overrideDirectory { return overrideDirectory }
        if isAppGroupAvailable, let appGroupID = appGroupID,
           let group = fileManager
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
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
