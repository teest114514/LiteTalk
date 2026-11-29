// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "XiaoeMeiCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ChatCore", targets: ["ChatCore"]),
        .library(name: "ChatStorage", targets: ["ChatStorage"]),
        .library(name: "WeChatTransport", targets: ["WeChatTransport"]),
    ],
    targets: [
        .target(name: "ChatCore"),
        .target(name: "ChatStorage", dependencies: ["ChatCore"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "CWeChatProtocol"),
        .target(name: "WeChatTransport", dependencies: ["ChatCore", "CWeChatProtocol"]),
        .testTarget(name: "ChatCoreTests", dependencies: ["ChatCore", "ChatStorage"]),
    ]
)
