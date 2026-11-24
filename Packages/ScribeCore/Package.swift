// swift-tools-version: 6.0
// ScribeCore：模型与协议（Agent-0）。不得依赖任何第三方库或具体引擎框架。
// ScribeCoreTesting：Mock 实现，只允许在各包的 testTarget 中依赖，不得进入 App 或生产 target。
import PackageDescription

let package = Package(
    name: "ScribeCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScribeCore", targets: ["ScribeCore"]),
        .library(name: "ScribeCoreTesting", targets: ["ScribeCoreTesting"]),
    ],
    targets: [
        .target(name: "ScribeCore"),
        .target(name: "ScribeCoreTesting", dependencies: ["ScribeCore"]),
        .testTarget(name: "ScribeCoreTests", dependencies: ["ScribeCore", "ScribeCoreTesting"]),
    ],
    swiftLanguageModes: [.v5]
)
