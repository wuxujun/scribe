import AVFoundation
import Foundation
@testable import Scribe
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import ScribeStorage
import XCTest

// MARK: - 测试替身

/// 记录生命周期调用顺序的有序事件日志（用于验证 `stop → writer.finish → recorder.end(audioPath:)`）。
private final class LifecycleOrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []

    func record(_ event: String) {
        lock.withLock { _events.append(event) }
    }

    var events: [String] {
        lock.withLock { _events }
    }
}

/// `AudioArchiveWriting` 测试替身：记录创建的 `sessionId`、收到的 buffer、`sessionOrigin`、首包到达时的 `originAtFirstAudioTap` 以及 `finish(updating:in:)` 调用。
private final class SpyAudioArchiveWriter: AudioArchiveWriting, @unchecked Sendable {
    let sessionId: UUID
    private let orderLog: LifecycleOrderLog?
    private let lock = NSLock()
    private var _sessionOrigin: UInt64?
    private var _didReceiveFirstAudioTap: Bool = false
    private var _originAtFirstAudioTap: UInt64?
    private var _firstAudioTapBufferHostTime: UInt64?
    private var _setSessionOriginCallCount: Int = 0
    private var _meBuffersCount: Int = 0
    private var _remoteBuffersCount: Int = 0
    private var _finishCallCount: Int = 0
    var simulatedReturnPath: String?

    init(sessionId: UUID, sessionOrigin: UInt64? = nil, orderLog: LifecycleOrderLog? = nil) {
        self.sessionId = sessionId
        self._sessionOrigin = sessionOrigin
        self.orderLog = orderLog
        self.simulatedReturnPath = AudioArchiveWriter.relativeAudioPath(for: sessionId)
    }

    var sessionOrigin: UInt64? { lock.withLock { _sessionOrigin } }
    var didReceiveFirstAudioTap: Bool { lock.withLock { _didReceiveFirstAudioTap } }
    var originAtFirstAudioTap: UInt64? { lock.withLock { _originAtFirstAudioTap } }
    var firstAudioTapBufferHostTime: UInt64? { lock.withLock { _firstAudioTapBufferHostTime } }
    var setSessionOriginCallCount: Int { lock.withLock { _setSessionOriginCallCount } }
    var meBuffersCount: Int { lock.withLock { _meBuffersCount } }
    var remoteBuffersCount: Int { lock.withLock { _remoteBuffersCount } }
    var finishCallCount: Int { lock.withLock { _finishCallCount } }

    var audioTap: SessionManager.AudioTap {
        { [weak self] buffer, speaker in
            guard let self else { return }
            self.lock.withLock {
                if !self._didReceiveFirstAudioTap {
                    self._didReceiveFirstAudioTap = true
                    self._originAtFirstAudioTap = self._sessionOrigin
                    self._firstAudioTapBufferHostTime = buffer.hostTime
                }
                if speaker == .me {
                    self._meBuffersCount += 1
                } else {
                    self._remoteBuffersCount += 1
                }
            }
        }
    }

    func setSessionOrigin(_ sessionOrigin: UInt64) {
        lock.withLock {
            _setSessionOriginCallCount += 1
            _sessionOrigin = sessionOrigin
        }
    }

    func finish(updating session: inout SessionRecord, in repository: (any ScribeRepository)?) async -> String? {
        lock.withLock { _finishCallCount += 1 }
        orderLog?.record("writer.finish")
        if let relPath = simulatedReturnPath {
            session.audioPath = relPath
            if let repository {
                let updated = session
                if (try? await repository.fetchSessionAsync(id: updated.id)) != nil {
                    try? await repository.updateSessionAsync(updated)
                } else {
                    try? await repository.saveSessionAsync(updated)
                }
            }
            return relPath
        }
        return nil
    }
}

/// 包装 `SessionRecording` 以记录 `recorder.end` 的调用顺序与 `audioPath` 参数。
private final class OrderTrackingSessionRecorder: SessionRecording, @unchecked Sendable {
    let underlying: any SessionRecording
    let orderLog: LifecycleOrderLog
    private let lock = NSLock()
    private var _endedAudioPaths: [String?] = []

    var endedAudioPaths: [String?] {
        lock.withLock { _endedAudioPaths }
    }

    init(underlying: any SessionRecording, orderLog: LifecycleOrderLog) {
        self.underlying = underlying
        self.orderLog = orderLog
    }

    func begin(session: SessionRecord) async throws {
        orderLog.record("recorder.begin")
        try await underlying.begin(session: session)
    }

    func record(_ segment: Segment) async {
        orderLog.record("recorder.record")
        await underlying.record(segment)
    }

    func deleteSegment(id: UUID) async {
        orderLog.record("recorder.deleteSegment")
        await underlying.deleteSegment(id: id)
    }

    func end(endedAt: Date, audioPath: String?) async {
        lock.withLock { _endedAudioPaths.append(audioPath) }
        orderLog.record("recorder.end(\(audioPath ?? "nil"))")
        await underlying.end(endedAt: endedAt, audioPath: audioPath)
    }
}

/// 单轨播放器测试替身（不依赖硬件音频输出，确定性验证加载、播放、暂停、跳转与声道音量）。
private final class StubSingleTrackAudioPlayer: SingleTrackAudioPlaying {
    let url: URL
    let duration: TimeInterval
    var currentTime: TimeInterval = 0
    var isPlaying: Bool = false
    var volume: Float = 1.0
    private(set) var playCallCount: Int = 0
    private(set) var pauseCallCount: Int = 0
    private(set) var stopCallCount: Int = 0

    init(url: URL, duration: TimeInterval = 60.0) {
        self.url = url
        self.duration = duration
    }

    @discardableResult
    func prepareToPlay() -> Bool { true }

    @discardableResult
    func play() -> Bool {
        playCallCount += 1
        isPlaying = true
        return true
    }

    func pause() {
        pauseCallCount += 1
        isPlaying = false
    }

    func stop() {
        stopCallCount += 1
        isPlaying = false
        currentTime = 0
    }
}

// MARK: - D-6c 单元测试

@MainActor
final class AudioArchivePlaybackTests: XCTestCase {
    private var tempBaseDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeAppAudioTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBaseDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempBaseDir {
            try? FileManager.default.removeItem(at: tempBaseDir)
        }
        tempBaseDir = nil
        try super.tearDownWithError()
    }

    private func waitUntil(
        timeout: TimeInterval = 4.0,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for condition after \(timeout)s")
    }

    // MARK: - 1. 开关关闭时不创建 writer、不注入 audioTap、不产生文件

    func testSaveAudioDisabledDoesNotCreateWriterOrFiles() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        XCTAssertFalse(store.saveAudioRecording, "默认应关闭保存录音")

        var writerFactoryCallCount = 0
        var receivedAudioTapInSessionManager: SessionManager.AudioTap?
        let mockRecorder = MockSessionRecorder()

        let baseDir = self.tempBaseDir!
        let model = AppModel(
            tapAwareSessionManagerFactory: { _, audioTap, machTimeProvider in
                receivedAudioTapInSessionManager = audioTap
                let capture = MockCaptureService(script: [
                    .mic(.silence(frames: 1600, hostTime: 1000)),
                    .remote(.silence(frames: 1600, hostTime: 1000))
                ])
                let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
                let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    machTimeProvider: machTimeProvider,
                    audioTap: audioTap
                )
                return (manager, nil)
            },
            audioArchiveWriterFactory: { sessionId, sessionOrigin in
                writerFactoryCallCount += 1
                return AudioArchiveWriter(sessionId: sessionId, sessionOrigin: sessionOrigin, baseDirectoryURL: baseDir)
            },
            audioRepository: db.repository,
            settingsStore: store,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            windowManager: MockPermissionsWindowManager(),
            subtitleViewModel: SubtitleViewModel(),
            subtitleWindowManager: MockSubtitleWindowManager(),
            sessionRecorder: mockRecorder
        )

        await model.start()
        try await waitUntil { model.sessionState == .recording }
        let sessionID = try XCTUnwrap(model.currentSessionRecord?.id)

        XCTAssertEqual(writerFactoryCallCount, 0, "开关关闭时不得调用 audioArchiveWriterFactory")
        XCTAssertNil(model.currentAudioArchiveWriter, "开关关闭时 currentAudioArchiveWriter 必须为 nil")
        XCTAssertNil(receivedAudioTapInSessionManager, "开关关闭时传给 SessionManager 的 audioTap 必须为 nil")

        await model.stop()
        try await waitUntil { model.sessionState == .idle }
        await model.waitForPendingPersistence()

        XCTAssertEqual(mockRecorder.endCount, 1)
        XCTAssertNil(mockRecorder.lastEndedAudioPath, "开关关闭时 recorder.end 的 audioPath 应为 nil")

        let sessionDir = AudioArchiveWriter.sessionDirectoryURL(for: sessionID, baseDirectoryURL: baseDir)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sessionDir.path),
            "开关关闭时不得在磁盘产生音频目录"
        )
    }

    // MARK: - 2. 开关开启时创建 writer、强持有、按顺序 stop → writer.finish → recorder.end 写回 audioPath

    func testSaveAudioEnabledCreatesWriterAndPersistsAudioPathInOrder() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        store.saveAudioRecording = true

        let orderLog = LifecycleOrderLog()
        let realRecorder = SessionRecorder(database: db)
        let trackedRecorder = OrderTrackingSessionRecorder(underlying: realRecorder, orderLog: orderLog)

        var createdSpyWriter: SpyAudioArchiveWriter?
        let seg = Segment(speaker: .remote, start: 0.0, end: 1.0, text: "录音归档测试", isFinal: true)

        let model = AppModel(
            tapAwareSessionManagerFactory: { _, audioTap, machTimeProvider in
                XCTAssertNotNil(audioTap, "开启保存录音时必须向 SessionManager 注入非 nil 的 audioTap")
                let capture = MockCaptureService(script: [
                    .mic(.silence(frames: 1600, hostTime: 1000)),
                    .remote(.silence(frames: 1600, hostTime: 1000))
                ])
                let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
                let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote), script: [seg])
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    machTimeProvider: machTimeProvider,
                    audioTap: audioTap
                )
                return (manager, nil)
            },
            audioArchiveWriterFactory: { sessionId, sessionOrigin in
                let spy = SpyAudioArchiveWriter(sessionId: sessionId, sessionOrigin: sessionOrigin, orderLog: orderLog)
                createdSpyWriter = spy
                return spy
            },
            audioRepository: db.repository,
            settingsStore: store,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            windowManager: MockPermissionsWindowManager(),
            subtitleViewModel: SubtitleViewModel(),
            subtitleWindowManager: MockSubtitleWindowManager(),
            sessionRecorder: trackedRecorder
        )

        await model.start()
        try await waitUntil { model.sessionState == .recording }

        let sessionID = try XCTUnwrap(model.currentSessionRecord?.id)
        let spyWriter = try XCTUnwrap(createdSpyWriter)
        XCTAssertEqual(spyWriter.sessionId, sessionID)
        XCTAssertNotNil(model.currentAudioArchiveWriter, "录制期间 AppModel 必须强持有 writer（因为 audioTap 内部为 weak self）")
        XCTAssertNotNil(spyWriter.sessionOrigin, "启动成功后应将 SessionManager.sessionOrigin 同步给 writer")

        // 等待两路音频经 SessionManager 的 audioTap 送达 writer，且片段到达
        try await waitUntil(timeout: 6.5) {
            spyWriter.meBuffersCount >= 1 && spyWriter.remoteBuffersCount >= 1 && !model.recentSegments.isEmpty
        }

        await model.stop()
        orderLog.record("manager.stop.returned")
        try await waitUntil { model.sessionState == .idle }
        await model.waitForPendingPersistence()

        let expectedRelPath = AudioArchiveWriter.relativeAudioPath(for: sessionID)
        XCTAssertEqual(spyWriter.finishCallCount, 1)
        XCTAssertEqual(trackedRecorder.endedAudioPaths, [expectedRelPath])
        XCTAssertEqual(model.currentSessionRecord?.audioPath, expectedRelPath)

        // 验证数据库中的 SessionRecord 已写回 audioPath 与 endedAt
        let storedSession = try await db.repository.fetchSessionAsync(id: sessionID)
        XCTAssertEqual(storedSession?.audioPath, expectedRelPath)
        XCTAssertNotNil(storedSession?.endedAt)

        // 验证生命周期顺序：manager.stop 完成 → writer.finish → recorder.end(audioPath:)
        let events = orderLog.events
        let stopIndex = try XCTUnwrap(events.firstIndex(of: "manager.stop.returned"))
        let finishIndex = try XCTUnwrap(events.firstIndex(of: "writer.finish"))
        let endIndex = try XCTUnwrap(events.firstIndex(of: "recorder.end(\(expectedRelPath))"))
        XCTAssertLessThan(stopIndex, finishIndex, "必须在 SessionManager.stop() 完成后才调用 writer.finish")
        XCTAssertLessThan(finishIndex, endIndex, "必须在 writer.finish 完成后才调用 recorder.end(endedAt:audioPath:)")
    }

    // MARK: - 3. 真实 AudioArchiveWriter 端到端写入 .m4a 与写回数据库

    func testRealAudioArchiveWriterIntegrationWithAppModel() async throws {
        let baseDir = self.tempBaseDir!
        let db = try ScribeDatabase(writer: ScribeDatabase.makeInMemory(), audioBaseDirectoryURL: baseDir)
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        store.saveAudioRecording = true

        let recorder = SessionRecorder(database: db)

        let model = AppModel(
            tapAwareSessionManagerFactory: { _, audioTap, machTimeProvider in
                let capture = MockCaptureService(script: [
                    .mic(.silence(frames: 4800, hostTime: 1000)),
                    .remote(.silence(frames: 4800, hostTime: 1000))
                ])
                let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
                let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    machTimeProvider: machTimeProvider,
                    audioTap: audioTap
                )
                return (manager, nil)
            },
            audioArchiveWriterFactory: { sessionId, sessionOrigin in
                AudioArchiveWriter(sessionId: sessionId, sessionOrigin: sessionOrigin, baseDirectoryURL: baseDir)
            },
            machTimeProvider: { 1000 },
            audioRepository: db.repository,
            settingsStore: store,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            windowManager: MockPermissionsWindowManager(),
            subtitleViewModel: SubtitleViewModel(),
            subtitleWindowManager: MockSubtitleWindowManager(),
            sessionRecorder: recorder
        )

        await model.start()
        try await waitUntil { model.sessionState == .recording }
        let sessionID = try XCTUnwrap(model.currentSessionRecord?.id)

        // 给后台写入任务一点时间处理 buffer
        try await Task.sleep(nanoseconds: 100_000_000)

        await model.stop()
        try await waitUntil { model.sessionState == .idle }
        await model.waitForPendingPersistence()

        let expectedRelPath = AudioArchiveWriter.relativeAudioPath(for: sessionID)
        let fetched = try await db.repository.fetchSessionAsync(id: sessionID)
        XCTAssertEqual(fetched?.audioPath, expectedRelPath)

        let sessionDir = AudioArchiveWriter.resolveDirectoryURL(relativeAudioPath: expectedRelPath, baseDirectoryURL: baseDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionDir.appendingPathComponent("me.m4a").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionDir.appendingPathComponent("remote.m4a").path))
    }

    // MARK: - 4. 历史详情播放控件展示、时间戳跳转计算、播放高亮与声道切换

    func testHistoryAudioPlaybackSeekHighlightAndTrackSwitch() async throws {
        let baseDir = self.tempBaseDir!
        let db = try ScribeDatabase.inMemory()
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        // 1) 会话 A：无音频（audioPath == nil 且磁盘无目录）→ 不显示播放控件
        let sessionNoAudio = SessionRecord(
            id: UUID(),
            title: "无录音会话",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_000_060),
            engine: .whisper,
            audioPath: nil
        )
        // 2) 会话 B：有双轨音频（60 秒）
        let sessionWithAudioID = UUID()
        let relPath = AudioArchiveWriter.relativeAudioPath(for: sessionWithAudioID)
        let sessionDir = AudioArchiveWriter.resolveDirectoryURL(relativeAudioPath: relPath, baseDirectoryURL: baseDir)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        try Data("stub-me".utf8).write(to: sessionDir.appendingPathComponent("me.m4a"))
        try Data("stub-remote".utf8).write(to: sessionDir.appendingPathComponent("remote.m4a"))

        let sessionWithAudio = SessionRecord(
            id: sessionWithAudioID,
            title: "有录音会话",
            startedAt: Date(timeIntervalSince1970: 1_700_001_000),
            endedAt: Date(timeIntervalSince1970: 1_700_001_060),
            engine: .whisper,
            audioPath: relPath
        )

        let seg1 = Segment(id: UUID(), speaker: .remote, start: 2.0, end: 6.5, text: "第一句对方发言", isFinal: true)
        let seg2 = Segment(id: UUID(), speaker: .me, start: 12.25, end: 18.0, text: "第二句我方回应", isFinal: true)
        let seg3 = Segment(id: UUID(), speaker: .remote, start: 25.0, end: 32.0, text: "第三句总结", isFinal: true)

        try await db.repository.insertSessionAsync(sessionNoAudio)
        try await db.repository.insertSessionAsync(sessionWithAudio)
        try await db.repository.saveSegmentsAsync([seg1, seg2, seg3], forSession: sessionWithAudio.id)

        var createdPlayers: [String: StubSingleTrackAudioPlayer] = [:]
        let playerController = SessionAudioPlayerController(
            playerFactory: { url in
                let stub = StubSingleTrackAudioPlayer(url: url, duration: 60.0)
                createdPlayers[url.lastPathComponent] = stub
                return stub
            },
            baseDirectoryURLProvider: { baseDir }
        )

        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            audioPlayerController: playerController
        )
        defer { vm.stopObserving() }

        try await waitUntil { vm.visibleSessions.count == 2 }

        // A. 选中无音频会话：不显示播放控件
        vm.selectedSessionID = sessionNoAudio.id
        XCTAssertEqual(vm.audioAvailability, .none)
        XCTAssertFalse(vm.shouldShowAudioPlayerSection, "无音频会话绝不显示播放控件栏（不做假按钮）")
        XCTAssertFalse(vm.isAudioPlayable)

        // B. 选中有音频会话：显示播放控件，加载 me.m4a 与 remote.m4a
        vm.selectedSessionID = sessionWithAudio.id
        try await waitUntil { !vm.isLoadingSegments && vm.segments.count == 3 }

        XCTAssertTrue(vm.shouldShowAudioPlayerSection)
        XCTAssertTrue(vm.isAudioPlayable)
        XCTAssertTrue(vm.hasMeAudioTrack)
        XCTAssertTrue(vm.hasRemoteAudioTrack)
        XCTAssertEqual(vm.audioDuration, 60.0, accuracy: 0.001)
        XCTAssertEqual(vm.audioTrackMode, AudioPlaybackTrackMode.both)

        let meStub = try XCTUnwrap(createdPlayers["me.m4a"])
        let remoteStub = try XCTUnwrap(createdPlayers["remote.m4a"])

        // C. 点击第二条片段时间戳：跳转到 12.25s 并自动播放，且高亮 seg2
        vm.selectSegmentTimestamp(seg2)
        XCTAssertTrue(vm.isAudioPlaying)
        XCTAssertEqual(vm.audioCurrentTime, 12.25, accuracy: 0.001)
        XCTAssertEqual(meStub.currentTime, 12.25, accuracy: 0.001)
        XCTAssertEqual(remoteStub.currentTime, 12.25, accuracy: 0.001)
        XCTAssertEqual(vm.playingSegmentID, seg2.id)
        XCTAssertEqual(vm.highlightedSegmentID, seg2.id)
        XCTAssertTrue(vm.isSegmentHighlighted(seg2))
        XCTAssertFalse(vm.isSegmentHighlighted(seg1))

        // D. 模拟播放进度推进到第三条片段（27.5s）→ 高亮自动跟随到 seg3
        meStub.currentTime = 27.5
        remoteStub.currentTime = 27.5
        vm.refreshAudioPlaybackProgress()
        XCTAssertEqual(vm.audioCurrentTime, 27.5, accuracy: 0.001)
        XCTAssertEqual(vm.playingSegmentID, seg3.id)
        XCTAssertEqual(vm.highlightedSegmentID, seg3.id)
        XCTAssertTrue(vm.isSegmentHighlighted(seg3))
        XCTAssertFalse(vm.isSegmentHighlighted(seg2))

        // E. 越界跳转计算校验（负数夹紧到 0，超出总时长夹紧到 duration）
        let clampedNegative = vm.seekAudio(to: -15.0, autoPlay: false)
        XCTAssertEqual(clampedNegative, 0.0, accuracy: 0.001)
        let clampedOverflow = vm.seekAudio(to: 999.0, autoPlay: false)
        XCTAssertEqual(clampedOverflow, 60.0, accuracy: 0.001)

        // F. 声道切换验证（混合 / 仅我 / 仅对方）
        vm.audioTrackMode = .meOnly
        XCTAssertEqual(meStub.volume, 1.0, accuracy: 0.001)
        XCTAssertEqual(remoteStub.volume, 0.0, accuracy: 0.001)

        vm.audioTrackMode = .remoteOnly
        XCTAssertEqual(meStub.volume, 0.0, accuracy: 0.001)
        XCTAssertEqual(remoteStub.volume, 1.0, accuracy: 0.001)

        vm.audioTrackMode = .both
        XCTAssertEqual(meStub.volume, 1.0, accuracy: 0.001)
        XCTAssertEqual(remoteStub.volume, 1.0, accuracy: 0.001)
    }

    // MARK: - 5. 删除联动与 D-5 恢复会话音频不完整/不可用容错

    func testDeleteSessionRemovesAudioDirectoryAndRecoveredSessionHandlesIncompleteAudio() async throws {
        let baseDir = self.tempBaseDir!
        let db = try ScribeDatabase(writer: ScribeDatabase.makeInMemory(), audioBaseDirectoryURL: baseDir)
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        // 1) 创建会话并生成音频目录
        let sessionID = UUID()
        let relPath = AudioArchiveWriter.relativeAudioPath(for: sessionID)
        let sessionDir = AudioArchiveWriter.resolveDirectoryURL(relativeAudioPath: relPath, baseDirectoryURL: baseDir)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        try Data("valid-audio".utf8).write(to: sessionDir.appendingPathComponent("me.m4a"))
        try Data("valid-audio".utf8).write(to: sessionDir.appendingPathComponent("remote.m4a"))

        let session = SessionRecord(
            id: sessionID,
            title: "待删除录音会话",
            startedAt: Date(timeIntervalSince1970: 1_700_002_000),
            endedAt: Date(timeIntervalSince1970: 1_700_002_060),
            engine: .whisper,
            audioPath: relPath
        )
        try await db.repository.insertSessionAsync(session)

        // 2) 创建 D-5 恢复的会话（其中 remote.m4a 损坏不可读，仅 me.m4a 可播放前 15 秒，而会话总长 40 秒）
        let partialRecoveredID = UUID()
        let partialDir = AudioArchiveWriter.sessionDirectoryURL(for: partialRecoveredID, baseDirectoryURL: baseDir)
        try FileManager.default.createDirectory(at: partialDir, withIntermediateDirectories: true)
        try Data("ok-me".utf8).write(to: partialDir.appendingPathComponent("me.m4a"))
        try Data("corrupted-remote".utf8).write(to: partialDir.appendingPathComponent("remote.m4a"))

        let partialRecoveredSession = SessionRecord(
            id: partialRecoveredID,
            title: "崩溃会话(已恢复)",
            startedAt: Date(timeIntervalSince1970: 1_700_003_000),
            endedAt: Date(timeIntervalSince1970: 1_700_003_040),
            engine: .whisper,
            audioPath: nil // 模拟崩溃前尚未调用 writer.finish 写回 audioPath，但磁盘已有目录
        )
        try await db.repository.insertSessionAsync(partialRecoveredSession)

        // 3) 创建 D-5 恢复的会话（两个 m4a 都未写完 moov 头而完全不可读）
        let corruptedRecoveredID = UUID()
        let corruptedDir = AudioArchiveWriter.sessionDirectoryURL(for: corruptedRecoveredID, baseDirectoryURL: baseDir)
        try FileManager.default.createDirectory(at: corruptedDir, withIntermediateDirectories: true)
        try Data("corrupted-both".utf8).write(to: corruptedDir.appendingPathComponent("me.m4a"))

        let corruptedRecoveredSession = SessionRecord(
            id: corruptedRecoveredID,
            title: "完全损坏会话(已恢复)",
            startedAt: Date(timeIntervalSince1970: 1_700_004_000),
            endedAt: Date(timeIntervalSince1970: 1_700_004_030),
            engine: .whisper,
            audioPath: nil
        )
        try await db.repository.insertSessionAsync(corruptedRecoveredSession)

        struct CorruptedAudioError: Error {}
        let playerController = SessionAudioPlayerController(
            playerFactory: { url in
                let data = (try? Data(contentsOf: url)) ?? Data()
                let content = String(data: data, encoding: .utf8) ?? ""
                if content.hasPrefix("corrupted") {
                    throw CorruptedAudioError()
                }
                return StubSingleTrackAudioPlayer(url: url, duration: 15.0)
            },
            baseDirectoryURLProvider: { baseDir }
        )

        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            undoDeleteDuration: .zero,
            audioPlayerController: playerController
        )
        defer { vm.stopObserving() }

        try await waitUntil { vm.visibleSessions.count == 3 }

        // A. 验证部分可用的 D-5 恢复会话：能播放可用的 me.m4a，并带有提示
        vm.selectedSessionID = partialRecoveredID
        XCTAssertTrue(vm.isAudioPlayable)
        XCTAssertTrue(vm.hasMeAudioTrack)
        XCTAssertFalse(vm.hasRemoteAudioTrack)
        XCTAssertEqual(vm.audioTrackMode, AudioPlaybackTrackMode.meOnly)
        if case let .playable(hasMe, hasRemote, warning) = vm.audioAvailability {
            XCTAssertTrue(hasMe)
            XCTAssertFalse(hasRemote)
            XCTAssertNotNil(warning, "单轨损坏时应提示部分音轨可用")
        } else {
            XCTFail("Expected .playable for partially recovered session, got \(vm.audioAvailability)")
        }

        // B. 验证完全不可读的 D-5 恢复会话：显示不可用提示，不崩溃
        vm.selectedSessionID = corruptedRecoveredID
        XCTAssertFalse(vm.isAudioPlayable)
        XCTAssertTrue(vm.shouldShowAudioPlayerSection)
        if case let .unavailable(reason) = vm.audioAvailability {
            XCTAssertFalse(reason.isEmpty)
        } else {
            XCTFail("Expected .unavailable for corrupted recovered session, got \(vm.audioAvailability)")
        }

        // C. 验证删除会话联动删除音频目录
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionDir.path))
        vm.requestDeleteSession(session)
        await vm.commitPendingDeletionImmediately()

        let deletedInDB = try await db.repository.fetchSessionAsync(id: sessionID)
        XCTAssertNil(deletedInDB)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sessionDir.path),
            "删除会话后对应的音频目录必须一并删除"
        )
    }

    // MARK: - 6. D-6c 修订：首包 audioTap 到达时 writer 已持有非 nil 的 sessionOrigin 且等于 manager.sessionOrigin

    func testWriterHasNonNilSessionOriginEqualToManagerOriginOnFirstAudioTap() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        store.saveAudioRecording = true

        let expectedOrigin: UInt64 = 123_456_789
        let firstBufferHostTime: UInt64 = expectedOrigin + 50_000_000
        var createdSpyWriter: SpyAudioArchiveWriter?

        let model = AppModel(
            tapAwareSessionManagerFactory: { _, audioTap, machTimeProvider in
                let capture = MockCaptureService(script: [
                    .mic(.silence(frames: 1600, hostTime: firstBufferHostTime)),
                    .remote(.silence(frames: 1600, hostTime: firstBufferHostTime))
                ])
                let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
                let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    machTimeProvider: machTimeProvider,
                    audioTap: audioTap
                )
                return (manager, nil)
            },
            audioArchiveWriterFactory: { sessionId, sessionOrigin in
                let spy = SpyAudioArchiveWriter(sessionId: sessionId, sessionOrigin: sessionOrigin)
                createdSpyWriter = spy
                return spy
            },
            machTimeProvider: { expectedOrigin },
            audioRepository: db.repository,
            settingsStore: store,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            windowManager: MockPermissionsWindowManager(),
            subtitleViewModel: SubtitleViewModel(),
            subtitleWindowManager: MockSubtitleWindowManager(),
            sessionRecorder: MockSessionRecorder()
        )

        await model.start()
        try await waitUntil { model.sessionState == .recording }

        let spyWriter = try XCTUnwrap(createdSpyWriter)
        let manager = try XCTUnwrap(model.currentSessionManager)
        let managerOrigin = await manager.sessionOrigin
        XCTAssertEqual(managerOrigin, expectedOrigin)

        try await waitUntil {
            spyWriter.didReceiveFirstAudioTap && spyWriter.meBuffersCount >= 1 && spyWriter.remoteBuffersCount >= 1
        }

        XCTAssertNotNil(
            spyWriter.originAtFirstAudioTap,
            "writer 替身在收到第一个 audioTap 回调时 sessionOrigin 必须已非 nil"
        )
        XCTAssertEqual(
            spyWriter.originAtFirstAudioTap,
            managerOrigin,
            "writer 替身在收到第一个 audioTap 回调时的 sessionOrigin 必须等于 manager.sessionOrigin"
        )
        XCTAssertEqual(spyWriter.sessionOrigin, expectedOrigin)
        XCTAssertEqual(
            spyWriter.setSessionOriginCallCount,
            0,
            "origin 已在构造 writer 时传入，不应在 manager.start 返回后才通过 setSessionOrigin 补设"
        )

        await model.stop()
        try await waitUntil { model.sessionState == .idle }
        await model.waitForPendingPersistence()
    }

    // MARK: - 7. D-6c 修订：采集在 start 返回前即送出 buffer（含采集启动延迟），writer 的 origin 仍等于会话起点

    func testEarlyBuffersBeforeStartReturnsKeepSessionOriginAndPrependStartupSilence() async throws {
        let baseDir = self.tempBaseDir!
        let db = try ScribeDatabase(writer: ScribeDatabase.makeInMemory(), audioBaseDirectoryURL: baseDir)
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        store.saveAudioRecording = true

        // 模拟会话起点为 1_000_000_000 ticks，而采集在 start 返回前送出的首包带有 0.25s（4000 帧 @ 16kHz）的采集启动延迟
        let converter = AudioHostTimeConverter(numer: 1, denom: 1)
        let expectedOrigin: UInt64 = 1_000_000_000
        let startupDelayTicks = converter.secondsToTicks(0.25)
        let delayedFirstBufferHostTime = expectedOrigin + startupDelayTicks

        var createdRealWriter: AudioArchiveWriter?
        var observedOriginAtFirstTap: UInt64?
        let tapLock = NSLock()

        let model = AppModel(
            tapAwareSessionManagerFactory: { _, audioTap, machTimeProvider in
                // MockCaptureService 在 start(filter:) 返回前即把 script 中的 buffer 送入流
                let capture = MockCaptureService(script: [
                    .mic(.silence(frames: 4800, hostTime: delayedFirstBufferHostTime)),
                    .remote(.silence(frames: 4800, hostTime: delayedFirstBufferHostTime))
                ])
                let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
                let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
                let wrappedTap: SessionManager.AudioTap = { buffer, speaker in
                    audioTap?(buffer, speaker)
                    tapLock.withLock {
                        if observedOriginAtFirstTap == nil {
                            observedOriginAtFirstTap = machTimeProvider()
                        }
                    }
                }
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    machTimeProvider: machTimeProvider,
                    audioTap: wrappedTap
                )
                return (manager, nil)
            },
            audioArchiveWriterFactory: { sessionId, sessionOrigin in
                let writer = AudioArchiveWriter(
                    sessionId: sessionId,
                    sessionOrigin: sessionOrigin,
                    baseDirectoryURL: baseDir,
                    timeConverter: converter
                )
                createdRealWriter = writer
                return writer
            },
            machTimeProvider: { expectedOrigin },
            audioRepository: db.repository,
            settingsStore: store,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            windowManager: MockPermissionsWindowManager(),
            subtitleViewModel: SubtitleViewModel(),
            subtitleWindowManager: MockSubtitleWindowManager(),
            sessionRecorder: SessionRecorder(database: db)
        )

        await model.start()
        try await waitUntil { model.sessionState == .recording }

        let manager = try XCTUnwrap(model.currentSessionManager)
        let managerOrigin = await manager.sessionOrigin
        XCTAssertEqual(managerOrigin, expectedOrigin)

        // 等待后台写入任务处理首包
        try await Task.sleep(nanoseconds: 120_000_000)

        await model.stop()
        try await waitUntil { model.sessionState == .idle }
        await model.waitForPendingPersistence()

        let realWriter = try XCTUnwrap(createdRealWriter)
        let metrics = await realWriter.metrics
        let firstTapOrigin = tapLock.withLock { observedOriginAtFirstTap }
        XCTAssertEqual(firstTapOrigin, expectedOrigin)

        // 若 writer 错误地把首包 hostTime 当作起点，则静音帧数为 0；
        // 使用会话起点 expectedOrigin 时，首包晚 0.25s 必须在开头补齐约 4000 帧静音（16000 Hz * 0.25s = 4000 帧），总帧数约 8800 帧
        XCTAssertEqual(
            Double(metrics.meSilenceFramesInserted),
            4000.0,
            accuracy: 2.0,
            "writer 必须以会话起点 origin 为 0 秒基准并前置补齐 0.25s 采集启动延迟静音，而不能把首包 hostTime 当作起点"
        )
        XCTAssertEqual(
            Double(metrics.remoteSilenceFramesInserted),
            4000.0,
            accuracy: 2.0,
            "remote 轨同样必须以会话起点 origin 为 0 秒基准"
        )
        XCTAssertEqual(Double(metrics.meWrittenFrames), 8800.0, accuracy: 2.0)
        XCTAssertEqual(Double(metrics.remoteWrittenFrames), 8800.0, accuracy: 2.0)
    }

    // MARK: - 7. D-7b finishingAudioSessionIDs 与无「(已恢复)」后缀识别

    func testAppModelTracksFinishingAudioSessionIDsAroundWriterFinish() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        store.saveAudioRecording = true

        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let recorder = MockSessionRecorder()

        let gate = AsyncGate()
        let writerLock = NSLock()
        var createdWriter: GatedAudioArchiveWriter?

        let model = AppModel(
            tapAwareSessionManagerFactory: { _, audioTap, machTimeProvider in
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    machTimeProvider: machTimeProvider,
                    audioTap: audioTap
                )
                return (manager, nil)
            },
            audioArchiveWriterFactory: { sessionID, _ in
                let writer = GatedAudioArchiveWriter(sessionId: sessionID, gate: gate)
                writerLock.withLock { createdWriter = writer }
                return writer
            },
            audioRepository: db.repository,
            settingsStore: store,
            permissionChecker: checker,
            sessionRecorder: recorder
        )

        await model.start()
        try await waitUntil { model.sessionState == .recording }
        let writer = try XCTUnwrap(writerLock.withLock { createdWriter })
        let sessionID = writer.sessionId

        let stopTask = Task { @MainActor in
            await model.stop()
        }

        // 等待 writer.finish 开始执行并被 gate 阻塞
        await gate.waitUntilEntered()
        XCTAssertTrue(model.finishingAudioSessionIDs.contains(sessionID))
        XCTAssertTrue(model.historyViewModel.finishingAudioSessionIDs.contains(sessionID))

        // 放行 writer.finish 并等待落盘完成
        await gate.release()
        await stopTask.value
        await model.waitForPendingPersistence()

        XCTAssertFalse(model.finishingAudioSessionIDs.contains(sessionID))
        XCTAssertFalse(model.historyViewModel.finishingAudioSessionIDs.contains(sessionID))
    }

    func testRecoveredSessionIdentifiedByDatabaseFieldsWithoutTitleSuffix() async throws {
        let baseDir = self.tempBaseDir!
        let sessionID = UUID()
        let sessionDir = AudioArchiveWriter.sessionDirectoryURL(for: sessionID, baseDirectoryURL: baseDir)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        try Data("ok-me".utf8).write(to: sessionDir.appendingPathComponent("me.m4a"))

        // 1. 无「(已恢复)」标题后缀，但 endedAt != nil 且 audioPath == nil
        let sessionByDBFields = SessionRecord(
            id: sessionID,
            title: "常规会议记录",
            startedAt: Date(timeIntervalSince1970: 1_700_005_000),
            endedAt: Date(timeIntervalSince1970: 1_700_005_040),
            engine: .whisper,
            audioPath: nil
        )

        let controller = SessionAudioPlayerController(
            playerFactory: { url in StubSingleTrackAudioPlayer(url: url, duration: 15.0) },
            baseDirectoryURLProvider: { baseDir }
        )

        controller.load(session: sessionByDBFields, expectedDuration: 40.0, didRecoverAudio: false)
        if case let .playable(hasMe, hasRemote, warning) = controller.availability {
            XCTAssertTrue(hasMe)
            XCTAssertFalse(hasRemote)
            XCTAssertNotNil(warning, "无标题后缀时应通过 endedAt != nil && audioPath == nil 识别为恢复会话并提示截断")
        } else {
            XCTFail("Expected .playable, got \(controller.availability)")
        }

        // 2. audioPath 已回写但传入 didRecoverAudio: true
        var sessionWithAudioPath = sessionByDBFields
        sessionWithAudioPath.audioPath = AudioArchiveWriter.relativeAudioPath(for: sessionID)
        controller.load(session: sessionWithAudioPath, expectedDuration: 40.0, didRecoverAudio: true)
        if case let .playable(_, _, warning) = controller.availability {
            XCTAssertNotNil(warning, "didRecoverAudio == true 时也应识别为恢复会话")
        } else {
            XCTFail("Expected .playable, got \(controller.availability)")
        }
    }
}

private actor AsyncGate {
    private var entered = false
    private var released = false
    private var enterContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        for cont in enterContinuations { cont.resume() }
        enterContinuations.removeAll()
        if !released {
            await withCheckedContinuation { cont in
                releaseContinuations.append(cont)
            }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { cont in
            enterContinuations.append(cont)
        }
    }

    func release() {
        released = true
        for cont in releaseContinuations { cont.resume() }
        releaseContinuations.removeAll()
    }
}

private final class GatedAudioArchiveWriter: AudioArchiveWriting, @unchecked Sendable {
    let sessionId: UUID
    private let gate: AsyncGate

    init(sessionId: UUID, gate: AsyncGate) {
        self.sessionId = sessionId
        self.gate = gate
    }

    var audioTap: SessionManager.AudioTap { { _, _ in } }
    func setSessionOrigin(_ sessionOrigin: UInt64) {}

    func finish(updating session: inout SessionRecord, in repository: (any ScribeRepository)?) async -> String? {
        await gate.enterAndWait()
        let relPath = AudioArchiveWriter.relativeAudioPath(for: sessionId)
        session.audioPath = relPath
        return relPath
    }
}
