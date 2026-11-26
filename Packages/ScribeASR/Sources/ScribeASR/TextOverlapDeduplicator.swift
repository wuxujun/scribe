import Foundation
import ScribeCore

/// Whisper 滑动窗口重叠去重与时间戳单调性维护器。
///
/// 职责：
/// 1. 过滤完全落在上一窗口已输出 final 区间内的片段（`seg.end <= lastFinalEnd`）；
/// 2. 在上一已定稿文本尾部（最多 `maxTailCompareLength` 个字符）与当前片段头部之间执行模糊对齐
///    （基于归一化 Levenshtein 编辑距离，允许少量替换/增删，忽略标点与空白并统一繁简），只裁掉对齐成功的部分；
/// 3. 对齐长度小于 `minFuzzyOverlapLength`（默认 2 个字）时不裁剪，避免误删；
/// 4. 保证输出片段的时间戳单调不减，且 id 唯一稳定。
public final class TextOverlapDeduplicator: @unchecked Sendable {
    /// 迄今已输出 final 片段的最大结束时间（秒）。
    public private(set) var lastFinalEnd: TimeInterval = 0.0

    /// 近期输出的规范化文字缓存（用于跨窗模糊对齐）。
    private var recentNormalizedText: [Character] = []
    /// 保持的最大历史字符数。
    private let maxHistoryLength: Int
    /// 参与模糊对齐比对的上一 final 尾部最大字符数（N，待实测）。
    public let maxTailCompareLength: Int
    /// 触发裁剪的最小对齐字符数（默认 2，待实测）。
    public let minFuzzyOverlapLength: Int
    /// 允许的最大归一化编辑距离比例（`distance / max(tailSliceLen, prefixLen)`，默认 0.25，待实测）。
    public let maxEditDistanceRatio: Double

    /// 创建去重器。
    /// - Parameters:
    ///   - maxHistoryLength: 内部保留的历史最大字符数（默认 200）。
    ///   - maxTailCompareLength: 参与模糊对齐的尾部最大字符数 N（默认 30，待实测）。
    ///   - minFuzzyOverlapLength: 对齐长度低于该值时不裁剪（默认 2，待实测）。
    ///   - maxEditDistanceRatio: 允许的最大归一化编辑距离比例（默认 0.25，即约每 4 字允许 1 处差异，待实测）。
    public init(
        maxHistoryLength: Int = 200,
        maxTailCompareLength: Int = 30,
        minFuzzyOverlapLength: Int = 2,
        maxEditDistanceRatio: Double = 0.25
    ) {
        self.maxHistoryLength = max(2, maxHistoryLength)
        self.maxTailCompareLength = max(2, maxTailCompareLength)
        self.minFuzzyOverlapLength = max(1, minFuzzyOverlapLength)
        self.maxEditDistanceRatio = max(0.0, min(1.0, maxEditDistanceRatio))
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

            // 2. 文本模糊重叠对齐（在上一 final 尾部最多 N 字与新片段头部之间寻找最佳重叠）
            let matchLength = findBestFuzzyOverlap(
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

    /// 在 `history` 尾部（最多 `maxTailCompareLength` 字）与 `candidate` 头部之间寻找最佳模糊重叠，
    /// 返回应从 `candidate` 头部裁掉的规范化字符数。对齐长度小于 `minFuzzyOverlapLength` 时返回 0。
    internal func findBestFuzzyOverlap(
        history: [Character],
        candidate: [Character]
    ) -> Int {
        guard !history.isEmpty, candidate.count >= minFuzzyOverlapLength else { return 0 }

        let tailStart = max(0, history.count - maxTailCompareLength)
        let tail = Array(history[tailStart...])
        let tailCount = tail.count

        // 候选前缀最大检查长度：不超过尾部长度按允许编辑比例放宽后的上界
        let maxCandidatePrefix = min(
            candidate.count,
            tailCount + max(2, Int(ceil(Double(tailCount) * maxEditDistanceRatio)) + 1)
        )
        guard maxCandidatePrefix >= minFuzzyOverlapLength else { return 0 }

        var bestCandLen = 0
        var bestDistance = Int.max
        var bestRatio = Double.infinity

        // 对每个尾部后缀 tail[(tailCount - hLen)..<tailCount] 计算到 candidate[0..<cLen] 的 Levenshtein 距离
        for hLen in 1...tailCount {
            let suffixStart = tailCount - hLen
            var prevRow = Array(0...maxCandidatePrefix)
            var currRow = Array(repeating: 0, count: maxCandidatePrefix + 1)

            for i in 1...hLen {
                currRow[0] = i
                let hChar = tail[suffixStart + i - 1]
                for j in 1...maxCandidatePrefix {
                    let cost = (hChar == candidate[j - 1]) ? 0 : 1
                    let deletion = prevRow[j] + 1
                    let insertion = currRow[j - 1] + 1
                    let substitution = prevRow[j - 1] + cost
                    currRow[j] = min(deletion, min(insertion, substitution))
                }
                swap(&prevRow, &currRow)
            }

            // prevRow[cLen] 即为 tail[suffixStart..<tailCount] 与 candidate[0..<cLen] 的编辑距离
            for cLen in minFuzzyOverlapLength...maxCandidatePrefix {
                let dist = prevRow[cLen]
                let maxLen = max(hLen, cLen)
                let ratio = Double(dist) / Double(maxLen)

                guard ratio <= maxEditDistanceRatio + 1e-9 else { continue }

                // 边界防吞字约束：
                // 若延伸到 candidate[cLen - 1] 并未降低编辑距离（即该末尾字符并未匹配，只是白占了编辑预算），
                // 则不吞掉这个属于新句的字符（例如「然后我们主相去」vs「我们主相确认」不应吞掉「确」）。
                // 例外：当整个 candidate 均为重复片段（cLen == candidate.count 且 hLen == cLen）时允许整段判重。
                let isFullCandidateDuplicate = (cLen == candidate.count && hLen == cLen)
                if !isFullCandidateDuplicate && prevRow[cLen - 1] <= dist {
                    continue
                }

                // 优先选择更长的对齐前缀；长度相同时优先编辑距离更小、比例更低者
                if cLen > bestCandLen
                    || (cLen == bestCandLen && dist < bestDistance)
                    || (cLen == bestCandLen && dist == bestDistance && ratio < bestRatio)
                {
                    bestCandLen = cLen
                    bestDistance = dist
                    bestRatio = ratio
                }
            }
        }

        return bestCandLen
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
