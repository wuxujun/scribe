import Foundation
import os
import ScribeCore

/// 文本清理处理器（负责 final 片段的口癖清理与标点规范化）。
///
/// 核心规范与约束：
/// 1. 默认关闭：`configuration.isEnabled == false` 时直接拒绝执行；
/// 2. 模式灵活：支持本地规则 (`.ruleBased`) 与大语言模型 (`.llm`) 两种模式；
/// 3. 回退保护：当清理后文本差异过大、数字发生变化、英文词发生变化或长度异常时，自动回退原文；
/// 4. 保留原文：输出结果包含 `originalText` 与 `cleanedText`，严禁修改 `Segment` 本身；
/// 5. 隐私安全：大模型提示词只发送 ID 与纯文本；`os.Logger` 严禁记录转写文本正文；
/// 6. 批量处理与取消：全程支持分批处理与 `Task.checkCancellation()`。
public final class TranscriptCleaner: Sendable {
    /// 可选的 LLM 客户端（.llm 模式下必须注入）。
    public let client: LLMClient?
    /// 清理配置项。
    public let configuration: CleaningConfiguration

    private let logger = Logger(subsystem: "com.scribe.ScribeAI", category: "TranscriptCleaner")

    /// 初始化文本清理处理器。
    /// - Parameters:
    ///   - client: 可选的 LLM 客户端。
    ///   - configuration: 清理配置项（默认关闭）。
    public init(
        client: LLMClient? = nil,
        configuration: CleaningConfiguration = CleaningConfiguration()
    ) {
        self.client = client
        self.configuration = configuration
    }

    // MARK: - 状态与隐私检查

    private func checkEnabled() throws {
        guard configuration.isEnabled else {
            throw CleaningError.disabled
        }
        if configuration.mode == .llm {
            guard let client = client else {
                throw CleaningError.missingClient
            }
            if let openAIClient = client as? OpenAICompatibleClient, !openAIClient.configuration.isEnabled {
                throw CleaningError.disabled
            }
        }
    }

    // MARK: - 批量清理核心方法

    /// 清理转写片段列表。
    /// - Parameters:
    ///   - segments: 原始片段列表（仅处理 isFinal == true 的片段）。
    ///   - progress: 进度事件 Continuation。
    /// - Returns: 文本清理结果集合。
    public func clean(
        segments: [Segment],
        progress: AsyncStream<CleaningProgress>.Continuation? = nil
    ) async throws -> TranscriptCleaningResult {
        try checkEnabled()

        let finals = segments
            .filter { $0.isFinal }
            .sorted { $0.start < $1.start }

        guard !finals.isEmpty else {
            progress?.yield(CleaningProgress(
                currentStep: 1,
                totalSteps: 1,
                stage: .completed,
                message: "无有效 final 转写片段"
            ))
            progress?.finish()
            return TranscriptCleaningResult(
                segments: [],
                mode: configuration.mode,
                totalCount: 0,
                cleanedCount: 0,
                fallbackCount: 0,
                promptVersion: configuration.mode == .llm ? Prompts.cleanTranscriptVersion : nil
            )
        }

        logger.info("Starting transcript cleaning for \(finals.count) segments in mode: \(self.configuration.mode.rawValue)")

        var cleanedSegments: [CleanedSegment] = []
        cleanedSegments.reserveCapacity(finals.count)

        switch configuration.mode {
        case .ruleBased:
            let total = finals.count
            for (index, seg) in finals.enumerated() {
                try Task.checkCancellation()

                let step = index + 1
                progress?.yield(CleaningProgress(
                    currentStep: step,
                    totalSteps: total,
                    stage: .cleaning,
                    message: "正在进行本地规则清理 (\(step)/\(total))"
                ))

                let cleanedText = LocalDisfluencyCleaner.clean(seg.text)
                let evaluation = CleaningSafetyGuard.evaluate(
                    originalText: seg.text,
                    cleanedText: cleanedText,
                    configuration: configuration
                )

                cleanedSegments.append(CleanedSegment(
                    id: seg.id,
                    speaker: seg.speaker,
                    start: seg.start,
                    end: seg.end,
                    originalText: seg.text,
                    cleanedText: evaluation.text,
                    isFallback: evaluation.isFallback,
                    fallbackReason: evaluation.reason
                ))
            }

        case .llm:
            let safeBatchSize = max(1, configuration.batchSize)
            var batches: [[Segment]] = []
            var currentBatch: [Segment] = []
            for seg in finals {
                currentBatch.append(seg)
                if currentBatch.count >= safeBatchSize {
                    batches.append(currentBatch)
                    currentBatch = []
                }
            }
            if !currentBatch.isEmpty {
                batches.append(currentBatch)
            }

            let totalSteps = batches.count
            for (index, batch) in batches.enumerated() {
                try Task.checkCancellation()

                let step = index + 1
                progress?.yield(CleaningProgress(
                    currentStep: step,
                    totalSteps: totalSteps,
                    stage: .cleaning,
                    message: "正在调用大模型批量清理第 \(step)/\(totalSteps) 批"
                ))

                let batchResult = try await cleanLLMBatch(batch: batch)
                cleanedSegments.append(contentsOf: batchResult)
            }
        }

        progress?.yield(CleaningProgress(
            currentStep: 1,
            totalSteps: 1,
            stage: .completed,
            message: "文本清理完成"
        ))
        progress?.finish()

        let fallbackCount = cleanedSegments.filter { $0.isFallback }.count
        let cleanedCount = cleanedSegments.count - fallbackCount
        logger.info("Cleaning completed. Total: \(cleanedSegments.count), Cleaned: \(cleanedCount), Fallbacks: \(fallbackCount)")

        return TranscriptCleaningResult(
            segments: cleanedSegments,
            mode: configuration.mode,
            totalCount: cleanedSegments.count,
            cleanedCount: cleanedCount,
            fallbackCount: fallbackCount,
            promptVersion: configuration.mode == .llm ? Prompts.cleanTranscriptVersion : nil
        )
    }

    /// 单个片段清理便捷方法。
    public func clean(segment: Segment) async throws -> CleanedSegment {
        let result = try await clean(segments: [segment])
        guard let first = result.segments.first else {
            return CleanedSegment(
                id: segment.id,
                speaker: segment.speaker,
                start: segment.start,
                end: segment.end,
                originalText: segment.text,
                cleanedText: segment.text,
                isFallback: false,
                fallbackReason: nil
            )
        }
        return first
    }

    /// 带有 AsyncStream 进度监听的清理任务封装。
    public func cleanWithProgress(
        segments: [Segment]
    ) -> (task: Task<TranscriptCleaningResult, Error>, progress: AsyncStream<CleaningProgress>) {
        var continuation: AsyncStream<CleaningProgress>.Continuation?
        let stream = AsyncStream<CleaningProgress> { cont in
            continuation = cont
        }

        let task = Task {
            do {
                let result = try await self.clean(segments: segments, progress: continuation)
                continuation?.finish()
                return result
            } catch {
                continuation?.finish()
                throw error
            }
        }

        return (task, stream)
    }

    // MARK: - LLM 批处理与重试

    private func cleanLLMBatch(batch: [Segment]) async throws -> [CleanedSegment] {
        try Task.checkCancellation()

        let messages = Prompts.makeCleanTranscriptPrompt(segments: batch)

        do {
            let dtos = try await executeWithJSONRetry(messages: messages, responseType: [Prompts.CleaningItemDTO].self)

            var map: [UUID: String] = [:]
            for dto in dtos {
                if let uuid = UUID(uuidString: dto.id) {
                    map[uuid] = dto.cleanedText
                }
            }

            var result: [CleanedSegment] = []
            for seg in batch {
                if let cleanedText = map[seg.id] {
                    let evaluation = CleaningSafetyGuard.evaluate(
                        originalText: seg.text,
                        cleanedText: cleanedText,
                        configuration: configuration
                    )
                    result.append(CleanedSegment(
                        id: seg.id,
                        speaker: seg.speaker,
                        start: seg.start,
                        end: seg.end,
                        originalText: seg.text,
                        cleanedText: evaluation.text,
                        isFallback: evaluation.isFallback,
                        fallbackReason: evaluation.reason
                    ))
                } else {
                    // 模型返回中缺失该片段 ID，标记回退
                    result.append(CleanedSegment(
                        id: seg.id,
                        speaker: seg.speaker,
                        start: seg.start,
                        end: seg.end,
                        originalText: seg.text,
                        cleanedText: seg.text,
                        isFallback: true,
                        fallbackReason: .missingInResponse
                    ))
                }
            }
            return result
        } catch let error as JSONParserError {
            logger.warning("JSON parsing failed for batch: \(error.localizedDescription)")
            return batch.map { seg in
                CleanedSegment(
                    id: seg.id,
                    speaker: seg.speaker,
                    start: seg.start,
                    end: seg.end,
                    originalText: seg.text,
                    cleanedText: seg.text,
                    isFallback: true,
                    fallbackReason: .parsingError
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning("LLM request failed for batch: \(error.localizedDescription)")
            return batch.map { seg in
                CleanedSegment(
                    id: seg.id,
                    speaker: seg.speaker,
                    start: seg.start,
                    end: seg.end,
                    originalText: seg.text,
                    cleanedText: seg.text,
                    isFallback: true,
                    fallbackReason: .llmError
                )
            }
        }
    }

    private func executeWithJSONRetry<T: Decodable>(
        messages: [LLMMessage],
        responseType: T.Type
    ) async throws -> T {
        guard let client = client else {
            throw CleaningError.missingClient
        }

        let firstRaw = try await client.complete(messages: messages)
        do {
            return try RobustJSONParser.parse(T.self, from: firstRaw)
        } catch let firstError {
            logger.warning("初次 JSON 解析失败，发起携带错误提示的单次重试")
            let retryMessages = Prompts.makeJSONRetryMessages(
                originalMessages: messages,
                failedResponse: firstRaw,
                errorMessage: firstError.localizedDescription
            )
            let secondRaw = try await client.complete(messages: retryMessages)
            return try RobustJSONParser.parse(T.self, from: secondRaw)
        }
    }
}
