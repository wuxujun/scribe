import XCTest
import ScribeAI
import ScribeASR
import ScribeCapture
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import ScribeStorage

/// 验证 6 个模块可以同时被链接，且没有循环依赖导致的解析失败。
final class WorkspaceLinkTests: XCTestCase {
    func testAllModulesLink() {
        XCTAssertEqual(Speaker.me.rawValue, "me")
        XCTAssertEqual(MockTranscriber().state, .idle)
        XCTAssertEqual(
            [ScribeCaptureModule.name, ScribeASRModule.name, ScribeSessionModule.name,
             ScribeStorageModule.name, ScribeAIModule.name],
            ["ScribeCapture", "ScribeASR", "ScribeSession", "ScribeStorage", "ScribeAI"]
        )
    }
}
