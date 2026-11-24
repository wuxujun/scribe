import AppKit
import AVFoundation
import CoreGraphics
import os
import ScribeCore

/// 采集所需权限的查询、请求与跳转辅助协议（任务 A-3）。
///
/// 覆盖屏幕录制与麦克风两项权限。预检与请求均可在任意线程安全调用。
public protocol CapturePermissionChecking: Sendable {
    /// 屏幕录制权限。预检只能区分已授权/未授权，未授权统一返回 `.notDetermined`。
    func screenRecordingState() -> PermissionState

    /// 麦克风权限。
    func microphoneState() -> PermissionState

    /// 请求屏幕录制权限（未授权时触发系统权限提示框；已授权时不重复提示）。
    @discardableResult
    func requestScreenCaptureAccess() -> Bool

    /// 请求麦克风权限（仅在未确定时弹窗）。返回是否已获授权。
    func requestMicrophoneAccess() async -> Bool

    /// 打开系统偏好设置中对应的隐私设置面板（用于 F-3 权限引导页一键跳转）。
    @discardableResult
    func openSystemSettings(for kind: PermissionKind) -> Bool
}

extension CapturePermissionChecking {
    /// 当前两项权限快照。
    public func currentStatus() -> PermissionStatus {
        PermissionStatus(screenRecording: screenRecordingState(), microphone: microphoneState())
    }

    /// 触发系统屏幕录制权限申请。
    @discardableResult
    public func requestScreenCaptureAccess() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// 打开系统偏好设置对应面板。
    @discardableResult
    public func openSystemSettings(for kind: PermissionKind) -> Bool {
        SystemCapturePermissionChecker.openSystemSettings(for: kind)
    }
}

/// 基于系统 API 的权限检查器与管理器。
///
/// - 屏幕录制权限：使用 `CGPreflightScreenCaptureAccess` 预检；未授权统一返回 `.notDetermined`，由引导页统一处理。
/// - 麦克风权限：使用 `AVCaptureDevice.authorizationStatus(for: .audio)`。
/// - 系统跳转：支持一键打开系统偏好设置中对应的隐私面板。
///
/// 线程约束：无状态，值类型，可在任意线程安全调用。
public struct SystemCapturePermissionChecker: CapturePermissionChecking {

    /// 创建系统权限检查器。
    public init() {}

    public func screenRecordingState() -> PermissionState {
        Self.checkScreenRecordingState()
    }

    public func microphoneState() -> PermissionState {
        Self.checkMicrophoneState()
    }

    @discardableResult
    public func requestScreenCaptureAccess() -> Bool {
        Self.requestScreenCapture()
    }

    public func requestMicrophoneAccess() async -> Bool {
        await Self.requestMicrophone()
    }

    @discardableResult
    public func openSystemSettings(for kind: PermissionKind) -> Bool {
        Self.openSystemSettings(for: kind)
    }

    // MARK: 静态便捷方法（供全 App / UI 引导页无实例直接调用）

    /// 获取当前两项权限的快照。
    public static func currentStatus() -> PermissionStatus {
        PermissionStatus(
            screenRecording: checkScreenRecordingState(),
            microphone: checkMicrophoneState()
        )
    }

    /// 检查屏幕录制权限。
    public static func checkScreenRecordingState() -> PermissionState {
        CGPreflightScreenCaptureAccess() ? .granted : .notDetermined
    }

    /// 检查麦克风权限。
    public static func checkMicrophoneState() -> PermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    /// 触发屏幕录制权限弹窗。
    @discardableResult
    public static func requestScreenCapture() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// 异步请求麦克风授权。
    public static func requestMicrophone() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// 打开系统偏好设置中对应的隐私面板。
    /// - Parameter kind: 权限种类。
    /// - Returns: 是否成功发起系统跳转。
    @discardableResult
    public static func openSystemSettings(for kind: PermissionKind) -> Bool {
        let urlString: String
        switch kind {
        case .screenRecording:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .microphone:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        }
        guard let url = URL(string: urlString) else { return false }
        return NSWorkspace.shared.open(url)
    }
}
