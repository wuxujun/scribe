import XCTest
import ScribeCore
@testable import ScribeStorage

final class ExportSnapshotTests: XCTestCase {
    static let fixtureSession = SessionRecord(
        id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        title: "Scribe 架构设计评审会议",
        startedAt: Date(timeIntervalSince1970: 1732521600), // 2024-11-25 08:00:00 UTC = 2024-11-25 16:00:00 GMT+8
        endedAt: Date(timeIntervalSince1970: 1732522200),   // 2024-11-25 08:10:00 UTC (10 mins)
        engine: .whisper,
        audioPath: "/path/to/meeting.m4a",
        summary: "讨论了 Scribe 整体架构设计及导出功能需求。"
    )

    static let fixtureSegments: [Segment] = [
        Segment(
            id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            speaker: .me,
            start: 1.5,
            end: 4.8,
            text: "大家好，今天我们来评审 Scribe 的导出模块设计。",
            isFinal: true,
            confidence: 0.95
        ),
        Segment(
            id: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!,
            speaker: .me,
            start: 5.0,
            end: 6.0,
            text: "这是一条草稿不会被导出",
            isFinal: false,
            confidence: 0.5
        ),
        Segment(
            id: UUID(uuidString: "22222222-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            speaker: .remote,
            start: 5.2,
            end: 9.0,
            text: "收到，导出支持 TXT、Markdown、SRT、VTT 和 JSON 五种格式。",
            isFinal: true,
            confidence: 0.98
        ),
        Segment(
            id: UUID(uuidString: "33333333-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            speaker: .me,
            start: 10.0,
            end: 14.5,
            text: "没错，字幕需要支持按标点拆行，时间按字数分配。",
            isFinal: true,
            confidence: 0.92
        ),
    ]

    static let fixtureOptions: ExportOptions = {
        var options = ExportOptions(
            showSpeaker: true,
            meSpeakerLabel: "我",
            remoteSpeakerLabel: "对方",
            showTimestamp: true,
            mergeAdjacentSpeakerSegments: false,
            maxCharactersPerLine: 20,
            maxSubtitleDuration: 7.0,
            timeZone: TimeZone(secondsFromGMT: 8 * 3600)!,
            locale: Locale(identifier: "zh_CN"),
            markdownStyle: .paragraph,
            dateFormat: "yyyy-MM-dd HH:mm:ss"
        )
        return options
    }()

    private func loadExpectedData(named name: String, ext: String) -> Data {
        if let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Resources") ??
                     Bundle.module.url(forResource: name, withExtension: ext),
           let data = try? Data(contentsOf: url) {
            return data
        }

        // 文件系统备选路径（开发与单测直测兼容）
        let currentFile = URL(fileURLWithPath: #filePath)
        let fallbackURL = currentFile
            .deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent("\(name).\(ext)")
        if let data = try? Data(contentsOf: fallbackURL) {
            return data
        }

        XCTFail("无法找到预期快照文件：\(name).\(ext)")
        return Data()
    }

    func testTXTSnapshotByteForByte() {
        let actualData = export(
            session: Self.fixtureSession,
            segments: Self.fixtureSegments,
            format: .txt,
            options: Self.fixtureOptions
        )
        let expectedData = loadExpectedData(named: "snapshot_test", ext: "txt")
        XCTAssertEqual(actualData, expectedData, "TXT 快照逐字节不一致")
    }

    func testMarkdownSnapshotByteForByte() {
        let actualData = export(
            session: Self.fixtureSession,
            segments: Self.fixtureSegments,
            format: .markdown,
            options: Self.fixtureOptions
        )
        let expectedData = loadExpectedData(named: "snapshot_test", ext: "md")
        XCTAssertEqual(actualData, expectedData, "Markdown 快照逐字节不一致")
    }

    func testSRTSnapshotByteForByte() {
        let actualData = export(
            session: Self.fixtureSession,
            segments: Self.fixtureSegments,
            format: .srt,
            options: Self.fixtureOptions
        )
        let expectedData = loadExpectedData(named: "snapshot_test", ext: "srt")
        XCTAssertEqual(actualData, expectedData, "SRT 快照逐字节不一致")
    }

    func testVTTSnapshotByteForByte() {
        let actualData = export(
            session: Self.fixtureSession,
            segments: Self.fixtureSegments,
            format: .vtt,
            options: Self.fixtureOptions
        )
        let expectedData = loadExpectedData(named: "snapshot_test", ext: "vtt")
        XCTAssertEqual(actualData, expectedData, "VTT 快照逐字节不一致")
    }

    func testJSONSnapshotByteForByte() {
        let actualData = export(
            session: Self.fixtureSession,
            segments: Self.fixtureSegments,
            format: .json,
            options: Self.fixtureOptions
        )
        let expectedData = loadExpectedData(named: "snapshot_test", ext: "json")
        XCTAssertEqual(actualData, expectedData, "JSON 快照逐字节不一致")
    }
}
