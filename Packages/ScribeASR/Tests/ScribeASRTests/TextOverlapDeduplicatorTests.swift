import ScribeCore
import XCTest
@testable import ScribeASR

final class TextOverlapDeduplicatorTests: XCTestCase {
    func testExactOverlapCrossWindowDeduplicated() {
        let deduplicator = TextOverlapDeduplicator()

        // 窗口 1 输出
        let seg1 = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.0,
            end: 4.8,
            text: "今天我们要讨论关于人工智能在",
            isFinal: true
        )
        let out1 = deduplicator.deduplicate(segments: [seg1])
        XCTAssertEqual(out1.count, 1)
        XCTAssertEqual(out1[0].text, "今天我们要讨论关于人工智能在")
        XCTAssertEqual(out1[0].end, 4.8)

        // 窗口 2 重叠识别出前缀 "关于人工智能在"
        let seg2 = Segment(
            id: UUID(),
            speaker: .remote,
            start: 4.0,
            end: 8.5,
            text: "关于人工智能在医疗领域的最新应用进展",
            isFinal: true
        )
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].text, "医疗领域的最新应用进展")
        // start 调整为不早于上一窗口的 end
        XCTAssertGreaterThanOrEqual(out2[0].start, 4.8)
        XCTAssertEqual(out2[0].end, 8.5)
    }

    func testPunctuationIgnoredDuringMatching() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(
            id: UUID(),
            speaker: .me,
            start: 0.0,
            end: 3.0,
            text: "欢迎使用语音转文字应用！",
            isFinal: true
        )
        let out1 = deduplicator.deduplicate(segments: [seg1])
        XCTAssertEqual(out1[0].text, "欢迎使用语音转文字应用！")

        let seg2 = Segment(
            id: UUID(),
            speaker: .me,
            start: 2.0,
            end: 5.5,
            text: "，语音转文字应用，非常方便可靠。",
            isFinal: true
        )
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].text, "非常方便可靠。")
    }

    func testTraditionalAndSimplifiedCrossWindowDeduplicated() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.0,
            end: 4.0,
            text: "今天我们要探讨",
            isFinal: true
        )
        _ = deduplicator.deduplicate(segments: [seg1])

        // 窗口 2 返回繁体 "我们要探討"
        let seg2 = Segment(
            id: UUID(),
            speaker: .remote,
            start: 2.5,
            end: 6.0,
            text: "我们要探討的是人工智能",
            isFinal: true
        )
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].text, "的是人工智能")
    }

    func testSegmentCompletelyInsideLastEndDiscarded() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(id: UUID(), speaker: .remote, start: 0.0, end: 5.0, text: "全句第一段", isFinal: true)
        _ = deduplicator.deduplicate(segments: [seg1])

        // 落在 5.0 之前的重复片段丢弃
        let seg2 = Segment(id: UUID(), speaker: .remote, start: 4.0, end: 4.9, text: "第一段", isFinal: true)
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertTrue(out2.isEmpty)
    }

    func testFullDuplicateSegmentDiscarded() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(id: UUID(), speaker: .remote, start: 0.0, end: 3.0, text: "大家下午好", isFinal: true)
        _ = deduplicator.deduplicate(segments: [seg1])

        // 时间略微超出但文字全部匹配
        let seg2 = Segment(id: UUID(), speaker: .remote, start: 2.0, end: 3.2, text: "大家下午好", isFinal: true)
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertTrue(out2.isEmpty)
    }

    func testMonotonicTimestamps() {
        let deduplicator = TextOverlapDeduplicator()

        let s1 = Segment(id: UUID(), speaker: .me, start: 1.0, end: 3.0, text: "一二三", isFinal: true)
        let s2 = Segment(id: UUID(), speaker: .me, start: 2.5, end: 4.5, text: "四五六", isFinal: true)
        let s3 = Segment(id: UUID(), speaker: .me, start: 4.2, end: 6.0, text: "七八九", isFinal: true)

        let out = deduplicator.deduplicate(segments: [s1, s2, s3])
        XCTAssertEqual(out.count, 3)

        for i in 1..<out.count {
            XCTAssertGreaterThanOrEqual(out[i].start, out[i-1].start)
            XCTAssertGreaterThanOrEqual(out[i].start, out[i-1].end)
            XCTAssertGreaterThanOrEqual(out[i].end, out[i].start)
        }
    }
}
