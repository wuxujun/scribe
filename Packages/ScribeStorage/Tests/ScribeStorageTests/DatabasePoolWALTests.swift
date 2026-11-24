import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class DatabasePoolWALTests: XCTestCase {
    var tempDirectory: URL!
    var dbURL: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeWALTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        dbURL = tempDirectory.appendingPathComponent("scribe_test.sqlite")
    }

    override func tearDownWithError() throws {
        if let tempDir = tempDirectory {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testDatabasePoolUsesWALModeAndPersistsData() throws {
        let pool = try ScribeDatabase.makePool(at: dbURL)

        // 验证 SQLite 处于 WAL 模式
        try pool.read { db in
            let journalMode = try String.fetchOne(db, sql: "PRAGMA journal_mode;")
            XCTAssertEqual(journalMode?.lowercased(), "wal")
        }

        // 写入数据
        let scribeDB = try ScribeDatabase(writer: pool)
        let session = SessionRecord(title: "WAL 持久化测试会话", startedAt: Date(), engine: .whisper)
        try scribeDB.repository.insertSession(session)

        let segment = Segment(speaker: .remote, start: 0.0, end: 1.5, text: "WAL 模式测试文本", isFinal: true)
        try scribeDB.repository.saveSegment(segment, forSession: session.id)

        // 关闭/重开连接，验证数据从磁盘正常重新载入
        let pool2 = try ScribeDatabase.makePool(at: dbURL)
        let scribeDB2 = try ScribeDatabase(writer: pool2)

        let fetchedSession = try scribeDB2.repository.fetchSession(id: session.id)
        XCTAssertNotNil(fetchedSession)
        XCTAssertEqual(fetchedSession?.title, "WAL 持久化测试会话")

        let fetchedSegments = try scribeDB2.repository.fetchSegments(forSession: session.id)
        XCTAssertEqual(fetchedSegments.count, 1)
        XCTAssertEqual(fetchedSegments.first?.text, "WAL 模式测试文本")
    }

    func testTemporaryPoolFactory() throws {
        let (database, dir) = try ScribeDatabase.temporaryPool()
        defer {
            try? FileManager.default.removeItem(at: dir)
        }

        try database.writer.read { db in
            let journalMode = try String.fetchOne(db, sql: "PRAGMA journal_mode;")
            XCTAssertEqual(journalMode?.lowercased(), "wal")
        }

        let session = SessionRecord(title: "临时库测试", startedAt: Date(), engine: .appleSpeech)
        try database.repository.insertSession(session)
        XCTAssertNotNil(try database.repository.fetchSession(id: session.id))
    }
}
