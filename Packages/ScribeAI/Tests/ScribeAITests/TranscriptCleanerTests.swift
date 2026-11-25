import XCTest
import ScribeCore
@testable import ScribeAI

private final class TestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

final class TranscriptCleanerTests: XCTestCase {
    // MARK: - 1. 默认关闭测试

    func testDisabledByDefaultThrows() async {
        let cleaner = TranscriptCleaner() // 默认 isEnabled == false
        let seg = Segment(speaker: .me, start: 0, end: 1, text: "嗯，今天开会", isFinal: true)

        do {
            _ = try await cleaner.clean(segments: [seg])
            XCTFail("Should throw CleaningError.disabled")
        } catch let error as CleaningError {
            XCTAssertEqual(error, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - 2. 本地规则模式测试

    func testRuleBasedModeCleansFillersAndPunctuation() async throws {
        let config = CleaningConfiguration(isEnabled: true, mode: .ruleBased)
        let cleaner = TranscriptCleaner(configuration: config)

        let seg1 = Segment(speaker: .me, start: 0, end: 2, text: "嗯，今天我们开会同步一下进度", isFinal: true)
        let seg2 = Segment(speaker: .remote, start: 2, end: 4, text: "对对对，就是这个意思", isFinal: true)

        let result = try await cleaner.clean(segments: [seg1, seg2])

        XCTAssertEqual(result.mode, .ruleBased)
        XCTAssertEqual(result.totalCount, 2)
        XCTAssertEqual(result.fallbackCount, 0)
        XCTAssertEqual(result.cleanedCount, 2)

        XCTAssertEqual(result.segments[0].originalText, "嗯，今天我们开会同步一下进度")
        XCTAssertEqual(result.segments[0].cleanedText, "今天我们开会同步一下进度。")
        XCTAssertFalse(result.segments[0].isFallback)

        XCTAssertEqual(result.segments[1].originalText, "对对对，就是这个意思")
        XCTAssertEqual(result.segments[1].cleanedText, "对，就是这个意思。")
        XCTAssertFalse(result.segments[1].isFallback)
    }

    func testRuleBasedFiltersNonFinalSegments() async throws {
        let config = CleaningConfiguration(isEnabled: true, mode: .ruleBased)
        let cleaner = TranscriptCleaner(configuration: config)

        let finalSeg = Segment(speaker: .me, start: 0, end: 1, text: "嗯，今天开会", isFinal: true)
        let nonFinalSeg = Segment(speaker: .me, start: 1, end: 2, text: "正在识别中", isFinal: false)

        let result = try await cleaner.clean(segments: [finalSeg, nonFinalSeg])

        XCTAssertEqual(result.totalCount, 1)
        XCTAssertEqual(result.segments.first?.id, finalSeg.id)
    }

    // MARK: - 3. 大模型模式测试 (LLM Mode)

    func testLLMModeSuccess() async throws {
        let segId = UUID()
        let mockResponse = """
        [
          {
            "id": "\(segId.uuidString)",
            "cleanedText": "今天我们同步一下研发进度。"
          }
        ]
        """
        let client = MockLLMClient(cannedCompletion: .success(mockResponse))
        let config = CleaningConfiguration(isEnabled: true, mode: .llm)
        let cleaner = TranscriptCleaner(client: client, configuration: config)

        let seg = Segment(id: segId, speaker: .me, start: 0, end: 2, text: "嗯，今天我们同步一下研发进度", isFinal: true)
        let result = try await cleaner.clean(segments: [seg])

        XCTAssertEqual(result.totalCount, 1)
        XCTAssertEqual(result.fallbackCount, 0)
        XCTAssertEqual(result.segments.first?.cleanedText, "今天我们同步一下研发进度。")
        XCTAssertEqual(result.segments.first?.originalText, "嗯，今天我们同步一下研发进度")
        XCTAssertFalse(result.segments.first?.isFallback ?? true)
    }

    func testLLMModeJSONRetrySuccess() async throws {
        let segId = UUID()
        let invalidJSON = "这是非 JSON 解释文字"
        let validJSON = """
        [
          {
            "id": "\(segId.uuidString)",
            "cleanedText": "我们讨论一下架构设计。"
          }
        ]
        """
        let client = MockLLMClient()
        let counter = TestCounter()
        client.completeHandler = { _ in
            if counter.increment() == 1 {
                return invalidJSON
            } else {
                return validJSON
            }
        }
        let config = CleaningConfiguration(isEnabled: true, mode: .llm)
        let cleaner = TranscriptCleaner(client: client, configuration: config)

        let seg = Segment(id: segId, speaker: .me, start: 0, end: 2, text: "呃，我们讨论一下架构设计", isFinal: true)
        let result = try await cleaner.clean(segments: [seg])

        XCTAssertEqual(result.totalCount, 1)
        XCTAssertEqual(result.fallbackCount, 0)
        XCTAssertEqual(result.segments.first?.cleanedText, "我们讨论一下架构设计。")
        XCTAssertFalse(result.segments.first?.isFallback ?? true)
    }

    func testLLMModeJSONRetryFailsBothAttemptsFallback() async throws {
        let segId = UUID()
        let client = MockLLMClient(cannedCompletion: .success("无效的非 JSON 回复"))
        let config = CleaningConfiguration(isEnabled: true, mode: .llm)
        let cleaner = TranscriptCleaner(client: client, configuration: config)

        let originalText = "那个，我们确认一下会议时间"
        let seg = Segment(id: segId, speaker: .me, start: 0, end: 2, text: originalText, isFinal: true)
        let result = try await cleaner.clean(segments: [seg])

        XCTAssertEqual(result.totalCount, 1)
        XCTAssertEqual(result.fallbackCount, 1)
        XCTAssertEqual(result.segments.first?.cleanedText, originalText)
        XCTAssertEqual(result.segments.first?.originalText, originalText)
        XCTAssertTrue(result.segments.first?.isFallback ?? false)
        XCTAssertEqual(result.segments.first?.fallbackReason, FallbackReason.parsingError)
    }

    func testLLMModeNetworkErrorFallback() async throws {
        let segId = UUID()
        let client = MockLLMClient(cannedCompletion: .failure(LLMError.network("Connection refused")))
        let config = CleaningConfiguration(isEnabled: true, mode: .llm)
        let cleaner = TranscriptCleaner(client: client, configuration: config)

        let originalText = "我们在排查线上偶现问题"
        let seg = Segment(id: segId, speaker: .me, start: 0, end: 2, text: originalText, isFinal: true)
        let result = try await cleaner.clean(segments: [seg])

        XCTAssertEqual(result.totalCount, 1)
        XCTAssertEqual(result.fallbackCount, 1)
        XCTAssertEqual(result.segments.first?.cleanedText, originalText)
        XCTAssertTrue(result.segments.first?.isFallback ?? false)
        XCTAssertEqual(result.segments.first?.fallbackReason, FallbackReason.llmError)
    }

    func testLLMModeMissingSegmentIdFallback() async throws {
        let seg1Id = UUID()
        let seg2Id = UUID()
        // 模型只返回了 seg1，遗漏了 seg2
        let mockResponse = """
        [
          {
            "id": "\(seg1Id.uuidString)",
            "cleanedText": "第一句我们要正常同步会议内容。"
          }
        ]
        """
        let client = MockLLMClient(cannedCompletion: .success(mockResponse))
        let config = CleaningConfiguration(isEnabled: true, mode: .llm)
        let cleaner = TranscriptCleaner(client: client, configuration: config)

        let seg1 = Segment(id: seg1Id, speaker: .me, start: 0, end: 1, text: "嗯，第一句我们要正常同步会议内容", isFinal: true)
        let seg2 = Segment(id: seg2Id, speaker: .remote, start: 1, end: 2, text: "第二句被遗漏了", isFinal: true)

        let result = try await cleaner.clean(segments: [seg1, seg2])

        XCTAssertEqual(result.totalCount, 2)
        XCTAssertEqual(result.cleanedCount, 1)
        XCTAssertEqual(result.fallbackCount, 1)

        XCTAssertFalse(result.segments[0].isFallback)
        XCTAssertEqual(result.segments[0].cleanedText, "第一句我们要正常同步会议内容。")

        XCTAssertTrue(result.segments[1].isFallback)
        XCTAssertEqual(result.segments[1].fallbackReason, FallbackReason.missingInResponse)
        XCTAssertEqual(result.segments[1].cleanedText, "第二句被遗漏了")
    }

    func testLLMModeSafetyViolationFallback() async throws {
        let segId = UUID()
        // 模型擅自篡改数字 100 -> 10
        let mockResponse = """
        [
          {
            "id": "\(segId.uuidString)",
            "cleanedText": "预算大约是10万元。"
          }
        ]
        """
        let client = MockLLMClient(cannedCompletion: .success(mockResponse))
        let config = CleaningConfiguration(isEnabled: true, mode: .llm)
        let cleaner = TranscriptCleaner(client: client, configuration: config)

        let originalText = "预算大约是100万元"
        let seg = Segment(id: segId, speaker: .me, start: 0, end: 2, text: originalText, isFinal: true)
        let result = try await cleaner.clean(segments: [seg])

        XCTAssertEqual(result.totalCount, 1)
        XCTAssertEqual(result.fallbackCount, 1)
        XCTAssertEqual(result.segments.first?.cleanedText, originalText)
        XCTAssertTrue(result.segments.first?.isFallback ?? false)
        XCTAssertEqual(result.segments.first?.fallbackReason, FallbackReason.numbersMismatch)
    }

    // MARK: - 4. 隐私保护测试（仅发送文字）

    func testPromptOnlySendsTextAndID() async throws {
        let seg = Segment(speaker: .me, start: 12.34, end: 56.78, text: "测试纯文本发送", isFinal: true)
        let messages = Prompts.makeCleanTranscriptPrompt(segments: [seg])

        guard let userMsg = messages.first(where: { $0.role == .user }) else {
            XCTFail("Missing user message")
            return
        }

        // 验证 Prompt 正文只包含 id 与 text，绝不包含时间戳、说话人与音频数据
        XCTAssertTrue(userMsg.content.contains("测试纯文本发送"))
        XCTAssertTrue(userMsg.content.contains(seg.id.uuidString))
        XCTAssertFalse(userMsg.content.contains("12.34"))
        XCTAssertFalse(userMsg.content.contains("56.78"))
        XCTAssertFalse(userMsg.content.contains("speaker"))
    }

    // MARK: - 5. 取消支持测试

    func testCancellationStopsEarly() async {
        let client = MockLLMClient()
        client.completeHandler = { _ in
            try await Task.sleep(nanoseconds: 500_000_000)
            return "[]"
        }
        let config = CleaningConfiguration(isEnabled: true, mode: .llm)
        let cleaner = TranscriptCleaner(client: client, configuration: config)

        let seg = Segment(speaker: .me, start: 0, end: 1, text: "测试取消任务", isFinal: true)

        let task = Task {
            try await cleaner.clean(segments: [seg])
        }

        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Task should throw CancellationError")
        } catch is CancellationError {
            // 预期通过
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    // MARK: - 6. 进度流与单个片段测试

    func testProgressReporting() async throws {
        let config = CleaningConfiguration(isEnabled: true, mode: .ruleBased)
        let cleaner = TranscriptCleaner(configuration: config)

        let segs = [
            Segment(speaker: .me, start: 0, end: 1, text: "第一句", isFinal: true),
            Segment(speaker: .remote, start: 1, end: 2, text: "第二句", isFinal: true)
        ]

        let (task, stream) = cleaner.cleanWithProgress(segments: segs)

        var stages: [CleaningProgressStage] = []
        for await event in stream {
            stages.append(event.stage)
        }

        let result = try await task.value
        XCTAssertEqual(result.totalCount, 2)
        XCTAssertTrue(stages.contains(.cleaning))
        XCTAssertTrue(stages.contains(.completed))
    }

    func testSingleSegmentCleaning() async throws {
        let config = CleaningConfiguration(isEnabled: true, mode: .ruleBased)
        let cleaner = TranscriptCleaner(configuration: config)

        let seg = Segment(speaker: .me, start: 0, end: 1, text: "嗯，好的", isFinal: true)
        let cleanedSeg = try await cleaner.clean(segment: seg)

        XCTAssertEqual(cleanedSeg.id, seg.id)
        XCTAssertEqual(cleanedSeg.originalText, "嗯，好的")
    }
}
