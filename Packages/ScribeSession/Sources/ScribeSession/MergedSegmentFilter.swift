import Foundation
import ScribeCore

/// 合并片段过滤扩展点（供 C-3 串音去重等后处理逻辑注入）。
public protocol MergedSegmentFilter: Sendable {
    /// 对即将输出的片段变更进行处理。
    /// - Parameter mutation: 待输出的片段变更。
    /// - Returns: 处理后的变更；返回 `nil` 表示丢弃该变更（例如被判定为串音回声）。
    func filter(_ mutation: MergedSegmentMutation) async -> MergedSegmentMutation?
}

/// 默认直通过滤器（不过滤任何片段）。
public struct PassthroughSegmentFilter: MergedSegmentFilter {
    public init() {}

    public func filter(_ mutation: MergedSegmentMutation) async -> MergedSegmentMutation? {
        mutation
    }
}
