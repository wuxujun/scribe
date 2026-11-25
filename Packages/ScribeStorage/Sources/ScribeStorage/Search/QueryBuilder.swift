import Foundation

/// 检索查询构建器与预处理器。
///
/// 功能：
/// 1. 去除首尾空白；
/// 2. 特殊字符与 FTS5 算子转义（防止用户输入引号、星号、减号等引发 SQL 语法错误）；
/// 3. 中英混合分词与简繁统一（繁体转为简体）；
/// 4. 将 CJK 序列转换为 FTS5 精确短语查询（如「会议纪要」-> `"会 议 纪 要"`）；
/// 5. 单字查询判定（用于施加硬上限）。
public enum QueryBuilder {
    /// 预处理后的检索查询对象。
    public struct PreparedQuery: Sendable, Equatable {
        /// 用于 FTS5 MATCH 表达式的参数字符串
        public let ftsMatchExpression: String
        /// 用于在原始文本中高亮匹配的关键词列表（按长度降序排列）
        public let highlightTerms: [String]
        /// 是否为单字查询（单个有效字符）
        public let isSingleCharacter: Bool

        public init(
            ftsMatchExpression: String,
            highlightTerms: [String],
            isSingleCharacter: Bool
        ) {
            self.ftsMatchExpression = ftsMatchExpression
            self.highlightTerms = highlightTerms
            self.isSingleCharacter = isSingleCharacter
        }
    }

    /// 从用户输入的搜索关键词构建 FTS5 查询。
    /// - Parameter query: 原始查询文本。
    /// - Returns: 若存在有效 token 则返回 `PreparedQuery`，否则返回 `nil`。
    public static func buildFTSQuery(from query: String) -> PreparedQuery? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 简繁归一化
        let simplified = CJKTokenizer.normalizeToSimplified(trimmed)

        // 解析 Token 序列：分离 CJK 汉字片段与英数字单词
        var cjkTokens: [String] = []       // 存储连续 CJK 汉字串，如 "会议纪要"
        var alphaTokens: [String] = []     // 存储英数字词，如 "Q3", "Apple"
        var highlightKeywords: Set<String> = []

        var currentCJK = ""
        var currentAlpha = ""

        func flushCurrent() {
            if !currentCJK.isEmpty {
                cjkTokens.append(currentCJK)
                highlightKeywords.insert(currentCJK)
                currentCJK = ""
            }
            if !currentAlpha.isEmpty {
                alphaTokens.append(currentAlpha)
                highlightKeywords.insert(currentAlpha)
                currentAlpha = ""
            }
        }

        for scalar in simplified.unicodeScalars {
            if CJKTokenizer.isCJK(scalar) {
                if !currentAlpha.isEmpty {
                    alphaTokens.append(currentAlpha)
                    highlightKeywords.insert(currentAlpha)
                    currentAlpha = ""
                }
                currentCJK.append(String(scalar))
            } else if CharacterSet.alphanumerics.contains(scalar) {
                if !currentCJK.isEmpty {
                    cjkTokens.append(currentCJK)
                    highlightKeywords.insert(currentCJK)
                    currentCJK = ""
                }
                currentAlpha.append(String(scalar))
            } else {
                // 标点、空白、特殊符号等（如 "、*、-、+、:、(、)）作为分隔符
                flushCurrent()
            }
        }
        flushCurrent()

        // 如果用户原始输入包含繁体，补充原始对应的片段到高亮词表以防原文含繁体
        if trimmed != simplified {
            var rawCJK = ""
            var rawAlpha = ""
            for scalar in trimmed.unicodeScalars {
                if CJKTokenizer.isCJK(scalar) {
                    if !rawAlpha.isEmpty {
                        highlightKeywords.insert(rawAlpha)
                        rawAlpha = ""
                    }
                    rawCJK.append(String(scalar))
                } else if CharacterSet.alphanumerics.contains(scalar) {
                    if !rawCJK.isEmpty {
                        highlightKeywords.insert(rawCJK)
                        rawCJK = ""
                    }
                    rawAlpha.append(String(scalar))
                } else {
                    if !rawCJK.isEmpty {
                        highlightKeywords.insert(rawCJK)
                        rawCJK = ""
                    }
                    if !rawAlpha.isEmpty {
                        highlightKeywords.insert(rawAlpha)
                        rawAlpha = ""
                    }
                }
            }
            if !rawCJK.isEmpty { highlightKeywords.insert(rawCJK) }
            if !rawAlpha.isEmpty { highlightKeywords.insert(rawAlpha) }
        }

        guard !cjkTokens.isEmpty || !alphaTokens.isEmpty else {
            return nil
        }

        // 构建 FTS5 MATCH 子句
        var matchClauses: [String] = []

        // 1. CJK 短语：每个 CJK 串按字切开，包裹在双引号中形成短语查询
        // 例如："会议纪要" -> "\"会 议 纪 要\""
        // 即使是单字如 "会"，也包裹为 "\"会\""
        for cjk in cjkTokens {
            let spacedChars = cjk.map { String($0) }.joined(separator: " ")
            matchClauses.append("\"\(spacedChars)\"")
        }

        // 2. 字母数字单词：包裹在双引号中，避免 FTS5 关键字冲突（如 NOT、AND、OR）
        for alpha in alphaTokens {
            matchClauses.append("\"\(alpha)\"")
        }

        let matchExpression = matchClauses.joined(separator: " ")

        // 计算有效字符总数以判断是否单字
        let totalEffectiveChars = cjkTokens.reduce(0) { $0 + $1.count } + alphaTokens.reduce(0) { $0 + $1.count }
        let isSingleCharacter = (totalEffectiveChars == 1)

        // 高亮关键词按长度降序排列（长词优先匹配）
        let sortedKeywords = highlightKeywords
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        return PreparedQuery(
            ftsMatchExpression: matchExpression,
            highlightTerms: sortedKeywords,
            isSingleCharacter: isSingleCharacter
        )
    }
}
