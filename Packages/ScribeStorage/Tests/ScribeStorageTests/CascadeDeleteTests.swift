import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class CascadeDeleteTests: XCTestCase {
    var db: ScribeDatabase!

    override func setUpWithError() throws {
        db = try ScribeDatabase.inMemory()
    }

    func testForeignKeyConstraintRejectsOrphanSegment() throws {
        let nonExistentSessionID = UUID()
        let segment = Segment(
            id: UUID(),
            speaker: .me,
            start: 0.0,
            end: 1.0,
            text: "孤儿片段",
            isFinal: true
        )

        // 未插入 session 即插入 segment，必须因外键约束失败
        XCTAssertThrowsError(try db.repository.saveSegment(segment, forSession: nonExistentSessionID))
    }

    func testDeleteSessionCascadesToSegments() throws {
        let s1 = SessionRecord(title: "会话 1", startedAt: Date(), engine: .whisper)
        let s2 = SessionRecord(title: "会话 2", startedAt: Date(), engine: .whisper)
        try db.repository.insertSession(s1)
        try db.repository.insertSession(s2)

        let seg1 = Segment(speaker: .me, start: 0.0, end: 1.0, text: "会话1的内容A", isFinal: true)
        let seg2 = Segment(speaker: .remote, start: 1.0, end: 2.0, text: "会话1的内容B", isFinal: true)
        let seg3 = Segment(speaker: .me, start: 0.0, end: 1.0, text: "会话2的内容", isFinal: true)

        try db.repository.saveSegments([seg1, seg2], forSession: s1.id)
        try db.repository.saveSegment(seg3, forSession: s2.id)

        XCTAssertEqual(try db.repository.fetchSegments(forSession: s1.id).count, 2)
        XCTAssertEqual(try db.repository.fetchSegments(forSession: s2.id).count, 1)

        // 删除会话 1
        try db.repository.deleteSession(id: s1.id)

        // 验证会话 1 的片段被级联删除
        XCTAssertEqual(try db.repository.fetchSegments(forSession: s1.id).count, 0)
        XCTAssertNil(try db.repository.fetchSegment(id: seg1.id))
        XCTAssertNil(try db.repository.fetchSegment(id: seg2.id))

        // 验证会话 2 的片段完好无损
        XCTAssertEqual(try db.repository.fetchSegments(forSession: s2.id).count, 1)
        XCTAssertNotNil(try db.repository.fetchSegment(id: seg3.id))
    }
}
