import AVFoundation
import Foundation
import XCTest
@testable import ScribeCapture

final class LeakageAnalyzerTests: XCTestCase {

    private func makeSine(frequency: Double, amplitude: Float, sampleRate: Double, durationSec: Double) -> [Float] {
        let count = Int(sampleRate * durationSec)
        return (0..<count).map { i in
            let t = Double(i) / sampleRate
            return amplitude * Float(sin(2.0 * .pi * frequency * t))
        }
    }

    func testPureAttenuatedLeakageGivesExpectedMinus20DBAndUnitNCC() {
        let sampleRate = 16_000.0
        let remote = makeSine(frequency: 440.0, amplitude: 0.5, sampleRate: sampleRate, durationSec: 3.0)
        let me = remote.map { 0.1 * $0 }

        let metrics = CaptureLeakageAnalyzer.analyze(
            meSamples: me,
            remoteSamples: remote,
            sampleRate: sampleRate,
            micSource: "scstream"
        )

        XCTAssertEqual(metrics.micSource, "scstream")
        XCTAssertEqual(metrics.meSamples, me.count)
        XCTAssertEqual(metrics.remoteSamples, remote.count)
        XCTAssertEqual(try XCTUnwrap(metrics.leakageRatioDB), -20.0, accuracy: 0.05)
        XCTAssertEqual(metrics.nccPeak, 1.0, accuracy: 0.01)
        XCTAssertEqual(metrics.nccLagMs, 0.0, accuracy: 0.5)
    }

    func testConstructedSignalOneTenthRemotePlusVoiceGivesExpectedRatioAndNCC() throws {
        let sampleRate = 16_000.0
        // 用包络调制的非周期信号模拟 remote，避免纯正弦周期歧义影响 lag 定位；
        // 用不同频段（1000 Hz）模拟本端人声。
        let count = Int(sampleRate * 3.0)
        var remote = [Float](repeating: 0, count: count)
        var voice = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let env = 0.5 + 0.5 * sin(2.0 * .pi * 1.7 * t)
            remote[i] = 0.5 * Float(env * sin(2.0 * .pi * 440.0 * t))
            voice[i] = 0.05 * Float(env * sin(2.0 * .pi * 1000.0 * t))
        }
        let me = zip(remote, voice).map { 0.1 * $0 + $1 }

        let metrics = CaptureLeakageAnalyzer.analyze(
            meSamples: me,
            remoteSamples: remote,
            sampleRate: sampleRate,
            micSource: "vpio"
        )

        // 0.1 * 0.5 = 0.05 与人声 0.05 能量相等，总 RMS ≈ sqrt(2) * (0.1 * remoteRMS)
        // ratio ≈ 20 * log10(0.1 * sqrt(2)) ≈ -16.99 dB
        let ratio = try XCTUnwrap(metrics.leakageRatioDB)
        XCTAssertEqual(ratio, 20.0 * log10(0.1 * sqrt(2.0)), accuracy: 0.2)

        // 归一化互相关：1000 Hz 经 4 倍均值降采样后幅度略低于 440 Hz，峰值约 0.70~0.85
        XCTAssertGreaterThan(metrics.nccPeak, 0.65)
        XCTAssertLessThan(metrics.nccPeak, 0.85)
        XCTAssertEqual(metrics.nccLagMs, 0.0, accuracy: 1.0)

        let item = metrics.toCheckItem()
        XCTAssertEqual(item.id, "mic_remote_leakage")
        XCTAssertEqual(item.status, .pass)
    }

    func testDelayedLeakageReportsPositiveLagMs() throws {
        let sampleRate = 16_000.0
        // 使用窄脉冲/低频多音确保无周期歧义
        let count = Int(sampleRate * 3.0)
        var remote = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            remote[i] = 0.4 * Float(sin(2.0 * .pi * 173.0 * t)) * Float(exp(-pow((t - 1.5) / 0.2, 2)))
        }
        let lagSamples = 320 // 20 ms @ 16 kHz
        var me = [Float](repeating: 0, count: count)
        for i in lagSamples..<count {
            me[i] = 0.1 * remote[i - lagSamples]
        }

        let metrics = CaptureLeakageAnalyzer.analyze(
            meSamples: me,
            remoteSamples: remote,
            sampleRate: sampleRate,
            micSource: "scstream"
        )

        XCTAssertEqual(try XCTUnwrap(metrics.leakageRatioDB), -20.0, accuracy: 0.2)
        XCTAssertEqual(metrics.nccPeak, 1.0, accuracy: 0.02)
        XCTAssertEqual(metrics.nccLagMs, 20.0, accuracy: 1.0)
    }

    func testAnalyzePCMBufferOverload() throws {
        let sampleRate = 16_000.0
        let remoteSamples = makeSine(frequency: 440.0, amplitude: 0.5, sampleRate: sampleRate, durationSec: 2.0)
        let meSamples = remoteSamples.map { 0.1 * $0 }

        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let remoteBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(remoteSamples.count)))
        let meBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(meSamples.count)))
        remoteBuf.frameLength = AVAudioFrameCount(remoteSamples.count)
        meBuf.frameLength = AVAudioFrameCount(meSamples.count)
        for i in 0..<remoteSamples.count {
            remoteBuf.floatChannelData![0][i] = remoteSamples[i]
            meBuf.floatChannelData![0][i] = meSamples[i]
        }

        let metrics = CaptureLeakageAnalyzer.analyze(
            meBuffer: meBuf,
            remoteBuffer: remoteBuf,
            micSource: "vpio"
        )
        XCTAssertEqual(metrics.micSource, "vpio")
        XCTAssertEqual(try XCTUnwrap(metrics.leakageRatioDB), -20.0, accuracy: 0.05)
        XCTAssertEqual(metrics.nccPeak, 1.0, accuracy: 0.01)
    }

    func testAnalyzeWavURLOverloadAndToDBFSFloor() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let meURL = dir.appendingPathComponent("me.wav")
        let remoteURL = dir.appendingPathComponent("remote.wav")

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let frameCount = 16_000
        let silentBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        silentBuf.frameLength = AVAudioFrameCount(frameCount)

        let meFile = try AVAudioFile(forWriting: meURL, settings: format.settings)
        try meFile.write(from: silentBuf)
        let remoteFile = try AVAudioFile(forWriting: remoteURL, settings: format.settings)
        try remoteFile.write(from: silentBuf)

        let metrics = CaptureLeakageAnalyzer.analyze(
            meWavURL: meURL,
            remoteWavURL: remoteURL,
            micSource: "scstream"
        )
        XCTAssertEqual(metrics.meDBFS, -120.0, accuracy: 0.01)
        XCTAssertEqual(metrics.remoteDBFS, -120.0, accuracy: 0.01)
        XCTAssertNil(metrics.leakageRatioDB)
    }
}
