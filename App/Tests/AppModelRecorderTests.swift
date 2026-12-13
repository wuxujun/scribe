import AVFoundation
import Foundation
@testable import Scribe
import ScribeCapture
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import ScribeStorage
import XCTest

@MainActor
final class AppModelRecorderTests: XCTestCase {

    /// 辅助方法：轮询等待直到满足条件或超时。
    private func waitForCondition(
        timeoutSeconds: TimeInterval = 4.0,
        intervalNanoseconds: UInt64 = 20_000_000,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: intervalNanoseconds)
        }
        XCTFail("Timed out waiting for condition after \(timeoutSeconds)s")
    }

    /// 验证会话完整生命周期中 SessionRecorder 的 begin、record（仅 final）、end 调用。
    func testSessionRecorderLifecycleAndFiltering() async throws {
        let recorder = MockSessionRecorder()
        let sharedID = UUID()

        let volatileSegment = Segment(
            id: sharedID,
            speaker: .remote,
            start: 1.0,
            end: 2.0,
            text: "正在说话",
            isFinal: false
        )
        let finalSegment = Segment(
            id: sharedID,
            speaker: .remote,
            start: 1.0,
            end: 2.8,
            text: "对方说话内容已确定",
            isFinal: true
        )

        let buffer1 = TimedBuffer.silence(frames: 1600, hostTime: 100)
        let buffer2 = TimedBuffer.silence(frames: 1600, hostTime: 200)

        let capture = MockCaptureService(script: [
            .remote(buffer1),
            .remote(buffer2)
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .remote),
            script: [volatileSegment, finalSegment]
        )
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let subtitleVM = SubtitleViewModel(maxSegmentsCount: 20)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker,
            subtitleViewModel: subtitleVM,
            sessionRecorder: recorder
        )

        // 1. 开始会话
        await model.start()
        try await waitForCondition {
            model.sessionState == .recording
        }

        // 验证 begin 已被调用且 activeSession 存在
        try await waitForCondition {
            recorder.beginCount == 1 && recorder.activeSession != nil
        }
        XCTAssertEqual(recorder.beginCount, 1)
        XCTAssertNotNil(recorder.activeSession?.id)

        // 2. 等待 final 片段冲刷到达
        try await waitForCondition(timeoutSeconds: 6.5) {
            recorder.recordedSegments.count == 1 && subtitleVM.segments.count == 1
        }

        // 验证只记录了 final 片段，非 final volatile 未被记录
        XCTAssertEqual(recorder.recordedSegments.count, 1)
        XCTAssertEqual(recorder.recordedSegments.first?.text, "对方说话内容已确定")
        XCTAssertTrue(recorder.recordedSegments.first?.isFinal ?? false)

        // 验证 subtitleViewModel 同时接收并原位展示了该片段
        XCTAssertEqual(subtitleVM.segments.count, 1)
        XCTAssertEqual(subtitleVM.segments.first?.text, "对方说话内容已确定")

        // 3. 停止会话
        await model.stop()
        try await waitForCondition {
            model.sessionState == .idle && recorder.endCount == 1
        }

        // 验证会话结束时 recorder 收到 end
        XCTAssertEqual(recorder.endCount, 1)
        XCTAssertNotNil(recorder.endedAt)
    }

    /// 验证 sessionRecorder 为 nil 时 AppModel 正常运作不崩溃。
    func testAppModelWorksWithoutRecorder() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker,
            sessionRecorder: nil
        )

        await model.start()
        try await waitForCondition {
            model.sessionState == .recording
        }

        await model.stop()
        try await waitForCondition {
            model.sessionState == .idle
        }
    }

    /// F-10: 串音去重事后撤回已落盘的 final 片段时，应从内存映射移除并经同一串行队列调用 recorder.deleteSegment(id:)。
    func testRetractedFinalSegmentDeletesFromRecorder() async throws {
        let recorder = MockSessionRecorder()
        let meID = UUID()
        let remoteID = UUID()

        let meSegment = Segment(
            id: meID,
            speaker: .me,
            start: 1.0,
            end: 2.0,
            text: "今天我们讨论一下项目进度",
            isFinal: true
        )
        let remoteSegment = Segment(
            id: remoteID,
            speaker: .remote,
            start: 1.05,
            end: 2.05,
            text: "今天我们讨论一下项目进度",
            isFinal: true
        )

        let capture = MockCaptureService(script: [
            .mic(TimedBuffer.silence(frames: 1600, hostTime: 100)),
            .remote(TimedBuffer.silence(frames: 1600, hostTime: 200)),
        ])
        let me = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .me),
            script: [meSegment]
        )
        let remote = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .remote),
            script: [remoteSegment]
        )
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    crosstalkConfiguration: CrosstalkFilterConfiguration(isEnabled: true)
                )
            },
            permissionChecker: checker,
            sessionRecorder: recorder
        )

        await model.start()
        try await waitForCondition(timeoutSeconds: 6.5) {
            recorder.recordedSegments.contains(where: { $0.id == remoteID })
        }

        await model.stop()
        await model.waitForPendingPersistence()

        XCTAssertNil(model.mergedFinalSegmentsByID[meID])
        XCTAssertNotNil(model.mergedFinalSegmentsByID[remoteID])
        XCTAssertFalse(recorder.recordedSegments.contains(where: { $0.id == meID }))
        XCTAssertTrue(recorder.recordedSegments.contains(where: { $0.id == remoteID }))
    }

    /// F-10: record 后通过真实 SessionRecorder + 内存库撤回 .remove，最终数据库中不存在该片段。
    func testRetractedFinalSegmentDeletesFromRealDatabaseRecorder() async throws {
        let db = try ScribeDatabase.inMemory()
        let recorder = SessionRecorder(repository: db.repository, configuration: SessionRecorderConfiguration(batchSize: 1))
        let meID = UUID()
        let remoteID = UUID()

        let meSegment = Segment(
            id: meID,
            speaker: .me,
            start: 1.0,
            end: 2.0,
            text: "今天我们讨论一下项目进度",
            isFinal: true
        )
        let remoteSegment = Segment(
            id: remoteID,
            speaker: .remote,
            start: 1.05,
            end: 2.05,
            text: "今天我们讨论一下项目进度",
            isFinal: true
        )

        let capture = MockCaptureService(script: [
            .mic(TimedBuffer.silence(frames: 1600, hostTime: 100)),
            .remote(TimedBuffer.silence(frames: 1600, hostTime: 200)),
        ])
        let me = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .me),
            script: [meSegment]
        )
        let remote = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .remote),
            script: [remoteSegment]
        )
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    crosstalkConfiguration: CrosstalkFilterConfiguration(isEnabled: true)
                )
            },
            permissionChecker: checker,
            sessionRecorder: recorder
        )

        await model.start()
        try await waitForCondition(timeoutSeconds: 6.5) {
            (try? db.repository.fetchSegment(id: remoteID)) != nil
        }

        await model.stop()
        await model.waitForPendingPersistence()

        let fetchedMe = try db.repository.fetchSegment(id: meID)
        let fetchedRemote = try db.repository.fetchSegment(id: remoteID)
        XCTAssertNil(fetchedMe)
        XCTAssertNotNil(fetchedRemote)
    }

    /// F-10: remove 早于 record 的 save 完成时，deleteSegment 等待 flush 完成后删除，最终库中不存在。
    func testRemoveBeforeRecordSaveCompletesDeletesSegment() async throws {
        let db = try ScribeDatabase.inMemory()
        let slowRepo = ConfigurableDelayRepository(underlying: db.repository, saveDelayNanoseconds: 80_000_000)
        let recorder = SessionRecorder(repository: slowRepo, configuration: SessionRecorderConfiguration(batchSize: 1))

        let session = SessionRecord(id: UUID(), title: "延迟落盘测试", startedAt: Date(), engine: .whisper)
        let segID = UUID()
        let segment = Segment(id: segID, speaker: .me, start: 0.5, end: 1.5, text: "慢速写入片段", isFinal: true)

        try await recorder.begin(session: session)
        await recorder.record(segment)
        // 立即撤回，此时 saveSegments 仍在 sleep 中
        await recorder.deleteSegment(id: segID)
        await recorder.end()

        let fetched = try db.repository.fetchSegment(id: segID)
        XCTAssertNil(fetched)
    }

    /// F-10: remove 命中 SessionRecorder 未冲刷缓冲（batchSize > 1）时，end() 后库中不存在。
    func testRemoveUnflushedBufferedSegmentLeavesDatabaseEmptyAfterEnd() async throws {
        let db = try ScribeDatabase.inMemory()
        let recorder = SessionRecorder(repository: db.repository, configuration: SessionRecorderConfiguration(batchSize: 10))

        let session = SessionRecord(id: UUID(), title: "未冲刷缓冲测试", startedAt: Date(), engine: .whisper)
        let seg1 = Segment(id: UUID(), speaker: .me, start: 0.5, end: 1.5, text: "缓冲待撤回", isFinal: true)
        let seg2 = Segment(id: UUID(), speaker: .remote, start: 2.0, end: 3.0, text: "保留片段", isFinal: true)

        try await recorder.begin(session: session)
        await recorder.record(seg1)
        await recorder.record(seg2)
        await recorder.deleteSegment(id: seg1.id)
        await recorder.end()

        let fetched1 = try db.repository.fetchSegment(id: seg1.id)
        let fetched2 = try db.repository.fetchSegment(id: seg2.id)
        XCTAssertNil(fetched1)
        XCTAssertNotNil(fetched2)
    }

    /// F-10: volatile 撤回或未知 id 时，不会调用 recorder.deleteSegment / deleteSegmentAsync。
    func testRemoveVolatileOrUnknownIdDoesNotCallDeleteSegment() async throws {
        let db = try ScribeDatabase.inMemory()
        let spyRepo = ConfigurableDelayRepository(underlying: db.repository)
        let recorder = SessionRecorder(repository: spyRepo, configuration: SessionRecorderConfiguration(batchSize: 1))
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker,
            sessionRecorder: recorder
        )

        await model.start()
        try await waitForCondition { model.sessionState == .recording }

        let volatileID = UUID()
        let unknownID = UUID()
        model.handleSegmentMutation(.upsert(Segment(id: volatileID, speaker: .me, start: 0.2, end: 0.8, text: "草稿", isFinal: false)))
        model.handleSegmentMutation(.remove(volatileID))
        model.handleSegmentMutation(.remove(unknownID))

        await model.stop()
        await model.waitForPendingPersistence()

        XCTAssertEqual(spyRepo.deleteSegmentCallCount, 0)
    }

    /// F-10: deleteSegmentAsync 抛错时不影响后续片段正常落盘。
    func testDeleteSegmentFailureDoesNotBlockSubsequentPersistence() async throws {
        let db = try ScribeDatabase.inMemory()
        let failingRepo = ConfigurableDelayRepository(underlying: db.repository, failDelete: true)
        let recorder = SessionRecorder(repository: failingRepo, configuration: SessionRecorderConfiguration(batchSize: 1))

        let session = SessionRecord(id: UUID(), title: "删库失败容错测试", startedAt: Date(), engine: .whisper)
        let seg1 = Segment(id: UUID(), speaker: .me, start: 0.5, end: 1.0, text: "先写入再删除失败", isFinal: true)
        let seg2 = Segment(id: UUID(), speaker: .remote, start: 1.5, end: 2.5, text: "后续片段仍应落盘", isFinal: true)

        try await recorder.begin(session: session)
        await recorder.record(seg1)
        await recorder.deleteSegment(id: seg1.id)
        await recorder.record(seg2)
        await recorder.end()

        XCTAssertEqual(failingRepo.deleteSegmentCallCount, 1)
        let fetched2 = try db.repository.fetchSegment(id: seg2.id)
        XCTAssertEqual(fetched2?.text, "后续片段仍应落盘")
    }
}

private final class ConfigurableDelayRepository: ScribeRepository, @unchecked Sendable {
    private let underlying: any ScribeRepository
    private let saveDelayNanoseconds: UInt64
    private let failDelete: Bool
    private let lock = NSLock()
    private var _deleteSegmentCallCount = 0

    var deleteSegmentCallCount: Int {
        lock.withLock { _deleteSegmentCallCount }
    }

    init(
        underlying: any ScribeRepository,
        saveDelayNanoseconds: UInt64 = 0,
        failDelete: Bool = false
    ) {
        self.underlying = underlying
        self.saveDelayNanoseconds = saveDelayNanoseconds
        self.failDelete = failDelete
    }

    func insertSession(_ session: SessionRecord) throws { try underlying.insertSession(session) }
    func updateSession(_ session: SessionRecord) throws { try underlying.updateSession(session) }
    func saveSession(_ session: SessionRecord) throws { try underlying.saveSession(session) }
    func deleteSession(id: UUID) throws { try underlying.deleteSession(id: id) }
    func fetchSession(id: UUID) throws -> SessionRecord? { try underlying.fetchSession(id: id) }
    func fetchAllSessions() throws -> [SessionRecord] { try underlying.fetchAllSessions() }
    func saveSegment(_ segment: Segment, forSession sessionId: UUID) throws { try underlying.saveSegment(segment, forSession: sessionId) }
    func saveSegments(_ segments: [Segment], forSession sessionId: UUID) throws { try underlying.saveSegments(segments, forSession: sessionId) }
    func saveSegmentsAsync(_ segments: [Segment], forSession sessionId: UUID) async throws {
        if saveDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: saveDelayNanoseconds)
        }
        try await underlying.saveSegmentsAsync(segments, forSession: sessionId)
    }
    func deleteSegment(id: UUID) throws { try underlying.deleteSegment(id: id) }
    func deleteSegmentAsync(id: UUID) async throws {
        lock.withLock { _deleteSegmentCallCount += 1 }
        if failDelete {
            throw StorageError.invalidData("simulated delete failure")
        }
        try await underlying.deleteSegmentAsync(id: id)
    }
    func deleteSegments(forSession sessionId: UUID) throws { try underlying.deleteSegments(forSession: sessionId) }
    func fetchSegment(id: UUID) throws -> Segment? { try underlying.fetchSegment(id: id) }
    func fetchStoredSegment(id: UUID) throws -> StoredSegment? { try underlying.fetchStoredSegment(id: id) }
    func fetchSegments(forSession sessionId: UUID) throws -> [Segment] { try underlying.fetchSegments(forSession: sessionId) }
    func fetchStoredSegments(forSession sessionId: UUID) throws -> [StoredSegment] { try underlying.fetchStoredSegments(forSession: sessionId) }
    func fetchHotwords() throws -> [HotwordRecord] { try underlying.fetchHotwords() }
    func saveHotword(_ hotword: HotwordRecord) throws -> HotwordRecord { try underlying.saveHotword(hotword) }
    func deleteHotword(id: Int64) throws { try underlying.deleteHotword(id: id) }
    func deleteHotword(word: String) throws { try underlying.deleteHotword(word: word) }
    func settingValue(forKey key: String) throws -> String? { try underlying.settingValue(forKey: key) }
    func setSettingValue(_ value: String?, forKey key: String) throws { try underlying.setSettingValue(value, forKey: key) }
    func observeSessionsStream() -> AsyncStream<[SessionRecord]> { underlying.observeSessionsStream() }
    func observeSegmentsStream(forSession sessionId: UUID) -> AsyncStream<[Segment]> { underlying.observeSegmentsStream(forSession: sessionId) }
    func fetchUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> [UnfinishedSession] { try await underlying.fetchUnfinishedSessions(excluding: activeSessionId) }
    func recover(sessionId: UUID) async throws -> SessionRecord { try await underlying.recover(sessionId: sessionId) }
    func discard(sessionId: UUID) async throws { try await underlying.discard(sessionId: sessionId) }
    func cleanupEmptyUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> Int { try await underlying.cleanupEmptyUnfinishedSessions(excluding: activeSessionId) }
}
