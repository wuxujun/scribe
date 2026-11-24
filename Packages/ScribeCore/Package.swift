// swift-tools-version: 6.0
// ScribeCore：模型与协议（Agent-0）。不得依赖任何第三方库或具体引擎框架。
import PackageDescription

let package = Package(
    name: "ScribeCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScribeCore", targets: ["ScribeCore"])
    ],
    targets: [
        .target(name: "ScribeCore"),
        .testTarget(name: "ScribeCoreTests", dependencies: ["ScribeCore"]),
    ],
    swiftLanguageModes: [.v5]
)
