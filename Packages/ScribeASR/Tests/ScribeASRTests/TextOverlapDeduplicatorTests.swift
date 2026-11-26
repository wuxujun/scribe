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

    // MARK: - 模糊重叠对齐专项测试

    /// 末字截断错识：前一窗口末尾「去」为被截断词的错识，下一窗口「我们主相确认」仅裁掉「我们主相」保留「确认」。
    func testFuzzyOverlap_TruncatedTrailingChar() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(id: UUID(), speaker: .remote, start: 7.44, end: 9.04, text: "然后我们主相去", isFinal: true)
        let out1 = deduplicator.deduplicate(segments: [seg1])
        XCTAssertEqual(out1.map(\.text), ["然后我们主相去"])

        let seg2 = Segment(id: UUID(), speaker: .remote, start: 8.00, end: 9.40, text: "我们主相确认", isFinal: true)
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].text, "确认", "应精准裁掉重叠的「我们主相」且不误吞「确」")
    }

    /// 同音字替换：重叠区存在 1 处同音字替换（「享」→「相」），模糊对齐应正常去重。
    func testFuzzyOverlap_HomophoneSubstitution() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(id: UUID(), speaker: .remote, start: 0.0, end: 4.0, text: "看一下共享文档里的数据", isFinal: true)
        _ = deduplicator.deduplicate(segments: [seg1])

        let seg2 = Segment(id: UUID(), speaker: .remote, start: 3.0, end: 6.0, text: "共相文档里的数据分析", isFinal: true)
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].text, "分析")
    }

    /// 重叠区多一个字：新窗口重叠前缀多出 1 个虚词「的」，模糊对齐应正常裁剪。
    func testFuzzyOverlap_ExtraCharacterInCandidate() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(id: UUID(), speaker: .remote, start: 0.0, end: 4.0, text: "看一下共享文档数据", isFinal: true)
        _ = deduplicator.deduplicate(segments: [seg1])

        let seg2 = Segment(id: UUID(), speaker: .remote, start: 3.0, end: 6.0, text: "共享的文档数据分析", isFinal: true)
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].text, "分析")
    }

    /// 重叠区少一个字：新窗口重叠前缀漏掉 1 个字「里」，模糊对齐应正常裁剪。
    func testFuzzyOverlap_MissingCharacterInCandidate() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(id: UUID(), speaker: .remote, start: 0.0, end: 4.0, text: "看一下共享文档里的数据", isFinal: true)
        _ = deduplicator.deduplicate(segments: [seg1])

        let seg2 = Segment(id: UUID(), speaker: .remote, start: 3.0, end: 6.0, text: "共享文档的数据分析", isFinal: true)
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].text, "分析")
    }

    /// 不误删：相邻窗口内容完全不同（无重叠）时不得裁剪任何字符。
    func testFuzzyOverlap_NoOverlapNotTrimmed() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(id: UUID(), speaker: .me, start: 0.0, end: 4.0, text: "今天会议讨论第三季度的预算安排", isFinal: true)
        _ = deduplicator.deduplicate(segments: [seg1])

        let seg2 = Segment(id: UUID(), speaker: .me, start: 4.0, end: 8.0, text: "明天上午确认项目整体交付时间", isFinal: true)
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].text, "明天上午确认项目整体交付时间")
    }

    /// 对齐长度 < 2 个字时不裁剪，防止偶发单字重合导致误删。
    func testFuzzyOverlap_ShortOverlapBelowMinLengthNotTrimmed() {
        let deduplicator = TextOverlapDeduplicator()

        let seg1 = Segment(id: UUID(), speaker: .me, start: 0.0, end: 4.0, text: "讨论这个方案的", isFinal: true)
        _ = deduplicator.deduplicate(segments: [seg1])

        let seg2 = Segment(id: UUID(), speaker: .me, start: 4.0, end: 7.0, text: "的具体细节明天再说", isFinal: true)
        let out2 = deduplicator.deduplicate(segments: [seg2])
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].text, "的具体细节明天再说")
    }

    /// 可配置阈值验证：关闭模糊容忍（maxEditDistanceRatio = 0.0）时同音字替换不裁剪，0.25 时正常裁剪。
    func testFuzzyOverlap_ConfigurableEditDistanceRatio() {
        let strictDedup = TextOverlapDeduplicator(maxEditDistanceRatio: 0.0)
        let seg1 = Segment(id: UUID(), speaker: .remote, start: 0.0, end: 4.0, text: "看一下共享文档里的数据", isFinal: true)
        let seg2 = Segment(id: UUID(), speaker: .remote, start: 3.0, end: 6.0, text: "共相文档里的数据分析", isFinal: true)

        _ = strictDedup.deduplicate(segments: [seg1])
        let strictOut = strictDedup.deduplicate(segments: [seg2])
        XCTAssertEqual(strictOut[0].text, "共相文档里的数据分析")

        let fuzzyDedup = TextOverlapDeduplicator(maxEditDistanceRatio: 0.25)
        _ = fuzzyDedup.deduplicate(segments: [seg1])
        let fuzzyOut = fuzzyDedup.deduplicate(segments: [seg2])
        XCTAssertEqual(fuzzyOut[0].text, "分析")
    }
}
