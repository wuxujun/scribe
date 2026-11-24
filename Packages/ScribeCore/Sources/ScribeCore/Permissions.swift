/// 单项系统权限的授权状态。
///
/// 线程约束：值类型，`Sendable`，可在任意线程使用。
public enum PermissionState: String, Codable, Sendable, Equatable {
    /// 用户尚未被询问。
    case notDetermined
    /// 已授权。
    case granted
    /// 用户拒绝。
    case denied
    /// 被系统策略（如 MDM、家长控制）限制，用户无法自行授权。
    case restricted
}

/// 需要的系统权限种类。
///
/// 线程约束：值类型，`Sendable`。
public enum PermissionKind: String, Codable, Sendable, Equatable {
    /// 屏幕录制（ScreenCaptureKit 采集系统声音所需）。
    case screenRecording
    /// 麦克风。
    case microphone
}

/// 屏幕录制与麦克风两项权限的快照（任务 A-3 负责填充）。
///
/// 注意：屏幕录制的预检接口只能区分"已授权/未授权"，无法区分 `notDetermined` 与 `denied` 时，
/// 实现方应返回 `denied` 之外的最保守值并在文档中说明。
///
/// 线程约束：值类型，`Sendable`，可在任意线程使用。
public struct PermissionStatus: Codable, Sendable, Equatable {
    /// 屏幕录制权限状态。
    public var screenRecording: PermissionState
    /// 麦克风权限状态。
    public var microphone: PermissionState

    /// 两项权限都已授权时为 `true`。
    public var isFullyGranted: Bool {
        screenRecording == .granted && microphone == .granted
    }

    /// 创建权限快照。
    /// - Parameters:
    ///   - screenRecording: 屏幕录制权限状态。
    ///   - microphone: 麦克风权限状态。
    public init(screenRecording: PermissionState, microphone: PermissionState) {
        self.screenRecording = screenRecording
        self.microphone = microphone
    }
}
