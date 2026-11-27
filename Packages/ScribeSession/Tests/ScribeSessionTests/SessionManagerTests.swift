import XCTest
import ScribeCore
import ScribeCoreTesting
@testable import ScribeSession

final class SessionManagerTests: XCTestCase {
    private struct TimeoutError: Error {}

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.withLock { _count } }
        func increment() { lock.withLock { _count += 1 } }
    }

    private func withTimeout<T: Sendable>(
        seconds: TimeInterval = 2.0,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimeoutError()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func collect<T: Sendable>(_ stream: AsyncStream<T>, timeoutSeconds: TimeInterval = 2.0) async throws -> [T] {
        try await withTimeout(seconds: timeoutSeconds) {
            var items: [T] = []
            for await item in stream {
                items.append(item)
            }
            return items
        }
    }

    private func collect<T: Sendable>(_ stream: AsyncThrowingStream<T, Error>, timeoutSeconds: TimeInterval = 2.0) async throws -> [T] {
        try await withTimeout(seconds: timeoutSeconds) {
            var items: [T] = []
            for try await item in stream {
                items.append(item)
            }
            return items
        }
    }

    func testInitialStateIsIdle() async {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        let state = await manager.state
        XCTAssertEqual(state, .idle)
        let lastError = await manager.lastError
        XCTAssertNil(lastError)
        let record = await manager.currentRecord
        XCTAssertNil(record)
    }

    func testFullLifecycleSuccess() async throws {
        let meScript = [
            Segment(speaker: .me, start: 0.1, end: 1.0, text: "我先说一句", isFinal: true)
        ]
        let remoteScript = [
            Segment(speaker: .remote, start: 0.2, end: 1.2, text: "对方说一句", isFinal: false),
            Segment(speaker: .remote, start: 0.2, end: 1.5, text: "对方说一句完整的话", isFinal: true)
        ]

        let capture = MockCaptureService(script: [
            .mic(.silence(frames: 160, hostTime: 1001)),
            .remote(.silence(frames: 160, hostTime: 1002)),
            .remote(.silence(frames: 160, hostTime: 1003)),
            .levels(AudioLevels(remote: 0.5, mic: 0.2, hostTime: 1004))
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me), script: meScript)
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote), script: remoteScript)

        let fixedOrigin: UInt64 = 888_888
        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote,
            machTimeProvider: { fixedOrigin }
        )

        let stateStream = await manager.states
        let levelStream = await manager.levels
        let stateTask = Task {
            try await self.collect(stateStream)
        }
        let levelTask = Task {
            try await self.collect(levelStream)
        }

        // 启动
        try await manager.start(filter: .allSystemAudio, title: "单元测试会话", engine: .whisper)
        let recordingState = await manager.state
        XCTAssertEqual(recordingState, .recording)
        XCTAssertEqual(me.sessionOrigin, fixedOrigin)
        XCTAssertEqual(remote.sessionOrigin, fixedOrigin)

        let initialRecord = await manager.currentRecord
        XCTAssertNotNil(initialRecord)
        XCTAssertEqual(initialRecord?.title, "单元测试会话")
        XCTAssertNil(initialRecord?.endedAt)

        // 暂停
        try await manager.pause()
        let pausedState = await manager.state
        XCTAssertEqual(pausedState, .paused)
        XCTAssertEqual(capture.state, .paused)

        // 恢复
        try await manager.resume()
        let resumedState = await manager.state
        XCTAssertEqual(resumedState, .recording)
        XCTAssertEqual(capture.state, .running)

        // 停止
        try await manager.stop()
        let doneState = await manager.state
        XCTAssertEqual(doneState, .done)
        XCTAssertEqual(capture.state, .stopped)
        XCTAssertEqual(me.state, .finished)
        XCTAssertEqual(remote.state, .finished)

        let finishedRecord = await manager.currentRecord
        XCTAssertNotNil(finishedRecord?.endedAt)
        XCTAssertTrue(finishedRecord?.isFinished == true)

        // 验证 buffer 转发
        XCTAssertEqual(me.fedHostTimes, [1001])
        XCTAssertEqual(remote.fedHostTimes, [1002, 1003])

        // 收集片段
        let receivedMe = try await collect(await manager.meSegments)
        let receivedRemote = try await collect(await manager.remoteSegments)
        XCTAssertEqual(receivedMe, meScript)
        XCTAssertEqual(receivedRemote, remoteScript)

        // 收集状态序列与电平
        let observedStates = try await stateTask.value
        XCTAssertEqual(observedStates, [.idle, .preparing, .recording, .paused, .recording, .finishing, .done])

        let observedLevels = try await levelTask.value
        XCTAssertEqual(observedLevels.count, 1)
        XCTAssertEqual(observedLevels.first?.remote, 0.5)
        XCTAssertEqual(observedLevels.first?.mic, 0.2)
    }

    func testIllegalStateTransitions() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        // From idle: pause, resume, stop 均非法
        do {
            try await manager.pause()
            XCTFail("pause() in idle should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .idle, to: .paused))
        }

        do {
            try await manager.resume()
            XCTFail("resume() in idle should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .idle, to: .recording))
        }

        do {
            try await manager.stop()
            XCTFail("stop() in idle should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .idle, to: .finishing))
        }

        // 转换至 recording
        try await manager.start()

        // From recording: start, resume 非法
        do {
            try await manager.start()
            XCTFail("start() in recording should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .recording, to: .preparing))
        }

        do {
            try await manager.resume()
            XCTFail("resume() in recording should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .recording, to: .recording))
        }

        // 转换至 paused
        try await manager.pause()

        // From paused: pause, start 非法
        do {
            try await manager.pause()
            XCTFail("pause() in paused should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .paused, to: .paused))
        }

        do {
            try await manager.start()
            XCTFail("start() in paused should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .paused, to: .preparing))
        }

        // Stop from paused
        try await manager.stop()
        let finalState = await manager.state
        XCTAssertEqual(finalState, .done)

        // From done: 全部非法
        do {
            try await manager.start()
            XCTFail("start() in done should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .done, to: .preparing))
        }

        do {
            try await manager.pause()
            XCTFail("pause() in done should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .done, to: .paused))
        }

        do {
            try await manager.resume()
            XCTFail("resume() in done should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .done, to: .recording))
        }

        do {
            try await manager.stop()
            XCTFail("stop() in done should throw")
        } catch let error as SessionError {
            XCTAssertEqual(error, .invalidStateTransition(from: .done, to: .finishing))
        }
    }

    func testStopFlushesTrailingBuffersAndSegmentsWithoutLoss() async throws {
        let meScript = [
            Segment(speaker: .me, start: 0.1, end: 1.0, text: "尾句1", isFinal: true),
            Segment(speaker: .me, start: 1.0, end: 2.0, text: "尾句2", isFinal: true)
        ]
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me), script: meScript)
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote), script: [])

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        try await manager.start()

        // 推送音频
        capture.push(.mic(.silence(frames: 160, hostTime: 5001)))

        // 停止：capture 停止、audio pump 转发 5001、finish 调用、尾部片段全部输出
        try await manager.stop()

        XCTAssertEqual(me.fedHostTimes, [5001])
        let received = try await collect(await manager.meSegments)
        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received.map(\.text), ["尾句1", "尾句2"])
    }

    /// 异常路径 1：运行中权限丢失发 .permissionLost(status) 后自行 stop()。
    /// SessionManager 收到后收尾：finish 转写器、保留已产出片段、填 endedAt、状态进入 done、错误流抛出 permissionDenied。
    func testExceptionPath1_PermissionLostTeardown() async throws {
        let meScript = [
            Segment(speaker: .me, start: 0.1, end: 0.8, text: "丢失前我已说的文字", isFinal: true)
        ]
        let capture = MockCaptureService(script: [
            .mic(.silence(frames: 160, hostTime: 7001))
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me), script: meScript)
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        let errorStream = await manager.errors
        let errorTask = Task {
            try await self.collect(errorStream)
        }

        try await manager.start()
        let startState = await manager.state
        XCTAssertEqual(startState, .recording)

        // 模拟运行中屏幕录制权限丢失，屏幕录制状态未确定统一视为缺失
        let lostStatus = PermissionStatus(screenRecording: .notDetermined, microphone: .granted)
        capture.push(.event(.permissionLost(lostStatus)))
        await capture.stop()

        // 等待收尾完成
        let observedErrors = try await errorTask.value
        XCTAssertEqual(observedErrors.count, 1)
        if let scribeError = observedErrors.first as? ScribeError {
            XCTAssertEqual(scribeError, .permissionDenied(.screenRecording))
        } else {
            XCTFail("Expected ScribeError.permissionDenied, got \(String(describing: observedErrors.first))")
        }

        let finalState = await manager.state
        XCTAssertEqual(finalState, .done)

        let record = await manager.currentRecord
        XCTAssertNotNil(record?.endedAt)

        // 已产出片段被完整保留
        let meSegments = try await collect(await manager.meSegments)
        XCTAssertEqual(meSegments, meScript)
    }

    /// 异常路径 3：转写器 start 失败回滚到 idle，重新抛出原错误，已启动的部分被清理。
    func testExceptionPath3_TranscriberStartErrorRollbackToIdle() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .remote),
            startError: .engineUnavailable(.whisper)
        )

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        do {
            try await manager.start()
            XCTFail("start should have thrown")
        } catch let err as ScribeError {
            XCTAssertEqual(err, .engineUnavailable(.whisper))
        }

        // 回滚到 idle
        let state = await manager.state
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(me.state, .finished)
        let origin = await manager.sessionOrigin
        XCTAssertNil(origin)
        let record = await manager.currentRecord
        XCTAssertNil(record)
    }

    /// 异常路径 3 补充：采集 start 失败回滚到 idle，两路转写器被 finish。
    func testCaptureStartErrorRollbackToIdle() async throws {
        let capture = MockCaptureService(startError: .permissionDenied(.microphone))
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        do {
            try await manager.start()
            XCTFail("start should have thrown")
        } catch let err as ScribeError {
            XCTAssertEqual(err, .permissionDenied(.microphone))
        }

        let state = await manager.state
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(me.state, .finished)
        XCTAssertEqual(remote.state, .finished)
        let origin = await manager.sessionOrigin
        XCTAssertNil(origin)
        let record = await manager.currentRecord
        XCTAssertNil(record)
    }

    /// 异常路径 4：单路转写器运行期出错，该路 segments 流抛出 ScribeError 结束，之后 feed 被丢弃；
    /// 另一路不受影响继续产出，错误上报错误流，会话不中断。
    func testExceptionPath4_TranscriberRuntimeErrorDoesNotInterruptSession() async throws {
        let remoteScript = [
            Segment(speaker: .remote, start: 0.1, end: 1.0, text: "对方正常转写中", isFinal: true)
        ]
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote), script: remoteScript)

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        let errorStream = await manager.errors
        let errorTask = Task {
            try await self.collect(errorStream)
        }

        try await manager.start()
        let startState = await manager.state
        XCTAssertEqual(startState, .recording)

        // 模拟麦克风转写器运行期崩溃
        let runtimeError = ScribeError.underlying("mic transcriber process crashed")
        me.fail(runtimeError)

        // meSegments 流抛出该错误
        do {
            _ = try await collect(await manager.meSegments)
            XCTFail("meSegments should have thrown")
        } catch let err as ScribeError {
            XCTAssertEqual(err, runtimeError)
        }

        // 会话并未中断，状态依然为 recording！
        let stateDuringFailure = await manager.state
        XCTAssertEqual(stateDuringFailure, .recording)

        // 启动后台收集 remoteSegments（将在 stop() 后结束）
        let remoteSegmentsStream = await manager.remoteSegments
        let remoteCollectTask = Task {
            try await self.collect(remoteSegmentsStream)
        }

        // 另一路（对方）继续工作：推送 remote 音频
        capture.push(.remote(.silence(frames: 160, hostTime: 8001)))

        // 随后送入的 mic 音频被丢弃
        capture.push(.mic(.silence(frames: 160, hostTime: 8002)))
        XCTAssertFalse(me.fedHostTimes.contains(8002))

        // 正常结束会话
        try await manager.stop()
        let finalState = await manager.state
        XCTAssertEqual(finalState, .done)

        // 验证 remoteSegments 收到预设片段
        let receivedRemote = try await remoteCollectTask.value
        XCTAssertEqual(receivedRemote, remoteScript)

        let observedErrors = try await errorTask.value
        XCTAssertTrue(observedErrors.contains(where: { ($0 as? ScribeError) == runtimeError }))
    }

    /// 异常路径 5：pause 后 resume 失败（设备丢失），按异常路径 1 收尾并抛出错误。
    func testExceptionPath5_ResumeFailureTeardown() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        let errorStream = await manager.errors
        let errorTask = Task {
            try await self.collect(errorStream)
        }

        try await manager.start()
        try await manager.pause()
        let pausedState = await manager.state
        XCTAssertEqual(pausedState, .paused)

        // 采集被底层关闭，导致 resume 抛出 deviceUnavailable
        await capture.stop()

        do {
            try await manager.resume()
            XCTFail("resume should throw")
        } catch let err as ScribeError {
            XCTAssertEqual(err, .deviceUnavailable("mock stopped"))
        }

        // 验证已收尾进入 done
        let finalState = await manager.state
        XCTAssertEqual(finalState, .done)
        let record = await manager.currentRecord
        XCTAssertNotNil(record?.endedAt)

        let observedErrors = try await errorTask.value
        XCTAssertTrue(observedErrors.contains(where: { ($0 as? ScribeError) == .deviceUnavailable("mock stopped") }))
    }

    /// 验证设备变更与非致命错误：只转发，不中断状态。
    func testDeviceChangedAndNonFatalErrorForwardedWithoutStateChange() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        let eventStream = await manager.events
        let errorStream = await manager.errors

        let eventTask = Task {
            try await self.collect(eventStream)
        }
        let errorTask = Task {
            try await self.collect(errorStream)
        }

        try await manager.start()
        let startState = await manager.state
        XCTAssertEqual(startState, .recording)

        // 派发 deviceChanged
        capture.push(.event(.deviceChanged))
        // 派发非致命 error
        let glitch = ScribeError.underlying("transient buffer drop")
        capture.push(.event(.error(glitch)))

        // 稍作等待以确保并发 Task 已分发事件
        try await Task.sleep(nanoseconds: 50_000_000)

        // 状态依然为 recording
        let midState = await manager.state
        XCTAssertEqual(midState, .recording)

        try await manager.stop()
        let endState = await manager.state
        XCTAssertEqual(endState, .done)

        let events = try await eventTask.value
        XCTAssertEqual(events, [.deviceChanged, .error(glitch)])

        let errors = try await errorTask.value
        XCTAssertTrue(errors.contains(where: { ($0 as? ScribeError) == glitch }))
    }

    /// A-4:无目标应用在运行是正常状态——只转发事件,不进入错误流,不改变会话状态。
    func testNoTargetAppsRunningForwardedWithoutErrorOrStateChange() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let manager = SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)

        let eventStream = await manager.events
        let errorStream = await manager.errors
        let eventTask = Task { try await self.collect(eventStream) }
        let errorTask = Task { try await self.collect(errorStream) }

        try await manager.start()
        capture.push(.event(.noTargetAppsRunning(bundleIDs: ["com.tencent.meeting"])))
        try await Task.sleep(nanoseconds: 50_000_000)
        let midState = await manager.state
        XCTAssertEqual(midState, .recording)

        try await manager.stop()
        let events = try await eventTask.value
        XCTAssertEqual(events, [.noTargetAppsRunning(bundleIDs: ["com.tencent.meeting"])])
        let errors = try await errorTask.value
        XCTAssertTrue(errors.isEmpty, "无目标应用不应进入错误流")
    }

    /// 验证工厂构造：每次 start() 新建转写与采集实例。
    func testFactoryCreatesNewInstancesPerSession() async throws {
        let meCounter = Counter()
        let remoteCounter = Counter()
        let captureCounter = Counter()

        let meFactory: @Sendable () -> Transcriber = {
            meCounter.increment()
            return MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        }
        let remoteFactory: @Sendable () -> Transcriber = {
            remoteCounter.increment()
            return MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        }
        let captureFactory: @Sendable () -> AudioCaptureService = {
            captureCounter.increment()
            return MockCaptureService()
        }

        let manager = SessionManager(
            captureServiceFactory: captureFactory,
            meTranscriberFactory: meFactory,
            remoteTranscriberFactory: remoteFactory
        )

        XCTAssertEqual(meCounter.count, 0)
        XCTAssertEqual(remoteCounter.count, 0)
        XCTAssertEqual(captureCounter.count, 0)

        try await manager.start()
        XCTAssertEqual(meCounter.count, 1)
        XCTAssertEqual(remoteCounter.count, 1)
        XCTAssertEqual(captureCounter.count, 1)

        try await manager.stop()
        let doneState = await manager.state
        XCTAssertEqual(doneState, .done)
    }

    /// 验证 SessionManager 集成：用 MockCaptureService + 两个 MockTranscriber 跑完整会话，mergedSegments 有序且完整。
    func testMergedSegmentsFullSessionIntegration() async throws {
        let meScript = [
            Segment(speaker: .me, start: 2.0, end: 3.0, text: "我稍后说的一句", isFinal: true)
        ]
        let remoteId = UUID()
        let remoteScript = [
            Segment(id: remoteId, speaker: .remote, start: 0.5, end: 1.0, text: "对方先说的草稿", isFinal: false),
            Segment(id: remoteId, speaker: .remote, start: 0.5, end: 1.2, text: "对方先说的定稿", isFinal: true)
        ]

        let capture = MockCaptureService(script: [
            .mic(.silence(frames: 160, hostTime: 101)),
            .remote(.silence(frames: 160, hostTime: 102))
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me), script: meScript)
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote), script: remoteScript)

        let testClock = TestClock()
        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote,
            clock: testClock
        )

        let mergedStream = await manager.mergedSegments
        let consumerTask = Task {
            try await self.collect(mergedStream)
        }

        try await manager.start()
        try await manager.stop()

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 3)

        // 1. remote volatile 草稿
        XCTAssertEqual(results[0].segment?.id, remoteId)
        XCTAssertEqual(results[0].segment?.text, "对方先说的草稿")
        XCTAssertFalse(results[0].isFinal)

        // 2. remote final（start=0.5）早于 me final（start=2.0）
        XCTAssertEqual(results[1].segment?.id, remoteId)
        XCTAssertEqual(results[1].segment?.text, "对方先说的定稿")
        XCTAssertTrue(results[1].isFinal)
        XCTAssertEqual(results[1].segment?.start, 0.5)

        // 3. me final（start=2.0）
        XCTAssertEqual(results[2].segment?.speaker, .me)
        XCTAssertEqual(results[2].segment?.text, "我稍后说的一句")
        XCTAssertTrue(results[2].isFinal)
        XCTAssertEqual(results[2].segment?.start, 2.0)
    }

    /// 验证单路转写器出错时，该路转写流虽然中断，但另一路继续合并，最终正常结束。
    func testMergedSegmentsSingleTranscriberErrorContinues() async throws {
        let capture = MockCaptureService(script: [
            .mic(.silence(frames: 160, hostTime: 201)),
            .remote(.silence(frames: 160, hostTime: 202))
        ])
        let me = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .me)
        )
        // remote 正常产出
        let remoteScript = [
            Segment(speaker: .remote, start: 1.0, end: 2.0, text: "对方正常片段", isFinal: true)
        ]
        let remote = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .remote),
            script: remoteScript
        )

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote
        )

        let mergedStream = await manager.mergedSegments
        let consumerTask = Task {
            try await self.collect(mergedStream) as [MergedSegmentMutation]
        }

        try await manager.start()

        // 模拟 me 运行期故障
        me.fail(ScribeError.underlying("me crashed"))

        // 等待错误传播与 remote 产出
        try await Task.sleep(nanoseconds: 50_000_000)
        try await manager.stop()

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].segment?.text, "对方正常片段")
        XCTAssertTrue(results[0].isFinal)
    }

    // MARK: - AudioTap 旁路测试

    private final class TapRecordCollector: @unchecked Sendable {
        struct Entry: Equatable {
            let hostTime: UInt64
            let speaker: Speaker
            let bufferObjectID: ObjectIdentifier
        }

        private let lock = NSLock()
        private var _entries: [Entry] = []

        var entries: [Entry] {
            lock.withLock { _entries }
        }

        func record(_ buffer: TimedBuffer, speaker: Speaker) {
            let entry = Entry(
                hostTime: buffer.hostTime,
                speaker: speaker,
                bufferObjectID: ObjectIdentifier(buffer.buffer)
            )
            lock.withLock { _entries.append(entry) }
        }
    }

    /// 验证音频旁路收到与两路转写器完全一致的 buffer（各路顺序、speaker 标记、底层 AVAudioPCMBuffer 引用均一致），且暂停期间不收到 buffer。
    func testAudioTapReceivesSameBuffersAsTranscriberInOrderWithCorrectSpeaker() async throws {
        let micBuf1 = TimedBuffer.silence(frames: 160, hostTime: 1001)
        let micBuf2 = TimedBuffer.silence(frames: 160, hostTime: 1003)
        let micBuf3 = TimedBuffer.silence(frames: 160, hostTime: 1005)
        let remoteBuf1 = TimedBuffer.silence(frames: 160, hostTime: 2001)
        let remoteBuf2 = TimedBuffer.silence(frames: 160, hostTime: 2002)

        let capture = MockCaptureService(script: [
            .mic(micBuf1),
            .remote(remoteBuf1)
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let collector = TapRecordCollector()

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote,
            audioTap: { buffer, speaker in
                collector.record(buffer, speaker: speaker)
            }
        )

        try await manager.start()

        capture.push(.mic(micBuf2))
        capture.push(.remote(remoteBuf2))

        // 暂停期间采集不输出 buffer，旁路自然收不到
        try await manager.pause()
        let countAtPause = collector.entries.count

        try await manager.resume()
        capture.push(.mic(micBuf3))

        try await manager.stop()

        let allEntries = collector.entries
        let meEntries = allEntries.filter { $0.speaker == .me }
        let remoteEntries = allEntries.filter { $0.speaker == .remote }

        // 与转写器收到的 hostTime 顺序严格一致
        XCTAssertEqual(me.fedHostTimes, [1001, 1003, 1005])
        XCTAssertEqual(meEntries.map(\.hostTime), me.fedHostTimes)
        XCTAssertEqual(
            meEntries.map(\.bufferObjectID),
            [ObjectIdentifier(micBuf1.buffer), ObjectIdentifier(micBuf2.buffer), ObjectIdentifier(micBuf3.buffer)]
        )

        XCTAssertEqual(remote.fedHostTimes, [2001, 2002])
        XCTAssertEqual(remoteEntries.map(\.hostTime), remote.fedHostTimes)
        XCTAssertEqual(
            remoteEntries.map(\.bufferObjectID),
            [ObjectIdentifier(remoteBuf1.buffer), ObjectIdentifier(remoteBuf2.buffer)]
        )

        // 确认暂停前与恢复后数量关系正确
        XCTAssertLessThanOrEqual(countAtPause, 4)
        XCTAssertEqual(allEntries.count, 5)
    }

    /// 验证未注入 audioTap（默认 nil）时行为不变，全流程正常。
    func testAudioTapNilPreservesDefaultBehavior() async throws {
        let capture = MockCaptureService(script: [
            .mic(.silence(frames: 160, hostTime: 3001)),
            .remote(.silence(frames: 160, hostTime: 3002))
        ])
        let meScript = [Segment(speaker: .me, start: 0.1, end: 0.5, text: "无旁路测试", isFinal: true)]
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me), script: meScript)
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let manager = SessionManager(
            captureServiceFactory: { capture },
            meTranscriberFactory: { me },
            remoteTranscriberFactory: { remote },
            audioTap: nil
        )

        try await manager.start()
        try await manager.stop()

        let finalState = await manager.state
        XCTAssertEqual(finalState, .done)
        XCTAssertEqual(me.fedHostTimes, [3001])
        XCTAssertEqual(remote.fedHostTimes, [3002])
        let segments = try await collect(await manager.meSegments)
        XCTAssertEqual(segments, meScript)
    }

    /// 验证旁路实现慢（替身中异步消费 sleep 或回调中短暂延迟）不影响转写与停止。
    func testSlowAudioTapDoesNotAffectTranscriptionOrStop() async throws {
        let meScript = [
            Segment(speaker: .me, start: 0.1, end: 1.0, text: "慢旁路下正常转写", isFinal: true)
        ]
        let remoteScript = [
            Segment(speaker: .remote, start: 0.2, end: 1.2, text: "对方也正常转写", isFinal: true)
        ]
        let capture = MockCaptureService(script: [
            .mic(.silence(frames: 160, hostTime: 4001)),
            .remote(.silence(frames: 160, hostTime: 4002)),
            .mic(.silence(frames: 160, hostTime: 4003))
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me), script: meScript)
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote), script: remoteScript)
        let collector = TapRecordCollector()

        // 模拟慢速旁路消费者：回调入队后后台慢速 sleep（500ms），以及回调内微小 sleep（10ms），验证不阻塞转写与 stop 完成
        let (tapStream, tapContinuation) = AsyncStream.makeStream(
            of: (TimedBuffer, Speaker).self,
            bufferingPolicy: .unbounded
        )
        let slowWorker = Task {
            for await (buf, spk) in tapStream {
                try? await Task.sleep(nanoseconds: 500_000_000)
                _ = (buf, spk)
            }
        }
        defer {
            tapContinuation.finish()
            slowWorker.cancel()
        }

        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote,
            audioTap: { buffer, speaker in
                Thread.sleep(forTimeInterval: 0.01)
                collector.record(buffer, speaker: speaker)
                tapContinuation.yield((buffer, speaker))
            }
        )

        let mergedStream = await manager.mergedSegments
        let mergedTask = Task {
            try await self.collect(mergedStream)
        }

        try await withTimeout(seconds: 1.5) {
            try await manager.start()
            try await manager.stop()
        }

        let finalState = await manager.state
        XCTAssertEqual(finalState, .done)

        // 停止完成时，旁路的全部调用均已在采集流结束前完成
        XCTAssertEqual(collector.entries.count, 3)
        XCTAssertEqual(me.fedHostTimes, [4001, 4003])
        XCTAssertEqual(remote.fedHostTimes, [4002])

        let mutations = try await mergedTask.value
        XCTAssertEqual(mutations.compactMap { $0.segment?.text }, ["慢旁路下正常转写", "对方也正常转写"])
    }
}
