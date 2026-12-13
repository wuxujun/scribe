import AVFoundation
import Foundation
@testable import Scribe
import ScribeCapture
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import ScribeStorage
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
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker
        )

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
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker
        )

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
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    crosstalkConfiguration: CrosstalkFilterConfiguration(isEnabled: false)
                )
            },
            permissionChecker: checker
        )

        await model.start()

        // 等待 final 片段到达并原位替换（单路无对端输入时需等待 C-2 沉默超时 4.0s + 容忍窗口 1.5s 后冲刷）
        try await waitForCondition(timeoutSeconds: 6.5) {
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

    /// 验证点击开始录制时，若缺少权限则自动弹出引导窗口且不启动会话。
    func testStartWithoutPermissionsOpensGuideWindow() async throws {
        let checker = MockPermissionChecker(screenRecording: .notDetermined, microphone: .granted)
        let windowManager = MockPermissionsWindowManager()
        var factoryCalled = false

        let model = AppModel(
            sessionManagerFactory: {
                factoryCalled = true
                fatalError("Should not create session manager when permissions are missing")
            },
            permissionChecker: checker,
            windowManager: windowManager
        )

        await model.start()

        XCTAssertFalse(factoryCalled, "缺少权限时不得调用 SessionManager 工厂")
        XCTAssertEqual(model.permissionAlertKind, .screenRecording)
        XCTAssertEqual(model.sessionState, .idle)
        XCTAssertEqual(windowManager.showCallCount, 1, "必须自动弹出权限引导窗口")
    }

    /// 验证应用启动初检缺少权限时自动唤起引导窗口。
    func testCheckInitialPermissionsOpensGuideWhenMissing() {
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .notDetermined)
        let windowManager = MockPermissionsWindowManager()

        let model = AppModel(
            permissionChecker: checker,
            windowManager: windowManager
        )

        model.checkInitialPermissions()

        XCTAssertEqual(model.permissionAlertKind, .microphone)
        XCTAssertEqual(windowManager.showCallCount, 1)
    }

    /// 验证应用启动初检全部授权时不弹出引导窗口。
    func testCheckInitialPermissionsDoesNotOpenGuideWhenAllGranted() {
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let windowManager = MockPermissionsWindowManager()

        let model = AppModel(
            permissionChecker: checker,
            windowManager: windowManager
        )

        model.checkInitialPermissions()

        XCTAssertNil(model.permissionAlertKind)
        XCTAssertEqual(windowManager.showCallCount, 0)
    }

    /// 验证运行中启动层遇到 permissionDenied 抛出时显示权限提示、打开引导窗口且回到 idle。
    func testStartPermissionDenied() async throws {
        let capture = MockCaptureService(startError: .permissionDenied(.screenRecording))
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let windowManager = MockPermissionsWindowManager()

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker,
            windowManager: windowManager
        )

        await model.start()

        try await waitForCondition {
            model.permissionAlertKind == .screenRecording && model.sessionState == .idle
        }

        XCTAssertEqual(model.permissionAlertKind, .screenRecording)
        XCTAssertEqual(model.sessionState, .idle)
        XCTAssertTrue(model.canStart)
        XCTAssertGreaterThanOrEqual(windowManager.showCallCount, 1)
    }

    /// 验证运行中收到 permissionLost 事件时显示权限提示、打开引导窗口并正常结束收尾。
    func testRuntimePermissionLostEvent() async throws {
        let capture = MockCaptureService(script: [
            .event(.permissionLost(PermissionStatus(screenRecording: .denied, microphone: .granted)))
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let windowManager = MockPermissionsWindowManager()

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker,
            windowManager: windowManager
        )

        await model.start()

        try await waitForCondition {
            model.permissionAlertKind == .screenRecording && model.sessionState == .idle
        }

        XCTAssertEqual(model.permissionAlertKind, .screenRecording)
        XCTAssertEqual(model.sessionState, .idle)
        XCTAssertGreaterThanOrEqual(windowManager.showCallCount, 1)
    }

    /// 验证录制中启动崩溃恢复检测时，会排除当前活跃录制会话（activeSessionId）。
    func testStartupCrashRecoveryCheckExcludesActiveRecordingSession() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker
        )

        await model.start()
        try await waitForCondition {
            model.sessionState == .recording && model.currentSessionRecord != nil
        }

        let activeID = try XCTUnwrap(model.activeSessionId)
        XCTAssertEqual(model.historyViewModel.activeSessionId, activeID)

        await model.performStartupCrashRecoveryCheck()
        XCTAssertFalse(model.historyViewModel.visibleUnfinishedSessions.contains(where: { $0.id == activeID }))

        await model.stop()
        try await waitForCondition {
            model.sessionState == .idle
        }
        await model.waitForPendingPersistence()
        XCTAssertNil(model.activeSessionId)
    }

    /// 验证收到 `.noTargetAppsRunning` 时显示非错误等待提示且会话状态不变，收到 `.deviceChanged` 后提示消失。
    func testNoTargetAppsRunningNoticeAndDeviceChangedClearsNotice() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let db = try ScribeDatabase.inMemory()
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: EmptyMicrophoneDeviceProvider(),
            runningApplicationProvider: StubRunningAppProvider(apps: [
                ShareableApplication(bundleIdentifier: "com.example.meeting", applicationName: "示例会议", processID: 201)
            ]),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        await store.refreshRunningApplications()
        store.captureScopeMode = .selectedApps
        store.captureTargetBundleIDs = ["com.tencent.meeting", "us.zoom.xos", "com.example.meeting", "com.unknown.app"]

        let model = AppModel(
            configuredSessionManagerFactory: { snapshot in
                XCTAssertEqual(
                    snapshot.captureFilter,
                    .apps(bundleIDs: ["com.tencent.meeting", "us.zoom.xos", "com.example.meeting", "com.unknown.app"])
                )
                return (SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote), nil)
            },
            settingsStore: store,
            permissionChecker: checker,
            subtitleViewModel: SubtitleViewModel(),
            subtitleWindowManager: MockSubtitleWindowManager()
        )

        await model.start()
        try await waitForCondition {
            model.sessionState == .recording
        }
        XCTAssertEqual(
            capture.lastFilter,
            .apps(bundleIDs: ["com.tencent.meeting", "us.zoom.xos", "com.example.meeting", "com.unknown.app"])
        )

        // 1. 发出 .noTargetAppsRunning：菜单栏与字幕窗显示非错误提示，会话保持录制状态
        capture.push(.event(.noTargetAppsRunning(bundleIDs: [
            "com.tencent.meeting",
            "us.zoom.xos",
            "com.example.meeting",
            "com.unknown.app"
        ])))

        let expectedNotice = "等待目标应用启动:腾讯会议、Zoom、示例会议、com.unknown.app"
        try await waitForCondition {
            model.waitingForTargetAppsNotice == expectedNotice
                && model.subtitleViewModel.waitingForTargetAppsNotice == expectedNotice
        }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.sessionState, .recording)

        // 2. 发出 .deviceChanged：提示消失，会话仍保持录制状态
        capture.push(.event(.deviceChanged))
        try await waitForCondition {
            model.waitingForTargetAppsNotice == nil && model.subtitleViewModel.waitingForTargetAppsNotice == nil
        }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.sessionState, .recording)

        await model.stop()
        try await waitForCondition {
            model.sessionState == .idle
        }
    }
}

private struct EmptyMicrophoneDeviceProvider: MicrophoneDeviceProviding {
    func availableMicrophones() -> [MicrophoneDevice] { [] }
}

private struct StubRunningAppProvider: RunningApplicationProviding {
    let apps: [ShareableApplication]
    func availableApplications(includeIcons: Bool) async throws -> [ShareableApplication] { apps }
}
