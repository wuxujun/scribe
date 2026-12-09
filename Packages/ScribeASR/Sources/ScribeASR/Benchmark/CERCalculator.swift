import Foundation

/// 字错率（Character Error Rate, CER）计算结果。
public struct CERResult: Codable, Sendable, Equatable {
    /// 归一化后的参考文本长度（字符数 N_ref）
    public let referenceLength: Int
    /// 归一化后的识别假设文本长度
    public let hypothesisLength: Int
    /// 替换错字数（Substitutions, S）
    public let substitutions: Int
    /// 漏识字数（Deletions, D）
    public let deletions: Int
    /// 多识字数（Insertions, I）
    public let insertions: Int
    /// Levenshtein 编辑距离（S + D + I）
    public let distance: Int
    /// 字错率 CER = (S + D + I) / N_ref（若 N_ref == 0 则 hyp 为空时为 0.0，否则为 1.0）
    public let cer: Double
    /// 归一化后的参考文本
    public let normalizedReference: String
    /// 归一化后的识别假设文本
    public let normalizedHypothesis: String
}

/// 基于 Levenshtein 字符编辑距离的字错率（CER）计算器。
public enum CERCalculator: Sendable {
    /// 计算参考文本与识别文本之间的字错率（CER）。
    ///
    /// 公式：
    /// CER = (Substitutions + Deletions + Insertions) / N_ref
    ///
    /// - Parameters:
    ///   - reference: 人工校对参考文本。
    ///   - hypothesis: ASR 引擎识别出的文本。
    ///   - normalize: 是否先执行标准归一化（简繁统一、数字规范化、去标点空白、小写、半角化）。默认为 true。
    ///   - numberNormalization: 归一化时是否启用数字规范化（默认 true）。
    ///   - scriptNormalizer: 简繁转换器。
    /// - Returns: `CERResult` 结构。
    public static func compute(
        reference: String,
        hypothesis: String,
        normalize: Bool = true,
        numberNormalization: Bool = true,
        scriptNormalizer: any ChineseScriptNormalizing = ChineseScriptNormalizer.shared
    ) -> CERResult {
        let normRef = normalize
            ? BenchmarkNormalizer.normalize(reference, numberNormalization: numberNormalization, scriptNormalizer: scriptNormalizer)
            : reference
        let normHyp = normalize
            ? BenchmarkNormalizer.normalize(hypothesis, numberNormalization: numberNormalization, scriptNormalizer: scriptNormalizer)
            : hypothesis

        let refChars = Array(normRef)
        let hypChars = Array(normHyp)

        let m = refChars.count
        let n = hypChars.count

        // 边界条件处理
        if m == 0 {
            let dist = n
            let cer = n == 0 ? 0.0 : 1.0
            return CERResult(
                referenceLength: 0,
                hypothesisLength: n,
                substitutions: 0,
                deletions: 0,
                insertions: n,
                distance: dist,
                cer: cer,
                normalizedReference: normRef,
                normalizedHypothesis: normHyp
            )
        }

        if n == 0 {
            return CERResult(
                referenceLength: m,
                hypothesisLength: 0,
                substitutions: 0,
                deletions: m,
                insertions: 0,
                distance: m,
                cer: 1.0,
                normalizedReference: normRef,
                normalizedHypothesis: normHyp
            )
        }

        // DP 矩阵：dp[i][j] 表示 refChars[0..<i] 转换到 hypChars[0..<j] 的最小编辑距离
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)

        for i in 0...m {
            dp[i][0] = i
        }
        for j in 0...n {
            dp[0][j] = j
        }

        for i in 1...m {
            for j in 1...n {
                if refChars[i - 1] == hypChars[j - 1] {
                    dp[i][j] = dp[i - 1][j - 1]
                } else {
                    let subCost = dp[i - 1][j - 1] + 1
                    let delCost = dp[i - 1][j] + 1
                    let insCost = dp[i][j - 1] + 1
                    dp[i][j] = min(subCost, min(delCost, insCost))
                }
            }
        }

        let totalDistance = dp[m][n]

        // 回溯统计 S, D, I
        var i = m
        var j = n
        var subs = 0
        var dels = 0
        var inss = 0

        while i > 0 || j > 0 {
            if i > 0 && j > 0 && refChars[i - 1] == hypChars[j - 1] {
                i -= 1
                j -= 1
            } else if i > 0 && j > 0 && dp[i][j] == dp[i - 1][j - 1] + 1 {
                subs += 1
                i -= 1
                j -= 1
            } else if i > 0 && dp[i][j] == dp[i - 1][j] + 1 {
                dels += 1
                i -= 1
            } else {
                inss += 1
                j -= 1
            }
        }

        let cerValue = Double(totalDistance) / Double(m)

        return CERResult(
            referenceLength: m,
            hypothesisLength: n,
            substitutions: subs,
            deletions: dels,
            insertions: inss,
            distance: totalDistance,
            cer: cerValue,
            normalizedReference: normRef,
            normalizedHypothesis: normHyp
        )
    }
}
