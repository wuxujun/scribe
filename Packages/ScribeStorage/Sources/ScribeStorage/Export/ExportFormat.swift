import Foundation

/// 导出会话支持的格式（AGENTS.md 任务 D-4）。
public enum ExportFormat: String, Sendable, CaseIterable, Codable {
    /// 纯文本格式 (.txt)。
    case txt
    /// Markdown 格式 (.md)。
    case markdown
    /// SubRip 字幕格式 (.srt)。
    case srt
    /// WebVTT 字幕格式 (.vtt)。
    case vtt
    /// JSON 数据交换格式 (.json)。
    case json

    /// 文件的扩展名（不含前导点）。
    public var fileExtension: String {
        switch self {
        case .txt: return "txt"
        case .markdown: return "md"
        case .srt: return "srt"
        case .vtt: return "vtt"
        case .json: return "json"
        }
    }

    /// 对应的 MIME 类型。
    public var mimeType: String {
        switch self {
        case .txt: return "text/plain; charset=utf-8"
        case .markdown: return "text/markdown; charset=utf-8"
        case .srt: return "application/x-subrip"
        case .vtt: return "text/vtt; charset=utf-8"
        case .json: return "application/json; charset=utf-8"
        }
    }

    /// 用户友好的显示名称。
    public var displayName: String {
        switch self {
        case .txt: return "纯文本 (TXT)"
        case .markdown: return "Markdown"
        case .srt: return "SRT 字幕"
        case .vtt: return "VTT 字幕"
        case .json: return "JSON 数据"
        }
    }
}
