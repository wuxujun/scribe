import Foundation
import os
import ScribeCore

/// OpenAI 协议兼容的 LLM 客户端。
///
/// 兼容 OpenAI、LiteLLM、Ollama 等服务的 `/v1/chat/completions` 端点。
/// 支持完整文本补全与 SSE 流式增量输出两种调用模式。
///
/// 具备以下特性：
/// 1. 默认关闭（`configuration.isEnabled == false`），未启用时任何调用立即抛错；
/// 2. 默认拒绝非 HTTPS 的远程地址（localhost / 127.0.0.1 / ::1 除外）；
/// 3. 请求仅发送文字内容，不发送任何音频或二进制文件；
/// 4. 429 与 5xx 自动指数退避重试（尊重 Retry-After 头；流式仅在首个 token 产生前重试）；
/// 5. SSE 按字节缓冲、按行切分后再解码 UTF-8，彻底解决中文多字节分包截断乱码；
/// 6. 安全与隐私：apiKey 不进日志、不进错误描述；os.Logger 仅记录元数据，不记录请求/响应正文。
public final class OpenAICompatibleClient: LLMClient, @unchecked Sendable {
    /// 客户端配置。
    public let configuration: LLMConfiguration

    private let session: URLSession
    private let sleepHandler: @Sendable (TimeInterval) async throws -> Void
    private let logger = Logger(subsystem: "com.scribe.ScribeAI", category: "OpenAICompatibleClient")

    /// 初始化 OpenAI 兼容客户端。
    /// - Parameters:
    ///   - configuration: LLM 配置项。
    ///   - session: 可选注入的 URLSession。若为空则采用默认超时配置创建专属 session。
    public init(
        configuration: LLMConfiguration,
        session: URLSession? = nil
    ) {
        self.configuration = configuration
        if let session = session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = configuration.timeout
            config.timeoutIntervalForResource = configuration.timeout
            self.session = URLSession(configuration: config)
        }
        self.sleepHandler = { delay in
            try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
        }
    }

    /// 内部测试用初始化器，支持注入自定义 sleepHandler 以便微秒级完成重试测试。
    init(
        configuration: LLMConfiguration,
        session: URLSession,
        sleepHandler: @escaping @Sendable (TimeInterval) async throws -> Void
    ) {
        self.configuration = configuration
        self.session = session
        self.sleepHandler = sleepHandler
    }

    // MARK: - LLMClient 接口实现

    /// 执行非流式完整对话补全。
    /// - Parameter messages: 对话消息列表。
    /// - Returns: 模型生成的最终完整回复文本。
    public func complete(messages: [LLMMessage]) async throws -> String {
        guard configuration.isEnabled else {
            throw LLMError.disabled
        }

        let request = try makeRequest(messages: messages, stream: false)
        var attempt = 0

        while true {
            try Task.checkCancellation()
            logger.info("Sending LLM completion request to host: \(request.url?.host ?? "", privacy: .public), model: \(self.configuration.model, privacy: .public)")

            do {
                let (data, response) = try await session.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw LLMError.invalidResponse("Expected HTTPURLResponse")
                }

                let statusCode = httpResponse.statusCode
                logger.info("Received HTTP response with status: \(statusCode)")

                if statusCode == 401 || statusCode == 403 {
                    throw LLMError.unauthorized
                }

                let is429 = statusCode == 429
                let is5xx = (500...599).contains(statusCode)

                if (is429 || is5xx) && attempt < configuration.maxRetries {
                    let retryAfter = parseRetryAfter(from: httpResponse)
                    let delay = calculateBackoffDelay(attempt: attempt, retryAfter: retryAfter)
                    logger.warning("LLM request returned \(statusCode), retrying after \(delay)s (attempt \(attempt + 1)/\(self.configuration.maxRetries))")
                    try await sleepHandler(delay)
                    attempt += 1
                    continue
                }

                if !(200...299).contains(statusCode) {
                    if is429 {
                        throw LLMError.rateLimited(retryAfter: parseRetryAfter(from: httpResponse))
                    } else if is5xx {
                        throw LLMError.serverError(statusCode: statusCode)
                    } else {
                        throw LLMError.invalidResponse("HTTP \(statusCode)")
                    }
                }

                let decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
                guard let choice = decoded.choices?.first, let content = choice.message?.content else {
                    throw LLMError.invalidResponse("Missing choices or message content in completion response")
                }
                return content
            } catch let error as LLMError {
                throw error
            } catch is CancellationError {
                throw LLMError.cancelled
            } catch let urlError as URLError {
                if urlError.code == .cancelled {
                    throw LLMError.cancelled
                } else if urlError.code == .timedOut {
                    if attempt < configuration.maxRetries {
                        let delay = calculateBackoffDelay(attempt: attempt, retryAfter: nil)
                        logger.warning("LLM request timed out, retrying after \(delay)s (attempt \(attempt + 1)/\(self.configuration.maxRetries))")
                        try await sleepHandler(delay)
                        attempt += 1
                        continue
                    }
                    throw LLMError.timeout
                } else {
                    throw LLMError.network(urlError.localizedDescription)
                }
            } catch {
                throw LLMError.invalidResponse(error.localizedDescription)
            }
        }
    }

    /// 执行流式对话补全。
    /// - Parameter messages: 对话消息列表。
    /// - Returns: 实时文本增量流。
    public func stream(messages: [LLMMessage]) async throws -> AsyncThrowingStream<String, Error> {
        guard configuration.isEnabled else {
            throw LLMError.disabled
        }

        let request = try makeRequest(messages: messages, stream: true)

        // bufferingPolicy 使用 .unbounded：
        // LLM 生成的 token 是严格有序的文本流，任何 token 的丢弃都会破坏语义和 Markdown/代码语法。
        // 在下游消费任务暂时处于挂起状态（如 UI 渲染等待或调度延迟）时，
        // .unbounded 确保所有到达的 token 都能被完整缓存并依次按序递送给消费者，而不会被截断或丢弃。
        return AsyncThrowingStream<String, Error>(bufferingPolicy: .unbounded) { continuation in
            let streamingTask = Task {
                var attempt = 0
                var hasYieldedFirstToken = false

                while attempt <= self.configuration.maxRetries {
                    do {
                        try Task.checkCancellation()
                        self.logger.info("Opening LLM stream connection to host: \(request.url?.host ?? "", privacy: .public), model: \(self.configuration.model, privacy: .public)")

                        let (asyncBytes, response) = try await self.session.bytes(for: request)
                        guard let httpResponse = response as? HTTPURLResponse else {
                            continuation.finish(throwing: LLMError.invalidResponse("Expected HTTPURLResponse"))
                            return
                        }

                        let statusCode = httpResponse.statusCode
                        self.logger.info("Stream received HTTP status: \(statusCode)")

                        if statusCode == 401 || statusCode == 403 {
                            continuation.finish(throwing: LLMError.unauthorized)
                            return
                        }

                        let is429 = statusCode == 429
                        let is5xx = (500...599).contains(statusCode)

                        // 规则要求：流式请求只在收到首个 token 前重试
                        if (is429 || is5xx) && !hasYieldedFirstToken && attempt < self.configuration.maxRetries {
                            let retryAfter = self.parseRetryAfter(from: httpResponse)
                            let delay = self.calculateBackoffDelay(attempt: attempt, retryAfter: retryAfter)
                            self.logger.warning("Stream received \(statusCode) before first token, retrying after \(delay)s (attempt \(attempt + 1)/\(self.configuration.maxRetries))")
                            try await self.sleepHandler(delay)
                            attempt += 1
                            continue
                        }

                        if !(200...299).contains(statusCode) {
                            if is429 {
                                continuation.finish(throwing: LLMError.rateLimited(retryAfter: self.parseRetryAfter(from: httpResponse)))
                            } else if is5xx {
                                continuation.finish(throwing: LLMError.serverError(statusCode: statusCode))
                            } else {
                                continuation.finish(throwing: LLMError.invalidResponse("HTTP \(statusCode)"))
                            }
                            return
                        }

                        // 成功连接 2xx，按字节流式解析 SSE
                        var parser = SSEByteParser()
                        for try await byte in asyncBytes {
                            try Task.checkCancellation()
                            let events = parser.feed(byte: byte)
                            for event in events {
                                if event == "[DONE]" {
                                    continuation.finish()
                                    return
                                }
                                if let token = try self.extractContentFromChunk(event), !token.isEmpty {
                                    hasYieldedFirstToken = true
                                    continuation.yield(token)
                                }
                            }
                        }

                        // 冲刷最后可能残留的 SSE 行
                        let remaining = parser.finish()
                        for event in remaining {
                            if event == "[DONE]" {
                                continuation.finish()
                                return
                            }
                            if let token = try self.extractContentFromChunk(event), !token.isEmpty {
                                hasYieldedFirstToken = true
                                continuation.yield(token)
                            }
                        }

                        continuation.finish()
                        return
                    } catch is CancellationError {
                        continuation.finish(throwing: LLMError.cancelled)
                        return
                    } catch let urlError as URLError where urlError.code == .cancelled {
                        continuation.finish(throwing: LLMError.cancelled)
                        return
                    } catch {
                        // 若在首个 token 产出前出现网络/连接错误，且仍有重试配额，则进行重试
                        if !hasYieldedFirstToken && attempt < self.configuration.maxRetries {
                            let delay = self.calculateBackoffDelay(attempt: attempt, retryAfter: nil)
                            self.logger.warning("Stream connection failed before first token, retrying after \(delay)s (attempt \(attempt + 1)/\(self.configuration.maxRetries))")
                            do {
                                try await self.sleepHandler(delay)
                                attempt += 1
                                continue
                            } catch {
                                continuation.finish(throwing: LLMError.cancelled)
                                return
                            }
                        }

                        // 已产出过 token 或重试耗尽，不再重试，直接异常结束流
                        let mapped: LLMError
                        if let llmError = error as? LLMError {
                            mapped = llmError
                        } else if let urlError = error as? URLError {
                            if urlError.code == .timedOut {
                                mapped = .timeout
                            } else {
                                mapped = .network(urlError.localizedDescription)
                            }
                        } else {
                            mapped = .network(error.localizedDescription)
                        }
                        continuation.finish(throwing: mapped)
                        return
                    }
                }
            }

            continuation.onTermination = { @Sendable _ in
                streamingTask.cancel()
            }
        }
    }

    // MARK: - 请求构建与辅助方法

    func makeEndpointURL() throws -> URL {
        let url = configuration.baseURL
        guard let scheme = url.scheme?.lowercased() else {
            throw LLMError.invalidURL("Missing scheme")
        }
        guard scheme == "https" || scheme == "http" else {
            throw LLMError.invalidURL("Unsupported URL scheme: \(scheme)")
        }
        guard let host = url.host?.lowercased() else {
            throw LLMError.invalidURL("Missing host in URL")
        }
        let isLocalhost = host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
        if scheme == "http" && !isLocalhost {
            throw LLMError.invalidURL("Insecure HTTP remote address is not allowed; must use HTTPS")
        }

        var urlString = url.absoluteString
        if urlString.hasSuffix("/") {
            urlString.removeLast()
        }

        let finalString: String
        if urlString.hasSuffix("/chat/completions") {
            finalString = urlString
        } else if urlString.hasSuffix("/v1") {
            finalString = urlString + "/chat/completions"
        } else {
            finalString = urlString + "/v1/chat/completions"
        }

        guard let finalURL = URL(string: finalString) else {
            throw LLMError.invalidURL("Invalid endpoint URL")
        }
        return finalURL
    }

    func makeRequest(messages: [LLMMessage], stream: Bool) throws -> URLRequest {
        let endpoint = try makeEndpointURL()
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if stream {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }

        let trimmedKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }

        let body = ChatRequestBody(model: configuration.model, messages: messages, stream: stream)
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    func parseRetryAfter(from response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else {
            return nil
        }
        if let seconds = Double(value) {
            return max(0, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        if let date = formatter.date(from: value) {
            return max(0, date.timeIntervalSinceNow)
        }
        return nil
    }

    func calculateBackoffDelay(attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        if let retryAfter = retryAfter, retryAfter > 0 {
            return retryAfter
        }
        let delay = configuration.retryBaseDelay * pow(2.0, Double(attempt))
        return min(delay, 60.0)
    }

    private func extractContentFromChunk(_ payload: String) throws -> String? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8) else { return nil }
        let chunk = try JSONDecoder().decode(ChatCompletionChunk.self, from: data)
        return chunk.choices?.first?.delta?.content
    }
}

// MARK: - 请求与响应 JSON 模型定义

private struct ChatRequestBody: Encodable {
    let model: String
    let messages: [LLMMessage]
    let stream: Bool
}

private struct ChatCompletionResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let role: String?
            let content: String?
        }
        let index: Int?
        let message: Message?
        let finish_reason: String?
    }
    let id: String?
    let object: String?
    let choices: [Choice]?
}

private struct ChatCompletionChunk: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable {
            let role: String?
            let content: String?
        }
        let index: Int?
        let delta: Delta?
        let finish_reason: String?
    }
    let id: String?
    let object: String?
    let choices: [Choice]?
}
