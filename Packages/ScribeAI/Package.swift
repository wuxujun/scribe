// swift-tools-version: 6.0
// ScribeAI：Agent-E LLM 后处理。只依赖 ScribeCore 的协议。
import PackageDescription

let package = Package(
    name: "ScribeAI",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScribeAI", targets: ["ScribeAI"])
    ],
    dependencies: [
        .package(path: "../ScribeCore"),
    ],
    targets: [
        .target(
            name: "ScribeAI",
            dependencies: [
                .product(name: "ScribeCore", package: "ScribeCore"),
            ]
        ),
        .testTarget(
            name: "ScribeAITests",
            dependencies: [
                "ScribeAI",
                .product(name: "ScribeCoreTesting", package: "ScribeCore"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
