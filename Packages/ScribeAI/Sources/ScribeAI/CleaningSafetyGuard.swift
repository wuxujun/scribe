import Foundation

/// 文本清理安全回退保护检测器。
///
/// 严格执行四项安全约束：
/// 1. 长度变化异常检测（空文本、过度缩减或过度膨胀）；
/// 2. 数字一致性检测（原文本与清理后文本的数字序列必须完全相同，防止关键数据被删改）；
/// 3. 英文一致性检测（大小写归一化后的英文词序列必须完全相同，防止专有名词、代码或术语被改写或丢失）；
/// 4. Levenshtein 编辑距离比例检测（编辑距离 / 原文长度 不得超过阈值，默认 30%）。
public enum CleaningSafetyGuard {
    /// 安全评估结论。
    public struct Evaluation: Sendable, Equatable {
        /// 是否需要回退到原文。
        public let isFallback: Bool
        /// 回退原因（未回退为 nil）。
        public let reason: FallbackReason?
        /// 最终输出文本（若回退则为 originalText，否则为 cleanedText）。
        public let text: String
        /// 编辑距离比例。
        public let editDistanceRatio: Double

        public init(
            isFallback: Bool,
            reason: FallbackReason?,
            text: String,
            editDistanceRatio: Double
        ) {
            self.isFallback = isFallback
            self.reason = reason
            self.text = text
            self.editDistanceRatio = editDistanceRatio
        }
    }

    /// 评估清理后文本是否安全，不安全则触发回退。
    public static func evaluate(
        originalText: String,
        cleanedText: String,
        configuration: CleaningConfiguration
    ) -> Evaluation {
        let trimmedOriginal = originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. 原文本身为空的边界处理
        if trimmedOriginal.isEmpty {
            return Evaluation(
                isFallback: false,
                reason: nil,
                text: trimmedCleaned,
                editDistanceRatio: 0.0
            )
        }

        // 2. 长度异常检查
        if trimmedCleaned.isEmpty {
            return Evaluation(
                isFallback: true,
                reason: .abnormalLength,
                text: originalText,
                editDistanceRatio: 1.0
            )
        }

        let lengthRatio = Double(trimmedCleaned.count) / Double(trimmedOriginal.count)
        if lengthRatio < configuration.minLengthRatio || lengthRatio > configuration.maxLengthRatio {
            return Evaluation(
                isFallback: true,
                reason: .abnormalLength,
                text: originalText,
                editDistanceRatio: 1.0
            )
        }

        // 3. 数字一致性检查
        let originalNumbers = extractNumbers(from: trimmedOriginal)
        let cleanedNumbers = extractNumbers(from: trimmedCleaned)
        if originalNumbers != cleanedNumbers {
            return Evaluation(
                isFallback: true,
                reason: .numbersMismatch,
                text: originalText,
                editDistanceRatio: 1.0
            )
        }

        // 4. 英文单词一致性检查（大小写归一化匹配，避免因句首大写规范化导致误判）
        let originalEnglish = extractEnglishWords(from: trimmedOriginal)
        let cleanedEnglish = extractEnglishWords(from: trimmedCleaned)
        if originalEnglish != cleanedEnglish {
            return Evaluation(
                isFallback: true,
                reason: .englishMismatch,
                text: originalText,
                editDistanceRatio: 1.0
            )
        }

        // 5. 编辑距离比例检查
        let distance = levenshteinDistance(trimmedOriginal, trimmedCleaned)
        let distanceRatio = Double(distance) / Double(max(trimmedOriginal.count, 1))
        if distanceRatio > configuration.maxEditDistanceRatio {
            return Evaluation(
                isFallback: true,
                reason: .editDistanceExceeded,
                text: originalText,
                editDistanceRatio: distanceRatio
            )
        }

        // 校验全部通过
        return Evaluation(
            isFallback: false,
            reason: nil,
            text: trimmedCleaned,
            editDistanceRatio: distanceRatio
        )
    }

    // MARK: - 辅助特征提取

    /// 提取文本中出现的连续数字序列（支持浮点数，如 3.14、100、2026）。
    public static func extractNumbers(from text: String) -> [String] {
        let pattern = #"\d+(?:\.\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsString = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsString.length))
        return matches.map { nsString.substring(with: $0.range) }
    }

    /// 提取文本中的英文单词序列（统一转换为小写进行匹配）。
    public static func extractEnglishWords(from text: String) -> [String] {
        let pattern = #"[a-zA-Z]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsString = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsString.length))
        return matches.map { nsString.substring(with: $0.range).lowercased() }
    }

    /// 计算两个字符串的 Levenshtein 最小编辑距离（字符级别）。
    public static func levenshteinDistance(_ s1: String, _ s2: String) -> Int {
        let a = Array(s1)
        let b = Array(s2)
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }

        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)

        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,       // 删除
                    curr[j - 1] + 1,   // 插入
                    prev[j - 1] + cost // 替换
                )
            }
            prev = curr
        }
        return prev[n]
    }
}
