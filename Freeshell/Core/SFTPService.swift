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

struct TransferItem: Identifiable {
    let id = UUID()
    var name: String
    var isUpload: Bool
    var totalBytes: UInt64
    var doneBytes: UInt64 = 0
    var finished = false
    var failed = false
    var progress: Double { totalBytes == 0 ? 1 : Double(doneBytes) / Double(totalBytes) }
}

/// SFTP 文件操作：浏览/上传/下载/新建/重命名/删除/chmod（exec 兜底）/文本读写。
final class SFTPService: ObservableObject {
    @Published var currentPath = "."
    @Published var files: [RemoteFile] = []
    @Published var transfers: [TransferItem] = []
    @Published var errorText: String?
    @Published var isLoading = false

    private var client: Citadel.SFTPClient?
    private var connection: SSHConnection?

    @MainActor
    func attach(connection: SSHConnection) async {
        self.connection = connection
        if client == nil || client?.isActive == false {
            client = try? await connection.client.openSFTP()
        }
        if let client {
            currentPath = (try? await client.getRealPath(atPath: ".")) ?? "."
        }
        await reload()
    }

    @MainActor
    func reload() async {
        guard let client else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let names = try await client.listDirectory(atPath: currentPath)
            var mapped: [RemoteFile] = []
            for name in names {
                // listDirectory 返回 [SFTPMessage.Name]，每个含 components
                guard let component = name.components.first else { continue }
                let permissions: UInt32 = component.attributes.permissions ?? 0
                let isDir = permissions & 0o170000 == 0o040000
                mapped.append(RemoteFile(
                    name: component.filename,
                    path: joinPath(currentPath, component.filename),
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
            files = mapped
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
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
                // 递归删除走 exec，避免逐层 SFTP 遍历
                _ = try await connection?.exec("rm -rf -- \(TerminalSession.shellQuoted(file.path))")
            } else {
                try await client.remove(at: file.path)
            }
            await reload()
        } catch { errorText = error.localizedDescription }
    }

    @MainActor
    func chmod(file: RemoteFile, mode: String) async {
        // Citadel 0.9.2 无公开 SETSTAT 方法，用 exec 通道兜底
        do {
            _ = try await connection?.exec("chmod \(mode) -- \(TerminalSession.shellQuoted(file.path))")
            await reload()
        } catch { errorText = error.localizedDescription }
    }

    /// 下载到临时目录，返回本地 URL 供分享/预览。分块读，带进度。
    @MainActor
    func download(file: RemoteFile) async -> URL? {
        guard let client else { return nil }
        var item = TransferItem(name: file.name, isUpload: false, totalBytes: file.size)
        transfers.insert(item, at: 0)
        let itemID = item.id
        do {
            let localURL = FileManager.default.temporaryDirectory.appendingPathComponent(file.name)
            FileManager.default.createFile(atPath: localURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: localURL)
            defer { try? handle.close() }
            try await client.withFile(filePath: file.path, flags: [SFTPOpenFileFlags.read]) { remote in
                var offset: UInt64 = 0
                while true {
                    let chunk = try await remote.read(from: offset, length: 64 * 1024)
                    if chunk.readableBytes == 0 { break }
                    handle.write(Data(chunk.readableBytesView))
                    offset += UInt64(chunk.readableBytes)
                    let done = offset
                    await MainActor.run {
                        if let idx = self.transfers.firstIndex(where: { $0.id == itemID }) {
                            self.transfers[idx].doneBytes = done
                        }
                    }
                    if chunk.readableBytes < 64 * 1024 { break }
                }
            }
            item.finished = true
            if let idx = transfers.firstIndex(where: { $0.id == itemID }) {
                transfers[idx].finished = true
                transfers[idx].doneBytes = transfers[idx].totalBytes
            }
            return localURL
        } catch {
            errorText = error.localizedDescription
            if let idx = transfers.firstIndex(where: { $0.id == itemID }) {
                transfers[idx].failed = true
            }
            return nil
        }
    }

    @MainActor
    func upload(localURL: URL) async {
        guard let client else { return }
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }
        let name = localURL.lastPathComponent
        let size = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let item = TransferItem(name: name, isUpload: true, totalBytes: size)
        transfers.insert(item, at: 0)
        let itemID = item.id
        do {
            let handle = try FileHandle(forReadingFrom: localURL)
            defer { try? handle.close() }
            let remotePath = joinPath(currentPath, name)
            try await client.withFile(filePath: remotePath, flags: [SFTPOpenFileFlags.write, .create, .truncate]) { remote in
                var offset: UInt64 = 0
                while true {
                    let data = handle.readData(ofLength: 64 * 1024)
                    if data.isEmpty { break }
                    var buffer = ByteBuffer()
                    buffer.writeBytes(data)
                    try await remote.write(buffer, at: offset)
                    offset += UInt64(data.count)
                    let done = offset
                    await MainActor.run {
                        if let idx = self.transfers.firstIndex(where: { $0.id == itemID }) {
                            self.transfers[idx].doneBytes = done
                        }
                    }
                }
            }
            if let idx = transfers.firstIndex(where: { $0.id == itemID }) {
                transfers[idx].finished = true
            }
            await reload()
        } catch {
            errorText = error.localizedDescription
            if let idx = transfers.firstIndex(where: { $0.id == itemID }) {
                transfers[idx].failed = true
            }
        }
    }

    func readText(file: RemoteFile, maxBytes: Int = 512 * 1024) async throws -> String {
        guard let client else { throw FreeshellError.message(L10n.t("sftp.notconnected")) }
        return try await client.withFile(filePath: file.path, flags: [SFTPOpenFileFlags.read]) { remote in
            let buffer = try await remote.read(from: 0, length: UInt32(maxBytes))
            return String(buffer: buffer)
        }
    }

    @MainActor
    func writeText(file: RemoteFile, text: String) async {
        guard let client else { return }
        do {
            try await client.withFile(filePath: file.path, flags: [SFTPOpenFileFlags.write, .create, .truncate]) { remote in
                var buffer = ByteBuffer()
                buffer.writeString(text)
                try await remote.write(buffer, at: 0)
            }
            await reload()
        } catch { errorText = error.localizedDescription }
    }

    func close() async {
        try? await client?.close()
        client = nil
    }
}
