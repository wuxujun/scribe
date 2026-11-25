import XCTest
import ScribeCore
@testable import ScribeAI

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

final class MeetingPostProcessorTests: XCTestCase {
    // MARK: - 1. 禁用检查与隐私

    func testDisabledByDefaultThrows() async {
        let mockClient = MockLLMClient()
        let config = LLMConfiguration(isEnabled: false)
        let processor = MeetingPostProcessor(client: mockClient, configuration: config)

        let seg = Segment(speaker: .remote, start: 0, end: 5, text: "测试", isFinal: true)

        do {
            _ = try await processor.summarize(segments: [seg])
            XCTFail("Expected LLMError.disabled")
        } catch let err as LLMError {
            XCTAssertEqual(err, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await processor.extractActionItems(segments: [seg])
            XCTFail("Expected LLMError.disabled")
        } catch let err as LLMError {
            XCTAssertEqual(err, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await processor.translate(segments: [seg])
            XCTFail("Expected LLMError.disabled")
        } catch let err as LLMError {
            XCTAssertEqual(err, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - 2. 2小时会议（1.5万条片段）分块与 Map-Reduce 汇总

    func testTwoHourMeetingMapReduceSummarize() async throws {
        // 构造 2 小时跨度（0..7200秒）的 15,000 条片段
        let segmentCount = 15_000
        var segments: [Segment] = []
        segments.reserveCapacity(segmentCount)

        for i in 0..<segmentCount {
            let start = Double(i) * (7200.0 / Double(segmentCount))
            let end = start + 0.4
            segments.append(Segment(
                speaker: i % 2 == 0 ? .remote : .me,
                start: start,
                end: end,
                text: "讨论第\(i)条事项",
                isFinal: true
            ))
        }

        // 验证分块逻辑：配置 maxTokenBudget 为 1500 tokens
        let chunkConfig = ChunkingConfiguration(maxTokenBudget: 1500, overlapTokenBudget: 100)
        let chunks = TranscriptChunker.chunk(segments: segments, configuration: chunkConfig)

        XCTAssertGreaterThan(chunks.count, 5, "1.5万条片段应切分为多个切片")
        XCTAssertEqual(chunks.first?.startTime, segments.first?.start)
        XCTAssertEqual(chunks.last?.endTime, segments.last?.end)

        // 验证所有切片边界合法且按时间递增
        for i in 0..<(chunks.count - 1) {
            XCTAssertLessThanOrEqual(chunks[i].startTime, chunks[i + 1].startTime)
            XCTAssertFalse(chunks[i].segments.isEmpty)
        }

        // 配置 MockLLMClient 响应 Map 与 Reduce 请求
        let mockClient = MockLLMClient()
        mockClient.completeHandler = { messages in
            let systemMessage = messages.first { $0.role == .system }?.content ?? ""
            if systemMessage.contains("片段") {
                // Map 阶段：返回切片要点
                return """
                {
                    "keyPoints": ["讨论了系统架构设计", "确定了技术路线"],
                    "summary": "本分段主要确定了基础框架"
                }
                """
            } else {
                // Reduce 阶段：返回最终汇总
                return """
                {
                    "title": "Scribe 架构设计评审会",
                    "keyPoints": ["确定分包规范与依赖图", "通过音频采集与后处理接口设计"],
                    "conclusion": "全体成员一致同意推进 M1 阶段实施。"
                }
                """
            }
        }

        let processor = MeetingPostProcessor(
            client: mockClient,
            configuration: LLMConfiguration(isEnabled: true),
            chunkingConfiguration: chunkConfig
        )

        let session = SessionRecord(
            title: "架构评审会",
            startedAt: Date(),
            engine: .whisper
        )

        let summary = try await processor.summarize(segments: segments, session: session)

        XCTAssertEqual(summary.title, "Scribe 架构设计评审会")
        XCTAssertEqual(summary.keyPoints.count, 2)
        XCTAssertEqual(summary.conclusion, "全体成员一致同意推进 M1 阶段实施。")
        XCTAssertEqual(summary.promptVersion, Prompts.summaryFinalVersion)

        let markdown = summary.toMarkdown()
        XCTAssertTrue(markdown.contains("# Scribe 架构设计评审会"))
        XCTAssertTrue(markdown.contains("## 核心要点"))
        XCTAssertTrue(markdown.contains("- 确定分包规范与依赖图"))
        XCTAssertTrue(markdown.contains("## 会议结论"))
    }

    // MARK: - 3. 待办事项提取与时间戳溯源

    func testActionItemsTimestampAndIDMatching() async throws {
        let seg1 = Segment(speaker: .remote, start: 120.0, end: 125.0, text: "小李负责在周三前完成接口文档", isFinal: true)
        let seg2 = Segment(speaker: .me, start: 300.0, end: 305.0, text: "好的，收到", isFinal: true)
        let seg3 = Segment(speaker: .remote, start: 600.0, end: 608.0, text: "小王请于周五下班前提交打包脚本", isFinal: true)

        let mockClient = MockLLMClient()
        mockClient.completeHandler = { _ in
            return """
            [
                {
                    "content": "完成接口文档",
                    "assignee": "小李",
                    "dueDate": "周三前",
                    "timestamp": 120.0
                },
                {
                    "content": "提交打包脚本",
                    "assignee": "小王",
                    "dueDate": "周五下班前",
                    "timestamp": 600.0
                }
            ]
            """
        }

        let processor = MeetingPostProcessor(
            client: mockClient,
            configuration: LLMConfiguration(isEnabled: true)
        )

        let result = try await processor.extractActionItems(segments: [seg1, seg2, seg3])

        XCTAssertEqual(result.items.count, 2)
        XCTAssertEqual(result.promptVersion, Prompts.actionItemsVersion)

        let item1 = result.items[0]
        XCTAssertEqual(item1.content, "完成接口文档")
        XCTAssertEqual(item1.assignee, "小李")
        XCTAssertEqual(item1.dueDate, "周三前")
        XCTAssertEqual(item1.timestamp, 120.0)
        XCTAssertEqual(item1.sourceSegmentId, seg1.id, "来源时间戳应精准对应到 seg1 的 ID")

        let item2 = result.items[1]
        XCTAssertEqual(item2.content, "提交打包脚本")
        XCTAssertEqual(item2.assignee, "小王")
        XCTAssertEqual(item2.timestamp, 600.0)
        XCTAssertEqual(item2.sourceSegmentId, seg3.id, "来源时间戳应精准对应到 seg3 的 ID")
    }

    // MARK: - 4. 逐片段翻译与缺失重试

    func testTranslatePreservesIDsAndOrder() async throws {
        let seg1 = Segment(speaker: .remote, start: 10, end: 12, text: "早上好", isFinal: true)
        let seg2 = Segment(speaker: .me, start: 13, end: 15, text: "早上好，请问有什么事吗？", isFinal: true)

        let mockClient = MockLLMClient()
        mockClient.completeHandler = { _ in
            return """
            [
                {"id": "\(seg1.id.uuidString)", "translatedText": "Good morning"},
                {"id": "\(seg2.id.uuidString)", "translatedText": "Good morning, how can I help you?"}
            ]
            """
        }

        let processor = MeetingPostProcessor(
            client: mockClient,
            configuration: LLMConfiguration(isEnabled: true)
        )

        let result = try await processor.translate(segments: [seg1, seg2], to: "en")

        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.segments[0].id, seg1.id)
        XCTAssertEqual(result.segments[0].translatedText, "Good morning")
        XCTAssertFalse(result.segments[0].isFallback)

        XCTAssertEqual(result.segments[1].id, seg2.id)
        XCTAssertEqual(result.segments[1].translatedText, "Good morning, how can I help you?")
        XCTAssertFalse(result.segments[1].isFallback)
    }

    func testTranslateMissingSegmentRetrySuccess() async throws {
        let seg1 = Segment(speaker: .remote, start: 10, end: 12, text: "你好", isFinal: true)
        let seg2 = Segment(speaker: .me, start: 13, end: 15, text: "再见", isFinal: true)

        let mockClient = MockLLMClient()
        let counter = AtomicCounter()

        mockClient.completeHandler = { _ in
            let call = counter.increment()
            if call == 1 {
                // 首次故意遗漏 seg2
                return """
                [
                    {"id": "\(seg1.id.uuidString)", "translatedText": "Hello"}
                ]
                """
            } else {
                // 重试中补齐 seg2
                return """
                [
                    {"id": "\(seg2.id.uuidString)", "translatedText": "Goodbye"}
                ]
                """
            }
        }

        let processor = MeetingPostProcessor(
            client: mockClient,
            configuration: LLMConfiguration(isEnabled: true)
        )

        let result = try await processor.translate(segments: [seg1, seg2], to: "en")

        XCTAssertEqual(counter.count, 2, "缺失片段后应自动发起一次重试")
        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.segments[0].id, seg1.id)
        XCTAssertEqual(result.segments[0].translatedText, "Hello")
        XCTAssertFalse(result.segments[0].isFallback)

        XCTAssertEqual(result.segments[1].id, seg2.id)
        XCTAssertEqual(result.segments[1].translatedText, "Goodbye")
        XCTAssertFalse(result.segments[1].isFallback)
    }

    func testTranslateMissingSegmentRetryFailsFallback() async throws {
        let seg1 = Segment(speaker: .remote, start: 10, end: 12, text: "你好", isFinal: true)
        let seg2 = Segment(speaker: .me, start: 13, end: 15, text: "难以翻译的专业词汇", isFinal: true)

        let mockClient = MockLLMClient()
        // 无论是首次还是重试，都始终不返回 seg2
        mockClient.completeHandler = { _ in
            return """
            [
                {"id": "\(seg1.id.uuidString)", "translatedText": "Hello"}
            ]
            """
        }

        let processor = MeetingPostProcessor(
            client: mockClient,
            configuration: LLMConfiguration(isEnabled: true)
        )

        let result = try await processor.translate(segments: [seg1, seg2], to: "en")

        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.segments[0].id, seg1.id)
        XCTAssertFalse(result.segments[0].isFallback)

        // seg2 降级并保留原文
        XCTAssertEqual(result.segments[1].id, seg2.id)
        XCTAssertTrue(result.segments[1].isFallback)
        XCTAssertEqual(result.segments[1].translatedText, "难以翻译的专业词汇")
    }

    // MARK: - 5. JSON 容错与单次重试

    func testJSONRetryOnInvalidFirstResponse() async throws {
        let seg = Segment(speaker: .remote, start: 0, end: 5, text: "单句会议纪要", isFinal: true)

        let mockClient = MockLLMClient()
        let counter = AtomicCounter()

        mockClient.completeHandler = { messages in
            let call = counter.increment()
            if call == 1 {
                // 首次返回损坏的非标准格式
                return "抱歉，我不能按要求直接给出结果，以下是分析文本..."
            } else {
                // 收到带错误原因的重试消息后，返回正确 JSON
                let userMsg = messages.last?.content ?? ""
                XCTAssertTrue(userMsg.contains("解析错误原因"), "重试提示中必须包含解析错误说明")
                return """
                ```json
                {
                    "title": "纠错后的会议摘要",
                    "keyPoints": ["要点1"],
                    "conclusion": "顺利完成"
                }
                ```
                """
            }
        }

        let processor = MeetingPostProcessor(
            client: mockClient,
            configuration: LLMConfiguration(isEnabled: true)
        )

        let summary = try await processor.summarize(segments: [seg])

        XCTAssertEqual(counter.count, 2)
        XCTAssertEqual(summary.title, "纠错后的会议摘要")
    }

    func testJSONRetryFailsBothAttemptsThrowsError() async {
        let seg = Segment(speaker: .remote, start: 0, end: 5, text: "测试", isFinal: true)

        let mockClient = MockLLMClient()
        mockClient.completeHandler = { _ in
            return "始终无法解析为 JSON 的乱码文本"
        }

        let processor = MeetingPostProcessor(
            client: mockClient,
            configuration: LLMConfiguration(isEnabled: true)
        )

        do {
            _ = try await processor.summarize(segments: [seg])
            XCTFail("Expected LLMError.invalidResponse")
        } catch let err as LLMError {
            guard case .invalidResponse = err else {
                XCTFail("Expected .invalidResponse, got \(err)")
                return
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(mockClient.recordedCompleteCalls.count, 2, "解析失败应重试恰好一次")
    }

    // MARK: - 6. 取消中途停止与进度有序

    func testProgressEventsAreOrdered() async throws {
        var segments: [Segment] = []
        for i in 0..<6 {
            segments.append(Segment(
                speaker: .me,
                start: Double(i * 10),
                end: Double(i * 10 + 5),
                text: "讨论第 \(i) 部分详细内容",
                isFinal: true
            ))
        }

        let mockClient = MockLLMClient()
        mockClient.completeHandler = { messages in
            let sys = messages.first { $0.role == .system }?.content ?? ""
            if sys.contains("片段") {
                return """
                {"keyPoints": ["片段要点"], "summary": "片段概要"}
                """
            } else {
                return """
                {"title": "总标题", "keyPoints": ["要点"], "conclusion": "结论"}
                """
            }
        }

        let chunkConfig = ChunkingConfiguration(maxTokenBudget: 60, overlapTokenBudget: 0)
        let processor = MeetingPostProcessor(
            client: mockClient,
            configuration: LLMConfiguration(isEnabled: true),
            chunkingConfiguration: chunkConfig
        )

        let (task, progressStream) = processor.summarizeWithProgress(segments: segments)

        var receivedProgress: [PostProcessingProgress] = []
        for await progress in progressStream {
            receivedProgress.append(progress)
        }

        _ = try await task.value

        XCTAssertFalse(receivedProgress.isEmpty)
        // 验证进度单调递增
        for i in 0..<(receivedProgress.count - 1) {
            XCTAssertLessThanOrEqual(receivedProgress[i].currentStep, receivedProgress[i + 1].currentStep)
            XCTAssertEqual(receivedProgress[i].totalSteps, receivedProgress[i + 1].totalSteps)
        }

        // 最终步骤为 completed
        XCTAssertEqual(receivedProgress.last?.stage, .completed)
    }

    func testCancellationStopsEarly() async throws {
        var segments: [Segment] = []
        for i in 0..<10 {
            segments.append(Segment(
                speaker: .me,
                start: Double(i * 10),
                end: Double(i * 10 + 5),
                text: "长文本片段用于测试取消响应 \(i)",
                isFinal: true
            ))
        }

        let mockClient = MockLLMClient()
        mockClient.completeHandler = { _ in
            try await Task.sleep(nanoseconds: 50_000_000) // 50ms 模拟网络
            return """
            {"keyPoints": ["要点"], "summary": "概要"}
            """
        }

        let chunkConfig = ChunkingConfiguration(maxTokenBudget: 50, overlapTokenBudget: 0)
        let processor = MeetingPostProcessor(
            client: mockClient,
            configuration: LLMConfiguration(isEnabled: true),
            chunkingConfiguration: chunkConfig
        )

        let (task, _) = processor.summarizeWithProgress(segments: segments)

        // 等待第一个切片执行时取消
        try await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Task should be cancelled")
        } catch is CancellationError {
            // 预期捕获 CancellationError
        } catch let err as LLMError where err == .cancelled {
            // 预期捕获 LLMError.cancelled
        } catch {
            // Swift Concurrency 在 Task 取消时可能返回 CancellationError
            XCTAssertTrue(error is CancellationError)
        }
    }
}
