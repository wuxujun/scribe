import Foundation

/// 本地口语转写口癖清理与标点修复器。
///
/// 完全基于本地规则与正则表达式，零外部网络请求，零 LLM 依赖。
/// 专为中文口语场景设计，清理无意义语气词与重复叠词，补全句末标点，规范中文标点。
public enum LocalDisfluencyCleaner {
    /// 清理单个文本字符串。
    ///
    /// 句末标点补全遵循保守原则：仅当句末出现明确疑问语气词（`吗`/`呢`/`吧`）、
    /// 句末疑问短语（如`怎么样`/`是不是`/`对不对`/`能不能`/`可不可以`/`会不会`/`多少`/`几点`），
    /// 或句首以礼貌发问词`请问`开头时补全`？`；无法确定语气的句子一律补全`。`，
    /// 避免将包含疑问代词的陈述句误改写为问句。
    public static func clean(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return "" }

        // 1. 去除无意义重复叠词（例如 "对对对" -> "对", "那个那个" -> "那个", "就是就是" -> "就是"）
        result = removeStutters(result)

        // 2. 去除句首口癖与停顿语气词（例如 "嗯，", "呃...", "那个，", "就是说，"）
        result = removeLeadingFillers(result)

        // 3. 去除句中停顿口癖（例如 "，嗯，", "，呃，", "，那个，"）
        result = removeInterPhraseFillers(result)

        // 4. 规范标点符号（去除连缀重复标点、多余首尾空格、句首标点）
        result = normalizePunctuation(result)

        // 5. 补全句末标点（如果缺失句末标点，依据语气补全 "。" 或 "？"）
        result = completeSentencePunctuation(result)

        return result
    }

    // MARK: - 内部清理步骤

    private static func removeStutters(_ text: String) -> String {
        var str = text
        // 处理连续多字符与单字符叠词，支持带逗号与无逗号两种情况
        let patterns = [
            #"((?:那个|这个|就是|然后))(?:[，,、\s]*\1)+"#,
            #"(对)(?:[，,、\s]*\1)+"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                str = regex.stringByReplacingMatches(
                    in: str,
                    options: [],
                    range: NSRange(location: 0, length: (str as NSString).length),
                    withTemplate: "$1"
                )
            }
        }
        return str
    }

    private static func removeLeadingFillers(_ text: String) -> String {
        var str = text
        // 句首语气词与语气停顿：嗯，呃，额，啊，呀，噢，哦，那个，就是说，怎么说呢 等
        let patterns = [
            #"^(?:[嗯呃额]+[，,、\s]*)+"#,
            #"^(?:[啊呀噢哦]+[，,、\s]+)"#,
            #"^(?:那个|就是说|怎么说呢|话说|坦白讲|老实说)[，,、\s]+"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                str = regex.stringByReplacingMatches(
                    in: str,
                    options: [],
                    range: NSRange(location: 0, length: (str as NSString).length),
                    withTemplate: ""
                )
            }
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func removeInterPhraseFillers(_ text: String) -> String {
        var str = text
        // 句中独立语气词停顿：如 "，嗯，" / "，呃，" / "，那个，" / "，就是说，"
        let patterns = [
            #"[，,]\s*(?:嗯|呃|额)\s*[，,]"#: "",
            #"[，,]\s*(?:那个|就是说)\s*[，,]"#: "，"
        ]
        for (pattern, template) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                str = regex.stringByReplacingMatches(
                    in: str,
                    options: [],
                    range: NSRange(location: 0, length: (str as NSString).length),
                    withTemplate: template
                )
            }
        }
        return str
    }

    private static func normalizePunctuation(_ text: String) -> String {
        var str = text

        // 去除连续重复的标点
        let deduplicatePatterns: [(String, String)] = [
            (#"[，,]{2,}"#, "，"),
            (#"[。]{2,}"#, "。"),
            (#"[？?]{2,}"#, "？"),
            (#"[！!]{2,}"#, "！")
        ]
        for (pattern, template) in deduplicatePatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                str = regex.stringByReplacingMatches(
                    in: str,
                    options: [],
                    range: NSRange(location: 0, length: (str as NSString).length),
                    withTemplate: template
                )
            }
        }

        // 去除中文标点符号两端的多余空白
        if let regex = try? NSRegularExpression(pattern: #"\s*([，。！？；：、])\s*"#) {
            str = regex.stringByReplacingMatches(
                in: str,
                options: [],
                range: NSRange(location: 0, length: (str as NSString).length),
                withTemplate: "$1"
            )
        }

        // 去除句首残留标点
        if let regex = try? NSRegularExpression(pattern: #"^[，,。、；;！!？?\s]+"#) {
            str = regex.stringByReplacingMatches(
                in: str,
                options: [],
                range: NSRange(location: 0, length: (str as NSString).length),
                withTemplate: ""
            )
        }

        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 补全句末标点。
    ///
    /// 采用保守原则：仅根据句末明确疑问标记（`吗`/`呢`/`吧` 或常见句末疑问短语）
    /// 以及句首礼貌发问词 `请问` 补全 `？`；无法确定语气时一律补全 `。`，
    /// 防止把句中含「谁」「怎么」「什么时候」「多少」「如何」等词的陈述句误改为问句。
    private static func completeSentencePunctuation(_ text: String) -> String {
        var str = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastChar = str.last else { return str }

        // 若末尾是停顿标点（逗号、分号），替换为句末标点
        if lastChar == "，" || lastChar == "," || lastChar == "、" || lastChar == "；" || lastChar == ";" {
            str.removeLast()
        }

        guard let updatedLast = str.last else { return str }
        let terminalPunctuation: Set<Character> = ["。", "！", "!", "？", "?", "…", "~"]
        if terminalPunctuation.contains(updatedLast) {
            return str
        }

        // 仅依据句末疑问语气词/疑问短语或句首礼貌发问词「请问」判定疑问句；其余保守补「。」
        let questionEndings = [
            "吗", "呢", "吧",
            "怎么样", "是不是", "对不对", "能不能", "可不可以", "会不会", "多少", "几点"
        ]
        let isQuestion = questionEndings.contains { str.hasSuffix($0) } || str.hasPrefix("请问")
        if isQuestion {
            str.append("？")
        } else {
            str.append("。")
        }
        return str
    }
}
