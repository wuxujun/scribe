// swift-tools-version: 6.0
// ScribeSession：Agent-C 会话与合并。只依赖 ScribeCore 的协议。
import PackageDescription

let package = Package(
    name: "ScribeSession",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScribeSession", targets: ["ScribeSession"])
    ],
    dependencies: [
        .package(path: "../ScribeCore"),
    ],
    targets: [
        .target(
            name: "ScribeSession",
            dependencies: [
                .product(name: "ScribeCore", package: "ScribeCore"),
            ]
        ),
        .testTarget(
            name: "ScribeSessionTests",
            dependencies: [
                "ScribeSession",
                .product(name: "ScribeCoreTesting", package: "ScribeCore"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
