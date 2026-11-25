import Foundation
import ScribeCore

/// 文本清理模式。
public enum CleaningMode: String, Codable, Sendable, CaseIterable {
    /// 本地规则模式：无需调用大模型，基于正则表达式与语法规则清洗口癖并补齐标点。
    case ruleBased
    /// 大模型模式：调用大模型进行上下文感知的语义级文本规范化。
    case llm
}

/// 触发安全回退的原因分类。
public enum FallbackReason: String, Codable, Sendable, Equatable {
    /// 清理前后编辑距离比例超过设定阈值（默认 > 30%）。
    case editDistanceExceeded
    /// 原文与清理后文本中的数字内容不一致（数值改动、增删）。
    case numbersMismatch
    /// 原文与清理后文本中的英文单词或专有名词不一致（增删或改写）。
    case englishMismatch
    /// 长度变化异常（清理后文本过短、过长或异常变为空）。
    case abnormalLength
    /// 大语言模型请求或网络调用失败。
    case llmError
    /// 大模型返回内容无法解析为有效 JSON 或结构不匹配。
    case parsingError
    /// 大模型响应结果中遗漏了该片段 ID。
    case missingInResponse
}

/// 清理后的片段数据结构。
///
/// 严格遵守保留原文原则：
/// - 同时包含 `originalText` 与 `cleanedText`；
/// - 明确记录是否触发回退及具体原因；
/// - 绝不修改原始 `Segment` 结构。
public struct CleanedSegment: Codable, Sendable, Identifiable, Equatable {
    /// 对应原始 Segment.id。
    public var id: UUID
    /// 说话人。
    public var speaker: Speaker
    /// 片段起始时间（秒）。
    public var start: TimeInterval
    /// 片段结束时间（秒）。
    public var end: TimeInterval
    /// 原始转写文本。
    public var originalText: String
    /// 清理后的文本（若回退则等于 originalText）。
    public var cleanedText: String
    /// 是否触发回退保护。
    public var isFallback: Bool
    /// 触发回退的具体原因（未回退时为 nil）。
    public var fallbackReason: FallbackReason?

    public init(
        id: UUID,
        speaker: Speaker,
        start: TimeInterval,
        end: TimeInterval,
        originalText: String,
        cleanedText: String,
        isFallback: Bool = false,
        fallbackReason: FallbackReason? = nil
    ) {
        self.id = id
        self.speaker = speaker
        self.start = start
        self.end = end
        self.originalText = originalText
        self.cleanedText = cleanedText
        self.isFallback = isFallback
        self.fallbackReason = fallbackReason
    }
}

/// 文本清理进度阶段。
public enum CleaningProgressStage: String, Codable, Sendable, Equatable {
    case preparing
    case cleaning
    case completed
}

/// 文本清理进度事件。
public struct CleaningProgress: Codable, Sendable, Equatable {
    public var currentStep: Int
    public var totalSteps: Int
    public var stage: CleaningProgressStage
    public var message: String

    public init(currentStep: Int, totalSteps: Int, stage: CleaningProgressStage, message: String) {
        self.currentStep = currentStep
        self.totalSteps = totalSteps
        self.stage = stage
        self.message = message
    }
}

/// 文本清理整体处理结果。
public struct TranscriptCleaningResult: Codable, Sendable, Equatable {
    /// 清理后的片段列表。
    public var segments: [CleanedSegment]
    /// 所采用的清理模式。
    public var mode: CleaningMode
    /// 片段总数。
    public var totalCount: Int
    /// 成功清理片段数。
    public var cleanedCount: Int
    /// 触发回退片段数。
    public var fallbackCount: Int
    /// 使用的提示词版本（仅在 LLM 模式下有值）。
    public var promptVersion: String?

    public init(
        segments: [CleanedSegment],
        mode: CleaningMode,
        totalCount: Int,
        cleanedCount: Int,
        fallbackCount: Int,
        promptVersion: String? = nil
    ) {
        self.segments = segments
        self.mode = mode
        self.totalCount = totalCount
        self.cleanedCount = cleanedCount
        self.fallbackCount = fallbackCount
        self.promptVersion = promptVersion
    }
}

/// 文本清理配置项。
public struct CleaningConfiguration: Codable, Sendable, Equatable {
    /// 是否启用文本清理（默认关闭 false，遵守 AGENTS.md 约束）。
    public var isEnabled: Bool
    /// 清理模式（默认本地规则 .ruleBased）。
    public var mode: CleaningMode
    /// 最大允许编辑距离比例（默认 0.3 即 30%，超过则触发回退）。
    public var maxEditDistanceRatio: Double
    /// 最小长度比例（默认 0.3，清理后长度低于原文本 30% 则触发回退）。
    public var minLengthRatio: Double
    /// 最大长度比例（默认 1.5，清理后长度高于原文本 150% 则触发回退）。
    public var maxLengthRatio: Double
    /// 大模型模式下的批处理大小（默认 20 条）。
    public var batchSize: Int

    public init(
        isEnabled: Bool = false,
        mode: CleaningMode = .ruleBased,
        maxEditDistanceRatio: Double = 0.3,
        minLengthRatio: Double = 0.3,
        maxLengthRatio: Double = 1.5,
        batchSize: Int = 20
    ) {
        self.isEnabled = isEnabled
        self.mode = mode
        self.maxEditDistanceRatio = maxEditDistanceRatio
        self.minLengthRatio = minLengthRatio
        self.maxLengthRatio = maxLengthRatio
        self.batchSize = batchSize
    }
}

/// 文本清理错误类型。
public enum CleaningError: Error, Sendable, Equatable, LocalizedError {
    /// 文本清理功能未启用。
    case disabled
    /// 处于大模型模式但未提供 LLMClient。
    case missingClient
    /// 清理任务被取消。
    case cancelled
    /// 输入参数非法。
    case invalidInput(String)

    public var errorDescription: String? {
        switch self {
        case .disabled:
            return "Transcript cleaning is disabled"
        case .missingClient:
            return "LLM client is required for .llm mode but not provided"
        case .cancelled:
            return "Transcript cleaning task was cancelled"
        case .invalidInput(let reason):
            return "Invalid input for transcript cleaning: \(reason)"
        }
    }
}
