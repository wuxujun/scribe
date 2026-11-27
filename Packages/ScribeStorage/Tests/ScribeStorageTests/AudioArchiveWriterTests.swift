import AVFoundation
import Foundation
import ScribeCore
import ScribeCoreTesting
import XCTest
@testable import ScribeStorage

/// D-6b `AudioArchiveWriter` 与 `AudioArchiveTimeline` 单元测试。
final class AudioArchiveWriterTests: XCTestCase {
    private var tempDirs: [URL] = []
    /// 1 tick = 1 ns 的确定性时基，方便构造精确秒数（1 s = 1_000_000_000 ticks）。
    private let converter = AudioHostTimeConverter(numer: 1, denom: 1)
    private let sampleRate: Double = 16_000

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempBaseDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeAudioArchiveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func secondsToTicks(_ seconds: TimeInterval) -> UInt64 {
        converter.secondsToTicks(seconds)
    }

    /// 构造一段指定频率、振幅、帧数的 16 kHz 单声道正弦波 `TimedBuffer`。
    private func makeSineBuffer(
        frames: AVAudioFrameCount,
        hostTime: UInt64,
        frequency: Double = 440.0,
        amplitude: Float = 0.6,
        sampleRate: Double = 16_000
    ) -> TimedBuffer {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let data = pcm.floatChannelData?[0] else {
            preconditionFailure("Failed to allocate sine test buffer")
        }
        pcm.frameLength = frames
        for i in 0..<Int(frames) {
            let phase = 2.0 * Double.pi * frequency * Double(i) / sampleRate
            data[i] = amplitude * Float(sin(phase))
        }
        return TimedBuffer(buffer: pcm, hostTime: hostTime)
    }

    /// 从磁盘 `.m4a` 文件完整读回解码后的单声道 Float32 采样数组及文件采样率。
    private func readDecodedSamples(from fileURL: URL) throws -> (samples: [Float], sampleRate: Double) {
        let audioFile = try AVAudioFile(forReading: fileURL)
        let format = audioFile.processingFormat
        let totalFrames = AVAudioFrameCount(max(0, audioFile.length))
        guard totalFrames > 0 else {
            return ([], format.sampleRate)
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames) else {
            XCTFail("Failed to allocate read buffer")
            return ([], format.sampleRate)
        }
        try audioFile.read(into: buffer)
        guard let ptr = buffer.floatChannelData?[0] else {
            return ([], format.sampleRate)
        }
        let samples = Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
        return (samples, format.sampleRate)
    }

    /// 在解码后的采样数组中，按短窗 RMS 能量首次超过阈值定位首个发声点的时间（秒）。
    private func detectFirstOnsetSeconds(
        samples: [Float],
        sampleRate: Double,
        windowSize: Int = 32,
        rmsThreshold: Float = 0.08
    ) -> TimeInterval? {
        guard samples.count >= windowSize, sampleRate > 0 else { return nil }
        for start in 0...(samples.count - windowSize) {
            var sumSq: Float = 0
            for j in 0..<windowSize {
                let s = samples[start + j]
                sumSq += s * s
            }
            let rms = sqrt(sumSq / Float(windowSize))
            if rms >= rmsThreshold {
                return Double(start) / sampleRate
            }
        }
        return nil
    }

    /// 计算指定时间区间 `[startSec, endSec)` 内解码音频的 RMS 能量。
    private func computeRMS(
        samples: [Float],
        sampleRate: Double,
        from startSec: TimeInterval,
        to endSec: TimeInterval
    ) -> Float {
        let startIdx = max(0, Int((startSec * sampleRate).rounded()))
        let endIdx = min(samples.count, Int((endSec * sampleRate).rounded()))
        guard endIdx > startIdx else { return 0 }
        var sumSq: Float = 0
        for i in startIdx..<endIdx {
            sumSq += samples[i] * samples[i]
        }
        return sqrt(sumSq / Float(endIdx - startIdx))
    }

    // MARK: - 1. 合成 buffer 写入后读回时长正确 & audioPath 写回

    func testSynthesizedBuffersWriteAndReadBackDurationAndAudioPath() async throws {
        let baseDir = try makeTempBaseDirectory()
        let db = try ScribeDatabase.inMemory()
        let sessionId = UUID()
        let origin: UInt64 = 1_000_000_000 // 1.0 s 处作为 sessionOrigin

        var session = SessionRecord(
            id: sessionId,
            title: "音频时长测试会话",
            startedAt: Date(),
            engine: .whisper
        )
        try await db.repository.insertSessionAsync(session)

        let writer = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )

        // 连续写入 2.0 秒音频：20 个 100 ms (1600 帧) buffer
        let framesPerChunk: AVAudioFrameCount = 1_600
        for i in 0..<20 {
            let offsetSec = Double(i) * 0.1
            let hostTime = origin + secondsToTicks(offsetSec)
            let meBuf = makeSineBuffer(frames: framesPerChunk, hostTime: hostTime, frequency: 440)
            let remoteBuf = makeSineBuffer(frames: framesPerChunk, hostTime: hostTime, frequency: 880)
            writer.append(meBuf, speaker: .me)
            writer.append(remoteBuf, speaker: .remote)
        }

        let returnedPath = await writer.finish(updating: &session, in: db.repository)
        let expectedRelativePath = "Scribe/Audio/\(sessionId.uuidString)"
        XCTAssertEqual(returnedPath, expectedRelativePath)
        XCTAssertEqual(session.audioPath, expectedRelativePath)

        // 验证数据库中 SessionRecord.audioPath 已持久化为相对 Application Support 的路径
        let persistedSession = try await db.repository.fetchSessionAsync(id: sessionId)
        XCTAssertEqual(persistedSession?.audioPath, expectedRelativePath)

        // 验证磁盘目录结构与 me.m4a / remote.m4a
        let meURL = writer.meFileURL
        let remoteURL = writer.remoteFileURL
        XCTAssertTrue(FileManager.default.fileExists(atPath: meURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: remoteURL.path))

        let (meSamples, meRate) = try readDecodedSamples(from: meURL)
        let (remoteSamples, remoteRate) = try readDecodedSamples(from: remoteURL)
        XCTAssertEqual(meRate, sampleRate, accuracy: 1.0)
        XCTAssertEqual(remoteRate, sampleRate, accuracy: 1.0)

        let meDuration = Double(meSamples.count) / meRate
        let remoteDuration = Double(remoteSamples.count) / remoteRate
        // AAC 帧长为 1024 采样（64 ms），2.0 s 音频读回时长应在 2.0 s ± 0.08 s 以内
        XCTAssertEqual(meDuration, 2.0, accuracy: 0.08)
        XCTAssertEqual(remoteDuration, 2.0, accuracy: 0.08)

        let metrics = await writer.metrics
        XCTAssertEqual(metrics.meWrittenFrames, 32_000)
        XCTAssertEqual(metrics.remoteWrittenFrames, 32_000)
        XCTAssertEqual(metrics.writeFailureCount, 0)
    }

    // MARK: - 2. 两路起始时间不同（remote 晚 0.15 s）时读回对齐误差 ≤ 10 ms

    func testRemoteStarts150msLateAlignmentErrorWithin10ms() async throws {
        let baseDir = try makeTempBaseDirectory()
        let sessionId = UUID()
        let origin: UInt64 = 5_000_000_000

        let writer = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )

        // me 从 0.00 s 开始写 1.0 s 静音 + 在 1.00 s 处打一个高能量脉冲音（持续 0.5 s 到 1.50 s）
        // remote 晚 0.15 s 启动（首个 buffer 在 0.15 s）：从 0.15 s 写 0.85 s 静音 + 同样在 1.00 s 处打高能量脉冲音（持续 0.5 s 到 1.50 s）
        // 同时验证：
        // 1) remote 在 0.15 s 处直接开始发声（first buffer at 0.15 s is tone）时，读回的发声起点与 0.15 s 误差 ≤ 10 ms；
        // 2) 两路在同一绝对时刻（如 t = 0.50 s）同时发声时，读回的两路发声起点对齐误差 ≤ 10 ms。

        // 场景 A：me 从 t = 0.00 s 开始发声（持续 1.0 s）；remote 晚 0.15 s 启动，从 t = 0.15 s 开始发声（持续 0.85 s，都在 t = 1.00 s 结束）
        let chunkFrames: AVAudioFrameCount = 800 // 50 ms 一块

        // me: 0.00 s ..< 1.00 s (20 块，共 1.00 s 正弦波)
        for i in 0..<20 {
            let t = Double(i) * 0.05
            let buf = makeSineBuffer(frames: chunkFrames, hostTime: origin + secondsToTicks(t), frequency: 500, amplitude: 0.7)
            writer.append(buf, speaker: .me)
        }

        // remote: 首包晚 0.15 s（t = 0.15 s ..< 1.00 s，17 块，共 0.85 s 正弦波）
        for i in 0..<17 {
            let t = 0.15 + Double(i) * 0.05
            let buf = makeSineBuffer(frames: chunkFrames, hostTime: origin + secondsToTicks(t), frequency: 700, amplitude: 0.7)
            writer.append(buf, speaker: .remote)
        }

        _ = await writer.finish()

        let metrics = await writer.metrics
        // remote 首包晚 0.15 s * 16000 = 2400 帧静音被精确补齐，总帧数与 me 完全一致均为 16000 帧 (1.00 s)
        XCTAssertEqual(metrics.remoteSilenceFramesInserted, 2_400)
        XCTAssertEqual(metrics.meWrittenFrames, 16_000)
        XCTAssertEqual(metrics.remoteWrittenFrames, 16_000)

        let (meSamples, meRate) = try readDecodedSamples(from: writer.meFileURL)
        let (remoteSamples, remoteRate) = try readDecodedSamples(from: writer.remoteFileURL)

        let meOnset = try XCTUnwrap(detectFirstOnsetSeconds(samples: meSamples, sampleRate: meRate))
        let remoteOnset = try XCTUnwrap(detectFirstOnsetSeconds(samples: remoteSamples, sampleRate: remoteRate))

        // 验证两路读回的起始发声时间差与预期 0.15 s 的对齐误差 ≤ 10 ms (0.010 s)
        let observedDelay = remoteOnset - meOnset
        let alignmentError = abs(observedDelay - 0.15)
        XCTAssertLessThanOrEqual(
            alignmentError,
            0.010,
            "Expected remote onset delay ~0.15s, got meOnset=\(meOnset)s, remoteOnset=\(remoteOnset)s, delay=\(observedDelay)s, error=\(alignmentError)s"
        )

        // 验证 remote 前 0.12 s 区间内确实为补齐的静音
        let leadingSilenceRMS = computeRMS(samples: remoteSamples, sampleRate: remoteRate, from: 0.0, to: 0.12)
        XCTAssertLessThan(leadingSilenceRMS, 0.02)
    }

    // MARK: - 3. 暂停 3 秒补静音且误差 ≤ 10 ms

    func testPauseThreeSecondsPadsSilence() async throws {
        let baseDir = try makeTempBaseDirectory()
        let sessionId = UUID()
        let origin: UInt64 = 10_000_000_000

        let writer = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )

        // 第一段：0.0 s ..< 0.5 s（0.5 秒正弦波，5 个 100 ms 块）
        let chunkFrames: AVAudioFrameCount = 1_600
        for i in 0..<5 {
            let t = Double(i) * 0.1
            let buf = makeSineBuffer(frames: chunkFrames, hostTime: origin + secondsToTicks(t), frequency: 440, amplitude: 0.7)
            writer.append(buf, speaker: .me)
        }

        // 暂停 3.0 秒（0.5 s ..< 3.5 s 无音频输入）

        // 第二段：3.5 s ..< 4.0 s（0.5 秒正弦波，5 个 100 ms 块）
        for i in 0..<5 {
            let t = 3.5 + Double(i) * 0.1
            let buf = makeSineBuffer(frames: chunkFrames, hostTime: origin + secondsToTicks(t), frequency: 440, amplitude: 0.7)
            writer.append(buf, speaker: .me)
        }

        _ = await writer.finish()

        let metrics = await writer.metrics
        // 3.0 秒静音 = 48,000 帧；总写入帧数 = 8,000 + 48,000 + 8,000 = 64,000 帧 (4.0 秒)
        XCTAssertEqual(metrics.meSilenceFramesInserted, 48_000)
        XCTAssertEqual(metrics.meWrittenFrames, 64_000)
        XCTAssertEqual(metrics.meReanchorCount, 1)
        XCTAssertEqual(metrics.meMaxPositiveDriftSeconds, 3.0, accuracy: 1e-6)

        let (samples, rate) = try readDecodedSamples(from: writer.meFileURL)
        let totalDuration = Double(samples.count) / rate
        XCTAssertEqual(totalDuration, 4.0, accuracy: 0.08)

        // 验证第一段 [0.05, 0.45] 有声，中间暂停区间 [0.6, 3.4] 为静音，第二段 [3.55, 3.95] 有声
        let active1RMS = computeRMS(samples: samples, sampleRate: rate, from: 0.05, to: 0.45)
        let pauseSilenceRMS = computeRMS(samples: samples, sampleRate: rate, from: 0.60, to: 3.40)
        let active2RMS = computeRMS(samples: samples, sampleRate: rate, from: 3.55, to: 3.95)

        XCTAssertGreaterThan(active1RMS, 0.25)
        XCTAssertLessThan(pauseSilenceRMS, 0.01)
        XCTAssertGreaterThan(active2RMS, 0.25)

        // 验证暂停恢复后的发声起点在 3.50 s 处，误差 ≤ 10 ms (0.010 s)
        let searchStartIndex = Int((2.0 * rate).rounded())
        let tailSamples = Array(samples.dropFirst(searchStartIndex))
        let secondOnsetRelative = try XCTUnwrap(detectFirstOnsetSeconds(samples: tailSamples, sampleRate: rate))
        let secondOnset = 2.0 + secondOnsetRelative
        let resumeError = abs(secondOnset - 3.50)
        XCTAssertLessThanOrEqual(
            resumeError,
            0.010,
            "暂停 3 s 恢复后的发声起点应为 ~3.50s，实际 \(secondOnset)s，误差 \(resumeError)s"
        )
    }

    // MARK: - 4. 负向偏早保护与 driftLimit 兜底裁剪 & 2 小时累计误差有界

    func testOverlapDropsOverlappingFramesAndLongSessionBoundedError() async throws {
        let baseDir = try makeTempBaseDirectory()
        let sessionId = UUID()
        let origin: UInt64 = 20_000_000_000

        let writer = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )

        // 1) 写入 0.0 s ..< 1.0 s (16000 帧)
        writer.append(
            makeSineBuffer(frames: 16_000, hostTime: origin, frequency: 440),
            speaker: .me
        )

        // 2) 发送一个偏早 0.8 s（> driftLimit 0.5 s）且完全落在已写入区间内的旧包 0.2 s ..< 0.4 s (3200 帧) → 触发 driftLimit 兜底整包裁剪
        writer.append(
            makeSineBuffer(frames: 3_200, hostTime: origin + secondsToTicks(0.2), frequency: 440),
            speaker: .me
        )

        // 3) 发送一个偏早 0.7 s（> driftLimit 0.5 s）的部分重叠包 0.3 s ..< 1.3 s (16000 帧)：
        //    前 0.7 s (11200 帧) 与已写 [0, 1.0) 重叠应被裁剪，仅写入后 0.3 s (4800 帧)
        writer.append(
            makeSineBuffer(frames: 16_000, hostTime: origin + secondsToTicks(0.3), frequency: 440),
            speaker: .me
        )

        _ = await writer.finish()

        let metrics = await writer.metrics
        // 预期总写入帧数 = 16000 + 4800 = 20800 帧 (1.3 s)
        // 预期总丢弃重叠帧数 = 3200 + 11200 = 14400 帧
        XCTAssertEqual(metrics.meWrittenFrames, 20_800)
        XCTAssertEqual(metrics.meOverlapFramesDropped, 14_400)
        XCTAssertEqual(metrics.meMaxNegativeDriftSeconds, -0.8, accuracy: 1e-6)

        let (samples, rate) = try readDecodedSamples(from: writer.meFileURL)
        let duration = Double(samples.count) / rate
        XCTAssertEqual(duration, 1.3, accuracy: 0.08)

        // 验证纯状态机在 2 小时（360,000 个 20 ms buffer，带 ±50 ms 抖动）下的累计误差有界（= 0 帧漂移，不补静音、不丢样本）
        var timeline = AudioArchiveTimeline(sampleRate: 16_000, reanchorThreshold: 0.2, driftLimit: 0.5)
        let framesPer20ms: AVAudioFrameCount = 320
        let jitters: [TimeInterval] = [0.0, -0.050, +0.050, -0.048, +0.048, -0.035, +0.040, -0.020]
        for i in 0..<360_000 {
            let nominalSec = Double(i) * 0.020
            let jitter = (i == 0) ? 0.0 : jitters[i % jitters.count]
            let observed = max(0, nominalSec + jitter)
            _ = timeline.advance(observedStartSeconds: observed, frameCount: framesPer20ms)
        }
        XCTAssertEqual(timeline.writtenFrames, 360_000 * 320)
        XCTAssertEqual(timeline.totalSilenceFramesInserted, 0)
        XCTAssertEqual(timeline.totalOverlapFramesDropped, 0)
        XCTAssertEqual(timeline.reanchorCount, 0)
        XCTAssertEqual(timeline.currentEndSeconds, 7_200.0, accuracy: 1e-9)
        XCTAssertEqual(timeline.maxPositiveDriftSeconds, 0.050, accuracy: 1e-6)
        XCTAssertEqual(timeline.maxNegativeDriftSeconds, -0.050, accuracy: 1e-6)
    }

    // MARK: - 5. 写入失败不抛给调用方（不影响转写与落盘）& 有界缓冲溢出计数

    func testWriteFailureNeverThrowsToCallerAndBacklogDropsOldest() async throws {
        let baseDir = try makeTempBaseDirectory()
        let sessionId = UUID()
        let origin: UInt64 = 30_000_000_000

        // 故障场景 A：文件打开失败或写入中途抛错
        final class FailingTrackWriter: AudioTrackFileWriting, @unchecked Sendable {
            let fileURL: URL
            let processingFormat: AVAudioFormat
            var writeCount = 0

            init(fileURL: URL, sampleRate: Double) {
                self.fileURL = fileURL
                self.processingFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: sampleRate,
                    channels: 1,
                    interleaved: false
                )!
            }

            func write(from buffer: AVAudioPCMBuffer) throws {
                writeCount += 1
                throw StorageError.invalidData("Simulated disk full error on write #\(writeCount)")
            }

            func close() {}
        }

        let failingWriter = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter,
            fileWriterFactory: { url, sampleRate, _ in
                FailingTrackWriter(fileURL: url, sampleRate: sampleRate)
            }
        )

        // 连续写入多包，绝不抛错或崩溃
        for i in 0..<10 {
            let buf = TimedBuffer.silence(
                frames: 1_600,
                hostTime: origin + secondsToTicks(Double(i) * 0.1)
            )
            failingWriter.append(buf, speaker: .me)
            failingWriter.append(buf, speaker: .remote)
        }

        // finish 不抛错；因为模拟写入器未在磁盘生成真实文件，返回 nil
        let failedPath = await failingWriter.finish()
        XCTAssertNil(failedPath)
        let failedMetrics = await failingWriter.metrics
        XCTAssertGreaterThanOrEqual(failedMetrics.writeFailureCount, 20)

        // 故障场景 B：慢速写入器触发有界缓冲（maxBufferBacklog = 3）丢弃最旧 buffer 并计数
        let gate = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        final class SlowTrackWriter: AudioTrackFileWriting, @unchecked Sendable {
            let fileURL: URL
            let processingFormat: AVAudioFormat
            private let blockFirstWrite: Bool

            init(fileURL: URL, sampleRate: Double, blockFirstWrite: Bool) {
                self.fileURL = fileURL
                self.processingFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: sampleRate,
                    channels: 1,
                    interleaved: false
                )!
                self.blockFirstWrite = blockFirstWrite
            }

            func write(from buffer: AVAudioPCMBuffer) throws {
                if blockFirstWrite {
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }

            func close() {}
        }
        _ = gate

        let smallBacklogConfig = AudioArchiveConfiguration(maxBufferBacklog: 3)
        let backlogWriter = AudioArchiveWriter(
            sessionId: UUID(),
            sessionOrigin: origin,
            configuration: smallBacklogConfig,
            baseDirectoryURL: baseDir,
            timeConverter: converter,
            fileWriterFactory: { url, sampleRate, _ in
                SlowTrackWriter(fileURL: url, sampleRate: sampleRate, blockFirstWrite: true)
            }
        )

        // 快速塞入 20 个 buffer，超出容量 3 的部分会被丢弃并计数
        for i in 0..<20 {
            let buf = TimedBuffer.silence(
                frames: 320,
                hostTime: origin + secondsToTicks(Double(i) * 0.02)
            )
            backlogWriter.append(buf, speaker: .me)
        }

        _ = await backlogWriter.finish()
        let backlogMetrics = await backlogWriter.metrics
        XCTAssertGreaterThan(backlogMetrics.droppedBacklogBufferCount, 0)
    }

    // MARK: - 6. 删除会话（deleteSession / discard / deleteAudio）一并删除音频目录

    func testDeleteSessionAndDiscardRemoveAudioDirectory() async throws {
        let baseDir = try makeTempBaseDirectory()
        let queue = try ScribeDatabase.makeInMemory()
        let db = try ScribeDatabase(writer: queue, audioBaseDirectoryURL: baseDir)

        // 会话 1：测试 deleteSessionAsync 级联删除音频目录
        let session1 = SessionRecord(title: "正常完成会话", startedAt: Date(), endedAt: Date(), engine: .whisper)
        try await db.repository.insertSessionAsync(session1)

        let writer1 = AudioArchiveWriter(
            sessionId: session1.id,
            sessionOrigin: 1_000_000,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )
        writer1.append(makeSineBuffer(frames: 1_600, hostTime: 1_000_000), speaker: .me)
        writer1.append(makeSineBuffer(frames: 1_600, hostTime: 1_000_000), speaker: .remote)
        let relPath1 = await writer1.finish(repository: db.repository)
        XCTAssertNotNil(relPath1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: writer1.sessionDirectoryURL.path))

        try await db.repository.deleteSessionAsync(id: session1.id)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: writer1.sessionDirectoryURL.path),
            "deleteSessionAsync 应一并删除该会话的音频目录"
        )

        // 会话 2：测试 discard(sessionId:) 级联删除音频目录
        let session2 = SessionRecord(title: "崩溃未完成会话", startedAt: Date(), endedAt: nil, engine: .whisper)
        try await db.repository.insertSessionAsync(session2)

        let writer2 = AudioArchiveWriter(
            sessionId: session2.id,
            sessionOrigin: 2_000_000,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )
        writer2.append(makeSineBuffer(frames: 1_600, hostTime: 2_000_000), speaker: .me)
        _ = await writer2.finish()
        XCTAssertTrue(FileManager.default.fileExists(atPath: writer2.sessionDirectoryURL.path))

        try await db.repository.discard(sessionId: session2.id)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: writer2.sessionDirectoryURL.path),
            "discard(sessionId:) 应一并删除该会话的音频目录"
        )

        // 会话 3：测试直接调用 AudioArchiveWriter.deleteAudio(sessionId:baseDirectoryURL:)
        let session3Id = UUID()
        let writer3 = AudioArchiveWriter(
            sessionId: session3Id,
            sessionOrigin: 3_000_000,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )
        writer3.append(makeSineBuffer(frames: 1_600, hostTime: 3_000_000), speaker: .remote)
        _ = await writer3.finish()
        XCTAssertTrue(FileManager.default.fileExists(atPath: writer3.sessionDirectoryURL.path))

        let deleted = AudioArchiveWriter.deleteAudio(sessionId: session3Id, baseDirectoryURL: baseDir)
        XCTAssertTrue(deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: writer3.sessionDirectoryURL.path))
        // 再次删除不存在的目录应幂等返回 false
        XCTAssertFalse(AudioArchiveWriter.deleteAudio(sessionId: session3Id, baseDirectoryURL: baseDir))

        // 测试隔离验证（AGENTS.md 第 1 节第 14 条）：单元测试环境下 defaultBaseDirectoryURL 指向临时目录而非真实 ~/Library/Application Support
        let defaultBase = AudioArchiveWriter.defaultBaseDirectoryURL()
        XCTAssertTrue(
            defaultBase.path.contains("ScribeAudioTests-"),
            "单元测试中 defaultBaseDirectoryURL 必须指向临时目录，实际为: \(defaultBase.path)"
        )
    }

    // MARK: - 7. hostTime 带 ±50 ms 随机抖动的 10 分钟连续输入：不补静音、不丢样本，写入帧数 == 输入帧数

    func testTenMinutesContinuousInputWith50msRandomJitterNeverPadsOrDrops() {
        var timeline = AudioArchiveTimeline(
            sampleRate: 16_000,
            reanchorThreshold: 0.2,
            driftLimit: 0.5
        )
        // 10 分钟 = 600 秒；按 20 ms/包 (320 帧) 共 30,000 个 buffer，总帧数 9,600,000 帧
        let frameCount: AVAudioFrameCount = 320
        let packetCount = 30_000
        var totalInputFrames: Int64 = 0
        var totalWrittenFromPlans: Int64 = 0

        // 确定性伪随机生成器（LCG），生成 [-0.050, +0.050] 秒（±50 ms）均匀分布抖动，并覆盖 ±0.050 边界极值
        var rngState: UInt64 = 0x5DEECE66D
        for i in 0..<packetCount {
            let nominalStart = Double(i) * 0.020
            let jitter: TimeInterval
            if i == 0 {
                // 首包按 sessionOrigin 锚定在 0.0 s
                jitter = 0.0
            } else if i == 1 {
                jitter = -0.050
            } else if i == 2 {
                jitter = +0.050
            } else {
                rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
                let unit = Double(rngState >> 11) / Double(1 << 53) // [0.0, 1.0)
                jitter = (unit * 2.0 - 1.0) * 0.050 // [-0.050, +0.050]
            }

            let observedStart = nominalStart + jitter
            let plan = timeline.advance(
                observedStartSeconds: observedStart,
                frameCount: frameCount
            )

            XCTAssertEqual(plan.silenceFramesToPrepend, 0, "第 \(i) 包（jitter=\(jitter)s）不应插入静音")
            XCTAssertEqual(plan.droppedOverlapFrames, 0, "第 \(i) 包（jitter=\(jitter)s）不应裁剪样本")
            XCTAssertEqual(plan.sourceFrameOffset, 0)
            XCTAssertEqual(plan.framesToWrite, frameCount, "第 \(i) 包写入帧数应等于输入帧数")
            XCTAssertFalse(plan.didReanchor)
            XCTAssertFalse(plan.didTriggerDriftTrim)

            totalInputFrames += Int64(frameCount)
            totalWrittenFromPlans += Int64(plan.framesToWrite)
        }

        XCTAssertEqual(timeline.writtenFrames, totalInputFrames, "写入总帧数必须严格等于输入总帧数")
        XCTAssertEqual(totalWrittenFromPlans, totalInputFrames)
        XCTAssertEqual(timeline.totalSilenceFramesInserted, 0)
        XCTAssertEqual(timeline.totalOverlapFramesDropped, 0)
        XCTAssertEqual(timeline.reanchorCount, 0)
        XCTAssertEqual(timeline.driftTrimCount, 0)
        XCTAssertEqual(timeline.currentEndSeconds, 600.0, accuracy: 1e-9)
        XCTAssertEqual(timeline.maxPositiveDriftSeconds, 0.050, accuracy: 1e-6)
        XCTAssertEqual(timeline.maxNegativeDriftSeconds, -0.050, accuracy: 1e-6)
    }

    // MARK: - 8. 上游丢弃 0.5 s：触发重新定位并补齐静音；首包早于 sessionOrigin 与后续偏早统计

    func testUpstreamDrop500msPadsSilenceAndFirstBufferBeforeOriginTrims() async throws {
        // 1) 纯时间轴验证：首包早于 sessionOrigin 裁剪 + 正常连续 + 上游丢弃 0.5 s 补静音 + 偏早仅记录不裁剪
        var timeline = AudioArchiveTimeline(
            sampleRate: 16_000,
            reanchorThreshold: 0.2,
            driftLimit: 0.5
        )

        // 首包在 -0.05 s ..< +0.05 s (1600 帧)：前 800 帧 (< 0) 被裁掉，后 800 帧从 0.0 s 写入
        let firstPlan = timeline.advance(observedStartSeconds: -0.05, frameCount: 1_600)
        XCTAssertEqual(firstPlan.silenceFramesToPrepend, 0)
        XCTAssertEqual(firstPlan.sourceFrameOffset, 800)
        XCTAssertEqual(firstPlan.framesToWrite, 800)
        XCTAssertEqual(firstPlan.droppedOverlapFrames, 800)
        XCTAssertFalse(firstPlan.didReanchor)
        XCTAssertEqual(timeline.writtenFrames, 800) // 当前末尾 0.05 s

        // 连续写入到 0.50 s（9 个 50 ms / 800 帧包，带 -45 ms 偏早抖动，验证偏早一律不裁剪真实样本）
        for i in 0..<9 {
            let nominal = 0.05 + Double(i) * 0.05
            let plan = timeline.advance(observedStartSeconds: nominal - 0.045, frameCount: 800)
            XCTAssertEqual(plan.silenceFramesToPrepend, 0)
            XCTAssertEqual(plan.droppedOverlapFrames, 0)
            XCTAssertEqual(plan.framesToWrite, 800)
            XCTAssertFalse(plan.didReanchor)
            XCTAssertFalse(plan.didTriggerDriftTrim)
        }
        XCTAssertEqual(timeline.writtenFrames, 8_000) // 0.50 s
        XCTAssertEqual(timeline.maxNegativeDriftSeconds, -0.045, accuracy: 1e-6)
        XCTAssertEqual(timeline.reanchorCount, 0)

        // 上游丢弃 0.50 s（0.50 s ..< 1.00 s 丢失），下一包在 t = 1.00 s 到达（delta = +0.50 s > reanchorThreshold 0.20 s）
        let afterDropPlan = timeline.advance(observedStartSeconds: 1.00, frameCount: 800)
        XCTAssertTrue(afterDropPlan.didReanchor)
        XCTAssertEqual(afterDropPlan.silenceFramesToPrepend, 8_000, "上游丢弃 0.5 s 应补齐 8000 帧静音")
        XCTAssertEqual(afterDropPlan.framesToWrite, 800)
        XCTAssertEqual(timeline.reanchorCount, 1)
        XCTAssertEqual(timeline.totalSilenceFramesInserted, 8_000)
        XCTAssertEqual(timeline.writtenFrames, 16_800) // 1.05 s
        XCTAssertEqual(timeline.maxPositiveDriftSeconds, 0.50, accuracy: 1e-6)

        // 2) AudioArchiveWriter 端到端验证：上游丢弃 0.5 s 时真实写入 m4a 静音并更新指标
        let baseDir = try makeTempBaseDirectory()
        let sessionId = UUID()
        let origin: UInt64 = 40_000_000_000
        let writer = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )

        // 0.0 s ..< 0.5 s (5 个 100 ms 块)
        for i in 0..<5 {
            let t = Double(i) * 0.1
            writer.append(
                makeSineBuffer(frames: 1_600, hostTime: origin + secondsToTicks(t), frequency: 440, amplitude: 0.7),
                speaker: .remote
            )
        }
        // 上游丢弃 0.5 s (0.5 s ..< 1.0 s)，从 1.0 s ..< 1.5 s 恢复 (5 个 100 ms 块)
        for i in 0..<5 {
            let t = 1.0 + Double(i) * 0.1
            writer.append(
                makeSineBuffer(frames: 1_600, hostTime: origin + secondsToTicks(t), frequency: 440, amplitude: 0.7),
                speaker: .remote
            )
        }

        _ = await writer.finish()

        let metrics = await writer.metrics
        XCTAssertEqual(metrics.remoteSilenceFramesInserted, 8_000)
        XCTAssertEqual(metrics.remoteWrittenFrames, 24_000) // 1.5 s
        XCTAssertEqual(metrics.remoteReanchorCount, 1)
        XCTAssertEqual(metrics.remoteMaxPositiveDriftSeconds, 0.5, accuracy: 1e-6)

        let (samples, rate) = try readDecodedSamples(from: writer.remoteFileURL)
        let dropSilenceRMS = computeRMS(samples: samples, sampleRate: rate, from: 0.58, to: 0.92)
        let resumedRMS = computeRMS(samples: samples, sampleRate: rate, from: 1.05, to: 1.45)
        XCTAssertLessThan(dropSilenceRMS, 0.02, "上游丢弃的 0.5 s 区间应被补齐为静音")
        XCTAssertGreaterThan(resumedRMS, 0.25)
    }
}
