// swift-tools-version: 5.9
import PackageDescription

// FreeshellKit：主 App 与 Widget 共用的模型、协议与工具。无第三方依赖，最低 iOS 14 / macOS 11。
let package = Package(
    name: "FreeshellKit",
    platforms: [
        .iOS(.v14),
        .macOS(.v11)
    ],
    products: [
        .library(name: "FreeshellKit", targets: ["FreeshellKit"])
    ],
    targets: [
        .target(name: "FreeshellKit"),
        .testTarget(name: "FreeshellKitTests", dependencies: ["FreeshellKit"])
    ]
)
