import Foundation

/// 中文 / CJK 分词与归一化工具。
///
/// 方案 A 原理：
/// SQLite FTS5 默认的 `unicode61` 分词器按空格和标点切分 token，对连续的中文汉字不会按字切分，
/// 导致检索子串（如「会议纪要」）无法命中包含该词的句子。
/// `CJKTokenizer` 将 CJK 统一表意文字按字插入空格，保留连续英数字单词作为独立 token，
/// 使得 `unicode61` 能对每一个中文字符建立 unigram 倒排索引，查询端结合 FTS5 短语查询（phrase query）
/// 即可实现任意长度中文词汇（1字、2字、多字）的高精度位置有序检索。
public enum CJKTokenizer {
    /// 判断 Unicode 标量是否属于 CJK 统一表意文字及扩展区。
    public static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF,   // CJK Unified Ideographs
             0x3400...0x4DBF,   // CJK Extension A
             0x20000...0x2EBEF, // CJK Extension B-F
             0x30000...0x323AF, // CJK Extension G-I
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0x2F800...0x2FA1F: // CJK Compatibility Supplement
            return true
        default:
            return false
        }
    }

    /// 简繁归一化：将繁体中文转换为简体中文（使用 Foundation 平台原生 StringTransform("Hant-Hans")）。
    public static func normalizeToSimplified(_ text: String) -> String {
        text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
    }

    /// 对输入文本进行分词与格式化，供 FTS5 `unicode61` 建立索引：
    /// - 统一做简繁归一化（繁 -> 简）；
    /// - 每个 CJK 汉字单独作为一个 token，汉字之间插入空格；
    /// - 连续英文字母与数字保留为一个完整单词 token；
    /// - 标点符号与空白转换为 token 分隔符。
    public static func tokenize(_ text: String) -> String {
        let simplified = normalizeToSimplified(text)
        var result = ""
        result.reserveCapacity(simplified.utf8.count * 2)

        var lastWasCJK = false

        for scalar in simplified.unicodeScalars {
            if isCJK(scalar) {
                if !result.isEmpty && !result.hasSuffix(" ") {
                    result.append(" ")
                }
                result.append(String(scalar))
                result.append(" ")
                lastWasCJK = true
            } else if CharacterSet.alphanumerics.contains(scalar) {
                if lastWasCJK && !result.hasSuffix(" ") {
                    result.append(" ")
                }
                result.append(String(scalar))
                lastWasCJK = false
            } else {
                if !result.isEmpty && !result.hasSuffix(" ") {
                    result.append(" ")
                }
                lastWasCJK = false
            }
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
