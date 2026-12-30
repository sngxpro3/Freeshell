import Foundation

/// App Group 自动适配（lcsign 等证书直签场景）。
///
/// 背景：写死 `group.com.sngxpro3.freeshell` 时，若签名证书未授权该组，
/// 主 App 写进的是自己沙盒的降级目录、小组件读不到，采样后小组件无数据。
/// 本类型在运行时从 embedded.mobileprovision 的 Entitlements 里读证书
/// 已授权的 `com.apple.security.application-groups`，对候选组逐个做
/// 可读写探测，再用确定性算法选定一组；主 App 与小组件共用同一份逻辑，
/// 因此两边选到同一组。无可用组时明确降级（`isAvailable == false`），
/// 供 UI 提示用户，而不是静默写进读不到的目录。
///
/// 选择算法（纯函数 `select(candidates:readWrite:defaultGroup:)`）：
/// 只在可读写组里选；契约默认组优先，其次名字含 freeshell 的组，
/// 其余按字典序。算法不依赖进程各自记住的选择，因此主 App 与小组件
/// 即使记住的值不同，只要可读写集合相同就选到同一组。记住的选择只
/// 作为候选之一（描述文件解析失败时仍可凭上次成功组恢复），并存放在
/// 各进程自己的 standard defaults（按 bundle id 分键），不依赖该组本身。
public struct AppGroupResolution: Equatable {
    /// 选定组；nil 表示无可用组（降级）。
    public var groupID: String?
    /// 全部候选组（证书授权 + 默认组 + 由 bundle id 推导 + 记住的选择）。
    public var candidateGroups: [String]
    /// 描述文件 Entitlements 里证书已授权的组。
    public var certifiedGroups: [String]
    /// 探测为可读写的组（字典序）。
    public var readWriteGroups: [String]

    public var isAvailable: Bool { groupID != nil }

    public init(groupID: String?, candidateGroups: [String],
                certifiedGroups: [String], readWriteGroups: [String]) {
        self.groupID = groupID
        self.candidateGroups = candidateGroups
        self.certifiedGroups = certifiedGroups
        self.readWriteGroups = readWriteGroups
    }
}

public enum AppGroupResolver {
    /// 记住上次选定组的 standard defaults 键前缀（后接 bundle id 分键）。
    public static let rememberedKeyPrefix = "freeshell.appGroup.selected."
    /// 探测文件名前缀（写后即删，文件名带 UUID 防两进程并发探测互踩）。
    static let probeFilePrefix = ".freeshell-group-probe-"
    /// 候选组上限：证书授权组异常多时不无限探测。
    static let maxCandidates = 16

    // MARK: - 纯逻辑（可单测）

    /// 组 id 是否像合法 App Group：非空、无空白与路径分隔符。
    public static func isPlausibleGroupID(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 200 else { return false }
        return !value.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "\\" })
    }

    /// 由 bundle id 推导候选组：`group.<bundleID>`，小组件 bundle id
    /// 带 `.widget` 后缀时同时推导去掉后缀的主 App 组（直签工具常按
    /// 主 bundle id 重写组名）。
    public static func derivedGroups(bundleID: String?) -> [String] {
        guard let bundleID = bundleID?.trimmingCharacters(in: .whitespaces),
              !bundleID.isEmpty else { return [] }
        var result = ["group.\(bundleID)"]
        let lower = bundleID.lowercased()
        if lower.hasSuffix(".widget") {
            result.append("group.\(String(bundleID.dropLast(".widget".count)))")
        }
        return result
    }

    /// 汇总候选组：证书授权组 + 契约默认组 + bundle 推导组 + 记住的选择，
    /// 去重、过滤非法值、截断到上限。默认组永远是候选之一，官方签名
    /// 或证书恰好授权默认组时行为与旧版一致。
    public static func candidateGroups(
        certified: [String],
        remembered: String?,
        bundleID: String?,
        defaultGroup: String = WidgetSnapshotStore.defaultAppGroupID
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        let all = certified + [defaultGroup]
            + derivedGroups(bundleID: bundleID)
            + [remembered].compactMap { $0 }
        for raw in all {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isPlausibleGroupID(value), !seen.contains(value) else { continue }
            seen.insert(value)
            result.append(value)
            if result.count >= maxCandidates { break }
        }
        return result
    }

    /// 确定性选择：只选可读写组；默认组 > 含 freeshell > 字典序最小。
    /// 输入顺序不影响结果，主 App 与小组件必然一致（可读写集合相同时）。
    public static func select(
        candidates: [String],
        readWrite: Set<String>,
        defaultGroup: String = WidgetSnapshotStore.defaultAppGroupID
    ) -> String? {
        let usable = candidates.filter { readWrite.contains($0) }
        return usable.sorted { lhs, rhs in
            let leftRank = rank(lhs, defaultGroup: defaultGroup)
            let rightRank = rank(rhs, defaultGroup: defaultGroup)
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs < rhs
        }.first
    }

    private static func rank(_ groupID: String, defaultGroup: String) -> Int {
        if groupID == defaultGroup { return 0 }
        if groupID.lowercased().contains("freeshell") { return 1 }
        return 2
    }

    /// 从 embedded.mobileprovision 数据里解析证书已授权的 App Group。
    /// 描述文件是 CMS 签名包裹的 plist，提取 XML 段解析；也兼容直接
    /// 传入 entitlements plist 数据（顶层即权限字典）。解析失败返回 []，
    /// 不抛错——调用方还有默认组/推导组/记住的选择可探测。
    public static func applicationGroups(fromProvisionData data: Data) -> [String] {
        if let plist = plistDictionary(from: data),
           let groups = groups(inPlist: plist) {
            return groups
        }
        // CMS 包裹：isoLatin1 无损映射字节，截取 <?xml … </plist> 段。
        guard let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              start.lowerBound < end.upperBound else { return [] }
        let xml = String(text[start.lowerBound..<end.upperBound])
        guard let xmlData = xml.data(using: .utf8),
              let plist = plistDictionary(from: xmlData),
              let groups = groups(inPlist: plist) else { return [] }
        return groups
    }

    private static func plistDictionary(from data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil)) as? [String: Any]
    }

    private static func groups(inPlist plist: [String: Any]) -> [String]? {
        // 描述文件：Entitlements 子字典；entitlements 文件：顶层即权限。
        let entitlements = (plist["Entitlements"] as? [String: Any]) ?? plist
        guard let raw = entitlements["com.apple.security.application-groups"]
        else { return nil }
        if let list = raw as? [String] { return list }
        if let single = raw as? String { return [single] }
        return nil
    }

    // MARK: - 运行时解析（主 App 与小组件共用）

    private static let lock = NSLock()
    private static var cached: AppGroupResolution?
    private static var probeCache: [String: Bool] = [:]

    /// 当前解析结果（进程内缓存；重签后需重启进程，缓存不会过期误导）。
    public static var current: AppGroupResolution { resolve() }

    /// 选定组；nil 表示无可用组，UI 应明确提示降级。
    public static var selectedGroupID: String? { current.groupID }

    public static var isAppGroupAvailable: Bool { current.isAvailable }

    /// 选定组的共享 defaults；无可用组时 nil（不回退 standard，
    /// 避免把共享数据写进对方进程读不到的地方还以为成功）。
    public static var sharedDefaults: UserDefaults? {
        guard let groupID = selectedGroupID else { return nil }
        return UserDefaults(suiteName: groupID)
    }

    /// 选定组的容器目录；无可用组时 nil。
    public static var containerURL: URL? {
        guard let groupID = selectedGroupID else { return nil }
        return FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupID)
    }

    /// 解析（默认用缓存；forceRefresh 供设置页自检手动重探）。
    @discardableResult
    public static func resolve(forceRefresh: Bool = false) -> AppGroupResolution {
        lock.lock()
        if !forceRefresh, let cached = cached {
            lock.unlock()
            return cached
        }
        if forceRefresh { probeCache.removeAll() }
        lock.unlock()

        let bundle = Bundle.main
        let certified = certifiedGroups(bundle: bundle)
        let rememberedKey = rememberedKeyPrefix + (bundle.bundleIdentifier ?? "unknown")
        let remembered = UserDefaults.standard.string(forKey: rememberedKey)
        let candidates = candidateGroups(certified: certified,
                                         remembered: remembered,
                                         bundleID: bundle.bundleIdentifier)
        var readWrite = Set<String>()
        for candidate in candidates where probeReadWrite(groupID: candidate) {
            readWrite.insert(candidate)
        }
        let selected = select(candidates: candidates, readWrite: readWrite)
        if let selected = selected {
            // 记住选择存 standard defaults（不依赖该组本身），按 bundle 分键；
            // 小组件与主 App 各记一份，但选择算法确定性一致，不会因此分叉。
            UserDefaults.standard.set(selected, forKey: rememberedKey)
        }
        let resolution = AppGroupResolution(
            groupID: selected,
            candidateGroups: candidates,
            certifiedGroups: certified,
            readWriteGroups: readWrite.sorted())
        lock.lock()
        cached = resolution
        lock.unlock()
        return resolution
    }

    /// 收集证书已授权组：自身描述文件 + 对方进程描述文件。
    /// 小组件读主 App 的（appex 在 PlugIns 下，向上两级即主 App 包），
    /// 主 App 扫 PlugIns 下各 appex 的；两边看到的授权组集合一致，
    /// 探测与选择结果才一致。lcsign 选「移除 embedded」时描述文件
    /// 不存在，返回 []，靠默认/推导/记住的候选探测兜底。
    private static func certifiedGroups(bundle: Bundle) -> [String] {
        var urls: [URL] = []
        let bundleURL = bundle.bundleURL
        urls.append(bundleURL.appendingPathComponent("embedded.mobileprovision"))
        if bundleURL.pathExtension == "appex" {
            // …/Freeshell.app/PlugIns/FreeshellWidget.appex -> …/Freeshell.app
            let appURL = bundleURL.deletingLastPathComponent()
                .deletingLastPathComponent()
            urls.append(appURL.appendingPathComponent("embedded.mobileprovision"))
        } else {
            let plugIns = bundleURL.appendingPathComponent("PlugIns")
            let appexes = (try? FileManager.default.contentsOfDirectory(
                at: plugIns, includingPropertiesForKeys: nil)) ?? []
            for appex in appexes where appex.pathExtension == "appex" {
                urls.append(appex.appendingPathComponent("embedded.mobileprovision"))
            }
        }
        var seen = Set<String>()
        var result: [String] = []
        for url in urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            for group in applicationGroups(fromProvisionData: data)
            where !seen.contains(group) {
                seen.insert(group)
                result.append(group)
            }
        }
        return result
    }

    /// 可读写探测：容器目录存在不等于有权限（未授权时 containerURL
    /// 在部分系统上仍返回路径、写入才被沙盒拒绝），必须实际写读一遍。
    /// 结果进程内缓存，避免每次构造 Store 都写文件。
    public static func probeReadWrite(groupID: String,
                                      fileManager: FileManager = .default) -> Bool {
        lock.lock()
        if let known = probeCache[groupID] {
            lock.unlock()
            return known
        }
        lock.unlock()

        var ok = false
        if let container = fileManager
            .containerURL(forSecurityApplicationGroupIdentifier: groupID) {
            let probeURL = container.appendingPathComponent(
                probeFilePrefix + UUID().uuidString)
            let payload = Data("freeshell".utf8)
            do {
                try fileManager.createDirectory(
                    at: container, withIntermediateDirectories: true,
                    attributes: nil)
                try payload.write(to: probeURL, options: [.atomic])
                ok = (try? Data(contentsOf: probeURL)) == payload
            } catch {
                ok = false
            }
            try? fileManager.removeItem(at: probeURL)
        }
        lock.lock()
        probeCache[groupID] = ok
        lock.unlock()
        return ok
    }
}
