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

        let expectedNames = [
            AppFilterPreset.meetingPresets.first(where: { $0.id == "腾讯会议" })?.localizedName ?? "腾讯会议",
            "Zoom",
            "示例会议",
            "com.unknown.app",
        ].joined(separator: "、")
        let expectedNotice = String(
            format: NSLocalizedString("系统声音:等待 %@…(麦克风仍在录制)", comment: ""),
            expectedNames
        )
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

    /// F-12: start 遇到 CancellationError（含 .underlying("CancellationError...")）时不提示 errorMessage。
    func testStartCancellationDoesNotPresentError() async {
        let capture = MockCaptureService(startError: ScribeError.underlying("CancellationError()"))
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
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.sessionState, .idle)
    }

    /// F-12: 同一会话中相同根因的错误（如 runtime error 与 track error）去重，只提示一次；
    /// 且暂停或用户停止期间的单路异常被忽略。
    func testSessionErrorDeduplicationAndPausedTrackErrorIgnored() async throws {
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
        try await waitForCondition { model.sessionState == .recording }

        // 1. 先通过 errors 流或 capture 事件触发一次设备不可用错误，再由 meTrack 抛出同一根因错误应被去重
        capture.push(.event(.error(.deviceUnavailable("Built-in Mic"))))
        try await waitForCondition { model.errorMessage != nil }

        me.fail(ScribeError.deviceUnavailable("Built-in Mic"))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(model.meTrackErrorMessage, "同会话内相同根因错误应去重，不再重复写入 trackErrorMessage")

        // 2. 暂停后 remote 抛出不同错误也应被忽略
        await model.pause()
        try await waitForCondition { model.sessionState == .paused }
        remote.fail(ScribeError.engineUnavailable(.whisper))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(model.remoteTrackErrorMessage, "暂停期间的单路异常应被忽略")

        await model.stop()
        try await waitForCondition { model.sessionState == .idle }
    }

    /// F-13: 未选择任何应用时开始录制，应持续提示「未选择应用,仅录制麦克风」，且不被 .deviceChanged 清除。
    func testEmptySelectedAppsScopeShowsPersistentNotice() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let settings = SettingsStore(repository: nil)
        settings.captureScopeMode = .selectedApps
        settings.captureTargetBundleIDs = []
        XCTAssertTrue(settings.isSelectedAppsScopeEmpty)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            settingsStore: settings,
            permissionChecker: checker
        )

        await model.start()
        try await waitForCondition {
            model.sessionState == .recording
        }

        let expectedNotice = NSLocalizedString("未选择应用,仅录制麦克风", comment: "")
        XCTAssertEqual(model.waitingForTargetAppsNotice, expectedNotice)
        XCTAssertEqual(model.subtitleViewModel.waitingForTargetAppsNotice, expectedNotice)

        capture.push(.event(.deviceChanged))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.waitingForTargetAppsNotice, expectedNotice)
        XCTAssertEqual(model.subtitleViewModel.waitingForTargetAppsNotice, expectedNotice)

        await model.stop()
        try await waitForCondition { model.sessionState == .idle }
    }

    /// F-14: VPIO 回退到 scstream 的通知（CaptureEvent.error 与 runtime errors）均不向用户提示错误。
    func testMicSourceFallbackEventAndRuntimeErrorDoNotShowError() async throws {
        let fallbackError = ScribeError.deviceUnavailable("VPIO mic capture failed, falling back to scstream: AudioUnit err=-1")
        XCTAssertTrue(AppModel.isMicSourceFallback(fallbackError))
        XCTAssertFalse(AppModel.isMicSourceFallback(.deviceUnavailable("Built-in Mic")))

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
        try await waitForCondition { model.sessionState == .recording }

        capture.push(.event(.error(fallbackError)))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(model.errorMessage)

        await model.stop()
        try await waitForCondition { model.sessionState == .idle }
    }

    /// F-15: resolveMicSource（自检覆盖优先）与快照 speakerEchoSuppression && !isWearingHeadphones。
    func testResolveMicSourceAndSpeakerEchoSuppressionSnapshot() {
        let store = SettingsStore(repository: nil)
        XCTAssertFalse(store.speakerEchoSuppression)
        XCTAssertFalse(store.makeSessionConfiguration().speakerEchoSuppression)

        store.speakerEchoSuppression = true
        store.isWearingHeadphones = false
        let snapOn = store.makeSessionConfiguration()
        XCTAssertTrue(snapOn.speakerEchoSuppression)
        XCTAssertEqual(AppModel.resolveMicSource(snapshot: snapOn, override: nil), .vpio)
        XCTAssertEqual(AppModel.resolveMicSource(snapshot: snapOn, override: .scstream), .scstream)

        // 戴耳机时快照关闭 speakerEchoSuppression，但原值保持不变且自检覆盖仍优先
        store.isWearingHeadphones = true
        let snapHeadphones = store.makeSessionConfiguration()
        XCTAssertTrue(store.speakerEchoSuppression)
        XCTAssertFalse(snapHeadphones.speakerEchoSuppression)
        XCTAssertEqual(AppModel.resolveMicSource(snapshot: snapHeadphones, override: nil), .scstream)
        XCTAssertEqual(AppModel.resolveMicSource(snapshot: snapHeadphones, override: .vpio), .vpio)
    }

    /// F-14 / F-15: VPIO 回退事件不弹任何用户错误/权限/等待/单路提示，标记 isMicSourceFallbackActive，
    /// 但非回退前缀的 deviceUnavailable 仍正常提示。
    func testMicSourceFallbackSetsFallbackFlagSuppressesAlertsAndOtherDeviceUnavailableStillPresents() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let settings = SettingsStore(repository: nil)
        settings.speakerEchoSuppression = true
        settings.isWearingHeadphones = false

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            settingsStore: settings,
            permissionChecker: checker
        )

        await model.start()
        try await waitForCondition { model.sessionState == .recording }
        XCTAssertTrue(model.isSpeakerEchoSuppressionActive)
        XCTAssertFalse(model.isMicSourceFallbackActive)

        let fallbackError = ScribeError.deviceUnavailable("VPIO mic capture failed, falling back to scstream: -10877")
        capture.push(.event(.error(fallbackError)))
        try await waitForCondition { model.isMicSourceFallbackActive }

        XCTAssertFalse(model.isSpeakerEchoSuppressionActive)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.permissionAlertKind)
        XCTAssertNil(model.waitingForTargetAppsNotice)
        XCTAssertNil(model.meTrackErrorMessage)
        XCTAssertNil(model.remoteTrackErrorMessage)

        // 非回退前缀的 deviceUnavailable 仍正常提示
        capture.push(.event(.error(.deviceUnavailable("Built-in Mic disconnected"))))
        try await waitForCondition { model.errorMessage != nil }

        await model.stop()
        try await waitForCondition { model.sessionState == .idle }
    }

    /// F-12: resume 取消以及单路取消错误不产生 meTrackErrorMessage / remoteTrackErrorMessage / errorMessage。
    func testResumeAndTrackCancellationDoNotPresentErrors() async throws {
        let baseCapture = MockCaptureService()
        let resumeCancellingCapture = ResumeThrowingCaptureService(
            underlying: baseCapture,
            resumeError: CancellationError()
        )
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: resumeCancellingCapture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker
        )

        await model.start()
        try await waitForCondition { model.sessionState == .recording }

        // 单路取消不提示
        me.fail(ScribeError.underlying("CancellationError()"))
        remote.fail(ScribeError.underlying("CancellationError: remote cancelled"))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertNil(model.meTrackErrorMessage)
        XCTAssertNil(model.remoteTrackErrorMessage)
        XCTAssertNil(model.errorMessage)

        // pause -> resume 遇 CancellationError 不提示
        await model.pause()
        try await waitForCondition { model.sessionState == .paused }
        await model.resume()
        XCTAssertNil(model.errorMessage)

        await model.stop()
        try await waitForCondition { model.sessionState == .idle }
    }

    /// F-12: 用户主动停止时，单路以普通错误结束也不提示。
    func testUserStopIgnoresRegularTrackError() async throws {
        let baseCapture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let capture = ResumeThrowingCaptureService(
            underlying: baseCapture,
            onStop: {
                me.fail(ScribeError.engineUnavailable(.whisper))
                remote.fail(ScribeError.deviceUnavailable("Built-in Mic"))
            }
        )
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: checker
        )

        await model.start()
        try await waitForCondition { model.sessionState == .recording }

        await model.stop()
        try await waitForCondition { model.sessionState == .idle }
        XCTAssertNil(model.meTrackErrorMessage)
        XCTAssertNil(model.remoteTrackErrorMessage)
    }

    /// F-12: 新会话清空去重记录，同一根因错误在新会话可重新提示。
    func testNewSessionClearsErrorDeduplicationAndRePresentsSameError() async throws {
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        var captures: [MockCaptureService] = []
        let model = AppModel(
            sessionManagerFactory: {
                let capture = MockCaptureService()
                captures.append(capture)
                return SessionManager(
                    captureService: capture,
                    meTranscriber: MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me)),
                    remoteTranscriber: MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
                )
            },
            permissionChecker: checker
        )

        // 会话 1
        await model.start()
        try await waitForCondition { model.sessionState == .recording }
        captures[0].push(.event(.error(.deviceUnavailable("Built-in Mic"))))
        try await waitForCondition { model.errorMessage != nil }
        await model.stop()
        try await waitForCondition { model.sessionState == .idle }

        // 会话 2：同根因错误应重新提示
        await model.start()
        try await waitForCondition { model.sessionState == .recording }
        XCTAssertNil(model.errorMessage)
        captures[1].push(.event(.error(.deviceUnavailable("Built-in Mic"))))
        try await waitForCondition { model.errorMessage != nil }

        await model.stop()
        try await waitForCondition { model.sessionState == .idle }
    }

    /// F-13: allSystemAudio 模式下开始录制不显示等待应用或空选提示。
    func testAllSystemAudioScopeHasNoWaitingNotice() async throws {
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let settings = SettingsStore(repository: nil)
        settings.captureScopeMode = .allSystemAudio
        settings.captureTargetBundleIDs = []
        XCTAssertFalse(settings.isSelectedAppsScopeEmpty)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            settingsStore: settings,
            permissionChecker: checker
        )

        await model.start()
        try await waitForCondition { model.sessionState == .recording }
        XCTAssertNil(model.waitingForTargetAppsNotice)
        XCTAssertNil(model.subtitleViewModel.waitingForTargetAppsNotice)

        await model.stop()
        try await waitForCondition { model.sessionState == .idle }
    }
}

private final class ResumeThrowingCaptureService: AudioCaptureService, @unchecked Sendable {
    private let underlying: MockCaptureService
    private let resumeError: Error?
    private let onStop: (@Sendable () -> Void)?

    init(
        underlying: MockCaptureService,
        resumeError: Error? = nil,
        onStop: (@Sendable () -> Void)? = nil
    ) {
        self.underlying = underlying
        self.resumeError = resumeError
        self.onStop = onStop
    }

    var remoteAudio: AsyncStream<TimedBuffer> { underlying.remoteAudio }
    var micAudio: AsyncStream<TimedBuffer> { underlying.micAudio }
    var events: AsyncStream<CaptureEvent> { underlying.events }
    var levels: AsyncStream<AudioLevels> { underlying.levels }

    func start(filter: CaptureFilter) async throws {
        try await underlying.start(filter: filter)
    }

    func pause() async {
        await underlying.pause()
    }

    func resume() async throws {
        if let resumeError {
            throw resumeError
        }
        try await underlying.resume()
    }

    func stop() async {
        onStop?()
        await underlying.stop()
    }
}

private struct EmptyMicrophoneDeviceProvider: MicrophoneDeviceProviding {
    func availableMicrophones() -> [MicrophoneDevice] { [] }
}

private struct StubRunningAppProvider: RunningApplicationProviding {
    let apps: [ShareableApplication]
    func availableApplications(includeIcons: Bool) async throws -> [ShareableApplication] { apps }
}
