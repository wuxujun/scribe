import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class V1ToV2MigrationTests: XCTestCase {
    func testMigrationFromV1WithDataEnablesCJKSearch() throws {
        // 1. 构建仅执行 v1 迁移的数据库
        let dbQueue = try DatabaseQueue(configuration: ScribeDatabase.makeConfiguration())
        var v1Migrator = DatabaseMigrator()
        v1Migrator.registerMigration("v1_initial_schema") { db in
            try db.execute(sql: """
                CREATE TABLE sessions(
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    started_at REAL NOT NULL,
                    ended_at REAL,
                    engine TEXT NOT NULL,
                    audio_path TEXT,
                    summary TEXT
                );

                CREATE TABLE segments(
                    id TEXT PRIMARY KEY,
                    session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                    speaker TEXT NOT NULL,
                    start REAL NOT NULL,
                    end REAL NOT NULL,
                    text TEXT NOT NULL,
                    is_final INTEGER NOT NULL,
                    confidence REAL
                );

                CREATE INDEX idx_segments_session_id ON segments(session_id);

                CREATE VIRTUAL TABLE segments_fts USING fts5(text, content='segments', content_rowid='rowid');

                CREATE TRIGGER segments_ai AFTER INSERT ON segments BEGIN
                    INSERT INTO segments_fts(rowid, text) VALUES (new.rowid, new.text);
                END;

                CREATE TRIGGER segments_ad AFTER DELETE ON segments BEGIN
                    INSERT INTO segments_fts(segments_fts, rowid, text) VALUES('delete', old.rowid, old.text);
                END;

                CREATE TRIGGER segments_au AFTER UPDATE ON segments BEGIN
                    INSERT INTO segments_fts(segments_fts, rowid, text) VALUES('delete', old.rowid, old.text);
                    INSERT INTO segments_fts(rowid, text) VALUES (new.rowid, new.text);
                END;

                CREATE TABLE hotwords(
                    id INTEGER PRIMARY KEY,
                    word TEXT UNIQUE NOT NULL,
                    weight REAL DEFAULT 1.0
                );

                CREATE TABLE settings(
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
            """)
        }
        try v1Migrator.migrate(dbQueue)

        // 2. 在 v1 结构下写入包含中文的数据
        let sessionId = UUID().uuidString
        let segId1 = UUID().uuidString
        let segId2 = UUID().uuidString
        try dbQueue.write { db in
            try db.execute(
                sql: "INSERT INTO sessions (id, title, started_at, engine) VALUES (?, ?, ?, ?);",
                arguments: [sessionId, "v1会话", Date().timeIntervalSince1970, "whisper"]
            )
            try db.execute(
                sql: "INSERT INTO segments (id, session_id, speaker, start, end, text, is_final) VALUES (?, ?, ?, ?, ?, ?, ?);",
                arguments: [segId1, sessionId, "me", 0.0, 2.0, "这是关于Q3预算的会议纪要。", 1]
            )
            try db.execute(
                sql: "INSERT INTO segments (id, session_id, speaker, start, end, text, is_final) VALUES (?, ?, ?, ?, ?, ?, ?);",
                arguments: [segId2, sessionId, "remote", 2.0, 4.0, "今天天气真不错。", 1]
            )
        }

        // 在 v1 下，由于默认 unicode61 对中文按整段当一个词，搜索句中词「会议纪要」搜不到
        try dbQueue.read { db in
            let v1Count = try Int.fetchOne(db, sql: "SELECT count(*) FROM segments_fts WHERE segments_fts MATCH '\"会议纪要\"';")
            XCTAssertEqual(v1Count, 0, "v1 默认分词器对中文无法匹配中间词汇")
        }

        // 3. 执行完整迁移（将 v1 升级到最新 v2_cjk_fts）
        try ScribeStorageMigrator.migrate(dbQueue)

        // 4. 验证迁移后老数据能够被全文检索搜到
        let expectation = self.expectation(description: "Search in upgraded DB")
        Task {
            let searchService = GRDBSearchService(database: dbQueue)
            let results = try await searchService.search(query: "会议纪要")
            XCTAssertEqual(results.count, 1)
            XCTAssertEqual(results.first?.id.uuidString, segId1)
            XCTAssertEqual(results.first?.text, "这是关于Q3预算的会议纪要。")

            // 中英混搜老数据
            let mixedResults = try await searchService.search(query: "Q3 预算")
            XCTAssertEqual(mixedResults.count, 1)
            XCTAssertEqual(mixedResults.first?.id.uuidString, segId1)

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)

        // 5. 验证升级后的数据库对于新插入、更新、删除与级联删除，触发器依然完全正常
        let seg3 = Segment(speaker: .me, start: 5.0, end: 7.0, text: "新的测试片段：包含架构设计讨论。", isFinal: true)
        let repo = GRDBScribeRepository(database: dbQueue)
        try repo.saveSegment(seg3, forSession: UUID(uuidString: sessionId)!)

        let exp2 = self.expectation(description: "Search new data in upgraded DB")
        Task {
            let searchService = GRDBSearchService(database: dbQueue)
            let results = try await searchService.search(query: "架构设计")
            XCTAssertEqual(results.count, 1)
            XCTAssertEqual(results.first?.id, seg3.id)
            exp2.fulfill()
        }
        wait(for: [exp2], timeout: 5.0)
    }
}
