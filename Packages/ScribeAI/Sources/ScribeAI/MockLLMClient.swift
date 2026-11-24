import Foundation

/// 仅供测试与 Preview 使用的 Mock LLM 客户端。
///
/// - Important: 本类型仅供单元测试与 SwiftUI Previews 预览调试使用，生产代码不得依赖其模拟逻辑。
/// - Note: 若遵循 `ScribeCoreTesting` 的统一规范，建议后续由 Agent-0 将测试 Mock 拆分为独立的 `ScribeAITesting` product。
public final class MockLLMClient: LLMClient, @unchecked Sendable {
    /// 自定义 complete 处理闭包。
    public var completeHandler: (@Sendable ([LLMMessage]) async throws -> String)?
    /// 自定义 stream 处理闭包。
    public var streamHandler: (@Sendable ([LLMMessage]) async throws -> [String])?

    /// 固定默认 complete 返回结果。
    public var cannedCompletion: Result<String, Error>?
    /// 固定默认 stream 产生的一组 token。
    public var cannedStreamTokens: [String] = []
    /// 固定默认 stream 结束时抛出的错误。
    public var cannedStreamError: Error?

    private let lock = NSLock()
    private var _recordedCompleteCalls: [[LLMMessage]] = []
    private var _recordedStreamCalls: [[LLMMessage]] = []

    /// 记录所有接收到的 complete 消息记录。
    public var recordedCompleteCalls: [[LLMMessage]] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedCompleteCalls
    }

    /// 记录所有接收到的 stream 消息记录。
    public var recordedStreamCalls: [[LLMMessage]] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedStreamCalls
    }

    /// 创建 Mock LLM 客户端。
    /// - Parameters:
    ///   - cannedCompletion: 固定返回的补全结果或错误。
    ///   - cannedStreamTokens: 固定流式输出的 token 数组。
    ///   - cannedStreamError: 固定流式结束时抛出的错误。
    public init(
        cannedCompletion: Result<String, Error>? = nil,
        cannedStreamTokens: [String] = [],
        cannedStreamError: Error? = nil
    ) {
        self.cannedCompletion = cannedCompletion
        self.cannedStreamTokens = cannedStreamTokens
        self.cannedStreamError = cannedStreamError
    }

    private func recordAndGetCompleteState(_ messages: [LLMMessage]) -> (
        handler: (@Sendable ([LLMMessage]) async throws -> String)?,
        canned: Result<String, Error>?
    ) {
        lock.lock()
        defer { lock.unlock() }
        _recordedCompleteCalls.append(messages)
        return (completeHandler, cannedCompletion)
    }

    private func recordAndGetStreamState(_ messages: [LLMMessage]) -> (
        handler: (@Sendable ([LLMMessage]) async throws -> [String])?,
        tokens: [String],
        error: Error?
    ) {
        lock.lock()
        defer { lock.unlock() }
        _recordedStreamCalls.append(messages)
        return (streamHandler, cannedStreamTokens, cannedStreamError)
    }

    public func complete(messages: [LLMMessage]) async throws -> String {
        let state = recordAndGetCompleteState(messages)

        if let handler = state.handler {
            return try await handler(messages)
        }
        if let canned = state.canned {
            return try canned.get()
        }
        return "Mock LLM Response"
    }

    public func stream(messages: [LLMMessage]) async throws -> AsyncThrowingStream<String, Error> {
        let state = recordAndGetStreamState(messages)

        return AsyncThrowingStream<String, Error>(bufferingPolicy: .unbounded) { continuation in
            Task {
                if let handler = state.handler {
                    do {
                        let customTokens = try await handler(messages)
                        for token in customTokens {
                            continuation.yield(token)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                    return
                }

                for token in state.tokens {
                    continuation.yield(token)
                }
                if let err = state.error {
                    continuation.finish(throwing: err)
                } else {
                    continuation.finish()
                }
            }
        }
    }
}
