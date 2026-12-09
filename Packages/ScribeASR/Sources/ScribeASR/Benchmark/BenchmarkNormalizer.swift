import Foundation

/// 评测文本归一化工具。
///
/// 遵循 0-4 评测要求：
/// 1. 简繁统一（使用 ChineseScriptNormalizer 将繁体中文港台异体字转为简体）；
/// 2. 数字规范化（可选，默认开启：`BenchmarkNumberNormalizer`，在去标点之前执行，保留小数点 `.` 与 `%` 语义）；
/// 3. 全角转半角（全角英文字母、数字转为 ASCII 标准字符）；
/// 4. 英文小写化；
/// 5. 去除所有标点符号与特殊符号（涵盖中英文标点、CJK 符号等；开启数字规范化时保留小数点 `.` 与 `%`）；
/// 6. 去除所有空白字符（空格、Tab、换行、零宽字符等）。
public enum BenchmarkNormalizer: Sendable {
    /// 对输入文本执行全流程归一化。
    /// - Parameters:
    ///   - text: 输入文本。
    ///   - numberNormalization: 是否启用数字规范化（默认 `true`）。关闭时保持历史行为（不转换数字且移除所有 `.` 与 `%`）。
    ///   - scriptNormalizer: 简繁规范化器（默认 ChineseScriptNormalizer.shared）。
    /// - Returns: 归一化后的连续字符文本。
    public static func normalize(
        _ text: String,
        numberNormalization: Bool = true,
        scriptNormalizer: any ChineseScriptNormalizing = ChineseScriptNormalizer.shared
    ) -> String {
        guard !text.isEmpty else { return "" }

        // 1. 简繁统一（繁体 -> 简体）
        let simplified = scriptNormalizer.normalize(text)

        // 2. 数字规范化（在去标点前执行，避免 15.6% 被压成 156）
        let numberNormalized = numberNormalization ? BenchmarkNumberNormalizer.normalize(simplified) : simplified

        // 3. 遍历标量，处理全角转半角、过滤空白与标点、英文小写
        let scalars = Array(numberNormalized.unicodeScalars)
        var result = ""
        result.reserveCapacity(scalars.count)

        for idx in scalars.indices {
            var val = scalars[idx].value

            // 全角大写字母 0xFF21-0xFF3A (Ａ-Ｚ) -> 半角 0x0041-0x005A (A-Z)
            if val >= 0xFF21 && val <= 0xFF3A {
                val = val - 0xFF21 + 0x0041
            }
            // 全角小写字母 0xFF41-0xFF5A (ａ-ｚ) -> 半角 0x0061-0x007A (a-z)
            else if val >= 0xFF41 && val <= 0xFF5A {
                val = val - 0xFF41 + 0x0061
            }
            // 全角数字 0xFF10-0xFF19 (０-９) -> 半角 0x0030-0x0039 (0-9)
            else if val >= 0xFF10 && val <= 0xFF19 {
                val = val - 0xFF10 + 0x0030
            }

            guard let convertedScalar = UnicodeScalar(val) else { continue }
            let char = Character(convertedScalar)

            // 过滤空白字符（空格、制表符、换行、回车、全角空格、零宽字符）
            if char.isWhitespace || char.isNewline || isZeroWidthOrSpace(convertedScalar) {
                continue
            }

            // 开启数字规范化时保留小数点（两侧均为 ASCII 数字）与百分号 %
            if numberNormalization {
                if val == 0x0025 { // '%'
                    result.append("%")
                    continue
                }
                if val == 0x002E && isDecimalPoint(at: idx, in: scalars) { // '.'
                    result.append(".")
                    continue
                }
            }

            // 过滤标点符号与特殊字符
            if isPunctuationOrSymbol(char, scalar: convertedScalar) {
                continue
            }

            // 英文转小写并追加
            for lowerChar in char.lowercased() {
                result.append(lowerChar)
            }
        }

        return result
    }

    private static func isDecimalPoint(at index: Int, in scalars: [UnicodeScalar]) -> Bool {
        guard index > 0 && index + 1 < scalars.count else { return false }
        return isASCIIDigit(scalars[index - 1]) && isASCIIDigit(scalars[index + 1])
    }

    private static func isASCIIDigit(_ scalar: UnicodeScalar) -> Bool {
        scalar.value >= 0x0030 && scalar.value <= 0x0039
    }

    /// 判断是否为零宽字符或全角/特殊空白
    private static func isZeroWidthOrSpace(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        // 0x3000: 全角空格 IDEOGRAPHIC SPACE
        // 0x200B: ZERO WIDTH SPACE
        // 0x200C: ZERO WIDTH NON-JOINER
        // 0x200D: ZERO WIDTH JOINER
        // 0xFEFF: ZERO WIDTH NO-BREAK SPACE
        return v == 0x3000 || v == 0x200B || v == 0x200C || v == 0x200D || v == 0xFEFF || v == 0x00A0
    }

    /// 判断字符是否为中英文标点或特殊符号
    private static func isPunctuationOrSymbol(_ char: Character, scalar: UnicodeScalar) -> Bool {
        if char.isPunctuation || char.isSymbol || char.isMathSymbol {
            return true
        }

        let v = scalar.value
        // CJK 标点符号集 (0x3000 - 0x303F)
        if v >= 0x3000 && v <= 0x303F {
            return true
        }
        // 全角半角符号集 (0xFF00 - 0xFFEF) 中除去已被转换为数字字母的部分
        if (v >= 0xFF01 && v <= 0xFF0F) ||
           (v >= 0xFF1A && v <= 0xFF20) ||
           (v >= 0xFF3B && v <= 0xFF40) ||
           (v >= 0xFF5B && v <= 0xFF65) ||
           (v >= 0xFFE0 && v <= 0xFFEE) {
            return true
        }
        // 中文常见扩展标点：省略号、破折号、引号等
        // 0x2010 - 0x2027 (Hyphens, Dashes, Quotes, Ellipsis)
        if v >= 0x2010 && v <= 0x2027 {
            return true
        }
        // 0x2030 - 0x205E (General Punctuation)
        if v >= 0x2030 && v <= 0x205E {
            return true
        }

        return false
    }
}
