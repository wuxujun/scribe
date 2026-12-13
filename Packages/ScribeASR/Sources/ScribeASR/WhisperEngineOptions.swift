import Foundation

/// WhisperEngine 的运行参数配置。
///
/// 包含滑动窗口、能量 VAD、积压丢弃等可配置项。
/// 默认参数已标注「待实测」，后续可通过真实会议与环境评测数据进一步微调。
public struct WhisperEngineOptions: Sendable, Equatable {
    /// 滑动窗口总时长（秒）。
    ///
    /// 默认 5.0 秒（待实测）。
    /// 理由：兼顾 Whisper 的上下文理解能力与实时响应延迟。过短（如 <2s）会损失语言模型上下文，过长（如 >10s）会显著增加首字延迟。
    public var windowDuration: TimeInterval

    /// 相邻窗口的重叠时长（秒）。
    ///
    /// 默认 1.0 秒（待实测）。
    /// 理由：中文正常语速下 1.0 秒约包含 3~5 个汉字，足以覆盖窗口边界被切断的词语或短句，供重叠去重算法进行前后缀比对。
    public var overlapDuration: TimeInterval

    /// 能量 VAD 计算帧时长（秒）。
    ///
    /// 默认 0.03 秒（30 ms）（待实测）。
    /// 理由：音频信号短时平稳假设的标准帧长（20~30 ms），在 16 kHz 采样率下对应 480 个采样点。
    public var vadFrameDuration: TimeInterval

    /// 能量 VAD 判定为静音的均方根能量（RMS）阈值（0.0 ... 1.0）。
    ///
    /// 默认 0.02（待实测）。
    /// 理由：标准 16 kHz Float32 录音中，背景底噪 RMS 通常在 0.001~0.015 之间，清晰人声发音 RMS 通常在 0.05~0.3 之间。
    public var vadSilenceRMSThreshold: Float

    /// 连续静音达到此时长（秒）时，触发提前切窗推理。
    ///
    /// 默认 0.6 秒（待实测）。
    /// 理由：人声交谈中正常的句间或分句停顿通常为 0.5~0.8 秒。0.6 秒停顿通常表示一个完整短句或分句已结束，提前切窗可减少感知延迟。
    public var vadSilenceDurationThreshold: TimeInterval

    /// 待处理音频积压时长上限（秒）。
    ///
    /// 默认 15.0 秒（待实测）。
    /// 理由：当系统负载过高或推理速度低于实时率时，若积压超过 15 秒，实时转写已失去实际交互意义，丢弃最旧音频能帮助引擎迅速跟上当前实时进度。
    public var backlogDropThreshold: TimeInterval

    /// 是否开启窗口内中间推理并输出 volatile（isFinal = false）草稿片段。
    ///
    /// 默认 `false`。
    /// 理由：Whisper 模型属于重量级密集计算，中间推理需要多次对当前窗口累积音频执行前向传播。
    /// 对于低配设备（如 Intel Mac、基础款 Apple Silicon 芯片或使用较大模型时），频繁中间推理会增加 CPU/GPU 负载并引起发热。
    /// 默认关闭以优先保障基础转写的稳定与低负载；高配设备或需要打字机式实时字幕效果的场景可显式开启。
    public var enableInterimResults: Bool

    /// 触发中间推理的累积音频间隔（秒）。
    ///
    /// 默认 1.0 秒（待实测）。
    /// 理由：1.0 秒既能提供感知自然的打字机流式更新（人眼感知延迟 ~1 秒），
    /// 又不至于因过于频繁（如 0.2~0.5s）对 CoreML/ANE 造成极端压力，避免引发推理积压。
    public var interimInterval: TimeInterval

    /// 触发中间推理所需的最小累积音频时长（秒）。
    ///
    /// 默认 0.5 秒（待实测）。
    /// 理由：音频少于 0.5 秒时人声有效信息量极少，容易产生幻觉或识别出错误字符，且无明显交互收益。
    public var minInterimAudioDuration: TimeInterval

    /// 自适应中间推理步长放大系数 `k`（`effectiveInterimInterval = clamp(EMA * k, interimInterval, maxInterimInterval)`）。
    ///
    /// 默认 `1.5`。
    public var interimAdaptiveFactor: Double

    /// 自适应中间推理最大允许间隔（秒），同时作为暂停后的探测间隔。
    ///
    /// 默认 `4.0` 秒。当 `EMA * k > maxInterimInterval` 时暂停常规中间推理，每 `maxInterimInterval` 音频探测一次，
    /// 当 `EMA <= maxInterimInterval / k` 时自动恢复。
    public var maxInterimInterval: TimeInterval

    /// 中间推理耗时指数移动平均（EMA）平滑系数 `alpha`（`0.01 ... 1.0`）。
    ///
    /// 默认 `0.3`。
    public var interimEMAAlpha: Double

    /// 是否启用中文简繁统一（转为简体）。
    /// - nil: 自动模式（根据 ASRConfig.locale 判定，zh-CN / zh 等转为简体，zh-TW / zh-HK 等繁体区域保持原样）；
    /// - true: 强制启用；
    /// - false: 强制关闭。
    public var enableScriptNormalization: Bool?

    /// 是否启用 WhisperKit 词级时间戳（`DecodingOptions.wordTimestamps`）。
    ///
    /// 默认 `true`（待实测）。
    /// 理由：启用后可按词级时间戳精确丢弃落在上一已定稿 `lastFinalEnd` 之前的重叠词，并在窗口尾部 `windowEnd - overlapDuration` 处精确切分定稿与待定稿部分。
    public var enableWordTimestamps: Bool

    /// 模糊重叠对齐时，上一已定稿文本尾部参与比对的最大字符数（N）。
    ///
    /// 默认 30 字（待实测）。
    /// 理由：中文正常语速下 1~2 秒重叠区通常在 5~15 字以内，取尾部 30 字足以覆盖跨窗重叠且保持比对开销极低。
    public var fuzzyOverlapMaxTailLength: Int

    /// 模糊重叠对齐触发裁剪的最小对齐字符数。
    ///
    /// 默认 2 字（待实测）。
    /// 理由：单字重合偶发率高（如「的」「是」），对齐长度小于 2 字时不裁剪以避免误删。
    public var fuzzyOverlapMinMatchLength: Int

    /// 模糊重叠对齐允许的最大归一化编辑距离比例（`editDistance / max(tailLen, prefixLen)`）。
    ///
    /// 默认 0.25（待实测，即每 4 个字允许 1 处替换/插入/删除）。
    /// 理由：重叠区在相邻窗口中常因边界截断或上下文差异出现少量同音字替换或单字增删，0.25 可容忍此类偏差同时防止无关文本误匹配。
    public var fuzzyOverlapMaxEditDistanceRatio: Double

    /// 热词解码提示（`DecodingOptions.promptTokens`）的最大 token 数上限（任务 B-5）。
    ///
    /// 默认 64（合法范围 `0...WhisperHotwordPromptBuilder.maxAllowedPromptTokens`，即 `0...111`，受 WhisperKit 底层 `(Constants.maxTokenContext / 2) - 1 = 111` 约束）。
    /// 理由：Whisper 解码器总上下文窗口为 224 tokens，控制在 64 tokens 以内既可容纳约 15~30 个常见中英文专业术语/人名，
    /// 又能为当前窗口的正文采样保留充裕的 token 空间，并降低过长提示引发模型幻觉或复读的概率。
    public var maxPromptTokens: Int

    /// 带权重的热词列表（可选，与 `ScribeStorage` 的 `hotwords` 表 `word` / `weight` 对应）。
    ///
    /// 当非空时，`WhisperEngine` 按 `weight` 降序排序并在 `maxPromptTokens` 上限内截断；
    /// 若 `ASRConfig.hotwords` 中还有其他未列出的词，则以默认权重 `1.0` 合并参与构建。
    public var weightedHotwords: [WeightedHotword]

    /// 判定模型输出为「复读解码提示内容」的归一化相似度阈值（0.5 ... 1.0，任务 B-5）。
    ///
    /// 默认 0.75（待实测）。
    /// 理由：当音频处于底噪或弱尾音时，Whisper 可能把 `promptTokens` 中的热词清单原样或带少量标点/变体复读出来；
    /// 0.75 可有效拦截整段复读或多热词罗列，同时保留包含单个热词的正常发言。
    public var promptRepetitionSimilarityThreshold: Double

    /// 本地 Whisper 模型缓存根目录（包含 `openai_whisper-*` 子目录）。
    ///
    /// 为 `nil` 时默认使用 `~/Documents/huggingface/models/argmaxinc/whisperkit-coreml`。
    public var modelCacheDirectory: String?

    /// WhisperKit 解码温度回退次数上限（`DecodingOptions.temperatureFallbackCount`）。
    ///
    /// 默认 `nil`，即保持 WhisperKit `DecodingOptions()` 默认值（5 次回退），与 B-8 修改前及 App 默认行为完全一致；
    /// 设为 `0` 时关闭温度回退采样，用于需要确定性复现结果的场景（如评测 `--deterministic`）。
    public var temperatureFallbackCount: Int?

    /// 初始化 Whisper 引擎配置。
    /// - Parameters:
    ///   - windowDuration: 滑动窗口总时长（秒），默认 5.0 秒。
    ///   - overlapDuration: 窗口重叠时长（秒），默认 1.0 秒。
    ///   - vadFrameDuration: VAD 帧长（秒），默认 0.03 秒。
    ///   - vadSilenceRMSThreshold: 静音 RMS 阈值，默认 0.02。
    ///   - vadSilenceDurationThreshold: 连续静音触发提前切窗时长（秒），默认 0.6 秒。
    ///   - backlogDropThreshold: 积压丢弃阈值（秒），默认 15.0 秒。
    ///   - enableInterimResults: 是否开启中间推理输出 volatile 草稿，默认 false。
    ///   - interimInterval: 中间推理触发间隔（秒），默认 1.0 秒。
    ///   - minInterimAudioDuration: 中间推理最小累积音频时长（秒），默认 0.5 秒。
    ///   - interimAdaptiveFactor: 自适应中间推理步长放大系数 `k`，默认 1.5。
    ///   - maxInterimInterval: 自适应中间推理最大允许间隔（秒，也是暂停探测间隔），默认 4.0 秒。
    ///   - interimEMAAlpha: 中间推理耗时 EMA 平滑系数，默认 0.3。
    ///   - enableScriptNormalization: 是否启用简繁归一化至简体（nil 自动，true 开启，false 关闭）。
    ///   - enableWordTimestamps: 是否启用词级时间戳（默认 true，待实测）。
    ///   - fuzzyOverlapMaxTailLength: 模糊重叠比对的尾部最大字符数（默认 30，待实测）。
    ///   - fuzzyOverlapMinMatchLength: 模糊重叠触发裁剪的最小对齐长度（默认 2，待实测）。
    ///   - fuzzyOverlapMaxEditDistanceRatio: 模糊重叠允许的最大归一化编辑距离比例（默认 0.25，待实测）。
    ///   - maxPromptTokens: 热词解码提示的最大 token 数上限（默认 64，自动钳位至 `0...WhisperHotwordPromptBuilder.maxAllowedPromptTokens`）。
    ///   - weightedHotwords: 可选的带权重热词列表（默认空，使用 `ASRConfig.hotwords` 默认权重 1.0）。
    ///   - promptRepetitionSimilarityThreshold: 提示复读检测的相似度阈值（默认 0.75，待实测）。
    ///   - modelCacheDirectory: 可选的本地 Whisper 模型缓存根目录（默认 nil，使用 ~/Documents/huggingface/models/argmaxinc/whisperkit-coreml）。
    ///   - temperatureFallbackCount: 可选的温度回退次数上限（默认 nil，保持 WhisperKit 默认值）。
    public init(
        windowDuration: TimeInterval = 5.0,
        overlapDuration: TimeInterval = 1.0,
        vadFrameDuration: TimeInterval = 0.03,
        vadSilenceRMSThreshold: Float = 0.02,
        vadSilenceDurationThreshold: TimeInterval = 0.6,
        backlogDropThreshold: TimeInterval = 15.0,
        enableInterimResults: Bool = false,
        interimInterval: TimeInterval = 1.0,
        minInterimAudioDuration: TimeInterval = 0.5,
        interimAdaptiveFactor: Double = 1.5,
        maxInterimInterval: TimeInterval = 4.0,
        interimEMAAlpha: Double = 0.3,
        enableScriptNormalization: Bool? = nil,
        enableWordTimestamps: Bool = true,
        fuzzyOverlapMaxTailLength: Int = 30,
        fuzzyOverlapMinMatchLength: Int = 2,
        fuzzyOverlapMaxEditDistanceRatio: Double = 0.25,
        maxPromptTokens: Int = 64,
        weightedHotwords: [WeightedHotword] = [],
        promptRepetitionSimilarityThreshold: Double = 0.75,
        modelCacheDirectory: String? = nil,
        temperatureFallbackCount: Int? = nil
    ) {
        let validWindow = max(0.5, windowDuration)
        let validOverlap = max(0.0, min(overlapDuration, validWindow * 0.8))
        self.windowDuration = validWindow
        self.overlapDuration = validOverlap
        self.vadFrameDuration = max(0.01, vadFrameDuration)
        self.vadSilenceRMSThreshold = max(0.0001, vadSilenceRMSThreshold)
        self.vadSilenceDurationThreshold = max(0.1, vadSilenceDurationThreshold)
        self.backlogDropThreshold = max(validWindow, backlogDropThreshold)
        self.enableInterimResults = enableInterimResults
        let validInterimInterval = max(0.2, interimInterval)
        self.interimInterval = validInterimInterval
        self.minInterimAudioDuration = max(0.1, minInterimAudioDuration)
        self.interimAdaptiveFactor = max(1.0, interimAdaptiveFactor)
        self.maxInterimInterval = max(validInterimInterval, maxInterimInterval)
        self.interimEMAAlpha = max(0.01, min(1.0, interimEMAAlpha))
        self.enableScriptNormalization = enableScriptNormalization
        self.enableWordTimestamps = enableWordTimestamps
        self.fuzzyOverlapMaxTailLength = max(2, fuzzyOverlapMaxTailLength)
        self.fuzzyOverlapMinMatchLength = max(1, fuzzyOverlapMinMatchLength)
        self.fuzzyOverlapMaxEditDistanceRatio = max(0.0, min(1.0, fuzzyOverlapMaxEditDistanceRatio))
        self.maxPromptTokens = min(max(0, maxPromptTokens), WhisperHotwordPromptBuilder.maxAllowedPromptTokens)
        self.weightedHotwords = weightedHotwords
        self.promptRepetitionSimilarityThreshold = max(0.5, min(1.0, promptRepetitionSimilarityThreshold))
        self.modelCacheDirectory = modelCacheDirectory
        self.temperatureFallbackCount = temperatureFallbackCount.map { max(0, $0) }
    }

    /// 滑动窗口步长（秒）= 窗口总时长 - 重叠时长。
    public var stepDuration: TimeInterval {
        max(0.1, windowDuration - overlapDuration)
    }
}
