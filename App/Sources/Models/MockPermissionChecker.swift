import Foundation
import ScribeCapture
import ScribeCore

/// 可注入的 Mock 权限检查器，供单元测试与 SwiftUI Previews 驱动各种权限状态组合。
public final class MockPermissionChecker: CapturePermissionChecking, @unchecked Sendable {
    public var screenRecording: PermissionState
    public var microphone: PermissionState

    public var requestScreenCaptureAccessHandler: (@Sendable () -> Bool)?
    public var requestMicrophoneAccessHandler: (@Sendable () async -> Bool)?
    public var openSystemSettingsHandler: (@Sendable (PermissionKind) -> Bool)?

    public private(set) var requestedScreenCaptureCount: Int = 0
    public private(set) var requestedMicrophoneCount: Int = 0
    public private(set) var openedSettingsKinds: [PermissionKind] = []

    public init(
        screenRecording: PermissionState = .granted,
        microphone: PermissionState = .granted
    ) {
        self.screenRecording = screenRecording
        self.microphone = microphone
    }

    public func screenRecordingState() -> PermissionState {
        screenRecording
    }

    public func microphoneState() -> PermissionState {
        microphone
    }

    @discardableResult
    public func requestScreenCaptureAccess() -> Bool {
        requestedScreenCaptureCount += 1
        if let handler = requestScreenCaptureAccessHandler {
            return handler()
        }
        return screenRecording == .granted
    }

    public func requestMicrophoneAccess() async -> Bool {
        requestedMicrophoneCount += 1
        if let handler = requestMicrophoneAccessHandler {
            return await handler()
        }
        return microphone == .granted
    }

    @discardableResult
    public func openSystemSettings(for kind: PermissionKind) -> Bool {
        openedSettingsKinds.append(kind)
        if let handler = openSystemSettingsHandler {
            return handler(kind)
        }
        return true
    }
}
