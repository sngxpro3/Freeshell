import Foundation
import Citadel
import NIO
import FreeshellKit

struct RemoteFile: Identifiable, Equatable {
    var id: String { path }
    var name: String
    var path: String
    var isDirectory: Bool
    var size: UInt64
    var permissions: UInt32?
    var modifiedAt: Date?
    /// 符号链接：isDirectory 表示链接目标是否为目录（已解析时），
    /// 删除时只删链接本身，图标/副标题需与普通文件区分。
    var isSymlink = false
    var linkTarget: String?
}

/// 传输冲突策略：续传 / 覆盖 / 跳过 / 自动改名。
enum TransferConflictPolicy: String, CaseIterable {
    case resume, overwrite, skip, rename
}

struct TransferItem: Identifiable {
    let id = UUID()
    var name: String
    var isUpload: Bool
    var totalBytes: UInt64
    var doneBytes: UInt64 = 0
    var finished = false
    var failed = false
    /// queued / running / paused / cancelled / done / failed
    var state: String = "queued"
    var progress: Double { totalBytes == 0 ? 1 : Double(doneBytes) / Double(totalBytes) }
}

/// 远程搜索模式：按文件名（find）/ 按内容（grep 固定文本）。
enum RemoteSearchMode {
    case filename, content
}

/// 一条远程搜索结果。content 模式带行号与命中行摘要，
/// 点开时定位到编辑器对应行；filename 模式 line/snippet 为 nil。
struct RemoteSearchHit: Identifiable, Equatable {
    var id: String { "\(path):\(line ?? 0)" }
    var path: String
    var name: String { (path as NSString).lastPathComponent }
    var isDirectory: Bool
    var line: Int?
    var snippet: String?
}

/// SFTP 文件操作：浏览/上传/下载（队列+断点续传+冲突策略）/新建/重命名/删除/
/// chmod（exec 兜底）/文本读写（编辑冲突检测）。
final class SFTPService: ObservableObject {
    @Published var currentPath = "."
    @Published var files: [RemoteFile] = []
    @Published var transfers: [TransferItem] = []
    @Published var errorText: String?
    @Published var isLoading = false
    /// 树缓存失效通知：版本号自增 + 待失效的远端路径集，
    /// SFTPView 观察版本号后按 SFTPTreePolicy 计算并清理缓存。
    @Published private(set) var treeInvalidationVersion = 0
    private(set) var pendingTreeInvalidations: Set<String> = []
    /// 待增量摘除的已删除路径：树视图本地移除节点，不重拉目录。
    private(set) var pendingTreeDeletions: Set<String> = []

    private var client: Citadel.SFTPClient?
    private var connection: SSHConnection?
    /// client 绑定的连接身份：切换连接必须关旧 client 重开，
    /// 否则会拿旧主机的 SFTP 通道操作新主机路径。
    private var boundConnectionID: ObjectIdentifier?
    /// 导航代次：迟到的列表结果不得覆盖更新的导航。
    private var navigation = GenerationCounter()
    /// 串行传输队列：一次只跑一个任务，其余排队，可暂停/取消。
    /// 任务在入队时即创建 TransferItem（queued），队列全程可见。
    private var jobQueue: [() async -> Void] = []
    private var processingQueue = false
    private var pausedIDs: Set<UUID> = []
    private var cancelledIDs: Set<UUID> = []
    private var startedIDs: Set<UUID> = []
    private var jobResults: [UUID: URL?] = [:]
    private var jobWaiters: [UUID: CheckedContinuation<URL?, Never>] = [:]

    @MainActor
    func attach(connection: SSHConnection, initialPath: String? = nil) async {
        let token = navigation.begin()
        let identity = ObjectIdentifier(connection)
        if boundConnectionID != identity {
            // 换连接：旧 client 与旧队列任务一律作废。
            let oldClient = client
            client = nil
            boundConnectionID = identity
            cancelAllTransfers()
            files = []
            if let oldClient { try? await oldClient.close() }
        }
        self.connection = connection
        if client == nil || client?.isActive == false {
            client = try? await connection.client.openSFTP()
        }
        guard navigation.isCurrent(token),
              boundConnectionID == identity else { return }
        if let initialPath, !initialPath.isEmpty {
            currentPath = initialPath
        } else if let client {
            currentPath = (try? await client.getRealPath(atPath: ".")) ?? "."
        }
        guard navigation.isCurrent(token) else { return }
        let requestedPath = currentPath
        await reload()
        if !files.isEmpty || errorText == nil { return }
        // OSC 7 目录可能已不存在，回退到家目录（期间未切连接/目录时）。
        if let client, boundConnectionID == identity,
           currentPath == requestedPath {
            currentPath = (try? await client.getRealPath(atPath: ".")) ?? "."
            await reload()
        }
    }

    /// 打开指定目录（OSC 7 联动）；目录无效时保持当前目录并提示。
    @MainActor
    func openDirectory(_ path: String?) async {
        guard let path, !path.isEmpty, path != currentPath else { return }
        let previous = currentPath
        currentPath = path
        await reload()
        // reload 期间用户又导航走则不回滚，避免覆盖新目录。
        if errorText != nil, currentPath == path {
            currentPath = previous
            await reload()
        }
    }

    @MainActor
    func reload() async {
        guard let client else { return }
        let token = navigation.begin()
        let path = currentPath
        let bound = boundConnectionID
        isLoading = true
        defer { if navigation.isCurrent(token) { isLoading = false } }
        do {
            let listed = try await listFiles(at: path, client: client,
                                             connection: connection)
            guard navigation.isCurrent(token), boundConnectionID == bound,
                  currentPath == path else { return }
            files = listed
            errorText = nil
        } catch {
            guard navigation.isCurrent(token), boundConnectionID == bound else {
                return
            }
            errorText = error.localizedDescription
        }
    }

    /// 记录一次远端变更，通知树视图失效相关缓存。
    @MainActor
    func noteTreeMutation(at path: String) {
        pendingTreeInvalidations.insert(path)
        treeInvalidationVersion += 1
    }

    @MainActor
    func consumeTreeInvalidations() -> Set<String> {
        let pending = pendingTreeInvalidations
        pendingTreeInvalidations = []
        return pending
    }

    @MainActor
    func noteTreeDeletion(at path: String) {
        pendingTreeDeletions.insert(path)
        treeInvalidationVersion += 1
    }

    @MainActor
    func consumeTreeDeletions() -> Set<String> {
        let pending = pendingTreeDeletions
        pendingTreeDeletions = []
        return pending
    }

    private func listFiles(at path: String, client: Citadel.SFTPClient,
                           connection: SSHConnection? = nil) async throws -> [RemoteFile] {
        let names = try await client.listDirectory(atPath: path)
        // Citadel listDirectory 返回 READDIR 批次数组：每个 Name 的
        // components 才是该批全部条目。只取 components.first 会每批
        // 只剩一项（根目录只显示一个文件夹），必须全部展开并去重。
        let allowedNames = Set(SFTPTreePolicy.flattenedEntryNames(
            batches: names.map { $0.components.map { $0.filename } }))
        var mapped: [RemoteFile] = []
        var seenPaths: Set<String> = []
        for name in names {
            for component in name.components
            where allowedNames.contains(component.filename) {
                let filePath = joinPath(path, component.filename)
                guard seenPaths.insert(filePath).inserted else { continue }
                let permissions = component.attributes.permissions
                mapped.append(RemoteFile(
                    name: component.filename,
                    path: filePath,
                    isDirectory: SFTPTreePolicy.isDirectory(permissions: permissions),
                    size: component.attributes.size ?? 0,
                    permissions: permissions,
                    modifiedAt: component.attributes.accessModificationTime?.modificationTime,
                    isSymlink: SFTPTreePolicy.isSymlink(permissions: permissions)))
            }
        }
        await resolveSymlinks(&mapped, connection: connection)
        mapped.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.lowercased() < $1.name.lowercased()
        }
        return mapped
    }

    /// 解析符号链接目标类型与指向：SFTP 属性是 lstat，链接本身
    /// 既不是目录也不是普通文件。一次 exec 批量判定（上限 64 条，
    /// 含换行的文件名跳过防解析错位）；失败时保留未解析状态，
    /// UI 仍可点开尝试，删除只删链接本身。
    private func resolveSymlinks(_ files: inout [RemoteFile],
                                 connection: SSHConnection?) async {
        let links = files.filter {
            $0.isSymlink && !$0.path.contains("\n")
        }.prefix(64)
        guard !links.isEmpty, let connection else { return }
        let quoted = links.map { TerminalSession.shellQuoted($0.path) }
            .joined(separator: " ")
        let command = "for p in \(quoted); do "
            + "if [ -d \"$p\" ]; then printf 'D\\n'; "
            + "elif [ -e \"$p\" ]; then printf 'F\\n'; "
            + "else printf 'X\\n'; fi; "
            + "readlink -- \"$p\" 2>/dev/null || printf '\\n'; done"
        guard let output = try? await connection.exec(
            command, maxResponseSize: 64 * 1024) else { return }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        for (offset, link) in links.enumerated() {
            let kindIndex = offset * 2
            guard kindIndex + 1 < lines.count,
                  let idx = files.firstIndex(where: { $0.path == link.path })
            else { continue }
            files[idx].isDirectory = lines[kindIndex] == "D"
            let target = lines[kindIndex + 1]
            files[idx].linkTarget = target.isEmpty ? nil : target
        }
    }

    /// 查询远端文件元数据（经父目录列表，Citadel 无公开 stat 时的可靠路径）。
    func remoteMeta(atPath path: String) async -> RemoteFile? {
        guard let client else { return nil }
        if path == "/" {
            return RemoteFile(name: "/", path: "/", isDirectory: true,
                              size: 0, permissions: nil, modifiedAt: nil)
        }
        let parent = SFTPTreePolicy.parentPath(of: path)
        let name = (path as NSString).lastPathComponent
        let listing = try? await listFiles(at: parent, client: client,
                                           connection: connection)
        return listing?.first { $0.name == name }
    }

    /// 树状视图懒加载：列指定目录子项，不改变 currentPath/files。
    /// 失败返回 nil 并写入 errorText，调用方保持节点收起；
    /// 加载期间连接已切换则丢弃结果。
    @MainActor
    func treeChildren(at path: String) async -> [RemoteFile]? {
        guard let client else { return nil }
        let bound = boundConnectionID
        do {
            let children = try await listFiles(at: path, client: client,
                                               connection: connection)
            guard boundConnectionID == bound else { return nil }
            errorText = nil
            return children
        } catch {
            if boundConnectionID == bound {
                errorText = error.localizedDescription
            }
            return nil
        }
    }

    func joinPath(_ base: String, _ name: String) -> String {
        SFTPTreePolicy.join(parent: base, name: name)
    }

    @MainActor
    func navigate(to path: String) async {
        currentPath = path
        await reload()
    }

    @MainActor
    func goUp() async {
        currentPath = SFTPTreePolicy.parentPath(of: currentPath)
        await reload()
    }

    @MainActor
    func createDirectory(name: String) async {
        guard let client else { return }
        guard let target = SFTPTreePolicy.renamedPath(
            originalPath: joinPath(currentPath, ".placeholder"),
            newName: name) else {
            errorText = L10n.t("sftp.name.invalid")
            return
        }
        do {
            try await client.createDirectory(atPath: target)
            noteTreeMutation(at: target)
            await reload()
        } catch { errorText = error.localizedDescription }
    }

    @MainActor
    func rename(file: RemoteFile, to newName: String) async {
        guard let client else { return }
        // 目标落在原文件父目录（树中可重命名非当前目录的文件），
        // 不能拼 currentPath 把文件搬走。
        guard let target = SFTPTreePolicy.renamedPath(
            originalPath: file.path, newName: newName) else {
            errorText = L10n.t("sftp.name.invalid")
            return
        }
        if target == file.path { return }
        // 覆盖冲突检测以目标父目录实际列表为准，不只看当前目录 files。
        if await remoteMeta(atPath: target) != nil {
            errorText = L10n.tf("sftp.conflict.exists",
                                (target as NSString).lastPathComponent)
            return
        }
        do {
            try await client.rename(at: file.path, to: target)
            noteTreeMutation(at: file.path)
            noteTreeMutation(at: target)
            await reload()
        } catch { errorText = error.localizedDescription }
    }

    /// 删除单个文件/目录。旧实现三处断链导致“点击删除无效”：
    /// ① client 为 nil 时静默 return；② 目录 rm -rf 丢弃 exec 输出，
    /// 权限失败也当成功；③ 不验删除结果。现全部显式报错并验存活。
    @MainActor
    @discardableResult
    func delete(file: RemoteFile) async -> Bool {
        switch SFTPDeletePolicy.mode(path: file.path,
                                     isDirectory: file.isDirectory,
                                     isSymlink: file.isSymlink) {
        case .refusedRoot:
            errorText = L10n.t("sftp.delete.rootRefused")
            return false
        case .file, .directoryRecursive:
            break
        }
        guard let client, client.isActive else {
            errorText = L10n.tf("sftp.delete.failed", file.name,
                                L10n.t("sftp.notconnected"))
            return false
        }
        do {
            if file.isDirectory && !file.isSymlink {
                guard let connection else {
                    throw FreeshellError.message(L10n.t("sftp.notconnected"))
                }
                let output = try await connection.exec(
                    "rm -rf -- \(TerminalSession.shellQuoted(file.path)) "
                    + "2>&1; printf '\\n__FS_EXIT__:%s' \"$?\"")
                guard SFTPDeletePolicy.execExitCode(from: output) == 0 else {
                    let detail = output
                        .components(separatedBy: "__FS_EXIT__").first?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    throw FreeshellError.message(
                        detail?.isEmpty == false ? detail!
                            : L10n.t("sftp.delete.stillExists"))
                }
            } else {
                // 符号链接只删链接本身，绝不递归进目标。
                try await client.remove(at: file.path)
            }
            // 验存活：删后仍在（权限/只读挂载等）必须可见报错。
            if await remoteMeta(atPath: file.path) != nil {
                errorText = L10n.tf("sftp.delete.failed", file.name,
                                    L10n.t("sftp.delete.stillExists"))
                noteTreeMutation(at: file.path)
                await reload()
                return false
            }
            errorText = nil
            noteTreeDeletion(at: file.path)
            currentPath = SFTPDeletePolicy.currentPathAfterDelete(
                currentPath: currentPath, deletedPath: file.path)
            await reload()
            return true
        } catch {
            errorText = L10n.tf("sftp.delete.failed", file.name,
                                error.localizedDescription)
            return false
        }
    }

    /// 批量删除：逐项执行，失败汇总到 errorText，不中断其余项。
    @MainActor
    func deleteBatch(files: [RemoteFile]) async {
        var failures: [String] = []
        for file in files {
            if !(await delete(file: file)) {
                failures.append(file.name)
            }
        }
        if !failures.isEmpty {
            errorText = L10n.tf("sftp.delete.failed",
                                failures.joined(separator: ", "),
                                L10n.t("sftp.delete.stillExists"))
        }
        await reload()
    }

    @MainActor
    func chmod(file: RemoteFile, mode: String) async {
        let trimmed = mode.trimmingCharacters(in: .whitespaces)
        guard (3...4).contains(trimmed.count),
              trimmed.allSatisfy({ ("0"..."7").contains($0) }) else {
            errorText = L10n.t("sftp.chmod.invalid")
            return
        }
        do {
            _ = try await connection?.exec("chmod \(trimmed) -- \(TerminalSession.shellQuoted(file.path))")
            noteTreeMutation(at: file.path)
            await reload()
        } catch { errorText = error.localizedDescription }
    }

    // MARK: - 传输队列

    @MainActor
    private func enqueue(_ job: @escaping () async -> Void) {
        jobQueue.append(job)
        guard !processingQueue else { return }
        processingQueue = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.jobQueue.isEmpty {
                let next = self.jobQueue.removeFirst()
                await next()
            }
            self.processingQueue = false
        }
    }

    func pauseTransfer(_ id: UUID) {
        guard transfers.contains(where: {
            $0.id == id && ($0.state == "queued" || $0.state == "running")
        }) else { return }
        pausedIDs.insert(id)
        updateTransfer(id) { $0.state = "paused" }
    }

    func resumeTransfer(_ id: UUID) {
        pausedIDs.remove(id)
        let started = startedIDs.contains(id)
        updateTransfer(id) {
            if $0.state == "paused" { $0.state = started ? "running" : "queued" }
        }
    }

    func cancelTransfer(_ id: UUID) {
        guard transfers.contains(where: {
            $0.id == id && !$0.finished && !$0.failed
        }) else { return }
        cancelledIDs.insert(id)
        pausedIDs.remove(id)
        updateTransfer(id) { $0.state = "cancelled" }
    }

    /// 切换连接/关闭时作废全部未完成任务；队列仍逐个跑完
    /// checkpoint 以便等待方拿到 nil，不悬挂。
    @MainActor
    func cancelAllTransfers() {
        for item in transfers where !item.finished && !item.failed {
            cancelledIDs.insert(item.id)
            pausedIDs.remove(item.id)
            updateTransfer(item.id) { $0.state = "cancelled" }
        }
    }

    func clearFinishedTransfers() {
        let removed = transfers.filter {
            $0.finished || $0.failed || $0.state == "cancelled"
        }.map { $0.id }
        transfers.removeAll { removed.contains($0.id) }
        for id in removed {
            pausedIDs.remove(id)
            cancelledIDs.remove(id)
            startedIDs.remove(id)
            jobResults.removeValue(forKey: id)
        }
    }

    /// 入队即登记可见的 queued 项，返回任务 id。
    @MainActor
    private func registerTransfer(name: String, isUpload: Bool,
                                  totalBytes: UInt64) -> UUID {
        var item = TransferItem(name: name, isUpload: isUpload,
                                totalBytes: totalBytes)
        item.state = "queued"
        transfers.insert(item, at: 0)
        return item.id
    }

    @MainActor
    private func finishJob(_ id: UUID, url: URL?) {
        startedIDs.remove(id)
        pausedIDs.remove(id)
        if let waiter = jobWaiters.removeValue(forKey: id) {
            waiter.resume(returning: url)
        } else {
            jobResults[id] = url
        }
    }

    @MainActor
    private func waitForJob(_ id: UUID) async -> URL? {
        if let result = jobResults.removeValue(forKey: id) {
            return result
        }
        return await withCheckedContinuation { continuation in
            jobWaiters[id] = continuation
        }
    }

    private func updateTransfer(_ id: UUID, _ mutate: @escaping (inout TransferItem) -> Void) {
        let apply = { [weak self] in
            guard let self else { return }
            if let idx = self.transfers.firstIndex(where: { $0.id == id }) {
                mutate(&self.transfers[idx])
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// 分块间检查暂停/取消；返回 false 表示应中止。
    private func checkpoint(_ id: UUID) async -> Bool {
        while pausedIDs.contains(id), !cancelledIDs.contains(id) {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return !cancelledIDs.contains(id)
    }

    /// 任务真正开始执行（排队/暂停后）：标记 running。
    @MainActor
    private func markStarted(_ id: UUID) {
        startedIDs.insert(id)
        if !pausedIDs.contains(id), !cancelledIDs.contains(id) {
            updateTransfer(id) { $0.state = "running" }
        }
    }

    // MARK: - 下载（断点续传）

    /// 下载到临时目录并返回本地 URL。已有部分文件时按策略续传/覆盖/跳过/改名。
    /// 入队即在 transfers 中可见（queued），不再等轮到执行才出现。
    @MainActor
    func download(file: RemoteFile,
                  policy: TransferConflictPolicy = .resume) async -> URL? {
        let id = scheduleDownload(file: file, policy: policy)
        return await waitForJob(id)
    }

    /// 批量下载：全部文件先一次性入队（队列里全可见），再串行执行，
    /// 返回全部成功文件的 URL（供多文件分享，而非只分享第一个）。
    @MainActor
    func downloadBatch(files: [RemoteFile],
                       policy: TransferConflictPolicy = .resume) async -> [URL] {
        let ids = files.filter { !$0.isDirectory }
            .map { scheduleDownload(file: $0, policy: policy) }
        var urls: [URL] = []
        for id in ids {
            if let url = await waitForJob(id) { urls.append(url) }
        }
        return urls
    }

    @MainActor
    private func scheduleDownload(file: RemoteFile,
                                  policy: TransferConflictPolicy) -> UUID {
        let id = registerTransfer(name: file.name, isUpload: false,
                                  totalBytes: file.size)
        // 捕获入队时的 client/连接：执行时若已切换连接，
        // 任务作废而不是拿新主机的通道下旧路径。
        let capturedClient = client
        let capturedConnection = connection
        enqueue { [weak self] in
            guard let self else { return }
            let url = await self.performDownload(
                file: file, policy: policy, itemID: id,
                client: capturedClient, connection: capturedConnection)
            self.finishJob(id, url: url)
        }
        return id
    }

    /// 下载落盘位置：按主机+远端路径哈希分目录，保留原文件名，
    /// 不同主机/目录的同名文件互不覆盖，部分文件与元数据成对存放。
    private func downloadLocation(file: RemoteFile, hostID: String,
                                  renamed: Bool) -> (url: URL, metaURL: URL) {
        let safeName = sanitizedLocalName(file.name)
        let key = Self.stableHash(hostID + "|" + file.path
                                  + (renamed ? "|" + uniqueName(safeName) : ""))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("freeshell-downloads")
            .appendingPathComponent(key)
        return (directory.appendingPathComponent(safeName),
                directory.appendingPathComponent(".resume.json"))
    }

    private func sanitizedLocalName(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name == "." || name == ".." { name = "file" }
        return name
    }

    private static func stableHash(_ value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    private func loadResumeMetadata(at url: URL) -> ResumeMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ResumeMetadata.self, from: data)
    }

    private func saveResumeMetadata(_ meta: ResumeMetadata, at url: URL) {
        guard let data = try? JSONEncoder().encode(meta) else { return }
        try? data.write(to: url, options: [.atomic])
    }

    @MainActor
    private func performDownload(file: RemoteFile,
                                 policy: TransferConflictPolicy,
                                 itemID: UUID,
                                 client: Citadel.SFTPClient?,
                                 connection: SSHConnection?) async -> URL? {
        guard await checkpoint(itemID) else {
            updateTransfer(itemID) { $0.state = "cancelled" }
            return nil
        }
        guard let client, let connection,
              boundConnectionID == ObjectIdentifier(connection) else {
            errorText = L10n.t("sftp.notconnected")
            updateTransfer(itemID) { $0.failed = true; $0.state = "failed" }
            return nil
        }
        markStarted(itemID)
        let hostID = connection.host.id.uuidString
        var location = downloadLocation(file: file, hostID: hostID,
                                        renamed: false)
        func existingSize(at url: URL) -> UInt64 {
            ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size])
                as? NSNumber)?.uint64Value ?? 0
        }
        var existing = existingSize(at: location.url)
        let storedMeta = loadResumeMetadata(at: location.metaURL)
        let identityMatches = storedMeta?.hostID == hostID
            && storedMeta?.remotePath == file.path
            && storedMeta?.remoteSize == file.size
        switch policy {
        case .skip where existing > 0:
            // 跳过只认已完整下载的文件，部分文件不当成功返回。
            if identityMatches, existing == file.size {
                updateTransfer(itemID) {
                    $0.finished = true; $0.state = "done"
                    $0.doneBytes = $0.totalBytes
                }
                return location.url
            }
            errorText = L10n.tf("sftp.conflict.exists", file.name)
            updateTransfer(itemID) { $0.failed = true; $0.state = "failed" }
            return nil
        case .rename where existing > 0:
            location = downloadLocation(file: file, hostID: hostID,
                                        renamed: true)
            existing = 0
        case .overwrite:
            existing = 0
        case .resume, .skip, .rename:
            break
        }
        if policy == .resume, existing > 0 {
            if identityMatches, existing == file.size, file.size > 0 {
                try? FileManager.default.removeItem(at: location.metaURL)
                updateTransfer(itemID) {
                    $0.finished = true; $0.state = "done"
                    $0.doneBytes = $0.totalBytes
                }
                return location.url
            }
            // 元数据对不上（远端已改/换主机/部分大小不符）禁止盲续，
            // 从头重下。
            let canResume = storedMeta?.canResume(
                hostID: hostID, remotePath: file.path,
                remoteSize: file.size,
                remoteModifiedAt: file.modifiedAt?.timeIntervalSince1970,
                actualPartialBytes: existing) ?? false
            if !canResume { existing = 0 }
        }
        updateTransfer(itemID) { $0.doneBytes = existing }
        var meta = ResumeMetadata(
            hostID: hostID, remotePath: file.path, remoteSize: file.size,
            remoteModifiedAt: file.modifiedAt?.timeIntervalSince1970,
            partialBytes: existing)
        do {
            try FileManager.default.createDirectory(
                at: location.url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: location.url.path) {
                FileManager.default.createFile(atPath: location.url.path,
                                               contents: nil)
            }
            let handle = try FileHandle(forWritingTo: location.url)
            defer { try? handle.close() }
            if existing == 0 {
                handle.truncateFile(atOffset: 0)
            } else {
                handle.seek(toFileOffset: existing)
            }
            saveResumeMetadata(meta, at: location.metaURL)
            var offset = existing
            var reachedEOF = false
            var cancelled = false
            var chunksSinceMetaSave = 0
            try await client.withFile(filePath: file.path,
                                      flags: [SFTPOpenFileFlags.read]) { remote in
                // 读到 0 字节才是 EOF；短读不等于结束，
                // 旧逻辑遇短块即 break 会把截断文件当成功。
                while true {
                    guard await self.checkpoint(itemID) else {
                        cancelled = true
                        break
                    }
                    let chunk = try await remote.read(from: offset,
                                                      length: 64 * 1024)
                    if chunk.readableBytes == 0 {
                        reachedEOF = true
                        break
                    }
                    handle.write(Data(chunk.readableBytesView))
                    offset += UInt64(chunk.readableBytes)
                    if file.size > 0, offset > file.size {
                        throw FreeshellError.message(
                            L10n.t("sftp.transfer.incomplete"))
                    }
                    let done = offset
                    await MainActor.run {
                        self.updateTransfer(itemID) { $0.doneBytes = done }
                    }
                    chunksSinceMetaSave += 1
                    if chunksSinceMetaSave >= 16 {
                        chunksSinceMetaSave = 0
                        meta.partialBytes = offset
                        self.saveResumeMetadata(meta, at: location.metaURL)
                    }
                }
            }
            meta.partialBytes = offset
            if cancelled {
                saveResumeMetadata(meta, at: location.metaURL)
                updateTransfer(itemID) { $0.state = "cancelled" }
                return nil
            }
            guard SFTPTransferPolicy.downloadIsComplete(
                receivedBytes: offset, expectedSize: file.size,
                reachedEOF: reachedEOF) else {
                saveResumeMetadata(meta, at: location.metaURL)
                throw FreeshellError.message(
                    L10n.t("sftp.transfer.incomplete"))
            }
            try? FileManager.default.removeItem(at: location.metaURL)
            updateTransfer(itemID) {
                $0.finished = true
                $0.state = "done"
                $0.doneBytes = offset
                if $0.totalBytes == 0 { $0.totalBytes = offset }
            }
            return location.url
        } catch {
            errorText = error.localizedDescription
            updateTransfer(itemID) {
                $0.failed = true
                $0.state = "failed"
            }
            return nil
        }
    }

    // MARK: - 上传（断点续传）

    /// 上传单个文件。toDirectory 为 nil 时传到当前目录；
    /// 拖放到目录行时传该目录路径（项9）。入队即 queued 可见。
    @MainActor
    func upload(localURL: URL, policy: TransferConflictPolicy = .resume,
                toDirectory: String? = nil) async {
        let id = scheduleUpload(localURL: localURL, policy: policy,
                                toDirectory: toDirectory)
        _ = await waitForJob(id)
    }

    /// 批量上传：全部先入队可见，再串行执行。
    @MainActor
    func uploadBatch(localURLs: [URL], policy: TransferConflictPolicy = .resume,
                     toDirectory: String? = nil) async {
        let ids = localURLs.map {
            scheduleUpload(localURL: $0, policy: policy,
                           toDirectory: toDirectory)
        }
        for id in ids { _ = await waitForJob(id) }
    }

    @MainActor
    private func scheduleUpload(localURL: URL,
                                policy: TransferConflictPolicy,
                                toDirectory: String?) -> UUID {
        let size = ((try? FileManager.default
            .attributesOfItem(atPath: localURL.path)[.size]) as? NSNumber)?
            .uint64Value ?? 0
        let id = registerTransfer(name: localURL.lastPathComponent,
                                  isUpload: true, totalBytes: size)
        let capturedClient = client
        let capturedConnection = connection
        // 目标目录在入队时定格，排队期间切目录不串目标。
        let targetDirectory = toDirectory ?? currentPath
        enqueue { [weak self] in
            guard let self else { return }
            await self.performUpload(
                localURL: localURL, policy: policy,
                targetDirectory: targetDirectory, itemID: id,
                client: capturedClient, connection: capturedConnection)
            self.finishJob(id, url: nil)
        }
        return id
    }

    private func uploadMetaKey(hostID: String, remotePath: String) -> String {
        "sftp.uploadResume.\(Self.stableHash(hostID + "|" + remotePath))"
    }

    @MainActor
    private func performUpload(localURL: URL,
                               policy: TransferConflictPolicy,
                               targetDirectory: String,
                               itemID: UUID,
                               client: Citadel.SFTPClient?,
                               connection: SSHConnection?) async {
        guard await checkpoint(itemID) else {
            updateTransfer(itemID) { $0.state = "cancelled" }
            return
        }
        guard let client, let connection,
              boundConnectionID == ObjectIdentifier(connection) else {
            errorText = L10n.t("sftp.notconnected")
            updateTransfer(itemID) { $0.failed = true; $0.state = "failed" }
            return
        }
        markStarted(itemID)
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }
        var name = localURL.lastPathComponent
        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let localModified = (attrs?[.modificationDate] as? Date)?
            .timeIntervalSince1970
        var remotePath = joinPath(targetDirectory, name)
        let hostID = connection.host.id.uuidString
        let existing = await remoteMeta(atPath: remotePath)
        var offset: UInt64 = 0
        var truncate = true
        if let existing, !existing.isDirectory {
            switch policy {
            case .skip:
                updateTransfer(itemID) {
                    $0.finished = true; $0.state = "done"
                    $0.doneBytes = $0.totalBytes
                }
                return
            case .rename:
                name = uniqueName(name)
                remotePath = joinPath(targetDirectory, name)
            case .resume where existing.size > 0 && existing.size < size:
                // 只有本地记录的续传元数据与远端部分大小、本地
                // 大小/mtime 全吻合才 append，否则截断重传，
                // 避免把别的文件内容拼到远端部分文件后面。
                let key = uploadMetaKey(hostID: hostID, remotePath: remotePath)
                let stored = UserDefaults.standard.data(forKey: key)
                    .flatMap { try? JSONDecoder().decode(
                        ResumeMetadata.self, from: $0) }
                if stored?.canResume(hostID: hostID, remotePath: remotePath,
                                     remoteSize: size,
                                     remoteModifiedAt: localModified,
                                     actualPartialBytes: existing.size) == true {
                    offset = existing.size
                    truncate = false
                }
            case .resume, .overwrite:
                break
            }
        }
        updateTransfer(itemID) {
            $0.name = name
            $0.totalBytes = size
            $0.doneBytes = offset
        }
        let metaKey = uploadMetaKey(hostID: hostID, remotePath: remotePath)
        var meta = ResumeMetadata(hostID: hostID, remotePath: remotePath,
                                  remoteSize: size,
                                  remoteModifiedAt: localModified,
                                  partialBytes: offset)
        nonisolated func persistMeta(_ meta: ResumeMetadata) {
            if let data = try? JSONEncoder().encode(meta) {
                UserDefaults.standard.set(data, forKey: metaKey)
            }
        }
        do {
            let handle = try FileHandle(forReadingFrom: localURL)
            defer { try? handle.close() }
            if offset > 0 {
                handle.seek(toFileOffset: offset)
            }
            var flags: SFTPOpenFileFlags = [.write, .create]
            if truncate { flags.insert(.truncate) }
            persistMeta(meta)
            var cancelled = false
            var chunksSinceMetaSave = 0
            try await client.withFile(filePath: remotePath, flags: flags) { remote in
                while true {
                    guard await self.checkpoint(itemID) else {
                        cancelled = true
                        break
                    }
                    let data = handle.readData(ofLength: 64 * 1024)
                    if data.isEmpty { break }
                    var buffer = ByteBuffer()
                    buffer.writeBytes(data)
                    try await remote.write(buffer, at: offset)
                    offset += UInt64(data.count)
                    let done = offset
                    await MainActor.run {
                        self.updateTransfer(itemID) { $0.doneBytes = done }
                    }
                    chunksSinceMetaSave += 1
                    if chunksSinceMetaSave >= 16 {
                        chunksSinceMetaSave = 0
                        meta.partialBytes = offset
                        persistMeta(meta)
                    }
                }
            }
            meta.partialBytes = offset
            persistMeta(meta)
            if cancelled {
                updateTransfer(itemID) { $0.state = "cancelled" }
                return
            }
            guard offset == size else {
                throw FreeshellError.message(
                    L10n.t("sftp.transfer.incomplete"))
            }
            // 落盘校验：远端大小必须与本地一致才算完成。
            if let remote = await remoteMeta(atPath: remotePath),
               remote.size != size {
                throw FreeshellError.message(
                    L10n.t("sftp.transfer.incomplete"))
            }
            UserDefaults.standard.removeObject(forKey: metaKey)
            updateTransfer(itemID) {
                $0.finished = true
                $0.state = "done"
                $0.doneBytes = $0.totalBytes
            }
            noteTreeMutation(at: remotePath)
            await reload()
        } catch {
            errorText = error.localizedDescription
            updateTransfer(itemID) {
                $0.failed = true
                $0.state = "failed"
            }
        }
    }

    private func uniqueName(_ name: String) -> String {
        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        let stamp = Int(Date().timeIntervalSince1970)
        return ext.isEmpty ? "\(base)-\(stamp)" : "\(base)-\(stamp).\(ext)"
    }

    // MARK: - 文本读写（编辑冲突检测）

    /// 分块读满到 EOF 或上限+1 字节：单次 read 可能短读，
    /// 只读一次会把大文件误判为完整。truncated 表示远端还有
    /// 未读内容，此时禁止进入编辑保存（会截断远端文件）。
    func readTextChecked(file: RemoteFile, maxBytes: Int = SFTPTransferPolicy.editLimitBytes(mb: SFTPTransferPolicy.editLimitDefaultMB))
        async throws -> (text: String, truncated: Bool) {
        guard let client else {
            throw FreeshellError.message(L10n.t("sftp.notconnected"))
        }
        let bound = boundConnectionID
        let result = try await client.withFile(
            filePath: file.path,
            flags: [SFTPOpenFileFlags.read]) { remote -> (Data, Bool) in
            var data = Data()
            var offset: UInt64 = 0
            while data.count <= maxBytes {
                let want = min(64 * 1024, maxBytes + 1 - data.count)
                let chunk = try await remote.read(from: offset,
                                                  length: UInt32(want))
                if chunk.readableBytes == 0 { break }
                data.append(Data(chunk.readableBytesView))
                offset += UInt64(chunk.readableBytes)
            }
            let truncated = SFTPTransferPolicy.editReadIsTruncated(
                bytesRead: data.count, maxBytes: maxBytes,
                remoteSize: file.size)
            if data.count > maxBytes { data = Data(data.prefix(maxBytes)) }
            return (data, truncated)
        }
        guard boundConnectionID == bound else {
            throw FreeshellError.message(L10n.t("sftp.notconnected"))
        }
        return (String(decoding: result.0, as: UTF8.self), result.1)
    }

    func readText(file: RemoteFile, maxBytes: Int = SFTPTransferPolicy.editLimitBytes(mb: SFTPTransferPolicy.editLimitDefaultMB)) async throws -> String {
        try await readTextChecked(file: file, maxBytes: maxBytes).text
    }

    /// 读取文本并返回打开时的元数据快照，供保存时冲突检测。
    /// 读满截断（远端大于上限）直接抛错，禁止打开编辑后保存截断。
    func readTextWithMeta(file: RemoteFile, limitMB: Int = SFTPTransferPolicy.editLimitDefaultMB)
        async throws -> (text: String, meta: RemoteFile) {
        let meta = await remoteMeta(atPath: file.path) ?? file
        let limitBytes = SFTPTransferPolicy.editLimitBytes(mb: limitMB)
        guard !SFTPTransferPolicy.exceedsEditLimit(fileSize: meta.size,
                                                   limitMB: limitMB) else {
            throw FreeshellError.message(L10n.tf(
                "sftp.edit.tooLarge.detail",
                FreeshellFormat.bytes(meta.size),
                FreeshellFormat.bytes(UInt64(limitBytes))))
        }
        let checked = try await readTextChecked(file: meta, maxBytes: limitBytes)
        guard !checked.truncated else {
            throw FreeshellError.message(L10n.tf(
                "sftp.edit.tooLarge.detail",
                FreeshellFormat.bytes(meta.size),
                FreeshellFormat.bytes(UInt64(limitBytes))))
        }
        guard !SFTPTransferPolicy.looksBinary(
            prefix: Array(checked.text.utf8.prefix(8192))) else {
            throw FreeshellError.message(L10n.t("sftp.edit.binary"))
        }
        return (checked.text, meta)
    }

    /// 保存文本：远端在打开后被改过（大小/mtime 变化）则抛冲突，不静默覆盖。
    /// truncated 为 true（打开时只读到前半段）一律拒绝保存。
    @MainActor
    func writeText(file: RemoteFile, text: String,
                   openedMeta: RemoteFile? = nil,
                   force: Bool = false,
                   truncated: Bool = false) async throws {
        guard !truncated else {
            throw FreeshellError.message(L10n.t("sftp.edit.tooLarge"))
        }
        guard let client else { throw FreeshellError.message(L10n.t("sftp.notconnected")) }
        if let openedMeta, !force, let current = await remoteMeta(atPath: file.path) {
            let sizeChanged = current.size != openedMeta.size
            let timeChanged = current.modifiedAt != openedMeta.modifiedAt
            if sizeChanged || timeChanged {
                throw FreeshellError.message(L10n.t("sftp.edit.conflict"))
            }
        }
        let bytes = Array(text.utf8)
        try await client.withFile(filePath: file.path,
                                  flags: [SFTPOpenFileFlags.write, .create, .truncate]) { remote in
            var offset: UInt64 = 0
            while Int(offset) < bytes.count {
                let end = min(bytes.count, Int(offset) + 64 * 1024)
                var buffer = ByteBuffer()
                buffer.writeBytes(bytes[Int(offset)..<end])
                try await remote.write(buffer, at: offset)
                offset = UInt64(end)
            }
        }
        if let remote = await remoteMeta(atPath: file.path),
           remote.size != UInt64(bytes.count) {
            throw FreeshellError.message(L10n.t("sftp.transfer.incomplete"))
        }
        noteTreeMutation(at: file.path)
        await reload()
    }

    // MARK: - 远程搜索（find / grep，项9）

    /// 在当前目录下递归搜索。结果上限 limit 条，超出时 truncated=true。
    ///
    /// 防注入：查询词与路径一律 shellQuoted 单引号转义后才拼进命令；
    /// 内容搜索用 grep -F 固定文本（不把查询当正则，避免正则注入与
    /// 灾难性回溯）；文件名搜索把 glob 元字符逐个反斜杠转义后再引用。
    /// 查询含换行直接拒绝（grep -F 多行会被当作多个模式）。
    /// 另有三重上限：head 截断输出行数、exec 响应 1MB、单文件命中
    /// 上限（grep -m），并跳过 .git / node_modules 等大目录与二进制文件。
    /// 注意：远端无 find/grep（极少数精简系统）时返回空结果而非报错，
    /// 因为管道退出码取 head；UI 空状态文案需覆盖此情形。
    func searchRemote(query rawQuery: String, mode: RemoteSearchMode,
                      limit: Int = 200) async throws
        -> (hits: [RemoteSearchHit], truncated: Bool) {
        guard let connection else {
            throw FreeshellError.message(L10n.t("sftp.notconnected"))
        }
        let query = rawQuery.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, query.count <= 200,
              !query.contains("\n"), !query.contains("\r") else {
            throw FreeshellError.message(L10n.t("sftp.search.invalid"))
        }
        let cappedLimit = min(max(limit, 1), 500)
        // find 的起始路径若以 - 开头会被当选项；相对路径补 ./ 前缀。
        var root = currentPath
        if !root.hasPrefix("/"), !root.hasPrefix(".") { root = "./" + root }
        let quotedRoot = TerminalSession.shellQuoted(root)
        let command: String
        switch mode {
        case .filename:
            let pattern = "*" + Self.globEscaped(query) + "*"
            command = "find \(quotedRoot)"
                + " \\( -name .git -o -name node_modules -o -name .cache \\) -prune"
                + " -o -iname \(TerminalSession.shellQuoted(pattern)) -print 2>/dev/null"
                + " | head -n \(cappedLimit + 1)"
        case .content:
            command = "grep -r -n -I -s -F -m 5"
                + " --exclude-dir=.git --exclude-dir=node_modules"
                + " --exclude-dir=.cache --exclude-dir=vendor"
                + " -e \(TerminalSession.shellQuoted(query))"
                + " -- \(quotedRoot) 2>/dev/null"
                + " | head -n \(cappedLimit + 1)"
        }
        let bound = boundConnectionID
        let output = try await connection.exec(command,
                                               maxResponseSize: 1024 * 1024)
        guard boundConnectionID == bound else {
            throw FreeshellError.message(L10n.t("sftp.notconnected"))
        }
        var lines = output.split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        let truncated = lines.count > cappedLimit
        if truncated { lines = Array(lines.prefix(cappedLimit)) }
        switch mode {
        case .filename:
            // find 不区分文件/目录；以远端元数据确认代价太高，
            // 这里按“无扩展名且后续点开时再判定”处理：先标为文件，
            // 点开时若父目录列表显示为目录则改为进入目录（见 SFTPView）。
            let hits = lines.map {
                RemoteSearchHit(path: $0, isDirectory: false, line: nil, snippet: nil)
            }
            return (hits, truncated)
        case .content:
            // grep 输出 path:line:content；路径含冒号时非贪婪匹配
            // 可能误切，属已知限制（内容摘要截断展示，不影响定位行号
            // 的常见情形）。
            let pattern = "^(.+?):([0-9]+):(.*)$"
            let regex = try? NSRegularExpression(pattern: pattern)
            var hits: [RemoteSearchHit] = []
            for line in lines {
                let nsLine = line as NSString
                guard let regex,
                      let match = regex.firstMatch(
                        in: line, range: NSRange(location: 0, length: nsLine.length)),
                      match.numberOfRanges == 4 else { continue }
                let path = nsLine.substring(with: match.range(at: 1))
                let lineNumber = Int(nsLine.substring(with: match.range(at: 2)))
                var snippet = nsLine.substring(with: match.range(at: 3))
                    .trimmingCharacters(in: .whitespaces)
                if snippet.count > 300 { snippet = String(snippet.prefix(300)) + "…" }
                hits.append(RemoteSearchHit(path: path, isDirectory: false,
                                            line: lineNumber, snippet: snippet))
            }
            return (hits, truncated)
        }
    }

    /// 转义 find -iname 的 glob 元字符，使查询按字面匹配。
    private static func globEscaped(_ value: String) -> String {
        var result = ""
        for character in value {
            if "*?[]\\".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    @MainActor
    func close() async {
        _ = navigation.begin()
        cancelAllTransfers()
        let oldClient = client
        client = nil
        connection = nil
        boundConnectionID = nil
        try? await oldClient?.close()
    }
}
