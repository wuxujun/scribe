import Accelerate
import AVFoundation
import Foundation
import os
import ScribeCore
import WhisperKit

/// Whisper 转写后端协议，解耦具体 WhisperKit 实例以支持测试注入与 Mock。
public protocol WhisperTranscribing: AnyObject, Sendable {
    /// 当前后端关联的 `WhisperTokenizer`（用于将 `ASRConfig.hotwords` 编码为 `DecodingOptions.promptTokens`）。
    var tokenizer: (any WhisperTokenizer)? { get }

    /// 对给定的浮点采样数组进行转写。
    /// - Parameters:
    ///   - audioArray: 16 kHz 单声道 Float32 采样数组。
    ///   - decodeOptions: 解码参数配置（语言、温度、特殊 token 过滤、`promptTokens` 等）。
    /// - Returns: 转写结果列表。
    func transcribe(
        audioArray: [Float],
        decodeOptions: DecodingOptions?
    ) async throws -> [TranscriptionResult]
}

public extension WhisperTranscribing {
    var tokenizer: (any WhisperTokenizer)? { nil }
}

/// 默认的 WhisperKit 后端封装。
public final class WhisperKitBackend: WhisperTranscribing, @unchecked Sendable {
    /// 底层持有的 WhisperKit 实例。
    public let whisperKit: WhisperKit

    /// 当前已加载模型的 `WhisperTokenizer`。
    public var tokenizer: (any WhisperTokenizer)? {
        whisperKit.tokenizer
    }

    /// 使用现有的 WhisperKit 实例初始化后端。
    /// - Parameter whisperKit: 已初始化的 WhisperKit 实例。
    public init(whisperKit: WhisperKit) {
        self.whisperKit = whisperKit
    }

    /// 执行转写请求。
    /// - Parameters:
    ///   - audioArray: 16 kHz Float32 采样数组。
    ///   - decodeOptions: 解码选项。
    /// - Returns: WhisperKit 输出的转写结果数组。
    public func transcribe(
        audioArray: [Float],
        decodeOptions: DecodingOptions?
    ) async throws -> [TranscriptionResult] {
        try await whisperKit.transcribe(
            audioArray: audioArray,
            decodeOptions: decodeOptions,
            callback: nil
        )
    }
}

/// 本地 Whisper 语音转写引擎（基于 WhisperKit）。
///
/// 实现 `Transcriber` 协议，提供：
/// 1. 滑动窗口：默认约 5.0 秒窗口、1.0 秒重叠（步长 4.0 秒），窗口起点准确换算为相对 sessionOrigin 的秒数；
/// 2. 能量 VAD：按 30 ms 帧计算 RMS 能量，连续静音超过 0.6 秒时提前切窗并推理，整窗静音跳过模型推理；
/// 3. 跨窗重叠防重（三层协同）：
///    - 窗口尾部不定稿：非结束窗口仅把 `end <= windowEnd - overlapDuration` 的内容定稿为 final，尾部重叠区留给下一窗口（开启中间推理时沿用同一 id 输出 volatile）；`finish()` 时最后一窗整窗定稿；
///    - 词级时间戳裁剪：启用 `wordTimestamps` 时按词在安全边界切分，下一窗口直接丢弃 `start < lastFinalEnd` 的词；
///    - 文本模糊对齐兜底：在上一已定稿文本尾部与新片段头部之间执行归一化编辑距离对齐，过滤残留重复并保证时间戳单调不减；
/// 4. 积压丢弃：当待处理音频积压超过阈值（默认 15 秒）时丢弃最旧音频并使用 `os.Logger` 限频记录；`feed` 保持非阻塞；
/// 5. 稳定进度与 final 输出间隔：
///    - 连续讲话时：输出间隔约为 `(windowDuration - overlapDuration) + 推理延迟 ≈ 4.0s + 0.2s = 4.2s`（未实测端到端长会议，写「未实测」）；
///    - 有停顿时：停顿达 0.6 秒时提前切窗，输出间隔约为 `(语音时长 + 0.6s) + 推理延迟 ≈ 1.5s ~ 3.5s`；
///    - 静音时：整窗不调用模型，无 final 输出；
///    - **C-2 校准建议**：C-2 的 `silenceTimeout` 判定单路沉默时，建议设置为不低于 5.0 秒（推荐 5.0 ~ 5.5 秒），以避免连续说话时在 4.0 秒滑动窗口推理结果返回前被误判为沉默。
public final class WhisperEngine: Transcriber, @unchecked Sendable {
    /// 模型加载配置解析结果（决定传给 WhisperKit 的 model 名称或本地 modelFolder）。
    public struct ResolvedModelConfiguration: Sendable, Equatable {
        /// 需从远端解析下载的模型名（若已命中本地缓存或显式指定 `modelFolder`，则为 `nil`）。
        public let modelName: String?
        /// 本地已有 CoreML 模型目录路径（命中本地缓存或显式指定时非 `nil`）。
        public let modelFolder: String?

        public init(modelName: String?, modelFolder: String?) {
            self.modelName = modelName
            self.modelFolder = modelFolder
        }
    }

    /// 未显式指定模型名时使用的默认 Whisper 模型名称。
    public static let defaultModelName = "openai_whisper-base"

    /// 后端创建闭包类型（主要用于单元测试注入初始化失败或验证解析后的模型参数）。
    public typealias BackendFactory = @Sendable (_ model: String?, _ modelFolder: String?) async throws -> any WhisperTranscribing

    /// ASR 配置（包含语言、热词、引擎种类、说话方）。
    public let config: ASRConfig
    /// 指定加载的 Whisper 模型名称（如 "openai_whisper-base"）。为 nil 时使用默认模型 `WhisperEngine.defaultModelName`。
    public let modelName: String?
    /// 本地已有 CoreML 模型目录路径。为 nil 时根据 modelName 自动查找或下载。
    public let modelFolder: String?
    /// 时间戳转换器，负责将 mach absolute time ticks 换算为秒。
    public let timeConverter: TimeConverter
    /// 内部音频缓冲容量上限（单位为 buffer 数，默认 1000 约对应 20~30 秒音频）。
    public let bufferLimit: Int
    /// 运行参数配置（窗口、VAD、积压阈值等）。
    public let options: WhisperEngineOptions
    /// 简繁文字规范化器。
    public let scriptNormalizer: any ChineseScriptNormalizing

    /// 成功入队待处理的音频 buffer 计数（用于可观测性与测试验证）。
    public private(set) var enqueuedBufferCount: Int = 0
    /// 因队列满、引擎未启动或已结束而被丢弃的音频 buffer 计数。
    public private(set) var droppedBufferCount: Int = 0

    /// 输出的文字片段流。
    ///
    /// 缓冲策略说明：
    /// `segments` 输出流保持无界缓冲（默认 policy）。
    /// 理由：Segment 片段生成频率较低（通常数秒才产生一条），数据量极小（仅包含短文本和时间戳元数据），
    /// 且属于绝对不可丢弃的最终业务数据，下游消费者（如 SessionManager/SegmentMerger）必须完整接收，因此不得进行丢弃截断。
    public var segments: AsyncThrowingStream<Segment, Error> {
        _segmentsStream
    }

    private let _segmentsStream: AsyncThrowingStream<Segment, Error>
    private let _segmentsContinuation: AsyncThrowingStream<Segment, Error>.Continuation

    private let postProcessLock = NSLock()
    private let stateLock = NSLock()
    private let inferenceGate = WhisperInferenceGate()
    private var isStarted = false
    private var isFinished = false
    private var sessionOrigin: UInt64 = 0

    private var bufferStreamContinuation: AsyncStream<TimedBuffer>.Continuation?
    private var processingTask: Task<Void, Never>?
    private var inFlightInterimTask: Task<Void, Never>?
    private var isInterimInFlight = false
    private var windowGeneration: UInt64 = 0
    private var backend: (any WhisperTranscribing)?
    private let backendFactory: BackendFactory?
    private let audioConverter = AudioConverter(targetFormat: AudioConverter.standard16kMonoFloat32)
    private let deduplicator: TextOverlapDeduplicator
    private let idTracker = SegmentIdTracker()
    private var emittedFinalIds: Set<UUID> = []
    private var pendingDeferredCandidates: [Segment] = []

    private let logger = Logger(subsystem: "com.scribe.asr", category: "WhisperEngine")
    private var lastDropLogHostTime: UInt64 = 0
    private var lastBacklogLogHostTime: UInt64 = 0

    private var interimEMAInferenceSec: Double?
    private var effectiveInterimIntervalSec: TimeInterval = 1.0
    private var _lastInferenceDurationSec: TimeInterval = 0.0
    private var _isInterimDegradedDueToSlowInference: Bool = false
    private var _wasInterimDegradedDueToSlowInference: Bool = false
    private var _inferenceCallCount: Int = 0
    private var _totalInferenceDurationSec: TimeInterval = 0.0
    private var _droppedPromptRepetitionCount: Int = 0
    private var _interimCallCount: Int = 0
    private var _totalInterimInferenceSec: TimeInterval = 0.0
    private var _totalEffectiveInterimIntervalSec: TimeInterval = 0.0
    private var _interimPauseCount: Int = 0
    private var _staleInterimDropped: Int = 0

    /// 最近一次模型推理的耗时（秒）。
    public var lastInferenceDurationSec: TimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastInferenceDurationSec
    }
    /// 是否因推理过慢而暂停常规中间推理（暂停期间每 `maxInterimInterval` 音频探测一次）。
    public var isInterimDegradedDueToSlowInference: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isInterimDegradedDueToSlowInference
    }
    /// 本次会话是否曾因推理过慢而触发中间推理暂停（用于诊断）。
    public var wasInterimDegradedDueToSlowInference: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _wasInterimDegradedDueToSlowInference
    }
    /// 积压丢弃总时长（秒，仅在积压超过 `backlogDropThreshold` 时累计）。
    public private(set) var backlogDroppedDurationSec: TimeInterval = 0.0
    /// 积压丢弃次数（仅在积压超过 `backlogDropThreshold` 时累计）。
    public private(set) var backlogDropCount: Int = 0
    /// 窗口推理调用总次数（含 final 与 interim）。
    public var inferenceCallCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _inferenceCallCount
    }
    /// 窗口推理累计耗时（秒，含 final 与 interim）。
    public var totalInferenceDurationSec: TimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _totalInferenceDurationSec
    }
    /// 因输出与热词解码提示高度重合（复读提示幻觉）而被丢弃的片段计数（任务 B-5）。
    public var droppedPromptRepetitionCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _droppedPromptRepetitionCount
    }
    /// 中间推理调用总次数。
    public var interimCallCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _interimCallCount
    }
    /// 中间推理平均耗时（秒）。
    public var averageInterimInferenceSec: TimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard _interimCallCount > 0 else { return 0.0 }
        return _totalInterimInferenceSec / Double(_interimCallCount)
    }
    /// 自适应有效中间推理间隔均值（秒）。
    public var averageEffectiveInterimIntervalSec: TimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard _interimCallCount > 0 else { return 0.0 }
        return _totalEffectiveInterimIntervalSec / Double(_interimCallCount)
    }
    /// 中间推理因过慢触发暂停的次数。
    public var interimPauseCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _interimPauseCount
    }
    /// 因晚到（generation 过期、时间落在已定稿区间或同 id final→volatile 回退）被丢弃的中间推理计数。
    public var staleInterimDropped: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _staleInterimDropped
    }
    /// 当前自适应有效中间推理间隔（秒）。
    public var effectiveInterimInterval: TimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        return effectiveInterimIntervalSec
    }
    /// 当前会话实际生效的热词解码提示构建结果（用于诊断与测试验证）。
    public private(set) var activePromptBuildResult: WhisperHotwordPromptBuilder.BuildResult?

    private var queuedInStreamDurationSec: TimeInterval = 0.0
    private var accumulatedDurationSec: TimeInterval = 0.0

    /// 当前待处理音频总时长（秒，含已入队待消费的 buffer 与已累积待切窗的采样）。
    public var pendingAudioDurationSec: TimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        return queuedInStreamDurationSec + accumulatedDurationSec
    }

    /// 创建 Whisper 引擎实例。
    /// - Parameters:
    ///   - config: ASR 配置（包含语言、热词、引擎种类、说话方）。
    ///   - modelName: Whisper 模型名（如 "openai_whisper-base"），为 nil 时使用默认模型 `WhisperEngine.defaultModelName`。
    ///   - modelFolder: 本地已有 CoreML 模型目录路径（为 nil 时从 Hub 下载）。
    ///   - backend: 可选的转写后端，主要用于单元测试注入 Mock。
    ///   - timeConverter: 时间戳转换器。
    ///   - bufferLimit: 内部音频缓冲容量上限，默认为 1000（约 30 秒音频）。
    ///   - options: 运行参数配置（窗口时长、重叠、VAD 等）。
    ///   - scriptNormalizer: 可选的简繁规范化器（nil 时根据 options 或 config.locale 自动配置）。
    ///   - backendFactory: 可选的异步后端构造闭包，主要用于单元测试注入初始化异常或校验解析路径。
    public init(
        config: ASRConfig,
        modelName: String? = nil,
        modelFolder: String? = nil,
        backend: (any WhisperTranscribing)? = nil,
        timeConverter: TimeConverter = TimeConverter(),
        bufferLimit: Int = 1000,
        options: WhisperEngineOptions = WhisperEngineOptions(),
        scriptNormalizer: (any ChineseScriptNormalizing)? = nil,
        backendFactory: BackendFactory? = nil
    ) {
        self.config = config
        self.modelName = modelName
        self.modelFolder = modelFolder
        self.backend = backend
        self.backendFactory = backendFactory
        self.timeConverter = timeConverter
        self.bufferLimit = max(1, bufferLimit)
        self.options = options
        self.effectiveInterimIntervalSec = options.interimInterval
        self.deduplicator = TextOverlapDeduplicator(
            maxTailCompareLength: options.fuzzyOverlapMaxTailLength,
            minFuzzyOverlapLength: options.fuzzyOverlapMinMatchLength,
            maxEditDistanceRatio: options.fuzzyOverlapMaxEditDistanceRatio
        )

        let shouldNormalize = options.enableScriptNormalization ?? ChineseScriptNormalizer.shouldNormalize(for: config.locale)
        self.scriptNormalizer = scriptNormalizer ?? ChineseScriptNormalizer(isEnabled: shouldNormalize)

        var continuation: AsyncThrowingStream<Segment, Error>.Continuation!
        self._segmentsStream = AsyncThrowingStream<Segment, Error> { c in
            continuation = c
        }
        self._segmentsContinuation = continuation
    }

    // MARK: - 同步状态管理方法

    private func syncMarkStarted(sessionOrigin: UInt64) throws {
        postProcessLock.lock()
        defer { postProcessLock.unlock() }
        stateLock.lock()
        defer { stateLock.unlock() }
        if isStarted {
            throw ScribeError.underlying("WhisperEngine already started")
        }
        if isFinished {
            throw ScribeError.underlying("WhisperEngine has already finished")
        }
        self.sessionOrigin = sessionOrigin
        self.isStarted = true
        self.windowGeneration = 0
        self.isInterimInFlight = false
        self.inFlightInterimTask = nil
        self.interimEMAInferenceSec = nil
        self.effectiveInterimIntervalSec = options.interimInterval
        self.deduplicator.reset()
        self.idTracker.reset()
        self.emittedFinalIds.removeAll(keepingCapacity: false)
        self.pendingDeferredCandidates.removeAll(keepingCapacity: false)
    }

    private func syncBumpWindowGeneration() {
        stateLock.lock()
        defer { stateLock.unlock() }
        windowGeneration &+= 1
    }

    private func syncCurrentInterimTriggerState() -> (interval: TimeInterval, isInFlight: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let interval = _isInterimDegradedDueToSlowInference ? options.maxInterimInterval : effectiveInterimIntervalSec
        return (interval, isInterimInFlight)
    }

    private func syncTryBeginInterimTask() -> UInt64? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isStarted, !isFinished, !isInterimInFlight else { return nil }
        isInterimInFlight = true
        return windowGeneration
    }

    private func syncStoreInFlightInterimTask(_ task: Task<Void, Never>) {
        stateLock.lock()
        let shouldCancel = isFinished || !isStarted
        if !shouldCancel {
            inFlightInterimTask = task
        }
        stateLock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    private func syncClearInterimInFlight() {
        stateLock.lock()
        defer { stateLock.unlock() }
        isInterimInFlight = false
        inFlightInterimTask = nil
    }

    private func syncTakeInFlightInterimTask() -> Task<Void, Never>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let task = inFlightInterimTask
        inFlightInterimTask = nil
        isInterimInFlight = false
        return task
    }

    private func cancelAndAwaitInFlightInterim() async {
        if let task = syncTakeInFlightInterimTask() {
            task.cancel()
            await task.value
        }
    }

    private func syncRecordFinalInferenceCompletion(durationSec: TimeInterval) {
        stateLock.lock()
        defer { stateLock.unlock() }
        _lastInferenceDurationSec = durationSec
        _inferenceCallCount += 1
        _totalInferenceDurationSec += durationSec
    }

    func syncRecordInterimInferenceCompletion(durationSec: TimeInterval, usedEffectiveInterval: TimeInterval) {
        stateLock.lock()
        defer { stateLock.unlock() }

        _lastInferenceDurationSec = durationSec
        _inferenceCallCount += 1
        _totalInferenceDurationSec += durationSec

        _interimCallCount += 1
        _totalInterimInferenceSec += durationSec
        _totalEffectiveInterimIntervalSec += usedEffectiveInterval

        let alpha = options.interimEMAAlpha
        let nextEMA: Double
        if let prev = interimEMAInferenceSec {
            nextEMA = alpha * durationSec + (1.0 - alpha) * prev
        } else {
            nextEMA = durationSec
        }
        interimEMAInferenceSec = nextEMA

        let k = options.interimAdaptiveFactor
        let minInterval = options.interimInterval
        let maxInterval = options.maxInterimInterval
        let clamped = min(max(nextEMA * k, minInterval), maxInterval)
        effectiveInterimIntervalSec = clamped

        if nextEMA * k > maxInterval {
            if !_isInterimDegradedDueToSlowInference {
                _isInterimDegradedDueToSlowInference = true
                _wasInterimDegradedDueToSlowInference = true
                _interimPauseCount += 1
                logger.warning(
                    "Whisper interim EMA*k (\(nextEMA * k, format: .fixed(precision: 2), privacy: .public)s) > maxInterimInterval (\(maxInterval, format: .fixed(precision: 2), privacy: .public)s); pausing regular interim and probing every \(maxInterval, format: .fixed(precision: 2), privacy: .public)s"
                )
            }
        } else if _isInterimDegradedDueToSlowInference && nextEMA <= (maxInterval / k) {
            _isInterimDegradedDueToSlowInference = false
            logger.info(
                "Whisper interim EMA (\(nextEMA, format: .fixed(precision: 2), privacy: .public)s) <= max/k (\(maxInterval / k, format: .fixed(precision: 2), privacy: .public)s); resuming adaptive interim (interval=\(clamped, format: .fixed(precision: 2), privacy: .public)s)"
            )
        }
    }

    private func syncSetupBufferStream(_ continuation: AsyncStream<TimedBuffer>.Continuation) {
        stateLock.lock()
        defer { stateLock.unlock() }
        self.bufferStreamContinuation = continuation
    }

    private func syncMarkFinished() -> (AsyncStream<TimedBuffer>.Continuation?, Task<Void, Never>?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isStarted, !isFinished else { return (nil, nil) }
        self.isFinished = true
        let continuation = self.bufferStreamContinuation
        self.bufferStreamContinuation = nil
        let task = self.processingTask
        return (continuation, task)
    }

    private func syncConsumeQueuedBuffer(durationSec: TimeInterval) {
        stateLock.lock()
        defer { stateLock.unlock() }
        queuedInStreamDurationSec = max(0.0, queuedInStreamDurationSec - durationSec)
    }

    private func syncUpdateAccumulatedDuration(samplesCount: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        accumulatedDurationSec = Double(samplesCount) / 16000.0
    }

    private func syncHandleFailureAndTerminate() -> AsyncStream<TimedBuffer>.Continuation? {
        stateLock.lock()
        defer { stateLock.unlock() }
        self.isFinished = true
        let continuation = self.bufferStreamContinuation
        self.bufferStreamContinuation = nil
        return continuation
    }

    // MARK: - 本地模型缓存解析（纯函数）

    /// 默认的 WhisperKit 本地模型缓存根目录。
    ///
    /// - Parameter homeDirectory: 用户主目录（默认 `FileManager.default.homeDirectoryForCurrentUser`）。
    /// - Returns: `~/Documents/huggingface/models/argmaxinc/whisperkit-coreml` URL。
    public static func defaultModelCacheDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("huggingface", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("argmaxinc", isDirectory: true)
            .appendingPathComponent("whisperkit-coreml", isDirectory: true)
    }

    /// 校验指定目录是否包含完整的 WhisperKit CoreML 模型文件。
    ///
    /// WhisperKit `loadModels` 要求 `MelSpectrogram`、`AudioEncoder`、`TextDecoder` 三个模型均存在
    /// （已编译 `.mlmodelc` 需含 `coremldata.bin`，或 `.mlpackage` 含 `Data/com.apple.CoreML/model.mlmodel`）。
    public static func isCompleteWhisperModelFolder(
        at folderURL: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let requiredComponents = ["MelSpectrogram", "AudioEncoder", "TextDecoder"]
        for component in requiredComponents {
            let compiledBin = folderURL
                .appendingPathComponent("\(component).mlmodelc", isDirectory: true)
                .appendingPathComponent("coremldata.bin", isDirectory: false)
            let packageModel = folderURL
                .appendingPathComponent("\(component).mlpackage", isDirectory: true)
                .appendingPathComponent("Data/com.apple.CoreML/model.mlmodel", isDirectory: false)

            let hasCompiled = fileManager.fileExists(atPath: compiledBin.path)
            let hasPackage = fileManager.fileExists(atPath: packageModel.path)
            if !hasCompiled && !hasPackage {
                return false
            }
        }
        return true
    }

    /// 解析最终传给 WhisperKit 的 `model` 与 `modelFolder` 参数。
    ///
    /// 优先级：
    /// 1. 若显式指定了非空 `modelFolder`，直接按该目录加载（`modelName = nil`）；
    /// 2. 否则按 `modelName`（默认 `WhisperEngine.defaultModelName`）检查缓存根目录下的 `<modelName>` 子目录，
    ///    若存在完整模型，直接返回该 `modelFolder`（不联网）；
    /// 3. 若本地缓存不存在或不完整，返回 `(modelName, nil)` 走原下载路径。
    public static func resolveModelConfiguration(
        modelName: String?,
        modelFolder: String?,
        cacheRootDirectory: String?,
        defaultCacheDirectory: URL = defaultModelCacheDirectory(),
        fileManager: FileManager = .default
    ) -> ResolvedModelConfiguration {
        if let explicitFolder = modelFolder?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitFolder.isEmpty {
            let expanded = (explicitFolder as NSString).expandingTildeInPath
            return ResolvedModelConfiguration(modelName: nil, modelFolder: expanded)
        }

        let resolvedModelName: String
        if let trimmedName = modelName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedName.isEmpty {
            resolvedModelName = trimmedName
        } else {
            resolvedModelName = Self.defaultModelName
        }

        let cacheRootURL: URL
        if let customRoot = cacheRootDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !customRoot.isEmpty {
            let expandedRoot = (customRoot as NSString).expandingTildeInPath
            cacheRootURL = URL(fileURLWithPath: expandedRoot, isDirectory: true)
        } else {
            cacheRootURL = defaultCacheDirectory
        }

        let candidateURL = cacheRootURL.appendingPathComponent(resolvedModelName, isDirectory: true)
        if isCompleteWhisperModelFolder(at: candidateURL, fileManager: fileManager) {
            return ResolvedModelConfiguration(modelName: nil, modelFolder: candidateURL.path)
        }

        return ResolvedModelConfiguration(modelName: resolvedModelName, modelFolder: nil)
    }

    // MARK: - Transcriber 接口

    /// 启动引擎。
    /// - Parameter sessionOrigin: 会话起点的主机时间（mach ticks）。
    public func start(sessionOrigin: UInt64) async throws {
        try syncMarkStarted(sessionOrigin: sessionOrigin)

        do {
            let languageCode = config.locale.language.languageCode?.identifier ?? config.locale.identifier
            if languageCode.isEmpty {
                throw ScribeError.unsupportedLocale(config.locale.identifier)
            }

            if self.backend == nil {
                let resolved = Self.resolveModelConfiguration(
                    modelName: modelName,
                    modelFolder: modelFolder,
                    cacheRootDirectory: options.modelCacheDirectory
                )
                do {
                    if let factory = backendFactory {
                        self.backend = try await factory(resolved.modelName, resolved.modelFolder)
                    } else {
                        let wkConfig = WhisperKitConfig(
                            model: resolved.modelName,
                            modelFolder: resolved.modelFolder,
                            verbose: false,
                            logLevel: .error
                        )
                        let wk = try await WhisperKit(wkConfig)
                        self.backend = WhisperKitBackend(whisperKit: wk)
                    }
                } catch {
                    if ASRErrorClassifier.isCancellation(error) {
                        throw error
                    }
                    let errorType = String(describing: type(of: error))
                    let errorDescription = String(describing: error)
                    logger.error("WhisperKit init failed (type=\(errorType, privacy: .public)): \(errorDescription, privacy: .public)")
                    throw ScribeError.underlying("WhisperKit init failed (\(errorType)): \(errorDescription)")
                }
            }

            let (bufferStream, continuation) = AsyncStream<TimedBuffer>.makeStream(
                bufferingPolicy: .bufferingNewest(bufferLimit)
            )

            syncSetupBufferStream(continuation)

            self.processingTask = Task { [weak self, bufferStream] in
                guard let self = self else { return }
                await self.processAudioStream(bufferStream)
            }
        } catch {
            let bContinuation = syncHandleFailureAndTerminate()
            bContinuation?.finish()
            if ASRErrorClassifier.isCancellation(error) {
                let errorType = String(describing: type(of: error))
                logger.info("WhisperEngine start cancelled (speaker=\(self.config.speaker.rawValue, privacy: .public), errorType=\(errorType, privacy: .public))")
                _segmentsContinuation.finish()
                throw error
            }
            let scribeError = ASRErrorClassifier.wrapAsScribeError(error)
            _segmentsContinuation.finish(throwing: scribeError)
            throw scribeError
        }
    }

    /// 输入一段音频。可在任意线程调用，非阻塞。
    /// - Parameter input: 带时间戳的音频 buffer。
    public func feed(_ input: TimedBuffer) {
        stateLock.lock()
        defer { stateLock.unlock() }

        guard isStarted, !isFinished, let continuation = bufferStreamContinuation else {
            droppedBufferCount += 1
            return
        }

        let result = continuation.yield(input)
        switch result {
        case .enqueued:
            enqueuedBufferCount += 1
            if input.buffer.format.sampleRate > 0 {
                queuedInStreamDurationSec += Double(input.buffer.frameLength) / input.buffer.format.sampleRate
            }
        case .dropped:
            droppedBufferCount += 1
            logDropRateLimited(droppedCount: droppedBufferCount)
        case .terminated:
            droppedBufferCount += 1
        @unknown default:
            break
        }
    }

    /// 结束输入：处理完剩余音频，输出最后的 final 片段，然后结束 `segments` 流。
    public func finish() async {
        let (continuation, task) = syncMarkFinished()
        guard let continuation = continuation else {
            return
        }

        continuation.finish()
        if let task = task {
            await task.value
        }
        _segmentsContinuation.finish()
    }

    // MARK: - 内部日志限频

    private func logDropRateLimited(droppedCount: Int) {
        let now = mach_absolute_time()
        if timeConverter.ticksToSeconds(now >= lastDropLogHostTime ? now - lastDropLogHostTime : 0) >= 2.0 {
            lastDropLogHostTime = now
            logger.warning("WhisperEngine audio buffer dropped due to channel buffer limit (total dropped: \(droppedCount, privacy: .public))")
        }
    }

    private func logBacklogDropRateLimited(droppedDuration: TimeInterval) {
        let now = mach_absolute_time()
        if timeConverter.ticksToSeconds(now >= lastBacklogLogHostTime ? now - lastBacklogLogHostTime : 0) >= 2.0 {
            lastBacklogLogHostTime = now
            logger.warning("WhisperEngine dropped \(droppedDuration, format: .fixed(precision: 2), privacy: .public)s of oldest audio due to backlog exceeding \(self.options.backlogDropThreshold, format: .fixed(precision: 1), privacy: .public)s")
        }
    }

    // MARK: - 核心处理逻辑

    private func processAudioStream(_ stream: AsyncStream<TimedBuffer>) async {
        guard let backend = self.backend else {
            let bContinuation = syncHandleFailureAndTerminate()
            bContinuation?.finish()
            _segmentsContinuation.finish(throwing: ScribeError.engineUnavailable(.whisper))
            return
        }

        var accumulatedSamples: [Float] = []
        var windowStartRelSec: TimeInterval = 0.0
        var hasInitializedWindowTime = false
        var lastInterimSampleCount = 0

        let windowSamples = Int(options.windowDuration * 16000.0)
        let overlapSamples = Int(options.overlapDuration * 16000.0)
        let stepSamples = max(1, windowSamples - overlapSamples)
        let frameSamples = max(1, Int(options.vadFrameDuration * 16000.0))
        let silenceFramesThreshold = max(1, Int(ceil(options.vadSilenceDurationThreshold / options.vadFrameDuration)))
        let maxBacklogSamples = Int(options.backlogDropThreshold * 16000.0)

        var decodeOptions = DecodingOptions()
        let lang = config.locale.language.languageCode?.identifier ?? "zh"
        decodeOptions.language = lang
        decodeOptions.task = .transcribe
        decodeOptions.temperature = 0.0
        if let fallbackCount = options.temperatureFallbackCount {
            decodeOptions.temperatureFallbackCount = fallbackCount
        }
        decodeOptions.suppressBlank = true
        decodeOptions.skipSpecialTokens = true
        decodeOptions.wordTimestamps = options.enableWordTimestamps
        decodeOptions.verbose = false

        let promptBuildResult = WhisperHotwordPromptBuilder.build(
            configHotwords: config.hotwords,
            weightedHotwords: options.weightedHotwords,
            tokenizer: backend.tokenizer,
            maxPromptTokens: options.maxPromptTokens
        )
        self.activePromptBuildResult = promptBuildResult
        decodeOptions.promptTokens = promptBuildResult.promptTokens

        if let tokens = promptBuildResult.promptTokens {
            logger.info(
                "WhisperEngine hotword prompt configured (speaker=\(self.config.speaker.rawValue, privacy: .public), activeWords=\(promptBuildResult.activeWords.count, privacy: .public), truncatedWords=\(promptBuildResult.truncatedWordCount, privacy: .public), tokenCount=\(tokens.count, privacy: .public))"
            )
        }

        do {
            for await timedBuffer in stream {
                let rawBufferSec = timedBuffer.buffer.format.sampleRate > 0
                    ? Double(timedBuffer.buffer.frameLength) / timedBuffer.buffer.format.sampleRate
                    : 0.0
                syncConsumeQueuedBuffer(durationSec: rawBufferSec)

                let converted = try audioConverter.convert(buffer: timedBuffer.buffer)
                let samples = AudioConverter.extractFloatChannel(from: converted)
                guard !samples.isEmpty else { continue }

                let bufferRelSec = timeConverter.secondsBetween(origin: sessionOrigin, target: timedBuffer.hostTime)

                if !hasInitializedWindowTime {
                    windowStartRelSec = bufferRelSec
                    hasInitializedWindowTime = true
                } else if !accumulatedSamples.isEmpty {
                    // 检测设备断开或暂停恢复后的大时间间隙（> 0.3s）
                    let expectedRelSec = windowStartRelSec + (Double(accumulatedSamples.count) / 16000.0)
                    if (bufferRelSec - expectedRelSec) > 0.3 {
                        syncBumpWindowGeneration()
                        // 刷新前一个时间段的音频
                        if !AudioVAD.isEntirelySilent(
                            samples: accumulatedSamples,
                            frameSamples: frameSamples,
                            silenceThreshold: options.vadSilenceRMSThreshold
                        ) {
                            try await runFinalInference(
                                samples: accumulatedSamples,
                                chunkStartRelSec: windowStartRelSec,
                                backend: backend,
                                decodeOptions: decodeOptions
                            )
                        } else {
                            syncFlushPendingDeferredCandidates()
                        }
                        accumulatedSamples.removeAll(keepingCapacity: true)
                        syncUpdateAccumulatedDuration(samplesCount: 0)
                        windowStartRelSec = bufferRelSec
                        lastInterimSampleCount = 0
                    }
                }

                accumulatedSamples.append(contentsOf: samples)

                // 4. 积压丢弃：当待处理音频超过阈值时丢弃最旧音频
                if accumulatedSamples.count > maxBacklogSamples {
                    syncBumpWindowGeneration()
                    let excess = accumulatedSamples.count - maxBacklogSamples
                    accumulatedSamples.removeFirst(excess)
                    let droppedSec = Double(excess) / 16000.0
                    windowStartRelSec += droppedSec
                    lastInterimSampleCount = max(0, lastInterimSampleCount - excess)
                    backlogDroppedDurationSec += droppedSec
                    backlogDropCount += 1
                    logBacklogDropRateLimited(droppedDuration: droppedSec)
                }
                syncUpdateAccumulatedDuration(samplesCount: accumulatedSamples.count)

                // 滑动窗口与 VAD 切割循环
                while true {
                    // 2. 能量 VAD：连续静音超过阈值时提前切窗
                    if accumulatedSamples.count >= (frameSamples * silenceFramesThreshold) {
                        let vadResult = AudioVAD.analyze(
                            samples: accumulatedSamples,
                            frameSamples: frameSamples,
                            silenceThreshold: options.vadSilenceRMSThreshold,
                            silenceFramesThreshold: silenceFramesThreshold
                        )

                        if let cutIndex = vadResult.earlyCutSampleIndex {
                            syncBumpWindowGeneration()
                            let chunkSamples = Array(accumulatedSamples[0..<cutIndex])
                            let chunkStart = windowStartRelSec

                            accumulatedSamples.removeFirst(cutIndex)
                            syncUpdateAccumulatedDuration(samplesCount: accumulatedSamples.count)
                            windowStartRelSec += Double(cutIndex) / 16000.0
                            lastInterimSampleCount = max(0, lastInterimSampleCount - cutIndex)

                            try await runFinalInference(
                                samples: chunkSamples,
                                chunkStartRelSec: chunkStart,
                                backend: backend,
                                decodeOptions: decodeOptions
                            )
                            continue
                        }
                    }

                    // 1. 滑动窗口：到达窗口上限
                    if accumulatedSamples.count >= windowSamples {
                        syncBumpWindowGeneration()
                        let windowSlice = Array(accumulatedSamples[0..<windowSamples])
                        let chunkStart = windowStartRelSec

                        let isSilent = AudioVAD.isEntirelySilent(
                            samples: windowSlice,
                            frameSamples: frameSamples,
                            silenceThreshold: options.vadSilenceRMSThreshold
                        )

                        // 步进移动滑动窗口（保留重叠部分）
                        accumulatedSamples.removeFirst(stepSamples)
                        syncUpdateAccumulatedDuration(samplesCount: accumulatedSamples.count)
                        windowStartRelSec += Double(stepSamples) / 16000.0
                        lastInterimSampleCount = max(0, lastInterimSampleCount - stepSamples)

                        if !isSilent {
                            // 窗口末尾不定稿：仅把 end <= 窗口结束 - overlapDuration 的部分输出为 final，
                            // 尾部重叠区留给下一个窗口继续识别并沿用同一 id 输出 volatile。
                            let finalCutoff: TimeInterval? = overlapSamples > 0
                                ? chunkStart + Double(stepSamples) / 16000.0
                                : nil
                            try await runFinalInference(
                                samples: windowSlice,
                                chunkStartRelSec: chunkStart,
                                backend: backend,
                                decodeOptions: decodeOptions,
                                finalCutoffSec: finalCutoff
                            )
                        } else {
                            // KI-11：下一窗整窗静音被跳过时，把上一窗延后的候选按原样定稿输出，避免漏字
                            syncFlushPendingDeferredCandidates()
                        }
                        continue
                    }

                    break
                }

                // 3. 自适应中间推理：独立 Task 执行，单在途门控，通过 WhisperInferenceGate 与 final 串行（final 优先）
                if options.enableInterimResults {
                    let minSamples = Int(options.minInterimAudioDuration * 16000.0)
                    let (triggerIntervalSec, inFlight) = syncCurrentInterimTriggerState()
                    let intervalSamples = Int(triggerIntervalSec * 16000.0)

                    let shouldTrigger = !inFlight
                        && accumulatedSamples.count >= minSamples
                        && (accumulatedSamples.count - lastInterimSampleCount) >= intervalSamples

                    if shouldTrigger {
                        let isSilent = AudioVAD.isEntirelySilent(
                            samples: accumulatedSamples,
                            frameSamples: frameSamples,
                            silenceThreshold: options.vadSilenceRMSThreshold
                        )
                        if !isSilent {
                            lastInterimSampleCount = accumulatedSamples.count
                            let interimSamples = accumulatedSamples
                            let interimStartRelSec = windowStartRelSec
                            let interimChunkEndSec = interimStartRelSec + Double(interimSamples.count) / 16000.0
                            let interimDecodeOptions = decodeOptions
                            if let capturedGeneration = syncTryBeginInterimTask() {
                                let interimTask = Task { [weak self] in
                                    guard let self else { return }
                                    defer { self.syncClearInterimInFlight() }
                                    do {
                                        let startTicks = mach_absolute_time()
                                        let results = try await self.inferenceGate.withLock(isFinal: false) {
                                            try await backend.transcribe(
                                                audioArray: interimSamples,
                                                decodeOptions: interimDecodeOptions
                                            )
                                        }
                                        if Task.isCancelled { return }
                                        let endTicks = mach_absolute_time()
                                        let durationSec = self.timeConverter.ticksToSeconds(
                                            endTicks >= startTicks ? endTicks - startTicks : 0
                                        )
                                        self.syncRecordInterimInferenceCompletion(
                                            durationSec: durationSec,
                                            usedEffectiveInterval: triggerIntervalSec
                                        )
                                        self.syncPostProcessAndEmit(
                                            results: results,
                                            chunkStartRelSec: interimStartRelSec,
                                            chunkDurationSec: Double(interimSamples.count) / 16000.0,
                                            isFinal: false,
                                            finalCutoffSec: nil,
                                            expectedGeneration: capturedGeneration,
                                            chunkEndSec: interimChunkEndSec
                                        )
                                    } catch {
                                        if ASRErrorClassifier.isCancellation(error) {
                                            return
                                        }
                                        self.logger.warning(
                                            "WhisperEngine interim inference failed (speaker=\(self.config.speaker.rawValue, privacy: .public)): \(ASRErrorClassifier.safeErrorDescription(error), privacy: .public)"
                                        )
                                    }
                                }
                                syncStoreInFlightInterimTask(interimTask)
                            }
                        }
                    }
                }
            }

            // 流结束收尾：先递增 generation 并取消等待在途 interim，再处理尾部剩余音频
            syncBumpWindowGeneration()
            await cancelAndAwaitInFlightInterim()

            // 处理尾部剩余音频（finish 时）
            if !accumulatedSamples.isEmpty {
                let isSilent = AudioVAD.isEntirelySilent(
                    samples: accumulatedSamples,
                    frameSamples: frameSamples,
                    silenceThreshold: options.vadSilenceRMSThreshold
                )
                if !isSilent {
                    try await runFinalInference(
                        samples: accumulatedSamples,
                        chunkStartRelSec: windowStartRelSec,
                        backend: backend,
                        decodeOptions: decodeOptions
                    )
                }
                accumulatedSamples.removeAll(keepingCapacity: false)
                syncUpdateAccumulatedDuration(samplesCount: 0)
            }
            // KI-11：若流结束时仍有未解决的延后候选（如尾窗为空或静音），在此定稿输出
            syncFlushPendingDeferredCandidates()
        } catch {
            syncBumpWindowGeneration()
            await cancelAndAwaitInFlightInterim()
            syncUpdateAccumulatedDuration(samplesCount: 0)
            let bContinuation = syncHandleFailureAndTerminate()
            bContinuation?.finish()
            if ASRErrorClassifier.isCancellation(error) {
                let errorType = String(describing: type(of: error))
                logger.info("WhisperEngine cancelled; finishing segments stream normally (speaker=\(self.config.speaker.rawValue, privacy: .public), errorType=\(errorType, privacy: .public))")
                _segmentsContinuation.finish()
                return
            }
            let scribeError = ASRErrorClassifier.wrapAsScribeError(error)
            logger.error("WhisperEngine failed (speaker=\(self.config.speaker.rawValue, privacy: .public)): \(ASRErrorClassifier.safeErrorDescription(error), privacy: .public)")
            _segmentsContinuation.finish(throwing: scribeError)
        }
    }

    private func runFinalInference(
        samples: [Float],
        chunkStartRelSec: TimeInterval,
        backend: any WhisperTranscribing,
        decodeOptions: DecodingOptions,
        finalCutoffSec: TimeInterval? = nil
    ) async throws {
        let startTicks = mach_absolute_time()
        let results = try await inferenceGate.withLock(isFinal: true) {
            try await backend.transcribe(
                audioArray: samples,
                decodeOptions: decodeOptions
            )
        }
        let endTicks = mach_absolute_time()
        let durationSec = timeConverter.ticksToSeconds(endTicks >= startTicks ? endTicks - startTicks : 0)
        syncRecordFinalInferenceCompletion(durationSec: durationSec)

        syncPostProcessAndEmit(
            results: results,
            chunkStartRelSec: chunkStartRelSec,
            chunkDurationSec: Double(samples.count) / 16000.0,
            isFinal: true,
            finalCutoffSec: finalCutoffSec,
            expectedGeneration: nil,
            chunkEndSec: nil
        )
    }

    /// 统一在 `postProcessLock` 内完成去重、稳定 ID 分配与片段发送。
    /// 锁序约定：仅在 `postProcessLock` 内短暂获取 `stateLock`，绝不反向。
    func syncPostProcessAndEmit(
        results: [TranscriptionResult],
        chunkStartRelSec: TimeInterval,
        chunkDurationSec: TimeInterval,
        isFinal: Bool,
        finalCutoffSec: TimeInterval?,
        expectedGeneration: UInt64?,
        chunkEndSec: TimeInterval?
    ) {
        postProcessLock.lock()
        defer { postProcessLock.unlock() }

        let lastFinalEnd = deduplicator.lastFinalEnd

        if !isFinal {
            if let expectedGeneration {
                stateLock.lock()
                let currentGeneration = windowGeneration
                if currentGeneration != expectedGeneration {
                    _staleInterimDropped += 1
                    stateLock.unlock()
                    return
                }
                stateLock.unlock()
            }
            if let chunkEndSec, chunkEndSec <= lastFinalEnd {
                stateLock.lock()
                _staleInterimDropped += 1
                stateLock.unlock()
                return
            }
        }

        var primaryCandidates: [Segment] = []
        var deferredCandidates: [Segment] = []
        var sawRawNonEmptySegment = false

        for result in results {
            for segment in result.segments {
                if options.enableWordTimestamps, let words = segment.words, !words.isEmpty {
                    sawRawNonEmptySegment = true
                    // 2. 词级时间戳裁剪：丢弃 start < 上一个已定稿 final 的 end 的词
                    let keptWords = words.filter { word in
                        let wStart = max(0, chunkStartRelSec + TimeInterval(word.start))
                        return wStart >= lastFinalEnd - 1e-4
                    }
                    guard !keptWords.isEmpty else { continue }

                    if isFinal, let cutoff = finalCutoffSec {
                        // 1. 窗口末尾不定稿：按词级时间戳在 cutoff 处切分定稿与待定稿部分
                        let finalWords = keptWords.filter { word in
                            let clampedWordEnd = Self.clampedWordEnd(TimeInterval(word.end), chunkDuration: chunkDurationSec)
                            let wEnd = max(0, chunkStartRelSec + clampedWordEnd)
                            return wEnd <= cutoff + 1e-4
                        }
                        let deferredWords = keptWords.filter { word in
                            let clampedWordEnd = Self.clampedWordEnd(TimeInterval(word.end), chunkDuration: chunkDurationSec)
                            let wEnd = max(0, chunkStartRelSec + clampedWordEnd)
                            return wEnd > cutoff + 1e-4
                        }

                        if let finalSeg = makeSegment(
                            from: finalWords,
                            chunkStartRelSec: chunkStartRelSec,
                            chunkDurationSec: chunkDurationSec,
                            isFinal: true
                        ), !shouldDropAsPromptRepetition(finalSeg.text) {
                            primaryCandidates.append(finalSeg)
                        }
                        if let deferredSeg = makeSegment(
                            from: deferredWords,
                            chunkStartRelSec: chunkStartRelSec,
                            chunkDurationSec: chunkDurationSec,
                            isFinal: false
                        ), !shouldDropAsPromptRepetition(deferredSeg.text) {
                            deferredCandidates.append(deferredSeg)
                        }
                    } else {
                        if let seg = makeSegment(
                            from: keptWords,
                            chunkStartRelSec: chunkStartRelSec,
                            chunkDurationSec: chunkDurationSec,
                            isFinal: isFinal
                        ), !shouldDropAsPromptRepetition(seg.text) {
                            primaryCandidates.append(seg)
                        }
                    }
                } else {
                    let cleanedText = Self.sanitizeSpecialTokens(segment.text)
                    guard !cleanedText.isEmpty else { continue }

                    let normalizedText = scriptNormalizer.normalize(cleanedText)
                    guard !normalizedText.isEmpty else { continue }

                    guard !shouldDropAsPromptRepetition(normalizedText) else { continue }

                    sawRawNonEmptySegment = true
                    let segStart = max(0, chunkStartRelSec + TimeInterval(segment.start))
                    let segEnd = max(segStart, chunkStartRelSec + TimeInterval(segment.end))

                    // 段级（非 wordTimestamps）volatile 过滤：若片段结束时间不晚于已定稿边界，丢弃以避免晚到覆盖
                    if !isFinal && segEnd <= lastFinalEnd + 1e-4 {
                        continue
                    }

                    if isFinal, let cutoff = finalCutoffSec, segStart >= cutoff - 1e-4, segEnd > cutoff + 1e-4 {
                        // 1. 窗口末尾不定稿：无词级时间戳时，仅当片段起止均落在尾部重叠区（start >= cutoff）
                        // 才整段延后给下一个窗口，避免跨 cutoff 的长片段丢失 [chunkStart, cutoff) 内容；
                        // 跨 cutoff 的无词时间戳片段先定稿，由下一窗口的模糊重叠对齐兜底去重。
                        let deferredSeg = Segment(
                            id: UUID(),
                            speaker: config.speaker,
                            start: segStart,
                            end: segEnd,
                            text: normalizedText,
                            isFinal: false
                        )
                        deferredCandidates.append(deferredSeg)
                    } else {
                        let s = Segment(
                            id: UUID(),
                            speaker: config.speaker,
                            start: segStart,
                            end: segEnd,
                            text: normalizedText,
                            isFinal: isFinal
                        )
                        primaryCandidates.append(s)
                    }
                }
            }
        }

        if isFinal {
            // KI-11：检查上一窗延后到本窗的候选内容。
            // 若本窗在对应时间区间没有产出任何覆盖它的候选（例如本窗返回空串或只产出更晚时间段的词），
            // 则将原延后候选按定稿输出，避免重叠区漏字；同时经过 deduplicator 与 idTracker 保持 KI-1 与 B-3 约束。
            let currentWindowCandidates = primaryCandidates + deferredCandidates
            let uncoveredDeferred = pendingDeferredCandidates.filter { deferred in
                !Self.isDeferredSegment(deferred, coveredBy: currentWindowCandidates)
            }
            let finalizedDeferred = uncoveredDeferred.map { seg in
                Segment(
                    id: seg.id,
                    speaker: seg.speaker,
                    start: seg.start,
                    end: seg.end,
                    text: seg.text,
                    isFinal: true,
                    confidence: seg.confidence
                )
            }
            let combinedFinals = (finalizedDeferred + primaryCandidates).sorted { $0.start < $1.start }

            // 3. 重叠去重与时间戳单调性维护（仅 final 更新跨窗去重记录）
            let deduplicatedFinals = deduplicator.deduplicate(segments: combinedFinals, isFinal: true)

            // 4. 稳定 ID 分配与延续（确保同一句话从 volatile 到 final 共享相同 ID）
            let stableFinals = idTracker.assignStableIds(
                to: deduplicatedFinals,
                isFinal: true,
                lastFinalEnd: deduplicator.lastFinalEnd
            )

            for seg in stableFinals {
                syncEmitSegmentLocked(seg)
            }

            pendingDeferredCandidates = deferredCandidates

            // 落在尾部重叠区的未定稿内容：在开启中间推理时沿用同一 id 输出 volatile，留给下一窗口定稿
            if !deferredCandidates.isEmpty && options.enableInterimResults {
                let deduplicatedDeferred = deduplicator.deduplicate(segments: deferredCandidates, isFinal: false)
                if !deduplicatedDeferred.isEmpty {
                    let stableDeferred = idTracker.assignStableIds(
                        to: deduplicatedDeferred,
                        isFinal: false,
                        lastFinalEnd: deduplicator.lastFinalEnd
                    )
                    for seg in stableDeferred {
                        syncEmitSegmentLocked(seg)
                    }
                }
            }

            // final 定稿处递增 generation，确保任何在定稿前开始的晚到 interim 不会覆盖已定稿状态
            stateLock.lock()
            windowGeneration &+= 1
            stateLock.unlock()
        } else {
            if primaryCandidates.isEmpty {
                if sawRawNonEmptySegment {
                    stateLock.lock()
                    _staleInterimDropped += 1
                    stateLock.unlock()
                }
                return
            }
            let deduplicatedVolatiles = deduplicator.deduplicate(segments: primaryCandidates, isFinal: false)
            if !deduplicatedVolatiles.isEmpty {
                let stableVolatiles = idTracker.assignStableIds(
                    to: deduplicatedVolatiles,
                    isFinal: false,
                    lastFinalEnd: deduplicator.lastFinalEnd
                )
                for seg in stableVolatiles {
                    syncEmitSegmentLocked(seg)
                }
            }
        }
    }

    private func syncFlushPendingDeferredCandidates() {
        postProcessLock.lock()
        defer { postProcessLock.unlock() }
        guard !pendingDeferredCandidates.isEmpty else { return }
        let finalizedDeferred = pendingDeferredCandidates.map { seg in
            Segment(
                id: seg.id,
                speaker: seg.speaker,
                start: seg.start,
                end: seg.end,
                text: seg.text,
                isFinal: true,
                confidence: seg.confidence
            )
        }
        pendingDeferredCandidates.removeAll()

        let deduplicatedFinals = deduplicator.deduplicate(segments: finalizedDeferred, isFinal: true)
        let stableFinals = idTracker.assignStableIds(
            to: deduplicatedFinals,
            isFinal: true,
            lastFinalEnd: deduplicator.lastFinalEnd
        )
        for seg in stableFinals {
            syncEmitSegmentLocked(seg)
        }
    }

    /// 必须在 `postProcessLock` 内调用。记录已发送的 final id，拦截同 id `final → volatile` 回退。
    private func syncEmitSegmentLocked(_ segment: Segment) {
        if segment.isFinal {
            emittedFinalIds.insert(segment.id)
            _segmentsContinuation.yield(segment)
        } else {
            if emittedFinalIds.contains(segment.id) {
                stateLock.lock()
                _staleInterimDropped += 1
                stateLock.unlock()
                return
            }
            _segmentsContinuation.yield(segment)
        }
    }

    /// 判断延后给下一窗的候选片段是否在对应时间区间被下一窗的候选产出所覆盖。
    private static func isDeferredSegment(_ deferred: Segment, coveredBy candidates: [Segment]) -> Bool {
        let tolerance: TimeInterval = (deferred.end - deferred.start) < 1e-4 ? 0.05 : 1e-4
        return candidates.contains { cand in
            cand.end > deferred.start + tolerance && cand.start < deferred.end - tolerance
        }
    }

    /// 当 WhisperKit 词级 DTW 对齐偶尔将末词时间戳拉伸至 30s 帧边界时，将其收敛回当前窗口实际音频时长内。
    private static func clampedWordEnd(_ wordEnd: TimeInterval, chunkDuration: TimeInterval) -> TimeInterval {
        if chunkDuration > 0 && wordEnd > chunkDuration + 0.5 {
            return chunkDuration
        }
        return wordEnd
    }

    private func makeSegment(
        from words: [WordTiming],
        chunkStartRelSec: TimeInterval,
        chunkDurationSec: TimeInterval,
        isFinal: Bool
    ) -> Segment? {
        guard let first = words.first, let last = words.last else { return nil }
        let rawText = words.map(\.word).joined()
        let cleanedText = Self.sanitizeSpecialTokens(rawText)
        guard !cleanedText.isEmpty else { return nil }

        let normalizedText = scriptNormalizer.normalize(cleanedText)
        guard !normalizedText.isEmpty else { return nil }

        let segStart = max(0, chunkStartRelSec + TimeInterval(first.start))
        let clampedEnd = Self.clampedWordEnd(TimeInterval(last.end), chunkDuration: chunkDurationSec)
        let segEnd = max(segStart, chunkStartRelSec + clampedEnd)
        return Segment(
            id: UUID(),
            speaker: config.speaker,
            start: segStart,
            end: segEnd,
            text: normalizedText,
            isFinal: isFinal
        )
    }

    /// 检查片段文本是否为「复读解码提示内容」幻觉，若是则累加丢弃计数并记录日志（不含转写文本）。
    private func shouldDropAsPromptRepetition(_ text: String) -> Bool {
        guard let buildResult = activePromptBuildResult,
              !buildResult.activeWords.isEmpty else {
            return false
        }
        let isRepetition = WhisperHotwordPromptBuilder.isPromptRepetition(
            segmentText: text,
            promptText: buildResult.promptText,
            activeWords: buildResult.activeWords,
            similarityThreshold: options.promptRepetitionSimilarityThreshold
        )
        if isRepetition {
            stateLock.lock()
            _droppedPromptRepetitionCount += 1
            let totalDropped = _droppedPromptRepetitionCount
            stateLock.unlock()
            logger.info(
                "WhisperEngine dropped segment highly overlapping with hotword prompt (speaker=\(self.config.speaker.rawValue, privacy: .public), totalDropped=\(totalDropped, privacy: .public))"
            )
        }
        return isRepetition
    }

    /// 兜底去除形如 `<|...|>` 的 Whisper 特殊 token 并修剪空白。
    /// - Parameter text: 原始转写文本。
    /// - Returns: 去除特殊 token 后的正文。
    public static func sanitizeSpecialTokens(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|.*?\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 串行化 `backend.transcribe` 调用并保证 `final` 优先唤醒的推理门控 actor。
actor WhisperInferenceGate {
    private enum Priority: Int {
        case interim = 0
        case final = 1
    }

    private struct Waiter {
        let id: UInt64
        let priority: Priority
        let continuation: CheckedContinuation<Void, Error>
    }

    private var isBusy = false
    private var nextWaiterId: UInt64 = 0
    private var waiters: [Waiter] = []

    func withLock<T: Sendable>(
        isFinal: Bool,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire(priority: isFinal ? .final : .interim)
        defer { release() }
        return try await operation()
    }

    private func acquire(priority: Priority) async throws {
        try Task.checkCancellation()
        if !isBusy {
            isBusy = true
            return
        }

        let waiterId = nextWaiterId
        nextWaiterId &+= 1

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: waiterId, priority: priority, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterId) }
        }
    }

    private func cancelWaiter(id: UInt64) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func release() {
        if let bestIndex = waiters.indices.max(by: { lhs, rhs in
            let l = waiters[lhs]
            let r = waiters[rhs]
            if l.priority.rawValue != r.priority.rawValue {
                return l.priority.rawValue < r.priority.rawValue
            }
            return l.id > r.id
        }) {
            let next = waiters.remove(at: bestIndex)
            next.continuation.resume()
        } else {
            isBusy = false
        }
    }
}
