import XCTest
import ScribeCore
@testable import ScribeAI

final class TranscriptFormatterTests: XCTestCase {
    func testTimestampFormatting() {
        XCTAssertEqual(TranscriptFormatter.formatTimestamp(0), "[00:00:00]")
        XCTAssertEqual(TranscriptFormatter.formatTimestamp(59), "[00:00:59]")
        XCTAssertEqual(TranscriptFormatter.formatTimestamp(750), "[00:12:30]")
        XCTAssertEqual(TranscriptFormatter.formatTimestamp(3661), "[01:01:01]")
        XCTAssertEqual(TranscriptFormatter.formatTimestamp(7200), "[02:00:00]")
        XCTAssertEqual(TranscriptFormatter.formatTimestamp(-10), "[00:00:00]")
    }

    func testSpeakerLabels() {
        XCTAssertEqual(TranscriptFormatter.speakerLabel(.me), "我")
        XCTAssertEqual(TranscriptFormatter.speakerLabel(.remote), "对方")
    }

    func testFormatSegmentsFiltersNonFinalAndSorts() {
        let seg1 = Segment(speaker: .remote, start: 10.0, end: 12.0, text: "草稿片段", isFinal: false)
        let seg2 = Segment(speaker: .me, start: 20.0, end: 25.0, text: "第二句话", isFinal: true)
        let seg3 = Segment(speaker: .remote, start: 5.0, end: 8.0, text: "第一句话", isFinal: true)

        let formatted = TranscriptFormatter.format(segments: [seg1, seg2, seg3])
        let lines = formatted.components(separatedBy: "\n")

        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], "[00:00:05] 对方: 第一句话")
        XCTAssertEqual(lines[1], "[00:00:20] 我: 第二句话")
    }

    func testFormatSegmentWithID() {
        let id = UUID()
        let seg = Segment(id: id, speaker: .remote, start: 750.0, end: 755.0, text: "测试消息", isFinal: true)
        let formatted = TranscriptFormatter.formatSegmentWithID(seg)
        XCTAssertEqual(formatted, "[00:12:30] [id:\(id.uuidString)] 对方: 测试消息")
    }

    func testTokenEstimation() {
        XCTAssertEqual(TranscriptFormatter.estimateTokens(in: ""), 0)

        // 纯中文：10个汉字 -> 10 * 1.2 = 12 tokens
        let chinese = "今天天气非常晴朗适合开会"
        let tokensChinese = TranscriptFormatter.estimateTokens(in: chinese)
        XCTAssertGreaterThanOrEqual(tokensChinese, 10)
        XCTAssertLessThanOrEqual(tokensChinese, 20)

        // 纯英文
        let english = "Hello world this is a test"
        let tokensEnglish = TranscriptFormatter.estimateTokens(in: english)
        XCTAssertGreaterThan(tokensEnglish, 0)
        XCTAssertLessThanOrEqual(tokensEnglish, 20)

        // 空白与标点
        let mixed = "[00:12:30] 对方: 大家好，我们开始本次会议。"
        let mixedTokens = TranscriptFormatter.estimateTokens(in: mixed)
        XCTAssertGreaterThan(mixedTokens, 15)
    }
}
