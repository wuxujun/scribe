import Foundation

/// 一次录制会话的元数据，对应数据库 `sessions` 表（AGENTS.md 第 4 节），供 ScribeStorage（D-1）与 App（F-4）共用。
///
/// 片段本身用 `Segment` 表示，不嵌在这里。
///
/// 线程约束：值类型，`Sendable`。
public struct SessionRecord: Codable, Sendable, Identifiable, Equatable {
    /// 会话标识。
    public var id: UUID
    /// 标题；默认由开始时间生成，用户可重命名。
    public var title: String
    /// 开始时间（墙上时间）。
    public var startedAt: Date
    /// 结束时间；为 `nil` 表示会话未正常结束（可用于崩溃恢复，D-5）。
    public var endedAt: Date?
    /// 使用的转写引擎。
    public var engine: ASREngineKind
    /// 保存的音频文件路径（D-6，可选）。
    public var audioPath: String?
    /// LLM 生成的摘要（E-2，可选）。
    public var summary: String?

    /// 创建会话记录。
    /// - Parameters:
    ///   - id: 标识，默认生成新的 UUID。
    ///   - title: 标题。
    ///   - startedAt: 开始时间。
    ///   - endedAt: 结束时间，默认 `nil`。
    ///   - engine: 转写引擎。
    ///   - audioPath: 音频路径，默认 `nil`。
    ///   - summary: 摘要，默认 `nil`。
    public init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date,
        endedAt: Date? = nil,
        engine: ASREngineKind,
        audioPath: String? = nil,
        summary: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.engine = engine
        self.audioPath = audioPath
        self.summary = summary
    }

    /// 会话是否已正常结束。
    public var isFinished: Bool { endedAt != nil }
}
