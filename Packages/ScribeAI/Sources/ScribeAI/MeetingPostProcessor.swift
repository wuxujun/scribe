import Foundation
import os
import ScribeCore

/// 会议转写后处理器（负责摘要、待办提取、翻译与分块汇总）。
///
/// 遵循以下设计准则：
/// 1. 不依赖 ScribeStorage，输入为 `[Segment]` 与可选的 `SessionRecord`，结果交由上层处理；
/// 2. 默认关闭：未启用 LLM 时直接抛出 `LLMError.disabled`；
/// 3. 隐私与安全：仅传输纯文本，`os.Logger` 仅记录元数据（进度、状态、错误分类），严禁记录转写正文；
/// 4. 容错解析：模型输出强制 JSON，通过 `RobustJSONParser` 清洗代码块、前后附带说明、尾随逗号与单引号；
///    初次解析失败附带错误提示重试一次，仍失败返回明确错误，决不静默丢弃；
/// 5. 进度与取消：全程支持 `Task.checkCancellation()`；通过 `AsyncStream` 报告有序进度事件。
public final class MeetingPostProcessor: Sendable {
    /// LLM 客户端实例（支持注入 MockLLMClient 或 OpenAICompatibleClient）。
    public let client: LLMClient
    /// 客户端配置项（可选注入，用于显式检查 isEnabled 状态）。
    public let configuration: LLMConfiguration?
    /// 长会议分块配置。
    public let chunkingConfiguration: ChunkingConfiguration

    private let logger = Logger(subsystem: "com.scribe.ScribeAI", category: "MeetingPostProcessor")

    /// 初始化会议后处理器。
    /// - Parameters:
    ///   - client: LLM 客户端。
    ///   - configuration: 可选配置（若为空且 client 为 OpenAICompatibleClient，则自动读取其配置）。
    ///   - chunkingConfiguration: 分块配置，默认单块 3000 Token、重叠 200 Token。
    public init(
        client: LLMClient,
        configuration: LLMConfiguration? = nil,
        chunkingConfiguration: ChunkingConfiguration = ChunkingConfiguration()
    ) {
        self.client = client
        self.configuration = configuration
        self.chunkingConfiguration = chunkingConfiguration
    }

    // MARK: - 状态与隐私检查

    /// 校验 LLM 功能是否启用。
    private func checkEnabled() throws {
        if let config = configuration, !config.isEnabled {
            throw LLMError.disabled
        }
        if let openAIClient = client as? OpenAICompatibleClient, !openAIClient.configuration.isEnabled {
            throw LLMError.disabled
        }
    }

    // MARK: - 1. 会议摘要 (Summarize: Map-Reduce)

    /// 对转写片段进行分块并汇总生成会议摘要。
    ///
    /// - Parameters:
    ///   - segments: 原始转写片段列表。
    ///   - session: 可选关联的会话记录（提供会议标题参考）。
    ///   - progress: 进度事件 Continuation。
    /// - Returns: 包含标题、要点与结论的结构化会议摘要。
    public func summarize(
        segments: [Segment],
        session: SessionRecord? = nil,
        progress: AsyncStream<PostProcessingProgress>.Continuation? = nil
    ) async throws -> MeetingSummary {
        try checkEnabled()

        let finals = segments
            .filter { $0.isFinal }
            .sorted { $0.start < $1.start }

        guard !finals.isEmpty else {
            let emptyResult = MeetingSummary(
                title: session?.title ?? "无内容会议",
                keyPoints: [],
                conclusion: "无有效转写内容",
                promptVersion: Prompts.summarySingleVersion
            )
            progress?.yield(PostProcessingProgress(currentStep: 1, totalSteps: 1, stage: .completed, message: "转写内容为空"))
            progress?.finish()
            return emptyResult
        }

        let chunks = TranscriptChunker.chunk(segments: finals, configuration: chunkingConfiguration)

        if chunks.count <= 1 {
            // 单块直接生成
            progress?.yield(PostProcessingProgress(
                currentStep: 1,
                totalSteps: 1,
                stage: .aggregating,
                message: "正在生成会议摘要"
            ))

            let formattedText = chunks.first?.formattedText ?? TranscriptFormatter.format(segments: finals)
            let messages = Prompts.makeSingleSummaryPrompt(transcriptText: formattedText, sessionTitle: session?.title)

            let dto = try await executeWithJSONRetry(messages: messages, responseType: Prompts.FinalSummaryDTO.self)

            let summary = MeetingSummary(
                title: dto.title,
                keyPoints: dto.keyPoints,
                conclusion: dto.conclusion,
                promptVersion: Prompts.summarySingleVersion
            )

            progress?.yield(PostProcessingProgress(
                currentStep: 1,
                totalSteps: 1,
                stage: .completed,
                message: "会议摘要生成完毕"
            ))
            progress?.finish()
            return summary
        }

        // 多块 Map-Reduce
        let totalSteps = chunks.count + 1
        var intermediateSummaries: [Prompts.ChunkSummaryDTO] = []
        intermediateSummaries.reserveCapacity(chunks.count)

        // Map 阶段：逐块提取要点
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()

            let step = index + 1
            progress?.yield(PostProcessingProgress(
                currentStep: step,
                totalSteps: totalSteps,
                stage: .chunkSummarizing,
                message: "正在生成第 \(step)/\(chunks.count) 块要点"
            ))

            let messages = Prompts.makeChunkSummaryPrompt(
                chunkText: chunk.formattedText,
                chunkIndex: step,
                totalChunks: chunks.count
            )

            let chunkDTO = try await executeWithJSONRetry(messages: messages, responseType: Prompts.ChunkSummaryDTO.self)
            intermediateSummaries.append(chunkDTO)
        }

        // Reduce 阶段：汇总各块为最终会议纪要
        try Task.checkCancellation()

        progress?.yield(PostProcessingProgress(
            currentStep: totalSteps,
            totalSteps: totalSteps,
            stage: .aggregating,
            message: "正在汇总各分块要点生成最终纪要"
        ))

        let finalMessages = Prompts.makeFinalSummaryPrompt(
            intermediateSummaries: intermediateSummaries,
            sessionTitle: session?.title
        )

        let finalDTO = try await executeWithJSONRetry(messages: finalMessages, responseType: Prompts.FinalSummaryDTO.self)

        let summary = MeetingSummary(
            title: finalDTO.title,
            keyPoints: finalDTO.keyPoints,
            conclusion: finalDTO.conclusion,
            promptVersion: Prompts.summaryFinalVersion
        )

        progress?.yield(PostProcessingProgress(
            currentStep: totalSteps,
            totalSteps: totalSteps,
            stage: .completed,
            message: "会议纪要汇总完成"
        ))
        progress?.finish()

        return summary
    }

    /// 带有 AsyncStream 进度监听的摘要生成封装。
    public func summarizeWithProgress(
        segments: [Segment],
        session: SessionRecord? = nil
    ) -> (task: Task<MeetingSummary, Error>, progress: AsyncStream<PostProcessingProgress>) {
        var continuation: AsyncStream<PostProcessingProgress>.Continuation?
        let stream = AsyncStream<PostProcessingProgress> { cont in
            continuation = cont
        }

        let task = Task {
            do {
                let result = try await self.summarize(segments: segments, session: session, progress: continuation)
                continuation?.finish()
                return result
            } catch {
                continuation?.finish()
                throw error
            }
        }

        return (task, stream)
    }

    // MARK: - 2. 待办事项提取 (Action Items)

    /// 提取会议转写中的待办事项列表。
    /// - Parameters:
    ///   - segments: 原始片段列表。
    ///   - progress: 进度事件 Continuation。
    /// - Returns: 待办事项提取结果。
    public func extractActionItems(
        segments: [Segment],
        progress: AsyncStream<PostProcessingProgress>.Continuation? = nil
    ) async throws -> ActionItemResult {
        try checkEnabled()

        let finals = segments
            .filter { $0.isFinal }
            .sorted { $0.start < $1.start }

        guard !finals.isEmpty else {
            progress?.yield(PostProcessingProgress(currentStep: 1, totalSteps: 1, stage: .completed, message: "转写内容为空"))
            progress?.finish()
            return ActionItemResult(items: [], promptVersion: Prompts.actionItemsVersion)
        }

        let chunks = TranscriptChunker.chunk(segments: finals, configuration: chunkingConfiguration)
        let totalSteps = max(1, chunks.count)
        var allDTOs: [Prompts.ActionItemDTO] = []

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()

            let step = index + 1
            progress?.yield(PostProcessingProgress(
                currentStep: step,
                totalSteps: totalSteps,
                stage: .extractingActionItems,
                message: "正在从第 \(step)/\(totalSteps) 块中提取待办事项"
            ))

            let messages = Prompts.makeActionItemsPrompt(transcriptText: chunk.formattedText)
            let dtos = try await executeWithJSONRetry(messages: messages, responseType: [Prompts.ActionItemDTO].self)
            allDTOs.append(contentsOf: dtos)
        }

        // 将提取的 DTO 转换为 ActionItem，并匹配对应片段的 start 时间与 ID
        var items: [ActionItem] = []
        for dto in allDTOs {
            let matchedSegment = findClosestSegment(to: dto.timestamp, in: finals)
            let item = ActionItem(
                content: dto.content,
                assignee: dto.assignee,
                dueDate: dto.dueDate,
                timestamp: matchedSegment?.start ?? dto.timestamp,
                sourceSegmentId: matchedSegment?.id
            )
            items.append(item)
        }

        progress?.yield(PostProcessingProgress(
            currentStep: totalSteps,
            totalSteps: totalSteps,
            stage: .completed,
            message: "待办事项提取完成"
        ))
        progress?.finish()

        return ActionItemResult(items: items, promptVersion: Prompts.actionItemsVersion)
    }

    /// 带有 AsyncStream 进度监听的待办事项提取封装。
    public func extractActionItemsWithProgress(
        segments: [Segment]
    ) -> (task: Task<ActionItemResult, Error>, progress: AsyncStream<PostProcessingProgress>) {
        var continuation: AsyncStream<PostProcessingProgress>.Continuation?
        let stream = AsyncStream<PostProcessingProgress> { cont in
            continuation = cont
        }

        let task = Task {
            do {
                let result = try await self.extractActionItems(segments: segments, progress: continuation)
                continuation?.finish()
                return result
            } catch {
                continuation?.finish()
                throw error
            }
        }

        return (task, stream)
    }

    // MARK: - 3. 逐片段翻译 (Translate)

    /// 逐片段翻译，保证翻译结果与原片段 ID 一一对应，并分批请求；遇缺失自动重试或标记降级。
    /// - Parameters:
    ///   - segments: 原始片段列表。
    ///   - targetLanguage: 目标语言代码或名称（如 "en"、"ja"、"英语"）。
    ///   - batchSize: 每批片段数量（默认 15）。
    ///   - progress: 进度事件 Continuation。
    /// - Returns: 翻译结果。
    public func translate(
        segments: [Segment],
        to targetLanguage: String = "en",
        batchSize: Int = 15,
        progress: AsyncStream<PostProcessingProgress>.Continuation? = nil
    ) async throws -> TranslationResult {
        try checkEnabled()

        let finals = segments
            .filter { $0.isFinal }
            .sorted { $0.start < $1.start }

        guard !finals.isEmpty else {
            progress?.yield(PostProcessingProgress(currentStep: 1, totalSteps: 1, stage: .completed, message: "无有效转写内容"))
            progress?.finish()
            return TranslationResult(segments: [], targetLanguage: targetLanguage, promptVersion: Prompts.translateVersion)
        }

        let safeBatchSize = max(1, batchSize)
        var batches: [[Segment]] = []
        var curBatch: [Segment] = []
        for seg in finals {
            curBatch.append(seg)
            if curBatch.count >= safeBatchSize {
                batches.append(curBatch)
                curBatch = []
            }
        }
        if !curBatch.isEmpty {
            batches.append(curBatch)
        }

        let totalSteps = batches.count
        var translatedSegments: [TranslatedSegment] = []
        translatedSegments.reserveCapacity(finals.count)

        for (index, batch) in batches.enumerated() {
            try Task.checkCancellation()

            let step = index + 1
            progress?.yield(PostProcessingProgress(
                currentStep: step,
                totalSteps: totalSteps,
                stage: .translating,
                message: "正在翻译第 \(step)/\(totalSteps) 批片段"
            ))

            let batchResult = try await translateBatch(batch: batch, targetLanguage: targetLanguage)
            translatedSegments.append(contentsOf: batchResult)
        }

        progress?.yield(PostProcessingProgress(
            currentStep: totalSteps,
            totalSteps: totalSteps,
            stage: .completed,
            message: "翻译完成"
        ))
        progress?.finish()

        return TranslationResult(
            segments: translatedSegments,
            targetLanguage: targetLanguage,
            promptVersion: Prompts.translateVersion
        )
    }

    /// 翻译单批片段，并在有片段缺失时自动重试或标记。
    private func translateBatch(
        batch: [Segment],
        targetLanguage: String
    ) async throws -> [TranslatedSegment] {
        let messages = Prompts.makeTranslatePrompt(segments: batch, targetLanguage: targetLanguage)
        let dtos = try await executeWithJSONRetry(messages: messages, responseType: [Prompts.TranslationItemDTO].self)

        var map: [UUID: String] = [:]
        for dto in dtos {
            if let uuid = UUID(uuidString: dto.id) {
                map[uuid] = dto.translatedText
            }
        }

        // 检查是否有缺失片段
        let missing = batch.filter { map[$0.id] == nil }
        if !missing.isEmpty {
            logger.warning("翻译批次出现 \(missing.count) 条片段缺失，发起单次局部重试")
            let retryMessages = Prompts.makeTranslatePrompt(segments: missing, targetLanguage: targetLanguage)
            if let retryDTOs = try? await executeWithJSONRetry(messages: retryMessages, responseType: [Prompts.TranslationItemDTO].self) {
                for dto in retryDTOs {
                    if let uuid = UUID(uuidString: dto.id) {
                        map[uuid] = dto.translatedText
                    }
                }
            }
        }

        // 组装最终结果，若重试后依然缺失，标记 isFallback 为 true 并降级保留原文
        var result: [TranslatedSegment] = []
        for seg in batch {
            if let translated = map[seg.id], !translated.isEmpty {
                result.append(TranslatedSegment(
                    id: seg.id,
                    speaker: seg.speaker,
                    start: seg.start,
                    end: seg.end,
                    sourceText: seg.text,
                    translatedText: translated,
                    isFallback: false
                ))
            } else {
                result.append(TranslatedSegment(
                    id: seg.id,
                    speaker: seg.speaker,
                    start: seg.start,
                    end: seg.end,
                    sourceText: seg.text,
                    translatedText: seg.text,
                    isFallback: true
                ))
            }
        }

        return result
    }

    /// 带有 AsyncStream 进度监听的翻译封装。
    public func translateWithProgress(
        segments: [Segment],
        to targetLanguage: String = "en",
        batchSize: Int = 15
    ) -> (task: Task<TranslationResult, Error>, progress: AsyncStream<PostProcessingProgress>) {
        var continuation: AsyncStream<PostProcessingProgress>.Continuation?
        let stream = AsyncStream<PostProcessingProgress> { cont in
            continuation = cont
        }

        let task = Task {
            do {
                let result = try await self.translate(
                    segments: segments,
                    to: targetLanguage,
                    batchSize: batchSize,
                    progress: continuation
                )
                continuation?.finish()
                return result
            } catch {
                continuation?.finish()
                throw error
            }
        }

        return (task, stream)
    }

    // MARK: - 容错调用与 JSON 重试核心

    /// 执行 LLM 请求并在 JSON 解析失败时自动重试一次。
    private func executeWithJSONRetry<T: Decodable>(
        messages: [LLMMessage],
        responseType: T.Type
    ) async throws -> T {
        try Task.checkCancellation()

        // 首次尝试
        let firstResponse = try await client.complete(messages: messages)
        do {
            return try RobustJSONParser.parse(T.self, from: firstResponse)
        } catch let firstError {
            logger.warning("首次 JSON 解析失败，错误：\(firstError.localizedDescription, privacy: .public)，附带错误信息进行单次重试")

            try Task.checkCancellation()

            // 附带错误提示重试一次
            let retryMessages = Prompts.makeJSONRetryMessages(
                originalMessages: messages,
                failedResponse: firstResponse,
                errorMessage: firstError.localizedDescription
            )

            let retryResponse = try await client.complete(messages: retryMessages)
            do {
                return try RobustJSONParser.parse(T.self, from: retryResponse)
            } catch let secondError {
                logger.error("重试后 JSON 仍无法解析，中止并返回明确错误：\(secondError.localizedDescription, privacy: .public)")
                throw LLMError.invalidResponse("JSON parse failed after retry: \(secondError.localizedDescription)")
            }
        }
    }

    // MARK: - 辅助计算

    /// 根据时间戳从片段列表中匹配最接近的一个 Segment。
    private func findClosestSegment(to timestamp: TimeInterval, in segments: [Segment]) -> Segment? {
        guard !segments.isEmpty else { return nil }
        var closest = segments[0]
        var minDiff = abs(segments[0].start - timestamp)

        for seg in segments.dropFirst() {
            let diff = abs(seg.start - timestamp)
            if diff < minDiff {
                minDiff = diff
                closest = seg
            }
        }
        return closest
    }
}
