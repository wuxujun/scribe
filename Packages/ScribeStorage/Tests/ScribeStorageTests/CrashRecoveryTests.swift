import XCTest
import Foundation
import ScribeCore
@testable import ScribeStorage

/// D-5 崩溃恢复（存储部分）单元测试。
final class CrashRecoveryTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    /// 模拟强杀（临时目录 DatabasePool）：
    /// begin + 若干 record 后直接丢弃 recorder，重新打开数据库后能查到未完成会话及其片段数与最后片段 end；
    /// recover 后 endedAt 正确、标题追加「(已恢复)」、片段全部保留。
    func testHardKillSimulationFetchAndRecoverOnDiskDatabase() async throws {
        let (tempPool, tempDir) = try ScribeDatabase.makeTemporaryPool()
        tempDirs.append(tempDir)
        let dbURL = tempDir.appendingPathComponent("scribe.sqlite")
        let diskDb = try ScribeDatabase(writer: tempPool)

        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let session = SessionRecord(title: "产品周会", startedAt: startedAt, engine: .whisper)
        let config = SessionRecorderConfiguration(batchSize: 5, flushInterval: 1000, maxBacklogSize: 500)

        var recorder: SessionRecorder? = SessionRecorder(database: diskDb, configuration: config)
        try await recorder?.begin(session: session)

        // 写入 12 条片段：前 10 条分两批落盘（最后一条 end = 24.5），最后 2 条留在内存缓冲
        for i in 0..<12 {
            let start = Double(i) * 2.5
            let end = start + 2.0
            let seg = Segment(
                speaker: i % 2 == 0 ? .remote : .me,
                start: start,
                end: end,
                text: "讨论内容 \(i)",
                isFinal: true
            )
            await recorder?.record(seg)
        }

        // 模拟进程被强杀：不调用 end()，直接释放 recorder 与数据库引用
        recorder = nil

        // 重新打开磁盘数据库
        let reopenedDb = try ScribeDatabase.open(at: dbURL)

        let unfinished = try await reopenedDb.repository.fetchUnfinishedSessions(excluding: nil)
        XCTAssertEqual(unfinished.count, 1)
        let item = try XCTUnwrap(unfinished.first)
        XCTAssertEqual(item.id, session.id)
        XCTAssertEqual(item.session.title, "产品周会")
        XCTAssertNil(item.session.endedAt)
        XCTAssertEqual(item.segmentCount, 10)
        // 第 10 条（index 9）: start = 22.5, end = 24.5
        XCTAssertEqual(try XCTUnwrap(item.lastSegmentEnd), 24.5, accuracy: 0.001)
        XCTAssertEqual(item.estimatedDuration, 24.5, accuracy: 0.001)

        // 执行恢复
        let recovered = try await reopenedDb.repository.recover(sessionId: session.id)
        XCTAssertEqual(recovered.title, "产品周会(已恢复)")
        let recoveredEndedAt = try XCTUnwrap(recovered.endedAt)
        XCTAssertEqual(
            recoveredEndedAt.timeIntervalSince1970,
            startedAt.addingTimeInterval(24.5).timeIntervalSince1970,
            accuracy: 0.001
        )

        // 再次查询数据库：片段全部保留，且不再出现在未完成会话列表中
        let persistedSession = try await reopenedDb.repository.fetchSessionAsync(id: session.id)
        XCTAssertEqual(persistedSession?.title, "产品周会(已恢复)")
        XCTAssertEqual(
            try XCTUnwrap(persistedSession?.endedAt).timeIntervalSince1970,
            startedAt.addingTimeInterval(24.5).timeIntervalSince1970,
            accuracy: 0.001
        )

        let persistedSegments = try await reopenedDb.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(persistedSegments.count, 10)
        XCTAssertEqual(persistedSegments.last?.end ?? 0, 24.5, accuracy: 0.001)

        let remainingUnfinished = try await reopenedDb.repository.fetchUnfinishedSessions()
        XCTAssertTrue(remainingUnfinished.isEmpty)
    }

    /// 恢复无片段的未完成会话时，endedAt 等于 startedAt，标题追加「(已恢复)」。
    func testRecoverEmptySessionSetsEndedAtToStartedAt() async throws {
        let db = try ScribeDatabase.inMemory()
        let startedAt = Date(timeIntervalSince1970: 1_700_001_000)
        let session = SessionRecord(title: "空会议", startedAt: startedAt, endedAt: nil, engine: .appleSpeech)
        try await db.repository.insertSessionAsync(session)

        let unfinished = try await db.repository.fetchUnfinishedSessions()
        XCTAssertEqual(unfinished.count, 1)
        XCTAssertEqual(unfinished[0].segmentCount, 0)
        XCTAssertNil(unfinished[0].lastSegmentEnd)
        XCTAssertEqual(unfinished[0].estimatedDuration, 0)

        let recovered = try await db.repository.recover(sessionId: session.id)
        XCTAssertEqual(recovered.title, "空会议(已恢复)")
        XCTAssertEqual(
            try XCTUnwrap(recovered.endedAt).timeIntervalSince1970,
            startedAt.timeIntervalSince1970,
            accuracy: 0.001
        )
    }

    /// 恢复不存在的会话应抛出 StorageError.sessionNotFound；重复恢复已结束会话幂等不重复追加标题。
    func testRecoverNotFoundAndIdempotency() async throws {
        let db = try ScribeDatabase.inMemory()
        let missingId = UUID()

        do {
            _ = try await db.repository.recover(sessionId: missingId)
            XCTFail("Expected StorageError.sessionNotFound")
        } catch let error as StorageError {
            XCTAssertEqual(error, .sessionNotFound(missingId))
        }

        let startedAt = Date(timeIntervalSince1970: 1_700_002_000)
        let session = SessionRecord(title: "架构评审", startedAt: startedAt, endedAt: nil, engine: .whisper)
        try await db.repository.insertSessionAsync(session)
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .me, start: 0, end: 12.0, text: "第一句", isFinal: true),
            forSession: session.id
        )

        let first = try await db.repository.recover(sessionId: session.id)
        let second = try await db.repository.recover(sessionId: session.id)
        XCTAssertEqual(first, second)
        XCTAssertEqual(second.title, "架构评审(已恢复)")
    }

    /// discard 应级联删除会话、全部片段及 FTS 索引，且不影响其他会话。
    func testDiscardCascadesToSegmentsAndFTS() async throws {
        let db = try ScribeDatabase.inMemory()
        let crashed = SessionRecord(title: "待丢弃会话", startedAt: Date(), endedAt: nil, engine: .whisper)
        let kept = SessionRecord(title: "保留会话", startedAt: Date().addingTimeInterval(-60), endedAt: Date(), engine: .whisper)
        try await db.repository.insertSessionAsync(crashed)
        try await db.repository.insertSessionAsync(kept)

        try await db.repository.saveSegmentsAsync([
            Segment(speaker: .remote, start: 0, end: 3.0, text: "需要被级联删除的关键词", isFinal: true),
            Segment(speaker: .me, start: 3.0, end: 6.0, text: "第二条待删片段", isFinal: true)
        ], forSession: crashed.id)
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .me, start: 0, end: 2.0, text: "保留会话的正常内容", isFinal: true),
            forSession: kept.id
        )

        try await db.repository.discard(sessionId: crashed.id)

        let fetchedCrashed = try await db.repository.fetchSessionAsync(id: crashed.id)
        XCTAssertNil(fetchedCrashed)
        let crashedSegments = try await db.repository.fetchSegmentsAsync(forSession: crashed.id)
        XCTAssertTrue(crashedSegments.isEmpty)

        // 验证 FTS 索引同步清理
        let searchResults = try await db.searchService.search(query: "级联删除")
        XCTAssertTrue(searchResults.isEmpty)

        // 验证其他会话不受影响
        let fetchedKept = try await db.repository.fetchSessionAsync(id: kept.id)
        XCTAssertNotNil(fetchedKept)
        let keptSegments = try await db.repository.fetchSegmentsAsync(forSession: kept.id)
        XCTAssertEqual(keptSegments.count, 1)
    }

    /// fetchUnfinishedSessions 必须能排除当前活跃录制中的会话，且不返回已正常结束的会话。
    func testFetchUnfinishedExcludesActiveAndFinishedSessions() async throws {
        let db = try ScribeDatabase.inMemory()
        let t0 = Date(timeIntervalSince1970: 1_700_003_000)

        let finished = SessionRecord(title: "已完成", startedAt: t0, endedAt: t0.addingTimeInterval(30), engine: .whisper)
        let crashedOlder = SessionRecord(title: "旧崩溃", startedAt: t0.addingTimeInterval(100), endedAt: nil, engine: .whisper)
        let crashedNewer = SessionRecord(title: "新崩溃", startedAt: t0.addingTimeInterval(200), endedAt: nil, engine: .appleSpeech)
        let active = SessionRecord(title: "正在录制", startedAt: t0.addingTimeInterval(300), endedAt: nil, engine: .whisper)

        try await db.repository.insertSessionAsync(finished)
        try await db.repository.insertSessionAsync(crashedOlder)
        try await db.repository.insertSessionAsync(crashedNewer)
        try await db.repository.insertSessionAsync(active)

        try await db.repository.saveSegmentsAsync([
            Segment(speaker: .me, start: 1.0, end: 5.0, text: "旧崩溃片段1", isFinal: true),
            Segment(speaker: .remote, start: 5.0, end: 18.5, text: "旧崩溃片段2", isFinal: true)
        ], forSession: crashedOlder.id)

        // 排除活跃会话
        let filtered = try await db.repository.fetchUnfinishedSessions(excluding: active.id)
        XCTAssertEqual(filtered.map(\.id), [crashedNewer.id, crashedOlder.id])
        XCTAssertEqual(filtered[0].segmentCount, 0)
        XCTAssertNil(filtered[0].lastSegmentEnd)
        XCTAssertEqual(filtered[1].segmentCount, 2)
        XCTAssertEqual(try XCTUnwrap(filtered[1].lastSegmentEnd), 18.5, accuracy: 0.001)

        // 不排除任何会话时应包含 active
        let allUnfinished = try await db.repository.fetchUnfinishedSessions(excluding: nil)
        XCTAssertEqual(allUnfinished.map(\.id), [active.id, crashedNewer.id, crashedOlder.id])
    }

    /// cleanupEmptyUnfinishedSessions 仅删除无片段的未完成会话，保留有片段的未完成会话、已完成空会话以及被排除的活跃会话。
    func testCleanupEmptyUnfinishedSessions() async throws {
        let db = try ScribeDatabase.inMemory()
        let t0 = Date(timeIntervalSince1970: 1_700_004_000)

        let emptyCrashed1 = SessionRecord(title: "空崩溃1", startedAt: t0, endedAt: nil, engine: .whisper)
        let emptyCrashed2 = SessionRecord(title: "空崩溃2", startedAt: t0.addingTimeInterval(10), endedAt: nil, engine: .whisper)
        let activeEmpty = SessionRecord(title: "活跃空会话", startedAt: t0.addingTimeInterval(20), endedAt: nil, engine: .whisper)
        let nonEmptyCrashed = SessionRecord(title: "有片段崩溃", startedAt: t0.addingTimeInterval(30), endedAt: nil, engine: .whisper)
        let emptyFinished = SessionRecord(title: "已完成空会话", startedAt: t0.addingTimeInterval(40), endedAt: t0.addingTimeInterval(50), engine: .whisper)

        for s in [emptyCrashed1, emptyCrashed2, activeEmpty, nonEmptyCrashed, emptyFinished] {
            try await db.repository.insertSessionAsync(s)
        }
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .remote, start: 0, end: 4.0, text: "已落盘片段", isFinal: true),
            forSession: nonEmptyCrashed.id
        )

        // 先带 excluding 清理：应删除 emptyCrashed1 与 emptyCrashed2，保留 activeEmpty / nonEmptyCrashed / emptyFinished
        let deletedWithExclusion = try await db.repository.cleanupEmptyUnfinishedSessions(excluding: activeEmpty.id)
        XCTAssertEqual(deletedWithExclusion, 2)

        let remainingIdsAfterFirst = Set(try await db.repository.fetchAllSessionsAsync().map(\.id))
        XCTAssertEqual(remainingIdsAfterFirst, Set([activeEmpty.id, nonEmptyCrashed.id, emptyFinished.id]))

        // 再不带 excluding 清理：应删除 activeEmpty
        let deletedWithoutExclusion = try await db.repository.cleanupEmptyUnfinishedSessions()
        XCTAssertEqual(deletedWithoutExclusion, 1)

        let remainingIdsAfterSecond = Set(try await db.repository.fetchAllSessionsAsync().map(\.id))
        XCTAssertEqual(remainingIdsAfterSecond, Set([nonEmptyCrashed.id, emptyFinished.id]))
    }
}
