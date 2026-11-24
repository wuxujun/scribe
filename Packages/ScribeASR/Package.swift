// swift-tools-version: 6.0
// ScribeASR：Agent-B 转写引擎。只依赖 ScribeCore 的协议，以及 AGENTS.md 白名单中的第三方库。
import PackageDescription

let package = Package(
    name: "ScribeASR",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScribeASR", targets: ["ScribeASR"])
    ],
    dependencies: [
        .package(path: "../ScribeCore"),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "ScribeASR",
            dependencies: [
                .product(name: "ScribeCore", package: "ScribeCore"),
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
            ]
        ),
        .testTarget(
            name: "ScribeASRTests",
            dependencies: [
                "ScribeASR",
                .product(name: "ScribeCoreTesting", package: "ScribeCore"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
