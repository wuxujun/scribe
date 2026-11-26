import Foundation
import ScribeCore

/// 未正常结束的会话摘要（`endedAt == nil`），用于崩溃恢复（D-5）。
public struct UnfinishedSession: Sendable, Equatable, Identifiable {
    /// 原始会话记录（此时 `session.endedAt == nil`）。
    public let session: SessionRecord
    /// 已落盘的转写片段数量。
    public let segmentCount: Int
    /// 最后一个片段的结束时间（相对会话起点的秒数，`MAX(segments.end)`）；无片段时为 `nil`。
    public let lastSegmentEnd: TimeInterval?

    /// 会话唯一标识（与 `session.id` 相同）。
    public var id: UUID { session.id }

    /// 根据最后一个片段估算的会话时长（秒）；无片段时为 0。
    public var estimatedDuration: TimeInterval {
        max(0, lastSegmentEnd ?? 0)
    }

    /// 估算的结束时间（`session.startedAt + estimatedDuration`）。
    public var estimatedEndedAt: Date {
        session.startedAt.addingTimeInterval(estimatedDuration)
    }

    public init(
        session: SessionRecord,
        segmentCount: Int,
        lastSegmentEnd: TimeInterval?
    ) {
        self.session = session
        self.segmentCount = segmentCount
        self.lastSegmentEnd = lastSegmentEnd
    }
}
