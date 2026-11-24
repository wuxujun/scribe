import Foundation

/// LLM 客户端统一协议。
///
/// 提供完整补全与流式输出两种调用方式，兼容 OpenAI、LiteLLM、Ollama 等 /v1/chat/completions 接口。
public protocol LLMClient: Sendable {
    /// 执行完整补全调用。
    /// - Parameter messages: 对话上下文消息列表。
    /// - Returns: 模型生成的最终完整回复文本。
    /// - Throws: `LLMError` 或底层错误。
    func complete(messages: [LLMMessage]) async throws -> String

    /// 执行流式输出调用。
    /// - Parameter messages: 对话上下文消息列表。
    /// - Returns: 模型实时生成的文字增量流（AsyncThrowingStream）。
    /// - Throws: `LLMError` 或底层错误。
    func stream(messages: [LLMMessage]) async throws -> AsyncThrowingStream<String, Error>
}
