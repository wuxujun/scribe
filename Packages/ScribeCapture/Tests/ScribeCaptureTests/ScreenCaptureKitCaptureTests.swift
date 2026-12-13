import XCTest
import AVFoundation
import CoreMedia
import ScreenCaptureKit
import ScribeCore
@testable import ScribeCapture

/// 权限与生命周期测试：注入假权限检查器，不触发系统授权，不访问 ScreenCaptureKit。
final class ScreenCaptureKitCaptureTests: XCTestCase {

    struct FakePermissions: CapturePermissionChecking {
        var screen: PermissionState
        var mic: PermissionState
        var micRequestResult = false
        func screenRecordingState() -> PermissionState { screen }
        func microphoneState() -> PermissionState { mic }
        func requestMicrophoneAccess() async -> Bool { micRequestResult }
    }

    private func assertStartThrows(_ permissions: FakePermissions, expected: ScribeError,
                                   file: StaticString = #filePath, line: UInt = #line) async {
        let capture = ScreenCaptureKitCapture(permissions: permissions)
        do {
            try await capture.start(filter: .allSystemAudio)
            XCTFail("start should throw", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ScribeError, expected, file: file, line: line)
        }
        await capture.stop()
    }

    func testStartWithoutScreenRecordingThrowsPermissionDenied() async {
        await assertStartThrows(FakePermissions(screen: .notDetermined, mic: .granted),
                                expected: .permissionDenied(.screenRecording))
    }

    func testStartWithDeniedMicrophoneThrowsPermissionDenied() async {
        await assertStartThrows(FakePermissions(screen: .granted, mic: .denied),
                                expected: .permissionDenied(.microphone))
        await assertStartThrows(FakePermissions(screen: .granted, mic: .restricted),
                                expected: .permissionDenied(.microphone))
    }

    func testStartWithRejectedMicrophoneRequestThrowsPermissionDenied() async {
        await assertStartThrows(FakePermissions(screen: .granted, mic: .notDetermined, micRequestResult: false),
                                expected: .permissionDenied(.microphone))
    }

    func testStopWithoutStartFinishesAllStreams() async {
        let capture = ScreenCaptureKitCapture(permissions: FakePermissions(screen: .notDetermined, mic: .notDetermined))
        await capture.stop()
        for await _ in capture.remoteAudio { XCTFail("unexpected buffer") }
        for await _ in capture.micAudio { XCTFail("unexpected buffer") }
        for await _ in capture.events { XCTFail("unexpected event") }
        for await _ in capture.levels { XCTFail("unexpected level") }
        // 再次 stop 无副作用
        await capture.stop()
    }

    func testStartAfterStopThrows() async {
        let capture = ScreenCaptureKitCapture(permissions: FakePermissions(screen: .granted, mic: .granted))
        await capture.stop()
        do {
            try await capture.start(filter: .allSystemAudio)
            XCTFail("start after stop should throw")
        } catch {
            guard case ScribeError.underlying = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testResumeWhenNotRunningThrows() async {
        let capture = ScreenCaptureKitCapture(permissions: FakePermissions(screen: .granted, mic: .granted))
        do {
            try await capture.resume()
            XCTFail("resume should throw")
        } catch {
            guard case ScribeError.underlying = error else { return XCTFail("unexpected \(error)") }
        }
        await capture.stop()
    }

    func testMapStreamErrorUserDeclined() {
        let error = NSError(domain: SCStreamErrorDomainName, code: -3801)
        XCTAssertEqual(ScreenCaptureKitCapture.mapStreamError(error), .permissionDenied(.screenRecording))
        XCTAssertEqual(ScreenCaptureKitCapture.mapStreamError(ScribeError.deviceUnavailable("x")),
                       .deviceUnavailable("x"))
    }

    // MARK: 有界缓冲与溢出丢弃测试（0-2 修订）

    private func makeTestSampleBuffer(pts: CMTime, sampleValue: Float = 0) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320)!
        pcm.frameLength = 320
        if sampleValue != 0, let ch = pcm.floatChannelData?[0] {
            ch[0] = sampleValue
        }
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

    func testRemoteAudioBufferingPolicyDropsOldestWhenExceedingLimit() async throws {
        let config = ScreenCaptureKitCapture.Configuration(
            remoteAudioBufferLimit: 4
        )
        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: FakePermissions(screen: .granted, mic: .granted),
            deviceMonitor: MockDeviceMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )
        capture.deviceValidatorForTesting = {}
        try await capture.start(filter: .allSystemAudio)

        // 注入 10 个 sample buffer，时间戳 1...10 秒
        var fedHostTimes: [UInt64] = []
        for i in 1...10 {
            let pts = CMClockMakeHostTimeFromSystemUnits(UInt64(i * 1_000_000_000))
            let sb = try makeTestSampleBuffer(pts: pts)
            fedHostTimes.append(SampleBufferConversion.hostTime(of: sb))
            capture.feedRawSample(sb, of: .audio)
        }

        // 等待处理 Task 消费原始流并转入 remoteAudio
        try? await Task.sleep(for: .milliseconds(100))

        await capture.stop()

        var receivedHostTimes: [UInt64] = []
        for await buf in capture.remoteAudio {
            receivedHostTimes.append(buf.hostTime)
        }

        XCTAssertEqual(receivedHostTimes.count, 4, "只应保留最新的 4 个 buffer")
        let expectedHostTimes = Array(fedHostTimes.suffix(4))
        XCTAssertEqual(receivedHostTimes, expectedHostTimes, "最旧的 1..6 buffer 应被丢弃，保留 7..10")
    }

    func testMicAudioBufferingPolicyDropsOldestWhenExceedingLimit() async throws {
        let config = ScreenCaptureKitCapture.Configuration(
            micAudioBufferLimit: 4
        )
        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: FakePermissions(screen: .granted, mic: .granted),
            deviceMonitor: MockDeviceMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )
        capture.deviceValidatorForTesting = {}
        try await capture.start(filter: .allSystemAudio)

        // 注入 10 个 sample buffer，时间戳 1...10 秒
        var fedHostTimes: [UInt64] = []
        for i in 1...10 {
            let pts = CMClockMakeHostTimeFromSystemUnits(UInt64(i * 1_000_000_000))
            let sb = try makeTestSampleBuffer(pts: pts)
            fedHostTimes.append(SampleBufferConversion.hostTime(of: sb))
            capture.feedRawSample(sb, of: .microphone)
        }

        // 等待处理 Task 消费原始流并转入 micAudio
        try? await Task.sleep(for: .milliseconds(100))

        await capture.stop()

        var receivedHostTimes: [UInt64] = []
        for await buf in capture.micAudio {
            receivedHostTimes.append(buf.hostTime)
        }

        XCTAssertEqual(receivedHostTimes.count, 4, "只应保留最新的 4 个 buffer")
        let expectedHostTimes = Array(fedHostTimes.suffix(4))
        XCTAssertEqual(receivedHostTimes, expectedHostTimes, "最旧的 1..6 buffer 应被丢弃，保留 7..10")
    }

    func testEventsBufferingPolicyDropsOldestWhenExceedingLimit() async throws {
        let config = ScreenCaptureKitCapture.Configuration(
            eventsBufferLimit: 4
        )
        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: FakePermissions(screen: .granted, mic: .granted),
            deviceMonitor: MockDeviceMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )

        // 推送 8 个事件且不消费
        for i in 1...8 {
            capture.emitEvent(.error(.underlying("error_\(i)")))
        }

        await capture.stop()

        var receivedEvents: [CaptureEvent] = []
        for await ev in capture.events {
            receivedEvents.append(ev)
        }

        XCTAssertEqual(receivedEvents.count, 4, "只应保留最新的 4 个事件")
        let expectedEvents = (5...8).map { CaptureEvent.error(.underlying("error_\($0)")) }
        XCTAssertEqual(receivedEvents, expectedEvents, "最旧的 1..4 事件应被丢弃，保留 5..8")
    }

    func testRebuildResetsNormalizersWithoutError() async throws {
        let deviceMonitor = MockDeviceMonitor()
        let capture = ScreenCaptureKitCapture(
            permissions: FakePermissions(screen: .granted, mic: .granted),
            deviceMonitor: deviceMonitor,
            streamFactory: { _, _ in MockSCStream() }
        )
        capture.deviceValidatorForTesting = {}
        try await capture.start(filter: .allSystemAudio)

        let sb1 = try makeTestSampleBuffer(pts: CMClockMakeHostTimeFromSystemUnits(1_000_000))
        capture.feedRawSample(sb1, of: .audio)
        capture.feedRawSample(sb1, of: .microphone)

        deviceMonitor.triggerChange()
        try? await Task.sleep(for: .milliseconds(650))

        let sb2 = try makeTestSampleBuffer(pts: CMClockMakeHostTimeFromSystemUnits(2_000_000))
        capture.feedRawSample(sb2, of: .audio)
        capture.feedRawSample(sb2, of: .microphone)

        try? await Task.sleep(for: .milliseconds(50))
        await capture.stop()

        var remoteCount = 0
        for await _ in capture.remoteAudio { remoteCount += 1 }
        XCTAssertGreaterThanOrEqual(remoteCount, 2)
    }

    // MARK: - R-A7: Configuration, VPIO, Fallback & RawPeakLevels

    private final class MockVPIOMicCapture: VPIOMicCapturing, @unchecked Sendable {
        let micAudio: AsyncStream<TimedBuffer>
        private let micContinuation: AsyncStream<TimedBuffer>.Continuation
        var nativeFormat: String? = "48000 Hz / 2 ch / Float32"
        var rawPeak: Float
        var channelPeaks: [Float]
        var callbackTimingSamples: [BufferTimingSample] = []
        var shouldThrowOnStart: Bool
        var stopCalled = false

        init(rawPeak: Float = 0.25, channelPeaks: [Float] = [0.25, 0.05], shouldThrowOnStart: Bool = false) {
            self.rawPeak = rawPeak
            self.channelPeaks = channelPeaks
            self.shouldThrowOnStart = shouldThrowOnStart
            var cont: AsyncStream<TimedBuffer>.Continuation!
            self.micAudio = AsyncStream(bufferingPolicy: .bufferingNewest(16)) { cont = $0 }
            self.micContinuation = cont
        }

        func setRawTimingHandler(_ handler: (@Sendable (BufferTimingSample) -> Void)?) {}

        func start() throws {
            if shouldThrowOnStart {
                throw ScribeError.deviceUnavailable("mock VPIO failure")
            }
            let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
            if let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160) {
                buf.frameLength = 160
                if let ch = buf.floatChannelData?[0] {
                    ch[0] = rawPeak
                }
                micContinuation.yield(TimedBuffer(buffer: buf, hostTime: 1_000_000))
            }
        }

        func stop() async {
            stopCalled = true
            micContinuation.finish()
        }
    }

    func testConfigurationDefaults() {
        let config = ScreenCaptureKitCapture.Configuration()
        XCTAssertTrue(config.excludesCurrentProcessAudio)
        XCTAssertTrue(config.captureMicrophone)
        XCTAssertEqual(config.micSource, .scstream)
        XCTAssertFalse(config.vpioDucking.enableAdvancedDucking)
        XCTAssertEqual(config.vpioDucking.duckingLevel, .min)
        XCTAssertEqual(config.vpioDucking.applyTiming, .beforePrepare)
    }

    func testVPIOMicSourceProducesMicAudioAndCachesChannelPeaksAfterStop() async throws {
        let mockVPIO = MockVPIOMicCapture(rawPeak: 0.35, channelPeaks: [0.35, 0.0, 0.12])
        let config = ScreenCaptureKitCapture.Configuration(
            excludesCurrentProcessAudio: true,
            captureMicrophone: true,
            micSource: .vpio
        )
        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: FakePermissions(screen: .granted, mic: .granted),
            streamFactory: { _, _ in MockSCStream() },
            vpioFactory: { _ in mockVPIO }
        )

        try await capture.start(filter: .allSystemAudio)
        XCTAssertEqual(capture.activeMicSource, .vpio)
        XCTAssertEqual(capture.vpioChannelPeaks, [0.35, 0.0, 0.12])

        try? await Task.sleep(for: .milliseconds(40))
        await capture.stop()

        XCTAssertTrue(mockVPIO.stopCalled)
        XCTAssertEqual(capture.vpioChannelPeaks, [0.35, 0.0, 0.12], "stop() 后仍应可读缓存的 vpioChannelPeaks")
        XCTAssertEqual(capture.rawPeakLevels.mic, 0.35, accuracy: 0.001)

        var micCount = 0
        for await _ in capture.micAudio { micCount += 1 }
        XCTAssertEqual(micCount, 1)
    }

    func testVPIOStartFailureFallsBackToSCStreamAndEmitsEvent() async throws {
        let failingVPIO = MockVPIOMicCapture(shouldThrowOnStart: true)
        let config = ScreenCaptureKitCapture.Configuration(micSource: .vpio)
        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: FakePermissions(screen: .granted, mic: .granted),
            streamFactory: { _, _ in MockSCStream() },
            vpioFactory: { _ in failingVPIO }
        )

        try await capture.start(filter: .allSystemAudio)
        XCTAssertEqual(capture.activeMicSource, .scstream)
        await capture.stop()

        var received: [CaptureEvent] = []
        for await event in capture.events {
            received.append(event)
        }
        let hasFallbackEvent = received.contains { event in
            if case .error(.deviceUnavailable(let msg)) = event {
                return msg.hasPrefix("VPIO mic capture failed, falling back to scstream: ")
            }
            return false
        }
        XCTAssertTrue(hasFallbackEvent, "VPIO 启动失败应回退 scstream 并发出对应 deviceUnavailable 事件")
    }

    func testRawPeakLevelsRecordsPreResamplingPeak() async throws {
        let capture = ScreenCaptureKitCapture(
            permissions: FakePermissions(screen: .granted, mic: .granted),
            streamFactory: { _, _ in MockSCStream() }
        )
        try await capture.start(filter: .allSystemAudio)

        let sb = try makeTestSampleBuffer(pts: CMClockMakeHostTimeFromSystemUnits(1_000_000), sampleValue: 0.42)
        capture.feedRawSample(sb, of: .audio)
        capture.feedRawSample(sb, of: .microphone)

        try? await Task.sleep(for: .milliseconds(50))
        await capture.stop()

        XCTAssertEqual(capture.rawPeakLevels.remote, 0.42, accuracy: 0.01)
        XCTAssertEqual(capture.rawPeakLevels.mic, 0.42, accuracy: 0.01)
    }
}

private let SCStreamErrorDomainName = SCStreamErrorDomain
