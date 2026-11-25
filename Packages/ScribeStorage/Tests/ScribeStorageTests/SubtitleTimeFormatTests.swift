import XCTest
@testable import ScribeStorage

final class SubtitleTimeFormatTests: XCTestCase {
    func testSRTTimeFormattingAndReverseParsing() {
        let testCases: [(TimeInterval, String)] = [
            (0.0, "00:00:00,000"),
            (0.001, "00:00:00,001"),
            (1.234, "00:00:01,234"),
            (59.999, "00:00:59,999"),
            (60.0, "00:01:00,000"),
            (3599.999, "00:59:59,999"),
            // 跨 1 小时
            (3600.0, "01:00:00,000"),
            (3600.001, "01:00:00,001"),
            // 超过 1 小时
            (7325.876, "02:02:05,876"),
            // 大数值（100 小时）
            (360000.123, "100:00:00,123"),
        ]

        for (seconds, expectedStr) in testCases {
            let formatted = TimeFormatter.formatSRTTime(seconds)
            XCTAssertEqual(formatted, expectedStr, "SRT 格式化错误，输入秒数：\(seconds)")

            guard let parsed = TimeFormatter.parseSRTTime(formatted) else {
                XCTFail("SRT 反向解析失败：\(formatted)")
                continue
            }
            let diff = abs(parsed - seconds)
            XCTAssertLessThanOrEqual(diff, 0.001, "SRT 反向解析误差超限 (>1ms)，原值：\(seconds)，解析值：\(parsed)，误差：\(diff)")
        }
    }

    func testVTTTimeFormattingAndReverseParsing() {
        let testCases: [(TimeInterval, String)] = [
            (0.0, "00:00:00.000"),
            (0.001, "00:00:00.001"),
            (1.234, "00:00:01.234"),
            (59.999, "00:00:59.999"),
            (60.0, "00:01:00.000"),
            (3599.999, "00:59:59.999"),
            // 跨 1 小时
            (3600.0, "01:00:00.000"),
            (3600.001, "01:00:00.001"),
            // 超过 1 小时
            (7325.876, "02:02:05.876"),
            // 大数值
            (360000.123, "100:00:00.123"),
        ]

        for (seconds, expectedStr) in testCases {
            let formatted = TimeFormatter.formatVTTTime(seconds)
            XCTAssertEqual(formatted, expectedStr, "VTT 格式化错误，输入秒数：\(seconds)")

            guard let parsed = TimeFormatter.parseVTTTime(formatted) else {
                XCTFail("VTT 反向解析失败：\(formatted)")
                continue
            }
            let diff = abs(parsed - seconds)
            XCTAssertLessThanOrEqual(diff, 0.001, "VTT 反向解析误差超限 (>1ms)，原值：\(seconds)，解析值：\(parsed)，误差：\(diff)")
        }
    }

    func testVTTTwoPartTimestampParsing() {
        // VTT 允许 MM:SS.mmm
        let parsed = TimeFormatter.parseVTTTime("05:23.456")
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed!, 5 * 60 + 23.456, accuracy: 0.001)
    }

    func testNegativeAndBoundaryTimeClamping() {
        XCTAssertEqual(TimeFormatter.formatSRTTime(-5.0), "00:00:00,000")
        XCTAssertEqual(TimeFormatter.formatVTTTime(-5.0), "00:00:00.000")
        XCTAssertEqual(TimeFormatter.formatTimestamp(-10.0), "00:00:00")
        XCTAssertEqual(TimeFormatter.formatDuration(-10.0), "00:00:00")
    }

    func testDurationFormatting() {
        XCTAssertEqual(TimeFormatter.formatDuration(0), "00:00:00")
        XCTAssertEqual(TimeFormatter.formatDuration(45), "00:00:45")
        XCTAssertEqual(TimeFormatter.formatDuration(65), "00:01:05")
        XCTAssertEqual(TimeFormatter.formatDuration(3665), "01:01:05")
        XCTAssertEqual(TimeFormatter.formatDuration(7325), "02:02:05")
    }

    func testTimestampFormatting() {
        XCTAssertEqual(TimeFormatter.formatTimestamp(0), "00:00:00")
        XCTAssertEqual(TimeFormatter.formatTimestamp(65.4), "00:01:05")
        XCTAssertEqual(TimeFormatter.formatTimestamp(3665), "01:01:05")
    }
}
