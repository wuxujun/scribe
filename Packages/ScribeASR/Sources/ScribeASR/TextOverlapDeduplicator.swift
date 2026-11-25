import Foundation
import ScribeCore

/// Whisper 滑动窗口重叠去重与时间戳单调性维护器。
///
/// 职责：
/// 1. 过滤完全落在上一窗口已输出 final 区间内的片段（`seg.end <= lastFinalEnd`）；
/// 2. 比对上一窗口输出文本的后缀与当前片段前缀（中文按字符，忽略标点与空白），去除重复重叠部分；
/// 3. 保证输出片段的时间戳单调不减，且 id 唯一稳定。
public final class TextOverlapDeduplicator: @unchecked Sendable {
    /// 迄今已输出 final 片段的最大结束时间（秒）。
    public private(set) var lastFinalEnd: TimeInterval = 0.0

    /// 近期输出的规范化文字缓存（用于前后缀匹配）。
    private var recentNormalizedText: [Character] = []
    /// 保持的最大比对字符数。
    private let maxHistoryLength: Int

    /// 创建去重器。
    /// - Parameter maxHistoryLength: 参与比对的历史最大字符数（默认 200）。
    public init(maxHistoryLength: Int = 200) {
        self.maxHistoryLength = maxHistoryLength
    }

    /// 重置状态（用于会话重启或跨会话测试）。
    public func reset() {
        lastFinalEnd = 0.0
        recentNormalizedText.removeAll()
    }

    /// 对单次窗口推理产生的一批原始片段执行去重与时间戳校准。
    /// - Parameters:
    ///   - rawSegments: 本次窗口推理输出的原始片段。
    ///   - isFinal: 是否为确定性 final 片段。若为 false（volatile 草稿），仅依据现有历史进行比对和裁剪，不更新 lastFinalEnd 和历史记录。
    /// - Returns: 去重后的片段列表。
    public func deduplicate(segments rawSegments: [Segment], isFinal: Bool = true) -> [Segment] {
        var output: [Segment] = []

        for seg in rawSegments {
            // 1. 时间戳过滤：完全落在已输出区间内的片段丢弃
            if seg.end <= lastFinalEnd + 1e-4 {
                continue
            }

            let originalText = WhisperEngine.sanitizeSpecialTokens(seg.text)
            guard !originalText.isEmpty else { continue }

            let segNormChars = Self.normalizeToCharacters(originalText)
            guard !segNormChars.isEmpty else { continue }

            // 2. 文本前后缀匹配（比对已输出文本后缀与新片段前缀）
            let matchLength = findLongestOverlap(
                history: recentNormalizedText,
                candidate: segNormChars
            )

            let deduplicatedText: String
            if matchLength > 0 {
                deduplicatedText = stripNormalizedPrefix(
                    from: originalText,
                    normalizedCount: matchLength
                )
            } else {
                deduplicatedText = originalText
            }

            // 若去重后文本为空，丢弃该片段
            guard !deduplicatedText.isEmpty else {
                continue
            }

            // 3. 时间戳调整，确保单调不减
            let adjustedStart = max(lastFinalEnd, seg.start)
            let adjustedEnd = max(adjustedStart, seg.end)

            // 4. 构造 Segment
            let segment = Segment(
                id: seg.id,
                speaker: seg.speaker,
                start: adjustedStart,
                end: adjustedEnd,
                text: deduplicatedText,
                isFinal: isFinal,
                confidence: seg.confidence
            )

            output.append(segment)

            // 5. 更新状态与历史文本（仅限 final 片段，volatile 草稿不更新跨窗去重记录）
            if isFinal {
                lastFinalEnd = adjustedEnd
                let newNormChars = Self.normalizeToCharacters(deduplicatedText)
                recentNormalizedText.append(contentsOf: newNormChars)
                if recentNormalizedText.count > maxHistoryLength {
                    recentNormalizedText.removeFirst(recentNormalizedText.count - maxHistoryLength)
                }
            }
        }

        return output
    }

    // MARK: - 内部比对与清洗方法

    /// 寻找 candidate 前缀与 history 后缀的最长匹配字符数。
    private func findLongestOverlap(
        history: [Character],
        candidate: [Character]
    ) -> Int {
        guard !history.isEmpty, !candidate.isEmpty else { return 0 }

        let maxSearch = min(history.count, candidate.count)
        // 从最长可能匹配依次递减尝试
        for k in stride(from: maxSearch, through: 1, by: -1) {
            let historySuffix = history[(history.count - k)...]
            let candidatePrefix = candidate[..<k]
            if historySuffix.elementsEqual(candidatePrefix) {
                return k
            }
        }
        return 0
    }

    /// 将字符串按字符切分并过滤标点符号与空白字符，并统一繁简以便跨窗口比对。
    public static func normalizeToCharacters(_ text: String) -> [Character] {
        let filtered = text.filter { !isPunctuationOrWhitespace($0) }
        guard !filtered.isEmpty else { return [] }
        let simplified = ChineseScriptNormalizer.shared.normalize(filtered)
        return Array(simplified)
    }

    /// 剥离原始字符串中前 `normalizedCount` 个有效字符以及前后的标点与空白。
    private func stripNormalizedPrefix(
        from original: String,
        normalizedCount: Int
    ) -> String {
        guard normalizedCount > 0 else { return original }

        var count = 0
        var currentIndex = original.startIndex

        // 跳过前 normalizedCount 个有效字符
        while currentIndex < original.endIndex && count < normalizedCount {
            let char = original[currentIndex]
            if !Self.isPunctuationOrWhitespace(char) {
                count += 1
            }
            currentIndex = original.index(after: currentIndex)
        }

        // 剥离匹配文本之后紧邻的标点符号或空格（例如逗号、句号）
        while currentIndex < original.endIndex && Self.isPunctuationOrWhitespace(original[currentIndex]) {
            currentIndex = original.index(after: currentIndex)
        }

        return String(original[currentIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 判断字符是否为标点符号或空白字符。
    public static func isPunctuationOrWhitespace(_ char: Character) -> Bool {
        if char.isWhitespace || char.isNewline {
            return true
        }
        // 常见中英文标点符号集合
        let punctuationSet: Set<Character> = [
            ",", ".", "!", "?", ";", ":", "\"", "'", "`", "~", "@", "#", "$", "%", "^", "&", "*",
            "(", ")", "-", "_", "+", "=", "[", "]", "{", "}", "\\", "|", "<", ">", "/",
            "，", "。", "！", "？", "；", "：", "“", "”", "‘", "’", "（", "）", "【", "】",
            "《", "》", "、", "—", "…", "～", "·", "·"
        ]
        if punctuationSet.contains(char) {
            return true
        }
        for scalar in char.unicodeScalars {
            if CharacterSet.punctuationCharacters.contains(scalar) || CharacterSet.symbols.contains(scalar) {
                return true
            }
        }
        return false
    }
}
