import Foundation
import ScribeCore

/// ASRFactory 实例化参数与策略选项。
///
/// 包含 Whisper 模型选择、回退开关、内部音频队列容量以及单元测试注入钩子。
/// 线程约束：值类型，`Sendable`。
public struct ASRFactoryOptions: Sendable {
    /// Whisper 模型名称（如 "openai_whisper-base"），为 nil 时使用默认模型 `WhisperEngine.defaultModelName`。
    public var modelName: String?

    /// 本地已有 CoreML Whisper 模型目录路径。
    public var modelFolder: String?

    /// 本地 Whisper 模型缓存根目录（包含 `openai_whisper-*` 子目录）。
    /// 为 `nil` 时默认使用 `~/Documents/huggingface/models/argmaxinc/whisperkit-coreml`。
    public var modelCacheDirectory: String?

    /// 当请求的引擎不可用时，是否允许自动回退至备用引擎（Whisper）。默认为 true。
    /// 若设置为 false，当引擎不可用时将直接抛出 `ScribeError`（如 `engineUnavailable` 或 `unsupportedLocale`）。
    public var allowFallback: Bool

    /// 是否忽略 `config.engine`，强制按当前系统的默认策略决定引擎。默认为 false。
    public var useDefaultEngine: Bool

    /// Whisper 内部音频缓冲容量上限，默认为 1000（约 30 秒音频）。
    public var whisperBufferLimit: Int

    /// AppleSpeech 内部音频缓冲容量上限，默认为 1000。
    public var appleSpeechBufferLimit: Int

    /// 测试或定制注入：Whisper 转写后端（避免触发真实模型下载/加载）。
    public var whisperBackend: (any WhisperTranscribing)?

    /// 测试或定制注入：自定义 Whisper 转写器构建闭包。
    public var customWhisperBuilder: (@Sendable (ASRConfig, ASRFactoryOptions) -> any Transcriber)?

    /// 测试或定制注入：自定义 AppleSpeech 转写器构建闭包。
    public var customAppleSpeechBuilder: (@Sendable (ASRConfig, ASRFactoryOptions) -> any Transcriber)?

    /// 是否启用简繁归一化至简体（nil 为根据 locale 自动判定，true 强制开启，false 强制关闭）。
    public var enableScriptNormalization: Bool?

    /// 测试或定制注入：简繁文字规范化器。
    public var scriptNormalizer: (any ChineseScriptNormalizing)?

    /// Whisper 热词解码提示的最大 token 数上限（默认 64，合法范围 `0...WhisperHotwordPromptBuilder.maxAllowedPromptTokens`，即 `0...111`，任务 B-5）。
    public var maxPromptTokens: Int

    /// 带权重的热词列表（可选，与 `ScribeStorage` 的 `hotwords` 表 `word` / `weight` 对应，任务 B-5）。
    public var weightedHotwords: [WeightedHotword]

    /// 判定 Whisper 输出为「复读解码提示内容」的相似度阈值（默认 0.75，任务 B-5）。
    public var promptRepetitionSimilarityThreshold: Double

    /// Whisper 解码温度回退次数上限（默认 nil，保持 WhisperKit 默认值；设为 0 可关闭温度回退以获得确定性结果）。
    public var whisperTemperatureFallbackCount: Int?

    /// 是否开启 Whisper 窗口内中间推理并输出 volatile（isFinal = false）草稿（默认 false）。
    public var whisperEnableInterimResults: Bool

    /// 实验性开关：是否在 AppleSpeech `SpeechAnalyzer` 开始分析前注入 `AnalysisContext.contextualStrings`（默认 false）。
    public var appleExperimentalContextualStrings: Bool

    /// 初始化 ASRFactoryOptions。
    /// - Parameters:
    ///   - modelName: Whisper 模型名（如 "openai_whisper-base"），为 nil 时使用默认模型 `WhisperEngine.defaultModelName`。
    ///   - modelFolder: 本地已有 Whisper 模型目录路径。
    ///   - allowFallback: 是否允许不可用时回退至备用引擎，默认为 true。
    ///   - useDefaultEngine: 是否强制采用系统默认引擎策略，默认为 false。
    ///   - whisperBufferLimit: Whisper 内部缓冲容量上限，默认 1000。
    ///   - appleSpeechBufferLimit: AppleSpeech 内部缓冲容量上限，默认 1000。
    ///   - whisperBackend: 可选注入的 WhisperTranscribing 后端（测试用）。
    ///   - customWhisperBuilder: 可选注入的 Whisper 构建闭包（测试用）。
    ///   - customAppleSpeechBuilder: 可选注入的 AppleSpeech 构建闭包（测试用）。
    ///   - enableScriptNormalization: 是否启用简繁归一化至简体（nil 自动，true 开启，false 关闭）。
    ///   - scriptNormalizer: 可选注入的简繁规范化器（测试用）。
    ///   - maxPromptTokens: Whisper 热词解码提示的最大 token 数上限，默认 64（自动钳位至 `0...WhisperHotwordPromptBuilder.maxAllowedPromptTokens`）。
    ///   - weightedHotwords: 可选的带权重热词列表，默认为空。
    ///   - promptRepetitionSimilarityThreshold: Whisper 提示复读检测的相似度阈值，默认 0.75。
    ///   - modelCacheDirectory: 可选的本地 Whisper 模型缓存根目录，默认 nil。
    ///   - whisperTemperatureFallbackCount: 可选的 Whisper 温度回退次数上限，默认 nil（保持 WhisperKit 默认值）。
    ///   - whisperEnableInterimResults: 是否开启 Whisper 中间推理输出 volatile 草稿，默认 false。
    ///   - appleExperimentalContextualStrings: 实验性开关，是否在 AppleSpeech 分析前注入 `AnalysisContext.contextualStrings`（默认 false）。
    public init(
        modelName: String? = nil,
        modelFolder: String? = nil,
        modelCacheDirectory: String? = nil,
        allowFallback: Bool = true,
        useDefaultEngine: Bool = false,
        whisperBufferLimit: Int = 1000,
        appleSpeechBufferLimit: Int = 1000,
        whisperBackend: (any WhisperTranscribing)? = nil,
        customWhisperBuilder: (@Sendable (ASRConfig, ASRFactoryOptions) -> any Transcriber)? = nil,
        customAppleSpeechBuilder: (@Sendable (ASRConfig, ASRFactoryOptions) -> any Transcriber)? = nil,
        enableScriptNormalization: Bool? = nil,
        scriptNormalizer: (any ChineseScriptNormalizing)? = nil,
        maxPromptTokens: Int = 64,
        weightedHotwords: [WeightedHotword] = [],
        promptRepetitionSimilarityThreshold: Double = 0.75,
        whisperTemperatureFallbackCount: Int? = nil,
        whisperEnableInterimResults: Bool = false,
        appleExperimentalContextualStrings: Bool = false
    ) {
        self.modelName = modelName
        self.modelFolder = modelFolder
        self.modelCacheDirectory = modelCacheDirectory
        self.allowFallback = allowFallback
        self.useDefaultEngine = useDefaultEngine
        self.whisperBufferLimit = whisperBufferLimit
        self.appleSpeechBufferLimit = appleSpeechBufferLimit
        self.whisperBackend = whisperBackend
        self.customWhisperBuilder = customWhisperBuilder
        self.customAppleSpeechBuilder = customAppleSpeechBuilder
        self.enableScriptNormalization = enableScriptNormalization
        self.scriptNormalizer = scriptNormalizer
        self.maxPromptTokens = min(max(0, maxPromptTokens), WhisperHotwordPromptBuilder.maxAllowedPromptTokens)
        self.weightedHotwords = weightedHotwords
        self.promptRepetitionSimilarityThreshold = max(0.5, min(1.0, promptRepetitionSimilarityThreshold))
        self.whisperTemperatureFallbackCount = whisperTemperatureFallbackCount.map { max(0, $0) }
        self.whisperEnableInterimResults = whisperEnableInterimResults
        self.appleExperimentalContextualStrings = appleExperimentalContextualStrings
    }
}
