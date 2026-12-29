import Foundation

/// SFTP 树状视图的纯逻辑：面包屑拆分、展开上限与可见行扁平化。
/// 懒加载与渲染在 App 层，这里只做可测的路径/上限判定，防展开卡死。
public enum SFTPTreePolicy {
    /// 手动逐级展开的最大深度（根目录深度 0）。
    public static let maxDepth = 16
    /// 全部展开的最大深度与节点数，超出即截断并提示。
    public static let expandAllMaxDepth = 4
    public static let expandAllMaxNodes = 500
    /// 树中同时缓存/展示的节点上限。
    public static let maxVisibleNodes = 2000

    public struct Breadcrumb: Equatable {
        public var name: String
        public var path: String
        public init(name: String, path: String) {
            self.name = name
            self.path = path
        }
    }

    /// "/var/log/app" -> [("/", "/"), ("var", "/var"), ("log", "/var/log"),
    /// ("app", "/var/log/app")]；相对路径与空路径归一到根。
    public static func breadcrumbs(for path: String) -> [Breadcrumb] {
        let normalized = normalize(path)
        var result = [Breadcrumb(name: "/", path: "/")]
        var current = ""
        for component in normalized.split(separator: "/") {
            current += "/" + component
            result.append(Breadcrumb(name: String(component), path: current))
        }
        return result
    }

    /// 路径深度："/" 为 0，"/var" 为 1，"/var/log" 为 2。
    public static func depth(of path: String) -> Int {
        normalize(path).split(separator: "/").count
    }

    /// 祖先目录（含自身、含根），从根到深，供展开定位当前目录。
    public static func ancestors(of path: String) -> [String] {
        breadcrumbs(for: path).map { $0.path }
    }

    public static func canExpand(path: String) -> Bool {
        depth(of: path) < maxDepth
    }

    /// 全部展开是否应继续深入该目录。
    public static func expandAllShouldDescend(path: String, loadedNodes: Int) -> Bool {
        depth(of: path) < expandAllMaxDepth && loadedNodes < expandAllMaxNodes
    }

    static func normalize(_ path: String) -> String {
        var value = path.trimmingCharacters(in: .whitespaces)
        if value.isEmpty || value == "." { return "/" }
        if !value.hasPrefix("/") { value = "/" + value }
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
