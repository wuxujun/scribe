import Foundation
@testable import Scribe
import ScribeCapture
import ScribeCore
import XCTest

@MainActor
final class PermissionsGuideViewModelTests: XCTestCase {

    /// 验证全未授权初始状态与计算属性。
    func testInitialUnnotDeterminedState() {
        let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .notDetermined)
        let vm = PermissionsGuideViewModel(checker: mock)

        XCTAssertEqual(vm.screenRecordingState, .notDetermined)
        XCTAssertEqual(vm.microphoneState, .notDetermined)
        XCTAssertFalse(vm.isScreenRecordingGranted)
        XCTAssertFalse(vm.isMicrophoneGranted)
        XCTAssertFalse(vm.isAllGranted)
    }

    /// 验证全部已授权状态与计算属性。
    func testAllGrantedState() {
        let mock = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let vm = PermissionsGuideViewModel(checker: mock)

        XCTAssertEqual(vm.screenRecordingState, .granted)
        XCTAssertEqual(vm.microphoneState, .granted)
        XCTAssertTrue(vm.isScreenRecordingGranted)
        XCTAssertTrue(vm.isMicrophoneGranted)
        XCTAssertTrue(vm.isAllGranted)
    }

    /// 验证受管理员限制状态。
    func testRestrictedState() {
        let mock = MockPermissionChecker(screenRecording: .restricted, microphone: .restricted)
        let vm = PermissionsGuideViewModel(checker: mock)

        XCTAssertEqual(vm.screenRecordingState, .restricted)
        XCTAssertEqual(vm.microphoneState, .restricted)
        XCTAssertFalse(vm.isAllGranted)
    }

    /// 验证麦克风被拒绝状态。
    func testMicrophoneDeniedState() {
        let mock = MockPermissionChecker(screenRecording: .granted, microphone: .denied)
        let vm = PermissionsGuideViewModel(checker: mock)

        XCTAssertEqual(vm.screenRecordingState, .granted)
        XCTAssertEqual(vm.microphoneState, .denied)
        XCTAssertTrue(vm.isScreenRecordingGranted)
        XCTAssertFalse(vm.isMicrophoneGranted)
        XCTAssertFalse(vm.isAllGranted)
    }

    /// 验证请求屏幕录制授权动作调用底层检查器并刷新。
    func testRequestScreenCapture() {
        let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .granted)
        let vm = PermissionsGuideViewModel(checker: mock)

        mock.requestScreenCaptureAccessHandler = {
            mock.screenRecording = .granted
            return true
        }

        vm.requestScreenCapture()

        XCTAssertEqual(mock.requestedScreenCaptureCount, 1)
        XCTAssertEqual(vm.screenRecordingState, .granted)
        XCTAssertTrue(vm.isAllGranted)
    }

    /// 验证请求麦克风授权动作（异步）调用底层检查器并刷新。
    func testRequestMicrophone() async throws {
        let mock = MockPermissionChecker(screenRecording: .granted, microphone: .notDetermined)
        let vm = PermissionsGuideViewModel(checker: mock)

        mock.requestMicrophoneAccessHandler = {
            mock.microphone = .granted
            return true
        }

        vm.requestMicrophone()

        // 轮询等待异步完成
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if vm.microphoneState == .granted {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(mock.requestedMicrophoneCount, 1)
        XCTAssertEqual(vm.microphoneState, .granted)
        XCTAssertTrue(vm.isAllGranted)
    }

    /// 验证打开系统设置正确传递参数。
    func testOpenSystemSettings() {
        let mock = MockPermissionChecker()
        let vm = PermissionsGuideViewModel(checker: mock)

        vm.openSystemSettings(for: .screenRecording)
        vm.openSystemSettings(for: .microphone)

        XCTAssertEqual(mock.openedSettingsKinds, [.screenRecording, .microphone])
    }

    /// 验证自定义重启回调触发。
    func testRestartAppCallback() {
        let mock = MockPermissionChecker()
        var restartCalled = false
        let vm = PermissionsGuideViewModel(
            checker: mock,
            onRestartApp: {
                restartCalled = true
            }
        )

        vm.restartApp()
        XCTAssertTrue(restartCalled)
    }

    /// 验证关闭回调触发。
    func testCloseCallback() {
        let mock = MockPermissionChecker()
        var closeCalled = false
        let vm = PermissionsGuideViewModel(
            checker: mock,
            onClose: {
                closeCalled = true
            }
        )

        vm.onClose?()
        XCTAssertTrue(closeCalled)
    }

    /// 验证自动刷新触发状态更新。
    func testAutoRefreshUpdatesState() async throws {
        let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .notDetermined)
        let vm = PermissionsGuideViewModel(checker: mock)

        vm.startAutoRefresh()

        // 模拟外部系统授权变更
        mock.screenRecording = .granted
        mock.microphone = .granted

        // 发送 didBecomeActive 通知触发即时刷新
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)

        // 等待异步 Task 刷新完成
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(vm.screenRecordingState, .granted)
        XCTAssertEqual(vm.microphoneState, .granted)
        XCTAssertTrue(vm.isAllGranted)

        vm.stopAutoRefresh()
    }
}
