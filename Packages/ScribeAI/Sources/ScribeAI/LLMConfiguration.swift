import Foundation

/// LLM 客户端配置项。
///
/// 默认关闭（`isEnabled = false`），默认拒绝非 HTTPS 的远程地址。
/// 本类型实现 `CustomStringConvertible` 与 `CustomDebugStringConvertible`，
/// 打印时脱敏隐藏 `apiKey`，防止密钥泄露至日志或控制台。
public struct LLMConfiguration: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// 是否启用 LLM 后处理功能。默认 `false`（默认完全关闭）。
    public var isEnabled: Bool

    /// OpenAI 兼容接口的 baseURL。
    /// 例如 `https://api.openai.com/v1`、`http://localhost:11434`、`http://127.0.0.1:8000/v1`。
    public var baseURL: URL

    /// API 访问密钥。
    /// 不进日志、不进错误描述。
    public var apiKey: String

    /// 模型名称。例如 `gpt-4o-mini`、`qwen2.5:7b`。
    public var model: String

    /// 请求超时时间（秒）。默认 60 秒。
    public var timeout: TimeInterval

    /// 触发 429 或 5xx 时的最大重试次数。默认 3 次。
    public var maxRetries: Int

    /// 指数退避重试基准等待时间（秒）。默认 1.0 秒。
    public var retryBaseDelay: TimeInterval

    /// 初始化 LLM 配置。
    /// - Parameters:
    ///   - isEnabled: 是否启用（默认 false）。
    ///   - baseURL: API 服务基础地址（默认 `https://api.openai.com/v1`）。
    ///   - apiKey: API 密钥（默认空字符串）。
    ///   - model: 模型名称（默认 `gpt-4o-mini`）。
    ///   - timeout: 超时时间（默认 60 秒）。
    ///   - maxRetries: 最大重试次数（默认 3 次）。
    ///   - retryBaseDelay: 退避基数（默认 1.0 秒）。
    public init(
        isEnabled: Bool = false,
        baseURL: URL = URL(string: "https://api.openai.com/v1")!,
        apiKey: String = "",
        model: String = "gpt-4o-mini",
        timeout: TimeInterval = 60,
        maxRetries: Int = 3,
        retryBaseDelay: TimeInterval = 1.0
    ) {
        self.isEnabled = isEnabled
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.timeout = timeout
        self.maxRetries = maxRetries
        self.retryBaseDelay = retryBaseDelay
    }

    /// 脱敏输出，隐藏 apiKey。
    public var description: String {
        let maskedKey = apiKey.isEmpty ? "<none>" : "<redacted>"
        return "LLMConfiguration(isEnabled: \(isEnabled), baseURL: \(baseURL.absoluteString), model: \(model), apiKey: \(maskedKey), timeout: \(timeout), maxRetries: \(maxRetries), retryBaseDelay: \(retryBaseDelay))"
    }

    /// 脱敏调试输出。
    public var debugDescription: String {
        description
    }
}
