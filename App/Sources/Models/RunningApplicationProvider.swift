import Foundation
import ScribeCapture

/// 运行中可共享应用枚举协议（支持在单元测试中注入替身，避免触发系统屏幕录制查询）。
public protocol RunningApplicationProviding: Sendable {
    /// 返回当前可共享的运行中应用列表。
    func availableApplications(includeIcons: Bool) async throws -> [ShareableApplication]
}

/// 基于 `ScreenCaptureKitCapture.availableApplications` 的系统实现。
public struct SystemRunningApplicationProvider: RunningApplicationProviding {
    public init() {}

    public func availableApplications(includeIcons: Bool) async throws -> [ShareableApplication] {
        try await ScreenCaptureKitCapture.availableApplications(includeIcons: includeIcons)
    }
}

/// 测试宿主隔离用的空运行应用提供器（不触碰 ScreenCaptureKit）。
public struct EmptyRunningApplicationProvider: RunningApplicationProviding {
    public init() {}

    public func availableApplications(includeIcons: Bool) async throws -> [ShareableApplication] {
        []
    }
}
