import Foundation
import WhisperKit

/// 带权重的热词条目（用于按权重排序截断，与 `ScribeStorage` 的 `hotwords` 表 `word` / `weight` 字段对应）。
///
/// 线程约束：值类型，`Sendable`。
public struct WeightedHotword: Codable, Sendable, Equatable {
    /// 热词文本。
    public var word: String
    /// 热词权重（默认 `1.0`；权重越高在提示截断时越优先保留）。
    public var weight: Double

    /// 创建带权重的热词。
    /// - Parameters:
    ///   - word: 热词文本。
    ///   - weight: 热词权重，默认 `1.0`。
    public init(word: String, weight: Double = 1.0) {
        self.word = word
        self.weight = weight
    }
}

/// Whisper 解码提示（`DecodingOptions.promptTokens`）构建与复读检测工具。
///
/// 职责：
/// 1. 清洗、去重并按 `weight` 降序（同权重保持原始顺序）排列热词；
/// 2. 使用 `WhisperTokenizer` 将热词编码为 token IDs，过滤 `<|...|>` 特殊 token（`>= specialTokenBegin`），
///    并在 `maxPromptTokens` 上限内按热词粒度截断；
/// 3. 检测并拦截 Whisper 因解码提示引发的「复读提示内容」幻觉片段。
public enum WhisperHotwordPromptBuilder {
    /// WhisperKit 解码提示（`DecodingOptions.promptTokens`）允许的最大 token 数上限。
    ///
    /// 取值依据 WhisperKit `Models.swift`（`Constants.maxTokenContext = Int(448 / 2) = 224`）
    /// 与 `TextDecoder.swift`（`maxPromptLen = (Constants.maxTokenContext / 2) - 1 = 111`）。
    public static let maxAllowedPromptTokens: Int = (Constants.maxTokenContext / 2) - 1

    /// 构建结果，包含注入 `DecodingOptions.promptTokens` 的 token 列表及实际保留的热词。
    public struct BuildResult: Sendable, Equatable {
        /// 编码后的解码提示 token ID 列表（无有效热词时为 `nil`，与空热词行为完全一致）。
        public let promptTokens: [Int]?
        /// 实际拼入提示的完整文本（无有效热词时为空字符串）。
        public let promptText: String
        /// 按权重排序并截断后实际生效的热词列表。
        public let activeWords: [String]
        /// 因超出 `maxPromptTokens` 上限而被截断丢弃的热词数量。
        public let truncatedWordCount: Int

        public init(
            promptTokens: [Int]?,
            promptText: String,
            activeWords: [String],
            truncatedWordCount: Int
        ) {
            self.promptTokens = promptTokens
            self.promptText = promptText
            self.activeWords = activeWords
            self.truncatedWordCount = truncatedWordCount
        }
    }

    /// 整理并按权重降序排序热词列表。
    ///
    /// 规则：
    /// - 若提供了非空的 `weightedHotwords`，优先使用其词与权重；
    ///   若 `configHotwords` 中还包含未出现在 `weightedHotwords` 中的词，以默认权重 `1.0` 追加在后；
    /// - 若 `weightedHotwords` 为空，则将 `configHotwords` 全部视为权重 `1.0`；
    /// - 自动修剪首尾空白、过滤空字符串，并按大小写不敏感去重（若同一词出现多次，保留最高权重与最早出现位置）；
    /// - 按 `weight` 严格降序排列，相同权重保持原始输入顺序（稳定排序）。
    public static func resolveOrderedHotwords(
        configHotwords: [String],
        weightedHotwords: [WeightedHotword] = []
    ) -> [WeightedHotword] {
        var combined: [WeightedHotword] = []
        if !weightedHotwords.isEmpty {
            combined.append(contentsOf: weightedHotwords)
            for word in configHotwords {
                combined.append(WeightedHotword(word: word, weight: 1.0))
            }
        } else {
            combined = configHotwords.map { WeightedHotword(word: $0, weight: 1.0) }
        }

        struct IndexedEntry {
            var word: String
            var weight: Double
            let firstIndex: Int
        }

        var entriesByKey: [String: IndexedEntry] = [:]
        var nextIndex = 0

        for item in combined {
            let trimmed = WhisperEngine.sanitizeSpecialTokens(item.word)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            let sanitizedWeight = item.weight.isNaN ? 1.0 : item.weight

            if var existing = entriesByKey[key] {
                if sanitizedWeight > existing.weight {
                    existing.weight = sanitizedWeight
                    existing.word = trimmed
                    entriesByKey[key] = existing
                }
            } else {
                entriesByKey[key] = IndexedEntry(
                    word: trimmed,
                    weight: sanitizedWeight,
                    firstIndex: nextIndex
                )
                nextIndex += 1
            }
        }

        let sorted = entriesByKey.values.sorted { lhs, rhs in
            if lhs.weight != rhs.weight {
                return lhs.weight > rhs.weight
            }
            return lhs.firstIndex < rhs.firstIndex
        }

        return sorted.map { WeightedHotword(word: $0.word, weight: $0.weight) }
    }

    /// 使用 `WhisperTokenizer` 构建受长度上限控制的 `promptTokens`。
    ///
    /// - Parameters:
    ///   - configHotwords: `ASRConfig.hotwords` 中的热词字符串列表。
    ///   - weightedHotwords: 可选的带权重热词列表（来自 `ScribeStorage` 的 `hotwords` 表）。
    ///   - tokenizer: Whisper 分词器（若为 `nil` 则无法编码 token，`promptTokens` 返回 `nil`）。
    ///   - maxPromptTokens: 允许注入的最大 token 数量上限（同时受 WhisperKit 底层 `(Constants.maxTokenContext / 2) - 1 = 111` 约束）。
    ///   - separator: 热词之间的连接分隔符，默认 `", "`。
    /// - Returns: `BuildResult`。当无有效热词或 `maxPromptTokens <= 0` 时，`promptTokens` 为 `nil`。
    public static func build(
        configHotwords: [String],
        weightedHotwords: [WeightedHotword] = [],
        tokenizer: (any WhisperTokenizer)?,
        maxPromptTokens: Int,
        separator: String = ", "
    ) -> BuildResult {
        let ordered = resolveOrderedHotwords(
            configHotwords: configHotwords,
            weightedHotwords: weightedHotwords
        )
        let effectiveLimit = min(max(0, maxPromptTokens), maxAllowedPromptTokens)

        guard !ordered.isEmpty, effectiveLimit > 0, let tokenizer else {
            return BuildResult(
                promptTokens: nil,
                promptText: "",
                activeWords: [],
                truncatedWordCount: ordered.count
            )
        }

        let specialTokenBegin = tokenizer.specialTokens.specialTokenBegin
        var selectedWords: [String] = []
        var selectedTokens: [Int] = []
        var truncatedCount = 0

        for item in ordered {
            let candidateWords = selectedWords + [item.word]
            let candidateText = candidateWords.joined(separator: separator)
            let encoded = tokenizer.encode(text: candidateText)
                .filter { $0 < specialTokenBegin }

            if encoded.isEmpty {
                continue
            }

            if encoded.count <= effectiveLimit {
                selectedWords = candidateWords
                selectedTokens = encoded
            } else if selectedWords.isEmpty {
                // 单个最高权重热词本身已超过上限：截断保留其前 effectiveLimit 个 token
                selectedWords = [item.word]
                selectedTokens = Array(encoded.prefix(effectiveLimit))
            } else {
                // 超出上限，后续更低权重热词不再拼入（或继续统计被截断数）
                truncatedCount += 1
            }
        }

        guard !selectedTokens.isEmpty else {
            return BuildResult(
                promptTokens: nil,
                promptText: "",
                activeWords: [],
                truncatedWordCount: ordered.count
            )
        }

        return BuildResult(
            promptTokens: selectedTokens,
            promptText: selectedWords.joined(separator: separator),
            activeWords: selectedWords,
            truncatedWordCount: truncatedCount
        )
    }

    // MARK: - 提示复读幻觉检测

    /// 判断模型输出文本是否属于「与解码提示高度重合」的提示复读幻觉。
    ///
    /// Whisper 在静音、底噪或模糊尾音窗口中传入 `promptTokens` 时，可能直接将提示词表原样或近似原样吐出。
    ///
    /// 判定规则（满足其一即视为提示复读并丢弃）：
    /// 1. **整段提示复读**：归一化后（去标点空白、简繁统一、小写）的片段文本与完整 `promptText` 的相似度
    ///    `1 - (editDistance / max(segLen, promptLen)) >= similarityThreshold`；
    /// 2. **多热词纯罗列复读**：当生效热词数 `>= 2` 且片段主要由提示中的多个不同热词堆砌而成
    ///    （命中 `>= 2` 个不同热词，或命中全部生效热词且热词字符覆盖率 `>= similarityThreshold`），
    ///    说明输出只是在背诵热词清单而非正常语句（正常语句只会在句子上下文中自然包含某个热词）。
    ///
    /// - Parameters:
    ///   - segmentText: 待检查的转写片段文本。
    ///   - promptText: 实际注入的提示文本。
    ///   - activeWords: 实际注入的热词列表。
    ///   - similarityThreshold: 判定高度重合的相似度阈值（默认 `0.75`）。
    /// - Returns: 若判定为提示复读返回 `true`，否则返回 `false`。
    public static func isPromptRepetition(
        segmentText: String,
        promptText: String,
        activeWords: [String],
        similarityThreshold: Double = 0.75
    ) -> Bool {
        guard !activeWords.isEmpty else { return false }

        let normSeg = normalizeForComparison(segmentText)
        guard !normSeg.isEmpty else { return false }

        let clampedThreshold = max(0.5, min(1.0, similarityThreshold))
        let normPrompt = normalizeForComparison(promptText)

        // 1. 与完整提示串直接比对编辑距离相似度
        if !normPrompt.isEmpty {
            let segChars = Array(normSeg)
            let promptChars = Array(normPrompt)
            let maxLen = max(segChars.count, promptChars.count)
            if maxLen > 0 {
                let dist = levenshteinDistance(segChars, promptChars)
                let similarity = 1.0 - (Double(dist) / Double(maxLen))
                if similarity + 1e-9 >= clampedThreshold {
                    return true
                }
            }
        }

        // 2. 检查是否为提示热词的子集罗列/拼接（例如提示有 4 个热词，模型复读了其中 2~4 个热词的组合）
        let normWords = activeWords
            .map { normalizeForComparison($0) }
            .filter { !$0.isEmpty }
        guard !normWords.isEmpty else { return false }

        // 当只有 1 个热词时：若片段几乎完全等于该热词且提示本身也只有这 1 个热词，规则 1 已覆盖；
        // 若用户在正常句子里说了该热词（如“今天用Scribe录会”），规则 1 相似度低，不会误判。
        // 当有多个热词时，计算片段中命中的不同热词数量及热词字符覆盖率：
        var remaining = normSeg
        var matchedWordCount = 0
        var consumedChars = 0

        // 按长度降序匹配，避免短词先切碎长词
        let sortedNormWords = normWords.sorted { $0.count > $1.count }
        for word in sortedNormWords {
            if remaining.contains(word) {
                matchedWordCount += 1
                let beforeCount = remaining.count
                remaining = remaining.replacingOccurrences(of: word, with: "")
                consumedChars += (beforeCount - remaining.count)
            }
        }

        let coverage = Double(consumedChars) / Double(normSeg.count)
        let requiredDistinctWords = min(2, normWords.count)
        if matchedWordCount >= requiredDistinctWords && coverage + 1e-9 >= clampedThreshold {
            return true
        }

        return false
    }

    /// 归一化字符串用于提示复读比对：去除所有标点与空白、转简体、英文小写。
    internal static func normalizeForComparison(_ text: String) -> String {
        let chars = TextOverlapDeduplicator.normalizeToCharacters(text)
        guard !chars.isEmpty else { return "" }
        return String(chars).lowercased()
    }

    /// 计算两个字符数组的 Levenshtein 编辑距离。
    internal static func levenshteinDistance(_ a: [Character], _ b: [Character]) -> Int {
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }

        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)

        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = (a[i - 1] == b[j - 1]) ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    min(curr[j - 1] + 1, prev[j - 1] + cost)
                )
            }
            swap(&prev, &curr)
        }
        return prev[n]
    }
}
