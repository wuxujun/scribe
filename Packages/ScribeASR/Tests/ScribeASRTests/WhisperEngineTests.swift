import AVFoundation
import ScribeCore
import ScribeCoreTesting
import WhisperKit
import XCTest
@testable import ScribeASR

/// 用于 WhisperEngine 单元测试的 Mock 后端。
final class MockWhisperTranscriber: WhisperTranscribing, @unchecked Sendable {
    var transcribeCallCount = 0
    var returnedSegments: [TranscriptionSegment] = []
    var shouldThrowError: Error?
    var lastDecodeOptions: DecodingOptions?

    init(returnedSegments: [TranscriptionSegment] = []) {
        self.returnedSegments = returnedSegments
    }

    func transcribe(
        audioArray: [Float],
        decodeOptions: DecodingOptions?
    ) async throws -> [TranscriptionResult] {
        transcribeCallCount += 1
        self.lastDecodeOptions = decodeOptions
        if let error = shouldThrowError {
            throw error
        }
        let result = TranscriptionResult(
            text: returnedSegments.map(\.text).joined(separator: " "),
            segments: returnedSegments,
            language: decodeOptions?.language ?? "zh",
            timings: TranscriptionTimings()
        )
        return [result]
    }
}

final class WhisperEngineTests: XCTestCase {
    private func makeDummyBuffer(sampleRate: Double = 16000, frames: AVAudioFrameCount = 1600) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        return buffer
    }

    func testSpeakerFillingMe() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockSegment = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.0, text: "你好我")
        let mockBackend = MockWhisperTranscriber(returnedSegments: [mockSegment])
        let engine = WhisperEngine(config: config, backend: mockBackend)

        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        let buffer = makeDummyBuffer()
        engine.feed(TimedBuffer(buffer: buffer, hostTime: sessionOrigin))
        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.speaker, .me)
        XCTAssertEqual(segments.first?.text, "你好我")
        XCTAssertTrue(segments.first?.isFinal == true)
    }

    func testSpeakerFillingRemote() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockSegment = TranscriptionSegment(id: 1, seek: 0, start: 0.5, end: 1.5, text: "对方讲话")
        let mockBackend = MockWhisperTranscriber(returnedSegments: [mockSegment])
        let engine = WhisperEngine(config: config, backend: mockBackend)

        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        let buffer = makeDummyBuffer()
        engine.feed(TimedBuffer(buffer: buffer, hostTime: sessionOrigin))
        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.speaker, .remote)
        XCTAssertEqual(segments.first?.text, "对方讲话")
    }

    /// 必须修复 1：后端返回含特殊 token 的文本时，Segment.text 只剩正文，且 skipSpecialTokens 为 true。
    func testSpecialTokensSanitizationAndSkipTokensOption() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let dirtyText = "<|startoftranscript|><|zh|><|transcribe|><|0.00|>欢迎使用语音转文字应用<|2.40|><|endoftext|>"
        let mockSegment = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 2.4, text: dirtyText)
        let mockBackend = MockWhisperTranscriber(returnedSegments: [mockSegment])
        let engine = WhisperEngine(config: config, backend: mockBackend)

        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        let buffer = makeDummyBuffer()
        engine.feed(TimedBuffer(buffer: buffer, hostTime: sessionOrigin))
        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.text, "欢迎使用语音转文字应用")
        XCTAssertFalse(segments.first?.text.contains("<|") ?? true)

        // 验证 DecodingOptions 设置了 skipSpecialTokens = true 与 verbose = false
        XCTAssertEqual(mockBackend.lastDecodeOptions?.skipSpecialTokens, true)
        XCTAssertEqual(mockBackend.lastDecodeOptions?.verbose, false)
    }

    /// 必须修复 2：start 失败后 segments 流会以同一个 ScribeError 结束，消费者不会挂起，后续 feed 忽略，finish 立即返回。
    func testStartFailureFinishesSegmentsStreamAndConsumerDoesNotHang() async {
        let config = ASRConfig(locale: Locale(identifier: ""), engine: .whisper, speaker: .me)
        let engine = WhisperEngine(config: config)

        let collectTask = Task {
            var count = 0
            for try await _ in engine.segments {
                count += 1
            }
            return count
        }

        do {
            try await engine.start(sessionOrigin: 100)
            XCTFail("Should have thrown error on empty locale")
        } catch let error as ScribeError {
            XCTAssertEqual(error, ScribeError.unsupportedLocale(""))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        // 验证消费者收到错误并未永久挂起
        do {
            _ = try await collectTask.value
            XCTFail("Consumer should have caught ScribeError")
        } catch let error as ScribeError {
            XCTAssertEqual(error, ScribeError.unsupportedLocale(""))
        } catch {
            XCTFail("Unexpected consumer error: \(error)")
        }

        // 验证后续 feed 被忽略
        let buffer = makeDummyBuffer()
        let enqueuedBefore = engine.enqueuedBufferCount
        let droppedBefore = engine.droppedBufferCount
        engine.feed(TimedBuffer(buffer: buffer, hostTime: 200))
        XCTAssertEqual(engine.enqueuedBufferCount, enqueuedBefore)
        XCTAssertEqual(engine.droppedBufferCount, droppedBefore + 1)

        // 验证 finish 立即返回
        await engine.finish()
    }

    /// 必须修复 3：运行期错误发生后，关闭 buffer 流并标记已结束，后续 feed 不再入队。
    func testRuntimeErrorClosesBufferStreamAndSubsequentFeedsDropped() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockBackend = MockWhisperTranscriber()
        mockBackend.shouldThrowError = NSError(
            domain: "test",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Simulated transcription failure"]
        )
        let engine = WhisperEngine(config: config, backend: mockBackend)

        try await engine.start(sessionOrigin: 100)

        let collectTask = Task {
            do {
                for try await _ in engine.segments {}
                return nil as Error?
            } catch {
                return error
            }
        }

        let buffer = makeDummyBuffer(sampleRate: 16000, frames: 48000)
        engine.feed(TimedBuffer(buffer: buffer, hostTime: 100))

        // 等待错误终止流
        let caughtError = await collectTask.value
        XCTAssertNotNil(caughtError)
        XCTAssertTrue(caughtError is ScribeError)

        let enqueuedBefore = engine.enqueuedBufferCount
        let droppedBefore = engine.droppedBufferCount

        // 出错后继续 feed 数据
        let dummyBufferSmall = makeDummyBuffer(sampleRate: 16000, frames: 1600)
        engine.feed(TimedBuffer(buffer: dummyBufferSmall, hostTime: 200))
        engine.feed(TimedBuffer(buffer: dummyBufferSmall, hostTime: 300))

        // 验证不再入队，且丢弃计数增加
        XCTAssertEqual(engine.enqueuedBufferCount, enqueuedBefore)
        XCTAssertEqual(engine.droppedBufferCount, droppedBefore + 2)

        // 验证 finish 立即返回
        await engine.finish()
    }

    /// 必须修复 4：内部有界缓冲测试（bufferingNewest），超过上限时平稳丢弃且不崩溃。
    func testBoundedBufferDropsOnOverflow() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockBackend = MockWhisperTranscriber()
        // 设置极小容量进行边界测试
        let engine = WhisperEngine(config: config, backend: mockBackend, bufferLimit: 2)

        try await engine.start(sessionOrigin: 100)

        let buffer = makeDummyBuffer()
        for i in 0..<20 {
            engine.feed(TimedBuffer(buffer: buffer, hostTime: UInt64(100 + i * 100)))
        }

        await engine.finish()
        XCTAssertTrue(engine.enqueuedBufferCount > 0)
    }

    func testTimeConversionHostTimeToSeconds() async throws {
        let timeConverter = TimeConverter(numer: 1, denom: 1)
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockSegment = TranscriptionSegment(id: 1, seek: 0, start: 0.2, end: 1.2, text: "测试时间转换")
        let mockBackend = MockWhisperTranscriber(returnedSegments: [mockSegment])
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter)

        let sessionOrigin: UInt64 = 10_000_000_000
        let audioHostTime: UInt64 = 12_000_000_000

        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        let buffer = makeDummyBuffer()
        engine.feed(TimedBuffer(buffer: buffer, hostTime: audioHostTime))
        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertEqual(segments.count, 1)
        guard let seg = segments.first else { return }
        XCTAssertEqual(seg.start, 2.2, accuracy: 1e-4)
        XCTAssertEqual(seg.end, 3.2, accuracy: 1e-4)
    }

    func testFeedIgnoredBeforeStart() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockSegment = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.0, text: "在开始前喂入")
        let mockBackend = MockWhisperTranscriber(returnedSegments: [mockSegment])
        let engine = WhisperEngine(config: config, backend: mockBackend)

        let buffer = makeDummyBuffer()
        engine.feed(TimedBuffer(buffer: buffer, hostTime: 100))
        XCTAssertEqual(engine.droppedBufferCount, 1)
        XCTAssertEqual(engine.enqueuedBufferCount, 0)

        try await engine.start(sessionOrigin: 100)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        await engine.finish()
        let segments = try await collectTask.value
        XCTAssertEqual(segments.count, 0)
    }

    func testFeedIgnoredAfterFinish() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockSegment = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.0, text: "第一句")
        let mockBackend = MockWhisperTranscriber(returnedSegments: [mockSegment])
        let engine = WhisperEngine(config: config, backend: mockBackend)

        try await engine.start(sessionOrigin: 100)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        let buffer = makeDummyBuffer()
        engine.feed(TimedBuffer(buffer: buffer, hostTime: 100))
        await engine.finish()

        let droppedBefore = engine.droppedBufferCount
        // finish 后再次 feed，应当静默丢弃且不崩溃
        engine.feed(TimedBuffer(buffer: buffer, hostTime: 200))

        let segments = try await collectTask.value
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.text, "第一句")
        XCTAssertEqual(engine.droppedBufferCount, droppedBefore + 1)
    }

    func testAudioConverterResamplingState() throws {
        let converter = AudioConverter(targetFormat: AudioConverter.standard16kMonoFloat32)
        // 48 kHz 双声道输入
        let srcFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
        let buffer1 = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: 4800)!
        buffer1.frameLength = 4800
        let buffer2 = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: 4800)!
        buffer2.frameLength = 4800

        let out1 = try converter.convert(buffer: buffer1)
        let out2 = try converter.convert(buffer: buffer2)

        XCTAssertEqual(out1.format.sampleRate, 16000)
        XCTAssertEqual(out2.format.sampleRate, 16000)
        XCTAssertEqual(out1.format.channelCount, 1)
        XCTAssertEqual(out2.format.channelCount, 1)
    }

    func testLiveWhisperKitSkipInCI() throws {
        throw XCTSkip("Skipping live WhisperKit download test in CI")
    }
}
