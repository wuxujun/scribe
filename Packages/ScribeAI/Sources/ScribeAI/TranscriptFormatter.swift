import Foundation
import ScribeCore

/// 将转写片段（Segment）格式化为易读文本与 Token 估算工具。
///
/// 遵循规则：
/// 1. 仅使用 `isFinal == true` 的最终片段（过滤掉易变的草稿 volatile 片段）；
/// 2. 按起始时间从小到大排序；
/// 3. 说话人根据 `Speaker` 映射（`.me` -> "我"，`.remote` -> "对方"）；
/// 4. 时间格式化为 `[HH:MM:SS]` 形式。
public enum TranscriptFormatter {
    /// 格式化时间戳秒数为 `[HH:MM:SS]` 字符串。
    /// - Parameter seconds: 相对会话起点的秒数（>= 0）。
    /// - Returns: 形如 `[00:12:30]` 的时间戳字符串。
    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let totalSeconds = max(0, Int(seconds))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        return String(format: "[%02d:%02d:%02d]", hours, minutes, secs)
    }

    /// 说话人本地化显示标签。
    /// - Parameter speaker: 说话人枚举。
    /// - Returns: 说话人中文名称（"我" 或 "对方"）。
    public static func speakerLabel(_ speaker: Speaker) -> String {
        switch speaker {
        case .me:
            return "我"
        case .remote:
            return "对方"
        }
    }

    /// 将单个片段格式化为标准对话单行文本。
    ///
    /// 格式示例：`[00:12:30] 对方: 大家好，我们开始今天的会议`
    /// - Parameter segment: 转写片段。
    /// - Returns: 格式化后的单行字符串。
    public static func formatSegment(_ segment: Segment) -> String {
        let time = formatTimestamp(segment.start)
        let speaker = speakerLabel(segment.speaker)
        return "\(time) \(speaker): \(segment.text)"
    }

    /// 将单个片段格式化为包含唯一 ID 标签的对话行，便于 LLM 进行 ID 映射与回传。
    ///
    /// 格式示例：`[00:12:30] [id:A1B2C3D4-...] 对方: 大家好`
    /// - Parameter segment: 转写片段。
    /// - Returns: 带 ID 标签的单行字符串。
    public static func formatSegmentWithID(_ segment: Segment) -> String {
        let time = formatTimestamp(segment.start)
        let speaker = speakerLabel(segment.speaker)
        return "\(time) [id:\(segment.id.uuidString)] \(speaker): \(segment.text)"
    }

    /// 将片段列表过滤、排序并拼接为完整的转写文本。
    ///
    /// - Parameter segments: 原始片段列表（会自动剔除 `isFinal == false` 并按时间排序）。
    /// - Returns: 换行符拼接的转写全文。
    public static func format(segments: [Segment]) -> String {
        let finals = segments
            .filter { $0.isFinal }
            .sorted { $0.start < $1.start }
        return finals.map { formatSegment($0) }.joined(separator: "\n")
    }

    /// 估算给定文本的大致 Token 数量。
    ///
    /// 【Token 估算算法说明与原理】：
    /// 1. CJK 字符（中日韩统一表意文字及扩展区）：
    ///    在现代主流大模型 BPE 分词器（如 OpenAI o200k_base / cl100k_base）中，
    ///    一个汉字通常对应 1 ~ 1.5 个 token。为避免长文本在分块边界超限，
    ///    本算法对每个 CJK 字符按 1.2 token 偏保守估算。
    /// 2. ASCII 与英文单词：
    ///    标准英文单词平均 4 个字母，约对应 1.3 token，即每个英文字符约 0.35 token。
    /// 3. 空白字符与换行：
    ///    单字符换行/空格通常合并或计 0.5 token。
    /// 4. 标点符号：
    ///    中英文标点约计 0.6 token。
    /// 5. 结果向上取整，且非空文本至少计 1 个 token。
    /// - Parameter text: 待估算的纯文本。
    /// - Returns: 估算的 Token 数。
    public static func estimateTokens(in text: String) -> Int {
        if text.isEmpty { return 0 }
        var tokenCount: Double = 0
        for scalar in text.unicodeScalars {
            if isCJK(scalar) {
                tokenCount += 1.2
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                tokenCount += 0.5
            } else if CharacterSet.punctuationCharacters.contains(scalar) {
                tokenCount += 0.6
            } else {
                tokenCount += 0.35
            }
        }
        return max(1, Int(ceil(tokenCount)))
    }

    /// 估算一组片段格式化后的 Token 总数。
    /// - Parameter segments: 原始片段列表。
    /// - Returns: 估算的 Token 数。
    public static func estimateTokens(for segments: [Segment]) -> Int {
        let formatted = format(segments: segments)
        return estimateTokens(in: formatted)
    }

    /// 判断 Unicode Scalar 是否属于 CJK 常用字符区间。
    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        let val = scalar.value
        return (0x4E00...0x9FFF).contains(val) ||   // CJK Unified Ideographs
               (0x3400...0x4DBF).contains(val) ||   // CJK Extension A
               (0x20000...0x2A6DF).contains(val) || // CJK Extension B
               (0xF900...0xFAFF).contains(val) ||   // CJK Compatibility Ideographs
               (0x3000...0x303F).contains(val)      // CJK Symbols and Punctuation
    }
}
