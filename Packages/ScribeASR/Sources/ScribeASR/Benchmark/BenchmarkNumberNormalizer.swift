import Foundation

/// 评测文本中文/英文数字规范化工具。
///
/// 在 `BenchmarkNormalizer` 去标点之前执行，将参考文本与识别文本中等价的数值写法统一为
/// 不带千分位的阿拉伯数字（小数保留 `.`，百分数保留 `%`），避免仅因数字写法不同产生虚高 CER，
/// 同时防止去标点步骤把 `15.6%` 压成 `156` 而掩盖小数点或百分号识别错误。
///
/// ## 规范化规则
/// 1. **全角转半角（数值相关字符）**：`０-９`、`．`、`％` 转为 ASCII `0-9`、`.`、`%`。
/// 2. **千分位去逗号**：`3,280,000` / `3280,000` -> `3280000`（支持小数如 `1,234.56` -> `1234.56`）。
/// 3. **百分数统一**：`百分之` + 阿拉伯/中文数字（及 `百分之百`）-> `<数字>%`（如 `百分之十五点六` -> `15.6%`）。
/// 4. **阿拉伯数字 + 中文量级单位**：`328万` -> `3280000`、`1.5亿` -> `150000000`、`3千` -> `3000`、`3百万` -> `3000000`。
/// 5. **纯中文数字**：
///    - 年份/逐位数字（4位及以上纯中文数字 `[零〇一二三四五六七八九]`）：`二零二六` -> `2026`。
///    - 复合位值数字（含 `十/百/千/万/亿/点`）：`三十` -> `30`、`十一` -> `11`、`一百零五` -> `105`、`十五点六` -> `15.6`。
///    - 序数与量词约定：
///      - `第` + 中文数字（1–999，如 `第一`、`第二`、`第十二`）统一转为 `第1`、`第2`、`第12`；
///      - 单个中文数字 `[一二三四五六七八九十]` 仅在紧跟明确计数/日期/货币后缀（`月`、`日`、`号`、`元`、`次`、`笔`、`批`）时转换
///        （如 `三月` -> `3月`、`三次` -> `3次`），其余语境（如 `一切`、`十分`、`快一点`、`千万不要`、`两个人`）保持原样不猜测。
/// 6. **货币符号统一**：紧邻数字前的 `¥`/`￥` 与紧邻数字后的 `元` 统一移除（如 `¥35万`、`35万元`、`350000元` -> `350000`）；
///    非数字语境的 `元`（如 `元旦`、`元素`、`美元`）保持原样。
public enum BenchmarkNumberNormalizer: Sendable {
    private static let digitMap: [Character: Int] = [
        "零": 0, "〇": 0,
        "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
    ]

    private static let smallUnitMap: [Character: Int] = [
        "十": 10, "百": 100, "千": 1000
    ]

    private static let magnitudeMultiplierMap: [(unit: String, multiplier: Decimal)] = [
        ("万亿", Decimal(string: "1000000000000")!),
        ("千万", Decimal(string: "10000000")!),
        ("百万", Decimal(string: "1000000")!),
        ("十万", Decimal(string: "100000")!),
        ("亿", Decimal(string: "100000000")!),
        ("万", Decimal(string: "10000")!),
        ("千", Decimal(string: "1000")!),
        ("百", Decimal(string: "100")!)
    ]

    private static let explicitSingleDigitSuffixes: Set<Character> = [
        "月", "日", "号", "元", "次", "笔", "批"
    ]

    private static let chineseNumberChars: Set<Character> = [
        "零", "〇", "一", "二", "两", "三", "四", "五", "六", "七", "八", "九",
        "十", "百", "千", "万", "亿", "点"
    ]

    private static let pureDigitOnlyChars: Set<Character> = [
        "零", "〇", "一", "二", "三", "四", "五", "六", "七", "八", "九"
    ]

    private static let ambiguousStandaloneCompounds: Set<String> = [
        "千万", "百万", "万亿", "亿万"
    ]

    /// 对输入文本执行数字规范化。
    /// - Parameter text: 建议先经过简繁统一后的文本。
    /// - Returns: 数值写法统一后的文本。
    public static func normalize(_ text: String) -> String {
        guard !text.isEmpty else { return "" }

        var result = normalizeFullWidthNumericCharacters(text)
        result = stripThousandSeparators(result)
        result = normalizePercentages(result)
        result = normalizeArabicWithChineseMagnitude(result)
        result = normalizeChineseNumberSpans(result)
        result = stripCurrencyMarkersAroundNumbers(result)
        return result
    }

    // MARK: - Step 1: 全角数值字符转半角

    private static func normalizeFullWidthNumericCharacters(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v >= 0xFF10 && v <= 0xFF19, let converted = UnicodeScalar(v - 0xFF10 + 0x0030) {
                output.unicodeScalars.append(converted)
            } else if v == 0xFF0E { // 全角句点 ． -> .
                output.append(".")
            } else if v == 0xFF05 { // 全角百分号 ％ -> %
                output.append("%")
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    // MARK: - Step 2: 千分位逗号移除

    private static func stripThousandSeparators(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![0-9.])\d+(?:,\d{3})+(?:\.\d+)?"#) else {
            return text
        }
        return replaceMatches(in: text, regex: regex) { match in
            match.replacingOccurrences(of: ",", with: "")
        }
    }

    // MARK: - Step 3: 百分之... -> ...%

    private static func normalizePercentages(_ text: String) -> String {
        let pattern = #"百分之(\d+(?:\.\d+)?|[零〇一二两三四五六七八九十百千万亿点]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var output = text
        for match in matches.reversed() {
            let fullRange = match.range(at: 0)
            let valueRange = match.range(at: 1)
            let rawValue = nsText.substring(with: valueRange)

            let converted: String?
            if rawValue.first?.isASCII == true && rawValue.first?.isNumber == true {
                converted = rawValue
            } else if rawValue == "百" {
                converted = "100"
            } else if let decimal = parseChineseNumber(rawValue) {
                converted = formatDecimal(decimal)
            } else {
                converted = nil
            }

            if let converted, let swiftRange = Range(fullRange, in: output) {
                output.replaceSubrange(swiftRange, with: "\(converted)%")
            }
        }
        return output
    }

    // MARK: - Step 4: 阿拉伯数字 + 中文量级单位

    private static func normalizeArabicWithChineseMagnitude(_ text: String) -> String {
        let pattern = #"(?<![0-9.])(\d+(?:\.\d+)?)(万亿|千万|百万|十万|亿|万|千|百)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var output = text
        for match in matches.reversed() {
            let fullRange = match.range(at: 0)
            let numStr = nsText.substring(with: match.range(at: 1))
            let unitStr = nsText.substring(with: match.range(at: 2))

            guard let base = Decimal(string: numStr),
                  let multiplier = magnitudeMultiplierMap.first(where: { $0.unit == unitStr })?.multiplier,
                  let swiftRange = Range(fullRange, in: output) else {
                continue
            }
            output.replaceSubrange(swiftRange, with: formatDecimal(base * multiplier))
        }
        return output
    }

    // MARK: - Step 5: 纯中文数字

    private static func normalizeChineseNumberSpans(_ text: String) -> String {
        let chars = Array(text)
        var output = ""
        output.reserveCapacity(chars.count)

        var idx = 0
        while idx < chars.count {
            if chineseNumberChars.contains(chars[idx]) {
                var end = idx + 1
                while end < chars.count && chineseNumberChars.contains(chars[end]) {
                    end += 1
                }

                // 末尾的「点」若无小数位（如「一点」「十五点」），不纳入数字片段
                if end > idx && chars[end - 1] == "点" {
                    end -= 1
                }

                if end > idx {
                    let prevChar: Character? = idx > 0 ? chars[idx - 1] : nil
                    let nextChar: Character? = end < chars.count ? chars[end] : nil
                    let span = String(chars[idx..<end])

                    if let converted = convertChineseSpanIfApplicable(span, prevChar: prevChar, nextChar: nextChar) {
                        output.append(converted)
                    } else {
                        output.append(span)
                    }
                    idx = end
                    continue
                }
            }

            output.append(chars[idx])
            idx += 1
        }

        return output
    }

    private static func convertChineseSpanIfApplicable(
        _ span: String,
        prevChar: Character?,
        nextChar: Character?
    ) -> String? {
        guard !span.isEmpty else { return nil }

        // 以「点」开头不是有效中文数字（如「点点头」）
        if span.first == "点" {
            return nil
        }

        // 1. 纯数字字符序列（无单位、无「点」、无「两」）
        if span.allSatisfy({ pureDigitOnlyChars.contains($0) }) {
            if span.count >= 4 {
                // 4位及以上逐位读法（如 二零二六 -> 2026）
                return String(span.compactMap { digitMap[$0].map { Character(String($0)) } })
            }
            if span.count == 1, let digit = digitMap[span.first!] {
                // 单个数字仅在「第X」或明确量词/日期/货币后缀前转换
                if prevChar == "第" || (nextChar.map { explicitSingleDigitSuffixes.contains($0) } ?? false) {
                    return String(digit)
                }
            }
            // 2~3 位纯数字序列（如「三四天」「一两个」）保持原样不猜测
            return nil
        }

        // 2. 单个「两」不转换（「两个人」「两难」）
        if span == "两" {
            return nil
        }

        // 3. 单个「十」仅在「第」后或明确后缀前转换（避免「十分」「十字」）
        if span == "十" {
            if prevChar == "第" || (nextChar.map { explicitSingleDigitSuffixes.contains($0) } ?? false) {
                return "10"
            }
            return nil
        }

        // 4. 单个量级单位（「百」「千」「万」「亿」）或歧义词（「千万」「百万」）
        if span.count == 1 && smallUnitMap[span.first!] != nil {
            return nil
        }
        if span == "万" || span == "亿" {
            return nil
        }
        if ambiguousStandaloneCompounds.contains(span) && nextChar != "元" {
            return nil
        }

        // 5. 复合中文数字解析
        guard let decimal = parseChineseNumber(span) else {
            return nil
        }
        return formatDecimal(decimal)
    }

    // MARK: - Step 6: 货币符号

    private static func stripCurrencyMarkersAroundNumbers(_ text: String) -> String {
        var result = text
        if let prefixRegex = try? NSRegularExpression(pattern: #"[¥￥](?=[0-9])"#) {
            result = replaceMatches(in: result, regex: prefixRegex) { _ in "" }
        }
        if let suffixRegex = try? NSRegularExpression(pattern: #"(?<=[0-9])元"#) {
            result = replaceMatches(in: result, regex: suffixRegex) { _ in "" }
        }
        return result
    }

    // MARK: - 中文数字解析器

    /// 解析中文数字（支持整数、小数「点」、亿万节、以及「一百五」类口语省略尾位）。
    private static func parseChineseNumber(_ raw: String) -> Decimal? {
        guard !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "点", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }

        let intStr = String(parts[0])
        guard !intStr.isEmpty, let intVal = parseChineseInteger(intStr) else {
            return nil
        }

        if parts.count == 1 {
            return intVal
        }

        var fracStr = String(parts[1])
        var trailingMultiplier = Decimal(1)
        for entry in magnitudeMultiplierMap where fracStr.hasSuffix(entry.unit) {
            fracStr.removeLast(entry.unit.count)
            trailingMultiplier = entry.multiplier
            break
        }

        guard !fracStr.isEmpty else { return nil }
        var fracDigits = ""
        for ch in fracStr {
            guard pureDigitOnlyChars.contains(ch), let d = digitMap[ch] else {
                return nil
            }
            fracDigits.append(String(d))
        }

        let intFormatted = formatDecimal(intVal)
        guard let combined = Decimal(string: "\(intFormatted).\(fracDigits)") else {
            return nil
        }
        return combined * trailingMultiplier
    }

    private static func parseChineseInteger(_ raw: String) -> Decimal? {
        guard !raw.isEmpty else { return nil }
        let chars = Array(raw)

        // 若无单位字符且长度 >= 2，仅当纯数字时已在外部按逐位处理；此处处理含单位的位值制数字
        var total = Decimal(0)
        var section = Decimal(0)
        var currentDigit: Int? = nil
        var lastUnit = 1
        var sawZeroBeforeDigit = false

        for ch in chars {
            if ch == "零" || ch == "〇" {
                if currentDigit != nil {
                    // 例如「二零零八」若误入此处，非标准位值；但「一百零五」时 currentDigit 为 nil
                    return nil
                }
                sawZeroBeforeDigit = true
                continue
            }

            if let d = digitMap[ch] {
                if currentDigit != nil {
                    // 连续两个非零数字（如「三四」）不是位值制整数
                    return nil
                }
                currentDigit = d
                continue
            }

            if let unit = smallUnitMap[ch] {
                let digit = currentDigit ?? (ch == "十" ? 1 : nil)
                guard let digit else { return nil }
                section += Decimal(digit) * Decimal(unit)
                currentDigit = nil
                lastUnit = unit
                sawZeroBeforeDigit = false
                continue
            }

            if ch == "万" {
                let value = section + Decimal(currentDigit ?? 0)
                if value == 0 && total == 0 {
                    return nil
                }
                total += value * Decimal(10_000)
                section = 0
                currentDigit = nil
                lastUnit = 10_000
                sawZeroBeforeDigit = false
                continue
            }

            if ch == "亿" {
                let value = total + section + Decimal(currentDigit ?? 0)
                if value == 0 {
                    return nil
                }
                total = value * Decimal(100_000_000)
                section = 0
                currentDigit = nil
                lastUnit = 100_000_000
                sawZeroBeforeDigit = false
                continue
            }

            return nil
        }

        if let trailing = currentDigit {
            if !sawZeroBeforeDigit && lastUnit >= 100 {
                // 口语省略尾位：一百五 -> 150, 两千五 -> 2500, 三万五 -> 35000, 一亿五 -> 150000000
                let implicitMultiplier = Decimal(lastUnit / 10)
                if lastUnit >= 10_000 {
                    total += Decimal(trailing) * implicitMultiplier
                } else {
                    section += Decimal(trailing) * implicitMultiplier
                }
            } else {
                section += Decimal(trailing)
            }
        }

        return total + section
    }

    // MARK: - Helpers

    private static func formatDecimal(_ value: Decimal) -> String {
        var mutable = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &mutable, 12, .plain)
        let str = NSDecimalNumber(decimal: rounded).stringValue
        return str
    }

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression,
        transform: (String) -> String
    ) -> String {
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var output = text
        for match in matches.reversed() {
            let matched = nsText.substring(with: match.range)
            let replacement = transform(matched)
            if let swiftRange = Range(match.range, in: output) {
                output.replaceSubrange(swiftRange, with: replacement)
            }
        }
        return output
    }
}
