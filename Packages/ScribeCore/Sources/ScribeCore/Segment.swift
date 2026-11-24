import Foundation

/// 一段转写结果。
///
/// - 同一句话的 volatile 草稿（`isFinal == false`）与最终结果（`isFinal == true`）使用相同的 `id`，
///   消费方应按 `id` 原位替换（见任务 B-3）。
/// - 存储层只保存 `isFinal == true` 的片段。
///
/// 线程约束：值类型，`Sendable`，可在任意线程使用。
public struct Segment: Codable, Sendable, Identifiable, Equatable {
    /// 片段标识；volatile 与对应的 final 片段共享同一个 id。
    public var id: UUID
    /// 说话方。
    public var speaker: Speaker
    /// 起始时间，相对会话起点（`Transcriber.start(sessionOrigin:)`），单位秒。
    public var start: TimeInterval
    /// 结束时间，相对会话起点，单位秒；应满足 `end >= start`。
    public var end: TimeInterval
    /// 转写文本（简体中文为主）。
    public var text: String
    /// 是否为最终结果；`false` 表示草稿，之后可能被同 id 的片段替换。
    public var isFinal: Bool
    /// 引擎给出的置信度（0...1），引擎不提供时为 `nil`。
    public var confidence: Float?

    /// 创建片段。
    /// - Parameters:
    ///   - id: 片段标识，默认生成新的 UUID。
    ///   - speaker: 说话方。
    ///   - start: 相对会话起点的起始秒数。
    ///   - end: 相对会话起点的结束秒数。
    ///   - text: 文本。
    ///   - isFinal: 是否为最终结果，默认 `true`。
    ///   - confidence: 置信度，默认 `nil`。
    public init(
        id: UUID = UUID(),
        speaker: Speaker,
        start: TimeInterval,
        end: TimeInterval,
        text: String,
        isFinal: Bool = true,
        confidence: Float? = nil
    ) {
        self.id = id
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
        self.isFinal = isFinal
        self.confidence = confidence
    }
}
