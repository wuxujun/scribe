import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class MigrationTests: XCTestCase {
    func testEmptyDatabaseMigratesToLatest() throws {
        let dbQueue = try DatabaseQueue(configuration: ScribeDatabase.makeConfiguration())
        try ScribeStorageMigrator.migrate(dbQueue)

        try dbQueue.read { db in
            // 验证各个表存在
            XCTAssertTrue(try db.tableExists("sessions"), "sessions table should exist")
            XCTAssertTrue(try db.tableExists("segments"), "segments table should exist")
            XCTAssertTrue(try db.tableExists("hotwords"), "hotwords table should exist")
            XCTAssertTrue(try db.tableExists("settings"), "settings table should exist")
            XCTAssertTrue(try db.tableExists("segments_fts"), "segments_fts table should exist")

            // 验证外键开启
            let fkEnabled = try Bool.fetchOne(db, sql: "PRAGMA foreign_keys;")
            XCTAssertEqual(fkEnabled, true)

            // 验证递归触发器开启
            let recursiveTriggers = try Bool.fetchOne(db, sql: "PRAGMA recursive_triggers;")
            XCTAssertEqual(recursiveTriggers, true)

            // 验证触发器存在
            let triggers = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger';")
            XCTAssertTrue(triggers.contains("segments_ai"), "segments_ai trigger should exist")
            XCTAssertTrue(triggers.contains("segments_ad"), "segments_ad trigger should exist")
            XCTAssertTrue(triggers.contains("segments_au"), "segments_au trigger should exist")

            // 验证索引存在
            let indexes = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index';")
            XCTAssertTrue(indexes.contains("idx_segments_session_id"), "idx_segments_session_id should exist")
            XCTAssertTrue(indexes.contains("idx_sessions_ended_at"), "idx_sessions_ended_at should exist")
        }
    }

    func testMigrationIdempotency() throws {
        let dbQueue = try DatabaseQueue(configuration: ScribeDatabase.makeConfiguration())
        try ScribeStorageMigrator.migrate(dbQueue)
        // 再次执行迁移不报错
        XCTAssertNoThrow(try ScribeStorageMigrator.migrate(dbQueue))
    }
}
