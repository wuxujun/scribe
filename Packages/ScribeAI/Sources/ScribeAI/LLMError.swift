import Foundation
import ScribeCore

/// ScribeAI 模块定义的 LLM 客户端错误分类。
///
/// 所有错误描述均保证不包含用户 API Key 与请求/响应正文（遵守 AGENTS.md 第 1 节第 10 条）。
public enum LLMError: Error, Sendable, Equatable, LocalizedError, CustomStringConvertible {
    /// LLM 后处理未启用（`LLMConfiguration.isEnabled == false`）。
    case disabled

    /// 非法或不安全的 URL（例如远程地址使用了未加密的 HTTP）。
    case invalidURL(String)

    /// 鉴权失败（HTTP 401 或 403）。
    case unauthorized

    /// 请求被限流（HTTP 429），关联可选的 Retry-After 建议等待时间（秒）。
    case rateLimited(retryAfter: TimeInterval?)

    /// 服务器端错误（HTTP 5xx），关联 HTTP 状态码。
    case serverError(statusCode: Int)

    /// 请求网络超时。
    case timeout

    /// 底层网络传输错误（如无法连接主机、连接重置等）。
    case network(String)

    /// 响应格式错误、解析失败或返回空结果。
    case invalidResponse(String)

    /// 请求被显式取消（调用方 Task 取消）。
    case cancelled

    /// 错误摘要描述，不包含 apiKey 与消息正文。
    public var errorDescription: String? {
        switch self {
        case .disabled:
            return "LLM post-processing is disabled"
        case .invalidURL(let reason):
            return "Invalid LLM URL: \(reason)"
        case .unauthorized:
            return "LLM request unauthorized (HTTP 401/403)"
        case .rateLimited(let retryAfter):
            if let retryAfter = retryAfter {
                return "LLM rate limited (HTTP 429), retry after \(retryAfter)s"
            } else {
                return "LLM rate limited (HTTP 429)"
            }
        case .serverError(let code):
            return "LLM server error (HTTP \(code))"
        case .timeout:
            return "LLM request timed out"
        case .network(let message):
            return "LLM network error: \(message)"
        case .invalidResponse(let message):
            return "LLM invalid response: \(message)"
        case .cancelled:
            return "LLM request cancelled"
        }
    }

    /// 描述字符串。
    public var description: String {
        errorDescription ?? "LLMError"
    }

    /// 转换为系统统一的 `ScribeError.underlying`。
    ///
    /// 描述字符串不含任何密钥与对话正文。
    public func asScribeError() -> ScribeError {
        ScribeError.underlying(description)
    }

    /// 快捷转换属性。
    public var scribeError: ScribeError {
        asScribeError()
    }
}
