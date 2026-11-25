import XCTest
@testable import ScribeAI

final class CleaningSafetyGuardTests: XCTestCase {
    private var config = CleaningConfiguration(
        isEnabled: true,
        mode: .ruleBased,
        maxEditDistanceRatio: 0.3,
        minLengthRatio: 0.3,
        maxLengthRatio: 1.5
    )

    // MARK: - 正常通过测试

    func testNormalPassWithinEditDistance() {
        let original = "今天我们团队要同步一下研发进度"
        let cleaned = "今天我们团队要同步一下研发进度。"
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: cleaned, configuration: config)

        XCTAssertFalse(eval.isFallback)
        XCTAssertNil(eval.reason)
        XCTAssertEqual(eval.text, cleaned)
        XCTAssertLessThanOrEqual(eval.editDistanceRatio, 0.3)
    }

    // MARK: - 编辑距离超限回退

    func testEditDistanceExceededFallback() {
        let original = "今天我们开会讨论一下新产品的发布计划与人员调度"
        let heavilyAltered = "今天开会搞发布和调度" // 大量文字被删改
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: heavilyAltered, configuration: config)

        XCTAssertTrue(eval.isFallback)
        XCTAssertEqual(eval.reason, .editDistanceExceeded)
        XCTAssertEqual(eval.text, original)
        XCTAssertGreaterThan(eval.editDistanceRatio, 0.3)
    }

    // MARK: - 数字一致性回退测试

    func testNumbersMismatchWhenModified() {
        let original = "这个项目需要3到5天，预算大概是100万元"
        let modified = "这个项目需要3到5天，预算大概是10万元。" // 100 变成 10
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: modified, configuration: config)

        XCTAssertTrue(eval.isFallback)
        XCTAssertEqual(eval.reason, .numbersMismatch)
        XCTAssertEqual(eval.text, original)
    }

    func testNumbersMismatchWhenDeleted() {
        let original = "这个功能预计在2026年上线并覆盖80%用户"
        let deleted = "这个功能预计在明年上线并覆盖全部用户。" // 数字被抹除
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: deleted, configuration: config)

        XCTAssertTrue(eval.isFallback)
        XCTAssertEqual(eval.reason, .numbersMismatch)
        XCTAssertEqual(eval.text, original)
    }

    func testNumbersMismatchWhenHallucinated() {
        let original = "我们决定在下周按计划上线"
        let hallucinated = "我们决定在下周3按计划上线。" // 幻觉插入了数字 3
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: hallucinated, configuration: config)

        XCTAssertTrue(eval.isFallback)
        XCTAssertEqual(eval.reason, .numbersMismatch)
        XCTAssertEqual(eval.text, original)
    }

    func testNumbersMatchFloatAndInt() {
        let original = "算法模型推理延迟在15.5毫秒左右，准确率为98.5%"
        let cleaned = "算法模型推理延迟在15.5毫秒左右，准确率为98.5%。"
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: cleaned, configuration: config)

        XCTAssertFalse(eval.isFallback)
        XCTAssertNil(eval.reason)
        XCTAssertEqual(eval.text, cleaned)
    }

    // MARK: - 英文一致性回退测试

    func testEnglishMismatchWhenReplaced() {
        let original = "建议用Swift重写底层核心模块并提交PR"
        let replaced = "建议用Rust重写底层核心模块并提交PR。" // Swift 替换为 Rust
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: replaced, configuration: config)

        XCTAssertTrue(eval.isFallback)
        XCTAssertEqual(eval.reason, .englishMismatch)
        XCTAssertEqual(eval.text, original)
    }

    func testEnglishMismatchWhenDeleted() {
        let original = "目前我们支持Mac和iOS双端音频采集"
        let deleted = "目前我们支持双端音频采集。" // Mac 和 iOS 被删
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: deleted, configuration: config)

        XCTAssertTrue(eval.isFallback)
        XCTAssertEqual(eval.reason, .englishMismatch)
        XCTAssertEqual(eval.text, original)
    }

    func testEnglishMatchesCaseInsensitively() {
        let original = "iphone 16上的metal渲染性能优秀"
        let cleaned = "iPhone 16上的Metal渲染性能优秀。" // 大小写被规范化
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: cleaned, configuration: config)

        XCTAssertFalse(eval.isFallback)
        XCTAssertNil(eval.reason)
        XCTAssertEqual(eval.text, cleaned)
    }

    // MARK: - 长度异常回退测试

    func testAbnormalLengthWhenEmpty() {
        let original = "这是一句正常的发言"
        let cleaned = "   "
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: cleaned, configuration: config)

        XCTAssertTrue(eval.isFallback)
        XCTAssertEqual(eval.reason, .abnormalLength)
        XCTAssertEqual(eval.text, original)
    }

    func testAbnormalLengthWhenTooShort() {
        let original = "今天下午三点在二楼大会议室召开全员年度战略规划复盘会议" // 26 字
        let cleaned = "开会。" // 3 字，3 / 26 = 0.11 < 0.3
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: cleaned, configuration: config)

        XCTAssertTrue(eval.isFallback)
        XCTAssertEqual(eval.reason, .abnormalLength)
        XCTAssertEqual(eval.text, original)
    }

    func testAbnormalLengthWhenTooLong() {
        let original = "好的" // 2 字
        let cleaned = "好的，我非常赞同这个观点，我们接下来就按照这个方案去推进落地。" // 31 字，31 / 2 = 15.5 > 1.5
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: cleaned, configuration: config)

        XCTAssertTrue(eval.isFallback)
        XCTAssertEqual(eval.reason, .abnormalLength)
        XCTAssertEqual(eval.text, original)
    }

    func testBothEmptyReturnsCleaned() {
        let original = "   "
        let cleaned = ""
        let eval = CleaningSafetyGuard.evaluate(originalText: original, cleanedText: cleaned, configuration: config)

        XCTAssertFalse(eval.isFallback)
        XCTAssertNil(eval.reason)
    }
}
