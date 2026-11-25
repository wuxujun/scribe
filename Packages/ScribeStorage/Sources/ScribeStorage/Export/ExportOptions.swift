import Foundation
import ScribeCore

/// Markdown 排版样式。
public enum MarkdownStyle: String, Sendable, CaseIterable, Codable {
    /// 段落样式（每段空行分隔）。
    case paragraph
    /// 无序列表样式（`- ` 开头）。
    case list
}

/// 导出选项配置（AGENTS.md 任务 D-4）。
public struct ExportOptions: Sendable, Equatable {
    /// 是否在文本/字幕中显示说话人标识（默认 true）。
    public var showSpeaker: Bool
    /// 本机用户（me）说话人显示文案（默认「我」）。
    public var meSpeakerLabel: String
    /// 对方（remote）说话人显示文案（默认「对方」）。
    public var remoteSpeakerLabel: String
    /// 是否在文本/Markdown中显示时间戳（默认 true）。
    public var showTimestamp: Bool
    /// 是否合并相邻且同一说话人的片段（默认 false）。
    public var mergeAdjacentSpeakerSegments: Bool
    /// 单行字幕最长字数（默认 20 个字符）。
    public var maxCharactersPerLine: Int
    /// 单条字幕最长持续时间（单位秒，默认 7.0 秒）。
    public var maxSubtitleDuration: TimeInterval
    /// 本地时区（用于格式化开始时间，默认当前时区）。
    public var timeZone: TimeZone
    /// 语言区域（用于格式化日期时间，默认 zh_CN）。
    public var locale: Locale
    /// Markdown 导出样式（默认 .paragraph）。
    public var markdownStyle: MarkdownStyle
    /// 日期格式（默认 "yyyy-MM-dd HH:mm:ss"）。
    public var dateFormat: String

    public init(
        showSpeaker: Bool = true,
        meSpeakerLabel: String = "我",
        remoteSpeakerLabel: String = "对方",
        showTimestamp: Bool = true,
        mergeAdjacentSpeakerSegments: Bool = false,
        maxCharactersPerLine: Int = 20,
        maxSubtitleDuration: TimeInterval = 7.0,
        timeZone: TimeZone = .current,
        locale: Locale = Locale(identifier: "zh_CN"),
        markdownStyle: MarkdownStyle = .paragraph,
        dateFormat: String = "yyyy-MM-dd HH:mm:ss"
    ) {
        self.showSpeaker = showSpeaker
        self.meSpeakerLabel = meSpeakerLabel
        self.remoteSpeakerLabel = remoteSpeakerLabel
        self.showTimestamp = showTimestamp
        self.mergeAdjacentSpeakerSegments = mergeAdjacentSpeakerSegments
        self.maxCharactersPerLine = max(1, maxCharactersPerLine)
        self.maxSubtitleDuration = max(0.1, maxSubtitleDuration)
        self.timeZone = timeZone
        self.locale = locale
        self.markdownStyle = markdownStyle
        self.dateFormat = dateFormat
    }

    /// 获取指定 Speaker 的显示文案。
    public func label(for speaker: Speaker) -> String {
        switch speaker {
        case .me: return meSpeakerLabel
        case .remote: return remoteSpeakerLabel
        }
    }
}
