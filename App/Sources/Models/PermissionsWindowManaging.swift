import Foundation

/// 权限引导窗口管理协议。
public protocol PermissionsWindowManaging: AnyObject, Sendable {
    /// 显示权限引导窗口（将其带到前台、居中并设为焦点）。
    @MainActor func showPermissionsWindow()

    /// 关闭权限引导窗口。
    @MainActor func closePermissionsWindow()

    /// 权限引导窗口当前是否处于可见状态。
    @MainActor var isWindowVisible: Bool { get }
}

/// 测试用 Mock 窗口管理器。
public final class MockPermissionsWindowManager: PermissionsWindowManaging, @unchecked Sendable {
    public var isWindowVisible: Bool = false
    public private(set) var showCallCount: Int = 0
    public private(set) var closeCallCount: Int = 0

    public init() {}

    @MainActor
    public func showPermissionsWindow() {
        showCallCount += 1
        isWindowVisible = true
    }

    @MainActor
    public func closePermissionsWindow() {
        closeCallCount += 1
        isWindowVisible = false
    }
}
