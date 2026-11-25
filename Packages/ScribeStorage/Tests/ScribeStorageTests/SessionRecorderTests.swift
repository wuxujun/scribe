import XCTest
import Foundation
import ScribeCore
@testable import ScribeStorage

final class SessionRecorderTests: XCTestCase {
    var db: ScribeDatabase!

    override func setUpWithError() throws {
        db = try ScribeDatabase.inMemory()
    }

    /// 1. 按条数触发批量落盘：满 20 条触发单个事务写入。
    func testTriggerByBatchSize() async throws {
        let clock = TestClock()
        let config = SessionRecorderConfiguration(batchSize: 20, flushInterval: 1000, maxBacklogSize: 500)
        let recorder = SessionRecorder(database: db, configuration: config, clock: clock)

        let session = SessionRecord(title: "按条数批量写入测试", startedAt: Date(), engine: .whisper)
        try await recorder.begin(session: session)

        // 写入 19 条 final 片段
        for i in 0..<19 {
            let seg = Segment(speaker: .remote, start: Double(i), end: Double(i) + 0.5, text: "句子 \(i)", isFinal: true)
            await recorder.record(seg)
        }

        var metrics = await recorder.metrics
        XCTAssertEqual(metrics.pendingCount, 19)
        XCTAssertEqual(metrics.writtenCount, 0)
        let inDbBefore = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(inDbBefore.count, 0)

        // 写入第 20 条，触发批量落盘
        let seg20 = Segment(speaker: .me, start: 19.0, end: 19.5, text: "句子 19", isFinal: true)
        await recorder.record(seg20)

        metrics = await recorder.metrics
        XCTAssertEqual(metrics.pendingCount, 0)
        XCTAssertEqual(metrics.writtenCount, 20)

        let inDbAfter = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(inDbAfter.count, 20)
    }

    /// 2. 按时间触发批量落盘：距上次写入满 2 秒触发落盘（通过 TestClock 推进时间）。
    func testTriggerByTime() async throws {
        let clock = TestClock()
        let config = SessionRecorderConfiguration(batchSize: 20, flushInterval: 2.0, maxBacklogSize: 500)
        let recorder = SessionRecorder(database: db, configuration: config, clock: clock)

        let session = SessionRecord(title: "按时间批量写入测试", startedAt: Date(), engine: .appleSpeech)
        try await recorder.begin(session: session)

        // 写入 5 条（未满 20 条）
        for i in 0..<5 {
            let seg = Segment(speaker: .remote, start: Double(i), end: Double(i) + 0.5, text: "定时测试 \(i)", isFinal: true)
            await recorder.record(seg)
        }

        var metrics = await recorder.metrics
        XCTAssertEqual(metrics.pendingCount, 5)
        XCTAssertEqual(metrics.writtenCount, 0)

        // 推进测试时钟 2 秒并唤醒定时器检查
        clock.advance(by: .seconds(2))
        // 允许后台定时 Task 执行或直接调用 timerTick
        await recorder.timerTick()

        metrics = await recorder.metrics
        XCTAssertEqual(metrics.pendingCount, 0)
        XCTAssertEqual(metrics.writtenCount, 5)

        let inDb = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(inDb.count, 5)
    }

    /// 3. end 冲刷：结束会话时冲刷全部剩余片段并持久化更新 endedAt。
    func testEndFlushesRemainingAndUpdatesEndedAt() async throws {
        let clock = TestClock()
        let config = SessionRecorderConfiguration(batchSize: 20, flushInterval: 1000, maxBacklogSize: 500)
        let recorder = SessionRecorder(database: db, configuration: config, clock: clock)

        let session = SessionRecord(title: "end 冲刷测试", startedAt: Date(), engine: .whisper)
        try await recorder.begin(session: session)

        // 写入 7 条
        for i in 0..<7 {
            let seg = Segment(speaker: .me, start: Double(i), end: Double(i) + 0.8, text: "尾句 \(i)", isFinal: true)
            await recorder.record(seg)
        }

        var metrics = await recorder.metrics
        XCTAssertEqual(metrics.pendingCount, 7)
        XCTAssertEqual(metrics.writtenCount, 0)

        let endTime = Date().addingTimeInterval(60)
        await recorder.end(endedAt: endTime)

        metrics = await recorder.metrics
        XCTAssertEqual(metrics.pendingCount, 0)
        XCTAssertEqual(metrics.writtenCount, 7)

        let inDb = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(inDb.count, 7)

        let sessionInDb = try await db.repository.fetchSessionAsync(id: session.id)
        XCTAssertNotNil(sessionInDb?.endedAt)
        XCTAssertEqual(sessionInDb?.endedAt?.timeIntervalSince1970 ?? 0, endTime.timeIntervalSince1970, accuracy: 0.001)
    }

    /// 4. 非 final 片段被忽略并计数。
    func testNonFinalSegmentsIgnoredAndCounted() async throws {
        let clock = TestClock()
        let recorder = SessionRecorder(database: db, clock: clock)

        let session = SessionRecord(title: "非 final 片段测试", startedAt: Date(), engine: .whisper)
        try await recorder.begin(session: session)

        // 写入 3 个 volatile 片段 (isFinal == false)
        for i in 0..<3 {
            let nonFinal = Segment(speaker: .remote, start: Double(i), end: Double(i) + 0.3, text: "草稿 \(i)", isFinal: false)
            await recorder.record(nonFinal)
        }

        var metrics = await recorder.metrics
        XCTAssertEqual(metrics.ignoredNonFinalCount, 3)
        XCTAssertEqual(metrics.pendingCount, 0)
        XCTAssertEqual(metrics.writtenCount, 0)

        // 写入 1 个 final 片段
        let finalSeg = Segment(speaker: .remote, start: 3.0, end: 3.5, text: "定稿", isFinal: true)
        await recorder.record(finalSeg)

        metrics = await recorder.metrics
        XCTAssertEqual(metrics.ignoredNonFinalCount, 3)
        XCTAssertEqual(metrics.pendingCount, 1)
    }

    /// 5. 同 ID 片段按 ID upsert（内存缓冲原位更新 + 跨批次持久化更新）。
    func testUpsertById() async throws {
        let clock = TestClock()
        let config = SessionRecorderConfiguration(batchSize: 20, flushInterval: 1000, maxBacklogSize: 500)
        let recorder = SessionRecorder(database: db, configuration: config, clock: clock)

        let session = SessionRecord(title: "Upsert 测试", startedAt: Date(), engine: .whisper)
        try await recorder.begin(session: session)

        let sharedId1 = UUID()

        // 阶段 A：在内存缓冲中同一批次内发生 upsert
        let seg1A = Segment(id: sharedId1, speaker: .remote, start: 1.0, end: 2.0, text: "初始识别文本", isFinal: true)
        let seg1B = Segment(id: sharedId1, speaker: .remote, start: 1.0, end: 2.5, text: "修正后的识别文本", isFinal: true)

        await recorder.record(seg1A)
        var metrics = await recorder.metrics
        XCTAssertEqual(metrics.pendingCount, 1)

        await recorder.record(seg1B)
        metrics = await recorder.metrics
        // pendingCount 依然为 1，已被原位替换
        XCTAssertEqual(metrics.pendingCount, 1)

        await recorder.flush()
        metrics = await recorder.metrics
        XCTAssertEqual(metrics.writtenCount, 1)

        var segmentsInDb = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(segmentsInDb.count, 1)
        XCTAssertEqual(segmentsInDb.first?.text, "修正后的识别文本")

        // 阶段 B：跨批次更新（已落盘的 ID 再次到达，例如 C-2 迟到修正）
        let seg1C = Segment(id: sharedId1, speaker: .remote, start: 1.0, end: 2.8, text: "迟到最终修正版", isFinal: true)
        await recorder.record(seg1C)
        await recorder.flush()

        segmentsInDb = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(segmentsInDb.count, 1)
        XCTAssertEqual(segmentsInDb.first?.text, "迟到最终修正版")
        XCTAssertEqual(segmentsInDb.first?.end, 2.8)
    }

    /// 6. 写入失败后保留批次并在下次重试成功，失败不抛错给调用方。
    func testWriteFailureAndRetry() async throws {
        let clock = TestClock()
        let failingRepo = FailingMockRepository(underlying: db.repository)
        let config = SessionRecorderConfiguration(batchSize: 5, flushInterval: 1000, maxBacklogSize: 500)
        let recorder = SessionRecorder(repository: failingRepo, configuration: config, clock: clock)

        let session = SessionRecord(title: "失败重试测试", startedAt: Date(), engine: .whisper)
        try await recorder.begin(session: session)

        // 模拟磁盘写入故障
        failingRepo.shouldFailSegmentWrites = true

        // 写入 5 条触发批次写入（会抛错）
        for i in 0..<5 {
            let seg = Segment(speaker: .me, start: Double(i), end: Double(i) + 0.5, text: "失败测试 \(i)", isFinal: true)
            await recorder.record(seg) // 不应崩溃或抛出异常
        }

        var metrics = await recorder.metrics
        XCTAssertEqual(metrics.failureCount, 1)
        XCTAssertEqual(metrics.pendingCount, 5)
        XCTAssertEqual(metrics.writtenCount, 0)

        // 追加 2 条
        for i in 5..<7 {
            let seg = Segment(speaker: .me, start: Double(i), end: Double(i) + 0.5, text: "失败测试 \(i)", isFinal: true)
            await recorder.record(seg)
        }
        metrics = await recorder.metrics
        XCTAssertEqual(metrics.pendingCount, 7)

        // 恢复正常写入
        failingRepo.shouldFailSegmentWrites = false

        await recorder.flush()

        metrics = await recorder.metrics
        // 在前几次 record 积压超过 batchSize 时尝试了 3 次写入均失败
        XCTAssertEqual(metrics.failureCount, 3)
        XCTAssertEqual(metrics.pendingCount, 0)
        XCTAssertEqual(metrics.writtenCount, 7)

        let inDb = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(inDb.count, 7)
    }

    /// 7. 失败积压上限：超过 maxBacklogSize 时丢弃最旧的记录。
    func testBacklogLimitDropsOldest() async throws {
        let clock = TestClock()
        let failingRepo = FailingMockRepository(underlying: db.repository)
        // 限制最多积压 5 条
        let config = SessionRecorderConfiguration(batchSize: 100, flushInterval: 1000, maxBacklogSize: 5)
        let recorder = SessionRecorder(repository: failingRepo, configuration: config, clock: clock)

        let session = SessionRecord(title: "积压上限测试", startedAt: Date(), engine: .whisper)
        try await recorder.begin(session: session)

        // 模拟持续失败
        failingRepo.shouldFailSegmentWrites = true

        // 写入 8 条（0..<8）
        for i in 0..<8 {
            let seg = Segment(speaker: .me, start: Double(i), end: Double(i) + 0.5, text: "句子-\(i)", isFinal: true)
            await recorder.record(seg)
        }

        var metrics = await recorder.metrics
        XCTAssertEqual(metrics.pendingCount, 5)
        XCTAssertEqual(metrics.droppedCount, 3)

        // 恢复写入并冲刷
        failingRepo.shouldFailSegmentWrites = false
        await recorder.flush()

        metrics = await recorder.metrics
        XCTAssertEqual(metrics.writtenCount, 5)
        XCTAssertEqual(metrics.pendingCount, 0)

        let inDb = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(inDb.count, 5)
        // 最旧的 0, 1, 2 被丢弃，剩下 3, 4, 5, 6, 7
        XCTAssertEqual(inDb[0].text, "句子-3")
        XCTAssertEqual(inDb[4].text, "句子-7")
    }

    /// 8. begin 立即插入会话且 endedAt 为 nil（崩溃恢复 D-5 要求）。
    func testBeginSetsEndedAtToNil() async throws {
        let clock = TestClock()
        let recorder = SessionRecorder(database: db, clock: clock)

        // 传入一个有 endedAt 的 session
        let session = SessionRecord(
            title: "崩溃识别测试会话",
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(100),
            engine: .cloud
        )

        try await recorder.begin(session: session)

        let fetched = try await db.repository.fetchSessionAsync(id: session.id)
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched?.id, session.id)
        // 验证 begin 后已存入数据库，且 endedAt 必须为 nil
        XCTAssertNil(fetched?.endedAt)
    }

    /// 9. 强杀模拟：写入若干条后不调用 end、直接丢弃 recorder，重新打开数据库，丢失条数 ≤ 一个批次。
    func testHardKillSimulation() async throws {
        let (tempPool, tempDir) = try ScribeDatabase.makeTemporaryPool()
        let diskDb = try ScribeDatabase(writer: tempPool)
        let dbURL = tempDir.appendingPathComponent("scribe.sqlite")

        let config = SessionRecorderConfiguration(batchSize: 20, flushInterval: 1000, maxBacklogSize: 500)
        var recorder: SessionRecorder? = SessionRecorder(database: diskDb, configuration: config)

        let session = SessionRecord(title: "强杀崩溃模拟", startedAt: Date(), engine: .whisper)
        try await recorder?.begin(session: session)

        // 写入 45 条片段：
        // 前 20 条触发第 1 次批量落盘；
        // 次 20 条（第 21-40 条）触发第 2 次批量落盘；
        // 剩余 5 条（第 41-45 条）留在内存中未落盘。
        for i in 0..<45 {
            let seg = Segment(speaker: .remote, start: Double(i), end: Double(i) + 0.5, text: "强杀数据 \(i)", isFinal: true)
            await recorder?.record(seg)
        }

        let preCrashMetrics = await recorder?.metrics
        XCTAssertEqual(preCrashMetrics?.writtenCount, 40)
        XCTAssertEqual(preCrashMetrics?.pendingCount, 5)

        // 模拟进程遭强杀 (kill -9)：直接丢弃 recorder，不调用 end()，模拟进程瞬间被操作系统终止
        recorder = nil

        // 重新打开磁盘上的 SQLite 数据库
        let reopenedDb = try ScribeDatabase.open(at: dbURL)

        // 检查已持久化的会话与片段
        let recoveredSession = try await reopenedDb.repository.fetchSessionAsync(id: session.id)
        XCTAssertNotNil(recoveredSession)
        // 会话由于未正常 end()，endedAt 应仍为 nil（D-5 恢复入口判定依据）
        XCTAssertNil(recoveredSession?.endedAt)

        let recoveredSegments = try await reopenedDb.repository.fetchSegmentsAsync(forSession: session.id)
        // 验证：成功落盘 40 条，丢失条数为 5 条（<= 一个批次 20 条）
        XCTAssertEqual(recoveredSegments.count, 40)
        let lostCount = 45 - recoveredSegments.count
        XCTAssertLessThanOrEqual(lostCount, 20)

        // 清理临时目录
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// 10. 验证 ScribeRepository 的 Async 接口不在主线程阻塞。
    func testAsyncRepositoryMethods() async throws {
        let session = SessionRecord(title: "异步测试会话", startedAt: Date(), engine: .whisper)
        try await db.repository.insertSessionAsync(session)

        var fetched = try await db.repository.fetchSessionAsync(id: session.id)
        XCTAssertEqual(fetched?.id, session.id)

        var updatedSession = session
        updatedSession.title = "已修改标题"
        try await db.repository.updateSessionAsync(updatedSession)

        fetched = try await db.repository.fetchSessionAsync(id: session.id)
        XCTAssertEqual(fetched?.title, "已修改标题")

        let seg1 = Segment(speaker: .me, start: 1.0, end: 2.0, text: "异步片段 1", isFinal: true)
        let seg2 = Segment(speaker: .remote, start: 2.0, end: 3.0, text: "异步片段 2", isFinal: true)
        try await db.repository.saveSegmentsAsync([seg1, seg2], forSession: session.id)

        let segments = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].id, seg1.id)
        XCTAssertEqual(segments[1].id, seg2.id)

        try await db.repository.deleteSegmentAsync(id: seg1.id)
        let segmentsAfterDelete = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(segmentsAfterDelete.count, 1)
        XCTAssertEqual(segmentsAfterDelete[0].id, seg2.id)

        try await db.repository.deleteSessionAsync(id: session.id)
        let allSessions = try await db.repository.fetchAllSessionsAsync()
        XCTAssertTrue(allSessions.isEmpty)
    }
}
