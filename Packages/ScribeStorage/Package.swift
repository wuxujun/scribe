// swift-tools-version: 6.0
// ScribeStorage：Agent-D SQLite 与导出。只依赖 ScribeCore 的协议，以及 AGENTS.md 白名单中的第三方库。
import PackageDescription

let package = Package(
    name: "ScribeStorage",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScribeStorage", targets: ["ScribeStorage"])
    ],
    dependencies: [
        .package(path: "../ScribeCore"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.10.0"),
    ],
    targets: [
        .target(
            name: "ScribeStorage",
            dependencies: [
                .product(name: "ScribeCore", package: "ScribeCore"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "ScribeStorageTests",
            dependencies: [
                "ScribeStorage",
                .product(name: "ScribeCoreTesting", package: "ScribeCore"),
            ],
            resources: [
                .process("Resources")
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
