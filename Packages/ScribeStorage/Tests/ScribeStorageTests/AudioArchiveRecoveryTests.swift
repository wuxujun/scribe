import AVFoundation
import Foundation
import ScribeCore
import XCTest
@testable import ScribeStorage

/// 崩溃安全音频归档（CAF 录制 + finish 转码 + AudioArchiveRecovery 恢复）单元测试。
final class AudioArchiveRecoveryTests: XCTestCase {
    private var tempDirs: [URL] = []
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
            .appendingPathComponent("ScribeAudioRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeSineBuffer(
        frames: AVAudioFrameCount,
        hostTime: UInt64,
        frequency: Double = 440.0,
        amplitude: Float = 0.5
    ) -> TimedBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        pcm.frameLength = frames
        let data = pcm.floatChannelData![0]
        for i in 0..<Int(frames) {
            data[i] = amplitude * Float(sin(2.0 * Double.pi * frequency * Double(i) / sampleRate))
        }
        return TimedBuffer(buffer: pcm, hostTime: hostTime)
    }

    private func readDurationSeconds(of fileURL: URL) throws -> TimeInterval {
        let file = try AVAudioFile(forReading: fileURL)
        return Double(file.length) / file.fileFormat.sampleRate
    }

    // MARK: - 1. 正常 finish 只留 m4a 且时长正确

    func testNormalFinishRemovesCAFAndLeavesValidM4A() async throws {
        let baseDir = try makeTempBaseDirectory()
        let sessionId = UUID()
        let origin: UInt64 = 1_000_000_000

        let writer = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )

        // 写入 2.0 秒音频（20 * 100ms）
        for i in 0..<20 {
            let hostTime = origin + converter.secondsToTicks(Double(i) * 0.1)
            writer.append(makeSineBuffer(frames: 1_600, hostTime: hostTime, frequency: 440), speaker: .me)
            writer.append(makeSineBuffer(frames: 1_600, hostTime: hostTime, frequency: 660), speaker: .remote)
        }

        let relPath = await writer.finish()
        XCTAssertEqual(relPath, AudioArchiveWriter.relativeAudioPath(for: sessionId))

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: writer.meFileURL.path))
        XCTAssertTrue(fm.fileExists(atPath: writer.remoteFileURL.path))
        XCTAssertFalse(fm.fileExists(atPath: writer.meStagingFileURL.path), "正常 finish 后应删除 me.caf")
        XCTAssertFalse(fm.fileExists(atPath: writer.remoteStagingFileURL.path), "正常 finish 后应删除 remote.caf")

        XCTAssertEqual(try readDurationSeconds(of: writer.meFileURL), 2.0, accuracy: 0.08)
        XCTAssertEqual(try readDurationSeconds(of: writer.remoteFileURL), 2.0, accuracy: 0.08)
    }

    // MARK: - 2. 模拟强杀（不调 finish 直接丢弃 writer）后 recoverIfNeeded 恢复可打开的 m4a

    func testHardKillDropWriterRecoverIfNeededProducesPlayableM4A() async throws {
        let baseDir = try makeTempBaseDirectory()
        let sessionId = UUID()
        let origin: UInt64 = 2_000_000_000
        let sessionDir = AudioArchiveWriter.sessionDirectoryURL(for: sessionId, baseDirectoryURL: baseDir)

        var writer: AudioArchiveWriter? = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )

        // 写入 2.5 秒音频（25 * 100ms）
        for i in 0..<25 {
            let hostTime = origin + converter.secondsToTicks(Double(i) * 0.1)
            writer?.append(makeSineBuffer(frames: 1_600, hostTime: hostTime, frequency: 440), speaker: .me)
            writer?.append(makeSineBuffer(frames: 1_600, hostTime: hostTime, frequency: 880), speaker: .remote)
        }

        // 等待后台异步任务将缓冲写入 CAF，然后不调 finish() 直接丢弃 writer 模拟强杀
        try await Task.sleep(nanoseconds: 250_000_000)
        writer = nil
        try await Task.sleep(nanoseconds: 100_000_000)

        let fm = FileManager.default
        let meCAF = sessionDir.appendingPathComponent("me.caf")
        let remoteCAF = sessionDir.appendingPathComponent("remote.caf")
        let meM4A = sessionDir.appendingPathComponent("me.m4a")
        let remoteM4A = sessionDir.appendingPathComponent("remote.m4a")

        XCTAssertTrue(fm.fileExists(atPath: meCAF.path))
        XCTAssertTrue(fm.fileExists(atPath: remoteCAF.path))
        XCTAssertFalse(fm.fileExists(atPath: meM4A.path))
        XCTAssertFalse(fm.fileExists(atPath: remoteM4A.path))

        let result = try await AudioArchiveRecovery.recoverIfNeeded(sessionDirectory: sessionDir)
        XCTAssertEqual(result.meStatus, .recoveredFromCAF)
        XCTAssertEqual(result.remoteStatus, .recoveredFromCAF)
        XCTAssertTrue(result.hasPlayableAudio)
        XCTAssertTrue(result.didRecoverAnyTrack)

        XCTAssertTrue(fm.fileExists(atPath: meM4A.path))
        XCTAssertTrue(fm.fileExists(atPath: remoteM4A.path))
        XCTAssertFalse(fm.fileExists(atPath: meCAF.path))
        XCTAssertFalse(fm.fileExists(atPath: remoteCAF.path))

        XCTAssertEqual(try readDurationSeconds(of: meM4A), 2.5, accuracy: 0.2)
        XCTAssertEqual(try readDurationSeconds(of: remoteM4A), 2.5, accuracy: 0.2)
    }

    // MARK: - 3. 模拟 kill -9 导致 CAF data chunk size = -1 时修复头并恢复

    func testUnclosedCAFWithNegativeOneChunkSizeIsRepairedAndRecovered() async throws {
        let baseDir = try makeTempBaseDirectory()
        let sessionDir = baseDir.appendingPathComponent("UnclosedCAF", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        let meCAF = sessionDir.appendingPathComponent("me.caf")
        let meM4A = sessionDir.appendingPathComponent("me.m4a")

        // 先用 AVAudioTrackFileWriter 写入 2.0 秒音频并保持未关闭状态，拷贝出未关闭快照，或将 data chunk size 置为 -1
        let writer = try AVAudioTrackFileWriter(fileURL: meCAF, sampleRate: sampleRate, bitRate: 32_000)
        for _ in 0..<20 {
            let tb = makeSineBuffer(frames: 1_600, hostTime: 0)
            try writer.write(from: tb.buffer)
        }
        writer.close()

        // 显式将 CAF 中 'data' chunk 的 mChunkSize 篡改为 -1（模拟 kill -9 时流式头未回填）
        try setCAFDataChunkSizeToUnknown(at: meCAF)

        let result = try await AudioArchiveRecovery.recoverIfNeeded(sessionDirectory: sessionDir)
        XCTAssertEqual(result.meStatus, .recoveredFromCAF)
        XCTAssertEqual(result.remoteStatus, .missing)
        XCTAssertTrue(result.hasPlayableAudio)
        XCTAssertTrue(FileManager.default.fileExists(atPath: meM4A.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: meCAF.path))

        XCTAssertEqual(try readDurationSeconds(of: meM4A), 2.0, accuracy: 0.2)
    }

    // MARK: - 4. 幂等性验证

    func testRecoverIfNeededIsIdempotent() async throws {
        let baseDir = try makeTempBaseDirectory()
        let sessionId = UUID()
        let origin: UInt64 = 3_000_000_000

        let writer = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter
        )
        for i in 0..<10 {
            let hostTime = origin + converter.secondsToTicks(Double(i) * 0.1)
            writer.append(makeSineBuffer(frames: 1_600, hostTime: hostTime), speaker: .me)
        }
        _ = await writer.finish()

        let sessionDir = writer.sessionDirectoryURL
        let attrsBefore = try FileManager.default.attributesOfItem(atPath: writer.meFileURL.path)

        let first = try await AudioArchiveRecovery.recoverIfNeeded(sessionDirectory: sessionDir)
        let second = try await AudioArchiveRecovery.recoverIfNeeded(sessionDirectory: sessionDir)

        XCTAssertEqual(first.meStatus, .alreadyValid)
        XCTAssertEqual(first.remoteStatus, .missing)
        XCTAssertFalse(first.didRecoverAnyTrack)
        XCTAssertTrue(first.hasPlayableAudio)
        XCTAssertEqual(first, second)

        let attrsAfter = try FileManager.default.attributesOfItem(atPath: writer.meFileURL.path)
        XCTAssertEqual(attrsBefore[.modificationDate] as? Date, attrsAfter[.modificationDate] as? Date)
        XCTAssertEqual(attrsBefore[.size] as? NSNumber, attrsAfter[.size] as? NSNumber)
    }

    // MARK: - 5. 转码失败保留 CAF，后续 recoverIfNeeded 可补救

    func testTranscodeFailurePreservesCAFAndAllowsLaterRecovery() async throws {
        let baseDir = try makeTempBaseDirectory()
        let sessionId = UUID()
        let origin: UInt64 = 4_000_000_000

        let writer = AudioArchiveWriter(
            sessionId: sessionId,
            sessionOrigin: origin,
            baseDirectoryURL: baseDir,
            timeConverter: converter,
            transcoder: { _, _, _, _ in
                throw StorageError.invalidData("Simulated AAC encoder failure")
            }
        )

        for i in 0..<15 {
            let hostTime = origin + converter.secondsToTicks(Double(i) * 0.1)
            writer.append(makeSineBuffer(frames: 1_600, hostTime: hostTime, frequency: 440), speaker: .me)
            writer.append(makeSineBuffer(frames: 1_600, hostTime: hostTime, frequency: 660), speaker: .remote)
        }

        let relPath = await writer.finish()
        XCTAssertEqual(relPath, AudioArchiveWriter.relativeAudioPath(for: sessionId))

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: writer.meStagingFileURL.path), "转码失败时必须保留 me.caf")
        XCTAssertTrue(fm.fileExists(atPath: writer.remoteStagingFileURL.path), "转码失败时必须保留 remote.caf")
        XCTAssertFalse(fm.fileExists(atPath: writer.meFileURL.path))
        XCTAssertFalse(fm.fileExists(atPath: writer.remoteFileURL.path))

        let metrics = await writer.metrics
        XCTAssertGreaterThanOrEqual(metrics.writeFailureCount, 2)

        // 随后调用 recoverIfNeeded 成功恢复为 m4a
        let recovery = try await AudioArchiveRecovery.recoverIfNeeded(sessionDirectory: writer.sessionDirectoryURL)
        XCTAssertEqual(recovery.meStatus, .recoveredFromCAF)
        XCTAssertEqual(recovery.remoteStatus, .recoveredFromCAF)
        XCTAssertTrue(fm.fileExists(atPath: writer.meFileURL.path))
        XCTAssertTrue(fm.fileExists(atPath: writer.remoteFileURL.path))
        XCTAssertFalse(fm.fileExists(atPath: writer.meStagingFileURL.path))
        XCTAssertFalse(fm.fileExists(atPath: writer.remoteStagingFileURL.path))
        XCTAssertEqual(try readDurationSeconds(of: writer.meFileURL), 1.5, accuracy: 0.2)
    }

    // MARK: - 6. 60 秒 CAF -> M4A 转码耗时基准（用于估算 1 小时耗时）

    func testTranscodeBenchmarkSixtySecondsCAF() async throws {
        let baseDir = try makeTempBaseDirectory()
        let cafURL = baseDir.appendingPathComponent("bench.caf")
        let m4aURL = baseDir.appendingPathComponent("bench.m4a")

        let writer = try AVAudioTrackFileWriter(fileURL: cafURL, sampleRate: sampleRate, bitRate: 32_000)
        let oneSecondBuffer = makeSineBuffer(frames: 16_000, hostTime: 0).buffer
        for _ in 0..<60 {
            try writer.write(from: oneSecondBuffer)
        }
        writer.close()

        let cafSize = (try FileManager.default.attributesOfItem(atPath: cafURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let start = CFAbsoluteTimeGetCurrent()
        try await AudioArchiveRecovery.transcodeCAFToM4A(from: cafURL, to: m4aURL)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        let m4aSize = (try FileManager.default.attributesOfItem(atPath: m4aURL.path)[.size] as? NSNumber)?.int64Value ?? 0

        print("[基准] 60s 16kHz Mono CAF (\(cafSize) bytes) -> M4A (\(m4aSize) bytes) 转码耗时: \(String(format: "%.3f", elapsed)) s (推算 1 小时 ≈ \(String(format: "%.2f", elapsed * 60)) s)")
        XCTAssertEqual(try readDurationSeconds(of: m4aURL), 60.0, accuracy: 0.2)
    }

    // MARK: - 辅助：将 CAF data chunk size 设为 -1

    private func setCAFDataChunkSizeToUnknown(at url: URL) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        var offset: UInt64 = 8
        while offset + 12 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 12), header.count == 12 else { break }
            let type = String(bytes: header[0..<4], encoding: .ascii)
            var size: Int64 = 0
            for i in 0..<8 {
                size = (size << 8) | Int64(header[4 + i])
            }
            if type == "data" {
                try handle.seek(toOffset: offset + 4)
                var unknown: Int64 = Int64(-1).bigEndian
                try handle.write(contentsOf: Data(bytes: &unknown, count: 8))
                try handle.synchronize()
                return
            }
            offset += UInt64(12 + size)
        }
        XCTFail("Failed to locate data chunk in \(url.lastPathComponent)")
    }
}
