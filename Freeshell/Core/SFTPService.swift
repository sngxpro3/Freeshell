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

/// SFTP 文件操作：浏览/上传/下载（队列+断点续传+冲突策略）/新建/重命名/删除/
/// chmod（exec 兜底）/文本读写（编辑冲突检测）。
final class SFTPService: ObservableObject {
    @Published var currentPath = "."
    @Published var files: [RemoteFile] = []
    @Published var transfers: [TransferItem] = []
    @Published var errorText: String?
    @Published var isLoading = false

    private var client: Citadel.SFTPClient?
    private var connection: SSHConnection?
    /// 串行传输队列：一次只跑一个任务，其余排队，可暂停/取消。
    private var jobQueue: [() async -> Void] = []
    private var processingQueue = false
    private var pausedIDs: Set<UUID> = []
    private var cancelledIDs: Set<UUID> = []

    @MainActor
    func attach(connection: SSHConnection, initialPath: String? = nil) async {
        self.connection = connection
        if client == nil || client?.isActive == false {
            client = try? await connection.client.openSFTP()
        }
        if let initialPath, !initialPath.isEmpty {
            currentPath = initialPath
        } else if let client {
            currentPath = (try? await client.getRealPath(atPath: ".")) ?? "."
        }
        await reload()
        if !files.isEmpty || errorText == nil { return }
        // OSC 7 目录可能已不存在，回退到家目录。
        if let client {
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
        if errorText != nil {
            currentPath = previous
            await reload()
        }
    }

    @MainActor
    func reload() async {
        guard let client else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            files = try await listFiles(at: currentPath, client: client)
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func listFiles(at path: String, client: Citadel.SFTPClient) async throws -> [RemoteFile] {
        let names = try await client.listDirectory(atPath: path)
        var mapped: [RemoteFile] = []
        for name in names {
            guard let component = name.components.first else { continue }
            let permissions: UInt32 = component.attributes.permissions ?? 0
            let isDir = permissions & 0o170000 == 0o040000
            mapped.append(RemoteFile(
                name: component.filename,
                path: joinPath(path, component.filename),
                isDirectory: isDir,
                size: component.attributes.size ?? 0,
                permissions: component.attributes.permissions,
                modifiedAt: component.attributes.accessModificationTime?.modificationTime))
        }
        mapped = mapped.filter { $0.name != "." && $0.name != ".." }
        mapped.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.lowercased() < $1.name.lowercased()
        }
        return mapped
    }

    /// 查询远端文件元数据（经父目录列表，Citadel 无公开 stat 时的可靠路径）。
    func remoteMeta(atPath path: String) async -> RemoteFile? {
        guard let client else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let listing = try? await listFiles(at: parent.isEmpty ? "/" : parent, client: client)
        return listing?.first { $0.name == name }
    }

    func joinPath(_ base: String, _ name: String) -> String {
        if name.hasPrefix("/") { return name }
        return base.hasSuffix("/") ? base + name : base + "/" + name
    }

    @MainActor
    func navigate(to path: String) async {
        currentPath = path
        await reload()
    }

    @MainActor
    func goUp() async {
        let parent = (currentPath as NSString).deletingLastPathComponent
        currentPath = parent.isEmpty ? "/" : parent
        await reload()
    }

    @MainActor
    func createDirectory(name: String) async {
        guard let client else { return }
        do {
            try await client.createDirectory(atPath: joinPath(currentPath, name))
            await reload()
        } catch { errorText = error.localizedDescription }
    }

    @MainActor
    func rename(file: RemoteFile, to newName: String) async {
        guard let client else { return }
        // 覆盖冲突检测：目标已存在直接拒绝，不静默覆盖。
        if files.contains(where: { $0.name == newName && $0.path != file.path }) {
            errorText = L10n.tf("sftp.conflict.exists", newName)
            return
        }
        do {
            try await client.rename(at: file.path, to: joinPath(currentPath, newName))
            await reload()
        } catch { errorText = error.localizedDescription }
    }

    @MainActor
    func delete(file: RemoteFile) async {
        guard let client else { return }
        do {
            if file.isDirectory {
                _ = try await connection?.exec("rm -rf -- \(TerminalSession.shellQuoted(file.path))")
            } else {
                try await client.remove(at: file.path)
            }
            await reload()
        } catch { errorText = error.localizedDescription }
    }

    @MainActor
    func chmod(file: RemoteFile, mode: String) async {
        do {
            _ = try await connection?.exec("chmod \(mode) -- \(TerminalSession.shellQuoted(file.path))")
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
        pausedIDs.insert(id)
        updateTransfer(id) { $0.state = "paused" }
    }

    func resumeTransfer(_ id: UUID) {
        pausedIDs.remove(id)
        updateTransfer(id) { if $0.state == "paused" { $0.state = "running" } }
    }

    func cancelTransfer(_ id: UUID) {
        cancelledIDs.insert(id)
        pausedIDs.remove(id)
        updateTransfer(id) { $0.state = "cancelled" }
    }

    func clearFinishedTransfers() {
        transfers.removeAll { $0.finished || $0.failed || $0.state == "cancelled" }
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

    // MARK: - 下载（断点续传）

    /// 下载到临时目录并返回本地 URL。已有部分文件时按策略续传/覆盖/跳过/改名。
    @MainActor
    func download(file: RemoteFile,
                  policy: TransferConflictPolicy = .resume) async -> URL? {
        await withCheckedContinuation { continuation in
            enqueue { [weak self] in
                guard let self else { continuation.resume(returning: nil); return }
                let url = await self.performDownload(file: file, policy: policy)
                continuation.resume(returning: url)
            }
        }
    }

    /// 批量下载（入队串行执行）。
    @MainActor
    func downloadBatch(files: [RemoteFile],
                       policy: TransferConflictPolicy = .resume) async -> [URL] {
        var urls: [URL] = []
        for file in files where !file.isDirectory {
            if let url = await download(file: file, policy: policy) {
                urls.append(url)
            }
        }
        return urls
    }

    @MainActor
    private func performDownload(file: RemoteFile,
                                 policy: TransferConflictPolicy) async -> URL? {
        guard let client else { return nil }
        var localName = file.name
        var localURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(localName)
        var existingSize: UInt64 = 0
        if let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
           let size = attrs[.size] as? NSNumber {
            existingSize = size.uint64Value
        }
        switch policy {
        case .skip where existingSize > 0:
            return localURL
        case .rename where existingSize > 0:
            localName = uniqueName(file.name)
            localURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(localName)
            existingSize = 0
        case .overwrite:
            existingSize = 0
        case .resume, .skip, .rename:
            break
        }
        if existingSize >= file.size, file.size > 0, policy == .resume {
            return localURL
        }
        var item = TransferItem(name: file.name, isUpload: false, totalBytes: file.size)
        item.doneBytes = existingSize
        item.state = "running"
        transfers.insert(item, at: 0)
        let itemID = item.id
        do {
            if existingSize == 0 {
                FileManager.default.createFile(atPath: localURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: localURL)
            defer { try? handle.close() }
            if existingSize > 0 {
                handle.seekToEndOfFile()
            }
            var offset = existingSize
            var cancelled = false
            try await client.withFile(filePath: file.path,
                                      flags: [SFTPOpenFileFlags.read]) { remote in
                while offset < file.size || file.size == 0 {
                    guard await self.checkpoint(itemID) else {
                        cancelled = true
                        break
                    }
                    let chunk = try await remote.read(from: offset, length: 64 * 1024)
                    if chunk.readableBytes == 0 { break }
                    handle.write(Data(chunk.readableBytesView))
                    offset += UInt64(chunk.readableBytes)
                    let done = offset
                    await MainActor.run {
                        self.updateTransfer(itemID) { $0.doneBytes = done }
                    }
                    if chunk.readableBytes < 64 * 1024 { break }
                }
            }
            if cancelled {
                updateTransfer(itemID) { $0.state = "cancelled" }
                return nil
            }
            updateTransfer(itemID) {
                $0.finished = true
                $0.state = "done"
                $0.doneBytes = $0.totalBytes
            }
            return localURL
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

    @MainActor
    func upload(localURL: URL, policy: TransferConflictPolicy = .resume) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            enqueue { [weak self] in
                await self?.performUpload(localURL: localURL, policy: policy)
                continuation.resume()
            }
        }
    }

    /// 批量上传（入队串行执行）。
    @MainActor
    func uploadBatch(localURLs: [URL], policy: TransferConflictPolicy = .resume) async {
        for url in localURLs {
            await upload(localURL: url, policy: policy)
        }
    }

    @MainActor
    private func performUpload(localURL: URL,
                               policy: TransferConflictPolicy) async {
        guard let client else { return }
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }
        var name = localURL.lastPathComponent
        let size = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size]
            as? NSNumber)?.uint64Value ?? 0
        var remotePath = joinPath(currentPath, name)
        let existing = await remoteMeta(atPath: remotePath)
        var offset: UInt64 = 0
        var truncate = true
        if let existing, !existing.isDirectory {
            switch policy {
            case .skip:
                return
            case .rename:
                name = uniqueName(name)
                remotePath = joinPath(currentPath, name)
            case .resume where existing.size > 0 && existing.size < size:
                offset = existing.size
                truncate = false
            case .resume, .overwrite:
                break
            }
        }
        var item = TransferItem(name: name, isUpload: true, totalBytes: size)
        item.doneBytes = offset
        item.state = "running"
        transfers.insert(item, at: 0)
        let itemID = item.id
        do {
            let handle = try FileHandle(forReadingFrom: localURL)
            defer { try? handle.close() }
            if offset > 0 {
                handle.seek(toFileOffset: offset)
            }
            var flags: SFTPOpenFileFlags = [.write, .create]
            if truncate { flags.insert(.truncate) }
            var cancelled = false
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
                }
            }
            if cancelled {
                updateTransfer(itemID) { $0.state = "cancelled" }
                return
            }
            updateTransfer(itemID) {
                $0.finished = true
                $0.state = "done"
                $0.doneBytes = $0.totalBytes
            }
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

    func readText(file: RemoteFile, maxBytes: Int = 512 * 1024) async throws -> String {
        guard let client else { throw FreeshellError.message(L10n.t("sftp.notconnected")) }
        return try await client.withFile(filePath: file.path,
                                         flags: [SFTPOpenFileFlags.read]) { remote in
            let buffer = try await remote.read(from: 0, length: UInt32(maxBytes))
            return String(buffer: buffer)
        }
    }

    /// 读取文本并返回打开时的元数据快照，供保存时冲突检测。
    func readTextWithMeta(file: RemoteFile) async throws -> (text: String, meta: RemoteFile) {
        let text = try await readText(file: file)
        let meta = await remoteMeta(atPath: file.path) ?? file
        return (text, meta)
    }

    /// 保存文本：远端在打开后被改过（大小/mtime 变化）则抛冲突，不静默覆盖。
    @MainActor
    func writeText(file: RemoteFile, text: String,
                   openedMeta: RemoteFile? = nil,
                   force: Bool = false) async throws {
        guard let client else { throw FreeshellError.message(L10n.t("sftp.notconnected")) }
        if let openedMeta, !force, let current = await remoteMeta(atPath: file.path) {
            let sizeChanged = current.size != openedMeta.size
            let timeChanged = current.modifiedAt != openedMeta.modifiedAt
            if sizeChanged || timeChanged {
                throw FreeshellError.message(L10n.t("sftp.edit.conflict"))
            }
        }
        try await client.withFile(filePath: file.path,
                                  flags: [SFTPOpenFileFlags.write, .create, .truncate]) { remote in
            var buffer = ByteBuffer()
            buffer.writeString(text)
            try await remote.write(buffer, at: 0)
        }
        await reload()
    }

    func close() async {
        try? await client?.close()
        client = nil
    }
}
