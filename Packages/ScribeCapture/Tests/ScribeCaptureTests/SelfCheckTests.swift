import AVFoundation
import CoreMedia
import Foundation
import os
import XCTest
@testable import ScribeCapture
import ScribeCore

final class SelfCheckTests: XCTestCase {

    // MARK: - 抖动与间隙统计（合成 hostTime）

    func testTimingAnalyzerZeroJitterOnIdealSequence() {
        let base: UInt64 = 1_000_000_000
        let sampleRate = 16_000.0
        let frameCount = 320 // 20 ms per buffer

        var samples: [BufferTimingSample] = []
        var cursor = base
        for _ in 0..<50 {
            samples.append(BufferTimingSample(hostTime: cursor, frameCount: frameCount, sampleRate: sampleRate))
            cursor = CaptureTimingAnalyzer.offsetHostTime(cursor, bySeconds: Double(frameCount) / sampleRate)
        }

        let stats = CaptureTimingAnalyzer.analyze(samples)
        XCTAssertEqual(stats.pairCount, 49)
        XCTAssertEqual(stats.p50Ms, 0.0, accuracy: 0.01)
        XCTAssertEqual(stats.p95Ms, 0.0, accuracy: 0.01)
        XCTAssertEqual(stats.maxMs, 0.0, accuracy: 0.01)
        XCTAssertEqual(stats.gapCount, 0)
        XCTAssertEqual(stats.maxGapMs, 0.0, accuracy: 0.01)
    }

    func testTimingAnalyzerComputesP50P95MaxAndGapsFromSyntheticHostTimes() {
        let base: UInt64 = 5_000_000_000
        let sampleRate = 16_000.0
        let frameCount = 320 // 20 ms
        let frameSec = Double(frameCount) / sampleRate

        // 构造 20 个间隔（21 个 buffer）：
        // - 前 18 个间隔抖动为 +1, -2, +3, ..., -18 ms（绝对值 1...18 ms）
        // - 第 19 个间隔抖动为 +48 ms（模拟 capture-notes 中的 48 ms 峰值结论，不触发 >200 ms gap）
        // - 第 20 个间隔抖动为 +260 ms（触发 >200 ms gap）
        let syntheticDeltaMs: [Double] = [
            1, -2, 3, -4, 5, -6, 7, -8, 9, -10,
            11, -12, 13, -14, 15, -16, 17, -18,
            48, 260
        ]

        var samples: [BufferTimingSample] = [
            BufferTimingSample(hostTime: base, frameCount: frameCount, sampleRate: sampleRate)
        ]
        var cursor = base
        for jitterMs in syntheticDeltaMs {
            let stepSec = frameSec + (jitterMs / 1000.0)
            cursor = CaptureTimingAnalyzer.offsetHostTime(cursor, bySeconds: stepSec)
            samples.append(BufferTimingSample(hostTime: cursor, frameCount: frameCount, sampleRate: sampleRate))
        }

        let stats = CaptureTimingAnalyzer.analyze(samples, gapThresholdMs: 200.0)
        XCTAssertEqual(stats.pairCount, 20)
        // 已排序绝对值: [1, 2, 3, ..., 18, 48, 260]
        // p50 at index 0.5 * 19 = 9.5 -> 0.5 * 10 + 0.5 * 11 = 10.5 ms
        XCTAssertEqual(stats.p50Ms, 10.5, accuracy: 0.05)
        // p95 at index 0.95 * 19 = 18.05 -> 0.95 * 48 + 0.05 * 260 = 58.6 ms
        XCTAssertEqual(stats.p95Ms, 58.6, accuracy: 0.1)
        XCTAssertEqual(stats.maxMs, 260.0, accuracy: 0.05)
        XCTAssertEqual(stats.minSignedMs, -18.0, accuracy: 0.05)
        XCTAssertEqual(stats.maxSignedMs, 260.0, accuracy: 0.05)
        XCTAssertEqual(stats.gapCount, 1)
        XCTAssertEqual(stats.maxGapMs, 260.0, accuracy: 0.05)
    }

    // MARK: - 报告生成与判定逻辑

    func testEvaluatorSkipsRemainingChecksWithReasonWhenPermissionNotGranted() throws {
        let input = CaptureSelfCheckInput(
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            requestedDurationSec: 10.0,
            actualElapsedSec: 0.01,
            expectMic: true,
            expectRemote: false,
            permissionStatus: PermissionStatus(screenRecording: .notDetermined, microphone: .granted)
        )

        let report = CaptureSelfCheckEvaluator.evaluate(input)
        XCTAssertEqual(report.tool, "CaptureDemo")
        XCTAssertEqual(report.version, 1)
        XCTAssertTrue(report.hasFailures)

        let byID = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })
        XCTAssertEqual(byID["permission.screenRecording"]?.status, .fail)
        XCTAssertEqual(byID["permission.microphone"]?.status, .pass)

        let skippedIDs = [
            "stream.mic.buffers",
            "stream.remote.buffers",
            "timing.mic.callbackPTSJitter",
            "timing.mic.callbackSchedulingDelay",
            "timing.mic.outputJitter",
            "timing.remote.callbackPTSJitter",
            "timing.remote.callbackSchedulingDelay",
            "timing.remote.outputJitter",
            "timing.gaps",
            "levels.mic",
            "levels.remote",
            "events",
            "duration.wav"
        ]
        for id in skippedIDs {
            let item = try XCTUnwrap(byID[id], "Missing check item \(id)")
            XCTAssertEqual(item.status, .skip)
            XCTAssertTrue(item.detail.contains("screenRecording=notDetermined"))
        }

        // 验证 JSON 编码与解码回环
        let jsonData = try report.encodePrettyJSON()
        let decoded = try JSONDecoder().decode(CaptureSelfCheckReport.self, from: jsonData)
        XCTAssertEqual(decoded.tool, "CaptureDemo")
        XCTAssertEqual(decoded.version, 1)
        XCTAssertEqual(decoded.checks.count, report.checks.count)
    }

    func testEvaluatorPassAndExpectFailureBehavior() {
        let base: UInt64 = 2_000_000_000
        let cb1 = BufferTimingSample(hostTime: base, frameCount: 4800, sampleRate: 48_000)
        let cb2 = BufferTimingSample(
            hostTime: CaptureTimingAnalyzer.offsetHostTime(base, bySeconds: 0.115), // +15 ms callback jitter
            frameCount: 4800,
            sampleRate: 48_000
        )
        let out1 = BufferTimingSample(hostTime: base, frameCount: 1600, sampleRate: 16_000)
        let out2 = BufferTimingSample(
            hostTime: CaptureTimingAnalyzer.offsetHostTime(base, bySeconds: 0.100), // 0 ms output jitter
            frameCount: 1600,
            sampleRate: 16_000
        )

        let micMetrics = StreamMetrics(
            bufferCount: 100,
            totalFrames: 160_000,
            sampleRate: 16_000,
            nativeFormat: "48000 Hz, 1 ch, Float32, interleaved",
            callbackTimingSamples: [cb1, cb2],
            timingSamples: [out1, out2],
            wavDurationSec: 10.05
        )
        let emptyRemoteMetrics = StreamMetrics(
            bufferCount: 0,
            totalFrames: 0,
            sampleRate: 0,
            nativeFormat: nil,
            callbackTimingSamples: [],
            timingSamples: [],
            wavDurationSec: 0
        )

        // Case 1: --expect-mic 为 true，--expect-remote 为 false -> 全部 pass（remote jitter 为 skip，未 expect 的静音 remote levels 判 pass 仅记录）
        let passInput = CaptureSelfCheckInput(
            requestedDurationSec: 10.0,
            actualElapsedSec: 10.05,
            expectMic: true,
            expectRemote: false,
            permissionStatus: PermissionStatus(screenRecording: .granted, microphone: .granted),
            micStream: micMetrics,
            remoteStream: emptyRemoteMetrics,
            micLevels: LevelChannelMetrics(sampleCount: 150, maxRMS: 0.25, nonZeroCount: 140),
            remoteLevels: LevelChannelMetrics(sampleCount: 150, maxRMS: 0.0, nonZeroCount: 0),
            events: [
                TimestampedCaptureEvent(event: .deviceChanged, relativeSeconds: 2.5),
                TimestampedCaptureEvent(event: .noTargetAppsRunning(bundleIDs: ["com.tencent.meeting"]), relativeSeconds: 0.1)
            ]
        )
        let passReport = CaptureSelfCheckEvaluator.evaluate(passInput)
        XCTAssertFalse(passReport.hasFailures)
        let passByID = Dictionary(uniqueKeysWithValues: passReport.checks.map { ($0.id, $0) })
        XCTAssertEqual(passByID["stream.mic.buffers"]?.status, .pass)
        XCTAssertEqual(passByID["stream.remote.buffers"]?.status, .pass)
        XCTAssertEqual(passByID["timing.mic.callbackPTSJitter"]?.status, .pass)
        XCTAssertEqual(passByID["timing.mic.callbackSchedulingDelay"]?.status, .pass)
        XCTAssertEqual(passByID["timing.mic.outputJitter"]?.status, .pass)
        XCTAssertEqual(passByID["timing.remote.callbackPTSJitter"]?.status, .skip)
        XCTAssertEqual(passByID["timing.remote.callbackSchedulingDelay"]?.status, .skip)
        XCTAssertEqual(passByID["timing.remote.outputJitter"]?.status, .skip)
        XCTAssertEqual(passByID["timing.gaps"]?.status, .pass)
        XCTAssertEqual(passByID["levels.mic"]?.status, .pass)
        XCTAssertEqual(passByID["levels.remote"]?.status, .pass)
        XCTAssertEqual(passByID["levels.remote"]?.threshold, .null)
        XCTAssertEqual(passByID["events"]?.status, .pass)
        XCTAssertEqual(passByID["duration.wav"]?.status, .pass)

        // Case 2: --expect-remote 为 true 但 remote 静音 / buffers == 0 / WAV 时长差 > 0.5s -> 判 fail
        var failInput = passInput
        failInput.expectRemote = true
        let failReport = CaptureSelfCheckEvaluator.evaluate(failInput)
        XCTAssertTrue(failReport.hasFailures)
        let failByID = Dictionary(uniqueKeysWithValues: failReport.checks.map { ($0.id, $0) })
        XCTAssertEqual(failByID["stream.remote.buffers"]?.status, .fail)
        XCTAssertEqual(failByID["timing.remote.callbackPTSJitter"]?.status, .fail)
        XCTAssertEqual(failByID["timing.remote.callbackSchedulingDelay"]?.status, .fail)
        XCTAssertEqual(failByID["timing.remote.outputJitter"]?.status, .fail)
        XCTAssertEqual(failByID["levels.remote"]?.status, .fail)
        XCTAssertTrue(failByID["levels.remote"]?.detail.contains("该路全程静音") == true)
        XCTAssertEqual(failByID["duration.wav"]?.status, .fail)
    }

    func testLevelsSilentFailsWhenExpectedAndPassesWhenNotExpected() throws {
        let base: UInt64 = 3_000_000_000
        let s1 = BufferTimingSample(hostTime: base, frameCount: 320, sampleRate: 16_000)
        let s2 = BufferTimingSample(
            hostTime: CaptureTimingAnalyzer.offsetHostTime(base, bySeconds: 0.020),
            frameCount: 320,
            sampleRate: 16_000
        )
        let validStream = StreamMetrics(
            bufferCount: 500,
            totalFrames: 160_000,
            sampleRate: 16_000,
            callbackTimingSamples: [s1, s2],
            timingSamples: [s1, s2],
            wavDurationSec: 10.0
        )

        // 1. --expect-remote 且全 0 (maxRMS=0, nonZeroRatio=0) -> fail, detail 含「该路全程静音」, threshold 写入配置阈值
        let silentRemoteInput = CaptureSelfCheckInput(
            requestedDurationSec: 10.0,
            actualElapsedSec: 10.0,
            expectMic: true,
            expectRemote: true,
            permissionStatus: PermissionStatus(screenRecording: .granted, microphone: .granted),
            micStream: validStream,
            remoteStream: validStream,
            micLevels: LevelChannelMetrics(sampleCount: 150, maxRMS: 0.12, nonZeroCount: 150),
            remoteLevels: LevelChannelMetrics(sampleCount: 150, maxRMS: 0.0, nonZeroCount: 0),
            minLevelNonZeroRatio: 0.05,
            minLevelMaxRMS: 0.001
        )
        let report1 = CaptureSelfCheckEvaluator.evaluate(silentRemoteInput)
        XCTAssertTrue(report1.hasFailures)
        let byID1 = Dictionary(uniqueKeysWithValues: report1.checks.map { ($0.id, $0) })
        let remoteLevel1 = try XCTUnwrap(byID1["levels.remote"])
        XCTAssertEqual(remoteLevel1.status, .fail)
        XCTAssertTrue(remoteLevel1.detail.contains("该路全程静音"))
        XCTAssertEqual(
            remoteLevel1.threshold,
            .object([
                "minNonZeroRatio": .double(0.05),
                "minMaxRMS": .double(0.001)
            ])
        )
        XCTAssertEqual(byID1["levels.mic"]?.status, .pass)

        // 2. --expect-mic 且 nonZeroRatio < 0.05 (例如 2/100 = 0.02, 即使 maxRMS = 0.02 >= 0.001) -> fail
        let lowRatioMicInput = CaptureSelfCheckInput(
            requestedDurationSec: 10.0,
            actualElapsedSec: 10.0,
            expectMic: true,
            expectRemote: false,
            permissionStatus: PermissionStatus(screenRecording: .granted, microphone: .granted),
            micStream: validStream,
            remoteStream: validStream,
            micLevels: LevelChannelMetrics(sampleCount: 100, maxRMS: 0.02, nonZeroCount: 2),
            remoteLevels: LevelChannelMetrics(sampleCount: 100, maxRMS: 0.0, nonZeroCount: 0)
        )
        let report2 = CaptureSelfCheckEvaluator.evaluate(lowRatioMicInput)
        let byID2 = Dictionary(uniqueKeysWithValues: report2.checks.map { ($0.id, $0) })
        XCTAssertEqual(byID2["levels.mic"]?.status, .fail)
        XCTAssertTrue(byID2["levels.mic"]?.detail.contains("该路全程静音") == true)
        // 未指定 --expect-remote 时，remote 全 0 保持 pass 仅记录
        XCTAssertEqual(byID2["levels.remote"]?.status, .pass)
        XCTAssertEqual(byID2["levels.remote"]?.threshold, .null)

        // 3. --expect-mic 且 maxRMS < 0.001 (例如 maxRMS = 0.0005, 即使 nonZeroRatio = 1.0 >= 0.05) -> fail
        let lowRMSMicInput = CaptureSelfCheckInput(
            requestedDurationSec: 10.0,
            actualElapsedSec: 10.0,
            expectMic: true,
            expectRemote: false,
            permissionStatus: PermissionStatus(screenRecording: .granted, microphone: .granted),
            micStream: validStream,
            remoteStream: validStream,
            micLevels: LevelChannelMetrics(sampleCount: 100, maxRMS: 0.0005, nonZeroCount: 100),
            remoteLevels: LevelChannelMetrics(sampleCount: 100, maxRMS: 0.0, nonZeroCount: 0)
        )
        let report3 = CaptureSelfCheckEvaluator.evaluate(lowRMSMicInput)
        let byID3 = Dictionary(uniqueKeysWithValues: report3.checks.map { ($0.id, $0) })
        XCTAssertEqual(byID3["levels.mic"]?.status, .fail)
        XCTAssertTrue(byID3["levels.mic"]?.detail.contains("该路全程静音") == true)
    }

    func testCallbackPTSJitterZeroWhileCallbackSchedulingDelayDetects48MsWallClockJitter() throws {
        let base: UInt64 = 8_000_000_000
        // 合成「PTS 均匀但 wallClock 到达时刻带 48 ms 抖动」的序列：
        // - 原始回调 (48 kHz, 512 帧 ≈ 10.667 ms) 的 PTS 严格按帧时长步进（PTS 相邻差 − 帧时长 == 0）
        // - 但回调被系统调度器唤醒的墙钟时刻 callbackWallClock 相对 PTS 的到达延迟序列 (ms) 为：
        //   [0.0, 4.0, 0.0, 12.0, 0.0, 48.0]
        //   -> 相邻差 |Δ(wallClock - PTS)| 为 [4.0, 4.0, 12.0, 12.0, 48.0]，p50 = 12.0 ms，max = 48.0 ms
        //   -> 该值本身 (wallClock - PTS) 为 [0.0, 0.0, 0.0, 4.0, 12.0, 48.0]，delayMax = 48.0 ms
        let rawSampleRate = 48_000.0
        let rawFrames = 512
        let rawFrameSec = Double(rawFrames) / rawSampleRate
        let wallClockDelaysMs: [Double] = [0.0, 4.0, 0.0, 12.0, 0.0, 48.0]

        var callbackSamples: [BufferTimingSample] = []
        for (idx, delayMs) in wallClockDelaysMs.enumerated() {
            let pts = CaptureTimingAnalyzer.offsetHostTime(base, bySeconds: Double(idx) * rawFrameSec)
            let wallClock = CaptureTimingAnalyzer.offsetHostTime(pts, bySeconds: delayMs / 1000.0)
            callbackSamples.append(
                BufferTimingSample(
                    hostTime: pts,
                    frameCount: rawFrames,
                    sampleRate: rawSampleRate,
                    callbackWallClock: wallClock
                )
            )
        }

        let outSampleRate = 16_000.0
        let outFrames = 320
        var outputSamples: [BufferTimingSample] = []
        var outCursor = base
        for _ in 0..<6 {
            outputSamples.append(BufferTimingSample(hostTime: outCursor, frameCount: outFrames, sampleRate: outSampleRate))
            outCursor = CaptureTimingAnalyzer.offsetHostTime(outCursor, bySeconds: Double(outFrames) / outSampleRate)
        }

        let micStream = StreamMetrics(
            bufferCount: outputSamples.count,
            totalFrames: Int64(outputSamples.count * outFrames),
            sampleRate: outSampleRate,
            nativeFormat: "48000 Hz, 1 ch, Float32, interleaved",
            callbackTimingSamples: callbackSamples,
            timingSamples: outputSamples,
            wavDurationSec: 10.0
        )

        let input = CaptureSelfCheckInput(
            requestedDurationSec: 10.0,
            actualElapsedSec: 10.0,
            expectMic: true,
            expectRemote: false,
            permissionStatus: PermissionStatus(screenRecording: .granted, microphone: .granted),
            micStream: micStream,
            micLevels: LevelChannelMetrics(sampleCount: 150, maxRMS: 0.15, nonZeroCount: 120)
        )

        let report = CaptureSelfCheckEvaluator.evaluate(input)
        let byID = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })

        let ptsItem = try XCTUnwrap(byID["timing.mic.callbackPTSJitter"])
        let schedItem = try XCTUnwrap(byID["timing.mic.callbackSchedulingDelay"])
        let outItem = try XCTUnwrap(byID["timing.mic.outputJitter"])
        XCTAssertEqual(ptsItem.status, .pass)
        XCTAssertEqual(schedItem.status, .pass)
        XCTAssertEqual(outItem.status, .pass)

        guard case .object(let ptsObj) = ptsItem.value,
              case .double(let ptsP50) = ptsObj["p50Ms"],
              case .double(let ptsP95) = ptsObj["p95Ms"],
              case .double(let ptsMax) = ptsObj["maxMs"],
              case .object(let schedObj) = schedItem.value,
              case .double(let schedP50) = schedObj["p50Ms"],
              case .double(let schedMax) = schedObj["maxMs"],
              case .double(let delayMax) = schedObj["delayMaxMs"],
              case .object(let outObj) = outItem.value,
              case .double(let outP50) = outObj["p50Ms"],
              case .double(let outMax) = outObj["maxMs"] else {
            return XCTFail("Expected object values for callbackPTSJitter, callbackSchedulingDelay, and outputJitter")
        }

        // 1. PTS 本身均匀 -> callbackPTSJitter 为 0
        XCTAssertEqual(ptsP50, 0.0, accuracy: 0.01)
        XCTAssertEqual(ptsP95, 0.0, accuracy: 0.01)
        XCTAssertEqual(ptsMax, 0.0, accuracy: 0.01)

        // 2. wallClock 到达时刻带 48 ms 抖动 -> callbackSchedulingDelay 的相邻差 max 与延迟本身 max 均测出 48 ms
        XCTAssertEqual(schedP50, 12.0, accuracy: 0.05)
        XCTAssertEqual(schedMax, 48.0, accuracy: 0.05)
        XCTAssertEqual(delayMax, 48.0, accuracy: 0.05)

        // 3. 重采样后合成的输出 hostTime 连续 -> outputJitter 为 0
        XCTAssertEqual(outP50, 0.0, accuracy: 0.01)
        XCTAssertEqual(outMax, 0.0, accuracy: 0.01)
    }

    func testRawSampleTimingHandlerCapturesPreConversionSampleTiming() async throws {
        let capture = ScreenCaptureKitCapture(
            permissions: ScreenCaptureKitCaptureTests.FakePermissions(screen: .granted, mic: .granted),
            deviceMonitor: MockDeviceMonitor(),
            applicationProvider: MockShareableApplicationProvider(),
            appLifecycleMonitor: MockAppLifecycleMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )

        let capturedLock = OSAllocatedUnfairLock(initialState: [(isMic: Bool, sample: BufferTimingSample)]())
        capture.setRawSampleTimingHandler { isMic, sample in
            capturedLock.withLock { $0.append((isMic, sample)) }
        }

        try await capture.start(filter: .allSystemAudio)

        let base: UInt64 = 12_000_000_000
        // PTS 严格按 10 ms 帧时长递增（PTS jitter = 0），但 wallClock 第二包晚到 48 ms
        let pts1 = base
        let pts2 = CaptureTimingAnalyzer.offsetHostTime(base, bySeconds: 0.010)
        let wall1 = CaptureTimingAnalyzer.offsetHostTime(pts1, bySeconds: 0.012) // +12 ms 基础到达延迟
        let wall2 = CaptureTimingAnalyzer.offsetHostTime(pts2, bySeconds: 0.060) // +60 ms 到达延迟（相邻抖动 +48 ms）

        let sampleBuffer1 = try make48kFloatSampleBuffer(frameCount: 480, hostTime: pts1)
        let sampleBuffer2 = try make48kFloatSampleBuffer(frameCount: 480, hostTime: pts2)
        capture.feedRawSample(sampleBuffer1, of: .microphone, callbackWallClock: wall1)
        capture.feedRawSample(sampleBuffer2, of: .microphone, callbackWallClock: wall2)

        // 等待泵处理并停止
        try await Task.sleep(for: .milliseconds(50))
        await capture.stop()

        let rawCaptured = capturedLock.withLock { $0 }
        XCTAssertEqual(rawCaptured.count, 2)
        XCTAssertTrue(rawCaptured.allSatisfy { $0.isMic })
        XCTAssertEqual(rawCaptured[0].sample.sampleRate, 48_000)
        XCTAssertEqual(rawCaptured[0].sample.frameCount, 480)
        XCTAssertEqual(rawCaptured[0].sample.callbackWallClock, wall1)
        XCTAssertEqual(rawCaptured[1].sample.callbackWallClock, wall2)

        let ptsStats = CaptureTimingAnalyzer.analyze(rawCaptured.map(\.sample))
        XCTAssertEqual(ptsStats.pairCount, 1)
        XCTAssertEqual(ptsStats.maxMs, 0.0, accuracy: 0.05)

        let schedStats = CaptureTimingAnalyzer.analyzeSchedulingDelay(rawCaptured.map(\.sample))
        XCTAssertEqual(schedStats.pairCount, 1)
        XCTAssertEqual(schedStats.maxMs, 48.0, accuracy: 0.1)
        XCTAssertEqual(schedStats.delayMaxMs, 60.0, accuracy: 0.1)
    }

    private func make48kFloatSampleBuffer(frameCount: Int, hostTime: UInt64) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        let descStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        XCTAssertEqual(descStatus, noErr)
        let unwrappedDesc = try XCTUnwrap(formatDesc)

        let dataByteSize = frameCount * 4
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataByteSize,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataByteSize,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        XCTAssertEqual(blockStatus, kCMBlockBufferNoErr)
        let unwrappedBlock = try XCTUnwrap(blockBuffer)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: unwrappedBlock, offsetIntoDestination: 0, dataLength: dataByteSize)

        let pts = CMClockMakeHostTimeFromSystemUnits(hostTime)
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: unwrappedBlock,
            formatDescription: unwrappedDesc,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        XCTAssertEqual(sbStatus, noErr)
        return try XCTUnwrap(sampleBuffer)
    }

    func testEvaluatorFailsWhenWavDurationDriftsBeyondHalfSecond() {
        let micMetrics = StreamMetrics(
            bufferCount: 90,
            totalFrames: 148_000,
            sampleRate: 16_000,
            timingSamples: [],
            wavDurationSec: 9.25 // 与 10.0s 相差 -0.75s，超出 ±0.5s
        )
        let input = CaptureSelfCheckInput(
            requestedDurationSec: 10.0,
            actualElapsedSec: 10.0,
            expectMic: true,
            expectRemote: false,
            permissionStatus: PermissionStatus(screenRecording: .granted, microphone: .granted),
            micStream: micMetrics
        )
        let report = CaptureSelfCheckEvaluator.evaluate(input)
        let byID = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })
        XCTAssertEqual(byID["duration.wav"]?.status, .fail)
    }

    // MARK: - 16 kHz Mono PCM16 WAV Writer

    func testWavWriterWritesValid16kHzMonoPCM16File() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeWavWriterTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wavURL = tempDir.appendingPathComponent("me.wav")
        let writer = try CaptureWavWriter(url: wavURL, sampleRate: 16_000)

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        buffer.frameLength = 1600
        let ptr = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<1600 {
            ptr[i] = sin(Float(i) * 2.0 * .pi * 440.0 / 16_000.0) * 0.5
        }

        try writer.append(buffer)
        try writer.append(buffer)
        try writer.close()

        XCTAssertEqual(writer.totalFrames, 3200)
        XCTAssertEqual(writer.durationSeconds, 0.2, accuracy: 0.0001)

        // 用 AVAudioFile 重新打开校验格式与帧数
        let audioFile = try AVAudioFile(forReading: wavURL)
        XCTAssertEqual(audioFile.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(audioFile.fileFormat.channelCount, 1)
        XCTAssertEqual(audioFile.fileFormat.commonFormat, .pcmFormatInt16)
        XCTAssertEqual(audioFile.length, 3200)
    }

    // MARK: - Device Recovery Tracker (--watch-devices)

    func testDeviceRecoveryTrackerMeasuresFirstBufferLatencyAfterDeviceChanged() {
        let origin: UInt64 = 10_000_000_000
        var tracker = DeviceRecoveryTracker(sessionOriginHostTime: origin)

        // 发生前到达的 buffer 不应被记录
        XCTAssertNil(tracker.recordBufferArrival(isMic: true, at: origin))

        // +1.5s 发生第 1 次 deviceChanged
        let event1Time = CaptureTimingAnalyzer.offsetHostTime(origin, bySeconds: 1.5)
        let rec1 = tracker.recordDeviceChanged(at: event1Time)
        XCTAssertEqual(rec1.index, 1)
        XCTAssertEqual(rec1.eventRelativeSec, 1.5, accuracy: 0.001)

        // 事件后 65 ms 收到首个 mic buffer，92 ms 收到首个 remote buffer
        let mic1Time = CaptureTimingAnalyzer.offsetHostTime(event1Time, bySeconds: 0.065)
        let remote1Time = CaptureTimingAnalyzer.offsetHostTime(event1Time, bySeconds: 0.092)

        let micHit = tracker.recordBufferArrival(isMic: true, at: mic1Time)
        XCTAssertEqual(micHit?.index, 1)
        XCTAssertEqual(micHit?.recoveryMs ?? 0, 65.0, accuracy: 0.2)

        // 后续 mic buffer 不应覆盖已记录的首包恢复时间
        let laterMicTime = CaptureTimingAnalyzer.offsetHostTime(event1Time, bySeconds: 0.120)
        XCTAssertNil(tracker.recordBufferArrival(isMic: true, at: laterMicTime))

        let remoteHit = tracker.recordBufferArrival(isMic: false, at: remote1Time)
        XCTAssertEqual(remoteHit?.index, 1)
        XCTAssertEqual(remoteHit?.recoveryMs ?? 0, 92.0, accuracy: 0.2)

        XCTAssertEqual(tracker.records.count, 1)
        XCTAssertEqual(tracker.records[0].firstAnyBufferRecoveryMs ?? 0, 65.0, accuracy: 0.2)
    }

    func testRawSampleTimingHandlerDoesNotOverflowStackAfter100kSamples() async throws {
        let capture = ScreenCaptureKitCapture(
            permissions: ScreenCaptureKitCaptureTests.FakePermissions(screen: .granted, mic: .granted),
            deviceMonitor: MockDeviceMonitor(),
            applicationProvider: MockShareableApplicationProvider(),
            appLifecycleMonitor: MockAppLifecycleMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )

        let countLock = OSAllocatedUnfairLock(initialState: 0)
        capture.setRawSampleTimingHandler { _, _ in
            countLock.withLock { $0 += 1 }
        }

        try await capture.start(filter: .allSystemAudio)

        let sampleBuffer = try make48kFloatSampleBuffer(frameCount: 480, hostTime: 12_000_000_000)
        let totalSamples = 100_000
        for i in 0..<totalSamples {
            capture.feedRawSample(
                sampleBuffer,
                of: i.isMultiple(of: 2) ? .microphone : .audio,
                callbackWallClock: 12_000_000_000 &+ UInt64(i)
            )
        }

        // 置 nil 释放旧 handler：修复前此处会因 withLock({ $0 }) 产生 10 万层 reabstraction thunk 链导致栈溢出
        capture.setRawSampleTimingHandler(nil)
        await capture.stop()

        XCTAssertEqual(countLock.withLock { $0 }, totalSamples)
    }

    func testLevelsZeroMaxRMSIncludesRawCallbackPeakAndExplanation() throws {
        let input = CaptureSelfCheckInput(
            requestedDurationSec: 5,
            actualElapsedSec: 5.0,
            expectMic: true,
            expectRemote: false,
            permissionStatus: PermissionStatus(screenRecording: .granted, microphone: .granted),
            micStream: StreamMetrics(bufferCount: 50, totalFrames: 80000, sampleRate: 16000, wavDurationSec: 5.0),
            remoteStream: StreamMetrics(bufferCount: 50, totalFrames: 80000, sampleRate: 16000, wavDurationSec: 5.0),
            micLevels: LevelChannelMetrics(sampleCount: 50, maxRMS: 0, nonZeroCount: 0, rawCallbackPeak: 0),
            remoteLevels: LevelChannelMetrics(sampleCount: 50, maxRMS: 0, nonZeroCount: 0, rawCallbackPeak: 0.125)
        )

        let report = CaptureSelfCheckEvaluator.evaluate(input)
        let micItem = try XCTUnwrap(report.checks.first(where: { $0.id == "levels.mic" }))
        let remoteItem = try XCTUnwrap(report.checks.first(where: { $0.id == "levels.remote" }))

        XCTAssertEqual(micItem.status, .fail)
        XCTAssertTrue(micItem.detail.contains("rawCallbackPeak=0.000000"))
        XCTAssertTrue(micItem.detail.contains("原始回调即全零"))
        if case .object(let obj) = micItem.value, case .double(let peak)? = obj["rawCallbackPeak"] {
            XCTAssertEqual(peak, 0, accuracy: 1e-6)
        } else {
            XCTFail("levels.mic value 应包含 rawCallbackPeak")
        }

        XCTAssertEqual(remoteItem.status, .pass)
        XCTAssertTrue(remoteItem.detail.contains("rawCallbackPeak=0.125000"))
        XCTAssertTrue(remoteItem.detail.contains("原始回调非零"))
    }

    func testEvaluatorAppendsMicRemoteLeakageWhenProvided() throws {
        let leakage = CaptureLeakageAnalyzer.analyze(
            meSamples: [Float](repeating: 0.01, count: 16_000),
            remoteSamples: [Float](repeating: 0.1, count: 16_000),
            sampleRate: 16_000,
            micSource: "scstream"
        )
        let input = CaptureSelfCheckInput(
            requestedDurationSec: 1,
            actualElapsedSec: 1.0,
            expectMic: true,
            expectRemote: true,
            permissionStatus: PermissionStatus(screenRecording: .granted, microphone: .granted),
            micStream: StreamMetrics(bufferCount: 10, totalFrames: 16000, sampleRate: 16000, wavDurationSec: 1.0),
            remoteStream: StreamMetrics(bufferCount: 10, totalFrames: 16000, sampleRate: 16000, wavDurationSec: 1.0),
            micLevels: LevelChannelMetrics(sampleCount: 10, maxRMS: 0.01, nonZeroCount: 10),
            remoteLevels: LevelChannelMetrics(sampleCount: 10, maxRMS: 0.1, nonZeroCount: 10),
            leakageMetrics: leakage
        )
        let report = CaptureSelfCheckEvaluator.evaluate(input)
        let item = try XCTUnwrap(report.checks.first(where: { $0.id == "mic_remote_leakage" }))
        XCTAssertEqual(item.status, .pass)
        XCTAssertTrue(item.detail.contains("source=scstream"))
    }
}
