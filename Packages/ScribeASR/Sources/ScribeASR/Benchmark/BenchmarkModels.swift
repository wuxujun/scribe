import Foundation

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
        self.status = status
        self.notes = notes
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
        self.items = items
        self.sceneSummaries = sceneSummaries
        self.isDryRunOrUntested = isDryRunOrUntested
        self.notes = notes
    }
}
