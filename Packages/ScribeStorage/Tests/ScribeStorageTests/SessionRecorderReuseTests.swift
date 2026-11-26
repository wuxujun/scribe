import XCTest
import Foundation
import ScribeCore
@testable import ScribeStorage

/// KI-6：同一个 SessionRecorder 连续服务多个会话。
final class SessionRecorderReuseTests: XCTestCase {
    private func makeSegments(_ n: Int, prefix: String) -> [Segment] {
        (0..<n).map { i in
            Segment(speaker: i % 2 == 0 ? .me : .remote, start: Double(i), end: Double(i) + 0.5,
                    text: "\(prefix) \(i)", isFinal: true)
        }
    }

    /// 同一个 recorder 连续三次 begin → record × N → end，三个会话的片段都完整落盘。
    func testThreeConsecutiveSessionsAllPersisted() async throws {
        let db = try ScribeDatabase.inMemory()
        let recorder = SessionRecorder(database: db)
        var ids: [UUID] = []
        let counts = [3, 25, 7] // 25 条会触发一次按条数的批量写入

        for (round, n) in counts.enumerated() {
            let session = SessionRecord(title: "第 \(round + 1) 次", startedAt: Date(), engine: .appleSpeech)
            ids.append(session.id)
            try await recorder.begin(session: session)
            let recording = await recorder.isRecording
            XCTAssertTrue(recording)
            for seg in makeSegments(n, prefix: "R\(round)") { await recorder.record(seg) }
            await recorder.end(endedAt: Date())
            let after = await recorder.isRecording
            XCTAssertFalse(after)
        }

        for (round, id) in ids.enumerated() {
            let segs = try await db.repository.fetchSegmentsAsync(forSession: id)
            XCTAssertEqual(segs.count, counts[round], "第 \(round + 1) 次会话片段数不对")
            XCTAssertTrue(segs.allSatisfy { $0.text.hasPrefix("R\(round) ") }, "会话之间片段串了")
            let stored = try await db.repository.fetchSessionAsync(id: id)
            XCTAssertNotNil(stored?.endedAt, "第 \(round + 1) 次会话 endedAt 应已写入")
        }
        let ignored = await recorder.ignoredInactiveCount
        XCTAssertEqual(ignored, 0)
    }

    /// end 进行中立即 begin：新会话等待旧会话结束，片段不串。
    func testBeginWhileEndInProgressWaitsAndDoesNotMix() async throws {
        let db = try ScribeDatabase.inMemory()
        let recorder = SessionRecorder(database: db)
        let first = SessionRecord(title: "旧", startedAt: Date(), engine: .whisper)
        let second = SessionRecord(title: "新", startedAt: Date(), engine: .whisper)

        try await recorder.begin(session: first)
        for seg in makeSegments(10, prefix: "OLD") { await recorder.record(seg) }

        async let ending: Void = recorder.end(endedAt: Date())
        async let starting: Void = recorder.begin(session: second)
        _ = await ending
        try await starting

        for seg in makeSegments(4, prefix: "NEW") { await recorder.record(seg) }
        await recorder.end(endedAt: Date())

        let oldSegs = try await db.repository.fetchSegmentsAsync(forSession: first.id)
        let newSegs = try await db.repository.fetchSegmentsAsync(forSession: second.id)
        XCTAssertEqual(oldSegs.count, 10)
        XCTAssertEqual(newSegs.count, 4)
        XCTAssertTrue(oldSegs.allSatisfy { $0.text.hasPrefix("OLD") })
        XCTAssertTrue(newSegs.allSatisfy { $0.text.hasPrefix("NEW") })
    }

    /// 已有未结束会话时 begin 抛错。
    func testBeginWhileRecordingThrows() async throws {
        let db = try ScribeDatabase.inMemory()
        let recorder = SessionRecorder(database: db)
        try await recorder.begin(session: SessionRecord(title: "A", startedAt: Date(), engine: .whisper))
        do {
            try await recorder.begin(session: SessionRecord(title: "B", startedAt: Date(), engine: .whisper))
            XCTFail("expected error")
        } catch {}
    }

    /// 空闲时 record 被忽略并计数；之后正常 begin 不受影响。
    func testRecordWhileIdleIsIgnoredAndCounted() async throws {
        let db = try ScribeDatabase.inMemory()
        let recorder = SessionRecorder(database: db)
        for seg in makeSegments(5, prefix: "X") { await recorder.record(seg) }
        let ignored = await recorder.ignoredInactiveCount
        XCTAssertEqual(ignored, 5)

        let s = SessionRecord(title: "正常", startedAt: Date(), engine: .whisper)
        try await recorder.begin(session: s)
        for seg in makeSegments(2, prefix: "Y") { await recorder.record(seg) }
        await recorder.end(endedAt: Date())
        // end 之后再来的片段同样被忽略
        for seg in makeSegments(3, prefix: "Z") { await recorder.record(seg) }
        let ignoredAfter = await recorder.ignoredInactiveCount
        XCTAssertEqual(ignoredAfter, 8)
        let segs = try await db.repository.fetchSegmentsAsync(forSession: s.id)
        XCTAssertEqual(segs.count, 2)
    }
}
