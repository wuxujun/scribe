import XCTest
import os
import ScribeCore
@testable import ScribeCapture

final class PermissionsTests: XCTestCase {

    final class MutablePermissions: CapturePermissionChecking, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (screen: PermissionState.granted, mic: PermissionState.granted))

        func setScreen(_ s: PermissionState) { state.withLock { $0.screen = s } }
        func setMic(_ m: PermissionState) { state.withLock { $0.mic = m } }

        func screenRecordingState() -> PermissionState { state.withLock { $0.screen } }
        func microphoneState() -> PermissionState { state.withLock { $0.mic } }
        func requestMicrophoneAccess() async -> Bool { true }
    }

    // MARK: 状态与静态 API 测试

    func testSystemCapturePermissionCheckerBasicAPI() {
        let checker = SystemCapturePermissionChecker()
        let screen = checker.screenRecordingState()
        // 预检无法区分未询问与已拒绝，未授权统一返回 notDetermined，授权返回 granted
        XCTAssertTrue(screen == .granted || screen == .notDetermined)

        let mic = checker.microphoneState()
        XCTAssertTrue([.granted, .denied, .restricted, .notDetermined].contains(mic))

        let status = checker.currentStatus()
        XCTAssertEqual(status.screenRecording, screen)
        XCTAssertEqual(status.microphone, mic)
        XCTAssertEqual(status.isFullyGranted, screen == .granted && mic == .granted)

        // 静态方法与实例方法一致
        let staticStatus = SystemCapturePermissionChecker.currentStatus()
        XCTAssertEqual(staticStatus.screenRecording, screen)
        XCTAssertEqual(staticStatus.microphone, mic)
    }

    func testScreenCaptureKitCaptureExposesPermissionStatus() {
        let permissions = MutablePermissions()
        permissions.setScreen(.granted)
        permissions.setMic(.denied)

        let capture = ScreenCaptureKitCapture(permissions: permissions)
        let status = capture.permissionStatus

        XCTAssertEqual(status.screenRecording, .granted)
        XCTAssertEqual(status.microphone, .denied)
        XCTAssertFalse(status.isFullyGranted)
    }

    // MARK: 系统跳转辅助测试

    func testOpenSystemSettingsDoesNotCrash() {
        // 在无界面的 CI/沙盒环境下测试打开 URL 不崩溃
        _ = SystemCapturePermissionChecker.openSystemSettings(for: .screenRecording)
        _ = SystemCapturePermissionChecker.openSystemSettings(for: .microphone)
    }

    // MARK: 运行中权限丢失自动检测与发事件

    func testRuntimePermissionLossEmitsEventAndStops() async throws {
        let permissions = MutablePermissions()
        permissions.setScreen(.granted)
        permissions.setMic(.granted)

        let config = ScreenCaptureKitCapture.Configuration(
            permissionCheckInterval: .milliseconds(40)
        )
        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: permissions,
            deviceMonitor: MockDeviceMonitor(),
            streamFactory: { _, _ in MockSCStream() }
        )

        try await capture.start(filter: CaptureFilter.allSystemAudio)

        let eventTask = Task.detached { () -> [CaptureEvent] in
            var received: [CaptureEvent] = []
            for await event in capture.events {
                received.append(event)
                if case .permissionLost = event {
                    break
                }
            }
            return received
        }

        // 运行中模拟权限被用户在系统设置中关闭
        try? await Task.sleep(for: .milliseconds(20))
        permissions.setScreen(.notDetermined)

        // 等待轮询检测到权限丢失
        try? await Task.sleep(for: .milliseconds(120))

        let events = await eventTask.value
        guard let first = events.first, case .permissionLost(let status) = first else {
            return XCTFail("应在运行中检测到权限丢失并发出 .permissionLost，实际收到: \(events)")
        }

        XCTAssertEqual(status.screenRecording, .notDetermined)
        XCTAssertFalse(status.isFullyGranted)

        // 验证 capture 已自动安全 stop，不再接受 start
        do {
            try await capture.start(filter: CaptureFilter.allSystemAudio)
            XCTFail("已停止的实例再次 start 应抛错")
        } catch {
            guard case ScribeError.underlying = error else { return XCTFail("unexpected \(error)") }
        }
    }
}
