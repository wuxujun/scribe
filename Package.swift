// swift-tools-version: 6.0
// Scribe workspace 根包（Agent-0 维护）。
// 作用：聚合 Packages/ 下 6 个本地包，并用 ScribeWorkspaceTests 验证整个依赖图可编译、可链接。
// 各包自己的单元测试请在对应包目录内执行 `swift test`（见 Docs/ARCHITECTURE.md 与 CI）。
import PackageDescription

let package = Package(
    name: "Scribe",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "Packages/ScribeCore"),
        .package(path: "Packages/ScribeCapture"),
        .package(path: "Packages/ScribeASR"),
        .package(path: "Packages/ScribeSession"),
        .package(path: "Packages/ScribeStorage"),
        .package(path: "Packages/ScribeAI"),
    ],
    targets: [
        .testTarget(
            name: "ScribeWorkspaceTests",
            dependencies: [
                .product(name: "ScribeCore", package: "ScribeCore"),
                .product(name: "ScribeCoreTesting", package: "ScribeCore"),
                .product(name: "ScribeCapture", package: "ScribeCapture"),
                .product(name: "ScribeASR", package: "ScribeASR"),
                .product(name: "ScribeSession", package: "ScribeSession"),
                .product(name: "ScribeStorage", package: "ScribeStorage"),
                .product(name: "ScribeAI", package: "ScribeAI"),
            ],
            path: "Tests/ScribeWorkspaceTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
