import Foundation
import ScribeCore

/// 字幕拆行处理器（D-4 核心规则）：
/// 单行最长字数（默认 20 个字符，可配置），单条字幕最长时长（默认 7 秒），
/// 长片段按标点优先拆分，时间按字数比例分配。
public enum SubtitleSplitter {
    private static let primaryPunctuation: Set<Character> = ["。", "！", "？", "…", "\n", ".", "!", "?"]
    private static let secondaryPunctuation: Set<Character> = ["，", "、", "；", "：", ",", ";", ":"]
    private static let closingQuotes: Set<Character> = ["”", "\"", "’", "'", "）", ")", "》", "]", "】"]

    /// 对片段列表进行字幕拆分。
    public static func splitSegments(
        _ segments: [Segment],
        maxCharactersPerLine: Int,
        maxSubtitleDuration: TimeInterval
    ) -> [Segment] {
        var result: [Segment] = []
        for segment in segments {
            let split = splitSegment(
                segment,
                maxCharactersPerLine: maxCharactersPerLine,
                maxSubtitleDuration: maxSubtitleDuration
            )
            result.append(contentsOf: split)
        }
        return result
    }

    /// 拆分单个片段（若无需拆分则返回原片段）。
    public static func splitSegment(
        _ segment: Segment,
        maxCharactersPerLine: Int,
        maxSubtitleDuration: TimeInterval
    ) -> [Segment] {
        let duration = max(0, segment.end - segment.start)
        let trimmedText = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedText.isEmpty {
            return []
        }

        let charCount = trimmedText.count
        // 若字数与时长都在限制内，无需拆分
        if charCount <= maxCharactersPerLine && duration <= maxSubtitleDuration {
            return [Segment(
                id: segment.id,
                speaker: segment.speaker,
                start: segment.start,
                end: segment.end,
                text: trimmedText,
                isFinal: segment.isFinal,
                confidence: segment.confidence
            )]
        }

        // 计算有效单片最大字数限制：
        // 时长按字数比例分配，若 duration > maxSubtitleDuration，则字数上限需相应缩小
        let effectiveMaxChars: Int
        if duration > maxSubtitleDuration && duration > 0 {
            let durationRatio = maxSubtitleDuration / duration
            let charsByDuration = Int(floor(Double(charCount) * durationRatio))
            effectiveMaxChars = min(maxCharactersPerLine, max(1, charsByDuration))
        } else {
            effectiveMaxChars = maxCharactersPerLine
        }

        let textChunks = splitText(trimmedText, maxChars: effectiveMaxChars)
        guard textChunks.count > 1 else {
            return [Segment(
                id: segment.id,
                speaker: segment.speaker,
                start: segment.start,
                end: segment.end,
                text: trimmedText,
                isFinal: segment.isFinal,
                confidence: segment.confidence
            )]
        }

        let totalChars = textChunks.reduce(0) { $0 + max(1, $1.count) }
        var currentStart = segment.start
        var splitSegments: [Segment] = []

        for (index, chunk) in textChunks.enumerated() {
            let chunkChars = max(1, chunk.count)
            let isLast = (index == textChunks.count - 1)
            let chunkDuration = isLast
                ? (segment.end - currentStart)
                : (duration * (Double(chunkChars) / Double(totalChars)))
            let chunkEnd = isLast ? segment.end : (currentStart + chunkDuration)

            splitSegments.append(Segment(
                id: UUID(),
                speaker: segment.speaker,
                start: currentStart,
                end: chunkEnd,
                text: chunk,
                isFinal: segment.isFinal,
                confidence: segment.confidence
            ))
            currentStart = chunkEnd
        }

        return splitSegments
    }

    /// 递归将文本切分为不超过 maxChars 的若干片段（标点优先）。
    public static func splitText(_ text: String, maxChars: Int) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else {
            return trimmed.isEmpty ? [] : [trimmed]
        }

        let splitIdx = findSplitIndex(in: trimmed, maxChars: maxChars)
        let firstPart = String(trimmed[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let secondPart = String(trimmed[splitIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)

        var result: [String] = []
        if !firstPart.isEmpty {
            if firstPart.count > maxChars {
                result.append(contentsOf: splitText(firstPart, maxChars: maxChars))
            } else {
                result.append(firstPart)
            }
        }
        if !secondPart.isEmpty {
            if secondPart.count > maxChars {
                result.append(contentsOf: splitText(secondPart, maxChars: maxChars))
            } else {
                result.append(secondPart)
            }
        }
        return result
    }

    /// 在前 maxChars 字符窗口内寻找最佳拆分点。
    private static func findSplitIndex(in text: String, maxChars: Int) -> String.Index {
        let prefixEndIndex = text.index(text.startIndex, offsetBy: min(maxChars, text.count))
        let prefix = text[..<prefixEndIndex]

        // 优先级 1：主要句末标点（。！？…\n.!?）
        if let primaryIdx = findLastPunctuation(in: prefix, from: primaryPunctuation, minOffset: 2) {
            return advancePastQuotes(in: text, after: primaryIdx)
        }

        // 优先级 2：次要句中标点（，、；：,;:）
        if let secondaryIdx = findLastPunctuation(in: prefix, from: secondaryPunctuation, minOffset: 2) {
            return advancePastQuotes(in: text, after: secondaryIdx)
        }

        // 优先级 3：空格（中英混排或英文单词边界）
        if let spaceIdx = prefix.lastIndex(where: { $0.isWhitespace }), spaceIdx > text.startIndex {
            return text.index(after: spaceIdx)
        }

        // 兜底：若强制拆分点正好在英文单词中间，尝试向前回退到词首
        let cutIndex = prefixEndIndex
        if cutIndex < text.endIndex {
            let prevChar = text[text.index(before: cutIndex)]
            let nextChar = text[cutIndex]
            if isWordCharacter(prevChar) && isWordCharacter(nextChar) {
                // 回退寻找前一个空格或标点
                var fallbackIdx = text.index(before: cutIndex)
                while fallbackIdx > text.startIndex {
                    let c = text[fallbackIdx]
                    if c.isWhitespace {
                        return text.index(after: fallbackIdx)
                    }
                    if primaryPunctuation.contains(c) || secondaryPunctuation.contains(c) {
                        return advancePastQuotes(in: text, after: fallbackIdx)
                    }
                    fallbackIdx = text.index(before: fallbackIdx)
                }
            }
        }

        // 终极兜底：直接在 maxChars 处截断
        return prefixEndIndex
    }

    private static func findLastPunctuation(
        in text: Substring,
        from punctuationSet: Set<Character>,
        minOffset: Int
    ) -> String.Index? {
        var currentIndex = text.endIndex
        while currentIndex > text.startIndex {
            currentIndex = text.index(before: currentIndex)
            let offset = text.distance(from: text.startIndex, to: currentIndex)
            if offset >= minOffset - 1 && punctuationSet.contains(text[currentIndex]) {
                return currentIndex
            }
        }
        return nil
    }

    private static func advancePastQuotes(in text: String, after punctIdx: String.Index) -> String.Index {
        let afterIdx = text.index(after: punctIdx)
        if afterIdx < text.endIndex && closingQuotes.contains(text[afterIdx]) {
            return text.index(after: afterIdx)
        }
        return afterIdx
    }

    private static func isWordCharacter(_ char: Character) -> Bool {
        char.isLetter || char.isNumber
    }
}
