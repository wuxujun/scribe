import AVFoundation
import Foundation
@testable import Scribe
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import XCTest

@MainActor
final class AppModelTests: XCTestCase {

    /// 辅助方法：轮询等待直到满足条件或超时。
    private func waitForCondition(
        timeoutSeconds: TimeInterval = 3.0,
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

    /// 验证开始 → 暂停 → 继续 → 停止完整生命周期与状态转换。
    func testStartPauseResumeStopLifecycle() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let model = AppModel(sessionManagerFactory: {
            SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
        })

        XCTAssertEqual(model.sessionState, .idle)
        XCTAssertTrue(model.canStart)

        // 1. 开始
        await model.start()
        try await waitForCondition {
            model.sessionState == .recording
        }
        XCTAssertTrue(model.isRecording)
        XCTAssertFalse(model.isPaused)

        // 2. 暂停
        await model.pause()
        try await waitForCondition {
            model.sessionState == .paused
        }
        XCTAssertTrue(model.isPaused)
        XCTAssertFalse(model.isRecording)

        // 3. 继续
        await model.resume()
        try await waitForCondition {
            model.sessionState == .recording
        }
        XCTAssertTrue(model.isRecording)

        // 4. 停止
        await model.stop()
        try await waitForCondition {
            model.sessionState == .idle
        }
        XCTAssertEqual(model.sessionState, .idle)
        XCTAssertNil(model.currentSessionManager)
    }

    /// 验证电平随 Mock 推送实时变化与归一化换算。
    func testLevelsUpdate() async throws {
        let expectedLevels = AudioLevels(remote: 0.65, mic: 0.82, hostTime: 42)
        let capture = MockCaptureService(script: [
            .levels(expectedLevels)
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let model = AppModel(sessionManagerFactory: {
            SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
        })

        await model.start()
        try await waitForCondition {
            abs(model.levels.remote - 0.65) < 0.001 && abs(model.levels.mic - 0.82) < 0.001
        }

        XCTAssertEqual(Float(model.levels.remote), 0.65, accuracy: 0.001)
        XCTAssertEqual(Float(model.levels.mic), 0.82, accuracy: 0.001)

        // 验证 LevelDisplay 换算
        XCTAssertGreaterThan(LevelDisplay.rmsToDBFS(0.82), LevelDisplay.rmsToDBFS(0.65))
        XCTAssertGreaterThan(LevelDisplay.normalizedProgress(0.82), 0.5)

        await model.stop()
    }

    /// 验证 volatile → final 原位替换更新（稳定 id）。
    func testSegmentVolatileToFinalInPlaceUpdate() async throws {
        let sharedID = UUID()
        let volatileSegment = Segment(
            id: sharedID,
            speaker: .me,
            start: 1.0,
            end: 2.0,
            text: "正在说话",
            isFinal: false
        )
        let finalSegment = Segment(
            id: sharedID,
            speaker: .me,
            start: 1.0,
            end: 2.8,
            text: "正在说话的内容已确定",
            isFinal: true
        )

        let buffer1 = TimedBuffer.silence(frames: 1600, hostTime: 100)
        let buffer2 = TimedBuffer.silence(frames: 1600, hostTime: 200)

        let capture = MockCaptureService(script: [
            .mic(buffer1),
            .mic(buffer2)
        ])
        let me = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .me),
            script: [volatileSegment, finalSegment]
        )
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let model = AppModel(sessionManagerFactory: {
            SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
        })

        await model.start()

        // 等待 final 片段到达并原位替换
        try await waitForCondition {
            model.recentSegments.count == 1 && model.recentSegments.first?.isFinal == true
        }

        guard let current = model.recentSegments.first else {
            XCTFail("recentSegments should have at least 1 segment")
            return
        }
        XCTAssertEqual(current.id, sharedID)
        XCTAssertEqual(current.text, "正在说话的内容已确定")
        XCTAssertTrue(current.isFinal)
        XCTAssertEqual(model.recentSegments.count, 1, "同一 id 的片段必须原位更新，不得重复追加")

        await model.stop()
    }

    /// 验证启动时遇到 permissionDenied 抛出时显示权限提示且回到 idle。
    func testStartPermissionDenied() async throws {
        let capture = MockCaptureService(startError: .permissionDenied(.screenRecording))
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let model = AppModel(sessionManagerFactory: {
            SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
        })

        await model.start()

        try await waitForCondition {
            model.permissionAlertKind == .screenRecording && model.sessionState == .idle
        }

        XCTAssertEqual(model.permissionAlertKind, .screenRecording)
        XCTAssertEqual(model.sessionState, .idle)
        XCTAssertTrue(model.canStart)
    }

    /// 验证运行中收到 permissionLost 事件时显示权限提示并正常结束收尾。
    func testRuntimePermissionLostEvent() async throws {
        let capture = MockCaptureService(script: [
            .event(.permissionLost(PermissionStatus(screenRecording: .denied, microphone: .granted)))
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))

        let model = AppModel(sessionManagerFactory: {
            SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
        })

        await model.start()

        try await waitForCondition {
            model.permissionAlertKind == .screenRecording && model.sessionState == .idle
        }

        XCTAssertEqual(model.permissionAlertKind, .screenRecording)
        XCTAssertEqual(model.sessionState, .idle)
    }
}
