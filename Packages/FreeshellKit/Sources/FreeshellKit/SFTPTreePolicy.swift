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

    /// 导航到某目录时需展开的链（含根与自身），供树同步高亮定位。
    public static func expansionChain(for path: String) -> [String] {
        ancestors(of: path)
    }

    /// 可见行路径扁平化：永远从根 "/" 的子项开始递归展开集，
    /// 兄弟目录全部可见；节点数封顶。childrenByParent 键为父目录路径，
    /// 值为已排序的子项路径。导航回根时展开集含根即可见全部顶层目录。
    public static func visibleRowPaths(
        childrenByParent: [String: [String]],
        expanded: Set<String>,
        isDirectory: (String) -> Bool
    ) -> [(path: String, depth: Int)] {
        var rows: [(path: String, depth: Int)] = []
        func walk(_ parent: String, depth: Int) {
            for child in childrenByParent[parent] ?? [] {
                if rows.count >= maxVisibleNodes { return }
                rows.append((path: child, depth: depth))
                if isDirectory(child), expanded.contains(child) {
                    walk(child, depth: depth + 1)
                }
            }
        }
        walk("/", depth: 0)
        return rows
    }

    public static func canExpand(path: String) -> Bool {
        depth(of: path) < maxDepth
    }

    /// 全部展开是否应继续深入该目录。
    public static func expandAllShouldDescend(path: String, loadedNodes: Int) -> Bool {
        depth(of: path) < expandAllMaxDepth && loadedNodes < expandAllMaxNodes
    }

    // MARK: - READDIR 展开 / 路径

    /// READDIR 分批返回的条目名全部展开、按出现顺序去重，
    /// 过滤 "." 与 ".."。只取每批首项会丢掉同批其余条目。
    public static func flattenedEntryNames(batches: [[String]]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for batch in batches {
            for name in batch where name != "." && name != ".." && !name.isEmpty {
                if seen.insert(name).inserted { result.append(name) }
            }
        }
        return result
    }

    /// 父目录与子名拼接；子名已是绝对路径时原样返回，父为根时不产生 "//"。
    public static func join(parent: String, name: String) -> String {
        if name.hasPrefix("/") { return name }
        if parent.isEmpty || parent == "." { return name }
        return parent.hasSuffix("/") ? parent + name : parent + "/" + name
    }

    /// 父目录路径："/var/log" -> "/var"，"/var" -> "/"，"/" -> "/"。
    /// 相对路径 "a/b" -> "a"，"a" -> "."（保持相对语义）。
    public static func parentPath(of path: String) -> String {
        if path.isEmpty || path == "/" { return "/" }
        var value = path
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        guard let slash = value.lastIndex(of: "/") else { return "." }
        if slash == value.startIndex { return "/" }
        return String(value[..<slash])
    }

    /// 重命名目标必须落在原文件父目录（树中重命名非当前目录文件时
    /// 不能拼 currentPath）；新名含 "/"、为空或为 "."/".." 时返回 nil。
    public static func renamedPath(originalPath: String, newName: String) -> String? {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\0") else { return nil }
        return join(parent: parentPath(of: originalPath), name: name)
    }

    /// POSIX 权限位文件类型判定（SFTP attributes.permissions）。
    public static func isDirectory(permissions: UInt32?) -> Bool {
        guard let permissions else { return false }
        return permissions & 0o170000 == 0o040000
    }

    public static func isSymlink(permissions: UInt32?) -> Bool {
        guard let permissions else { return false }
        return permissions & 0o170000 == 0o120000
    }

    // MARK: - 树缓存失效

    /// 某路径发生增删改/重命名后，缓存中需失效的键：
    /// 其全部祖先（含根、含父目录）、自身及已缓存的后代子树。
    /// 只失效父目录会让祖先列表里的大小/mtime 与被删子树残留。
    public static func invalidatedCacheKeys(
        afterMutating path: String,
        cachedKeys: Set<String>
    ) -> Set<String> {
        var result = Set(ancestors(of: path))
        result.insert(path)
        let prefix = path == "/" ? "/" : path + "/"
        for key in cachedKeys where key.hasPrefix(prefix) {
            result.insert(key)
        }
        return result
    }

    /// 全部折叠后的展开集：只保留根，顶层目录仍可见。
    public static func collapsedExpansion() -> Set<String> { ["/"] }

    static func normalize(_ path: String) -> String {
        var value = path.trimmingCharacters(in: .whitespaces)
        if value.isEmpty || value == "." { return "/" }
        if !value.hasPrefix("/") { value = "/" + value }
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

// MARK: - 导航代次

/// 导航/启停等异步操作的代次令牌：每次 begin 自增，
/// 迟到结果凭旧令牌判定过期并丢弃，避免旧目录/旧连接结果覆盖新状态。
public struct GenerationCounter: Equatable {
    public private(set) var current: UInt64 = 0
    public init() {}
    @discardableResult
    public mutating func begin() -> UInt64 {
        current &+= 1
        return current
    }
    public func isCurrent(_ token: UInt64) -> Bool { token == current }
}

// MARK: - 传输纯逻辑（EOF 校验 / 续传元数据 / 编辑截断）

/// 断点续传元数据：记录部分文件对应的远端身份，
/// 续传前必须逐项吻合，否则从头重传，禁止盲目 append。
public struct ResumeMetadata: Codable, Equatable {
    public var hostID: String
    public var remotePath: String
    public var remoteSize: UInt64
    /// 远端 mtime（秒，timeIntervalSince1970）；未知时为 nil，
    /// 此时仅凭大小吻合不足以续传（同大小不同内容无法区分）。
    public var remoteModifiedAt: Double?
    /// 已落盘/已上传字节数，续传起点必须与实际部分大小一致。
    public var partialBytes: UInt64

    public init(hostID: String, remotePath: String, remoteSize: UInt64,
                remoteModifiedAt: Double?, partialBytes: UInt64) {
        self.hostID = hostID
        self.remotePath = remotePath
        self.remoteSize = remoteSize
        self.remoteModifiedAt = remoteModifiedAt
        self.partialBytes = partialBytes
    }

    /// 是否可安全续传：主机/路径/远端大小/mtime 全吻合，
    /// 且实际部分大小等于记录值、小于远端大小。
    public func canResume(hostID: String, remotePath: String,
                          remoteSize: UInt64, remoteModifiedAt: Double?,
                          actualPartialBytes: UInt64) -> Bool {
        guard self.hostID == hostID, self.remotePath == remotePath,
              self.remoteSize == remoteSize,
              let recorded = self.remoteModifiedAt,
              let current = remoteModifiedAt,
              abs(recorded - current) < 1.0,
              actualPartialBytes == partialBytes,
              actualPartialBytes < remoteSize else { return false }
        return true
    }
}

public enum SFTPTransferPolicy {
    /// 下载完成校验：读到 EOF 后字节数必须与远端大小一致。
    /// 远端大小未知（0 且实际读到数据）时以 EOF 为准；
    /// 大小为 0 且一字节未读视为真空文件。
    public static func downloadIsComplete(receivedBytes: UInt64,
                                          expectedSize: UInt64,
                                          reachedEOF: Bool) -> Bool {
        guard reachedEOF else { return false }
        if expectedSize == 0 { return true }
        return receivedBytes == expectedSize
    }

    // MARK: - 编辑上限（v1.0.9：默认 5MB，设置 1–20MB 可调）

    public static let editLimitDefaultMB = 5
    public static let editLimitMinMB = 1
    public static let editLimitMaxMB = 20

    /// 钳制用户设置的编辑上限到合理范围，防导入/旧数据写出异常值。
    public static func clampedEditLimitMB(_ mb: Int) -> Int {
        min(editLimitMaxMB, max(editLimitMinMB, mb))
    }

    public static func editLimitBytes(mb: Int) -> Int {
        clampedEditLimitMB(mb) * 1024 * 1024
    }

    /// 文件是否超过编辑上限（等于上限可编辑）。
    public static func exceedsEditLimit(fileSize: UInt64, limitMB: Int) -> Bool {
        fileSize > UInt64(editLimitBytes(mb: limitMB))
    }

    /// 二进制粗判：前 8KiB 含 NUL 即视为二进制，不硬开编辑。
    public static func looksBinary(prefix: [UInt8]) -> Bool {
        prefix.prefix(8192).contains(0)
    }

    /// 编辑读取是否被上限截断：读满上限且远端还有更多字节，
    /// 或实际读到超过上限（多读一字节探针）即截断，禁止保存。
    public static func editReadIsTruncated(bytesRead: Int, maxBytes: Int,
                                           remoteSize: UInt64) -> Bool {
        if bytesRead > maxBytes { return true }
        return bytesRead >= maxBytes && remoteSize > UInt64(maxBytes)
    }

    /// 队列可见性：排队/运行/暂停的任务永远可见，
    /// 已结束的只保留最近若干条，避免队列被历史淹没或排队项被截掉。
    public static func visibleQueueIndices(states: [String],
                                           maxFinished: Int = 4) -> [Int] {
        var finishedKept = 0
        var result: [Int] = []
        for (index, state) in states.enumerated() {
            switch state {
            case "queued", "running", "paused":
                result.append(index)
            default:
                if finishedKept < maxFinished {
                    finishedKept += 1
                    result.append(index)
                }
            }
        }
        return result
    }
}

// MARK: - 增量树更新纯逻辑（v1.0.9）

public enum SFTPTreeIncrementalPolicy {
    /// 变更路径需要重拉的父目录集（去重）：只拉直接父目录，
    /// 不整树重读。根目录自身变更拉 "/"。
    public static func parentDirectoriesToReload(
        mutatedPaths: Set<String>) -> Set<String> {
        Set(mutatedPaths.map {
            $0 == "/" ? "/" : SFTPTreePolicy.parentPath(of: $0)
        })
    }

    /// 删除后需清理的缓存键：被删节点自身 + 其全部后代缓存，
    /// 祖先与兄弟缓存保留（本地摘节点，零网络请求）。
    public static func cacheKeysToDropAfterDelete(
        deletedPath: String, cachedKeys: Set<String>) -> Set<String> {
        cachedKeys.filter {
            $0 == deletedPath || $0.hasPrefix(deletedPath + "/")
        }
    }

    /// 父目录子项 diff 合并：以新列表为准（增删改），
    /// 返回合并结果与是否发生变化；无变化时调用方可跳过视图更新，
    /// 避免整树闪烁。顺序跟随新列表（服务端排序）。
    public static func mergedChildren<T: Equatable>(
        old: [T], new: [T]) -> (children: [T], changed: Bool) {
        (new, old != new)
    }
}

// MARK: - 删除策略纯逻辑（v1.0.9）

public enum SFTPDeletePolicy {
    public enum Mode: Equatable {
        case file          // 普通文件 / 符号链接本身：SFTP remove
        case directoryRecursive // 非空目录：exec rm -rf（须明确确认）
        case refusedRoot   // 根目录永不删
    }

    public static func mode(path: String, isDirectory: Bool,
                            isSymlink: Bool) -> Mode {
        if path == "/" || path.isEmpty { return .refusedRoot }
        if isDirectory && !isSymlink { return .directoryRecursive }
        return .file
    }

    /// 删除后当前目录落点：删的是当前目录或其祖先时退到父目录。
    public static func currentPathAfterDelete(currentPath: String,
                                              deletedPath: String) -> String {
        guard currentPath == deletedPath
                || currentPath.hasPrefix(deletedPath + "/") else {
            return currentPath
        }
        return SFTPTreePolicy.parentPath(of: deletedPath)
    }

    /// 解析 exec 尾随退出码标记 __FS_EXIT__:<code>；无标记视为失败，
    /// 避免 rm 报错被当成功（旧实现丢弃输出正是“删除无效”一环）。
    public static func execExitCode(from output: String) -> Int? {
        guard let range = output.range(of: "__FS_EXIT__:", options: .backwards)
        else { return nil }
        let tail = output[range.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(tail)
    }
}

// MARK: - 代理 / 转发校验纯逻辑

public enum NetworkEndpointPolicy {
    public static func isValidPort(_ port: Int) -> Bool {
        (1...65535).contains(port)
    }

    /// SOCKS5 单字节长度字段（用户名/密码/域名）是否可编码。
    public static func socks5FieldFits(_ value: String) -> Bool {
        value.utf8.count <= 255
    }

    /// HTTP CONNECT 权威段：IPv6 字面量必须加方括号；
    /// 含空白/CR/LF 的主机名视为注入直接拒绝（返回 nil）。
    public static func httpAuthority(host: String, port: Int) -> String? {
        guard isValidPort(port), !host.isEmpty,
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !host.contains("/") else { return nil }
        if host.contains(":"), !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }

    /// 凭据是否可安全放入 HTTP 头（禁止 CR/LF 头注入）。
    public static func headerValueIsSafe(_ value: String) -> Bool {
        !value.contains("\r") && !value.contains("\n")
    }

    /// 绑定地址是否为回环：空（默认 127.0.0.1）、localhost、
    /// 127.0.0.0/8、::1。非回环绑定会把转发暴露到局域网，
    /// 启动前必须经用户确认。
    public static func isLoopbackBindHost(_ host: String) -> Bool {
        var value = host.trimmingCharacters(in: .whitespaces).lowercased()
        if value.isEmpty { return true }
        if value.hasSuffix(".") { value.removeLast() }
        if value == "localhost" || value == "::1" || value == "[::1]" {
            return true
        }
        let parts = value.split(separator: ".")
        if parts.count == 4, parts[0] == "127",
           parts.allSatisfy({ UInt8($0) != nil }) {
            return true
        }
        return false
    }

    public static func requiresNonLoopbackConfirmation(bindHost: String) -> Bool {
        !isLoopbackBindHost(bindHost)
    }

    /// 转发规则启动前校验结果。
    public enum ForwardValidation: Equatable {
        case ok
        case disabled
        case invalidBindPort
        case invalidTarget
        case needsNonLoopbackConfirmation
    }

    public static func validateForward(kind: String, enabled: Bool,
                                       bindHost: String, bindPort: Int,
                                       targetHost: String, targetPort: Int,
                                       allowNonLoopback: Bool) -> ForwardValidation {
        guard enabled else { return .disabled }
        guard isValidPort(bindPort) else { return .invalidBindPort }
        if kind == "local" || kind == "remote" {
            guard !targetHost.trimmingCharacters(in: .whitespaces).isEmpty,
                  isValidPort(targetPort) else { return .invalidTarget }
        }
        if requiresNonLoopbackConfirmation(bindHost: bindHost),
           !allowNonLoopback {
            return .needsNonLoopbackConfirmation
        }
        return .ok
    }

    /// SOCKS5 服务端请求头校验：版本/命令/保留位/地址类型/端口。
    /// 返回应回的 REP 码，0 表示可继续。
    public static func socks5ServerReplyCode(version: UInt8, command: UInt8,
                                             reserved: UInt8,
                                             addressType: UInt8,
                                             port: Int) -> UInt8 {
        guard version == 0x05 else { return 0x01 }
        guard command == 0x01 else { return 0x07 } // 仅 CONNECT
        guard reserved == 0x00 else { return 0x01 }
        guard [0x01, 0x03, 0x04].contains(addressType) else { return 0x08 }
        guard isValidPort(port) else { return 0x01 }
        return 0x00
    }
}
