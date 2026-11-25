import Foundation
import ScribeCore

/// 全文检索命中结果条目。
public struct SearchResult: Sendable, Identifiable, Equatable {
    /// 片段 ID
    public let id: UUID
    /// 所属会话 ID
    public let sessionId: UUID
    /// 说话人（我 / 对方）
    public let speaker: Speaker
    /// 片段起始时间（相对会话起点，秒）
    public let start: TimeInterval
    /// 片段结束时间（相对会话起点，秒）
    public let end: TimeInterval
    /// 原始转写文本
    public let text: String
    /// 转写置信度（可选）
    public let confidence: Float?
    /// 在原始文本中的高亮命中范围（Swift 原生 Range<String.Index>，已合并重叠且按升序排列）
    public let highlightRanges: [Range<String.Index>]

    /// 在原始文本中的 UTF-16 偏移范围（用于 NSAttributedString / NSRange 等消费）
    public var nsHighlightRanges: [NSRange] {
        highlightRanges.map { NSRange($0, in: text) }
    }

    /// 在原始文本中的字符索引偏移区间（如 0..<4）
    public var utf16HighlightRanges: [Range<Int>] {
        nsHighlightRanges.map { $0.location..<($0.location + $0.length) }
    }

    public init(
        id: UUID,
        sessionId: UUID,
        speaker: Speaker,
        start: TimeInterval,
        end: TimeInterval,
        text: String,
        confidence: Float? = nil,
        highlightRanges: [Range<String.Index>] = []
    ) {
        self.id = id
        self.sessionId = sessionId
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
        self.confidence = confidence
        self.highlightRanges = highlightRanges
    }
}
