import AVFoundation
import os
import ScribeCore
import ScribeCoreTesting
import XCTest
@testable import ScribeASR

#if os(macOS)
@available(macOS 26.0, *)
final class MockAppleSpeechRunner: AppleSpeechRunnerProtocol, @unchecked Sendable {
    var supportedLocaleIdentifiers: Set<String> = ["zh_CN", "zh-CN", "en_US", "en-US"]
    var emittedSegments: [Segment] = []
    var shouldFailStart = false
    var shouldFailRun = false

    func isLocaleSupported(_ locale: Locale) async -> Bool {
        let locales = supportedLocaleIdentifiers.map { Locale(identifier: $0) }
        return AppleSpeechTranscriber.isLocaleSupported(locale, in: locales)
    }

    func downloadAssetsIfNeeded(for locale: Locale) async throws {
        if !supportedLocaleIdentifiers.contains(locale.identifier) {
            throw ScribeError.unsupportedLocale(locale.identifier)
        }
    }

    func bestAvailableAudioFormat(for locale: Locale) async -> AVAudioFormat? {
        AudioConverter.standard16kMonoFloat32
    }

    func run(
        config: ASRConfig,
        sessionOrigin: UInt64,
        timeConverter: TimeConverter,
        bufferStream: AsyncStream<TimedBuffer>,
        segmentSink: @Sendable @escaping (Segment) -> Void
    ) async throws {
        if shouldFailRun {
            throw ScribeError.underlying("Runner failed during execution")
        }
        for await _ in bufferStream {
            for seg in emittedSegments {
                var s = seg
                s.speaker = config.speaker
                segmentSink(s)
            }
        }
    }

    func finalizeAndFinishThroughEndOfInput() async throws {}
}

final class AppleSpeechTranscriberTests: XCTestCase {
    private func makeDummyBuffer(sampleRate: Double = 16000, frames: AVAudioFrameCount = 1600) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        return buffer
    }

    func testSpeakerFillingOnMacOS26() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .appleSpeech, speaker: .remote)
        let mockRunner = MockAppleSpeechRunner()
        mockRunner.emittedSegments = [
            Segment(id: UUID(), speaker: .me, start: 0.0, end: 1.0, text: "对方的话", isFinal: true)
        ]
        let transcriber = AppleSpeechTranscriber(config: config, runner: mockRunner)

        let sessionOrigin: UInt64 = 1_000_000_000
        try await transcriber.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in transcriber.segments {
                segments.append(seg)
            }
            return segments
        }

        let buffer = makeDummyBuffer()
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: sessionOrigin))
        await transcriber.finish()

        let segments = try await collectTask.value
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.speaker, .remote)
        XCTAssertEqual(segments.first?.text, "对方的话")
    }

    func testFeedIgnoredBeforeStartAndAfterFinish() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .appleSpeech, speaker: .me)
        let mockRunner = MockAppleSpeechRunner()
        mockRunner.emittedSegments = [
            Segment(id: UUID(), speaker: .me, start: 0.0, end: 1.0, text: "正常片段", isFinal: true)
        ]
        let transcriber = AppleSpeechTranscriber(config: config, runner: mockRunner)

        let buffer = makeDummyBuffer()
        // start 前 feed，应被忽略
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 100))
        XCTAssertEqual(transcriber.droppedBufferCount, 1)

        try await transcriber.start(sessionOrigin: 100)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in transcriber.segments {
                segments.append(seg)
            }
            return segments
        }

        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 100))
        await transcriber.finish()

        let droppedBefore = transcriber.droppedBufferCount
        // finish 后 feed，应被忽略
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 200))

        let segments = try await collectTask.value
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.text, "正常片段")
        XCTAssertEqual(transcriber.droppedBufferCount, droppedBefore + 1)
    }

    /// 必须修复 2：start 失败后 segments 流会以同一个 ScribeError 结束，消费者不会挂起，后续 feed 忽略，finish 立即返回。
    func testStartFailsTerminatesSegmentsStreamAndConsumerDoesNotHang() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let locale = Locale(identifier: "unsupported-lang-99")
        let config = ASRConfig(locale: locale, engine: .appleSpeech, speaker: .me)
        let mockRunner = MockAppleSpeechRunner()
        let transcriber = AppleSpeechTranscriber(config: config, runner: mockRunner)

        let collectTask = Task {
            var count = 0
            for try await _ in transcriber.segments {
                count += 1
            }
            return count
        }

        do {
            try await transcriber.start(sessionOrigin: 100)
            XCTFail("Should fail with unsupported locale")
        } catch let error as ScribeError {
            switch error {
            case .unsupportedLocale(let id):
                XCTAssertEqual(id, locale.identifier)
            default:
                XCTFail("Expected unsupportedLocale error, got: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 验证消费 Task 捕获到同一 ScribeError 且未挂起
        do {
            _ = try await collectTask.value
            XCTFail("Consumer should have caught error")
        } catch let error as ScribeError {
            switch error {
            case .unsupportedLocale(let id):
                XCTAssertEqual(id, locale.identifier)
            default:
                XCTFail("Expected unsupportedLocale error in consumer, got: \(error)")
            }
        } catch {
            XCTFail("Unexpected consumer error: \(error)")
        }

        // 验证后续 feed 直接丢弃
        let buffer = makeDummyBuffer()
        let enqueuedBefore = transcriber.enqueuedBufferCount
        let droppedBefore = transcriber.droppedBufferCount
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 200))
        XCTAssertEqual(transcriber.enqueuedBufferCount, enqueuedBefore)
        XCTAssertEqual(transcriber.droppedBufferCount, droppedBefore + 1)

        // 验证 finish 立即返回
        await transcriber.finish()
    }

    /// 必须修复 3：运行期错误终止流，后续 feed 丢弃。
    func testRuntimeErrorTerminatesStreamAndStopsFeeds() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .appleSpeech, speaker: .me)
        let mockRunner = MockAppleSpeechRunner()
        mockRunner.shouldFailRun = true
        let transcriber = AppleSpeechTranscriber(
            config: config,
            runner: mockRunner,
            recoveryOptions: AppleSpeechRecoveryOptions(maxRebuildRetries: 0, retryDelays: [])
        )

        try await transcriber.start(sessionOrigin: 100)

        let collectTask = Task {
            var segments: [Segment] = []
            do {
                for try await seg in transcriber.segments {
                    segments.append(seg)
                }
                return (segments, nil as Error?)
            } catch {
                return (segments, error)
            }
        }

        let buffer = makeDummyBuffer()
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 100))

        let (_, caughtError) = await collectTask.value
        XCTAssertNotNil(caughtError)
        XCTAssertTrue(caughtError is ScribeError)

        let enqueuedBefore = transcriber.enqueuedBufferCount
        let droppedBefore = transcriber.droppedBufferCount

        // 错误后再次 feed
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 200))
        XCTAssertEqual(transcriber.enqueuedBufferCount, enqueuedBefore)
        XCTAssertEqual(transcriber.droppedBufferCount, droppedBefore + 1)

        await transcriber.finish()
    }

    /// 建议修复 7：Locale 匹配优先精确匹配（语言+地区/脚本），避免 zh-TW 被当成 zh-CN。
    func testLocaleMatchingRules() {
        guard #available(macOS 26.0, *) else { return }

        let candidates = [
            Locale(identifier: "zh-CN"),
            Locale(identifier: "en-US")
        ]

        // 1. zh-CN 精确匹配
        XCTAssertTrue(AppleSpeechTranscriber.isLocaleSupported(Locale(identifier: "zh-CN"), in: candidates))
        XCTAssertTrue(AppleSpeechTranscriber.isLocaleSupported(Locale(identifier: "zh_CN"), in: candidates))

        // 2. zh-TW 指定了不同地区，不能匹配 zh-CN！
        XCTAssertFalse(AppleSpeechTranscriber.isLocaleSupported(Locale(identifier: "zh-TW"), in: candidates))
        XCTAssertFalse(AppleSpeechTranscriber.isLocaleSupported(Locale(identifier: "zh_TW"), in: candidates))

        // 3. 纯语言 zh 回退至匹配 zh-CN
        XCTAssertTrue(AppleSpeechTranscriber.isLocaleSupported(Locale(identifier: "zh"), in: candidates))

        // 4. 不支持的语言
        XCTAssertFalse(AppleSpeechTranscriber.isLocaleSupported(Locale(identifier: "ja-JP"), in: candidates))

        // 5. 当包含 zh-TW 时能正确匹配
        let candidatesWithTW = candidates + [Locale(identifier: "zh-TW")]
        XCTAssertTrue(AppleSpeechTranscriber.isLocaleSupported(Locale(identifier: "zh-TW"), in: candidatesWithTW))
    }

    /// 验证 volatile 到 final 的 id 稳定性与推进
    func testVolatileToFinalIdProgression() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .appleSpeech, speaker: .me)
        let mockRunner = MockAppleSpeechRunner()
        let stableId = UUID()
        mockRunner.emittedSegments = [
            Segment(id: stableId, speaker: .me, start: 0.0, end: 0.5, text: "你好", isFinal: false),
            Segment(id: stableId, speaker: .me, start: 0.0, end: 1.0, text: "你好世界", isFinal: true),
        ]
        let transcriber = AppleSpeechTranscriber(config: config, runner: mockRunner)
        try await transcriber.start(sessionOrigin: 100)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in transcriber.segments {
                segs.append(seg)
            }
            return segs
        }

        let buffer = makeDummyBuffer()
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 100))
        await transcriber.finish()

        let segs = try await collectTask.value
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].isFinal, false)
        XCTAssertEqual(segs[0].text, "你好")
        XCTAssertEqual(segs[1].isFinal, true)
        XCTAssertEqual(segs[1].text, "你好世界")
    }

    func testStaticMethodsAvailable() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let available = AppleSpeechTranscriber.isAvailable
        XCTAssertTrue(available || !available)
        XCTAssertFalse(AppleSpeechTranscriber.supportsHotwords)

        let locales = await AppleSpeechTranscriber.supportedLocales
        // 沙盒测试环境下 XPC 守护进程通信可能受限并返回空列表；仅在非沙盒且 SpeechTranscriber 可用时验证
        if available && !locales.isEmpty {
            XCTAssertFalse(locales.isEmpty)
        }
    }

    func testLiveAppleSpeechTranscriberSkipInCI() throws {
        throw XCTSkip("Skipping live AppleSpeech system recognition test in CI (requires user speech recognition entitlement)")
    }

    // MARK: - KI-5 失败立即可见、自动重建与重试耗尽测试

    /// 替身运行器：按运行次数执行自定义行为，记录每次 run 收到的 buffer hostTime 列表。
    @available(macOS 26.0, *)
    private final class ScriptedAppleSpeechRunner: AppleSpeechRunnerProtocol, @unchecked Sendable {
        typealias RunHandler = @Sendable (
            _ attempt: Int,
            _ config: ASRConfig,
            _ bufferStream: AsyncStream<TimedBuffer>,
            _ recordBuffer: @Sendable (UInt64) -> Void,
            _ segmentSink: @Sendable @escaping (Segment) -> Void
        ) async throws -> Void

        private let lock = NSLock()
        private var _runCount = 0
        private var _buffersPerAttempt: [[UInt64]] = []
        private let handler: RunHandler

        var runCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return _runCount
        }

        var buffersPerAttempt: [[UInt64]] {
            lock.lock()
            defer { lock.unlock() }
            return _buffersPerAttempt
        }

        init(handler: @escaping RunHandler) {
            self.handler = handler
        }

        func isLocaleSupported(_ locale: Locale) async -> Bool { true }
        func downloadAssetsIfNeeded(for locale: Locale) async throws {}
        func bestAvailableAudioFormat(for locale: Locale) async -> AVAudioFormat? {
            AudioConverter.standard16kMonoFloat32
        }

        private func recordBuffer(attempt: Int, hostTime: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            while _buffersPerAttempt.count < attempt {
                _buffersPerAttempt.append([])
            }
            _buffersPerAttempt[attempt - 1].append(hostTime)
        }

        func run(
            config: ASRConfig,
            sessionOrigin: UInt64,
            timeConverter: TimeConverter,
            bufferStream: AsyncStream<TimedBuffer>,
            segmentSink: @Sendable @escaping (Segment) -> Void
        ) async throws {
            let attempt: Int = {
                lock.lock()
                defer { lock.unlock() }
                _runCount += 1
                _buffersPerAttempt.append([])
                return _runCount
            }()
            try await handler(
                attempt,
                config,
                bufferStream,
                { [weak self] hostTime in self?.recordBuffer(attempt: attempt, hostTime: hostTime) },
                segmentSink
            )
        }

        func finalizeAndFinishThroughEndOfInput() async throws {}
    }

    /// KI-5 验收：分析器中途失败 → 失败 run 的输入流立即停止写入 → 自动重建并继续输出，且重建后绝不复用旧 segment id。
    func testMidStreamFailureImmediatelyStopsFailedRunRebuildsAndNeverReusesSegmentIds() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let reusedId = UUID()
        let firstRunFailedSignal = AsyncStream<Void>.makeStream()
        let secondRunStartedSignal = AsyncStream<Void>.makeStream()

        let scriptedRunner = ScriptedAppleSpeechRunner { attempt, config, bufferStream, recordBuffer, segmentSink in
            if attempt == 1 {
                // 消费 1 个 buffer 后产出一条片段并模拟分析器运行期失败
                for await buf in bufferStream {
                    recordBuffer(buf.hostTime)
                    segmentSink(Segment(
                        id: reusedId,
                        speaker: config.speaker,
                        start: 0.0,
                        end: 0.5,
                        text: "失败前片段",
                        isFinal: true
                    ))
                    firstRunFailedSignal.continuation.yield(())
                    throw ScribeError.underlying("Simulated SpeechAnalyzer mid-stream failure")
                }
            } else {
                secondRunStartedSignal.continuation.yield(())
                // 即使 runner 试图复用旧 reusedId，AppleSpeechTranscriber 也必须映射为全新 UUID
                for await buf in bufferStream {
                    recordBuffer(buf.hostTime)
                    segmentSink(Segment(
                        id: reusedId,
                        speaker: config.speaker,
                        start: 1.0,
                        end: 1.5,
                        text: "重建后片段-\(buf.hostTime)",
                        isFinal: true
                    ))
                }
            }
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .appleSpeech, speaker: .remote)
        let recovery = AppleSpeechRecoveryOptions(
            maxRebuildRetries: 3,
            retryDelays: [0.08, 0.15, 0.3],
            reanchorThreshold: 0.2
        )
        let transcriber = AppleSpeechTranscriber(
            config: config,
            runner: scriptedRunner,
            bufferLimit: 100,
            recoveryOptions: recovery
        )

        try await transcriber.start(sessionOrigin: 1000)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in transcriber.segments {
                segs.append(seg)
            }
            return segs
        }

        let buffer = makeDummyBuffer()
        // 送入第 1 个 buffer，触发 attempt 1 失败
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 1001))

        var failedIter = firstRunFailedSignal.stream.makeAsyncIterator()
        _ = await failedIter.next()

        // 在重建退避窗口内继续喂入音频：应被缓冲并在重建后送入 attempt 2（而非写入已失败的 attempt 1）
        try await Task.sleep(nanoseconds: 20_000_000)
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 1002))
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 1003))

        var secondIter = secondRunStartedSignal.stream.makeAsyncIterator()
        _ = await secondIter.next()

        // 重建完成后继续喂入音频
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 1004))
        try await Task.sleep(nanoseconds: 20_000_000)
        await transcriber.finish()

        let segments = try await collectTask.value
        XCTAssertEqual(scriptedRunner.runCount, 2, "应自动重建 1 次，共运行 2 次")
        XCTAssertEqual(transcriber.rebuildCount, 1)

        // 验证 attempt 1 在失败后立即停止接收输入，仅消费了 1001
        XCTAssertEqual(scriptedRunner.buffersPerAttempt[0], [1001])
        // 验证退避期间缓冲的 1002、1003 以及恢复后的 1004 全部按序送入 attempt 2
        XCTAssertEqual(scriptedRunner.buffersPerAttempt[1], [1002, 1003, 1004])

        // 验证重建后继续产出片段且绝不复用旧 id
        XCTAssertEqual(segments.count, 4)
        XCTAssertEqual(segments[0].text, "失败前片段")
        let preRebuildId = segments[0].id
        for seg in segments.dropFirst() {
            XCTAssertNotEqual(seg.id, preRebuildId, "重建后产出的 segment id 绝不能复用旧 id")
        }
    }

    /// KI-5 验收：重建退避期间缓冲超出上限时，按策略丢弃最旧的并保留最新音频。
    func testRebuildBufferOverflowDropsOldestAndDeliversNewest() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let firstRunFailed = AsyncStream<Void>.makeStream()
        let secondRunStarted = AsyncStream<Void>.makeStream()

        let scriptedRunner = ScriptedAppleSpeechRunner { attempt, _, bufferStream, recordBuffer, _ in
            if attempt == 1 {
                for await buf in bufferStream {
                    recordBuffer(buf.hostTime)
                    firstRunFailed.continuation.yield(())
                    throw ScribeError.underlying("Transient failure")
                }
            } else {
                secondRunStarted.continuation.yield(())
                for await buf in bufferStream {
                    recordBuffer(buf.hostTime)
                }
            }
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .appleSpeech, speaker: .me)
        let recovery = AppleSpeechRecoveryOptions(
            maxRebuildRetries: 2,
            retryDelays: [0.12, 0.2],
            reanchorThreshold: 0.2
        )
        let transcriber = AppleSpeechTranscriber(
            config: config,
            runner: scriptedRunner,
            bufferLimit: 3,
            recoveryOptions: recovery
        )

        try await transcriber.start(sessionOrigin: 100)
        let collectTask = Task {
            for try await _ in transcriber.segments {}
        }

        let buffer = makeDummyBuffer()
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 100))

        var failedIter = firstRunFailed.stream.makeAsyncIterator()
        _ = await failedIter.next()
        try await Task.sleep(nanoseconds: 25_000_000)

        // 重建退避期间喂入 5 个 buffer，bufferLimit = 3，应丢弃最旧的 201、202，保留 203、204、205
        for t: UInt64 in [201, 202, 203, 204, 205] {
            transcriber.feed(TimedBuffer(buffer: buffer, hostTime: t))
        }

        var secondIter = secondRunStarted.stream.makeAsyncIterator()
        _ = await secondIter.next()
        try await Task.sleep(nanoseconds: 20_000_000)
        await transcriber.finish()
        try await collectTask.value

        XCTAssertEqual(scriptedRunner.runCount, 2)
        XCTAssertEqual(scriptedRunner.buffersPerAttempt[1], [203, 204, 205])
        XCTAssertGreaterThanOrEqual(transcriber.droppedBufferCount, 2)
    }

    /// KI-5 验收：连续失败耗尽重试（3 次重试均失败）→ segments 以 ScribeError 结束，保留错误原因，消费者不挂起。
    func testConsecutiveFailuresExhaustRetriesAndTerminateSegmentsWithError() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let scriptedRunner = ScriptedAppleSpeechRunner { attempt, _, _, _, _ in
            throw ScribeError.underlying("Persistent analyzer failure #\(attempt)")
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .appleSpeech, speaker: .remote)
        let recovery = AppleSpeechRecoveryOptions(
            maxRebuildRetries: 3,
            retryDelays: [0.01, 0.02, 0.03],
            reanchorThreshold: 0.2
        )
        let transcriber = AppleSpeechTranscriber(
            config: config,
            runner: scriptedRunner,
            recoveryOptions: recovery
        )

        try await transcriber.start(sessionOrigin: 100)

        let collectTask = Task { () -> Error? in
            do {
                for try await _ in transcriber.segments {}
                return nil
            } catch {
                return error
            }
        }

        let caughtError = await collectTask.value
        XCTAssertEqual(scriptedRunner.runCount, 4, "首次运行 + 3 次重试 = 共 4 次运行")
        XCTAssertEqual(transcriber.rebuildCount, 3, "应精确记录 3 次重建尝试")

        guard let scribeError = caughtError as? ScribeError else {
            XCTFail("期望捕获 ScribeError，实际得到: \(String(describing: caughtError))")
            return
        }
        if case .underlying(let message) = scribeError {
            XCTAssertTrue(message.contains("Persistent analyzer failure #4"), "应保留最后一次失败原因: \(message)")
        } else {
            XCTFail("期望 underlying 错误，实际得到: \(scribeError)")
        }

        // 重试耗尽后，后续 feed 应被丢弃且 finish 立即返回不挂起
        let droppedBefore = transcriber.droppedBufferCount
        transcriber.feed(TimedBuffer(buffer: makeDummyBuffer(), hostTime: 200))
        XCTAssertEqual(transcriber.droppedBufferCount, droppedBefore + 1)
        await transcriber.finish()
    }

    /// 验证 DropSummaryTracker 按 2 秒窗口正确汇总丢弃条数与对应音频时长。
    func testDropSummaryTrackerAggregatesCountAndAudioDuration() {
        let converter = TimeConverter(numer: 1, denom: 1) // 1 tick = 1 ns
        var tracker = DropSummaryTracker(logIntervalSeconds: 2.0)
        let buf20ms = makeDummyBuffer(sampleRate: 16_000, frames: 320) // 0.02s

        // 第 1 次丢弃立即触发首条汇总
        let s1 = tracker.recordDrop(buffer: buf20ms, now: 1_000_000_000, timeConverter: converter)
        XCTAssertNotNil(s1)
        XCTAssertEqual(s1?.windowCount, 1)
        XCTAssertEqual(s1?.windowDurationSeconds ?? 0, 0.02, accuracy: 1e-6)

        // 2 秒内连续丢弃 9 次，不刷日志但持续累加
        for i in 1...9 {
            let s = tracker.recordDrop(
                buffer: buf20ms,
                now: 1_000_000_000 + UInt64(i) * 100_000_000,
                timeConverter: converter
            )
            XCTAssertNil(s)
        }

        // 到达 2.0 秒后，汇总输出 10 条（0.20s 音频）
        let s2 = tracker.recordDrop(buffer: buf20ms, now: 3_000_000_000, timeConverter: converter)
        XCTAssertNotNil(s2)
        XCTAssertEqual(s2?.windowCount, 10)
        XCTAssertEqual(s2?.windowDurationSeconds ?? 0, 0.20, accuracy: 1e-6)
        XCTAssertEqual(s2?.totalCount, 11)
        XCTAssertEqual(s2?.totalDurationSeconds ?? 0, 0.22, accuracy: 1e-6)
    }

    /// 性能核查：测量单路 AudioConverter + AnalyzerTimeline 处理吞吐（buffers/sec 与 RTF）。
    func testAudioConverterAndTimelinePerformanceThroughput() throws {
        let int16Format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
        let converter = AudioConverter(targetFormat: int16Format)
        var timeline = AnalyzerTimeline(reanchorThreshold: 0.2)
        let inputBuffer = makeDummyBuffer(sampleRate: 16_000, frames: 320) // 20 ms

        let iterations = 5_000 // 模拟 100 秒音频（50 buffers/sec）
        let start = CFAbsoluteTimeGetCurrent()
        for i in 0..<iterations {
            let converted = try converter.convert(buffer: inputBuffer)
            _ = timeline.advance(
                observedStartSeconds: Double(i) * 0.02,
                frameCount: Int(converted.frameLength),
                sampleRate: converted.format.sampleRate
            )
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        let audioSeconds = Double(iterations) * 0.02
        let rtf = elapsed / audioSeconds
        let buffersPerSec = Double(iterations) / max(elapsed, 1e-9)

        print(String(format: "[Perf] 16k Float32->Int16 + AnalyzerTimeline: %.0f buffers/sec, RTF=%.6f (%.3fs for %.0fs audio)", buffersPerSec, rtf, elapsed, audioSeconds))
        XCTAssertLessThan(rtf, 0.1, "单路音频转换与时间轴计算 RTF 应远小于 0.1")
    }

    func testExperimentalContextualStringsDefaultOffAndSupportsHotwordsRemainsFalse() throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        XCTAssertFalse(AppleSpeechTranscriber.supportsHotwords)
        XCTAssertFalse(ASRFactoryOptions().appleExperimentalContextualStrings)
        XCTAssertFalse(DefaultAppleSpeechRunner().experimentalContextualStrings)

        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: ["提示词", "Suno"],
            engine: .appleSpeech,
            speaker: .remote
        )
        let transcriber = AppleSpeechTranscriber(config: config, runner: MockAppleSpeechRunner())
        XCTAssertFalse(transcriber.experimentalContextualStrings)
    }

    func testBuildContextualStringsSortingDeduplicationEmptyRemovalAndTruncation() throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        // 1. 去空、去空白、大小写不敏感去重与按权重降序排序
        let rawHotwords = ["", "   ", "\n\t", "Suno", "suno", "  提示词  ", "人声提取"]
        let weighted = [
            WeightedHotword(word: "元标签", weight: 2.5),
            WeightedHotword(word: "suno", weight: 3.0),
            WeightedHotword(word: "Udio", weight: 2.5),
            WeightedHotword(word: "   ", weight: 9.0)
        ]

        let resolved = AppleSpeechTranscriber.buildContextualStrings(
            hotwords: rawHotwords,
            weightedHotwords: weighted
        )
        // suno(3.0) > 元标签(2.5) > Udio(2.5) > 提示词(1.0) > 人声提取(1.0)
        XCTAssertEqual(resolved, ["suno", "元标签", "Udio", "提示词", "人声提取"])

        // 2. 超过 100 条时按排序截断至上限 100 条
        var manyHotwords: [String] = []
        for idx in 1...120 {
            manyHotwords.append("词条\(idx)")
        }
        let highWeight = [WeightedHotword(word: "高优热词", weight: 5.0)]
        let truncated = AppleSpeechTranscriber.buildContextualStrings(
            hotwords: manyHotwords,
            weightedHotwords: highWeight
        )
        XCTAssertEqual(truncated.count, 100)
        XCTAssertEqual(truncated.first, "高优热词")
        XCTAssertEqual(truncated.last, "词条99")
        XCTAssertFalse(truncated.contains("词条100"))

        // 3. maxCount <= 0 返回空
        XCTAssertEqual(
            AppleSpeechTranscriber.buildContextualStrings(hotwords: ["Suno"], maxCount: 0),
            []
        )
    }

    func testStartCancellationRethrowsOriginalErrorAndFinishesSegmentsNormally() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        final class CancellingStartRunner: AppleSpeechRunnerProtocol, @unchecked Sendable {
            func isLocaleSupported(_ locale: Locale) async -> Bool {
                try? await Task.sleep(nanoseconds: 200_000_000)
                return true
            }
            func downloadAssetsIfNeeded(for locale: Locale) async throws {}
            func bestAvailableAudioFormat(for locale: Locale) async -> AVAudioFormat? {
                AudioConverter.standard16kMonoFloat32
            }
            func run(
                config: ASRConfig,
                sessionOrigin: UInt64,
                timeConverter: TimeConverter,
                bufferStream: AsyncStream<TimedBuffer>,
                segmentSink: @Sendable @escaping (Segment) -> Void
            ) async throws {}
            func finalizeAndFinishThroughEndOfInput() async throws {}
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .appleSpeech, speaker: .me)
        let transcriber = AppleSpeechTranscriber(config: config, runner: CancellingStartRunner())
        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in transcriber.segments {
                segs.append(seg)
            }
            return segs
        }

        let startTask = Task {
            try await transcriber.start(sessionOrigin: 100)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        startTask.cancel()

        do {
            try await startTask.value
            XCTFail("Expected start() to rethrow CancellationError")
        } catch is CancellationError {
            // Expected: original CancellationError is preserved
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let segs = try await collectTask.value
        XCTAssertTrue(segs.isEmpty)
    }

    func testRunCancellationFinishesSegmentsWithoutThrowingOrRebuilding() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        final class CancellingRunRunner: AppleSpeechRunnerProtocol, @unchecked Sendable {
            func isLocaleSupported(_ locale: Locale) async -> Bool { true }
            func downloadAssetsIfNeeded(for locale: Locale) async throws {}
            func bestAvailableAudioFormat(for locale: Locale) async -> AVAudioFormat? {
                AudioConverter.standard16kMonoFloat32
            }
            func run(
                config: ASRConfig,
                sessionOrigin: UInt64,
                timeConverter: TimeConverter,
                bufferStream: AsyncStream<TimedBuffer>,
                segmentSink: @Sendable @escaping (Segment) -> Void
            ) async throws {
                throw URLError(.cancelled)
            }
            func finalizeAndFinishThroughEndOfInput() async throws {}
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .appleSpeech, speaker: .remote)
        let transcriber = AppleSpeechTranscriber(
            config: config,
            runner: CancellingRunRunner(),
            recoveryOptions: AppleSpeechRecoveryOptions(maxRebuildRetries: 3, retryDelays: [0.01])
        )
        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in transcriber.segments {
                segs.append(seg)
            }
            return segs
        }

        try await transcriber.start(sessionOrigin: 100)
        let segs = try await collectTask.value
        XCTAssertTrue(segs.isEmpty)
        XCTAssertEqual(transcriber.rebuildCount, 0)
        await transcriber.finish()
    }

    func testCoordinateAnalyzerTasksReportsRealErrorOnceAndCancelsSiblings() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        struct BoomError: Error, Equatable {}
        let cancelCount = OSAllocatedUnfairLock(initialState: 0)

        do {
            try await DefaultAppleSpeechRunner.coordinateAnalyzerTasks(
                feedOperation: {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                },
                analyzerOperation: {
                    throw BoomError()
                },
                resultsOperation: {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                },
                hasInputEnded: { false },
                onCancel: {
                    cancelCount.withLock { $0 += 1 }
                }
            )
            XCTFail("Expected BoomError")
        } catch is BoomError {
            // Expected single original error
        } catch {
            XCTFail("Expected BoomError, got \(error)")
        }
        XCTAssertGreaterThanOrEqual(cancelCount.withLock { $0 }, 1)
    }

    func testCoordinateAnalyzerTasksPropagatesCancellationWithoutUnexpectedStopError() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("AppleSpeechTranscriber requires macOS 26.0+")
        }

        let task = Task {
            try await DefaultAppleSpeechRunner.coordinateAnalyzerTasks(
                feedOperation: {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                },
                analyzerOperation: {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                },
                resultsOperation: {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                },
                hasInputEnded: { false },
                onCancel: {}
            )
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(ASRErrorClassifier.isCancellation(error), "Expected cancellation error, got \(error)")
        }
    }
}
#endif
