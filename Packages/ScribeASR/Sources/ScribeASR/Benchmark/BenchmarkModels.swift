import Foundation

/// 单次重复评测的明细结果（用于 `--repeat N`）。
public struct BenchmarkRunResult: Codable, Sendable, Equatable {
    /// 第几次运行（从 1 开始）
    public let runIndex: Int
    /// 处理耗时（秒）
    public let processingDurationSec: Double
    /// 实时率 RTF
    public let rtf: Double
    /// 首个 volatile 延迟（秒）
    public let firstVolatileLatencySec: Double?
    /// 首个 final 延迟（秒）
    public let firstFinalLatencySec: Double?
    /// 字错率详细计算结果
    public let cerResult: CERResult?
    /// 产生的 final 片段数量
    public let finalSegmentsCount: Int
    /// 积压丢弃总时长（秒）
    public let backlogDroppedDurationSec: Double
    /// 积压丢弃次数
    public let backlogDropCount: Int
    /// 窗口推理次数
    public let inferenceCallCount: Int
    /// 窗口推理累计耗时（秒）
    public let totalInferenceDurationSec: Double
    /// 是否因推理过慢关闭了中间推理
    public let interimDegraded: Bool
    /// 中间推理调用次数
    public let interimCallCount: Int
    /// 中间推理平均耗时（秒）
    public let averageInterimInferenceSec: Double
    /// 自适应有效中间推理间隔均值（秒）
    public let averageEffectiveInterimIntervalSec: Double
    /// 中间推理暂停次数
    public let interimPauseCount: Int
    /// 晚到被丢弃的中间推理次数
    public let staleInterimDropped: Int

    public init(
        runIndex: Int,
        processingDurationSec: Double,
        rtf: Double,
        firstVolatileLatencySec: Double? = nil,
        firstFinalLatencySec: Double? = nil,
        cerResult: CERResult? = nil,
        finalSegmentsCount: Int = 0,
        backlogDroppedDurationSec: Double = 0.0,
        backlogDropCount: Int = 0,
        inferenceCallCount: Int = 0,
        totalInferenceDurationSec: Double = 0.0,
        interimDegraded: Bool = false,
        interimCallCount: Int = 0,
        averageInterimInferenceSec: Double = 0.0,
        averageEffectiveInterimIntervalSec: Double = 0.0,
        interimPauseCount: Int = 0,
        staleInterimDropped: Int = 0
    ) {
        self.runIndex = runIndex
        self.processingDurationSec = processingDurationSec
        self.rtf = rtf
        self.firstVolatileLatencySec = firstVolatileLatencySec
        self.firstFinalLatencySec = firstFinalLatencySec
        self.cerResult = cerResult
        self.finalSegmentsCount = finalSegmentsCount
        self.backlogDroppedDurationSec = backlogDroppedDurationSec
        self.backlogDropCount = backlogDropCount
        self.inferenceCallCount = inferenceCallCount
        self.totalInferenceDurationSec = totalInferenceDurationSec
        self.interimDegraded = interimDegraded
        self.interimCallCount = interimCallCount
        self.averageInterimInferenceSec = averageInterimInferenceSec
        self.averageEffectiveInterimIntervalSec = averageEffectiveInterimIntervalSec
        self.interimPauseCount = interimPauseCount
        self.staleInterimDropped = staleInterimDropped
    }
}

/// 单个素材在指定引擎下的评测数据。
public struct BenchmarkItemResult: Codable, Sendable {
    /// 素材 ID（如 meeting-01）
    public let id: String
    /// 场景标签（如 meeting, video, bgm, mixed, names）
    public let scene: String
    /// 测试的引擎标识（"whisper" 或 "appleSpeech"）
    public let engine: String
    /// Whisper 模型名（如 "openai_whisper-tiny"），AppleSpeech 时为 nil
    public let model: String?
    /// 音频时长（秒）
    public let audioDurationSec: Double
    /// 处理耗时（秒）
    public let processingDurationSec: Double
    /// 实时率 RTF = processingDurationSec / audioDurationSec
    public let rtf: Double
    /// 首个 volatile（草稿）到达延迟（秒，相对音频起始点）
    public let firstVolatileLatencySec: Double?
    /// 首个 isFinal == true 片段到达延迟（秒，相对音频起始点）
    public let firstFinalLatencySec: Double?
    /// 字错率详细计算结果
    public let cerResult: CERResult?
    /// 产生的 final 片段数量
    public let finalSegmentsCount: Int
    /// final 片段平均生成间隔（秒）
    public let meanFinalIntervalSec: Double?
    /// final 片段生成间隔中位数 P50（秒）
    public let p50FinalIntervalSec: Double?
    /// final 片段生成间隔 95 分位数 P95（秒）
    public let p95FinalIntervalSec: Double?
    /// 内存峰值（MB，可选）
    public let peakMemoryMB: Double?
    /// 本次评测是否启用了热词注入（任务 B-5）
    public let hotwordsEnabled: Bool
    /// 本次评测注入的热词列表（任务 B-5）
    public let appliedHotwords: [String]
    /// 本次评测是否对 AppleSpeech 启用了实验性 AnalysisContext.contextualStrings（旧报告缺省为 false）
    public let appleContextualStrings: Bool
    /// 积压丢弃总时长（秒，仅 Whisper 诊断字段，旧报告缺省为 0）
    public let backlogDroppedDurationSec: Double
    /// 积压丢弃次数（仅 Whisper 诊断字段，旧报告缺省为 0）
    public let backlogDropCount: Int
    /// 窗口推理次数（仅 Whisper 诊断字段，旧报告缺省为 0）
    public let inferenceCallCount: Int
    /// 窗口推理累计耗时（秒，仅 Whisper 诊断字段，旧报告缺省为 0）
    public let totalInferenceDurationSec: Double
    /// 本次评测中是否因推理过慢关闭了中间推理（仅 Whisper 诊断字段，旧报告缺省为 false）
    public let interimDegraded: Bool
    /// 中间推理调用次数（仅 Whisper 诊断字段，旧报告缺省为 0）
    public let interimCallCount: Int
    /// 中间推理平均耗时（秒，仅 Whisper 诊断字段，旧报告缺省为 0）
    public let averageInterimInferenceSec: Double
    /// 自适应有效中间推理间隔均值（秒，仅 Whisper 诊断字段，旧报告缺省为 0）
    public let averageEffectiveInterimIntervalSec: Double
    /// 中间推理暂停次数（仅 Whisper 诊断字段，旧报告缺省为 0）
    public let interimPauseCount: Int
    /// 晚到被丢弃的中间推理次数（仅 Whisper 诊断字段，旧报告缺省为 0）
    public let staleInterimDropped: Int
    /// 重复评测次数（默认 1，旧报告缺省为 1）
    public let repeatCount: Int
    /// 多次重复评测的 CER 均值（单次时等于 `cerResult?.cer`）
    public let cerMean: Double?
    /// 多次重复评测的 CER 最小值
    public let cerMin: Double?
    /// 多次重复评测的 CER 最大值
    public let cerMax: Double?
    /// 多次重复评测的每次运行明细（`repeatCount > 1` 时填充）
    public let repeatRuns: [BenchmarkRunResult]?
    /// 评测状态："tested", "untested", "missing_audio"
    public let status: String
    /// 备注或错误说明
    public let notes: String?

    public init(
        id: String,
        scene: String,
        engine: String,
        model: String? = nil,
        audioDurationSec: Double = 0.0,
        processingDurationSec: Double = 0.0,
        rtf: Double = 0.0,
        firstVolatileLatencySec: Double? = nil,
        firstFinalLatencySec: Double? = nil,
        cerResult: CERResult? = nil,
        finalSegmentsCount: Int = 0,
        meanFinalIntervalSec: Double? = nil,
        p50FinalIntervalSec: Double? = nil,
        p95FinalIntervalSec: Double? = nil,
        peakMemoryMB: Double? = nil,
        hotwordsEnabled: Bool = false,
        appliedHotwords: [String] = [],
        appleContextualStrings: Bool = false,
        backlogDroppedDurationSec: Double = 0.0,
        backlogDropCount: Int = 0,
        inferenceCallCount: Int = 0,
        totalInferenceDurationSec: Double = 0.0,
        interimDegraded: Bool = false,
        interimCallCount: Int = 0,
        averageInterimInferenceSec: Double = 0.0,
        averageEffectiveInterimIntervalSec: Double = 0.0,
        interimPauseCount: Int = 0,
        staleInterimDropped: Int = 0,
        repeatCount: Int = 1,
        cerMean: Double? = nil,
        cerMin: Double? = nil,
        cerMax: Double? = nil,
        repeatRuns: [BenchmarkRunResult]? = nil,
        status: String = "untested",
        notes: String? = nil
    ) {
        self.id = id
        self.scene = scene
        self.engine = engine
        self.model = model
        self.audioDurationSec = audioDurationSec
        self.processingDurationSec = processingDurationSec
        self.rtf = rtf
        self.firstVolatileLatencySec = firstVolatileLatencySec
        self.firstFinalLatencySec = firstFinalLatencySec
        self.cerResult = cerResult
        self.finalSegmentsCount = finalSegmentsCount
        self.meanFinalIntervalSec = meanFinalIntervalSec
        self.p50FinalIntervalSec = p50FinalIntervalSec
        self.p95FinalIntervalSec = p95FinalIntervalSec
        self.peakMemoryMB = peakMemoryMB
        self.hotwordsEnabled = hotwordsEnabled
        self.appliedHotwords = appliedHotwords
        self.appleContextualStrings = appleContextualStrings
        self.backlogDroppedDurationSec = backlogDroppedDurationSec
        self.backlogDropCount = backlogDropCount
        self.inferenceCallCount = inferenceCallCount
        self.totalInferenceDurationSec = totalInferenceDurationSec
        self.interimDegraded = interimDegraded
        self.interimCallCount = interimCallCount
        self.averageInterimInferenceSec = averageInterimInferenceSec
        self.averageEffectiveInterimIntervalSec = averageEffectiveInterimIntervalSec
        self.interimPauseCount = interimPauseCount
        self.staleInterimDropped = staleInterimDropped
        self.repeatCount = max(1, repeatCount)
        self.cerMean = cerMean ?? cerResult?.cer
        self.cerMin = cerMin ?? cerResult?.cer
        self.cerMax = cerMax ?? cerResult?.cer
        self.repeatRuns = repeatRuns
        self.status = status
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.scene = try container.decode(String.self, forKey: .scene)
        self.engine = try container.decode(String.self, forKey: .engine)
        self.model = try container.decodeIfPresent(String.self, forKey: .model)
        self.audioDurationSec = try container.decodeIfPresent(Double.self, forKey: .audioDurationSec) ?? 0.0
        self.processingDurationSec = try container.decodeIfPresent(Double.self, forKey: .processingDurationSec) ?? 0.0
        self.rtf = try container.decodeIfPresent(Double.self, forKey: .rtf) ?? 0.0
        self.firstVolatileLatencySec = try container.decodeIfPresent(Double.self, forKey: .firstVolatileLatencySec)
        self.firstFinalLatencySec = try container.decodeIfPresent(Double.self, forKey: .firstFinalLatencySec)
        self.cerResult = try container.decodeIfPresent(CERResult.self, forKey: .cerResult)
        self.finalSegmentsCount = try container.decodeIfPresent(Int.self, forKey: .finalSegmentsCount) ?? 0
        self.meanFinalIntervalSec = try container.decodeIfPresent(Double.self, forKey: .meanFinalIntervalSec)
        self.p50FinalIntervalSec = try container.decodeIfPresent(Double.self, forKey: .p50FinalIntervalSec)
        self.p95FinalIntervalSec = try container.decodeIfPresent(Double.self, forKey: .p95FinalIntervalSec)
        self.peakMemoryMB = try container.decodeIfPresent(Double.self, forKey: .peakMemoryMB)
        self.hotwordsEnabled = try container.decodeIfPresent(Bool.self, forKey: .hotwordsEnabled) ?? false
        self.appliedHotwords = try container.decodeIfPresent([String].self, forKey: .appliedHotwords) ?? []
        self.appleContextualStrings = try container.decodeIfPresent(Bool.self, forKey: .appleContextualStrings) ?? false
        self.backlogDroppedDurationSec = try container.decodeIfPresent(Double.self, forKey: .backlogDroppedDurationSec) ?? 0.0
        self.backlogDropCount = try container.decodeIfPresent(Int.self, forKey: .backlogDropCount) ?? 0
        self.inferenceCallCount = try container.decodeIfPresent(Int.self, forKey: .inferenceCallCount) ?? 0
        self.totalInferenceDurationSec = try container.decodeIfPresent(Double.self, forKey: .totalInferenceDurationSec) ?? 0.0
        self.interimDegraded = try container.decodeIfPresent(Bool.self, forKey: .interimDegraded) ?? false
        self.interimCallCount = try container.decodeIfPresent(Int.self, forKey: .interimCallCount) ?? 0
        self.averageInterimInferenceSec = try container.decodeIfPresent(Double.self, forKey: .averageInterimInferenceSec) ?? 0.0
        self.averageEffectiveInterimIntervalSec = try container.decodeIfPresent(Double.self, forKey: .averageEffectiveInterimIntervalSec) ?? 0.0
        self.interimPauseCount = try container.decodeIfPresent(Int.self, forKey: .interimPauseCount) ?? 0
        self.staleInterimDropped = try container.decodeIfPresent(Int.self, forKey: .staleInterimDropped) ?? 0
        self.repeatCount = try container.decodeIfPresent(Int.self, forKey: .repeatCount) ?? 1
        self.cerMean = try container.decodeIfPresent(Double.self, forKey: .cerMean) ?? self.cerResult?.cer
        self.cerMin = try container.decodeIfPresent(Double.self, forKey: .cerMin) ?? self.cerResult?.cer
        self.cerMax = try container.decodeIfPresent(Double.self, forKey: .cerMax) ?? self.cerResult?.cer
        self.repeatRuns = try container.decodeIfPresent([BenchmarkRunResult].self, forKey: .repeatRuns)
        self.status = try container.decode(String.self, forKey: .status)
        self.notes = try container.decodeIfPresent(String.self, forKey: .notes)
    }
}

/// 场景聚合统计指标。
public struct SceneAggregateResult: Codable, Sendable {
    public let scene: String
    public let engine: String
    public let model: String?
    public let sampleCount: Int
    public let testedCount: Int
    public let averageCER: Double?
    public let averageRTF: Double?
    public let averageFirstVolatileLatencySec: Double?
    public let averageFirstFinalLatencySec: Double?
    public let averageFinalIntervalSec: Double?

    public init(
        scene: String,
        engine: String,
        model: String? = nil,
        sampleCount: Int = 0,
        testedCount: Int = 0,
        averageCER: Double? = nil,
        averageRTF: Double? = nil,
        averageFirstVolatileLatencySec: Double? = nil,
        averageFirstFinalLatencySec: Double? = nil,
        averageFinalIntervalSec: Double? = nil
    ) {
        self.scene = scene
        self.engine = engine
        self.model = model
        self.sampleCount = sampleCount
        self.testedCount = testedCount
        self.averageCER = averageCER
        self.averageRTF = averageRTF
        self.averageFirstVolatileLatencySec = averageFirstVolatileLatencySec
        self.averageFirstFinalLatencySec = averageFirstFinalLatencySec
        self.averageFinalIntervalSec = averageFinalIntervalSec
    }
}

/// 0-4 完整评测报告。
public struct BenchmarkReport: Codable, Sendable {
    public let timestamp: String
    public let hardware: String
    public let osVersion: String
    public let xcodeVersion: String
    public let whisperKitVersion: String
    /// 本次评测是否开启了热词注入开关（任务 B-5）
    public let hotwordsEnabled: Bool
    /// 本次评测全局配置的热词列表（任务 B-5）
    public let configuredHotwords: [String]
    /// 本次评测是否启用了数字规范化（默认 true；历史报告缺省为 false）
    public let numberNormalization: Bool
    /// 每条素材的重复评测次数（默认 1；历史报告缺省为 1）
    public let repeatCount: Int
    /// 是否启用了确定性模式（关闭 Whisper 温度回退采样；历史报告缺省为 false）
    public let deterministic: Bool
    public let items: [BenchmarkItemResult]
    public let sceneSummaries: [SceneAggregateResult]
    public let isDryRunOrUntested: Bool
    public let notes: String?

    public init(
        timestamp: String,
        hardware: String,
        osVersion: String,
        xcodeVersion: String,
        whisperKitVersion: String,
        hotwordsEnabled: Bool = false,
        configuredHotwords: [String] = [],
        numberNormalization: Bool = true,
        repeatCount: Int = 1,
        deterministic: Bool = false,
        items: [BenchmarkItemResult],
        sceneSummaries: [SceneAggregateResult],
        isDryRunOrUntested: Bool,
        notes: String? = nil
    ) {
        self.timestamp = timestamp
        self.hardware = hardware
        self.osVersion = osVersion
        self.xcodeVersion = xcodeVersion
        self.whisperKitVersion = whisperKitVersion
        self.hotwordsEnabled = hotwordsEnabled
        self.configuredHotwords = configuredHotwords
        self.numberNormalization = numberNormalization
        self.repeatCount = max(1, repeatCount)
        self.deterministic = deterministic
        self.items = items
        self.sceneSummaries = sceneSummaries
        self.isDryRunOrUntested = isDryRunOrUntested
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.timestamp = try container.decode(String.self, forKey: .timestamp)
        self.hardware = try container.decode(String.self, forKey: .hardware)
        self.osVersion = try container.decode(String.self, forKey: .osVersion)
        self.xcodeVersion = try container.decode(String.self, forKey: .xcodeVersion)
        self.whisperKitVersion = try container.decode(String.self, forKey: .whisperKitVersion)
        self.hotwordsEnabled = try container.decodeIfPresent(Bool.self, forKey: .hotwordsEnabled) ?? false
        self.configuredHotwords = try container.decodeIfPresent([String].self, forKey: .configuredHotwords) ?? []
        self.numberNormalization = try container.decodeIfPresent(Bool.self, forKey: .numberNormalization) ?? false
        self.repeatCount = try container.decodeIfPresent(Int.self, forKey: .repeatCount) ?? 1
        self.deterministic = try container.decodeIfPresent(Bool.self, forKey: .deterministic) ?? false
        self.items = try container.decode([BenchmarkItemResult].self, forKey: .items)
        self.sceneSummaries = try container.decode([SceneAggregateResult].self, forKey: .sceneSummaries)
        self.isDryRunOrUntested = try container.decode(Bool.self, forKey: .isDryRunOrUntested)
        self.notes = try container.decodeIfPresent(String.self, forKey: .notes)
    }
}
