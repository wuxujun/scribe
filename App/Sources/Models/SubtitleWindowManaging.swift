import Foundation

/// 悬浮字幕窗口管理协议。
public protocol SubtitleWindowManaging: AnyObject, Sendable {
    /// 显示字幕窗口。
    @MainActor func showSubtitleWindow()

    /// 隐藏字幕窗口。
    @MainActor func hideSubtitleWindow()

    /// 切换字幕窗口显示/隐藏。
    @MainActor func toggleSubtitleWindow()

    /// 字幕窗口当前是否可见。
    @MainActor var isWindowVisible: Bool { get }

    /// 设置点击穿透模式。
    @MainActor func setClickThrough(_ clickThrough: Bool)

    /// 设置窗口透明度。
    @MainActor func setOpacity(_ opacity: Double)
}

/// 测试用 Mock 字幕窗口管理器。
public final class MockSubtitleWindowManager: SubtitleWindowManaging, @unchecked Sendable {
    public var isWindowVisible: Bool = false
    public var isClickThrough: Bool = false
    public var currentOpacity: Double = 0.85

    public private(set) var showCallCount: Int = 0
    public private(set) var hideCallCount: Int = 0

    public init() {}

    @MainActor
    public func showSubtitleWindow() {
        showCallCount += 1
        isWindowVisible = true
    }

    @MainActor
    public func hideSubtitleWindow() {
        hideCallCount += 1
        isWindowVisible = false
    }

    @MainActor
    public func toggleSubtitleWindow() {
        if isWindowVisible {
            hideSubtitleWindow()
        } else {
            showSubtitleWindow()
        }
    }

    @MainActor
    public func setClickThrough(_ clickThrough: Bool) {
        self.isClickThrough = clickThrough
    }

    @MainActor
    public func setOpacity(_ opacity: Double) {
        self.currentOpacity = opacity
    }
}
