import XCTest
import ScribeCore
@testable import ScribeStorage

final class SubtitleSplitterTests: XCTestCase {
    func testShortSentenceNotSplit() {
        let segment = Segment(
            id: UUID(),
            speaker: .me,
            start: 1.0,
            end: 4.0,
            text: "短句子不拆分",
            isFinal: true
        )
        let result = SubtitleSplitter.splitSegment(segment, maxCharactersPerLine: 20, maxSubtitleDuration: 7.0)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].text, "短句子不拆分")
        XCTAssertEqual(result[0].start, 1.0)
        XCTAssertEqual(result[0].end, 4.0)
    }

    func testLongSentenceSplitByPunctuationPriority() {
        // 总长 38 字，包含逗号与句号
        let text = "今天天气真好，我们一起去公园散步吧。那里有很多漂亮的花草树木，还有鸽子。"
        let segment = Segment(
            id: UUID(),
            speaker: .me,
            start: 0.0,
            end: 10.0,
            text: text,
            isFinal: true
        )
        let result = SubtitleSplitter.splitSegment(segment, maxCharactersPerLine: 20, maxSubtitleDuration: 7.0)
        XCTAssertGreaterThan(result.count, 1)

        // 验证每一段字数 <= 20
        for s in result {
            XCTAssertLessThanOrEqual(s.text.count, 20, "拆分后片段字数超出限制：\(s.text)")
        }

        // 验证时间连续且完整
        XCTAssertEqual(result.first?.start, 0.0)
        XCTAssertEqual(result.last?.end, 10.0)
        for i in 0..<(result.count - 1) {
            XCTAssertEqual(result[i].end, result[i + 1].start, accuracy: 0.001)
        }
    }

    func testNoPunctuationSplitAtCharacterLimit() {
        // 无标点长句，长度 45
        let text = "这是一段完全没有任何标点符号的长句子用来测试在没有标点符号的情况下按固定字数强制拆分是否正常工作"
        let segment = Segment(
            id: UUID(),
            speaker: .remote,
            start: 5.0,
            end: 20.0,
            text: text,
            isFinal: true
        )
        let result = SubtitleSplitter.splitSegment(segment, maxCharactersPerLine: 20, maxSubtitleDuration: 10.0)

        // 验证所有切片 <= 20 字符
        for s in result {
            XCTAssertLessThanOrEqual(s.text.count, 20)
        }

        // 拼接后的字符总数应与原文本字符一致
        let concatenated = result.map { $0.text }.joined()
        XCTAssertEqual(concatenated, text)

        // 验证时间单调连续
        XCTAssertEqual(result.first?.start, 5.0)
        XCTAssertEqual(result.last?.end, 20.0)
        for i in 0..<(result.count - 1) {
            XCTAssertEqual(result[i].end, result[i + 1].start, accuracy: 0.001)
        }
    }

    func testChineseAndEnglishMixedSplitting() {
        // 中英混排，带英文单词与标点
        let text = "欢迎使用 Scribe 语音识别系统，体验极速转写功能，轻松管理您的会议纪要。"
        let segment = Segment(
            id: UUID(),
            speaker: .me,
            start: 0.0,
            end: 8.0,
            text: text,
            isFinal: true
        )
        let result = SubtitleSplitter.splitSegment(segment, maxCharactersPerLine: 20, maxSubtitleDuration: 7.0)

        XCTAssertGreaterThan(result.count, 1)
        for s in result {
            XCTAssertLessThanOrEqual(s.text.count, 20, "中英混合片段过长：\(s.text)")
        }

        // 英文单词 Scribe 不应该被斩断在中间
        let hasBrokenWord = result.contains { $0.text.hasPrefix("cribe") || $0.text.hasSuffix("Scri") }
        XCTAssertFalse(hasBrokenWord, "英文单词 Scribe 不得在中间被斩断")
    }

    func testDurationExceededTriggersSplitEvenIfShortLength() {
        // 长度仅 10 字，但时长长达 14 秒（超过 7 秒限制）
        let text = "一句简短的话但说得很慢"
        let segment = Segment(
            id: UUID(),
            speaker: .me,
            start: 0.0,
            end: 14.0,
            text: text,
            isFinal: true
        )
        let result = SubtitleSplitter.splitSegment(segment, maxCharactersPerLine: 20, maxSubtitleDuration: 7.0)

        // 应当根据时长比例拆分
        XCTAssertGreaterThanOrEqual(result.count, 2)
        for s in result {
            let dur = s.end - s.start
            XCTAssertLessThanOrEqual(dur, 7.5, "拆分后片段时长超出容差：\(dur)s")
        }
    }

    func testTimeAllocationProportionalToCharacterCount() {
        // 构造明确按字数分配时间的片段
        let text = "前半部分十个字符。后半部分只有六字"
        // 前部分 "前半部分十个字符。" 9 字，后部分 "后半部分只有六字" 8 字
        let segment = Segment(
            id: UUID(),
            speaker: .me,
            start: 10.0,
            end: 27.0, // 17 秒
            text: text,
            isFinal: true
        )
        let result = SubtitleSplitter.splitSegment(segment, maxCharactersPerLine: 10, maxSubtitleDuration: 10.0)
        XCTAssertEqual(result.count, 2)

        let totalChars = result[0].text.count + result[1].text.count
        let expectedDur1 = 17.0 * (Double(result[0].text.count) / Double(totalChars))
        let actualDur1 = result[0].end - result[0].start
        XCTAssertEqual(actualDur1, expectedDur1, accuracy: 0.01)
    }

    func testEmptySegment() {
        let segment = Segment(
            id: UUID(),
            speaker: .me,
            start: 0.0,
            end: 1.0,
            text: "   ",
            isFinal: true
        )
        let result = SubtitleSplitter.splitSegment(segment, maxCharactersPerLine: 20, maxSubtitleDuration: 7.0)
        XCTAssertTrue(result.isEmpty)
    }
}
