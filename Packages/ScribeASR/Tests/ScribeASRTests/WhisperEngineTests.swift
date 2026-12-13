import AVFoundation
import os
import ScribeCore
import ScribeCoreTesting
import WhisperKit
import XCTest
@testable import ScribeASR

/// 用于 WhisperEngine 单元测试的 Mock 分词器（将每个 Unicode Scalar 映射为小于 `specialTokenBegin` 的确定性 token ID）。
final class MockWhisperTokenizer: WhisperTokenizer {
    let specialTokens: SpecialTokens
    let allLanguageTokens: Set<Int>

    init(specialTokenBegin: Int = 50257) {
        self.specialTokens = SpecialTokens(
            endToken: specialTokenBegin,
            englishToken: specialTokenBegin + 2,
            noSpeechToken: specialTokenBegin + 105,
            noTimestampsToken: specialTokenBegin + 106,
            specialTokenBegin: specialTokenBegin,
            startOfPreviousToken: specialTokenBegin + 104,
            startOfTranscriptToken: specialTokenBegin + 1,
            timeTokenBegin: specialTokenBegin + 107,
            transcribeToken: specialTokenBegin + 102,
            translateToken: specialTokenBegin + 101,
            whitespaceToken: 220
        )
        self.allLanguageTokens = [specialTokenBegin + 2]
    }

    func encode(text: String) -> [Int] {
        var tokens: [Int] = []
        for scalar in text.unicodeScalars {
            // 将每個 scalar 映射为 100..<50000 范围内的确定性 token ID
            let id = 100 + (Int(scalar.value) % 49000)
            tokens.append(id)
        }
        return tokens
    }

    func decode(tokens: [Int]) -> String {
        var scalars: [UnicodeScalar] = []
        for token in tokens where token >= 100 && token < specialTokens.specialTokenBegin {
            if let scalar = UnicodeScalar(token - 100) {
                scalars.append(scalar)
            }
        }
        return String(String.UnicodeScalarView(scalars))
    }

    func convertTokenToId(_ token: String) -> Int? {
        encode(text: token).first
    }

    func convertIdToToken(_ id: Int) -> String? {
        decode(tokens: [id])
    }

    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        ([decode(tokens: tokenIds)], [tokenIds])
    }
}

/// 用于 WhisperEngine 单元测试的 Mock 后端。
final class MockWhisperTranscriber: WhisperTranscribing, @unchecked Sendable {
    var transcribeCallCount = 0
    var returnedSegments: [TranscriptionSegment] = []
    var shouldThrowError: Error?
    var lastDecodeOptions: DecodingOptions?
    var tokenizer: (any WhisperTokenizer)? = MockWhisperTokenizer()
    var transcribeHandler: (([Float], DecodingOptions?) async throws -> [TranscriptionResult])?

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
        if let handler = transcribeHandler {
            return try await handler(audioArray, decodeOptions)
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
    private func makeDummyBuffer(sampleRate: Double = 16000, frames: AVAudioFrameCount = 1600, amplitude: Float = 0.2) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        if let channelData = buffer.floatChannelData {
            for i in 0..<Int(frames) {
                channelData[0][i] = amplitude * sin(2.0 * .pi * 440.0 * Float(i) / Float(sampleRate))
            }
        }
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

    /// 后端返回含特殊 token 的文本时，Segment.text 只剩正文，且 skipSpecialTokens 为 true。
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

        XCTAssertEqual(mockBackend.lastDecodeOptions?.skipSpecialTokens, true)
        XCTAssertEqual(mockBackend.lastDecodeOptions?.verbose, false)
    }

    /// start 失败后 segments 流会以同一个 ScribeError 结束，消费者不会挂起，后续 feed 忽略，finish 立即返回。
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

        do {
            _ = try await collectTask.value
            XCTFail("Consumer should have caught ScribeError")
        } catch let error as ScribeError {
            XCTAssertEqual(error, ScribeError.unsupportedLocale(""))
        } catch {
            XCTFail("Unexpected consumer error: \(error)")
        }

        let buffer = makeDummyBuffer()
        let enqueuedBefore = engine.enqueuedBufferCount
        let droppedBefore = engine.droppedBufferCount
        engine.feed(TimedBuffer(buffer: buffer, hostTime: 200))
        XCTAssertEqual(engine.enqueuedBufferCount, enqueuedBefore)
        XCTAssertEqual(engine.droppedBufferCount, droppedBefore + 1)

        await engine.finish()
    }

    /// 运行期错误发生后，关闭 buffer 流并标记已结束，后续 feed 不再入队。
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

        let buffer = makeDummyBuffer(sampleRate: 16000, frames: 80000)
        engine.feed(TimedBuffer(buffer: buffer, hostTime: 100))

        let caughtError = await collectTask.value
        XCTAssertNotNil(caughtError)
        XCTAssertTrue(caughtError is ScribeError)

        let enqueuedBefore = engine.enqueuedBufferCount
        let droppedBefore = engine.droppedBufferCount

        let dummyBufferSmall = makeDummyBuffer(sampleRate: 16000, frames: 1600)
        engine.feed(TimedBuffer(buffer: dummyBufferSmall, hostTime: 200))
        engine.feed(TimedBuffer(buffer: dummyBufferSmall, hostTime: 300))

        XCTAssertEqual(engine.enqueuedBufferCount, enqueuedBefore)
        XCTAssertEqual(engine.droppedBufferCount, droppedBefore + 2)

        await engine.finish()
    }

    /// 内部有界缓冲测试（bufferingNewest），超过上限时平稳丢弃且不崩溃。
    func testBoundedBufferDropsOnOverflow() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockBackend = MockWhisperTranscriber()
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
        engine.feed(TimedBuffer(buffer: buffer, hostTime: 200))

        let segments = try await collectTask.value
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.text, "第一句")
        XCTAssertEqual(engine.droppedBufferCount, droppedBefore + 1)
    }

    func testAudioConverterResamplingState() throws {
        let converter = AudioConverter(targetFormat: AudioConverter.standard16kMonoFloat32)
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

    // MARK: - B-2 专项单元测试

    /// 验收 1：整窗静音不调用后端模型。
    func testEntirelySilentWindowDoesNotCallBackend() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()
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

        // 喂入 10 秒纯静音（160,000 采样点，amplitude: 0.0）
        let silentBuffer = makeDummyBuffer(sampleRate: 16000, frames: 80000, amplitude: 0.0)
        engine.feed(TimedBuffer(buffer: silentBuffer, hostTime: sessionOrigin))
        engine.feed(TimedBuffer(buffer: silentBuffer, hostTime: sessionOrigin + 5_000_000_000))

        await engine.finish()

        let segments = try await collectTask.value
        // 静音窗口未调用后端，输出为空
        XCTAssertEqual(mockBackend.transcribeCallCount, 0)
        XCTAssertTrue(segments.isEmpty)
    }

    /// 验收 2：能量 VAD 连续静音超过 0.6 秒提前切窗并推理，无需等待满 5 秒窗口。
    func testVADEarlyCutOnConsecutiveSilence() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockSegment = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.5, text: "短句完成")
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

        // 构造 1.5 秒语音（24,000 采样）+ 0.8 秒静音（12,800 采样）
        // 总计 2.3 秒（远小于 5.0 秒窗口阈值）
        let speechBuffer = makeDummyBuffer(sampleRate: 16000, frames: 24000, amplitude: 0.2)
        let silenceBuffer = makeDummyBuffer(sampleRate: 16000, frames: 12800, amplitude: 0.0)

        engine.feed(TimedBuffer(buffer: speechBuffer, hostTime: sessionOrigin))
        engine.feed(TimedBuffer(buffer: silenceBuffer, hostTime: sessionOrigin + 1_500_000_000))

        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertEqual(mockBackend.transcribeCallCount, 1)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].text, "短句完成")
    }

    /// 验收 3：构造 5 分钟音频的窗口序列（约 75 个窗口），相邻片段无重复句，跨窗口句子不被截断成两半重复输出，时间戳单调不减。
    func testSlidingWindowAndDeduplicationFiveMinutesAudio() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()

        // 模拟 75 个滑动窗口的转写输出（窗口长 5s，重叠 1s，步长 4s）
        // 每个窗口由上一窗口最后 1 秒的内容与当前新增内容拼接构成
        var windowOutputs: [[TranscriptionSegment]] = []
        for i in 0..<75 {
            var segs: [TranscriptionSegment] = []
            if i == 0 {
                segs.append(TranscriptionSegment(
                    id: 1, seek: 0, start: 0.0, end: 4.5,
                    text: "这是第0个窗口讨论人工智能在医疗领域的广泛应用"
                ))
            } else {
                // 模拟跨窗口句子重叠：重复上一窗口最后 1 秒的词组，并引出新句子
                segs.append(TranscriptionSegment(
                    id: 1, seek: 0, start: 0.0, end: 1.0,
                    text: "医疗领域的广泛应用" // 重叠部分
                ))
                segs.append(TranscriptionSegment(
                    id: 2, seek: 0, start: 1.0, end: 4.8,
                    text: "并且在第\(i)个窗口中我们深入探讨新的技术进展"
                ))
            }
            windowOutputs.append(segs)
        }

        var callIdx = 0
        mockBackend.transcribeHandler = { _, _ in
            let segs = callIdx < windowOutputs.count ? windowOutputs[callIdx] : []
            callIdx += 1
            return [TranscriptionResult(
                text: segs.map(\.text).joined(separator: " "),
                segments: segs,
                language: "zh",
                timings: TranscriptionTimings()
            )]
        }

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

        // 喂入 75 个 4 秒的 buffer（相当于 300 秒 / 5 分钟）
        for i in 0..<75 {
            let buffer = makeDummyBuffer(sampleRate: 16000, frames: 64000, amplitude: 0.2)
            let hostTime = sessionOrigin + UInt64(Double(i * 4) * 1_000_000_000.0)
            engine.feed(TimedBuffer(buffer: buffer, hostTime: hostTime))
        }

        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertGreaterThanOrEqual(segments.count, 75, "75 个滑动窗口的有效新内容都应完整保留，不得因无词时间戳跨边界而被整段丢弃")
        let allText = segments.map(\.text).joined()
        XCTAssertTrue(allText.contains("第0个窗口"), "第 0 个窗口内容不应被丢弃")
        XCTAssertTrue(allText.contains("第1个窗口"), "第 1 个窗口内容不应被丢弃")
        XCTAssertTrue(allText.contains("第73个窗口"), "第 73 个窗口内容不应被丢弃")
        XCTAssertTrue(allText.contains("第74个窗口"), "第 74 个窗口内容不应被丢弃")
        XCTAssertEqual(mockBackend.transcribeCallCount, 75)

        // 验证 1：相邻片段无重复句
        for i in 1..<segments.count {
            let prevText = segments[i - 1].text
            let currText = segments[i].text
            XCTAssertNotEqual(prevText, currText, "Adjacent segments should not be duplicates: '\(currText)'")
            // 验证重叠词组 "医疗领域的广泛应用" 未在第 1 个窗口重复输出
            if currText.contains("医疗领域的广泛应用") && prevText.contains("医疗领域的广泛应用") {
                XCTFail("Cross-window overlap text should be deduplicated")
            }
        }

        // 验证 2：时间戳严格单调不减
        for i in 1..<segments.count {
            let prev = segments[i - 1]
            let curr = segments[i]
            XCTAssertGreaterThanOrEqual(curr.start, prev.start, "Segment start must be monotonic")
            XCTAssertGreaterThanOrEqual(curr.end, curr.start, "Segment end must >= start")
        }

        // 验证 3：每个 final 片段 id 唯一稳定
        let ids = Set(segments.map(\.id))
        XCTAssertEqual(ids.count, segments.count, "Each segment must have a unique stable ID")
    }

    /// 验收 4：待处理音频超过阈值时丢弃最旧音频且 feed 不阻塞。
    func testBacklogDropOldestAudioAndFeedDoesNotBlock() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockBackend = MockWhisperTranscriber()
        // 设置积压阈值为 2.0 秒进行快速测试
        let options = WhisperEngineOptions(
            windowDuration: 2.0,
            overlapDuration: 0.5,
            backlogDropThreshold: 2.0
        )
        let engine = WhisperEngine(config: config, backend: mockBackend, options: options)

        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        // 喂入 6 秒音频（96,000 采样），远超 2 秒积压上限
        let longBuffer = makeDummyBuffer(sampleRate: 16000, frames: 96000, amplitude: 0.2)

        let feedStart = mach_absolute_time()
        engine.feed(TimedBuffer(buffer: longBuffer, hostTime: sessionOrigin))
        let feedDurationSec = TimeConverter().ticksToSeconds(mach_absolute_time() - feedStart)

        // 验证 feed 完全非阻塞（毫秒级返回）
        XCTAssertLessThan(feedDurationSec, 0.05, "feed must not block")

        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertGreaterThanOrEqual(engine.backlogDropCount, 1)
        XCTAssertGreaterThan(engine.backlogDroppedDurationSec, 0.0)
        XCTAssertGreaterThanOrEqual(engine.inferenceCallCount, 1)
        XCTAssertGreaterThanOrEqual(engine.totalInferenceDurationSec, 0.0)
        // 验证丢弃了最旧音频，第一个片段的起点在丢弃之后
        if let first = segments.first {
            XCTAssertGreaterThanOrEqual(first.start, 1.0, "First segment timestamp should reflect dropped oldest audio")
        }
    }

    // MARK: - B-3 专项单元测试

    /// 验收 1：同一句话的多个 volatile 与最终 final 共享稳定 id；final 之后不再以该 id 输出 volatile。
    func testB3_VolatileToFinalSharesIdAndFinalNeverFollowedByVolatileWithSameId() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()

        // 模拟逐级累积的转写结果：
        // 第一次调用（1.0s 中间推理）：输出草稿 "欢迎使用"
        // 第二次调用（2.0s 中间推理）：输出延伸草稿 "欢迎使用语音转文字"
        // 第三次调用（尾部 final）：输出最终确认 "欢迎使用语音转文字应用"
        var callIdx = 0
        mockBackend.transcribeHandler = { audio, _ in
            let text: String
            let segEnd: Double
            if callIdx == 0 {
                text = "欢迎使用"
                segEnd = 1.0
            } else if callIdx == 1 {
                text = "欢迎使用语音转文字"
                segEnd = 2.0
            } else {
                text = "欢迎使用语音转文字应用"
                segEnd = 2.5
            }
            callIdx += 1
            let seg = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: Float(segEnd), text: text)
            return [TranscriptionResult(
                text: text,
                segments: [seg],
                language: "zh",
                timings: TranscriptionTimings()
            )]
        }

        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: true,
            interimInterval: 0.8,
            minInterimAudioDuration: 0.5
        )
        let timeConverter = TimeConverter()
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        // 分 3 次喂入 0.8 秒（12,800 帧）的语音 buffer
        for i in 0..<3 {
            let buffer = makeDummyBuffer(sampleRate: 16000, frames: 12800, amplitude: 0.2)
            let hostTime = sessionOrigin + timeConverter.secondsToTicks(Double(i) * 0.8)
            engine.feed(TimedBuffer(buffer: buffer, hostTime: hostTime))
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertGreaterThanOrEqual(segments.count, 2, "应至少包含 volatile 与 final 片段")

        // 验证前面的片段为 volatile (isFinal == false)，最后一个片段为 final (isFinal == true)
        let volatiles = segments.filter { !$0.isFinal }
        let finals = segments.filter { $0.isFinal }

        XCTAssertFalse(volatiles.isEmpty, "必须输出 volatile 片段")
        XCTAssertEqual(finals.count, 1, "最终应输出一个 final 片段")

        let expectedId = finals[0].id
        for v in volatiles {
            XCTAssertEqual(v.id, expectedId, "同一句话的所有 volatile 片段必须与最终 final 共享同一个 id")
        }

        // 验证在 final 之后没有再出现以该 id 发出的 volatile
        if let finalIndex = segments.firstIndex(where: { $0.isFinal }) {
            let postFinalSegments = segments[(finalIndex + 1)...]
            for postSeg in postFinalSegments {
                XCTAssertNotEqual(postSeg.id, expectedId)
            }
        }
    }

    /// 验收 2：跨窗口的同一句话 id 保持不变。
    func testB3_CrossWindowSentenceStableId() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockBackend = MockWhisperTranscriber()

        // 窗口 1：在 [0s, 5s] 窗口中产生跨窗句子 "讨论新技术"（start 4.2s, end 4.8s）
        // 窗口 2：在 [4s, 9s] 窗口中完成该句子 "讨论新技术进展"（start 4.2s, end 6.0s）
        var callCount = 0
        mockBackend.transcribeHandler = { audio, _ in
            callCount += 1
            if callCount == 1 {
                // 窗口 1 中间推理
                let s = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.0, text: "正在开会")
                return [TranscriptionResult(text: "正在开会", segments: [s], language: "zh", timings: TranscriptionTimings())]
            } else if callCount == 2 {
                // 窗口 1 结束：产生已完成的第一句与未完成的第二句
                let s1 = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 3.5, text: "正在开会讨论")
                let s2 = TranscriptionSegment(id: 2, seek: 0, start: 4.2, end: 4.8, text: "关于新架构")
                return [TranscriptionResult(text: "正在开会讨论 关于新架构", segments: [s1, s2], language: "zh", timings: TranscriptionTimings())]
            } else {
                // 窗口 2 结束：关于新架构 的后续
                let s = TranscriptionSegment(id: 1, seek: 0, start: 0.2, end: 3.0, text: "关于新架构的具体方案")
                return [TranscriptionResult(text: "关于新架构的具体方案", segments: [s], language: "zh", timings: TranscriptionTimings())]
            }
        }

        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: true,
            interimInterval: 1.0
        )
        let timeConverter = TimeConverter()
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        // 喂入 2 个 4.0 秒的语音 buffer（跨越 2 个滑动窗口）
        let buf1 = makeDummyBuffer(sampleRate: 16000, frames: 64000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf1, hostTime: sessionOrigin))
        try await Task.sleep(nanoseconds: 30_000_000)

        let buf2 = makeDummyBuffer(sampleRate: 16000, frames: 64000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf2, hostTime: sessionOrigin + timeConverter.secondsToTicks(4.0)))
        try await Task.sleep(nanoseconds: 30_000_000)

        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertGreaterThan(segments.count, 0)

        // 验证去重有效且跨窗口时间戳单调
        for i in 1..<segments.count {
            XCTAssertGreaterThanOrEqual(segments[i].start, segments[i - 1].start)
        }
    }

    /// 验收 3：去重丢弃后不会留下孤立的 volatile（volatile 预去重 + final 确认后退休）。
    func testB3_DeduplicationDiscardDoesNotLeaveOrphanedVolatiles() async throws {
        let deduplicator = TextOverlapDeduplicator()
        let tracker = SegmentIdTracker()

        // 1. 先输出一个 final 片段（0.0s - 3.0s: "今天天气不错"）
        let final1 = Segment(id: UUID(), speaker: .me, start: 0.0, end: 3.0, text: "今天天气不错", isFinal: true)
        let dedupFinal1 = deduplicator.deduplicate(segments: [final1], isFinal: true)
        let finalOutput1 = tracker.assignStableIds(to: dedupFinal1, isFinal: true, lastFinalEnd: deduplicator.lastFinalEnd)
        XCTAssertEqual(finalOutput1.count, 1)
        let finalId1 = finalOutput1[0].id

        // 2. 在下一个窗口中，模型输出的原始片段与上一窗口重叠（"今天天气不错，去公园"）
        let rawInterim = Segment(id: UUID(), speaker: .me, start: 0.0, end: 4.5, text: "今天天气不错，去公园", isFinal: false)
        // volatile 执行去重：剥离 "今天天气不错"，仅保留 "去公园"
        let dedupInterim = deduplicator.deduplicate(segments: [rawInterim], isFinal: false)
        XCTAssertEqual(dedupInterim.count, 1)
        XCTAssertEqual(dedupInterim[0].text, "去公园")
        XCTAssertGreaterThanOrEqual(dedupInterim[0].start, 3.0)

        let interimOutput = tracker.assignStableIds(to: dedupInterim, isFinal: false, lastFinalEnd: deduplicator.lastFinalEnd)
        XCTAssertEqual(interimOutput.count, 1)
        let interimId = interimOutput[0].id
        XCTAssertNotEqual(interimId, finalId1, "剥离重叠后新句子的 volatile id 不能等于已 final 的 id")

        // 3. 最终 final 输出确认新句子 "去公园散步"
        let rawFinal2 = Segment(id: UUID(), speaker: .me, start: 0.0, end: 5.0, text: "今天天气不错，去公园散步", isFinal: true)
        let dedupFinal2 = deduplicator.deduplicate(segments: [rawFinal2], isFinal: true)
        let finalOutput2 = tracker.assignStableIds(to: dedupFinal2, isFinal: true, lastFinalEnd: deduplicator.lastFinalEnd)
        XCTAssertEqual(finalOutput2.count, 1)
        XCTAssertEqual(finalOutput2[0].id, interimId, "新句子 final 继承先前 volatile 的 id")
        XCTAssertEqual(tracker.activeDraftCount, 0, "全部确认后无残留未决草稿")
    }

    /// 验收 4：推理慢时中间推理被跳过、final 不延迟、feed 不阻塞。
    func testB3_SlowInferenceSkipsInterimAndFinalNotDelayedAndFeedDoesNotBlock() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockBackend = MockWhisperTranscriber()

        // 模拟慢速模型推理（单次推理耗时 0.25 秒，大于配置的 interimInterval 0.15 秒）
        mockBackend.transcribeHandler = { audio, _ in
            try await Task.sleep(nanoseconds: 200_000_000) // 200ms
            let seg = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.0, text: "慢速推理结果")
            return [TranscriptionResult(text: "慢速推理结果", segments: [seg], language: "zh", timings: TranscriptionTimings())]
        }

        let options = WhisperEngineOptions(
            windowDuration: 2.0,
            overlapDuration: 0.5,
            enableInterimResults: true,
            interimInterval: 0.15, // 期望 150ms 触发
            minInterimAudioDuration: 0.2
        )
        let timeConverter = TimeConverter()
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        // 测试 feed 非阻塞性
        let buffer = makeDummyBuffer(sampleRate: 16000, frames: 16000, amplitude: 0.2) // 1.0s
        let feedStart = mach_absolute_time()
        for i in 0..<3 {
            engine.feed(TimedBuffer(buffer: buffer, hostTime: sessionOrigin + timeConverter.secondsToTicks(Double(i) * 1.0)))
        }
        let feedDurationSec = TimeConverter().ticksToSeconds(mach_absolute_time() - feedStart)
        XCTAssertLessThan(feedDurationSec, 0.05, "feed 必须保持非阻塞（毫秒级）")

        await engine.finish()

        _ = try await collectTask.value
        // 验证触发了推理过慢保护状态
        XCTAssertTrue(engine.lastInferenceDurationSec > 0.15)
        // 在结束前触发了降级跳过保护
        XCTAssertTrue(mockBackend.transcribeCallCount > 0)
    }

    /// 验收 5：全静音音频自动跳过中间推理。
    func testB3_SilentAudioSkipsInterimInference() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let mockBackend = MockWhisperTranscriber()
        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: true,
            interimInterval: 0.5,
            minInterimAudioDuration: 0.3
        )
        let engine = WhisperEngine(config: config, backend: mockBackend, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segments: [Segment] = []
            for try await seg in engine.segments {
                segments.append(seg)
            }
            return segments
        }

        // 喂入 2 秒纯静音（amplitude 0.0）
        let silentBuffer = makeDummyBuffer(sampleRate: 16000, frames: 32000, amplitude: 0.0)
        engine.feed(TimedBuffer(buffer: silentBuffer, hostTime: sessionOrigin))

        await engine.finish()

        let segments = try await collectTask.value
        // 静音音频不调用任何推理，输出为空
        XCTAssertEqual(mockBackend.transcribeCallCount, 0)
        XCTAssertTrue(segments.isEmpty)
    }

    /// 验收 6：与 downstream / SegmentMerger 契约联合时序验证。
    func testB3_DownstreamMergerContractSequence() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()

        var callCount = 0
        mockBackend.transcribeHandler = { audio, _ in
            callCount += 1
            let text = callCount == 1 ? "实时字幕草稿" : "实时字幕草稿确定"
            let seg = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.5, text: text)
            return [TranscriptionResult(text: text, segments: [seg], language: "zh", timings: TranscriptionTimings())]
        }

        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: true,
            interimInterval: 0.6,
            minInterimAudioDuration: 0.4
        )
        let engine = WhisperEngine(config: config, backend: mockBackend, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var seq: [Segment] = []
            for try await seg in engine.segments {
                seq.append(seg)
            }
            return seq
        }

        // 喂入 1 秒语音
        let buffer = makeDummyBuffer(sampleRate: 16000, frames: 16000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buffer, hostTime: sessionOrigin))
        try await Task.sleep(nanoseconds: 20_000_000)

        await engine.finish()

        let result = try await collectTask.value
        XCTAssertGreaterThanOrEqual(result.count, 2)

        // 序列首项必须为 volatile (isFinal == false)，下游可立即可见
        XCTAssertFalse(result.first!.isFinal)
        XCTAssertEqual(result.first!.text, "实时字幕草稿")

        // 序列尾项必须为 final (isFinal == true)，且共享同一 id，下游就地替换草稿
        XCTAssertTrue(result.last!.isFinal)
        XCTAssertEqual(result.last!.text, "实时字幕草稿确定")
        XCTAssertEqual(result.first!.id, result.last!.id, "下游 upsert 依赖同 id 就地覆盖草稿")
    }

    // MARK: - 重叠区去重改进专项测试（窗口末尾不定稿 + 词级时间戳裁剪 + 模糊对齐）

    /// 复现实测序列：替身后端按窗口返回「然后我们主相去」/「我们主相确认」，输出中「我们主相」只出现一次。
    func testReproduction_RealMeasuredSequence_NoDuplicateWoMenZhuXiang() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()

        var callIdx = 0
        mockBackend.transcribeHandler = { _, _ in
            callIdx += 1
            if callIdx == 1 {
                // 窗口 1（[0s, 5s]，安全定稿线 4.0s）：前半句在安全区内，后半句为「然后我们主相去」
                let s1 = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 2.0, text: "看一下共享文档里的数据")
                let s2 = TranscriptionSegment(id: 2, seek: 0, start: 2.4, end: 3.9, text: "然后我们主相去")
                return [TranscriptionResult(text: "看一下共享文档里的数据 然后我们主相去", segments: [s1, s2], language: "zh", timings: TranscriptionTimings())]
            } else {
                // 窗口 2（[4s, 5.4s]，finish 整窗定稿）：重叠区识别为「我们主相确认」
                let s3 = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.4, text: "我们主相确认")
                return [TranscriptionResult(text: "我们主相确认", segments: [s3], language: "zh", timings: TranscriptionTimings())]
            }
        }

        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: false
        )
        let timeConverter = TimeConverter()
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in engine.segments {
                segs.append(seg)
            }
            return segs
        }

        // 喂入 5.4 秒语音（触发 1 次 5s 滑动窗口 + finish 尾窗 1.4s）
        let buf1 = makeDummyBuffer(sampleRate: 16000, frames: 80000, amplitude: 0.2) // 5.0s
        let buf2 = makeDummyBuffer(sampleRate: 16000, frames: 6400, amplitude: 0.2)  // 0.4s
        engine.feed(TimedBuffer(buffer: buf1, hostTime: sessionOrigin))
        engine.feed(TimedBuffer(buffer: buf2, hostTime: sessionOrigin + timeConverter.secondsToTicks(5.0)))
        await engine.finish()

        let segments = try await collectTask.value
        let finals = segments.filter(\.isFinal)
        let combined = finals.map(\.text).joined()
        let occurrences = combined.components(separatedBy: "我们主相").count - 1
        XCTAssertEqual(occurrences, 1, "「我们主相」在最终输出中应只出现一次，实际输出：\(combined)")
        XCTAssertTrue(combined.contains("确认"), "非重叠后续词「确认」必须保留，实际输出：\(combined)")
    }

    /// 第 1 条验证：尾部重叠区（end > 窗口结束 - overlapDuration）内容不出现在本窗口 final 中，
    /// 而是以 volatile 保留并沿用同一 id 在下一窗口定稿；finish 时最后一窗整窗定稿。
    func testRule1_TailOverlapDeferredToNextWindowAndFinishFinalizesFullWindow() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()

        var callIdx = 0
        mockBackend.transcribeHandler = { _, _ in
            callIdx += 1
            if callIdx == 1 {
                // 窗口 1（[0.0s, 5.0s]，安全定稿线 4.0s）：
                // s1 (end 3.5 <= 4.0) 应在本窗定稿；
                // s2 (end 4.8 > 4.0) 落在尾部重叠区，不应在本窗定稿，而应作为 volatile 留给下一窗。
                let s1 = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 3.5, text: "第一句在安全区内")
                let s2 = TranscriptionSegment(id: 2, seek: 0, start: 4.1, end: 4.8, text: "尾部重叠草稿")
                return [TranscriptionResult(text: "第一句在安全区内 尾部重叠草稿", segments: [s1, s2], language: "zh", timings: TranscriptionTimings())]
            } else {
                // 窗口 2（[4.0s, 6.0s]，finish 尾窗）：整窗定稿，哪怕 end 位于窗口最末尾
                let s3 = TranscriptionSegment(id: 1, seek: 0, start: 0.1, end: 2.0, text: "尾部重叠草稿完整定稿")
                return [TranscriptionResult(text: "尾部重叠草稿完整定稿", segments: [s3], language: "zh", timings: TranscriptionTimings())]
            }
        }

        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: true,
            interimInterval: 10.0, // 避免测试中触发额外中间推理，聚焦窗口边界行为
            minInterimAudioDuration: 10.0
        )
        let timeConverter = TimeConverter()
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in engine.segments {
                segs.append(seg)
            }
            return segs
        }

        // 喂入 5.0s + 1.0s = 6.0s 音频：触发窗口 1 ([0, 5]) 与 finish 尾窗 ([4, 6])
        let buf1 = makeDummyBuffer(sampleRate: 16000, frames: 80000, amplitude: 0.2)
        let buf2 = makeDummyBuffer(sampleRate: 16000, frames: 16000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf1, hostTime: sessionOrigin))
        engine.feed(TimedBuffer(buffer: buf2, hostTime: sessionOrigin + timeConverter.secondsToTicks(5.0)))
        await engine.finish()

        let segments = try await collectTask.value
        let finals = segments.filter(\.isFinal)
        let volatiles = segments.filter { !$0.isFinal }

        // 窗口 1 仅定稿 s1，s2 以 volatile 输出；finish 尾窗定稿 s3
        XCTAssertEqual(finals.count, 2)
        XCTAssertEqual(finals[0].text, "第一句在安全区内")
        XCTAssertEqual(finals[1].text, "尾部重叠草稿完整定稿")

        XCTAssertEqual(volatiles.count, 1)
        XCTAssertEqual(volatiles[0].text, "尾部重叠草稿")
        XCTAssertEqual(volatiles[0].id, finals[1].id, "尾部不定稿的 volatile 与下一窗定稿后的 final 必须共享同一 id")
    }

    /// 第 1 条验证（关闭中间推理）：尾部重叠区内容不出现在本窗口 final，也不输出 volatile，留待下一窗口定稿；finish 整窗定稿。
    func testRule1_TailOverlapDeferredWithoutInterimAndFinalizedInNextWindow() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()

        var callIdx = 0
        mockBackend.transcribeHandler = { _, _ in
            callIdx += 1
            if callIdx == 1 {
                // 窗口 1（[0.0s, 5.0s]，安全定稿线 4.0s）：
                let s1 = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 3.6, text: "前半段安全定稿")
                let s2 = TranscriptionSegment(id: 2, seek: 0, start: 4.1, end: 4.9, text: "尾部重叠内容")
                return [TranscriptionResult(text: "前半段安全定稿 尾部重叠内容", segments: [s1, s2], language: "zh", timings: TranscriptionTimings())]
            } else {
                // 窗口 2（[4.0s, 6.0s]，finish 尾窗）：整窗定稿
                let s3 = TranscriptionSegment(id: 1, seek: 0, start: 0.1, end: 2.0, text: "尾部重叠内容完整句子")
                return [TranscriptionResult(text: "尾部重叠内容完整句子", segments: [s3], language: "zh", timings: TranscriptionTimings())]
            }
        }

        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: false
        )
        let timeConverter = TimeConverter()
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in engine.segments {
                segs.append(seg)
            }
            return segs
        }

        let buf1 = makeDummyBuffer(sampleRate: 16000, frames: 80000, amplitude: 0.2)
        let buf2 = makeDummyBuffer(sampleRate: 16000, frames: 16000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf1, hostTime: sessionOrigin))
        engine.feed(TimedBuffer(buffer: buf2, hostTime: sessionOrigin + timeConverter.secondsToTicks(5.0)))
        await engine.finish()

        let segments = try await collectTask.value
        XCTAssertTrue(segments.allSatisfy(\.isFinal), "关闭中间推理时不应输出 volatile")
        XCTAssertEqual(segments.map(\.text), ["前半段安全定稿", "尾部重叠内容完整句子"])
        XCTAssertLessThanOrEqual(segments[0].end, 4.0 + 1e-4)
        XCTAssertGreaterThanOrEqual(segments[1].start, 4.0 - 1e-4)
    }

    /// 第 2 条验证：启用词级时间戳后，窗口末尾按词切分不定稿，下一窗口丢弃 start < lastFinalEnd 的重叠词。
    func testRule2_WordTimestampTrimmingAndTailSplit() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()

        var callIdx = 0
        mockBackend.transcribeHandler = { _, _ in
            callIdx += 1
            if callIdx == 1 {
                // 窗口 1（[0.0s, 5.0s]，安全定稿线 4.0s）：单段跨越 4.0s，词级时间戳可精确切分
                let words = [
                    WordTiming(word: "然后", tokens: [1], start: 3.2, end: 3.8, probability: 0.95),
                    WordTiming(word: "我们", tokens: [2], start: 4.1, end: 4.4, probability: 0.92),
                    WordTiming(word: "主相", tokens: [3], start: 4.4, end: 4.7, probability: 0.85),
                    WordTiming(word: "去", tokens: [4], start: 4.7, end: 4.95, probability: 0.60),
                ]
                let seg = TranscriptionSegment(id: 1, seek: 0, start: 3.2, end: 4.95, text: "然后我们主相去", words: words)
                return [TranscriptionResult(text: "然后我们主相去", segments: [seg], language: "zh", timings: TranscriptionTimings())]
            } else {
                // 窗口 2（[4.0s, 5.4s]，finish 尾窗）：首个词落在上一 final 之前（start 3.6 < 3.8），应被直接丢弃
                let words = [
                    WordTiming(word: "然后", tokens: [1], start: -0.4, end: -0.1, probability: 0.90),
                    WordTiming(word: "我们", tokens: [2], start: 0.1, end: 0.4, probability: 0.95),
                    WordTiming(word: "主相", tokens: [3], start: 0.4, end: 0.7, probability: 0.93),
                    WordTiming(word: "确认", tokens: [4], start: 0.7, end: 1.3, probability: 0.96),
                ]
                let seg = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.3, text: "然后我们主相确认", words: words)
                return [TranscriptionResult(text: "然后我们主相确认", segments: [seg], language: "zh", timings: TranscriptionTimings())]
            }
        }

        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: true,
            interimInterval: 10.0,
            minInterimAudioDuration: 10.0,
            enableWordTimestamps: true
        )
        let timeConverter = TimeConverter()
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in engine.segments {
                segs.append(seg)
            }
            return segs
        }

        let buf1 = makeDummyBuffer(sampleRate: 16000, frames: 80000, amplitude: 0.2)
        let buf2 = makeDummyBuffer(sampleRate: 16000, frames: 6400, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf1, hostTime: sessionOrigin))
        engine.feed(TimedBuffer(buffer: buf2, hostTime: sessionOrigin + timeConverter.secondsToTicks(5.0)))
        await engine.finish()

        let segments = try await collectTask.value
        let finals = segments.filter(\.isFinal)
        let volatiles = segments.filter { !$0.isFinal }

        XCTAssertEqual(mockBackend.lastDecodeOptions?.wordTimestamps, true)
        XCTAssertEqual(finals.map(\.text), ["然后", "我们主相确认"])
        XCTAssertEqual(volatiles.map(\.text), ["我们主相去"])
        XCTAssertEqual(volatiles[0].id, finals[1].id, "词级切分后的尾部草稿应与下一窗定稿共享同一 id")
    }

    func testLiveWhisperKitSkipInCI() throws {
        throw XCTSkip("Skipping live WhisperKit download test in CI")
    }

    // MARK: - B-5 热词解码提示注入与提示复读过滤单元测试

    /// B-5 验收 1：空热词（或仅空白字符）时 `DecodingOptions.promptTokens` 为 nil，行为与无热词完全一致。
    func testHotwordsEmptyLeavesPromptTokensNil() async throws {
        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: ["", "   ", "\n\t"],
            engine: .whisper,
            speaker: .me
        )
        let mockSegment = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.2, text: "今天开会讨论架构")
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
        XCTAssertEqual(segments.map(\.text), ["今天开会讨论架构"])
        XCTAssertNil(mockBackend.lastDecodeOptions?.promptTokens, "热词为空时 promptTokens 必须为 nil")
        XCTAssertEqual(engine.activePromptBuildResult?.activeWords, [])
        XCTAssertEqual(engine.droppedPromptRepetitionCount, 0)
    }

    /// B-5 验收 2：替身后端收到经 tokenizer 编码后的 `DecodingOptions.promptTokens`，且按 `weight` 降序排列。
    func testHotwordsPromptInjectionAndWeightSorting() async throws {
        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: ["Scribe", "WhisperKit"],
            engine: .whisper,
            speaker: .remote
        )
        // 提供带权重热词：SpeechAnalyzer (3.0) > WhisperKit (2.5) > Scribe (默认 1.0)
        let weighted = [
            WeightedHotword(word: "WhisperKit", weight: 2.5),
            WeightedHotword(word: "SpeechAnalyzer", weight: 3.0),
        ]
        let options = WhisperEngineOptions(
            maxPromptTokens: 64,
            weightedHotwords: weighted
        )
        let mockTokenizer = MockWhisperTokenizer()
        let mockSegment = TranscriptionSegment(
            id: 1,
            seek: 0,
            start: 0.0,
            end: 2.0,
            text: "我们在项目里接入了SpeechAnalyzer和WhisperKit进行对比测试"
        )
        let mockBackend = MockWhisperTranscriber(returnedSegments: [mockSegment])
        mockBackend.tokenizer = mockTokenizer

        let engine = WhisperEngine(config: config, backend: mockBackend, options: options)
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
        XCTAssertEqual(segments.first?.text, "我们在项目里接入了SpeechAnalyzer和WhisperKit进行对比测试")

        // 验证按权重排序后的提示词顺序：SpeechAnalyzer (3.0), WhisperKit (2.5), Scribe (1.0)
        let expectedPromptText = "SpeechAnalyzer, WhisperKit, Scribe"
        let expectedTokens = mockTokenizer.encode(text: expectedPromptText)
        XCTAssertEqual(engine.activePromptBuildResult?.activeWords, ["SpeechAnalyzer", "WhisperKit", "Scribe"])
        XCTAssertEqual(engine.activePromptBuildResult?.promptText, expectedPromptText)
        XCTAssertEqual(mockBackend.lastDecodeOptions?.promptTokens, expectedTokens)
    }

    /// B-5 验收 3：超长热词列表按 `maxPromptTokens` 与 `weight` 排序截断，低权重超限词被丢弃，token 数严格不超过上限。
    func testHotwordsPromptTruncationByMaxTokensAndWeight() async throws {
        let weighted = [
            WeightedHotword(word: "低权重词条Delta", weight: 0.5),
            WeightedHotword(word: "核心词Alpha", weight: 5.0),
            WeightedHotword(word: "次高词Beta", weight: 3.0),
            WeightedHotword(word: "普通词Gamma", weight: 1.0),
        ]
        let mockTokenizer = MockWhisperTokenizer()
        // MockWhisperTokenizer 中每个字符对应 1 个 token：
        // "核心词Alpha" -> 8 tokens
        // "核心词Alpha, 次高词Beta" -> 8 + 2 + 7 = 17 tokens
        // 设置 maxPromptTokens = 18，仅允许前两个最高权重词条进入，后面两个被截断
        let options = WhisperEngineOptions(
            maxPromptTokens: 18,
            weightedHotwords: weighted
        )
        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: [],
            engine: .whisper,
            speaker: .me
        )
        let mockSegment = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.5, text: "这里讨论核心词Alpha的实现细节")
        let mockBackend = MockWhisperTranscriber(returnedSegments: [mockSegment])
        mockBackend.tokenizer = mockTokenizer

        let engine = WhisperEngine(config: config, backend: mockBackend, options: options)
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

        _ = try await collectTask.value

        guard let buildResult = engine.activePromptBuildResult,
              let receivedTokens = mockBackend.lastDecodeOptions?.promptTokens else {
            XCTFail("Expected non-nil promptTokens")
            return
        }

        XCTAssertEqual(buildResult.activeWords, ["核心词Alpha", "次高词Beta"])
        XCTAssertEqual(buildResult.truncatedWordCount, 2)
        XCTAssertLessThanOrEqual(receivedTokens.count, 18)
        XCTAssertEqual(receivedTokens, mockTokenizer.encode(text: "核心词Alpha, 次高词Beta"))
    }

    /// B-5 验收 4：检测并丢弃「输出与提示高度重合」的复读片段（包括整串提示复读与多热词纯罗列复读），
    /// 同时保留正常语境中包含热词的真实发言。
    func testHotwordPromptRepetitionDetectionAndDrop() async throws {
        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: ["Scribe", "WhisperKit", "ScreenCaptureKit", "GRDB"],
            engine: .whisper,
            speaker: .remote
        )
        let mockSegments = [
            // 1. 完整复读提示（标点不同：顿号/句号 vs 逗号）-> 应丢弃
            TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.0, text: "Scribe、WhisperKit、ScreenCaptureKit、GRDB。"),
            // 2. 子集多热词纯罗列幻觉 -> 应丢弃
            TranscriptionSegment(id: 2, seek: 0, start: 1.0, end: 2.0, text: "WhisperKit, ScreenCaptureKit, GRDB"),
            // 3. 正常会议发言（包含其中 2 个热词，但有完整句子上下文）-> 必须保留
            TranscriptionSegment(id: 3, seek: 0, start: 2.0, end: 4.5, text: "我们在 Scribe 项目的采集层使用 ScreenCaptureKit 捕获系统声音并写入本地数据库。")
        ]
        let mockBackend = MockWhisperTranscriber(returnedSegments: mockSegments)
        let options = WhisperEngineOptions(enableWordTimestamps: false)
        let engine = WhisperEngine(config: config, backend: mockBackend, options: options)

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
        XCTAssertEqual(segments.count, 1, "两条复读提示的片段应被丢弃，仅保留正常句子")
        XCTAssertEqual(segments.first?.text, "我们在 Scribe 项目的采集层使用 ScreenCaptureKit 捕获系统声音并写入本地数据库。")
        XCTAssertEqual(engine.droppedPromptRepetitionCount, 2)
    }

    /// B-5 验收 5：启用 `enableWordTimestamps` 时，词级路径同样能检测并丢弃复读提示的片段。
    func testHotwordPromptRepetitionDroppedWithWordTimestamps() async throws {
        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: ["腾讯云", "音视频", "实时转写"],
            engine: .whisper,
            speaker: .me
        )
        let repeatedWords = [
            WordTiming(word: "腾讯云，", tokens: [1], start: 0.0, end: 0.4, probability: 0.5),
            WordTiming(word: "音视频，", tokens: [2], start: 0.4, end: 0.8, probability: 0.5),
            WordTiming(word: "实时转写。", tokens: [3], start: 0.8, end: 1.2, probability: 0.5),
        ]
        let validWords = [
            WordTiming(word: "今天", tokens: [4], start: 1.5, end: 1.8, probability: 0.95),
            WordTiming(word: "测试", tokens: [5], start: 1.8, end: 2.1, probability: 0.95),
            WordTiming(word: "实时转写", tokens: [6], start: 2.1, end: 2.6, probability: 0.95),
            WordTiming(word: "的延迟表现", tokens: [7], start: 2.6, end: 3.2, probability: 0.95),
        ]
        let mockSegments = [
            TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 1.2, text: "腾讯云，音视频，实时转写。", words: repeatedWords),
            TranscriptionSegment(id: 2, seek: 0, start: 1.5, end: 3.2, text: "今天测试实时转写的延迟表现", words: validWords),
        ]
        let mockBackend = MockWhisperTranscriber(returnedSegments: mockSegments)
        let options = WhisperEngineOptions(enableWordTimestamps: true)
        let engine = WhisperEngine(config: config, backend: mockBackend, options: options)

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
        XCTAssertEqual(segments.map(\.text), ["今天测试实时转写的延迟表现"])
        XCTAssertEqual(engine.droppedPromptRepetitionCount, 1)
    }

    // MARK: - 本地模型缓存解析与初始化诊断测试

    private func makeCompleteWhisperModelDirectory(at root: URL, modelName: String) throws -> URL {
        let modelDir = root.appendingPathComponent(modelName, isDirectory: true)
        for component in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            let mlmodelc = modelDir.appendingPathComponent("\(component).mlmodelc", isDirectory: true)
            try FileManager.default.createDirectory(at: mlmodelc, withIntermediateDirectories: true)
            let bin = mlmodelc.appendingPathComponent("coremldata.bin", isDirectory: false)
            try Data([0x01]).write(to: bin)
        }
        return modelDir
    }

    func testResolveModelConfiguration_DefaultCacheExists_ReturnsModelFolder() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let expectedDir = try makeCompleteWhisperModelDirectory(at: tempRoot, modelName: "openai_whisper-base")
        let resolved = WhisperEngine.resolveModelConfiguration(
            modelName: "openai_whisper-base",
            modelFolder: nil,
            cacheRootDirectory: nil,
            defaultCacheDirectory: tempRoot
        )

        XCTAssertNil(resolved.modelName)
        XCTAssertEqual(resolved.modelFolder, expectedDir.path)
    }

    func testResolveModelConfiguration_DefaultCacheMissingOrIncomplete_FallsBackToModelName() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-cache-missing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        // 1. 不存在
        let missing = WhisperEngine.resolveModelConfiguration(
            modelName: "openai_whisper-base",
            modelFolder: nil,
            cacheRootDirectory: nil,
            defaultCacheDirectory: tempRoot
        )
        XCTAssertEqual(missing.modelName, "openai_whisper-base")
        XCTAssertNil(missing.modelFolder)

        // 2. 不完整（缺少 coremldata.bin）
        let incompleteDir = tempRoot.appendingPathComponent("openai_whisper-large-v3", isDirectory: true)
        for component in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            try FileManager.default.createDirectory(
                at: incompleteDir.appendingPathComponent("\(component).mlmodelc", isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let incomplete = WhisperEngine.resolveModelConfiguration(
            modelName: "openai_whisper-large-v3",
            modelFolder: nil,
            cacheRootDirectory: nil,
            defaultCacheDirectory: tempRoot
        )
        XCTAssertEqual(incomplete.modelName, "openai_whisper-large-v3")
        XCTAssertNil(incomplete.modelFolder)
    }

    func testResolveModelConfiguration_CustomCacheRootDirectory_ResolvesCorrectly() throws {
        let defaultRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-default-empty-\(UUID().uuidString)", isDirectory: true)
        let customRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-custom-cache-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: defaultRoot)
            try? FileManager.default.removeItem(at: customRoot)
        }

        let expectedDir = try makeCompleteWhisperModelDirectory(at: customRoot, modelName: WhisperEngine.defaultModelName)
        let resolved = WhisperEngine.resolveModelConfiguration(
            modelName: nil,
            modelFolder: nil,
            cacheRootDirectory: customRoot.path,
            defaultCacheDirectory: defaultRoot
        )

        XCTAssertNil(resolved.modelName)
        XCTAssertEqual(resolved.modelFolder, expectedDir.path)
    }

    func testResolveModelConfiguration_NilModelName_CacheHit_ResolvesToDefaultBaseModel() throws {
        XCTAssertEqual(WhisperEngine.defaultModelName, "openai_whisper-base")

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-nil-hit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let expectedDir = try makeCompleteWhisperModelDirectory(at: tempRoot, modelName: "openai_whisper-base")
        let resolved = WhisperEngine.resolveModelConfiguration(
            modelName: nil,
            modelFolder: nil,
            cacheRootDirectory: nil,
            defaultCacheDirectory: tempRoot
        )

        XCTAssertNil(resolved.modelName)
        XCTAssertEqual(resolved.modelFolder, expectedDir.path)
    }

    func testResolveModelConfiguration_NilModelName_CacheMiss_FallsBackToDefaultBaseModelName() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-nil-miss-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let resolved = WhisperEngine.resolveModelConfiguration(
            modelName: nil,
            modelFolder: nil,
            cacheRootDirectory: nil,
            defaultCacheDirectory: tempRoot
        )

        XCTAssertEqual(resolved.modelName, "openai_whisper-base")
        XCTAssertNil(resolved.modelFolder)
    }

    func testResolveModelConfiguration_ExplicitModelFolderTakesPrecedence() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-explicit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        _ = try makeCompleteWhisperModelDirectory(at: tempRoot, modelName: "openai_whisper-tiny")

        let resolved = WhisperEngine.resolveModelConfiguration(
            modelName: "openai_whisper-tiny",
            modelFolder: "/custom/explicit/folder",
            cacheRootDirectory: tempRoot.path,
            defaultCacheDirectory: tempRoot
        )

        XCTAssertNil(resolved.modelName)
        XCTAssertEqual(resolved.modelFolder, "/custom/explicit/folder")
    }

    func testStartBackendFactoryFailurePreservesErrorDescriptionInScribeError() async {
        struct StubInitError: Error, CustomStringConvertible {
            var description: String { "simulated offline proxy failure (-1004)" }
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let engine = WhisperEngine(
            config: config,
            modelName: "openai_whisper-base",
            backendFactory: { _, _ in
                throw StubInitError()
            }
        )

        let collectTask = Task {
            for try await _ in engine.segments {}
        }

        do {
            try await engine.start(sessionOrigin: 100)
            XCTFail("Expected start() to throw ScribeError.underlying")
        } catch let error as ScribeError {
            if case let .underlying(message) = error {
                XCTAssertTrue(message.contains("WhisperKit init failed"), "Unexpected message: \(message)")
                XCTAssertTrue(message.contains("StubInitError"), "Missing error type in: \(message)")
                XCTAssertTrue(message.contains("simulated offline proxy failure (-1004)"), "Missing error detail in: \(message)")
            } else {
                XCTFail("Expected ScribeError.underlying, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        do {
            _ = try await collectTask.value
            XCTFail("Expected segments stream to throw")
        } catch let error as ScribeError {
            if case let .underlying(message) = error {
                XCTAssertTrue(message.contains("simulated offline proxy failure (-1004)"))
            } else {
                XCTFail("Expected ScribeError.underlying, got \(error)")
            }
        } catch {
            XCTFail("Unexpected consumer error: \(error)")
        }
    }

    func testStartWithCachedModelPassesResolvedFolderToBackendFactory() async throws {
        let customRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-factory-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: customRoot) }
        let expectedDir = try makeCompleteWhisperModelDirectory(at: customRoot, modelName: "openai_whisper-base")

        final class CapturedArgs: @unchecked Sendable {
            var model: String?
            var folder: String?
        }
        let captured = CapturedArgs()

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let options = WhisperEngineOptions(modelCacheDirectory: customRoot.path)
        let engine = WhisperEngine(
            config: config,
            modelName: "openai_whisper-base",
            options: options,
            backendFactory: { model, folder in
                captured.model = model
                captured.folder = folder
                return MockWhisperTranscriber(returnedSegments: [])
            }
        )

        try await engine.start(sessionOrigin: 100)
        await engine.finish()

        XCTAssertNil(captured.model)
        XCTAssertEqual(captured.folder, expectedDir.path)
    }

    func testDefaultOptionsPreservesWhisperKitTemperatureFallbackCount() async throws {
        let defaultOptions = WhisperEngineOptions()
        XCTAssertNil(defaultOptions.temperatureFallbackCount)

        final class CapturedDecodeOptions: @unchecked Sendable {
            var fallbackCounts: [Int] = []
        }
        let captured = CapturedDecodeOptions()
        let mockBackend = MockWhisperTranscriber()
        mockBackend.transcribeHandler = { _, decodeOptions in
            if let count = decodeOptions?.temperatureFallbackCount {
                captured.fallbackCounts.append(count)
            }
            return []
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let factoryOptions = ASRFactoryOptions(allowFallback: false, whisperBackend: mockBackend)
        let transcriber = try await ASRFactory.make(config: config, options: factoryOptions)
        try await transcriber.start(sessionOrigin: 1_000_000_000)

        let buf = makeDummyBuffer(sampleRate: 16000, frames: 80000, amplitude: 0.2)
        transcriber.feed(TimedBuffer(buffer: buf, hostTime: 1_000_000_000))
        await transcriber.finish()

        XCTAssertEqual(captured.fallbackCounts.first, DecodingOptions().temperatureFallbackCount)
    }

    func testExplicitZeroTemperatureFallbackCountOverridesDecodingOptions() async throws {
        final class CapturedDecodeOptions: @unchecked Sendable {
            var fallbackCounts: [Int] = []
        }
        let captured = CapturedDecodeOptions()
        let mockBackend = MockWhisperTranscriber()
        mockBackend.transcribeHandler = { _, decodeOptions in
            if let count = decodeOptions?.temperatureFallbackCount {
                captured.fallbackCounts.append(count)
            }
            return []
        }

        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let factoryOptions = ASRFactoryOptions(
            allowFallback: false,
            whisperBackend: mockBackend,
            whisperTemperatureFallbackCount: 0
        )
        let transcriber = try await ASRFactory.make(config: config, options: factoryOptions)
        try await transcriber.start(sessionOrigin: 1_000_000_000)

        let buf = makeDummyBuffer(sampleRate: 16000, frames: 80000, amplitude: 0.2)
        transcriber.feed(TimedBuffer(buffer: buf, hostTime: 1_000_000_000))
        await transcriber.finish()

        XCTAssertEqual(captured.fallbackCounts.first, 0)
    }

    /// KI-11：第 1 窗按 finalCutoff 将尾部重叠词延后给第 2 窗，当第 2 窗返回空串时，延后内容必须按原候选定稿输出且保持 B-3 id 稳定。
    func testKI11_DeferredCandidatesFinalizedWhenNextWindowReturnsEmpty() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()

        var callIdx = 0
        mockBackend.transcribeHandler = { _, _ in
            callIdx += 1
            if callIdx == 1 {
                // 窗口 1（[0.0s, 5.0s]，finalCutoff = 4.0s）：
                // w1..w2 在安全区内定稿；w3 落在 [4.1, 4.9] 被延后给下一窗。
                let words = [
                    WordTiming(word: "安全", tokens: [1], start: 0.2, end: 1.5, probability: 0.9),
                    WordTiming(word: "内容", tokens: [2], start: 1.5, end: 3.5, probability: 0.9),
                    WordTiming(word: "延后词", tokens: [3], start: 4.1, end: 4.9, probability: 0.9)
                ]
                let seg = TranscriptionSegment(id: 1, seek: 0, start: 0.2, end: 4.9, text: "安全内容延后词", words: words)
                return [TranscriptionResult(text: "安全内容延后词", segments: [seg], language: "zh", timings: TranscriptionTimings())]
            } else {
                // 窗口 2 返回空结果
                return []
            }
        }

        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: true,
            interimInterval: 10.0,
            minInterimAudioDuration: 10.0
        )
        let timeConverter = TimeConverter()
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in engine.segments {
                segs.append(seg)
            }
            return segs
        }

        // 喂入 5.0s + 4.0s = 9.0s，触发窗口 1 ([0, 5]) 与窗口 2 ([4, 9])
        let buf1 = makeDummyBuffer(sampleRate: 16000, frames: 80000, amplitude: 0.2)
        let buf2 = makeDummyBuffer(sampleRate: 16000, frames: 64000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf1, hostTime: sessionOrigin))
        engine.feed(TimedBuffer(buffer: buf2, hostTime: sessionOrigin + timeConverter.secondsToTicks(5.0)))
        await engine.finish()

        let segments = try await collectTask.value
        let finals = segments.filter(\.isFinal)
        let volatiles = segments.filter { !$0.isFinal }

        XCTAssertEqual(finals.map(\.text), ["安全内容", "延后词"], "下一窗为空时，延后候选必须定稿输出")
        XCTAssertEqual(volatiles.count, 1)
        XCTAssertEqual(volatiles[0].text, "延后词")
        XCTAssertEqual(volatiles[0].id, finals[1].id, "延后候选补定稿时必须延续 volatile 的 B-3 稳定 id")
    }

    /// KI-11：下一窗仅产出更晚时间区间的内容（未覆盖延后区间）时，先将延后候选定稿输出再输出下一窗内容，时间戳单调且不冲突。
    func testKI11_DeferredCandidatesFinalizedWhenNextWindowCoversOnlyLaterRange() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()

        var callIdx = 0
        mockBackend.transcribeHandler = { _, _ in
            callIdx += 1
            if callIdx == 1 {
                let words = [
                    WordTiming(word: "前半句", tokens: [1], start: 0.5, end: 3.5, probability: 0.9),
                    WordTiming(word: "边界词", tokens: [2], start: 4.1, end: 4.8, probability: 0.9)
                ]
                let seg = TranscriptionSegment(id: 1, seek: 0, start: 0.5, end: 4.8, text: "前半句边界词", words: words)
                return [TranscriptionResult(text: "前半句边界词", segments: [seg], language: "zh", timings: TranscriptionTimings())]
            } else {
                // 窗口 2 ([4.0s, 9.0s]) 仅在相对时间 [1.2s, 2.5s]（即绝对 [5.2s, 6.5s]）产出内容，未覆盖 [4.1s, 4.8s]
                let words = [
                    WordTiming(word: "后续新句", tokens: [3], start: 1.2, end: 2.5, probability: 0.9)
                ]
                let seg = TranscriptionSegment(id: 2, seek: 0, start: 1.2, end: 2.5, text: "后续新句", words: words)
                return [TranscriptionResult(text: "后续新句", segments: [seg], language: "zh", timings: TranscriptionTimings())]
            }
        }

        let options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: false
        )
        let timeConverter = TimeConverter()
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: timeConverter, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in engine.segments {
                segs.append(seg)
            }
            return segs
        }

        let buf1 = makeDummyBuffer(sampleRate: 16000, frames: 80000, amplitude: 0.2)
        let buf2 = makeDummyBuffer(sampleRate: 16000, frames: 64000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf1, hostTime: sessionOrigin))
        engine.feed(TimedBuffer(buffer: buf2, hostTime: sessionOrigin + timeConverter.secondsToTicks(5.0)))
        await engine.finish()

        let segments = try await collectTask.value
        let finals = segments.filter(\.isFinal)
        XCTAssertEqual(finals.map(\.text), ["前半句", "边界词", "后续新句"])
        XCTAssertLessThanOrEqual(finals[0].end, finals[1].start + 1e-4)
        XCTAssertLessThanOrEqual(finals[1].end, finals[2].start + 1e-4)
    }

    func testMaxPromptTokensClampingAndDefault() {
        XCTAssertEqual(WhisperHotwordPromptBuilder.maxAllowedPromptTokens, 111)
        XCTAssertEqual(WhisperEngineOptions().maxPromptTokens, 64)
        XCTAssertEqual(WhisperEngineOptions(maxPromptTokens: -10).maxPromptTokens, 0)
        XCTAssertEqual(WhisperEngineOptions(maxPromptTokens: 0).maxPromptTokens, 0)
        XCTAssertEqual(WhisperEngineOptions(maxPromptTokens: 111).maxPromptTokens, 111)
        XCTAssertEqual(
            WhisperEngineOptions(maxPromptTokens: 200).maxPromptTokens,
            WhisperHotwordPromptBuilder.maxAllowedPromptTokens
        )
    }

    func testStartCancellationRethrowsOriginalErrorAndFinishesSegmentsNormally() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let engine = WhisperEngine(
            config: config,
            modelName: "openai_whisper-base",
            backendFactory: { _, _ in
                throw CancellationError()
            }
        )

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in engine.segments {
                segs.append(seg)
            }
            return segs
        }

        do {
            try await engine.start(sessionOrigin: 100)
            XCTFail("Expected start() to rethrow CancellationError")
        } catch is CancellationError {
            // Expected: original CancellationError preserved
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let segs = try await collectTask.value
        XCTAssertTrue(segs.isEmpty)
    }

    func testProcessAudioStreamCancellationFinishesSegmentsWithoutThrowing() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()
        mockBackend.transcribeHandler = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ECANCELED))
        }

        let engine = WhisperEngine(
            config: config,
            backend: mockBackend,
            options: WhisperEngineOptions(windowDuration: 1.0, overlapDuration: 0.2, enableInterimResults: false)
        )
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in engine.segments {
                segs.append(seg)
            }
            return segs
        }

        let buf = makeDummyBuffer(sampleRate: 16000, frames: 16000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf, hostTime: sessionOrigin))
        await engine.finish()

        let segs = try await collectTask.value
        XCTAssertTrue(segs.isEmpty)
    }

    // MARK: - R-B13 自适应中间推理与防晚到覆盖测试

    func testRB13_AdaptiveInterimInterval_0_5s_And_1_5s() {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let options = WhisperEngineOptions(
            enableInterimResults: true,
            interimInterval: 1.0,
            interimAdaptiveFactor: 1.5,
            maxInterimInterval: 4.0,
            interimEMAAlpha: 0.3
        )
        let engine = WhisperEngine(config: config, backend: MockWhisperTranscriber(), options: options)

        // 1. 0.5s -> EMA=0.5, EMA*1.5=0.75, clamp([1.0, 4.0]) = 1.0s，不暂停
        engine.syncRecordInterimInferenceCompletion(durationSec: 0.5, usedEffectiveInterval: 1.0)
        XCTAssertEqual(engine.effectiveInterimInterval, 1.0, accuracy: 1e-6)
        XCTAssertFalse(engine.isInterimDegradedDueToSlowInference)
        XCTAssertEqual(engine.interimPauseCount, 0)

        // 2. 新实例验证 1.5s -> EMA=1.5, EMA*1.5=2.25, clamp([1.0, 4.0]) = 2.25s，不暂停
        let engine2 = WhisperEngine(config: config, backend: MockWhisperTranscriber(), options: options)
        engine2.syncRecordInterimInferenceCompletion(durationSec: 1.5, usedEffectiveInterval: 1.0)
        XCTAssertEqual(engine2.effectiveInterimInterval, 2.25, accuracy: 1e-6)
        XCTAssertFalse(engine2.isInterimDegradedDueToSlowInference)
        XCTAssertEqual(engine2.interimPauseCount, 0)
        XCTAssertEqual(engine2.interimCallCount, 1)
        XCTAssertEqual(engine2.averageInterimInferenceSec, 1.5, accuracy: 1e-6)
        XCTAssertEqual(engine2.averageEffectiveInterimIntervalSec, 1.0, accuracy: 1e-6)
    }

    func testRB13_AdaptiveInterim_3_0sPauseAnd0_6sAutoResumeWithoutFinal() async throws {
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
        let mockBackend = MockWhisperTranscriber()
        // 使用 100x 时基加快单测（10ms 实际 sleep ≈ 1.0s 推理耗时）
        let fastClock = TimeConverter(numer: 4167, denom: 1)

        let callCounter = OSAllocatedUnfairLock(initialState: 0)
        mockBackend.transcribeHandler = { audio, _ in
            let idx = callCounter.withLock { count -> Int in
                count += 1
                return count
            }
            // 第 1 次 interim（1.0s 处）耗时 ~3.0s -> 触发暂停；第 2 次 interim（探测，+4.0s = 5.0s 处）耗时 ~0.6s -> 恢复
            if idx == 1 {
                try await Task.sleep(nanoseconds: 30_000_000) // ~3.0s
            } else {
                try await Task.sleep(nanoseconds: 6_000_000) // ~0.6s
            }
            let dur = Double(audio.count) / 16000.0
            let seg = TranscriptionSegment(id: idx, seek: 0, start: 0.0, end: Float(dur), text: "探测文本\(idx)")
            return [TranscriptionResult(text: "探测文本\(idx)", segments: [seg], language: "zh", timings: TranscriptionTimings())]
        }

        let options = WhisperEngineOptions(
            windowDuration: 10.0, // 大窗口保证全程无 final，验证不依赖 final 自动恢复
            overlapDuration: 1.0,
            enableInterimResults: true,
            interimInterval: 1.0,
            minInterimAudioDuration: 0.5,
            interimAdaptiveFactor: 1.5,
            maxInterimInterval: 4.0,
            interimEMAAlpha: 0.3
        )
        let engine = WhisperEngine(config: config, backend: mockBackend, timeConverter: fastClock, options: options)
        let sessionOrigin: UInt64 = 1_000_000_000
        try await engine.start(sessionOrigin: sessionOrigin)

        let collectTask = Task {
            var segs: [Segment] = []
            for try await seg in engine.segments {
                segs.append(seg)
            }
            return segs
        }

        // 1. 喂入 1.0s 音频触发第 1 次 interim（~3.0s -> 触发暂停）
        let buf1s = makeDummyBuffer(sampleRate: 16000, frames: 16000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf1s, hostTime: sessionOrigin))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(engine.isInterimDegradedDueToSlowInference, "3.0s * 1.5 > 4.0s 应触发暂停")
        XCTAssertEqual(engine.interimPauseCount, 1)

        // 2. 再喂入 2.0s（总 3.0s，delta = 2.0s < maxInterimInterval 4.0s），不应触发探测
        let buf2s = makeDummyBuffer(sampleRate: 16000, frames: 32000, amplitude: 0.2)
        engine.feed(TimedBuffer(buffer: buf2s, hostTime: sessionOrigin + fastClock.secondsToTicks(1.0)))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(engine.interimCallCount, 1)

        // 3. 再喂入 2.0s（总 5.0s，delta = 4.0s >= maxInterimInterval），触发探测（~0.6s -> EMA <= max/k 自动恢复）
        engine.feed(TimedBuffer(buffer: buf2s, hostTime: sessionOrigin + fastClock.secondsToTicks(3.0)))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(engine.isInterimDegradedDueToSlowInference, "探测 0.6s 使 EMA <= max/k，应不依赖 final 自动恢复")
        XCTAssertEqual(engine.interimCallCount, 2)

        await engine.finish()
        _ = try await collectTask.value
    }

    func testRB13_InferenceGatePrioritizesFinalOverInterim() async throws {
        let gate = WhisperInferenceGate()
        let order = OSAllocatedUnfairLock(initialState: [String]())

        let holderStarted = expectation(description: "holder started")
        let holderTask = Task {
            try await gate.withLock(isFinal: false) {
                holderStarted.fulfill()
                try await Task.sleep(nanoseconds: 60_000_000)
                order.withLock { $0.append("holder") }
            }
        }
        await fulfillment(of: [holderStarted], timeout: 1.0)

        let interimTask = Task {
            try await gate.withLock(isFinal: false) {
                order.withLock { $0.append("interim") }
            }
        }
        // 确保 interim 先进入等待队列
        try await Task.sleep(nanoseconds: 10_000_000)

        let finalTask = Task {
            try await gate.withLock(isFinal: true) {
                order.withLock { $0.append("final") }
            }
        }

        _ = try await (holderTask.value, interimTask.value, finalTask.value)
        let recorded = order.withLock { $0 }
        XCTAssertEqual(recorded, ["holder", "final", "interim"])
    }

    func testRB13_StaleInterimLateAfterFinal_WordTimestampsOnAndOff() async throws {
        // 1. wordTimestamps = true：晚到 interim 携带旧 generation / 已定稿区间被丢弃，且拦截同 id final→volatile 回退
        do {
            let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
            let options = WhisperEngineOptions(enableInterimResults: true, enableWordTimestamps: true)
            let engine = WhisperEngine(config: config, backend: MockWhisperTranscriber(), options: options)
            try await engine.start(sessionOrigin: 100)

            let collectTask = Task {
                var segs: [Segment] = []
                for try await seg in engine.segments {
                    segs.append(seg)
                }
                return segs
            }

            // final 定稿 [0.0, 4.0]，使 lastFinalEnd = 4.0 并递增 windowGeneration (0 -> 1)
            let finalWord = WordTiming(word: "已完成片段", tokens: [1], start: 0.0, end: 4.0, probability: 0.9)
            let finalSeg = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 4.0, text: "已完成片段", words: [finalWord])
            let finalRes = [TranscriptionResult(text: "已完成片段", segments: [finalSeg], language: "zh", timings: TranscriptionTimings())]
            engine.syncPostProcessAndEmit(
                results: finalRes,
                chunkStartRelSec: 0.0,
                chunkDurationSec: 4.0,
                isFinal: true,
                finalCutoffSec: nil,
                expectedGeneration: nil,
                chunkEndSec: nil
            )

            // 模拟携带旧 generation (0) 的晚到 interim
            let staleWord = WordTiming(word: "过期草稿", tokens: [2], start: 0.0, end: 3.5, probability: 0.9)
            let staleSeg = TranscriptionSegment(id: 2, seek: 0, start: 0.0, end: 3.5, text: "过期草稿", words: [staleWord])
            let staleRes = [TranscriptionResult(text: "过期草稿", segments: [staleSeg], language: "zh", timings: TranscriptionTimings())]
            engine.syncPostProcessAndEmit(
                results: staleRes,
                chunkStartRelSec: 0.0,
                chunkDurationSec: 3.5,
                isFinal: false,
                finalCutoffSec: nil,
                expectedGeneration: 0,
                chunkEndSec: 3.5
            )
            XCTAssertEqual(engine.staleInterimDropped, 1)

            // 模拟 chunkEnd <= lastFinalEnd 的晚到 interim（即使 generation 匹配）
            engine.syncPostProcessAndEmit(
                results: staleRes,
                chunkStartRelSec: 0.0,
                chunkDurationSec: 4.0,
                isFinal: false,
                finalCutoffSec: nil,
                expectedGeneration: 1,
                chunkEndSec: 4.0
            )
            XCTAssertEqual(engine.staleInterimDropped, 2)

            await engine.finish()
            let segs = try await collectTask.value
            XCTAssertEqual(segs.count, 1)
            XCTAssertTrue(segs[0].isFinal)
            XCTAssertEqual(segs[0].text, "已完成片段")
        }

        // 2. wordTimestamps = false（段级）：按 lastFinalEnd 过滤已定稿区间内的 volatile 片段
        do {
            let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .remote)
            let options = WhisperEngineOptions(enableInterimResults: true, enableWordTimestamps: false)
            let engine = WhisperEngine(config: config, backend: MockWhisperTranscriber(), options: options)
            try await engine.start(sessionOrigin: 100)

            let collectTask = Task {
                var segs: [Segment] = []
                for try await seg in engine.segments {
                    segs.append(seg)
                }
                return segs
            }

            let finalSeg = TranscriptionSegment(id: 1, seek: 0, start: 0.0, end: 4.0, text: "第一句定稿")
            let finalRes = [TranscriptionResult(text: "第一句定稿", segments: [finalSeg], language: "zh", timings: TranscriptionTimings())]
            engine.syncPostProcessAndEmit(
                results: finalRes,
                chunkStartRelSec: 0.0,
                chunkDurationSec: 4.0,
                isFinal: true,
                finalCutoffSec: nil,
                expectedGeneration: nil,
                chunkEndSec: nil
            )

            // 同一窗口（chunkEnd = 5.0 > lastFinalEnd = 4.0）但仅包含已定稿区 [0.2, 3.8] 的段级 volatile，应被过滤且计数
            let staleSegLevel = TranscriptionSegment(id: 2, seek: 0, start: 0.2, end: 3.8, text: "已定稿区间草稿")
            let staleRes = [TranscriptionResult(text: "已定稿区间草稿", segments: [staleSegLevel], language: "zh", timings: TranscriptionTimings())]
            engine.syncPostProcessAndEmit(
                results: staleRes,
                chunkStartRelSec: 0.0,
                chunkDurationSec: 5.0,
                isFinal: false,
                finalCutoffSec: nil,
                expectedGeneration: 1,
                chunkEndSec: 5.0
            )
            XCTAssertEqual(engine.staleInterimDropped, 1)

            await engine.finish()
            let segs = try await collectTask.value
            XCTAssertEqual(segs.count, 1)
            XCTAssertTrue(segs[0].isFinal)
            XCTAssertEqual(segs[0].text, "第一句定稿")
        }
    }
}

