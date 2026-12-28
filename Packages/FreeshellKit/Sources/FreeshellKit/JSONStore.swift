import Foundation

// MARK: - JSON 编解码约定
// 全 Kit 统一：ISO8601 日期（解码兼容旧的数字时间戳）、prettyPrinted + sortedKeys 便于 diff。

enum JSONCoding {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            if let string = try? container.decode(String.self) {
                let formatter = ISO8601DateFormatter()
                if let date = formatter.date(from: string) { return date }
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = formatter.date(from: string) { return date }
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date")
            }
            // 兼容 JSONEncoder 默认的数字时间戳（相对 2001-01-01）。
            let seconds = try container.decode(Double.self)
            return Date(timeIntervalSinceReferenceDate: seconds)
        }
        return decoder
    }
}

/// 通用 JSON 文件存储：原子写、写前备份 .bak、主文件损坏时回退 .bak、再不行回退默认值。
public final class JSONFileStore {
    /// 存储目录（不存在时自动创建）。
    public let directory: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    public init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    /// 默认目录：Application Support/Freeshell。
    public static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("Freeshell", isDirectory: true)
    }

    public func fileURL(for fileName: String) -> URL {
        directory.appendingPathComponent(fileName)
    }

    /// 读取并解码。文件不存在或主/备都损坏时返回 defaultValue（不抛错，保证 App 能启动）。
    public func load<T: Decodable>(_ type: T.Type, fileName: String, defaultValue: T) -> T {
        lock.lock()
        defer { lock.unlock() }
        if let value = decode(type, at: fileURL(for: fileName)) { return value }
        if let value = decode(type, at: backupURL(for: fileName)) { return value }
        return defaultValue
    }

    /// 编码并原子写入；覆盖前把旧文件复制为 <fileName>.bak。
    public func save<T: Encodable>(_ value: T, fileName: String) throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
            let data = try JSONCoding.makeEncoder().encode(value)
            let target = fileURL(for: fileName)
            if fileManager.fileExists(atPath: target.path) {
                let backup = backupURL(for: fileName)
                try? fileManager.removeItem(at: backup)
                try? fileManager.copyItem(at: target, to: backup)
            }
            try data.write(to: target, options: [.atomic])
        } catch {
            throw FreeshellKitError.ioFailure(file: fileName)
        }
    }

    /// 删除某文件及其备份。
    public func remove(fileName: String) throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            try? fileManager.removeItem(at: backupURL(for: fileName))
            if fileManager.fileExists(atPath: fileURL(for: fileName).path) {
                try fileManager.removeItem(at: fileURL(for: fileName))
            }
        } catch {
            throw FreeshellKitError.ioFailure(file: fileName)
        }
    }

    private func backupURL(for fileName: String) -> URL {
        directory.appendingPathComponent(fileName + ".bak")
    }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? JSONCoding.makeDecoder().decode(type, from: data)
    }
}

/// HostStore 的文件实现。
/// 选型说明：分文件存储（hosts.json / identities.json / keys.json / snippets.json / known-hosts.json），
/// 而非单库文件。理由：单类数据损坏只影响该类且各自有 .bak 回退；同步/导出时可按类合并；
/// 文件小、diff 友好。代价是多文件间无事务，靠 savePayload 顺序写 + 各自原子写兜底。
public final class FileHostStore: HostStore {
    public let store: JSONFileStore

    public init(directory: URL? = nil, fileManager: FileManager = .default) {
        self.store = JSONFileStore(directory: directory ?? JSONFileStore.defaultDirectory(fileManager: fileManager),
                                   fileManager: fileManager)
    }

    public func loadHosts() throws -> [HostProfile] {
        store.load([HostProfile].self, fileName: "hosts.json", defaultValue: [])
    }
    public func saveHosts(_ hosts: [HostProfile]) throws {
        try store.save(hosts, fileName: "hosts.json")
    }
    public func loadIdentities() throws -> [IdentityProfile] {
        store.load([IdentityProfile].self, fileName: "identities.json", defaultValue: [])
    }
    public func saveIdentities(_ identities: [IdentityProfile]) throws {
        try store.save(identities, fileName: "identities.json")
    }
    public func loadKeys() throws -> [KeyProfile] {
        store.load([KeyProfile].self, fileName: "keys.json", defaultValue: [])
    }
    public func saveKeys(_ keys: [KeyProfile]) throws {
        try store.save(keys, fileName: "keys.json")
    }
    public func loadSnippets() throws -> [Snippet] {
        store.load([Snippet].self, fileName: "snippets.json", defaultValue: [])
    }
    public func saveSnippets(_ snippets: [Snippet]) throws {
        try store.save(snippets, fileName: "snippets.json")
    }
    public func loadKnownHosts() throws -> [KnownHost] {
        store.load([KnownHost].self, fileName: "known-hosts.json", defaultValue: [])
    }
    public func saveKnownHosts(_ knownHosts: [KnownHost]) throws {
        try store.save(knownHosts, fileName: "known-hosts.json")
    }
}
