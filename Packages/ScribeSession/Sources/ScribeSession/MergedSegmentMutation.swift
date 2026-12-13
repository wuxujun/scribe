import Foundation
import ScribeCore

/// 两路转写合并后的片段变更事件。
///
/// ### UI 消费指南
/// UI 层应维护一个根据 `segment.id` 索引的展示列表：
/// - 收到 `.upsert(segment)` 时：若列表中已存在相同 id 的片段（如先前展示的 volatile 草稿），
///   则在原位就地更新为新的内容（例如草稿文字更新，或转为 `isFinal == true` 确定锁定）；
///   若不存在，则按时间戳插入或追加到展示列表中。
/// - 收到 `.remove(id)` 时：若列表中存在该 id 的片段（可能是被引擎放弃的 volatile 草稿，也可能是已输出后被串音去重事后撤回的 final 片段），将其从展示中移除。
///
/// ### 存储（ScribeStorage）消费指南
/// 存储层只关注确定性的转写记录，**必须且只处理** `isFinal == true` 的片段与事后撤回：
/// - 收到 `.upsert(segment)` 且 `segment.isFinal == true` 时，将该片段写入数据库。
/// - 收到 `segment.isFinal == false`（volatile 草稿）时，存储层直接忽略，不入库。
/// - 收到 `.remove(id)` 时：`.remove` 可能指向已输出的 final 片段（例如超时放行后被远端串音事后撤回），下游须同时从 UI 与持久化存储中撤回该片段。
public enum MergedSegmentMutation: Sendable, Equatable, Identifiable {
    /// 新增片段，或按 `segment.id` 原位替换已有片段（支持 volatile 草稿更新、volatile → final 确定）。
    case upsert(Segment)
    /// 移除指定 id 的片段（用于引擎丢弃 volatile 草稿，或串音去重事后撤回已输出的 final 片段；下游须同时撤回 UI 与持久化）。
    case remove(UUID)

    /// 片段的唯一标识符。
    public var id: UUID {
        switch self {
        case let .upsert(segment):
            return segment.id
        case let .remove(id):
            return id
        }
    }

    /// 关联的片段（若为 `.remove` 则为 `nil`）。
    public var segment: Segment? {
        switch self {
        case let .upsert(segment):
            return segment
        case .remove:
            return nil
        }
    }

    /// 该变更是否为确定性的最终片段。
    public var isFinal: Bool {
        segment?.isFinal == true
    }
}
