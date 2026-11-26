import AppKit
import Foundation
@testable import Scribe
import ScribeCapture
import ScribeCore
import XCTest

/// 测试替身：记录调用顺序，不真正重启进程。
@MainActor
final class CallLog {
    var events: [String] = []
}

@MainActor
final class SpyRelauncher: AppRelaunching {
    private(set) var relaunchCount = 0
    let log: CallLog?

    init(log: CallLog? = nil) {
        self.log = log
    }

    func relaunch() {
        relaunchCount += 1
        log?.events.append("relaunch")
    }
}

@MainActor
final class SpySessionController: RecordingSessionControlling {
    var hasActiveSession: Bool
    private(set) var stopCount = 0
    let log: CallLog

    init(hasActiveSession: Bool, log: CallLog) {
        self.hasActiveSession = hasActiveSession
        self.log = log
    }

    func stopSessionForRestart() async {
        stopCount += 1
        log.events.append("stop")
        hasActiveSession = false
    }
}

/// F-3「授权后需重启」提示、重新启动流程与 KI-3 ad-hoc 开发提示。
@MainActor
final class PermissionsRestartTests: XCTestCase {

    // MARK: - 重启提示

    /// 已请求过授权（请求授权按钮）+ 回到前台 + 仍未授权 → 显示重启提示。
    func testRestartHintShownAfterRequestAndBecomeActiveWhileNotGranted() {
        let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .granted)
        let vm = PermissionsGuideViewModel(checker: mock, relauncher: SpyRelauncher())

        vm.requestScreenCapture()
        XCTAssertFalse(vm.showsRestartHint, "尚未回到前台，不应提示")

        vm.handleAppDidBecomeActive()
        XCTAssertTrue(vm.hasRequestedScreenRecording)
        XCTAssertTrue(vm.showsRestartHint)
    }

    /// 打开系统设置同样视为「已请求过」。
    func testRestartHintShownAfterOpeningSystemSettings() {
        let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .granted)
        let vm = PermissionsGuideViewModel(checker: mock, relauncher: SpyRelauncher())

        vm.openSystemSettings(for: .screenRecording)
        vm.handleAppDidBecomeActive()
        XCTAssertTrue(vm.showsRestartHint)
    }

    /// 未请求过授权时回到前台不提示。
    func testNoRestartHintWithoutPriorRequest() {
        let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .granted)
        let vm = PermissionsGuideViewModel(checker: mock, relauncher: SpyRelauncher())

        vm.handleAppDidBecomeActive()
        XCTAssertFalse(vm.showsRestartHint)
    }

    /// 仅打开麦克风设置不算请求屏幕录制。
    func testOpeningMicrophoneSettingsDoesNotTriggerRestartHint() {
        let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .denied)
        let vm = PermissionsGuideViewModel(checker: mock, relauncher: SpyRelauncher())

        vm.openSystemSettings(for: .microphone)
        vm.handleAppDidBecomeActive()
        XCTAssertFalse(vm.showsRestartHint)
    }

    /// 回到前台时已授权则不提示；之前显示过的提示在授权后清除。
    func testRestartHintClearedOnceGranted() {
        let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .granted)
        let vm = PermissionsGuideViewModel(checker: mock, relauncher: SpyRelauncher())

        vm.requestScreenCapture()
        vm.handleAppDidBecomeActive()
        XCTAssertTrue(vm.showsRestartHint)

        mock.screenRecording = .granted
        vm.handleAppDidBecomeActive()
        XCTAssertFalse(vm.showsRestartHint)
    }

    /// didBecomeActive 通知驱动提示（与自动刷新机制集成）。
    func testDidBecomeActiveNotificationShowsRestartHint() async throws {
        let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .granted)
        let vm = PermissionsGuideViewModel(checker: mock, relauncher: SpyRelauncher())
        vm.startAutoRefresh()
        defer { vm.stopAutoRefresh() }

        vm.openSystemSettings(for: .screenRecording)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)

        let deadline = Date().addingTimeInterval(2.0)
        while !vm.showsRestartHint && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(vm.showsRestartHint)
    }

    // MARK: - 重新启动流程

    /// 录制中点击重启：先确认，再调用 stop，最后 relaunch。
    func testRestartWhileRecordingStopsSessionBeforeRelaunch() async {
        let log = CallLog()
        let controller = SpySessionController(hasActiveSession: true, log: log)
        let relauncher = SpyRelauncher(log: log)
        var confirmCount = 0
        let vm = PermissionsGuideViewModel(
            checker: MockPermissionChecker(),
            relauncher: relauncher,
            sessionController: controller,
            confirmStopRecording: {
                confirmCount += 1
                log.events.append("confirm")
                return true
            }
        )

        await vm.restartApp()

        XCTAssertEqual(confirmCount, 1)
        XCTAssertEqual(controller.stopCount, 1)
        XCTAssertEqual(relauncher.relaunchCount, 1)
        XCTAssertEqual(log.events, ["confirm", "stop", "relaunch"])
        XCTAssertFalse(vm.isRestarting)
    }

    /// 录制中用户取消确认：不停止、不重启。
    func testRestartWhileRecordingCancelledDoesNothing() async {
        let log = CallLog()
        let controller = SpySessionController(hasActiveSession: true, log: log)
        let relauncher = SpyRelauncher(log: log)
        let vm = PermissionsGuideViewModel(
            checker: MockPermissionChecker(),
            relauncher: relauncher,
            sessionController: controller,
            confirmStopRecording: { false }
        )

        await vm.restartApp()

        XCTAssertEqual(controller.stopCount, 0)
        XCTAssertEqual(relauncher.relaunchCount, 0)
    }

    /// 未录制时直接重启，不弹确认、不调用 stop。
    func testRestartWhileIdleSkipsConfirmAndStop() async {
        let log = CallLog()
        let controller = SpySessionController(hasActiveSession: false, log: log)
        let relauncher = SpyRelauncher(log: log)
        var confirmCount = 0
        let vm = PermissionsGuideViewModel(
            checker: MockPermissionChecker(),
            relauncher: relauncher,
            sessionController: controller,
            confirmStopRecording: {
                confirmCount += 1
                return true
            }
        )

        await vm.restartApp()

        XCTAssertEqual(confirmCount, 0)
        XCTAssertEqual(controller.stopCount, 0)
        XCTAssertEqual(log.events, ["relaunch"])
    }

    /// AppModel 作为会话控制：录制中重启走 stop 路径并等待落盘（recorder.end 完成）后才 relaunch。
    func testAppModelStopsAndFlushesBeforeRelaunch() async {
        let recorder = MockSessionRecorder()
        let model = AppModel(
            previewState: .recording,
            windowManager: MockPermissionsWindowManager(),
            sessionRecorder: recorder
        )
        XCTAssertTrue(model.hasActiveSession)

        let relauncher = SpyRelauncher()
        let vm = PermissionsGuideViewModel(
            checker: MockPermissionChecker(),
            relauncher: relauncher,
            sessionController: model,
            confirmStopRecording: { true }
        )

        await vm.restartApp()

        XCTAssertEqual(recorder.endCount, 1, "重启前应已完成会话落盘收尾")
        XCTAssertEqual(relauncher.relaunchCount, 1)
    }

    /// AppModel 空闲时没有活动会话。
    func testAppModelIdleHasNoActiveSession() {
        let model = AppModel(previewState: .idle, windowManager: MockPermissionsWindowManager())
        XCTAssertFalse(model.hasActiveSession)
    }

    // MARK: - ad-hoc 开发提示

    /// 判定函数：只有 Debug 且确认为 ad-hoc 时显示；读取失败（nil）不显示。
    func testAdHocHintDecision() {
        XCTAssertTrue(PermissionsGuideViewModel.shouldShowAdHocSigningHint(isAdHocSigned: true, isDebugBuild: true))
        XCTAssertFalse(PermissionsGuideViewModel.shouldShowAdHocSigningHint(isAdHocSigned: true, isDebugBuild: false))
        XCTAssertFalse(PermissionsGuideViewModel.shouldShowAdHocSigningHint(isAdHocSigned: false, isDebugBuild: true))
        XCTAssertFalse(PermissionsGuideViewModel.shouldShowAdHocSigningHint(isAdHocSigned: nil, isDebugBuild: true))
    }

    /// 视图模型的提示只在 DEBUG 编译条件下出现。
    func testAdHocHintFollowsDebugCompilationCondition() {
        let adHoc = PermissionsGuideViewModel(
            checker: MockPermissionChecker(),
            relauncher: SpyRelauncher(),
            adHocSigningInspector: { true }
        )
        let signed = PermissionsGuideViewModel(
            checker: MockPermissionChecker(),
            relauncher: SpyRelauncher(),
            adHocSigningInspector: { false }
        )
        let unknown = PermissionsGuideViewModel(
            checker: MockPermissionChecker(),
            relauncher: SpyRelauncher(),
            adHocSigningInspector: { nil }
        )

        #if DEBUG
        XCTAssertTrue(PermissionsGuideViewModel.isDebugBuild)
        XCTAssertTrue(adHoc.showsAdHocSigningHint)
        #else
        XCTAssertFalse(PermissionsGuideViewModel.isDebugBuild)
        XCTAssertFalse(adHoc.showsAdHocSigningHint)
        #endif
        XCTAssertFalse(signed.showsAdHocSigningHint)
        XCTAssertFalse(unknown.showsAdHocSigningHint)
    }

    /// 真实签名读取不崩溃（结果取决于构建方式，失败时为 nil）。
    func testCodeSigningInspectorDoesNotCrash() {
        _ = CodeSigningInspector.isCurrentProcessAdHocSigned()
    }
}
