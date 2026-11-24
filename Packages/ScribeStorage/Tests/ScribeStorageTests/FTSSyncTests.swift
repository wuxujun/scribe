import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class FTSSyncTests: XCTestCase {
    var db: ScribeDatabase!
    var session: SessionRecord!

    override func setUpWithError() throws {
        db = try ScribeDatabase.inMemory()
        session = SessionRecord(title: "全文检索同步测试", startedAt: Date(), engine: .whisper)
        try db.repository.insertSession(session)
    }

    func testFTSTableSyncedOnSegmentInsert() throws {
        let seg = Segment(
            speaker: .remote,
            start: 0.0,
            end: 2.0,
            text: "ScribeArchitectureDocument",
            isFinal: true
        )

        try db.repository.saveSegment(seg, forSession: session.id)

        try db.writer.read { rawDb in
            let matchCount = try Int.fetchOne(rawDb, sql: """
                SELECT count(*) FROM segments_fts WHERE segments_fts MATCH 'ScribeArchitectureDocument';
            """)
            XCTAssertEqual(matchCount, 1)
        }
    }

    func testFTSTableSyncedOnSegmentUpdate() throws {
        var seg = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.0,
            end: 2.0,
            text: "OriginalUniqueKeyword",
            isFinal: true
        )

        try db.repository.saveSegment(seg, forSession: session.id)

        // 确认初始词能搜到
        try db.writer.read { rawDb in
            let count = try Int.fetchOne(rawDb, sql: "SELECT count(*) FROM segments_fts WHERE segments_fts MATCH 'OriginalUniqueKeyword';")
            XCTAssertEqual(count, 1)
        }

        // 更新片段文本
        seg.text = "UpdatedReplacementKeyword"
        try db.repository.saveSegment(seg, forSession: session.id)

        // 确认旧词已被移除，新词能搜到
        try db.writer.read { rawDb in
            let oldCount = try Int.fetchOne(rawDb, sql: "SELECT count(*) FROM segments_fts WHERE segments_fts MATCH 'OriginalUniqueKeyword';")
            XCTAssertEqual(oldCount, 0)

            let newCount = try Int.fetchOne(rawDb, sql: "SELECT count(*) FROM segments_fts WHERE segments_fts MATCH 'UpdatedReplacementKeyword';")
            XCTAssertEqual(newCount, 1)
        }
    }

    func testFTSTableSyncedOnSegmentDelete() throws {
        let seg = Segment(
            speaker: .me,
            start: 0.0,
            end: 1.0,
            text: "ToDeleteKeywordFTS",
            isFinal: true
        )

        try db.repository.saveSegment(seg, forSession: session.id)

        // 删除前能搜到
        try db.writer.read { rawDb in
            let count = try Int.fetchOne(rawDb, sql: "SELECT count(*) FROM segments_fts WHERE segments_fts MATCH 'ToDeleteKeywordFTS';")
            XCTAssertEqual(count, 1)
        }

        // 删除片段
        try db.repository.deleteSegment(id: seg.id)

        // 删除后搜不到
        try db.writer.read { rawDb in
            let count = try Int.fetchOne(rawDb, sql: "SELECT count(*) FROM segments_fts WHERE segments_fts MATCH 'ToDeleteKeywordFTS';")
            XCTAssertEqual(count, 0)
        }
    }

    func testFTSTableSyncedOnCascadeSessionDelete() throws {
        let seg = Segment(
            speaker: .me,
            start: 0.0,
            end: 1.0,
            text: "CascadeCleanFTSKeyword",
            isFinal: true
        )

        try db.repository.saveSegment(seg, forSession: session.id)

        // 确认能搜到
        try db.writer.read { rawDb in
            let count = try Int.fetchOne(rawDb, sql: "SELECT count(*) FROM segments_fts WHERE segments_fts MATCH 'CascadeCleanFTSKeyword';")
            XCTAssertEqual(count, 1)
        }

        // 删除会话（级联删除片段）
        try db.repository.deleteSession(id: session.id)

        // 确认 FTS 表也同步删除了对应索引
        try db.writer.read { rawDb in
            let count = try Int.fetchOne(rawDb, sql: "SELECT count(*) FROM segments_fts WHERE segments_fts MATCH 'CascadeCleanFTSKeyword';")
            XCTAssertEqual(count, 0)
        }
    }
}
