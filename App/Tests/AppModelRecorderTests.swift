import AVFoundation
import Foundation
@testable import Scribe
import ScribeCapture
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import XCTest

@MainActor
final class AppModelRecorderTests: XCTestCase {

    /// 辅助方法：轮询等待直到满足条件或超时。
    private func waitForCondition(
        timeoutSeconds: TimeInterval = 4.0,
        intervalNanoseconds: UInt64 = 20_000_000,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: intervalNanoseconds)
        }
        XCTFail("Timed out waiting for condition after \(timeoutSeconds)s")
    }

    /// 验证会话完整生命周期中 SessionRecorder 的 begin、record（仅 final）、end 调用。
    func testSessionRecorderLifecycleAndFiltering() async throws {
        let recorder = MockSessionRecorder()
        let sharedID = UUID()

        let volatileSegment = Segment(
            id: sharedID,
            speaker: .remote,
            start: 1.0,
            end: 2.0,
            text: "正在说话",
            isFinal: false
        )
        let finalSegment = Segment(
            id: sharedID,
            speaker: .remote,
            start: 1.0,
            end: 2.8,
            text: "对方说话内容已确定",
            isFinal: true
        )

        let buffer1 = TimedBuffer.silence(frames: 1600, hostTime: 100)
        let buffer2 = TimedBuffer.silence(frames: 1600, hostTime: 200)

        let capture = MockCaptureService(script: [
            .remote(buffer1),
            .remote(buffer2)
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .remote),
            script: [volatileSegment, finalSegment]
        )
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let subtitleVM = SubtitleViewModel(maxSegmentsCount: 20)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker,
            subtitleViewModel: subtitleVM,
            sessionRecorder: recorder
        )

        // 1. 开始会话
        await model.start()
        try await waitForCondition {
            model.sessionState == .recording
        }

        // 验证 begin 已被调用且 activeSession 存在
        try await waitForCondition {
            recorder.beginCount == 1 && recorder.activeSession != nil
        }
        XCTAssertEqual(recorder.beginCount, 1)
        XCTAssertNotNil(recorder.activeSession?.id)

        // 2. 等待 final 片段冲刷到达
        try await waitForCondition(timeoutSeconds: 6.5) {
            recorder.recordedSegments.count == 1 && subtitleVM.segments.count == 1
        }

        // 验证只记录了 final 片段，非 final volatile 未被记录
        XCTAssertEqual(recorder.recordedSegments.count, 1)
        XCTAssertEqual(recorder.recordedSegments.first?.text, "对方说话内容已确定")
        XCTAssertTrue(recorder.recordedSegments.first?.isFinal ?? false)

        // 验证 subtitleViewModel 同时接收并原位展示了该片段
        XCTAssertEqual(subtitleVM.segments.count, 1)
        XCTAssertEqual(subtitleVM.segments.first?.text, "对方说话内容已确定")

        // 3. 停止会话
        await model.stop()
        try await waitForCondition {
            model.sessionState == .idle && recorder.endCount == 1
        }

        // 验证会话结束时 recorder 收到 end
        XCTAssertEqual(recorder.endCount, 1)
        XCTAssertNotNil(recorder.endedAt)
    }

    /// 验证 sessionRecorder 为 nil 时 AppModel 正常运作不崩溃。
    func testAppModelWorksWithoutRecorder() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker,
            sessionRecorder: nil
        )

        await model.start()
        try await waitForCondition {
            model.sessionState == .recording
        }

        await model.stop()
        try await waitForCondition {
            model.sessionState == .idle
        }
    }

    /// F-10: 串音去重事后撤回已落盘的 final 片段时，应从内存映射移除并经同一串行队列调用 recorder.deleteSegment(id:)。
    func testRetractedFinalSegmentDeletesFromRecorder() async throws {
        let recorder = MockSessionRecorder()
        let meID = UUID()
        let remoteID = UUID()

        let meSegment = Segment(
            id: meID,
            speaker: .me,
            start: 1.0,
            end: 2.0,
            text: "今天我们讨论一下项目进度",
            isFinal: true
        )
        let remoteSegment = Segment(
            id: remoteID,
            speaker: .remote,
            start: 1.05,
            end: 2.05,
            text: "今天我们讨论一下项目进度",
            isFinal: true
        )

        let capture = MockCaptureService(script: [
            .mic(TimedBuffer.silence(frames: 1600, hostTime: 100)),
            .remote(TimedBuffer.silence(frames: 1600, hostTime: 200)),
        ])
        let me = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .me),
            script: [meSegment]
        )
        let remote = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .remote),
            script: [remoteSegment]
        )
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    crosstalkConfiguration: CrosstalkFilterConfiguration(isEnabled: true)
                )
            },
            permissionChecker: checker,
            sessionRecorder: recorder
        )

        await model.start()
        try await waitForCondition(timeoutSeconds: 6.5) {
            recorder.recordedSegments.contains(where: { $0.id == remoteID })
        }

        await model.stop()
        await model.waitForPendingPersistence()

        XCTAssertNil(model.mergedFinalSegmentsByID[meID])
        XCTAssertNotNil(model.mergedFinalSegmentsByID[remoteID])
        XCTAssertFalse(recorder.recordedSegments.contains(where: { $0.id == meID }))
        XCTAssertTrue(recorder.recordedSegments.contains(where: { $0.id == remoteID }))
    }
}
