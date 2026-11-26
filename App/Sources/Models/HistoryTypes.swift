import Foundation
import ScribeAI
import ScribeCore
import ScribeStorage
import SwiftUI

/// 历史主窗口 Scene 标识符。
public enum HistoryWindowID {
    public static let main = "history"
}

/// 异步休眠函数类型（用于防抖与撤销定时器的测试注入）。
public typealias AsyncSleeper = @Sendable (Duration) async throws -> Void

/// 默认系统休眠实现。
public let defaultAsyncSleeper: AsyncSleeper = { duration in
    try await Task.sleep(for: duration)
}

/// 按会话分组的搜索结果。
public struct SearchSessionGroup: Identifiable, Equatable, Sendable {
    public var id: UUID { sessionId }
    public let sessionId: UUID
    public let sessionTitle: String
    public let sessionStartedAt: Date?
    public let hits: [SearchResult]

    public init(
        sessionId: UUID,
        sessionTitle: String,
        sessionStartedAt: Date?,
        hits: [SearchResult]
    ) {
        self.sessionId = sessionId
        self.sessionTitle = sessionTitle
        self.sessionStartedAt = sessionStartedAt
        self.hits = hits
    }
}

/// 待确认删除的会话记录（5 秒内可撤销）。
public struct PendingSessionDeletion: Equatable, Sendable {
    public let session: SessionRecord
    public let deletedAt: Date

    public init(session: SessionRecord, deletedAt: Date = Date()) {
        self.session = session
        self.deletedAt = deletedAt
    }
}

/// 待用户确认后才发送的 AI 操作类型。
public enum PendingAIAction: Equatable, Sendable {
    case summarize
    case translate(targetLanguage: String)
    case cleanLLM

    /// 操作名称（用于确认对话框标题与正文）。
    public var displayTitle: String {
        switch self {
        case .summarize:
            return NSLocalizedString("生成摘要与待办", comment: "")
        case let .translate(targetLanguage):
            return String(
                format: NSLocalizedString("翻译为 %@", comment: ""),
                targetLanguage
            )
        case .cleanLLM:
            return NSLocalizedString("清理文本（LLM）", comment: "")
        }
    }
}

/// 发送前隐私确认模型：展示发送范围与目标服务 host，用户确认后才允许发送。
public struct AISendConfirmation: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let action: PendingAIAction
    public let segmentCount: Int
    public let characterCount: Int
    public let targetHost: String
    public let modelName: String

    public init(
        id: UUID = UUID(),
        action: PendingAIAction,
        segmentCount: Int,
        characterCount: Int,
        targetHost: String,
        modelName: String
    ) {
        self.id = id
        self.action = action
        self.segmentCount = segmentCount
        self.characterCount = characterCount
        self.targetHost = targetHost
        self.modelName = modelName
    }
}

/// AI 后处理执行状态。
public enum AIProcessingStatus: Equatable, Sendable {
    case idle
    case running(actionTitle: String, currentStep: Int, totalSteps: Int, message: String)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// 翻译目标语言预设项。
public struct TranslationLanguageOption: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    public static let presets: [TranslationLanguageOption] = [
        TranslationLanguageOption(id: "英语", displayName: "英语 (English)"),
        TranslationLanguageOption(id: "日语", displayName: "日语 (日本語)"),
        TranslationLanguageOption(id: "韩语", displayName: "韩语 (한국어)"),
        TranslationLanguageOption(id: "法语", displayName: "法语 (Français)"),
        TranslationLanguageOption(id: "德语", displayName: "德语 (Deutsch)"),
        TranslationLanguageOption(id: "西班牙语", displayName: "西班牙语 (Español)"),
        TranslationLanguageOption(id: "简体中文", displayName: "简体中文")
    ]
}

// MARK: - 高亮构建器（UTF-16 偏移安全转换至 SwiftUI AttributedString）

/// 将 `SearchResult` 的 UTF-16 偏移范围安全转换为 SwiftUI `AttributedString`。
public enum SearchHighlightBuilder {
    /// 将原始文本与 UTF-16 偏移区间数组转换为带高亮样式的 `AttributedString`。
    /// - Parameters:
    ///   - text: 原始文本。
    ///   - utf16Ranges: UTF-16 编码单元偏移范围（如 `SearchResult.utf16HighlightRanges`）。
    /// - Returns: 带高亮背景与加粗样式的 `AttributedString`。
    public static func attributedString(
        text: String,
        utf16Ranges: [Range<Int>]
    ) -> AttributedString {
        var attributed = AttributedString(text)
        let utf16View = text.utf16
        let totalUnits = utf16View.count
        guard totalUnits > 0, !utf16Ranges.isEmpty else {
            return attributed
        }

        for rawRange in utf16Ranges {
            let clampedLower = max(0, min(rawRange.lowerBound, totalUnits))
            let clampedUpper = max(clampedLower, min(rawRange.upperBound, totalUnits))
            guard clampedLower < clampedUpper else { continue }

            let utf16Start = utf16View.index(utf16View.startIndex, offsetBy: clampedLower)
            let utf16End = utf16View.index(utf16View.startIndex, offsetBy: clampedUpper)

            // 使用 samePosition(in:) 兼容代理对（emoji 等非 BMP 字符）
            let stringStart = utf16Start.samePosition(in: text)
                ?? String.Index(utf16Start, within: text)
            let stringEnd = utf16End.samePosition(in: text)
                ?? String.Index(utf16End, within: text)

            guard let sStart = stringStart,
                  let sEnd = stringEnd,
                  sStart < sEnd,
                  let attrStart = AttributedString.Index(sStart, within: attributed),
                  let attrEnd = AttributedString.Index(sEnd, within: attributed),
                  attrStart < attrEnd else {
                continue
            }

            let attrRange = attrStart..<attrEnd
            attributed[attrRange].backgroundColor = Color.yellow.opacity(0.35)
            attributed[attrRange].foregroundColor = .primary
            attributed[attrRange].inlinePresentationIntent = .stronglyEmphasized
        }

        return attributed
    }

    /// 便捷方法：直接从 `SearchResult` 构建高亮 `AttributedString`。
    public static func attributedString(for result: SearchResult) -> AttributedString {
        attributedString(text: result.text, utf16Ranges: result.utf16HighlightRanges)
    }
}

// MARK: - 摘要与待办持久化编解码

/// 将 `MeetingSummary` 与 `[ActionItem]` 序列化为可读 Markdown 存入 `SessionRecord.summary`，
/// 并在重新打开会话时解析出待办列表以便点击来源时间戳跳转。
public enum SummaryStorageCodec {
    private static let actionItemsHeader = "## 待办事项"

    /// 组合摘要 Markdown 与待办事项列表为单一 Markdown 文本。
    public static func encode(summary: MeetingSummary, actionItems: [ActionItem]) -> String {
        var markdown = summary.toMarkdown()
        guard !actionItems.isEmpty else {
            return markdown
        }

        var lines: [String] = ["", actionItemsHeader]
        for item in actionItems {
            let timeTag = "[\(HistoryTimeFormatter.formatTimestamp(item.timestamp))]"
            var meta: [String] = []
            if let assignee = item.assignee, !assignee.isEmpty {
                meta.append("@\(assignee)")
            }
            if let dueDate = item.dueDate, !dueDate.isEmpty {
                meta.append("截止: \(dueDate)")
            }
            let suffix = meta.isEmpty ? "" : "（\(meta.joined(separator: " · "))）"
            lines.append("- \(timeTag) \(item.content)\(suffix)")
        }
        markdown += "\n" + lines.joined(separator: "\n")
        return markdown
    }

    /// 从已持久化的 `SessionRecord.summary` Markdown 中解析出待办事项（含时间戳）。
    /// - Parameters:
    ///   - markdown: 存储在 `SessionRecord.summary` 中的文本。
    ///   - segments: 当前会话片段列表（用于匹配最接近的 `sourceSegmentId`）。
    public static func parseActionItems(
        from markdown: String?,
        matching segments: [Segment]
    ) -> [ActionItem] {
        guard let markdown, !markdown.isEmpty else { return [] }
        let lines = markdown.components(separatedBy: .newlines)
        guard let headerIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == actionItemsHeader }) else {
            return []
        }

        var items: [ActionItem] = []
        let pattern = #"^-\s+\[(\d{1,2}:\d{2}(?::\d{2})?)\]\s+(.+)$"#
        let regex = try? NSRegularExpression(pattern: pattern)

        for line in lines.dropFirst(headerIndex + 1) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## ") || trimmed.hasPrefix("# ") {
                break
            }
            guard !trimmed.isEmpty, let regex else { continue }
            let nsLine = trimmed as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            guard let match = regex.firstMatch(in: trimmed, range: fullRange),
                  match.numberOfRanges >= 3 else {
                continue
            }

            let timeString = nsLine.substring(with: match.range(at: 1))
            let content = nsLine.substring(with: match.range(at: 2))
            let seconds = HistoryTimeFormatter.parseTimestamp(timeString) ?? 0
            let matchedSegment = findClosestSegment(to: seconds, in: segments)

            items.append(ActionItem(
                content: content,
                timestamp: matchedSegment?.start ?? seconds,
                sourceSegmentId: matchedSegment?.id
            ))
        }
        return items
    }

    /// 去除 `## 待办事项` 部分后的纯摘要正文，避免详情页重复展示待办。
    public static func summaryBodyWithoutActionItems(from markdown: String) -> String {
        let lines = markdown.components(separatedBy: .newlines)
        guard let headerIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == actionItemsHeader }) else {
            return markdown
        }
        return lines[..<headerIndex]
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func findClosestSegment(to timestamp: TimeInterval, in segments: [Segment]) -> Segment? {
        guard !segments.isEmpty else { return nil }
        var closest = segments[0]
        var minDiff = abs(segments[0].start - timestamp)
        for seg in segments.dropFirst() {
            let diff = abs(seg.start - timestamp)
            if diff < minDiff {
                minDiff = diff
                closest = seg
            }
        }
        return closest
    }
}

// MARK: - 轻量时间格式化器

/// 避免在 SwiftUI 列表行渲染中反复创建 `DateFormatter` 的轻量时间工具。
public enum HistoryTimeFormatter {
    /// 将相对秒数格式化为 `MM:SS` 或 `HH:MM:SS`。
    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        } else {
            return String(format: "%02d:%02d", m, s)
        }
    }

    /// 解析 `MM:SS` 或 `HH:MM:SS` 为秒数。
    public static func parseTimestamp(_ text: String) -> TimeInterval? {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        if parts.count == 2 {
            return TimeInterval(parts[0] * 60 + parts[1])
        } else if parts.count == 3 {
            return TimeInterval(parts[0] * 3600 + parts[1] * 60 + parts[2])
        }
        return nil
    }

    /// 格式化会话时长文本。
    public static func formatDuration(startedAt: Date, endedAt: Date?) -> String? {
        guard let endedAt else { return nil }
        let seconds = max(0, endedAt.timeIntervalSince(startedAt))
        return formatTimestamp(seconds)
    }

    /// 格式化引擎显示名称。
    public static func engineDisplayName(_ engine: ASREngineKind) -> String {
        switch engine {
        case .appleSpeech:
            return "Apple Speech"
        case .whisper:
            return "Whisper"
        case .cloud:
            return "Cloud"
        }
    }

    /// 格式化清理回退原因。
    public static func fallbackReasonText(_ reason: FallbackReason?) -> String {
        switch reason {
        case .editDistanceExceeded:
            return NSLocalizedString("编辑距离超限，已保留原文", comment: "")
        case .numbersMismatch:
            return NSLocalizedString("数字变化，已保留原文", comment: "")
        case .englishMismatch:
            return NSLocalizedString("英文词变化，已保留原文", comment: "")
        case .abnormalLength:
            return NSLocalizedString("长度变化异常，已保留原文", comment: "")
        case .llmError:
            return NSLocalizedString("模型调用失败，已保留原文", comment: "")
        case .parsingError:
            return NSLocalizedString("响应解析失败，已保留原文", comment: "")
        case .missingInResponse:
            return NSLocalizedString("响应遗漏该片段，已保留原文", comment: "")
        case nil:
            return NSLocalizedString("已回退原文", comment: "")
        }
    }
}

// MARK: - 可注入服务协议（用于导出与 AI 后处理单元测试）

/// 历史会话导出服务协议。
public protocol HistoryExporting: Sendable {
    func export(
        session: SessionRecord,
        segments: [Segment],
        format: ExportFormat,
        options: ExportOptions,
        to destinationURL: URL
    ) async throws
}

/// 生产默认导出服务：在后台线程调用 `ScribeExporter.export` 并写入文件。
public struct DefaultHistoryExporter: HistoryExporting {
    public init() {}

    public func export(
        session: SessionRecord,
        segments: [Segment],
        format: ExportFormat,
        options: ExportOptions,
        to destinationURL: URL
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            let data = ScribeExporter.export(
                session: session,
                segments: segments,
                format: format,
                options: options
            )
            try data.write(to: destinationURL, options: .atomic)
        }.value
    }
}

/// 会议后处理服务协议（封装 `MeetingPostProcessor`）。
public protocol HistoryPostProcessing: Sendable {
    func summarize(
        segments: [Segment],
        session: SessionRecord?,
        progress: AsyncStream<PostProcessingProgress>.Continuation?
    ) async throws -> MeetingSummary

    func extractActionItems(
        segments: [Segment],
        progress: AsyncStream<PostProcessingProgress>.Continuation?
    ) async throws -> ActionItemResult

    func translate(
        segments: [Segment],
        to targetLanguage: String,
        progress: AsyncStream<PostProcessingProgress>.Continuation?
    ) async throws -> TranslationResult
}

/// 基于 `ScribeAI.MeetingPostProcessor` 的默认实现。
public final class DefaultHistoryPostProcessor: HistoryPostProcessing {
    private let processor: MeetingPostProcessor

    public init(configuration: LLMConfiguration) {
        let client = OpenAICompatibleClient(configuration: configuration)
        self.processor = MeetingPostProcessor(client: client, configuration: configuration)
    }

    public init(processor: MeetingPostProcessor) {
        self.processor = processor
    }

    public func summarize(
        segments: [Segment],
        session: SessionRecord?,
        progress: AsyncStream<PostProcessingProgress>.Continuation?
    ) async throws -> MeetingSummary {
        try await processor.summarize(segments: segments, session: session, progress: progress)
    }

    public func extractActionItems(
        segments: [Segment],
        progress: AsyncStream<PostProcessingProgress>.Continuation?
    ) async throws -> ActionItemResult {
        try await processor.extractActionItems(segments: segments, progress: progress)
    }

    public func translate(
        segments: [Segment],
        to targetLanguage: String,
        progress: AsyncStream<PostProcessingProgress>.Continuation?
    ) async throws -> TranslationResult {
        try await processor.translate(segments: segments, to: targetLanguage, progress: progress)
    }
}

/// 文本清理服务协议（封装 `TranscriptCleaner`）。
public protocol HistoryCleaning: Sendable {
    func clean(
        segments: [Segment],
        progress: AsyncStream<CleaningProgress>.Continuation?
    ) async throws -> TranscriptCleaningResult
}

/// 基于 `ScribeAI.TranscriptCleaner` 的默认实现。
public final class DefaultHistoryCleaner: HistoryCleaning {
    private let cleaner: TranscriptCleaner

    public init(configuration: CleaningConfiguration, llmConfiguration: LLMConfiguration?) {
        let client: (any LLMClient)? = llmConfiguration.map { OpenAICompatibleClient(configuration: $0) }
        self.cleaner = TranscriptCleaner(client: client, configuration: configuration)
    }

    public init(cleaner: TranscriptCleaner) {
        self.cleaner = cleaner
    }

    public func clean(
        segments: [Segment],
        progress: AsyncStream<CleaningProgress>.Continuation?
    ) async throws -> TranscriptCleaningResult {
        try await cleaner.clean(segments: segments, progress: progress)
    }
}
