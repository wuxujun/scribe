import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class SessionCRUDTests: XCTestCase {
    var db: ScribeDatabase!

    override func setUpWithError() throws {
        db = try ScribeDatabase.inMemory()
    }

    func testInsertAndFetchSession() throws {
        let sessionID = UUID()
        let now = Date(timeIntervalSince1970: 1700000000.5) // 浮点秒数
        let session = SessionRecord(
            id: sessionID,
            title: "产品需求讨论",
            startedAt: now,
            endedAt: nil,
            engine: .whisper,
            audioPath: "/path/to/audio.m4a",
            summary: "讨论了下一阶段的计划"
        )

        try db.repository.insertSession(session)

        let fetched = try db.repository.fetchSession(id: sessionID)
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched?.id, sessionID)
        XCTAssertEqual(fetched?.title, "产品需求讨论")
        XCTAssertEqual(fetched?.startedAt.timeIntervalSince1970, now.timeIntervalSince1970)
        XCTAssertNil(fetched?.endedAt)
        XCTAssertEqual(fetched?.engine, .whisper)
        XCTAssertEqual(fetched?.audioPath, "/path/to/audio.m4a")
        XCTAssertEqual(fetched?.summary, "讨论了下一阶段的计划")
    }

    func testDatabaseColumnTypesForSession() throws {
        let sessionID = UUID()
        let now = Date(timeIntervalSince1970: 1700000000.123)
        let session = SessionRecord(
            id: sessionID,
            title: "类型验证测试",
            startedAt: now,
            endedAt: now.addingTimeInterval(3600),
            engine: .appleSpeech
        )

        try db.repository.insertSession(session)

        // 验证底层的 SQLite 存储格式：Date 存 REAL 秒，UUID 存 TEXT，engine 存 rawValue
        try db.writer.read { rawDb in
            let row = try Row.fetchOne(rawDb, sql: """
                SELECT id, typeof(id) as id_type,
                       started_at, typeof(started_at) as started_at_type,
                       ended_at, typeof(ended_at) as ended_at_type,
                       engine, typeof(engine) as engine_type
                FROM sessions WHERE id = ?
            """, arguments: [sessionID.uuidString])

            XCTAssertNotNil(row)
            XCTAssertEqual(row?["id_type"], "text")
            XCTAssertEqual(row?["id"], sessionID.uuidString)

            XCTAssertEqual(row?["started_at_type"], "real")
            let startedAtReal: Double = row?["started_at"] ?? 0
            XCTAssertEqual(startedAtReal, now.timeIntervalSince1970, accuracy: 0.001)

            XCTAssertEqual(row?["ended_at_type"], "real")
            let endedAtReal: Double = row?["ended_at"] ?? 0
            XCTAssertEqual(endedAtReal, now.addingTimeInterval(3600).timeIntervalSince1970, accuracy: 0.001)

            XCTAssertEqual(row?["engine_type"], "text")
            XCTAssertEqual(row?["engine"], "appleSpeech")
        }
    }

    func testUpdateSession() throws {
        let sessionID = UUID()
        let start = Date(timeIntervalSince1970: 1700000000)
        var session = SessionRecord(
            id: sessionID,
            title: "初版标题",
            startedAt: start,
            engine: .whisper
        )

        try db.repository.insertSession(session)

        // 更新结束时间和摘要
        let end = start.addingTimeInterval(1800)
        session.title = "已修改标题"
        session.endedAt = end
        session.summary = "最终决议生成"

        try db.repository.updateSession(session)

        let fetched = try db.repository.fetchSession(id: sessionID)
        XCTAssertEqual(fetched?.title, "已修改标题")
        XCTAssertEqual(fetched?.endedAt?.timeIntervalSince1970, end.timeIntervalSince1970)
        XCTAssertEqual(fetched?.summary, "最终决议生成")
    }

    func testFetchAllSessionsOrdering() throws {
        let s1 = SessionRecord(title: "较早", startedAt: Date(timeIntervalSince1970: 1000), engine: .whisper)
        let s2 = SessionRecord(title: "较晚", startedAt: Date(timeIntervalSince1970: 2000), engine: .appleSpeech)
        let s3 = SessionRecord(title: "最晚", startedAt: Date(timeIntervalSince1970: 3000), engine: .cloud)

        try db.repository.saveSession(s1)
        try db.repository.saveSession(s3)
        try db.repository.saveSession(s2)

        let all = try db.repository.fetchAllSessions()
        XCTAssertEqual(all.count, 3)
        // 默认按 startedAt 降序
        XCTAssertEqual(all[0].id, s3.id)
        XCTAssertEqual(all[1].id, s2.id)
        XCTAssertEqual(all[2].id, s1.id)
    }

    func testDeleteSession() throws {
        let session = SessionRecord(title: "待删除", startedAt: Date(), engine: .whisper)
        try db.repository.insertSession(session)

        XCTAssertNotNil(try db.repository.fetchSession(id: session.id))
        try db.repository.deleteSession(id: session.id)
        XCTAssertNil(try db.repository.fetchSession(id: session.id))
    }
}
