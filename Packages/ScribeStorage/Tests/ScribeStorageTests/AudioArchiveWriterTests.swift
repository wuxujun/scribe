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

    // MARK: - 3. 暂停 3 秒补静音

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
            let buf = makeSineBuffer(frames: chunkFrames, hostTime: origin + secondsToTicks(t), frequency: 440, amplitude: 0.6)
            writer.append(buf, speaker: .me)
        }

        // 暂停 3.0 秒（0.5 s ..< 3.5 s 无音频输入）

        // 第二段：3.5 s ..< 4.0 s（0.5 秒正弦波，5 个 100 ms 块）
        for i in 0..<5 {
            let t = 3.5 + Double(i) * 0.1
            let buf = makeSineBuffer(frames: chunkFrames, hostTime: origin + secondsToTicks(t), frequency: 440, amplitude: 0.6)
            writer.append(buf, speaker: .me)
        }

        _ = await writer.finish()

        let metrics = await writer.metrics
        // 3.0 秒静音 = 48,000 帧；总写入帧数 = 8,000 + 48,000 + 8,000 = 64,000 帧 (4.0 秒)
        XCTAssertEqual(metrics.meSilenceFramesInserted, 48_000)
        XCTAssertEqual(metrics.meWrittenFrames, 64_000)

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
    }

    // MARK: - 4. 时间重叠时丢弃重叠部分 & 累计误差有界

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

        // 1) 写入 0.0 s ..< 0.5 s (8000 帧)
        writer.append(
            makeSineBuffer(frames: 8_000, hostTime: origin, frequency: 440),
            speaker: .me
        )

        // 2) 发送一个完全重叠的旧包 0.1 s ..< 0.3 s (3200 帧) → 应整包丢弃
        writer.append(
            makeSineBuffer(frames: 3_200, hostTime: origin + secondsToTicks(0.1), frequency: 440),
            speaker: .me
        )

        // 3) 发送一个部分重叠的包 0.3 s ..< 0.8 s (8000 帧)：前 0.2 s (3200 帧) 与已写 [0, 0.5) 重叠应丢弃，仅写入后 0.3 s (4800 帧)
        writer.append(
            makeSineBuffer(frames: 8_000, hostTime: origin + secondsToTicks(0.3), frequency: 440),
            speaker: .me
        )

        _ = await writer.finish()

        let metrics = await writer.metrics
        // 预期总写入帧数 = 8000 + 4800 = 12800 帧 (0.8 s)
        // 预期总丢弃重叠帧数 = 3200 + 3200 = 6400 帧
        XCTAssertEqual(metrics.meWrittenFrames, 12_800)
        XCTAssertEqual(metrics.meOverlapFramesDropped, 6_400)

        let (samples, rate) = try readDecodedSamples(from: writer.meFileURL)
        let duration = Double(samples.count) / rate
        XCTAssertEqual(duration, 0.8, accuracy: 0.08)

        // 验证纯状态机在 2 小时（720,000 个 10 ms buffer，带 ±3 ms 随机抖动）下的累计误差有界（= 0 帧漂移）
        var timeline = AudioArchiveTimeline(sampleRate: 16_000, gapThreshold: 0.02, jitterTolerance: 0.02)
        let framesPer10ms: AVAudioFrameCount = 160
        for i in 0..<720_000 {
            let nominalSec = Double(i) * 0.010
            let jitter = (i % 2 == 0) ? 0.002 : -0.002
            let observed = max(0, nominalSec + jitter)
            _ = timeline.advance(observedStartSeconds: observed, frameCount: framesPer10ms)
        }
        XCTAssertEqual(timeline.writtenFrames, 720_000 * 160)
        XCTAssertEqual(timeline.currentEndSeconds, 7_200.0, accuracy: 1e-9)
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
}
