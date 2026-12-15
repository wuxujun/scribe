import XCTest
import AVFoundation
import CoreMedia
import ScreenCaptureKit
import os
import ScribeCore
@testable import ScribeCapture

final class PauseResumeTests: XCTestCase {

    final class MutablePermissions: CapturePermissionChecking, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (screen: PermissionState.granted, mic: PermissionState.granted))

        func setScreen(_ s: PermissionState) { state.withLock { $0.screen = s } }
        func setMic(_ m: PermissionState) { state.withLock { $0.mic = m } }

        func screenRecordingState() -> PermissionState { state.withLock { $0.screen } }
        func microphoneState() -> PermissionState { state.withLock { $0.mic } }
        func requestMicrophoneAccess() async -> Bool { true }
    }

    /// 创建一个用于测试的音频 CMSampleBuffer。
    private func makeTestSampleBuffer(pts: CMTime) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320)!
        pcm.frameLength = 320
        var sb: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format.formatDescription,
            sampleCount: 320, presentationTimeStamp: pts,
            packetDescriptions: nil, sampleBufferOut: &sb
        )
        XCTAssertEqual(status, noErr)
        let sampleBuffer = try XCTUnwrap(sb)
        let fillStatus = CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: pcm.audioBufferList
        )
        XCTAssertEqual(fillStatus, noErr)
        return sampleBuffer
    }

    // MARK: 核心流验证：暂停期间无 buffer，恢复后继续

    func testPauseStopsEmittingBuffersAndResumeRestores() async throws {
        let permissions = MutablePermissions()
        let config = ScreenCaptureKitCapture.Configuration(levelInterval: .milliseconds(20))
        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: permissions,
            deviceMonitor: MockDeviceMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )
        capture.deviceValidatorForTesting = {}

        try await capture.start(filter: CaptureFilter.allSystemAudio)

        let remoteReceived = OSAllocatedUnfairLock(initialState: 0)
        let micReceived = OSAllocatedUnfairLock(initialState: 0)
        let levelHostTimes = OSAllocatedUnfairLock(initialState: [UInt64]())

        let remoteTask = Task.detached {
            for await _ in capture.remoteAudio {
                remoteReceived.withLock { $0 += 1 }
            }
        }
        let micTask = Task.detached {
            for await _ in capture.micAudio {
                micReceived.withLock { $0 += 1 }
            }
        }
        let levelTask = Task.detached {
            for await level in capture.levels {
                levelHostTimes.withLock { $0.append(level.hostTime) }
            }
        }

        // 1. 运行态：输入两路音频
        let sb1 = try makeTestSampleBuffer(pts: CMClockMakeHostTimeFromSystemUnits(1_000_000))
        capture.feedRawSample(sb1, of: .audio)
        capture.feedRawSample(sb1, of: .microphone)

        let ready = await waitUntil(timeout: .seconds(2)) {
            remoteReceived.withLock { $0 } >= 1 && micReceived.withLock { $0 } >= 1
        }
        XCTAssertTrue(ready, "运行态应输出 remoteAudio 与 micAudio")

        // 2. 暂停：pause() 返回后不得再有新的 buffer 或 levels 产生
        await capture.pause()
        let pauseHostTime = mach_absolute_time()
        let remoteBeforePause = remoteReceived.withLock { $0 }
        let micBeforePause = micReceived.withLock { $0 }

        // 在暂停期间继续喂音频数据
        for i in 2...5 {
            let pts = CMClockMakeHostTimeFromSystemUnits(UInt64(i * 1_000_000))
            let sb = try makeTestSampleBuffer(pts: pts)
            capture.feedRawSample(sb, of: .audio)
            capture.feedRawSample(sb, of: .microphone)
        }

        // 推进调度若干周期，给可能误发的任务留出机会，然后断言暂停期间零增量
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(remoteReceived.withLock { $0 }, remoteBeforePause, "暂停期间 remoteAudio 不得输出 buffer")
        XCTAssertEqual(micReceived.withLock { $0 }, micBeforePause, "暂停期间 micAudio 不得输出 buffer")
        let levelsAfterPause = levelHostTimes.withLock { $0.filter { $0 > pauseHostTime } }
        XCTAssertTrue(levelsAfterPause.isEmpty, "pause() 返回后不得再产生 levels 输出")

        // 3. 恢复：resume()
        try await capture.resume()

        let sbAfter = try makeTestSampleBuffer(pts: CMClockMakeHostTimeFromSystemUnits(10_000_000))
        capture.feedRawSample(sbAfter, of: .audio)
        capture.feedRawSample(sbAfter, of: .microphone)

        let resumed = await waitUntil(timeout: .seconds(2)) {
            remoteReceived.withLock { $0 } > remoteBeforePause && micReceived.withLock { $0 } > micBeforePause
        }
        XCTAssertTrue(resumed, "恢复后 remoteAudio 与 micAudio 应继续输出")

        await capture.stop()
        _ = await (remoteTask.value, micTask.value, levelTask.value)
    }

    // MARK: 状态与异常边界

    func testPauseAndResumeIdempotence() async throws {
        let capture = ScreenCaptureKitCapture(
            permissions: MutablePermissions(),
            deviceMonitor: MockDeviceMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )
        capture.deviceValidatorForTesting = {}

        try await capture.start(filter: CaptureFilter.allSystemAudio)

        // 重复 pause 幂等
        await capture.pause()
        await capture.pause()

        // resume 恢复
        try await capture.resume()
        // 重复 resume 幂等
        try await capture.resume()

        await capture.stop()
    }

    func testResumeWhenIdleOrStoppedThrows() async {
        let capture = ScreenCaptureKitCapture(
            permissions: MutablePermissions(),
            deviceMonitor: MockDeviceMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )

        // idle 状态调用 resume 抛错
        do {
            try await capture.resume()
            XCTFail("idle resume should throw")
        } catch {
            guard case ScribeError.underlying = error else { return XCTFail("unexpected \(error)") }
        }

        // stop 状态调用 resume 抛错
        await capture.stop()
        do {
            try await capture.resume()
            XCTFail("stopped resume should throw")
        } catch {
            guard case ScribeError.underlying = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testResumeDetectsPermissionLoss() async throws {
        let permissions = MutablePermissions()
        let capture = ScreenCaptureKitCapture(
            permissions: permissions,
            deviceMonitor: MockDeviceMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )
        capture.deviceValidatorForTesting = {}

        try await capture.start(filter: CaptureFilter.allSystemAudio)
        await capture.pause()

        // 模拟在暂停期间用户撤销屏幕录制权限
        permissions.setScreen(.denied)

        var receivedEvents: [CaptureEvent] = []
        let eventTask = Task.detached { () -> [CaptureEvent] in
            for await event in capture.events {
                return [event]
            }
            return []
        }

        do {
            try await capture.resume()
            XCTFail("resume should throw when screen recording permission lost")
        } catch {
            XCTAssertEqual(error as? ScribeError, .permissionDenied(.screenRecording))
        }

        receivedEvents = await eventTask.value
        XCTAssertEqual(receivedEvents.first, .permissionLost(permissions.currentStatus()))

        await capture.stop()
    }

    func testResumeDetectsDeviceLoss() async throws {
        let capture = ScreenCaptureKitCapture(
            permissions: MutablePermissions(),
            deviceMonitor: MockDeviceMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )
        capture.deviceValidatorForTesting = {}

        try await capture.start(filter: CaptureFilter.allSystemAudio)
        await capture.pause()

        // 模拟设备在暂停期间断开
        capture.deviceValidatorForTesting = {
            throw ScribeError.deviceUnavailable("all displays disconnected")
        }

        do {
            try await capture.resume()
            XCTFail("resume should throw when device unavailable")
        } catch {
            XCTAssertEqual(error as? ScribeError, .deviceUnavailable("all displays disconnected"))
        }

        await capture.stop()
    }
}
