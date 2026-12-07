// swift-tools-version: 6.0
// ScribeCapture：Agent-A 采集。只依赖 ScribeCore 的协议。
import PackageDescription

let package = Package(
    name: "ScribeCapture",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScribeCapture", targets: ["ScribeCapture"]),
        .executable(name: "CaptureDemo", targets: ["CaptureDemo"])
    ],
    dependencies: [
        .package(path: "../ScribeCore"),
    ],
    targets: [
        .target(
            name: "ScribeCapture",
            dependencies: [
                .product(name: "ScribeCore", package: "ScribeCore"),
            ]
        ),
        // 0-2 验收用命令行 demo：`swift run CaptureDemo [秒数]`，默认 10 秒。
        .executableTarget(
            name: "CaptureDemo",
            dependencies: [
                "ScribeCapture",
                .product(name: "ScribeCore", package: "ScribeCore"),
            ]
        ),
        .testTarget(
            name: "ScribeCaptureTests",
            dependencies: [
                "ScribeCapture",
                .product(name: "ScribeCoreTesting", package: "ScribeCore"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
