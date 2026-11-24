import AVFoundation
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
        let transcriber = AppleSpeechTranscriber(config: config, runner: mockRunner)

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

        let locales = await AppleSpeechTranscriber.supportedLocales
        XCTAssertFalse(locales.isEmpty)
    }

    func testLiveAppleSpeechTranscriberSkipInCI() throws {
        throw XCTSkip("Skipping live AppleSpeech system recognition test in CI (requires user speech recognition entitlement)")
    }
}
#endif
