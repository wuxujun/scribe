import Foundation
import ScribeCore

/// ScribeAI 提示词集中管理。
///
/// 具备明确的版本号标识，便于结果追溯与版本迭代。
/// 强制要求大模型以 JSON 格式输出，方便容错解析与结构化落地。
public enum Prompts {
    // MARK: - 提示词版本标识

    /// 单块快速摘要提示词版本。
    public static let summarySingleVersion = "summary.single.v1"
    /// 切片要点提炼提示词版本（Map 阶段）。
    public static let summaryChunkVersion = "summary.chunk.v1"
    /// 多切片最终汇总提示词版本（Reduce 阶段）。
    public static let summaryFinalVersion = "summary.final.v1"
    /// 待办提取提示词版本。
    public static let actionItemsVersion = "action_items.v1"
    /// 逐片段翻译提示词版本。
    public static let translateVersion = "translate.v1"
    /// 逐片段文本清理提示词版本。
    public static let cleanTranscriptVersion = "clean_transcript.v1"

    // MARK: - 内部数据传输对象 (DTOs)

    /// 单切片要点提取 DTO。
    public struct ChunkSummaryDTO: Codable, Sendable {
        public var keyPoints: [String]
        public var summary: String

        public init(keyPoints: [String], summary: String) {
            self.keyPoints = keyPoints
            self.summary = summary
        }
    }

    /// 完整会议摘要 DTO。
    public struct FinalSummaryDTO: Codable, Sendable {
        public var title: String
        public var keyPoints: [String]
        public var conclusion: String

        public init(title: String, keyPoints: [String], conclusion: String) {
            self.title = title
            self.keyPoints = keyPoints
            self.conclusion = conclusion
        }
    }

    /// 待办提取条目 DTO。
    public struct ActionItemDTO: Codable, Sendable {
        public var content: String
        public var assignee: String?
        public var dueDate: String?
        public var timestamp: Double

        public init(content: String, assignee: String? = nil, dueDate: String? = nil, timestamp: Double) {
            self.content = content
            self.assignee = assignee
            self.dueDate = dueDate
            self.timestamp = timestamp
        }
    }

    /// 翻译条目 DTO。
    public struct TranslationItemDTO: Codable, Sendable {
        public var id: String
        public var translatedText: String

        public init(id: String, translatedText: String) {
            self.id = id
            self.translatedText = translatedText
        }
    }

    /// 文本清理条目 DTO。
    public struct CleaningItemDTO: Codable, Sendable {
        public var id: String
        public var cleanedText: String

        public init(id: String, cleanedText: String) {
            self.id = id
            self.cleanedText = cleanedText
        }
    }

    // MARK: - Prompt 生成方法

    /// 生成单块转写文本的完整会议摘要 Prompt。
    public static func makeSingleSummaryPrompt(transcriptText: String, sessionTitle: String?) -> [LLMMessage] {
        let titleContext = sessionTitle.map { "参考会议标题：\($0)" } ?? ""
        let systemPrompt = """
        你是一名专业会议纪要分析助手。请分析转录文本，生成结构化会议纪要。
        \(titleContext)

        要求：
        1. 提炼明确的会议主题作为标题 (title)；
        2. 归纳核心讨论要点列表 (keyPoints)，每条要点简明扼要；
        3. 给出最终结论与整体概述 (conclusion)；
        4. 必须严格以 JSON 格式输出，不要输出任何非 JSON 文本。
        JSON 结构如下：
        {
          "title": "会议标题",
          "keyPoints": ["要点1", "要点2"],
          "conclusion": "会议总体结论"
        }
        """

        let userPrompt = """
        会议转录内容如下：
        \(transcriptText)
        """

        return [
            LLMMessage(role: .system, content: systemPrompt),
            LLMMessage(role: .user, content: userPrompt)
        ]
    }

    /// 生成切片要点提取 Prompt（Map 阶段）。
    public static func makeChunkSummaryPrompt(chunkText: String, chunkIndex: Int, totalChunks: Int) -> [LLMMessage] {
        let systemPrompt = """
        你是一名专业会议记录分析助手。现在正在处理一次长会议的第 \(chunkIndex) / \(totalChunks) 个片段。
        请提炼该片段的核心讨论要点和概括。

        要求：
        1. 提取本片段的关键要点列表 (keyPoints)；
        2. 给出本片段的一两句简明概述 (summary)；
        3. 必须严格以 JSON 格式输出，不要输出任何非 JSON 文本。
        JSON 结构如下：
        {
          "keyPoints": ["本片段要点1", "本片段要点2"],
          "summary": "本片段讨论概要"
        }
        """

        let userPrompt = """
        片段转录内容：
        \(chunkText)
        """

        return [
            LLMMessage(role: .system, content: systemPrompt),
            LLMMessage(role: .user, content: userPrompt)
        ]
    }

    /// 生成多切片最终汇总 Prompt（Reduce 阶段）。
    public static func makeFinalSummaryPrompt(intermediateSummaries: [ChunkSummaryDTO], sessionTitle: String?) -> [LLMMessage] {
        let titleContext = sessionTitle.map { "参考会议标题：\($0)" } ?? ""
        var combinedText = ""
        for (i, summary) in intermediateSummaries.enumerated() {
            combinedText += "【第 \(i + 1) 部分要点】\n"
            for point in summary.keyPoints {
                combinedText += "- \(point)\n"
            }
            combinedText += "概要：\(summary.summary)\n\n"
        }

        let systemPrompt = """
        你是一名高级行政与会议整理专家。以下是一场长会议各分块的中间提炼要点。
        请将这些分块要点综合去重、归纳整合，输出最终的完整会议总结。
        \(titleContext)

        要求：
        1. 给出整体会议标题 (title)；
        2. 整理最核心的要点列表 (keyPoints)，合并重复事项；
        3. 给出会议总体结论与推进决定 (conclusion)；
        4. 必须严格以 JSON 格式输出，不要输出任何非 JSON 文本。
        JSON 结构如下：
        {
          "title": "会议标题",
          "keyPoints": ["核心要点1", "核心要点2"],
          "conclusion": "总体结论"
        }
        """

        return [
            LLMMessage(role: .system, content: systemPrompt),
            LLMMessage(role: .user, content: combinedText)
        ]
    }

    /// 生成待办事项提取 Prompt。
    public static func makeActionItemsPrompt(transcriptText: String) -> [LLMMessage] {
        let systemPrompt = """
        你是一名严谨的项目管理分析助手。请从会议转录文本中提取所有明确或隐含的待办事项（Action Items）。

        要求：
        1. 仅提取需要后续跟进或执行的任务 (content)；
        2. 若能从上下文中推断出负责人，填入 assignee，否则填 null；
        3. 若提到时间节点或截止日期，填入 dueDate，否则填 null；
        4. timestamp 必须填写该任务被提出或确认时在对话中所对应的来源时间戳（秒数浮点数，直接使用对话行中的时间换算秒数）；
        5. 必须严格以 JSON 数组格式输出，若无待办则输出空数组 []。不要输出任何非 JSON 文本。
        JSON 结构示例：
        [
          {
            "content": "修改设计稿",
            "assignee": "张三",
            "dueDate": "本周五",
            "timestamp": 120.0
          }
        ]
        """

        let userPrompt = """
        会议对话如下：
        \(transcriptText)
        """

        return [
            LLMMessage(role: .system, content: systemPrompt),
            LLMMessage(role: .user, content: userPrompt)
        ]
    }

    /// 生成逐片段批量翻译 Prompt。
    public static func makeTranslatePrompt(segments: [Segment], targetLanguage: String) -> [LLMMessage] {
        let systemPrompt = """
        你是一名专业同传翻译助手。请将给定的转录片段列表翻译为指定的语言：\(targetLanguage)。

        重要规则：
        1. 必须逐条翻译，保持语义地道、准确；
        2. 结果中必须保留每条片段原本的 id，保持一一对应；
        3. 必须严格以 JSON 数组格式输出，不要遗漏任何一条片段；
        4. 不要输出任何非 JSON 解释说明。
        JSON 结构示例：
        [
          {
            "id": "12345678-ABCD-...",
            "translatedText": "Translated text"
          }
        ]
        """

        var inputItems: [[String: String]] = []
        for seg in segments {
            inputItems.append([
                "id": seg.id.uuidString,
                "text": seg.text
            ])
        }

        let jsonData = (try? JSONSerialization.data(withJSONObject: inputItems, options: [.prettyPrinted])) ?? Data()
        let jsonString = String(data: jsonData, encoding: .utf8) ?? "[]"

        return [
            LLMMessage(role: .system, content: systemPrompt),
            LLMMessage(role: .user, content: jsonString)
        ]
    }

    /// 生成逐片段批量文本清理 Prompt。
    /// 仅包含片段 ID 与转写文本，不包含时间戳、说话人与任何元数据，严禁泄露音频与隐私。
    public static func makeCleanTranscriptPrompt(segments: [Segment]) -> [LLMMessage] {
        let systemPrompt = """
        你是一名专业的口语转写文本清理助手。你的任务是对输入的语音识别文本进行口癖清理与标点规范化。

        重要规则：
        1. 绝对不要改变原意，不要总结、概括、改写或扩写内容；
        2. 清理口癖词（如“嗯”、“呃”、“额”、“啊”、“那个”、“就是说”等语气词和无意义重复）；
        3. 补全或规范标点符号（句末补全句号或问号，清理连缀多余标点）；
        4. 严禁改动任何数字、金额、日期、百分比（如 100 绝不能变成 10 或一百）；
        5. 严禁修改或删除任何英文单词、代码、品牌与技术术语（如 Swift, iPhone, API, PR）；
        6. 结果中必须保留每条片段原本的 id，保持一一对应；
        7. 必须严格以 JSON 数组格式输出，不要遗漏任何一条片段；
        8. 不要输出任何非 JSON 解释说明。
        JSON 结构示例：
        [
          {
            "id": "12345678-ABCD-...",
            "cleanedText": "清理后的文本。"
          }
        ]
        """

        var inputItems: [[String: String]] = []
        for seg in segments {
            inputItems.append([
                "id": seg.id.uuidString,
                "text": seg.text
            ])
        }

        let jsonData = (try? JSONSerialization.data(withJSONObject: inputItems, options: [.prettyPrinted])) ?? Data()
        let jsonString = String(data: jsonData, encoding: .utf8) ?? "[]"

        return [
            LLMMessage(role: .system, content: systemPrompt),
            LLMMessage(role: .user, content: jsonString)
        ]
    }

    /// 当 JSON 解析失败时生成附带错误信息的重试消息列表。
    public static func makeJSONRetryMessages(
        originalMessages: [LLMMessage],
        failedResponse: String,
        errorMessage: String
    ) -> [LLMMessage] {
        var messages = originalMessages
        messages.append(LLMMessage(role: .assistant, content: failedResponse))
        messages.append(LLMMessage(
            role: .user,
            content: """
            你上一次的输出无法被正常解析为合法的 JSON。
            解析错误原因：\(errorMessage)
            请修正格式，严格仅输出合法且符合指定数据结构的纯 JSON 内容。不要包含 ```json 等 Markdown 标记，也不要有任何前后解释文字。
            """
        ))
        return messages
    }
}
