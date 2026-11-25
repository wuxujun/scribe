import Foundation
import ScribeCore

/// 会议摘要生成结果。
public struct MeetingSummary: Codable, Sendable, Equatable {
    /// 会议标题。
    public var title: String
    /// 核心讨论要点列表。
    public var keyPoints: [String]
    /// 整体概述与核心结论。
    public var conclusion: String
    /// 所使用的提示词版本。
    public var promptVersion: String

    public init(
        title: String,
        keyPoints: [String],
        conclusion: String,
        promptVersion: String
    ) {
        self.title = title
        self.keyPoints = keyPoints
        self.conclusion = conclusion
        self.promptVersion = promptVersion
    }

    /// 转换为结构化的 Markdown 文本，可直接存入 `SessionRecord.summary`。
    public func toMarkdown() -> String {
        var lines: [String] = []
        lines.append("# \(title)")
        lines.append("")
        lines.append("## 核心要点")
        for point in keyPoints {
            lines.append("- \(point)")
        }
        lines.append("")
        lines.append("## 会议结论")
        lines.append(conclusion)
        return lines.joined(separator: "\n")
    }
}

/// 待办事项条目。
public struct ActionItem: Codable, Sendable, Identifiable, Equatable {
    /// 待办标识。
    public var id: UUID
    /// 待办内容描述。
    public var content: String
    /// 负责人姓名（若对话中能明确识别）。
    public var assignee: String?
    /// 截止时间描述（若提及）。
    public var dueDate: String?
    /// 来源时间戳（秒，对应 Segment.start，可用于在播放/转写详情中跳转）。
    public var timestamp: TimeInterval
    /// 对应的来源 Segment ID（若能对应）。
    public var sourceSegmentId: UUID?

    public init(
        id: UUID = UUID(),
        content: String,
        assignee: String? = nil,
        dueDate: String? = nil,
        timestamp: TimeInterval,
        sourceSegmentId: UUID? = nil
    ) {
        self.id = id
        self.content = content
        self.assignee = assignee
        self.dueDate = dueDate
        self.timestamp = timestamp
        self.sourceSegmentId = sourceSegmentId
    }
}

/// 待办事项提取结果。
public struct ActionItemResult: Codable, Sendable, Equatable {
    /// 待办条目列表。
    public var items: [ActionItem]
    /// 所使用的提示词版本。
    public var promptVersion: String

    public init(items: [ActionItem], promptVersion: String) {
        self.items = items
        self.promptVersion = promptVersion
    }
}

/// 翻译后的单个片段。
public struct TranslatedSegment: Codable, Sendable, Identifiable, Equatable {
    /// 对应原始 Segment.id。
    public var id: UUID
    /// 说话人。
    public var speaker: Speaker
    /// 片段起始时间（秒）。
    public var start: TimeInterval
    /// 片段结束时间（秒）。
    public var end: TimeInterval
    /// 原始转写文本。
    public var sourceText: String
    /// 翻译后文本。
    public var translatedText: String
    /// 是否为重试失败后的降级回退（例如保留原文）。
    public var isFallback: Bool

    public init(
        id: UUID,
        speaker: Speaker,
        start: TimeInterval,
        end: TimeInterval,
        sourceText: String,
        translatedText: String,
        isFallback: Bool = false
    ) {
        self.id = id
        self.speaker = speaker
        self.start = start
        self.end = end
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.isFallback = isFallback
    }
}

/// 逐片段翻译结果。
public struct TranslationResult: Codable, Sendable, Equatable {
    /// 翻译片段列表（保持与原始 Segment 的 ID 及顺序一致）。
    public var segments: [TranslatedSegment]
    /// 目标语言。
    public var targetLanguage: String
    /// 所使用的提示词版本。
    public var promptVersion: String

    public init(
        segments: [TranslatedSegment],
        targetLanguage: String,
        promptVersion: String
    ) {
        self.segments = segments
        self.targetLanguage = targetLanguage
        self.promptVersion = promptVersion
    }
}

/// 后处理执行进度通知事件。
public struct PostProcessingProgress: Sendable, Equatable {
    /// 进度所属阶段。
    public enum Stage: String, Sendable, Equatable {
        /// 切片要点提炼中（Map 阶段）。
        case chunkSummarizing = "chunk_summarizing"
        /// 最终总结汇总中（Reduce 阶段）。
        case aggregating = "aggregating"
        /// 待办事项提取中。
        case extractingActionItems = "extracting_action_items"
        /// 翻译进行中。
        case translating = "translating"
        /// 全部完成。
        case completed = "completed"
    }

    /// 当前步骤编号（从 1 开始递增）。
    public var currentStep: Int
    /// 总步骤数。
    public var totalSteps: Int
    /// 当前执行阶段。
    public var stage: Stage
    /// 人类可读的进度说明文案。
    public var message: String

    public init(
        currentStep: Int,
        totalSteps: Int,
        stage: Stage,
        message: String
    ) {
        self.currentStep = currentStep
        self.totalSteps = totalSteps
        self.stage = stage
        self.message = message
    }
}
