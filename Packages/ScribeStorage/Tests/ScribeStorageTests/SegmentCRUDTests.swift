import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class SegmentCRUDTests: XCTestCase {
    var db: ScribeDatabase!
    var session: SessionRecord!

    override func setUpWithError() throws {
        db = try ScribeDatabase.inMemory()
        session = SessionRecord(title: "测试片段会话", startedAt: Date(), engine: .whisper)
        try db.repository.insertSession(session)
    }

    func testSaveAndFetchFinalSegment() throws {
        let segment = Segment(
            id: UUID(),
            speaker: .remote,
            start: 1.25,
            end: 3.5,
            text: "各位下午好，能听到声音吗？",
            isFinal: true,
            confidence: 0.95
        )

        try db.repository.saveSegment(segment, forSession: session.id)

        let fetched = try db.repository.fetchSegment(id: segment.id)
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched?.id, segment.id)
        XCTAssertEqual(fetched?.speaker, .remote)
        XCTAssertEqual(fetched?.start, 1.25)
        XCTAssertEqual(fetched?.end, 3.5)
        XCTAssertEqual(fetched?.text, "各位下午好，能听到声音吗？")
        XCTAssertEqual(fetched?.isFinal, true)
        XCTAssertEqual(fetched?.confidence, 0.95)

        // 验证 fetchStoredSegment
        let stored = try db.repository.fetchStoredSegment(id: segment.id)
        XCTAssertNotNil(stored)
        XCTAssertEqual(stored?.sessionId, session.id)
    }

    func testDatabaseColumnTypesForSegment() throws {
        let segment = Segment(
            id: UUID(),
            speaker: .me,
            start: 0.5,
            end: 2.0,
            text: "可以听到，非常清晰。",
            isFinal: true,
            confidence: 0.98
        )

        try db.repository.saveSegment(segment, forSession: session.id)

        // 验证底层的 SQLite 存储格式：UUID 存 TEXT，speaker 存 rawValue，start/end 存 REAL，is_final 存 INTEGER
        try db.writer.read { rawDb in
            let row = try Row.fetchOne(rawDb, sql: """
                SELECT id, typeof(id) as id_type,
                       session_id, typeof(session_id) as session_id_type,
                       speaker, typeof(speaker) as speaker_type,
                       start, typeof(start) as start_type,
                       end, typeof(end) as end_type,
                       text, typeof(text) as text_type,
                       is_final, typeof(is_final) as is_final_type,
                       confidence, typeof(confidence) as confidence_type
                FROM segments WHERE id = ?
            """, arguments: [segment.id.uuidString])

            XCTAssertNotNil(row)
            XCTAssertEqual(row?["id_type"], "text")
            XCTAssertEqual(row?["id"], segment.id.uuidString)

            XCTAssertEqual(row?["session_id_type"], "text")
            XCTAssertEqual(row?["session_id"], session.id.uuidString)

            XCTAssertEqual(row?["speaker_type"], "text")
            XCTAssertEqual(row?["speaker"], "me")

            XCTAssertEqual(row?["start_type"], "real")
            XCTAssertEqual(row?["end_type"], "real")
            XCTAssertEqual(row?["is_final_type"], "integer")
            XCTAssertEqual(row?["is_final"], 1)
        }
    }

    func testBatchSaveSegmentsAndOrder() throws {
        let seg1 = Segment(speaker: .remote, start: 5.0, end: 6.0, text: "第二句话", isFinal: true)
        let seg2 = Segment(speaker: .me, start: 1.0, end: 2.0, text: "第一句话", isFinal: true)
        let seg3 = Segment(speaker: .remote, start: 10.0, end: 12.0, text: "第三句话", isFinal: true)

        try db.repository.saveSegments([seg1, seg2, seg3], forSession: session.id)

        let segments = try db.repository.fetchSegments(forSession: session.id)
        XCTAssertEqual(segments.count, 3)
        // 应该按 start 升序排列
        XCTAssertEqual(segments[0].id, seg2.id)
        XCTAssertEqual(segments[1].id, seg1.id)
        XCTAssertEqual(segments[2].id, seg3.id)
    }

    func testDeleteSegment() throws {
        let seg = Segment(speaker: .me, start: 0.0, end: 1.0, text: "你好", isFinal: true)
        try db.repository.saveSegment(seg, forSession: session.id)

        XCTAssertNotNil(try db.repository.fetchSegment(id: seg.id))
        try db.repository.deleteSegment(id: seg.id)
        XCTAssertNil(try db.repository.fetchSegment(id: seg.id))
    }

    func testDeleteSegmentsForSession() throws {
        let seg1 = Segment(speaker: .me, start: 0.0, end: 1.0, text: "你好", isFinal: true)
        let seg2 = Segment(speaker: .remote, start: 1.0, end: 2.0, text: "你好！", isFinal: true)
        try db.repository.saveSegments([seg1, seg2], forSession: session.id)

        XCTAssertEqual(try db.repository.fetchSegments(forSession: session.id).count, 2)
        try db.repository.deleteSegments(forSession: session.id)
        XCTAssertEqual(try db.repository.fetchSegments(forSession: session.id).count, 0)
    }
}
