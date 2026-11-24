import XCTest
import ScribeCore
import ScribeCoreTesting

final class MockTranscriberTests: XCTestCase {
    private func collect(_ s: AsyncThrowingStream<Segment, Error>) async throws -> [Segment] {
        var out: [Segment] = []
        for try await x in s { out.append(x) }
        return out
    }

    private let script = [
        Segment(speaker: .remote, start: 0, end: 1.2, text: "大家好", isFinal: false),
        Segment(speaker: .remote, start: 0, end: 1.5, text: "大家好。", isFinal: true, confidence: 0.9),
    ]

    func testReturnsScriptedSegments() async throws {
        let t = MockTranscriber(script: script)
        t.feed(.silence(frames: 10, hostTime: 99)) // start 前调用，应被忽略
        try await t.start(sessionOrigin: 100)
        t.feed(.silence(frames: 160, hostTime: 100))
        t.feed(.silence(frames: 160, hostTime: 200))
        t.feed(.silence(frames: 160, hostTime: 300))
        await t.finish()

        let out = try await collect(t.segments)
        XCTAssertEqual(out, script)
        XCTAssertEqual(t.sessionOrigin, 100)
        XCTAssertEqual(t.fedHostTimes, [100, 200, 300])
        XCTAssertEqual(t.state, .finished)
    }

    func testFinishFlushesRemaining() async throws {
        let t = MockTranscriber(script: script)
        try await t.start(sessionOrigin: 0)
        await t.finish()
        let out = try await collect(t.segments)
        XCTAssertEqual(out.count, 2)
    }

    func testFinishErrorPropagates() async throws {
        let t = MockTranscriber(finishError: .engineUnavailable(.whisper))
        try await t.start(sessionOrigin: 0)
        await t.finish()
        do {
            _ = try await collect(t.segments)
            XCTFail("expected error")
        } catch let e as ScribeError {
            XCTAssertEqual(e, .engineUnavailable(.whisper))
        }
    }

    func testStartError() async {
        let t = MockTranscriber(startError: .unsupportedLocale("xx-XX"))
        do { try await t.start(sessionOrigin: 0); XCTFail("expected error") }
        catch let e as ScribeError { XCTAssertEqual(e, .unsupportedLocale("xx-XX")) }
        catch { XCTFail("unexpected \(error)") }
    }

    func testFailEndsStream() async throws {
        let t = MockTranscriber(script: script)
        try await t.start(sessionOrigin: 0)
        t.fail(.underlying("boom"))
        t.feed(.silence(frames: 10, hostTime: 1))
        do { _ = try await collect(t.segments); XCTFail("expected error") }
        catch let e as ScribeError { XCTAssertEqual(e, .underlying("boom")) }
        XCTAssertTrue(t.fedHostTimes.isEmpty)
    }
}
