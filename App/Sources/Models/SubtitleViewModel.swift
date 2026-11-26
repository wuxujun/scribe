import Foundation
import Observation
import ScribeCore
import ScribeSession
import SwiftUI

/// 悬浮字幕窗视图模型（MVVM + @Observable）。
///
/// 契约与职责：
/// 1. 订阅并处理来自 SessionManager 的 `MergedSegmentMutation`；
/// 2. 按 `id` 原位更新草稿（volatile）或转为 final 确定态；
/// 3. 收到 `.remove(id)` 时移除被放弃的草稿；
/// 4. 内存控制：只保留最近 N 条（默认 50，可配置）；
/// 5. 提供我方/对方颜色区分、字号与透明度配置（接入 `SettingsStore` 后立即生效）；
/// 6. 窗口点击穿透与显示状态属于纯界面交互态，保留在 `UserDefaults` 中。
@Observable
@MainActor
public final class SubtitleViewModel {
    nonisolated public static let defaultMeColor = Color.cyan
    nonisolated public static let defaultRemoteColor = Color.white
    nonisolated public static let defaultFontSize: Double = 15.0

    /// 展示的字幕片段列表。
    public private(set) var segments: [Segment] = []

    /// 按应用过滤时等待目标应用启动的非错误提示（nil 表示无等待提示）。
    public var waitingForTargetAppsNotice: String? = nil

    /// 最多保留的片段条数（默认 50，可配置以控制内存）。
    public var maxSegmentsCount: Int {
        didSet {
            let clamped = min(max(maxSegmentsCount, 1), 500)
            if maxSegmentsCount != clamped {
                maxSegmentsCount = clamped
                return
            }
            if segments.count > maxSegmentsCount {
                segments.removeFirst(segments.count - maxSegmentsCount)
            }
        }
    }

    /// 我方说话颜色。
    public var meColor: Color

    /// 对方说话颜色。
    public var remoteColor: Color

    /// 字幕字号（11 ... 28 pt，默认 15）。
    public var fontSize: Double {
        didSet {
            let clamped = min(max(fontSize, 11.0), 28.0)
            if fontSize != clamped { fontSize = clamped }
        }
    }

    /// 窗口透明度（0.2 ... 1.0）。持久化由 `SettingsStore` 统一管理。
    public var opacity: Double {
        didSet {
            let clamped = min(max(opacity, 0.2), 1.0)
            if opacity != clamped {
                opacity = clamped
                return
            }
            onOpacityChanged?(opacity)
            if !isApplyingSettingsStyle {
                onUserOpacityChanged?(opacity)
            }
        }
    }

    /// 是否开启鼠标点击穿透（纯窗口交互状态，保留在 UserDefaults）。
    public var isClickThrough: Bool {
        didSet {
            RuntimeEnvironment.appUserDefaults.set(isClickThrough, forKey: "ScribeSubtitleClickThrough")
            onClickThroughChanged?(isClickThrough)
        }
    }

    /// 字幕窗是否可见（纯窗口显示状态，保留在 UserDefaults）。
    public var isVisible: Bool {
        didSet {
            RuntimeEnvironment.appUserDefaults.set(isVisible, forKey: "ScribeSubtitleVisible")
            onVisibilityChanged?(isVisible)
        }
    }

    /// 状态变化回调（供 SubtitleWindowController 同步面板状态）。
    public var onClickThroughChanged: ((Bool) -> Void)?
    public var onOpacityChanged: ((Double) -> Void)?
    public var onVisibilityChanged: ((Bool) -> Void)?
    /// 当用户从菜单栏滑块调节透明度时回写到 `SettingsStore`。
    public var onUserOpacityChanged: ((Double) -> Void)?

    private var isApplyingSettingsStyle: Bool = false

    public init(
        maxSegmentsCount: Int = 50,
        meColor: Color = defaultMeColor,
        remoteColor: Color = defaultRemoteColor,
        fontSize: Double = defaultFontSize,
        opacity: Double? = nil,
        isClickThrough: Bool? = nil,
        isVisible: Bool? = nil
    ) {
        self.maxSegmentsCount = maxSegmentsCount
        self.meColor = meColor
        self.remoteColor = remoteColor
        self.fontSize = min(max(fontSize, 11.0), 28.0)

        let savedOpacity = RuntimeEnvironment.appUserDefaults.object(forKey: "ScribeSubtitleOpacity") as? Double ?? 0.85
        self.opacity = opacity ?? min(max(savedOpacity, 0.2), 1.0)

        let savedClickThrough = RuntimeEnvironment.appUserDefaults.bool(forKey: "ScribeSubtitleClickThrough")
        self.isClickThrough = isClickThrough ?? savedClickThrough

        let savedVisible = RuntimeEnvironment.appUserDefaults.object(forKey: "ScribeSubtitleVisible") as? Bool ?? true
        self.isVisible = isVisible ?? savedVisible
    }

    /// 立即应用来自 `SettingsStore` 的字幕样式配置。
    public func applyStyle(_ style: SubtitleStyleSnapshot) {
        isApplyingSettingsStyle = true
        defer { isApplyingSettingsStyle = false }

        meColor = style.meColor.swiftUIColor
        remoteColor = style.remoteColor.swiftUIColor
        fontSize = style.fontSize
        maxSegmentsCount = style.maxSegments
        if abs(opacity - style.opacity) > 0.0001 {
            opacity = style.opacity
        }
    }

    /// 处理来自 SessionManager.mergedSegments 的变更事件。
    public func handleMutation(_ mutation: MergedSegmentMutation) {
        switch mutation {
        case let .upsert(segment):
            if let index = segments.firstIndex(where: { $0.id == segment.id }) {
                // 原位就地更新已有片段（草稿更新或 final 确定）
                segments[index] = segment
            } else {
                // 新片段追加并维持时间戳顺序
                segments.append(segment)
                // 仅保留最近 maxSegmentsCount 条以控制内存
                if segments.count > maxSegmentsCount {
                    segments.removeFirst(segments.count - maxSegmentsCount)
                }
            }
        case let .remove(id):
            segments.removeAll(where: { $0.id == id })
        }
    }

    /// 清空字幕内容（如开始新会话时调用）。
    public func clear() {
        segments.removeAll()
        waitingForTargetAppsNotice = nil
    }

    /// 切换点击穿透状态。
    public func toggleClickThrough() {
        isClickThrough.toggle()
    }

    /// 切换可见状态。
    public func toggleVisibility() {
        isVisible.toggle()
    }
}
