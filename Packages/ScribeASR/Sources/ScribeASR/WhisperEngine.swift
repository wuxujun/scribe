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
    /// ASR 配置（包含语言、热词、引擎种类、说话方）。
    public let config: ASRConfig
    /// 指定加载的 Whisper 模型名称（如 "openai_whisper-tiny"）。为 nil 时使用默认模型。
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

    private let stateLock = NSLock()
    private var isStarted = false
    private var isFinished = false
    private var sessionOrigin: UInt64 = 0

    private var bufferStreamContinuation: AsyncStream<TimedBuffer>.Continuation?
    private var processingTask: Task<Void, Never>?
    private var backend: (any WhisperTranscribing)?
    private let audioConverter = AudioConverter(targetFormat: AudioConverter.standard16kMonoFloat32)
    private let deduplicator: TextOverlapDeduplicator
    private let idTracker = SegmentIdTracker()

    private let logger = Logger(subsystem: "com.scribe.asr", category: "WhisperEngine")
    private var lastDropLogHostTime: UInt64 = 0
    private var lastBacklogLogHostTime: UInt64 = 0

    /// 最近一次模型推理的耗时（秒）。
    public private(set) var lastInferenceDurationSec: TimeInterval = 0.0
    /// 是否因推理过慢（> interimInterval）而临时跳过中间推理。
    public private(set) var isInterimDegradedDueToSlowInference: Bool = false
    /// 因输出与热词解码提示高度重合（复读提示幻觉）而被丢弃的片段计数（任务 B-5）。
    public private(set) var droppedPromptRepetitionCount: Int = 0
    /// 当前会话实际生效的热词解码提示构建结果（用于诊断与测试验证）。
    public private(set) var activePromptBuildResult: WhisperHotwordPromptBuilder.BuildResult?

    /// 创建 Whisper 引擎实例。
    /// - Parameters:
    ///   - config: ASR 配置（包含语言、热词、引擎种类、说话方）。
    ///   - modelName: Whisper 模型名（如 "openai_whisper-tiny"），为 nil 时使用默认轻量模型。
    ///   - modelFolder: 本地已有 CoreML 模型目录路径（为 nil 时从 Hub 下载）。
    ///   - backend: 可选的转写后端，主要用于单元测试注入 Mock。
    ///   - timeConverter: 时间戳转换器。
    ///   - bufferLimit: 内部音频缓冲容量上限，默认为 1000（约 30 秒音频）。
    ///   - options: 运行参数配置（窗口时长、重叠、VAD 等）。
    ///   - scriptNormalizer: 可选的简繁规范化器（nil 时根据 options 或 config.locale 自动配置）。
    public init(
        config: ASRConfig,
        modelName: String? = nil,
        modelFolder: String? = nil,
        backend: (any WhisperTranscribing)? = nil,
        timeConverter: TimeConverter = TimeConverter(),
        bufferLimit: Int = 1000,
        options: WhisperEngineOptions = WhisperEngineOptions(),
        scriptNormalizer: (any ChineseScriptNormalizing)? = nil
    ) {
        self.config = config
        self.modelName = modelName
        self.modelFolder = modelFolder
        self.backend = backend
        self.timeConverter = timeConverter
        self.bufferLimit = max(1, bufferLimit)
        self.options = options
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
        self.deduplicator.reset()
        self.idTracker.reset()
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

    private func syncHandleFailureAndTerminate() -> AsyncStream<TimedBuffer>.Continuation? {
        stateLock.lock()
        defer { stateLock.unlock() }
        self.isFinished = true
        let continuation = self.bufferStreamContinuation
        self.bufferStreamContinuation = nil
        return continuation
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
                do {
                    let resolvedModel = modelFolder != nil ? nil : (modelName ?? "openai_whisper-tiny")
                    let wkConfig = WhisperKitConfig(
                        model: resolvedModel,
                        modelFolder: modelFolder,
                        verbose: false,
                        logLevel: .error
                    )
                    let wk = try await WhisperKit(wkConfig)
                    self.backend = WhisperKitBackend(whisperKit: wk)
                } catch {
                    throw ScribeError.engineUnavailable(.whisper)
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
            let scribeError = (error as? ScribeError) ?? ScribeError.underlying(error.localizedDescription)
            let bContinuation = syncHandleFailureAndTerminate()
            bContinuation?.finish()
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
                        // 刷新前一个时间段的音频
                        if !AudioVAD.isEntirelySilent(
                            samples: accumulatedSamples,
                            frameSamples: frameSamples,
                            silenceThreshold: options.vadSilenceRMSThreshold
                        ) {
                            try await transcribeAndDeduplicate(
                                samples: accumulatedSamples,
                                chunkStartRelSec: windowStartRelSec,
                                backend: backend,
                                decodeOptions: decodeOptions,
                                isFinal: true
                            )
                        }
                        accumulatedSamples.removeAll(keepingCapacity: true)
                        windowStartRelSec = bufferRelSec
                        lastInterimSampleCount = 0
                    }
                }

                accumulatedSamples.append(contentsOf: samples)

                // 4. 积压丢弃：当待处理音频超过阈值时丢弃最旧音频
                if accumulatedSamples.count > maxBacklogSamples {
                    let excess = accumulatedSamples.count - maxBacklogSamples
                    accumulatedSamples.removeFirst(excess)
                    let droppedSec = Double(excess) / 16000.0
                    windowStartRelSec += droppedSec
                    lastInterimSampleCount = max(0, lastInterimSampleCount - excess)
                    logBacklogDropRateLimited(droppedDuration: droppedSec)
                }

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
                            let chunkSamples = Array(accumulatedSamples[0..<cutIndex])
                            let chunkStart = windowStartRelSec

                            accumulatedSamples.removeFirst(cutIndex)
                            windowStartRelSec += Double(cutIndex) / 16000.0
                            lastInterimSampleCount = max(0, lastInterimSampleCount - cutIndex)

                            try await transcribeAndDeduplicate(
                                samples: chunkSamples,
                                chunkStartRelSec: chunkStart,
                                backend: backend,
                                decodeOptions: decodeOptions,
                                isFinal: true
                            )
                            continue
                        }
                    }

                    // 1. 滑动窗口：到达窗口上限
                    if accumulatedSamples.count >= windowSamples {
                        let windowSlice = Array(accumulatedSamples[0..<windowSamples])
                        let chunkStart = windowStartRelSec

                        let isSilent = AudioVAD.isEntirelySilent(
                            samples: windowSlice,
                            frameSamples: frameSamples,
                            silenceThreshold: options.vadSilenceRMSThreshold
                        )

                        // 步进移动滑动窗口（保留重叠部分）
                        accumulatedSamples.removeFirst(stepSamples)
                        windowStartRelSec += Double(stepSamples) / 16000.0
                        lastInterimSampleCount = max(0, lastInterimSampleCount - stepSamples)

                        if !isSilent {
                            // 窗口末尾不定稿：仅把 end <= 窗口结束 - overlapDuration 的部分输出为 final，
                            // 尾部重叠区留给下一个窗口继续识别并沿用同一 id 输出 volatile。
                            let finalCutoff: TimeInterval? = overlapSamples > 0
                                ? chunkStart + Double(stepSamples) / 16000.0
                                : nil
                            try await transcribeAndDeduplicate(
                                samples: windowSlice,
                                chunkStartRelSec: chunkStart,
                                backend: backend,
                                decodeOptions: decodeOptions,
                                isFinal: true,
                                finalCutoffSec: finalCutoff
                            )
                        }
                        continue
                    }

                    break
                }

                // 3. 中间推理：在窗口尚未结束时输出 volatile（isFinal = false）草稿
                if options.enableInterimResults {
                    let minSamples = Int(options.minInterimAudioDuration * 16000.0)
                    let intervalSamples = Int(options.interimInterval * 16000.0)
                    let safeMarginSamples = max(intervalSamples, Int(lastInferenceDurationSec * 16000.0 * 1.5))
                    let remainingWindowSamples = windowSamples - accumulatedSamples.count

                    let shouldTrigger = accumulatedSamples.count >= minSamples
                        && (accumulatedSamples.count - lastInterimSampleCount) >= intervalSamples
                        && remainingWindowSamples >= safeMarginSamples
                        && !isInterimDegradedDueToSlowInference

                    if shouldTrigger {
                        let isSilent = AudioVAD.isEntirelySilent(
                            samples: accumulatedSamples,
                            frameSamples: frameSamples,
                            silenceThreshold: options.vadSilenceRMSThreshold
                        )
                        if !isSilent {
                            lastInterimSampleCount = accumulatedSamples.count
                            try await transcribeAndDeduplicate(
                                samples: accumulatedSamples,
                                chunkStartRelSec: windowStartRelSec,
                                backend: backend,
                                decodeOptions: decodeOptions,
                                isFinal: false
                            )
                        }
                    }
                }
            }

            // 处理尾部剩余音频（finish 时）
            if !accumulatedSamples.isEmpty {
                let isSilent = AudioVAD.isEntirelySilent(
                    samples: accumulatedSamples,
                    frameSamples: frameSamples,
                    silenceThreshold: options.vadSilenceRMSThreshold
                )
                if !isSilent {
                    try await transcribeAndDeduplicate(
                        samples: accumulatedSamples,
                        chunkStartRelSec: windowStartRelSec,
                        backend: backend,
                        decodeOptions: decodeOptions,
                        isFinal: true
                    )
                }
                accumulatedSamples.removeAll(keepingCapacity: false)
            }
        } catch {
            let scribeError = (error as? ScribeError) ?? ScribeError.underlying("Whisper transcription failed: \(error.localizedDescription)")
            let bContinuation = syncHandleFailureAndTerminate()
            bContinuation?.finish()
            _segmentsContinuation.finish(throwing: scribeError)
        }
    }

    private func transcribeAndDeduplicate(
        samples: [Float],
        chunkStartRelSec: TimeInterval,
        backend: any WhisperTranscribing,
        decodeOptions: DecodingOptions,
        isFinal: Bool,
        finalCutoffSec: TimeInterval? = nil
    ) async throws {
        let startTicks = mach_absolute_time()
        let results = try await backend.transcribe(
            audioArray: samples,
            decodeOptions: decodeOptions
        )
        let endTicks = mach_absolute_time()
        let durationSec = timeConverter.ticksToSeconds(endTicks >= startTicks ? endTicks - startTicks : 0)
        lastInferenceDurationSec = durationSec

        if !isFinal {
            if durationSec > options.interimInterval {
                isInterimDegradedDueToSlowInference = true
                logger.warning("Whisper interim inference took \(durationSec, format: .fixed(precision: 2), privacy: .public)s > interimInterval \(self.options.interimInterval, format: .fixed(precision: 2), privacy: .public)s. Skipping subsequent interim inferences.")
            }
        } else {
            // 若后续 final 推理耗时恢复在安全阈值内，恢复中间推理
            if durationSec <= options.interimInterval {
                isInterimDegradedDueToSlowInference = false
            }
        }

        let lastFinalEnd = deduplicator.lastFinalEnd
        let chunkDurationSec = Double(samples.count) / 16000.0
        var primaryCandidates: [Segment] = []
        var deferredCandidates: [Segment] = []

        for result in results {
            for segment in result.segments {
                if options.enableWordTimestamps, let words = segment.words, !words.isEmpty {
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

                    let segStart = max(0, chunkStartRelSec + TimeInterval(segment.start))
                    let segEnd = max(segStart, chunkStartRelSec + TimeInterval(segment.end))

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
            // 3. 重叠去重与时间戳单调性维护（仅 final 更新跨窗去重记录）
            let deduplicatedFinals = deduplicator.deduplicate(segments: primaryCandidates, isFinal: true)

            // 4. 稳定 ID 分配与延续（确保同一句话从 volatile 到 final 共享相同 ID）
            let stableFinals = idTracker.assignStableIds(
                to: deduplicatedFinals,
                isFinal: true,
                lastFinalEnd: deduplicator.lastFinalEnd
            )

            for seg in stableFinals {
                _segmentsContinuation.yield(seg)
            }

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
                        _segmentsContinuation.yield(seg)
                    }
                }
            }
        } else {
            let deduplicatedVolatiles = deduplicator.deduplicate(segments: primaryCandidates, isFinal: false)
            if !deduplicatedVolatiles.isEmpty {
                let stableVolatiles = idTracker.assignStableIds(
                    to: deduplicatedVolatiles,
                    isFinal: false,
                    lastFinalEnd: deduplicator.lastFinalEnd
                )
                for seg in stableVolatiles {
                    _segmentsContinuation.yield(seg)
                }
            }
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
            droppedPromptRepetitionCount += 1
            logger.info(
                "WhisperEngine dropped segment highly overlapping with hotword prompt (speaker=\(self.config.speaker.rawValue, privacy: .public), totalDropped=\(self.droppedPromptRepetitionCount, privacy: .public))"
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
