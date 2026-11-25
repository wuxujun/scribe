import Foundation
import ScribeCore

/// 合并片段过滤扩展点（供 C-3 串音去重等后处理逻辑注入）。
///
/// 过滤器位于 `SegmentMerger` 排序缓冲区输出之后与对外 `output` 流之间：
/// - 可实现简单的单步变换（实现 `filter(_:)`）；
/// - 亦可实现高级的有状态批处理、短暂持有、超时释放与批量发射（实现 `process(_:)`、`tick()`、`trackDidFinish(speaker:)`、`finish()`）。
public protocol MergedSegmentFilter: Sendable {
    /// 对即将输出的单个片段变更进行同步/单步处理。
    /// - Parameter mutation: 待输出的片段变更。
    /// - Returns: 处理后的变更；返回 `nil` 表示丢弃该变更（例如被判定为串音回声）。
    func filter(_ mutation: MergedSegmentMutation) async -> MergedSegmentMutation?

    /// 对即将输出的片段变更进行流水线处理，支持返回 0 个、1 个或多个变更（如持有、放行、或丢弃并发出 `.remove`）。
    /// - Parameter mutation: 输入的片段变更。
    /// - Returns: 需要向下游输出的变更列表。
    func process(_ mutation: MergedSegmentMutation) async -> [MergedSegmentMutation]

    /// 通知过滤器某一路转写轨道已结束（正常结束或出错）。
    /// - Parameter speaker: 结束的说话人通道（如远端 `remote` 结束时可立即放行所有待定我方 `me` 片段）。
    /// - Returns: 因轨道结束而释放的变更列表。
    func trackDidFinish(speaker: Speaker) async -> [MergedSegmentMutation]

    /// 定时驱动或时钟推进触发（用于检查因超时等条件满足而需要放行的待定片段）。
    /// - Returns: 因超时条件满足而放行的变更列表。
    func tick() async -> [MergedSegmentMutation]

    /// 合并器收尾时冲刷全部剩余缓存。
    /// - Returns: 冲刷释放的全部变更列表。
    func finish() async -> [MergedSegmentMutation]
}

public extension MergedSegmentFilter {
    func filter(_ mutation: MergedSegmentMutation) async -> MergedSegmentMutation? {
        nil
    }

    func process(_ mutation: MergedSegmentMutation) async -> [MergedSegmentMutation] {
        if let single = await filter(mutation) {
            return [single]
        }
        return []
    }

    func trackDidFinish(speaker: Speaker) async -> [MergedSegmentMutation] {
        []
    }

    func tick() async -> [MergedSegmentMutation] {
        []
    }

    func finish() async -> [MergedSegmentMutation] {
        []
    }
}

/// 默认直通过滤器（不过滤任何片段）。
public struct PassthroughSegmentFilter: MergedSegmentFilter {
    public init() {}

    public func filter(_ mutation: MergedSegmentMutation) async -> MergedSegmentMutation? {
        mutation
    }

    public func process(_ mutation: MergedSegmentMutation) async -> [MergedSegmentMutation] {
        [mutation]
    }
}
