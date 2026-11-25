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
/// 5. 提供我方/对方颜色区分（默认我方蓝色/青色，对方白色/淡紫，支持配置）；
/// 6. 管理透明度、点击穿透开关、显示状态，并在 UserDefaults 中自动持久化。
@Observable
@MainActor
public final class SubtitleViewModel {
    nonisolated public static let defaultMeColor = Color.cyan
    nonisolated public static let defaultRemoteColor = Color.white

    /// 展示的字幕片段列表。
    public private(set) var segments: [Segment] = []

    /// 最多保留的片段条数（默认 50，可配置以控制内存）。
    public var maxSegmentsCount: Int

    /// 我方说话颜色。
    public var meColor: Color

    /// 对方说话颜色。
    public var remoteColor: Color

    /// 窗口透明度（0.2 ... 1.0）。
    public var opacity: Double {
        didSet {
            let clamped = min(max(opacity, 0.2), 1.0)
            if opacity != clamped { opacity = clamped }
            UserDefaults.standard.set(opacity, forKey: "ScribeSubtitleOpacity")
            onOpacityChanged?(opacity)
        }
    }

    /// 是否开启鼠标点击穿透。
    public var isClickThrough: Bool {
        didSet {
            UserDefaults.standard.set(isClickThrough, forKey: "ScribeSubtitleClickThrough")
            onClickThroughChanged?(isClickThrough)
        }
    }

    /// 字幕窗是否可见。
    public var isVisible: Bool {
        didSet {
            UserDefaults.standard.set(isVisible, forKey: "ScribeSubtitleVisible")
            onVisibilityChanged?(isVisible)
        }
    }

    /// 状态变化回调
    public var onClickThroughChanged: ((Bool) -> Void)?
    public var onOpacityChanged: ((Double) -> Void)?
    public var onVisibilityChanged: ((Bool) -> Void)?

    public init(
        maxSegmentsCount: Int = 50,
        meColor: Color = defaultMeColor,
        remoteColor: Color = defaultRemoteColor,
        opacity: Double? = nil,
        isClickThrough: Bool? = nil,
        isVisible: Bool? = nil
    ) {
        self.maxSegmentsCount = maxSegmentsCount
        self.meColor = meColor
        self.remoteColor = remoteColor

        let savedOpacity = UserDefaults.standard.object(forKey: "ScribeSubtitleOpacity") as? Double ?? 0.85
        self.opacity = opacity ?? min(max(savedOpacity, 0.2), 1.0)

        let savedClickThrough = UserDefaults.standard.bool(forKey: "ScribeSubtitleClickThrough")
        self.isClickThrough = isClickThrough ?? savedClickThrough

        let savedVisible = UserDefaults.standard.object(forKey: "ScribeSubtitleVisible") as? Bool ?? true
        self.isVisible = isVisible ?? savedVisible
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
