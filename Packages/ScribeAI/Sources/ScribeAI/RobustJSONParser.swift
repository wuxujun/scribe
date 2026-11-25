import Foundation

/// JSON 容错解析错误。
public enum JSONParserError: Error, LocalizedError, Sendable, Equatable {
    /// 未能在文本中找到有效的 JSON 结构（未找到 `{` 或 `[`）。
    case noJSONFound
    /// JSON 解码最终失败。
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noJSONFound:
            return "No valid JSON structure found in LLM output"
        case .decodingFailed(let reason):
            return "Failed to decode JSON: \(reason)"
        }
    }
}

/// 针对大语言模型输出的容错 JSON 解析器。
///
/// 具备以下容错能力：
/// 1. 去除 ```` ```json ```` 或 ```` ``` ```` 等 Markdown 代码块包裹；
/// 2. 剥离模型输出的前导文本（如 "好的，这是结果："）与尾随文本（如 "希望对你有帮助！"）；
/// 3. 去除数组与对象末尾的非法逗号（Trailing Commas，如 `[1, 2, ]` 或 `{"a": 1, }`）；
/// 4. 将用单引号包裹的 JSON 键与值（如 `{'name': 'test'}`）自动规范化为合法双引号；
/// 5. 自动转义字符串内部未转义的字面量换行符与制表符；
/// 6. 先尝试直接原样解码；若直接解码成功则不修改文本，保证零副作用。
public enum RobustJSONParser {
    /// 从原始模型回复中解析指定的 Decodable 类型。
    /// - Parameters:
    ///   - type: 目标 Decodable 类型。
    ///   - rawText: 模型返回的原始文本。
    /// - Returns: 解码后的类型实例。
    /// - Throws: `JSONParserError`
    public static func parse<T: Decodable>(_ type: T.Type, from rawText: String) throws -> T {
        let candidate = try extractCandidateJSON(from: rawText)

        // 1. 尝试直接解码，完全原汁原味
        if let directResult = try? JSONDecoder().decode(T.self, from: Data(candidate.utf8)) {
            return directResult
        }

        // 2. 直接解码失败，应用容错清洗器
        let sanitized = sanitizeJSON(candidate)
        do {
            return try JSONDecoder().decode(T.self, from: Data(sanitized.utf8))
        } catch {
            throw JSONParserError.decodingFailed(error.localizedDescription)
        }
    }

    /// 提取最外层有效 JSON 字符串候选（剥离 Markdown 代码块与前后文本）。
    public static func extractCandidateJSON(from rawText: String) throws -> String {
        var text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. 去除 Markdown 代码块包裹
        if let codeBlockContent = extractMarkdownCodeBlock(from: text) {
            text = codeBlockContent.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 2. 定位最外层的 { ... } 或 [ ... ]
        let firstObject = text.firstIndex(of: "{")
        let firstArray = text.firstIndex(of: "[")

        let startIndex: String.Index
        let isArray: Bool

        switch (firstObject, firstArray) {
        case let (.some(o), .some(a)):
            if o < a {
                startIndex = o
                isArray = false
            } else {
                startIndex = a
                isArray = true
            }
        case let (.some(o), .none):
            startIndex = o
            isArray = false
        case let (.none, .some(a)):
            startIndex = a
            isArray = true
        case (.none, .none):
            throw JSONParserError.noJSONFound
        }

        let endChar: Character = isArray ? "]" : "}"
        guard let endIndex = text.lastIndex(of: endChar), endIndex >= startIndex else {
            throw JSONParserError.noJSONFound
        }

        let candidate = String(text[startIndex...endIndex])
        return candidate.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 提取 Markdown 代码块内容。
    private static func extractMarkdownCodeBlock(from text: String) -> String? {
        let pattern = #"```(?:json)?\s*([\s\S]*?)\s*```"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: text.utf16.count)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    /// 容错清洗：处理尾随逗号、单引号替换、字面换行转义。
    public static func sanitizeJSON(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count + 16)

        let chars = Array(input)
        var i = 0
        let n = chars.count

        var inQuote: Character? = nil // 当前是否在引号内部（'"' 或 '\''）
        var isEscaped = false

        while i < n {
            let c = chars[i]

            if let quote = inQuote {
                // 处于引号内部
                if isEscaped {
                    isEscaped = false
                    output.append(c)
                } else if c == "\\" {
                    isEscaped = true
                    output.append(c)
                } else if c == quote {
                    // 引号闭合
                    inQuote = nil
                    output.append("\"") // 统一闭合为双引号
                } else if quote == "'" && c == "\"" {
                    // 原本在单引号字符串内的双引号，转义为 \"
                    output.append("\\\"")
                } else if c == "\n" {
                    output.append("\\n")
                } else if c == "\r" {
                    output.append("\\r")
                } else if c == "\t" {
                    output.append("\\t")
                } else {
                    output.append(c)
                }
            } else {
                // 处于引号外部
                if c == "\"" {
                    inQuote = "\""
                    output.append("\"")
                } else if c == "'" {
                    // 单引号开启，统一替换为双引号
                    inQuote = "'"
                    output.append("\"")
                } else if c == "," {
                    // 检查尾随逗号：查看其后紧接着的非空白字符是否为 } 或 ]
                    var nextIdx = i + 1
                    while nextIdx < n && chars[nextIdx].isWhitespace {
                        nextIdx += 1
                    }
                    if nextIdx < n && (chars[nextIdx] == "}" || chars[nextIdx] == "]") {
                        // 发现尾随逗号，跳过该逗号
                    } else {
                        output.append(c)
                    }
                } else {
                    output.append(c)
                }
            }

            i += 1
        }

        return output
    }
}
