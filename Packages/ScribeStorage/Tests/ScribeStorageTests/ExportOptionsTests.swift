import XCTest
import ScribeCore
@testable import ScribeStorage

final class ExportOptionsTests: XCTestCase {
    private var sampleSession: SessionRecord {
        SessionRecord(
            id: UUID(uuidString: "12345678-1234-1234-1234-123456789abc")!,
            title: "功能测试会话",
            startedAt: Date(timeIntervalSince1970: 1732521600), // 2024-11-25 08:00:00 UTC
            endedAt: Date(timeIntervalSince1970: 1732522200),
            engine: .whisper
        )
    }

    func testNonFinalSegmentsFilteredOut() {
        let segments = [
            Segment(id: UUID(), speaker: .me, start: 1.0, end: 3.0, text: "最终结果", isFinal: true),
            Segment(id: UUID(), speaker: .me, start: 3.1, end: 4.0, text: "草稿忽略", isFinal: false),
            Segment(id: UUID(), speaker: .remote, start: 4.5, end: 6.0, text: "第二条最终结果", isFinal: true),
        ]

        let txtData = export(session: sampleSession, segments: segments, format: .txt)
        let txt = String(data: txtData, encoding: .utf8)!
        XCTAssertTrue(txt.contains("最终结果"))
        XCTAssertTrue(txt.contains("第二条最终结果"))
        XCTAssertFalse(txt.contains("草稿忽略"), "非 final 片段不应被导出")

        let jsonData = export(session: sampleSession, segments: segments, format: .json)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let jsonPayload = try! decoder.decode(ExportSessionPayload.self, from: jsonData)
        XCTAssertEqual(jsonPayload.segments.count, 2)
        XCTAssertTrue(jsonPayload.segments.allSatisfy { $0.isFinal })
    }

    func testSpeakerDisplayAndCustomLabels() {
        let segments = [
            Segment(id: UUID(), speaker: .me, start: 1.0, end: 3.0, text: "我发言", isFinal: true),
            Segment(id: UUID(), speaker: .remote, start: 4.0, end: 6.0, text: "对方发言", isFinal: true),
        ]

        // 默认文案
        let defaultData = export(session: sampleSession, segments: segments, format: .txt)
        let defaultTxt = String(data: defaultData, encoding: .utf8)!
        XCTAssertTrue(defaultTxt.contains("我: 我发言"))
        XCTAssertTrue(defaultTxt.contains("对方: 对方发言"))

        // 自定义文案
        var customOptions = ExportOptions()
        customOptions.meSpeakerLabel = "发言人甲"
        customOptions.remoteSpeakerLabel = "发言人乙"
        let customData = export(session: sampleSession, segments: segments, format: .txt, options: customOptions)
        let customTxt = String(data: customData, encoding: .utf8)!
        XCTAssertTrue(customTxt.contains("发言人甲: 我发言"))
        XCTAssertTrue(customTxt.contains("发言人乙: 对方发言"))

        // 隐藏说话人
        var hideSpeakerOptions = ExportOptions()
        hideSpeakerOptions.showSpeaker = false
        let hideSpeakerData = export(session: sampleSession, segments: segments, format: .txt, options: hideSpeakerOptions)
        let hideSpeakerTxt = String(data: hideSpeakerData, encoding: .utf8)!
        XCTAssertFalse(hideSpeakerTxt.contains("我:"))
        XCTAssertFalse(hideSpeakerTxt.contains("对方:"))
        XCTAssertTrue(hideSpeakerTxt.contains("[00:00:01] 我发言"))
    }

    func testTimestampToggle() {
        let segments = [
            Segment(id: UUID(), speaker: .me, start: 1.0, end: 3.0, text: "无时间戳测试", isFinal: true),
        ]

        var options = ExportOptions()
        options.showTimestamp = false
        options.showSpeaker = true

        let txtData = export(session: sampleSession, segments: segments, format: .txt, options: options)
        let txt = String(data: txtData, encoding: .utf8)!
        XCTAssertTrue(txt.contains("我: 无时间戳测试"))
        XCTAssertFalse(txt.contains("[00:00:01]"))

        let mdData = export(session: sampleSession, segments: segments, format: .markdown, options: options)
        let md = String(data: mdData, encoding: .utf8)!
        XCTAssertTrue(md.contains("**我**：无时间戳测试"))
        XCTAssertFalse(md.contains("[00:00:01]"))
    }

    func testMergeAdjacentSpeakerSegments() {
        let segments = [
            Segment(id: UUID(), speaker: .me, start: 1.0, end: 3.0, text: "第一句", isFinal: true, confidence: 0.8),
            Segment(id: UUID(), speaker: .me, start: 3.5, end: 5.0, text: "第二句", isFinal: true, confidence: 0.9),
            Segment(id: UUID(), speaker: .remote, start: 6.0, end: 8.0, text: "对方插话", isFinal: true, confidence: 0.95),
            Segment(id: UUID(), speaker: .remote, start: 8.2, end: 10.0, text: "对方第二句", isFinal: true, confidence: 0.85),
            Segment(id: UUID(), speaker: .me, start: 11.0, end: 13.0, text: "Hello", isFinal: true),
            Segment(id: UUID(), speaker: .me, start: 13.5, end: 15.0, text: "World", isFinal: true),
        ]

        // 不合并
        var optionsNoMerge = ExportOptions()
        optionsNoMerge.mergeAdjacentSpeakerSegments = false
        let dataNoMerge = export(session: sampleSession, segments: segments, format: .txt, options: optionsNoMerge)
        let linesNoMerge = String(data: dataNoMerge, encoding: .utf8)!.components(separatedBy: "\n").filter { $0.hasPrefix("[") }
        XCTAssertEqual(linesNoMerge.count, 6)

        // 合并
        var optionsMerge = ExportOptions()
        optionsMerge.mergeAdjacentSpeakerSegments = true
        let dataMerge = export(session: sampleSession, segments: segments, format: .txt, options: optionsMerge)
        let linesMerge = String(data: dataMerge, encoding: .utf8)!.components(separatedBy: "\n").filter { $0.hasPrefix("[") }
        XCTAssertEqual(linesMerge.count, 3)

        // 验证合并后的内容与英文单词间空格
        XCTAssertTrue(linesMerge[0].contains("第一句第二句"))
        XCTAssertTrue(linesMerge[1].contains("对方插话对方第二句"))
        XCTAssertTrue(linesMerge[2].contains("Hello World"), "相邻英文单词合并应自动添加空格")

        // 验证 JSON 中的合并结果
        let jsonData = export(session: sampleSession, segments: segments, format: .json, options: optionsMerge)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try! decoder.decode(ExportSessionPayload.self, from: jsonData)
        XCTAssertEqual(payload.segments.count, 3)
        XCTAssertEqual(payload.segments[0].start, 1.0)
        XCTAssertEqual(payload.segments[0].end, 5.0)
        XCTAssertEqual(payload.segments[0].confidence!, 0.85, accuracy: 0.001)
    }

    func testMarkdownStylesAndSpecialCharactersEscaping() {
        let specialSession = SessionRecord(
            title: "特殊字符 *Title* [Link] <Tag>",
            startedAt: Date(timeIntervalSince1970: 1732521600),
            engine: .whisper
        )
        let segments = [
            Segment(id: UUID(), speaker: .me, start: 1.0, end: 3.0, text: "测试 *星号* 与 _下划线_ 以及 `代码` 和 [链接](url)", isFinal: true),
        ]

        var options = ExportOptions()
        options.timeZone = TimeZone(secondsFromGMT: 0)!
        options.markdownStyle = .list

        let mdData = export(session: specialSession, segments: segments, format: .markdown, options: options)
        let md = String(data: mdData, encoding: .utf8)!

        // 验证标题与正文特殊字符被正确转义
        XCTAssertTrue(md.contains("# 特殊字符 \\*Title\\* \\[Link\\] \\<Tag\\>"))
        XCTAssertTrue(md.contains("\\*星号\\*"))
        XCTAssertTrue(md.contains("\\_下划线\\_"))
        XCTAssertTrue(md.contains("\\`代码\\`"))
        XCTAssertTrue(md.contains("\\[链接\\]"))
        XCTAssertTrue(md.contains("- **[00:00:01] 我**："))
    }

    func testEmptySessionExportsMinimalValidContents() {
        let emptySession = SessionRecord(
            id: UUID(),
            title: "空会话",
            startedAt: Date(timeIntervalSince1970: 1732521600),
            endedAt: Date(timeIntervalSince1970: 1732521600),
            engine: .appleSpeech
        )
        let emptySegments: [Segment] = []

        // TXT: 包含标题和时长，无正文
        let txtData = export(session: emptySession, segments: emptySegments, format: .txt)
        let txt = String(data: txtData, encoding: .utf8)!
        XCTAssertTrue(txt.contains("标题：空会话"))
        XCTAssertTrue(txt.contains("时长：00:00:00"))
        XCTAssertFalse(txt.contains("["))

        // Markdown: 包含 H1 标题和开始时间/时长
        let mdData = export(session: emptySession, segments: emptySegments, format: .markdown)
        let md = String(data: mdData, encoding: .utf8)!
        XCTAssertTrue(md.hasPrefix("# 空会话\n\n"))
        XCTAssertTrue(md.contains("- **时长**：00:00:00"))

        // SRT: 0 字节合法空字幕
        let srtData = export(session: emptySession, segments: emptySegments, format: .srt)
        XCTAssertEqual(srtData.count, 0)

        // VTT: 仅含 WEBVTT 头
        let vttData = export(session: emptySession, segments: emptySegments, format: .vtt)
        let vtt = String(data: vttData, encoding: .utf8)!
        XCTAssertEqual(vtt, "WEBVTT\n")

        // JSON: 合法 JSON，segments 为 []
        let jsonData = export(session: emptySession, segments: emptySegments, format: .json)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try! decoder.decode(ExportSessionPayload.self, from: jsonData)
        XCTAssertEqual(payload.session.title, "空会话")
        XCTAssertTrue(payload.segments.isEmpty)
        XCTAssertEqual(payload.schemaVersion, 1)
    }
}
