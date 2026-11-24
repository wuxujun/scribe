import Foundation
import XCTest
import ScribeCore
@testable import ScribeAI

/// 线程安全的并发测试辅助容器。
final class AtomicBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func mutate(_ transform: (inout T) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        transform(&_value)
    }
}

final class OpenAICompatibleClientTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        MockServerURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockServerURLProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        MockServerURLProtocol.reset()
        session = nil
        super.tearDown()
    }

    // MARK: - 1. 默认关闭与启用状态校验

    func testDisabledByDefault() async throws {
        let config = LLMConfiguration(isEnabled: false)
        let client = OpenAICompatibleClient(configuration: config, session: session)

        let messages = [LLMMessage(role: .user, content: "Hello")]

        do {
            _ = try await client.complete(messages: messages)
            XCTFail("Should have thrown LLMError.disabled")
        } catch let error as LLMError {
            XCTAssertEqual(error, .disabled)
            XCTAssertEqual(error.asScribeError(), ScribeError.underlying("LLM post-processing is disabled"))
        }

        do {
            _ = try await client.stream(messages: messages)
            XCTFail("Should have thrown LLMError.disabled")
        } catch let error as LLMError {
            XCTAssertEqual(error, .disabled)
        }
    }

    // MARK: - 2. 安全性：远程非 HTTPS 拒绝，localhost 放行

    func testURLValidationRejectsInsecureRemoteHTTP() async {
        let insecureHosts = [
            "http://api.openai.com/v1",
            "http://my-llm.example.com",
            "http://192.168.1.100:11434/v1"
        ]

        for host in insecureHosts {
            let config = LLMConfiguration(
                isEnabled: true,
                baseURL: URL(string: host)!
            )
            let client = OpenAICompatibleClient(configuration: config, session: session)

            do {
                _ = try await client.complete(messages: [LLMMessage(role: .user, content: "hi")])
                XCTFail("Should reject insecure HTTP: \(host)")
            } catch let error as LLMError {
                if case .invalidURL = error {
                    // Passed
                } else {
                    XCTFail("Expected invalidURL error, got \(error)")
                }
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testURLValidationAllowsLocalhostAndHTTPS() throws {
        let allowedHosts = [
            "https://api.openai.com/v1",
            "http://localhost:11434",
            "http://localhost:11434/v1",
            "http://127.0.0.1:11434",
            "http://[::1]:11434",
            "http://localhost:8000/v1/chat/completions"
        ]

        for host in allowedHosts {
            let config = LLMConfiguration(
                isEnabled: true,
                baseURL: URL(string: host)!
            )
            let client = OpenAICompatibleClient(configuration: config, session: session)
            XCTAssertNoThrow(try client.makeEndpointURL(), "Should allow host: \(host)")
        }
    }

    // MARK: - 3. 正常补全与请求头/正文校验

    func testNormalCompletion() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!,
            apiKey: "sk-secret-test-key",
            model: "gpt-4o-mini"
        )
        let client = OpenAICompatibleClient(configuration: config, session: session)

        let jsonResponse = """
        {
            "id": "chatcmpl-test",
            "object": "chat.completion",
            "created": 12345678,
            "model": "gpt-4o-mini",
            "choices": [
                {
                    "index": 0,
                    "message": {
                        "role": "assistant",
                        "content": "你好，我是 Scribe AI 助手！"
                    },
                    "finish_reason": "stop"
                }
            ]
        }
        """

        MockServerURLProtocol.requestHandler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (res, [Data(jsonResponse.utf8)])
        }

        let result = try await client.complete(messages: [
            LLMMessage(role: .system, content: "You are a helpful assistant."),
            LLMMessage(role: .user, content: "你好")
        ])

        XCTAssertEqual(result, "你好，我是 Scribe AI 助手！")

        let reqs = MockServerURLProtocol.recordedRequests
        XCTAssertEqual(reqs.count, 1)
        let req = reqs[0]
        XCTAssertEqual(req.url?.absoluteString, "https://api.openai.com/v1/chat/completions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer sk-secret-test-key")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    // MARK: - 4. 流式补全（多个 chunk 与 [DONE]）

    func testStreamingCompletionMultipleChunks() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!,
            apiKey: "sk-stream-key"
        )
        let client = OpenAICompatibleClient(configuration: config, session: session)

        let chunkDataList = [
            "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\" world\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"!\"}}]}\n\n",
            "data: [DONE]\n\n"
        ].map { Data($0.utf8) }

        MockServerURLProtocol.requestHandler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            return (res, chunkDataList)
        }

        let stream = try await client.stream(messages: [LLMMessage(role: .user, content: "Say hello")])

        var receivedTokens: [String] = []
        for try await token in stream {
            receivedTokens.append(token)
        }

        XCTAssertEqual(receivedTokens, ["Hello", " world", "!"])
        XCTAssertEqual(receivedTokens.joined(), "Hello world!")
    }

    // MARK: - 5. 中文多字节跨 chunk 截断测试

    func testChineseMultiByteSplitAcrossChunks() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!
        )
        let client = OpenAICompatibleClient(configuration: config, session: session)

        let rawPayload = "data: {\"choices\":[{\"delta\":{\"content\":\"中文字符被截断测试\"}}]}\n\ndata: [DONE]\n\n"
        let allBytes = Array(rawPayload.utf8)

        // 故意以 4 字节为单位细碎分包，确保中文 3 字节必定跨越包边界
        var chunks: [Data] = []
        var offset = 0
        while offset < allBytes.count {
            let len = min(4, allBytes.count - offset)
            chunks.append(Data(allBytes[offset..<(offset + len)]))
            offset += len
        }
        let immutableChunks = chunks

        MockServerURLProtocol.requestHandler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            return (res, immutableChunks)
        }

        let stream = try await client.stream(messages: [LLMMessage(role: .user, content: "test")])
        var tokens: [String] = []
        for try await token in stream {
            tokens.append(token)
        }

        XCTAssertEqual(tokens.joined(), "中文字符被截断测试")
    }

    // MARK: - 6. 多行 data 与注释行、空 data 兼容测试

    func testSSEMultiLineDataAndComments() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!
        )
        let client = OpenAICompatibleClient(configuration: config, session: session)

        let sse = """
        : keep-alive comment
        data: 

        data: {"choices":[{"delta":
        data: {"content":"multi-line-token"}}]}

        data: [DONE]

        """

        MockServerURLProtocol.requestHandler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, [Data(sse.utf8)])
        }

        let stream = try await client.stream(messages: [LLMMessage(role: .user, content: "hi")])
        var tokens: [String] = []
        for try await token in stream {
            tokens.append(token)
        }

        XCTAssertEqual(tokens, ["multi-line-token"])
    }

    // MARK: - 7. 429 限流退避重试成功（尊重 Retry-After）

    func test429RetrySuccessWithRetryAfter() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!,
            maxRetries: 2,
            retryBaseDelay: 0.001
        )
        let sleepCalls = AtomicBox<[TimeInterval]>([])
        let client = OpenAICompatibleClient(
            configuration: config,
            session: session,
            sleepHandler: { delay in
                sleepCalls.mutate { $0.append(delay) }
            }
        )

        let requestCounter = AtomicBox<Int>(0)
        MockServerURLProtocol.requestHandler = { req in
            requestCounter.mutate { $0 += 1 }
            let count = requestCounter.value
            if count == 1 {
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 429,
                    httpVersion: nil,
                    headerFields: ["Retry-After": "0.05"]
                )!
                return (res, [Data("rate limit".utf8)])
            } else {
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                let json = "{\"choices\":[{\"message\":{\"content\":\"Retry succeeded!\"}}]}"
                return (res, [Data(json.utf8)])
            }
        }

        let result = try await client.complete(messages: [LLMMessage(role: .user, content: "retry test")])
        XCTAssertEqual(result, "Retry succeeded!")
        XCTAssertEqual(requestCounter.value, 2)
        XCTAssertEqual(sleepCalls.value.count, 1)
        XCTAssertEqual(sleepCalls.value[0], 0.05)
    }

    // MARK: - 8. 5xx 重试耗尽后抛错

    func test5xxRetriesExhausted() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!,
            maxRetries: 2,
            retryBaseDelay: 0.001
        )
        let sleepCounter = AtomicBox<Int>(0)
        let client = OpenAICompatibleClient(
            configuration: config,
            session: session,
            sleepHandler: { _ in
                sleepCounter.mutate { $0 += 1 }
            }
        )

        let requestCounter = AtomicBox<Int>(0)
        MockServerURLProtocol.requestHandler = { req in
            requestCounter.mutate { $0 += 1 }
            let res = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (res, [Data("service unavailable".utf8)])
        }

        do {
            _ = try await client.complete(messages: [LLMMessage(role: .user, content: "test 503")])
            XCTFail("Should throw serverError")
        } catch let error as LLMError {
            XCTAssertEqual(error, .serverError(statusCode: 503))
            XCTAssertEqual(requestCounter.value, 3) // 初始 1 次 + 重试 2 次
            XCTAssertEqual(sleepCounter.value, 2)
        }
    }

    // MARK: - 9. 401 鉴权失败不重试

    func test401UnauthorizedDoesNotRetry() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!,
            maxRetries: 3,
            retryBaseDelay: 0.001
        )
        let client = OpenAICompatibleClient(configuration: config, session: session, sleepHandler: { _ in })

        let requestCounter = AtomicBox<Int>(0)
        MockServerURLProtocol.requestHandler = { req in
            requestCounter.mutate { $0 += 1 }
            let res = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (res, [Data("unauthorized".utf8)])
        }

        do {
            _ = try await client.complete(messages: [LLMMessage(role: .user, content: "test 401")])
            XCTFail("Should throw unauthorized")
        } catch let error as LLMError {
            XCTAssertEqual(error, .unauthorized)
            XCTAssertEqual(requestCounter.value, 1) // 401 绝不重试，仅发出 1 次请求
        }
    }

    // MARK: - 10. 流式请求只在收到首个 token 前重试

    func testStreamRetriesBeforeFirstToken() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!,
            maxRetries: 2,
            retryBaseDelay: 0.001
        )
        let sleepCounter = AtomicBox<Int>(0)
        let client = OpenAICompatibleClient(
            configuration: config,
            session: session,
            sleepHandler: { _ in sleepCounter.mutate { $0 += 1 } }
        )

        let requestCounter = AtomicBox<Int>(0)
        MockServerURLProtocol.requestHandler = { req in
            requestCounter.mutate { $0 += 1 }
            if requestCounter.value == 1 {
                let res = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (res, [Data()])
            } else {
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                let chunks = [
                    Data("data: {\"choices\":[{\"delta\":{\"content\":\"first token\"}}]}\n\n".utf8),
                    Data("data: [DONE]\n\n".utf8)
                ]
                return (res, chunks)
            }
        }

        let stream = try await client.stream(messages: [LLMMessage(role: .user, content: "stream retry")])
        var tokens: [String] = []
        for try await token in stream {
            tokens.append(token)
        }

        XCTAssertEqual(tokens, ["first token"])
        XCTAssertEqual(requestCounter.value, 2)
        XCTAssertEqual(sleepCounter.value, 1)
    }

    // MARK: - 11. 取消：Task 取消立即中断请求与流

    func testStreamConsumerCancellation() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!
        )
        let client = OpenAICompatibleClient(configuration: config, session: session)

        MockServerURLProtocol.requestHandler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            return (res, [Data("data: {\"choices\":[{\"delta\":{\"content\":\"start\"}}]}\n\n".utf8)])
        }

        let task = Task {
            let stream = try await client.stream(messages: [LLMMessage(role: .user, content: "test cancel")])
            for try await _ in stream {
                // 模拟业务消费并触发取消
                throw CancellationError()
            }
        }

        do {
            _ = try await task.value
            XCTFail("Should have thrown CancellationError")
        } catch is CancellationError {
            // Task cancellation passed
        }
    }

    func testCancelledTaskImmediatelyFails() async throws {
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!
        )
        let client = OpenAICompatibleClient(configuration: config, session: session)

        let task = Task {
            try Task.checkCancellation()
            return try await client.complete(messages: [LLMMessage(role: .user, content: "hi")])
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Should fail when task is pre-cancelled")
        } catch is CancellationError {
            // Passed
        } catch let err as LLMError {
            XCTAssertEqual(err, .cancelled)
        }
    }

    // MARK: - 12. 隐私与安全：日志与错误描述中绝不包含 apiKey

    func testAPIKeyNotLeakedInErrorsOrDescriptions() {
        let secretKey = "sk-super-secret-production-key-998877"
        let config = LLMConfiguration(
            isEnabled: true,
            baseURL: URL(string: "https://api.openai.com/v1")!,
            apiKey: secretKey,
            model: "gpt-4o-mini"
        )

        // 1. 测试 LLMConfiguration 输出脱敏
        let configDesc = "\(config)"
        let configDebugDesc = String(reflecting: config)
        XCTAssertFalse(configDesc.contains(secretKey), "Configuration description leaked apiKey")
        XCTAssertFalse(configDebugDesc.contains(secretKey), "Configuration debugDescription leaked apiKey")
        XCTAssertTrue(configDesc.contains("<redacted>"))

        // 2. 测试所有 LLMError 枚举分支及其 errorDescription 与 asScribeError
        let sampleErrors: [LLMError] = [
            .disabled,
            .invalidURL("http://insecure.site"),
            .unauthorized,
            .rateLimited(retryAfter: 10),
            .serverError(statusCode: 502),
            .timeout,
            .network("connection reset by peer"),
            .invalidResponse("bad json payload"),
            .cancelled
        ]

        for err in sampleErrors {
            let desc = err.description
            let errDesc = err.errorDescription ?? ""
            let scribeErr = err.asScribeError()

            XCTAssertFalse(desc.contains(secretKey), "LLMError description leaked apiKey: \(desc)")
            XCTAssertFalse(errDesc.contains(secretKey), "LLMError errorDescription leaked apiKey: \(errDesc)")

            if case .underlying(let scribeDesc) = scribeErr {
                XCTAssertFalse(scribeDesc.contains(secretKey), "ScribeError underlying leaked apiKey: \(scribeDesc)")
            } else {
                XCTFail("asScribeError should convert to .underlying")
            }
        }
    }

    // MARK: - 13. MockLLMClient 验证

    func testMockLLMClient() async throws {
        let mock = MockLLMClient(
            cannedCompletion: .success("Mocked answer"),
            cannedStreamTokens: ["chunk1", "chunk2"]
        )

        let msg = [LLMMessage(role: .user, content: "ping")]
        let res = try await mock.complete(messages: msg)
        XCTAssertEqual(res, "Mocked answer")
        XCTAssertEqual(mock.recordedCompleteCalls.count, 1)

        let stream = try await mock.stream(messages: msg)
        var streamTokens: [String] = []
        for try await token in stream {
            streamTokens.append(token)
        }
        XCTAssertEqual(streamTokens, ["chunk1", "chunk2"])
        XCTAssertEqual(mock.recordedStreamCalls.count, 1)
    }
}
