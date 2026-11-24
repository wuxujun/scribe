import Foundation
import XCTest
@testable import ScribeAI

final class SSEByteParserTests: XCTestCase {
    func testSingleLineEvent() {
        var parser = SSEByteParser()
        let dataString = "data: {\"choices\":[{\"delta\":{\"content\":\"hello\"}}]}\n\n"
        let events = parser.feed(data: Data(dataString.utf8))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first, "{\"choices\":[{\"delta\":{\"content\":\"hello\"}}]}")
    }

    func testChineseCharactersSplitAcrossChunks() {
        var parser = SSEByteParser()
        let payload = "data: {\"choices\":[{\"delta\":{\"content\":\"你好世界，中文测试\"}}]}\n\n"
        let bytes = Array(payload.utf8)

        // 将字节序列切碎为小块（1~3字节），必然将 3 字节的中文 UTF-8 字符切断在 chunk 之间
        var allEvents: [String] = []
        var index = 0
        while index < bytes.count {
            let chunkSize = min((index % 3) + 1, bytes.count - index)
            let chunk = Array(bytes[index..<(index + chunkSize)])
            let events = parser.feed(bytes: chunk)
            allEvents.append(contentsOf: events)
            index += chunkSize
        }
        let remaining = parser.finish()
        allEvents.append(contentsOf: remaining)

        XCTAssertEqual(allEvents.count, 1)
        XCTAssertEqual(allEvents.first, "{\"choices\":[{\"delta\":{\"content\":\"你好世界，中文测试\"}}]}")
    }

    func testMultiLineDataConcatenation() {
        var parser = SSEByteParser()
        let sse = "data: line 1\ndata: line 2\ndata: line 3\n\n"
        let events = parser.feed(data: Data(sse.utf8))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first, "line 1\nline 2\nline 3")
    }

    func testCommentsAndEmptyDataIgnored() {
        var parser = SSEByteParser()
        let sse = ": this is a comment\n: another comment\n\ndata: \n\ndata: valid content\n\n"
        let events = parser.feed(data: Data(sse.utf8))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first, "valid content")
    }

    func testDoneSignaling() {
        var parser = SSEByteParser()
        let sse = "data: [DONE]\n\n"
        let events = parser.feed(data: Data(sse.utf8))
        XCTAssertEqual(events, ["[DONE]"])
    }

    func testDoneWithoutTrailingDoubleNewline() {
        var parser = SSEByteParser()
        let sse = "data: [DONE]\n"
        let events = parser.feed(data: Data(sse.utf8))
        XCTAssertEqual(events, ["[DONE]"])
    }

    func testFeedByteByByte() {
        var parser = SSEByteParser()
        let sse = "data: byte\n\n"
        var events: [String] = []
        for byte in sse.utf8 {
            events.append(contentsOf: parser.feed(byte: byte))
        }
        XCTAssertEqual(events, ["byte"])
    }

    func testCRLFLineEndings() {
        var parser = SSEByteParser()
        let sse = "data: crlf\r\n\r\n"
        let events = parser.feed(data: Data(sse.utf8))
        XCTAssertEqual(events, ["crlf"])
    }
}
