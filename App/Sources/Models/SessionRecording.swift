import Foundation
import ScribeCore
import ScribeStorage

/// 会话落盘记录协议抽象，便于测试 Mock 与解耦。
public protocol SessionRecording: Sendable {
    /// 开始会话落盘。
    func begin(session: SessionRecord) async throws

    /// 记录单个确定性 final 片段（非 final 片段应在传入前过滤或在实现中丢弃）。
    func record(_ segment: Segment) async

    /// 结束会话落盘，冲刷剩余片段并更新 endedAt。
    func end(endedAt: Date) async
}

// 扩展 ScribeStorage 中的 SessionRecorder 以遵从 SessionRecording 协议
extension SessionRecorder: SessionRecording {
    public func end(endedAt: Date) async {
        await self.end(endedAt: endedAt, audioPath: nil)
    }
}
