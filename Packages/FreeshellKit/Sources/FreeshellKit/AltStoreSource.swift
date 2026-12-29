import Foundation

// MARK: - AltStore 标准源 JSON
// 结构遵循 AltStore source 格式：{ name, identifier, apps: [{ ..., versions: [...] }], news: [] }
// 可选字段为 nil 时不输出，避免 AltStore 校验报错。

/// AltStore 源。
public struct AltStoreSource: Codable, Equatable {
    public var name: String
    public var identifier: String
    public var subtitle: String?
    public var description: String?
    public var iconURL: String?
    public var headerURL: String?
    public var website: String?
    public var tintColor: String?
    public var apps: [AltStoreApp]
    public var news: [AltStoreNews]?

    public init(name: String, identifier: String, subtitle: String? = nil, description: String? = nil,
                iconURL: String? = nil, headerURL: String? = nil, website: String? = nil,
                tintColor: String? = nil, apps: [AltStoreApp] = [], news: [AltStoreNews]? = nil) {
        self.name = name
        self.identifier = identifier
        self.subtitle = subtitle
        self.description = description
        self.iconURL = iconURL
        self.headerURL = headerURL
        self.website = website
        self.tintColor = tintColor
        self.apps = apps
        self.news = news
    }

    /// 生成 JSON 数据（prettyPrinted + sortedKeys）。
    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// 写入文件（原子写）。
    public func write(to url: URL) throws {
        do {
            try jsonData().write(to: url, options: [.atomic])
        } catch {
            throw FreeshellKitError.ioFailure(file: url.lastPathComponent)
        }
    }
}

/// AltStore 源中的一个 App。
public struct AltStoreApp: Codable, Equatable {
    public var name: String
    public var bundleIdentifier: String
    public var developerName: String
    public var subtitle: String?
    public var localizedDescription: String?
    public var iconURL: String?
    public var tintColor: String?
    public var category: String?
    public var screenshots: [String]?
    public var versions: [AltStoreVersion]

    public init(name: String, bundleIdentifier: String, developerName: String, subtitle: String? = nil,
                localizedDescription: String? = nil, iconURL: String? = nil, tintColor: String? = nil,
                category: String? = nil, screenshots: [String]? = nil, versions: [AltStoreVersion] = []) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.developerName = developerName
        self.subtitle = subtitle
        self.localizedDescription = localizedDescription
        self.iconURL = iconURL
        self.tintColor = tintColor
        self.category = category
        self.screenshots = screenshots
        self.versions = versions
    }
}

/// AltStore 中的一个版本。date 为 ISO8601 字符串，size 为 IPA 字节数。
public struct AltStoreVersion: Codable, Equatable {
    public var version: String
    public var buildVersion: String?
    public var date: String
    public var localizedDescription: String?
    public var downloadURL: String
    /// IPA 字节数；未知时为 nil，JSON 中省略该字段。
    public var size: Int64?
    public var minOSVersion: String?

    public init(version: String, buildVersion: String? = nil, date: String,
                localizedDescription: String? = nil, downloadURL: String, size: Int64? = nil,
                minOSVersion: String? = nil) {
        self.version = version
        self.buildVersion = buildVersion
        self.date = date
        self.localizedDescription = localizedDescription
        self.downloadURL = downloadURL
        self.size = size
        self.minOSVersion = minOSVersion
    }

    /// 由 Date 构造（自动转 ISO8601）。
    public init(version: String, buildVersion: String? = nil, date: Date,
                localizedDescription: String? = nil, downloadURL: String, size: Int64? = nil,
                minOSVersion: String? = nil) {
        self.init(version: version, buildVersion: buildVersion,
                  date: ISO8601DateFormatter().string(from: date),
                  localizedDescription: localizedDescription,
                  downloadURL: downloadURL, size: size, minOSVersion: minOSVersion)
    }
}

/// AltStore 源中的一条新闻（可选）。
public struct AltStoreNews: Codable, Equatable {
    public var title: String
    public var identifier: String
    public var caption: String?
    public var date: String
    public var tintColor: String?
    public var imageURL: String?
    public var url: String?
    public var appID: String?

    public init(title: String, identifier: String, caption: String? = nil, date: String,
                tintColor: String? = nil, imageURL: String? = nil, url: String? = nil, appID: String? = nil) {
        self.title = title
        self.identifier = identifier
        self.caption = caption
        self.date = date
        self.tintColor = tintColor
        self.imageURL = imageURL
        self.url = url
        self.appID = appID
    }
}

extension AltStoreSource {
    /// Freeshell 官方源快捷构造：单 App、单版本，identifier/bundleID 按契约。
    public static func freeshell(version: String,
                                 buildVersion: String? = nil,
                                 downloadURL: String,
                                 size: Int64? = nil,
                                 date: Date = Date(),
                                 releaseNotes: String? = nil,
                                 iconURL: String? = nil,
                                 website: String? = nil) -> AltStoreSource {
        let app = AltStoreApp(
            name: "Freeshell",
            bundleIdentifier: "com.sngxpro3.freeshell",
            developerName: "sngxpro3",
            subtitle: "SSH client",
            localizedDescription: "A free, open-source SSH client for iOS. / 免费开源的 iOS SSH 客户端。/ 免費開源的 iOS SSH 用戶端。",
            iconURL: iconURL,
            category: "utilities",
            versions: [AltStoreVersion(version: version,
                                       buildVersion: buildVersion,
                                       date: date,
                                       localizedDescription: releaseNotes,
                                       downloadURL: downloadURL,
                                       size: size,
                                       minOSVersion: "14.0")])
        return AltStoreSource(name: "Freeshell",
                              identifier: "com.sngxpro3.freeshell.source",
                              subtitle: "Freeshell releases",
                              iconURL: iconURL,
                              website: website,
                              apps: [app],
                              news: [])
    }
}
