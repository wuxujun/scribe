import Foundation
import ScribeCore
import ScribeStorage

/// 会话落盘记录协议抽象，便于测试 Mock 与解耦。
public protocol SessionRecording: Sendable {
    /// 开始会话落盘。
    func begin(session: SessionRecord) async throws

    /// 记录单个确定性 final 片段（非 final 片段应在传入前过滤或在实现中丢弃）。
    func record(_ segment: Segment) async

    /// 删除已落盘的指定片段（如串音去重事后撤回已写入的 final 片段）。
    func deleteSegment(id: UUID) async

    /// 结束会话落盘，冲刷剩余片段并更新 endedAt 与可选的 audioPath。
    func end(endedAt: Date, audioPath: String?) async
}

extension SessionRecording {
    /// 兼容不传 audioPath 的调用点（默认 nil）。
    public func end(endedAt: Date) async {
        await end(endedAt: endedAt, audioPath: nil)
    }
}

// 扩展 ScribeStorage 中的 SessionRecorder 以遵从 SessionRecording 协议
extension SessionRecorder: SessionRecording {}
