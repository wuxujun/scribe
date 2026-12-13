import AVFoundation
import CoreMedia
import Foundation
import os
import ScribeCore
import Speech

/// `AppleSpeechTranscriber` 的运行期自动恢复与时间轴配置。
public struct AppleSpeechRecoveryOptions: Sendable, Equatable {
    /// 连续运行期失败时的最大重建重试次数（默认 3 次；0 表示不重试，失败即停止）。
    /// 当重建后的分析器成功产出任意转写片段时，连续失败计数将重置为 0。
    public var maxRebuildRetries: Int

    /// 每次重建前的退避等待时间序列（秒），默认递增 `[0.2, 0.5, 1.0]`。
    /// 若重试次数大于数组长度，后续重试复用最后一个等待时长。
    public var retryDelays: [TimeInterval]

    /// `AnalyzerTimeline` 触发重新定位的最小正向间隙阈值（秒，默认 0.2）。
    public var reanchorThreshold: TimeInterval

    /// 创建恢复与时间轴配置。
    /// - Parameters:
    ///   - maxRebuildRetries: 最大连续重建重试次数，默认 3。
    ///   - retryDelays: 每次重建前的退避等待时长（秒），默认 `[0.2, 0.5, 1.0]`。
    ///   - reanchorThreshold: 时间轴重新定位阈值（秒），默认 `0.2`。
    public init(
        maxRebuildRetries: Int = 3,
        retryDelays: [TimeInterval] = [0.2, 0.5, 1.0],
        reanchorThreshold: TimeInterval = 0.2
    ) {
        self.maxRebuildRetries = max(0, maxRebuildRetries)
        self.retryDelays = retryDelays.map { max(0, $0) }
        self.reanchorThreshold = max(0, reanchorThreshold)
    }

    /// 获取第 `attempt` 次重建（从 1 开始）对应的退避等待时长（秒）。
    public func delay(forAttempt attempt: Int) -> TimeInterval {
        guard !retryDelays.isEmpty else { return 0 }
        let idx = min(max(0, attempt - 1), retryDelays.count - 1)
        return retryDelays[idx]
    }
}

/// 2 秒窗口丢包汇总追踪器（统计丢弃条数与对应音频时长）。
struct DropSummaryTracker: Sendable {
    struct Summary: Sendable {
        let windowCount: Int
        let windowDurationSeconds: TimeInterval
        let totalCount: Int
        let totalDurationSeconds: TimeInterval
    }

    let logIntervalSeconds: TimeInterval
    private var windowCount: Int = 0
    private var windowDurationSeconds: TimeInterval = 0
    private(set) var totalCount: Int = 0
    private(set) var totalDurationSeconds: TimeInterval = 0
    private var lastLogHostTime: UInt64 = 0

    init(logIntervalSeconds: TimeInterval = 2.0) {
        self.logIntervalSeconds = max(0.1, logIntervalSeconds)
    }

    mutating func recordDrop(
        buffer: AVAudioPCMBuffer,
        now: UInt64,
        timeConverter: TimeConverter
    ) -> Summary? {
        let duration = buffer.format.sampleRate > 0
            ? Double(buffer.frameLength) / buffer.format.sampleRate
            : 0
        windowCount += 1
        windowDurationSeconds += duration
        totalCount += 1
        totalDurationSeconds += duration

        if lastLogHostTime == 0 {
            lastLogHostTime = now
            return flushWindow()
        }
        let elapsed = timeConverter.ticksToSeconds(now >= lastLogHostTime ? now - lastLogHostTime : 0)
        if elapsed >= logIntervalSeconds {
            lastLogHostTime = now
            return flushWindow()
        }
        return nil
    }

    mutating func flushPending() -> Summary? {
        guard windowCount > 0 else { return nil }
        return flushWindow()
    }

    private mutating func flushWindow() -> Summary {
        let summary = Summary(
            windowCount: windowCount,
            windowDurationSeconds: windowDurationSeconds,
            totalCount: totalCount,
            totalDurationSeconds: totalDurationSeconds
        )
        windowCount = 0
        windowDurationSeconds = 0
        return summary
    }
}

/// macOS 26 SpeechAnalyzer 运行协议，支持测试 Mock 注入。
@available(macOS 26.0, *)
public protocol AppleSpeechRunnerProtocol: Sendable {
    /// 检查当前运行器在系统中是否可用（默认返回 `true`，`DefaultAppleSpeechRunner` 转发至 `SpeechTranscriber.isAvailable`）。
    var isAvailable: Bool { get }

    /// 检查指定的 Locale 在当前系统上是否被 SpeechTranscriber 支持。
    /// - Parameter locale: 待检查的语言区域设置。
    /// - Returns: 若受支持返回 true，否则返回 false。
    func isLocaleSupported(_ locale: Locale) async -> Bool

    /// 下载并保留指定语言的模型资产（若尚未安装）。
    /// - Parameter locale: 需要准备资产的语言区域。
    func downloadAssetsIfNeeded(for locale: Locale) async throws

    /// 获取针对该语言模块的最佳音频格式。
    /// - Parameter locale: 目标语言区域。
    /// - Returns: 最佳音频格式，若不可用返回 nil。
    func bestAvailableAudioFormat(for locale: Locale) async -> AVAudioFormat?

    /// 启动 SpeechAnalyzer 处理音频流并向 segmentSink 回调转写结果。
    /// - Parameters:
    ///   - config: ASR 配置。
    ///   - sessionOrigin: 会话起点的主机时间（mach ticks）。
    ///   - timeConverter: 时间戳换算器。
    ///   - bufferStream: 输入音频 TimedBuffer 流。
    ///   - segmentSink: 产生文字片段时的回调闭包。
    func run(
        config: ASRConfig,
        sessionOrigin: UInt64,
        timeConverter: TimeConverter,
        bufferStream: AsyncStream<TimedBuffer>,
        segmentSink: @Sendable @escaping (Segment) -> Void
    ) async throws

    /// 强制提交分析器缓冲中的剩余音频并完成。
    func finalizeAndFinishThroughEndOfInput() async throws
}

@available(macOS 26.0, *)
public extension AppleSpeechRunnerProtocol {
    var isAvailable: Bool { true }
}

/// 默认的 macOS 26 SpeechAnalyzer / SpeechTranscriber 运行器。
@available(macOS 26.0, *)
public final class DefaultAppleSpeechRunner: AppleSpeechRunnerProtocol, @unchecked Sendable {
    /// 内部 AnalyzerInput 缓冲容量上限。
    public let bufferLimit: Int
    /// `AnalyzerTimeline` 触发重新定位的正向间隙阈值（秒）。
    public let reanchorThreshold: TimeInterval
    /// 实验性开关：是否在 `SpeechAnalyzer` 开始分析前通过 `AnalysisContext.contextualStrings` 注入热词。
    public let experimentalContextualStrings: Bool
    /// 可选的带权重热词列表（用于按权重排序截断至上限）。
    public let weightedHotwords: [WeightedHotword]

    private let analyzerLock = NSLock()
    private var currentAnalyzer: SpeechAnalyzer?
    private let logger = Logger(subsystem: "com.scribe.asr", category: "AppleSpeechRunner")

    /// 检查系统 `SpeechTranscriber` 是否可用。
    public var isAvailable: Bool {
        SpeechTranscriber.isAvailable
    }

    /// 初始化默认运行器。
    /// - Parameters:
    ///   - bufferLimit: 内部 AnalyzerInput 缓冲上限，默认为 1000。
    ///   - reanchorThreshold: 时间轴重新定位阈值（秒），默认为 0.2。
    ///   - experimentalContextualStrings: 实验性开关，是否在分析前注入 `AnalysisContext.contextualStrings`（默认 `false`）。
    ///   - weightedHotwords: 可选的带权重热词列表（默认为空）。
    public init(
        bufferLimit: Int = 1000,
        reanchorThreshold: TimeInterval = 0.2,
        experimentalContextualStrings: Bool = false,
        weightedHotwords: [WeightedHotword] = []
    ) {
        self.bufferLimit = max(1, bufferLimit)
        self.reanchorThreshold = max(0, reanchorThreshold)
        self.experimentalContextualStrings = experimentalContextualStrings
        self.weightedHotwords = weightedHotwords
    }

    /// 检查指定 Locale 是否支持。
    /// 优先精确匹配（语言+地区/脚本），避免如 zh-TW 被错误匹配为 zh-CN。
    public func isLocaleSupported(_ locale: Locale) async -> Bool {
        let locales = await SpeechTranscriber.supportedLocales
        return AppleSpeechTranscriber.isLocaleSupported(locale, in: locales)
    }

    /// 下载并保留模型资产。
    public func downloadAssetsIfNeeded(for locale: Locale) async throws {
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .installed:
            return
        case .supported, .downloading:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        case .unsupported:
            throw ScribeError.unsupportedLocale(locale.identifier)
        @unknown default:
            break
        }
        _ = try await AssetInventory.reserve(locale: locale)
    }

    /// 获取最佳音频格式。
    public func bestAvailableAudioFormat(for locale: Locale) async -> AVAudioFormat? {
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        if let preferred = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: AudioConverter.standard16kMonoFloat32
        ) {
            return preferred
        }
        return await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
    }

    /// 启动 SpeechAnalyzer 并消费音频流。
    ///
    /// 并发协调保证：
    /// - 使用 `analyzer.analyzeSequence(analyzerInputStream)` 与 `transcriber.results`、输入循环三者组成 `TaskGroup`；
    /// - 任一分析任务（`analyzerTask` 或 `resultTask`）在输入流尚未自然结束前退出或抛错时，
    ///   立即关闭 `analyzerInputContinuation`、取消输入循环与兄弟任务并调用 `analyzer.cancelAndFinishNow()`，
    ///   避免出现「分析器已停、输入仍在写」与持续 backpressure 丢包。
    public func run(
        config: ASRConfig,
        sessionOrigin: UInt64,
        timeConverter: TimeConverter,
        bufferStream: AsyncStream<TimedBuffer>,
        segmentSink: @Sendable @escaping (Segment) -> Void
    ) async throws {
        let transcriber = SpeechTranscriber(locale: config.locale, preset: .timeIndexedProgressiveTranscription)
        let format = await bestAvailableAudioFormat(for: config.locale)
            ?? AudioConverter.standard16kMonoFloat32

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        setCurrentAnalyzer(analyzer)
        defer { setCurrentAnalyzer(nil) }

        if experimentalContextualStrings {
            let strings = AppleSpeechTranscriber.buildContextualStrings(
                hotwords: config.hotwords,
                weightedHotwords: weightedHotwords
            )
            if !strings.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = strings
                do {
                    try await analyzer.setContext(context)
                    logger.info(
                        "DefaultAppleSpeechRunner applied experimental AnalysisContext.contextualStrings (count=\(strings.count, privacy: .public), speaker=\(config.speaker.rawValue, privacy: .public))"
                    )
                } catch {
                    if ASRErrorClassifier.isCancellation(error) {
                        throw error
                    }
                    logger.warning(
                        "DefaultAppleSpeechRunner failed to set AnalysisContext.contextualStrings (count=\(strings.count, privacy: .public), speaker=\(config.speaker.rawValue, privacy: .public), error=\(String(describing: error), privacy: .public)); continuing without contextualStrings"
                    )
                }
            }
        }

        try await analyzer.prepareToAnalyze(in: format)

        // 复用单实例 AudioConverter，避免在 buffer 边界丢失滤波/重采样历史
        let audioConverter = AudioConverter(targetFormat: format)

        let (analyzerInputStream, analyzerInputContinuation) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(bufferLimit)
        )

        let inputEnded = OSAllocatedUnfairLock(initialState: false)
        let logger = self.logger
        let reanchorThreshold = self.reanchorThreshold

        do {
            try await Self.coordinateAnalyzerTasks(
                feedOperation: {
                    defer { analyzerInputContinuation.finish() }
                    var timeline = AnalyzerTimeline(reanchorThreshold: reanchorThreshold)
                    var dropTracker = DropSummaryTracker(logIntervalSeconds: 2.0)

                    for await timedBuffer in bufferStream {
                        if Task.isCancelled {
                            return
                        }

                        let converted = try audioConverter.convert(buffer: timedBuffer.buffer)
                        guard converted.frameLength > 0 else { continue }

                        let step = timeline.advance(
                            hostTime: timedBuffer.hostTime,
                            sessionOrigin: sessionOrigin,
                            timeConverter: timeConverter,
                            frameCount: Int(converted.frameLength),
                            sampleRate: converted.format.sampleRate
                        )

                        if step.didReanchor {
                            let gapStr = String(format: "%.3f", step.gapSeconds)
                            let startStr = String(format: "%.3f", step.startSeconds)
                            logger.info(
                                "DefaultAppleSpeechRunner timeline reanchored (speaker=\(config.speaker.rawValue, privacy: .public), count=\(timeline.reanchorCount, privacy: .public), gap=\(gapStr, privacy: .public)s, newStart=\(startStr, privacy: .public)s)"
                            )
                        }

                        let input = AnalyzerInput(buffer: converted, bufferStartTime: step.bufferStartTime)
                        let yieldResult = analyzerInputContinuation.yield(input)
                        switch yieldResult {
                        case .enqueued:
                            break
                        case .dropped:
                            if let summary = dropTracker.recordDrop(
                                buffer: converted,
                                now: mach_absolute_time(),
                                timeConverter: timeConverter
                            ) {
                                let winDur = String(format: "%.2f", summary.windowDurationSeconds)
                                let totDur = String(format: "%.2f", summary.totalDurationSeconds)
                                logger.warning(
                                    "DefaultAppleSpeechRunner AnalyzerInput dropped due to backpressure (speaker=\(config.speaker.rawValue, privacy: .public), dropped=\(summary.windowCount, privacy: .public), audioDuration=\(winDur, privacy: .public)s, totalDropped=\(summary.totalCount, privacy: .public), totalAudioDuration=\(totDur, privacy: .public)s)"
                                )
                            }
                        case .terminated:
                            // 分析器输入流已关闭，立即停止写入
                            return
                        @unknown default:
                            break
                        }
                    }

                    if let pending = dropTracker.flushPending() {
                        let winDur = String(format: "%.2f", pending.windowDurationSeconds)
                        let totDur = String(format: "%.2f", pending.totalDurationSeconds)
                        logger.warning(
                            "DefaultAppleSpeechRunner AnalyzerInput dropped summary (speaker=\(config.speaker.rawValue, privacy: .public), dropped=\(pending.windowCount, privacy: .public), audioDuration=\(winDur, privacy: .public)s, totalDropped=\(pending.totalCount, privacy: .public), totalAudioDuration=\(totDur, privacy: .public)s)"
                        )
                    }

                    if !Task.isCancelled {
                        inputEnded.withLock { $0 = true }
                    }
                },
                analyzerOperation: {
                    let lastSampleTime = try await analyzer.analyzeSequence(analyzerInputStream)
                    if let lastSampleTime {
                        try await analyzer.finalizeAndFinish(through: lastSampleTime)
                    } else {
                        await analyzer.cancelAndFinishNow()
                    }
                },
                resultsOperation: {
                    var currentSegmentId = UUID()
                    for try await result in transcriber.results {
                        if Task.isCancelled { break }
                        let isFinal = result.isFinal
                        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }

                        let startSec = max(0, result.range.start.seconds)
                        let endSec = max(startSec, result.range.end.seconds)

                        let seg = Segment(
                            id: currentSegmentId,
                            speaker: config.speaker,
                            start: startSec,
                            end: endSec,
                            text: text,
                            isFinal: isFinal
                        )
                        segmentSink(seg)

                        if isFinal {
                            currentSegmentId = UUID()
                        }
                    }
                },
                hasInputEnded: {
                    inputEnded.withLock { $0 }
                },
                onCancel: {
                    analyzerInputContinuation.finish()
                    await analyzer.cancelAndFinishNow()
                }
            )
        } catch {
            if ASRErrorClassifier.isCancellation(error) {
                let errorType = String(describing: type(of: error))
                logger.info(
                    "DefaultAppleSpeechRunner cancelled (speaker=\(config.speaker.rawValue, privacy: .public), errorType=\(errorType, privacy: .public))"
                )
                throw error
            }
            let errorType = String(describing: type(of: error))
            let errorDesc = ASRErrorClassifier.safeErrorDescription(error)
            logger.error(
                "DefaultAppleSpeechRunner failed (speaker=\(config.speaker.rawValue, privacy: .public), errorType=\(errorType, privacy: .public), description=\(errorDesc, privacy: .public))"
            )
            throw ASRErrorClassifier.wrapAsScribeError(error)
        }
    }

    enum CoordinatorOutcome: Sendable {
        case feedCompleted
        case analyzerCompleted
        case resultsCompleted
    }

    static func coordinateAnalyzerTasks(
        feedOperation: @Sendable @escaping () async throws -> Void,
        analyzerOperation: @Sendable @escaping () async throws -> Void,
        resultsOperation: @Sendable @escaping () async throws -> Void,
        hasInputEnded: @Sendable @escaping () -> Bool,
        onCancel: @Sendable @escaping () async -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: CoordinatorOutcome.self) { group in
            group.addTask {
                try await feedOperation()
                return .feedCompleted
            }
            group.addTask {
                try await analyzerOperation()
                return .analyzerCompleted
            }
            group.addTask {
                try await resultsOperation()
                return .resultsCompleted
            }

            do {
                while let outcome = try await group.next() {
                    switch outcome {
                    case .feedCompleted:
                        break
                    case .analyzerCompleted:
                        if !hasInputEnded() {
                            group.cancelAll()
                            await onCancel()
                            if Task.isCancelled {
                                throw CancellationError()
                            }
                            throw ScribeError.underlying("SpeechAnalyzer stopped unexpectedly before end of input")
                        }
                    case .resultsCompleted:
                        if !hasInputEnded() {
                            group.cancelAll()
                            await onCancel()
                            if Task.isCancelled {
                                throw CancellationError()
                            }
                            throw ScribeError.underlying("SpeechTranscriber results ended unexpectedly before end of input")
                        }
                    }
                }
            } catch {
                group.cancelAll()
                await onCancel()
                throw error
            }
        }
    }

    /// 强制提交分析器缓冲中的剩余音频并完成。
    public func finalizeAndFinishThroughEndOfInput() async throws {
        let analyzer = getCurrentAnalyzer()
        try await analyzer?.finalizeAndFinishThroughEndOfInput()
    }

    private func setCurrentAnalyzer(_ analyzer: SpeechAnalyzer?) {
        analyzerLock.lock()
        defer { analyzerLock.unlock() }
        currentAnalyzer = analyzer
    }

    private func getCurrentAnalyzer() -> SpeechAnalyzer? {
        analyzerLock.lock()
        defer { analyzerLock.unlock() }
        return currentAnalyzer
    }
}

/// 基于 Apple SpeechAnalyzer / SpeechTranscriber 的语音转写引擎（仅限 macOS 26.0+）。
///
/// 实现 `Transcriber` 协议：
/// - `feed(_:)` 只入队，非阻塞，可在任意线程调用；
/// - `start(sessionOrigin:)` 记录会话起点并启动后台处理；
/// - 输出 `Segment.start/end` 为相对起点秒数；
/// - `speaker` 取自 `ASRConfig.speaker`；
/// - 内部音频缓冲有界（`.bufferingNewest(bufferLimit)`），防止处理变慢时内存无限堆积；
/// - 分析器运行期失败时在当前实例内自动重建（默认最多重试 3 次，间隔递增，重建期间按上限缓冲并丢弃最旧）；
/// - 重试耗尽或启动失败时以 `ScribeError` 结束 `segments` 流；
/// - `finish()` flush 剩余音频、输出最后的 final 片段并结束流。
///
/// ### 热词支持说明（任务 B-5：**不支持**）
/// 经核查 macOS 26 SDK（`Speech.framework` / `Speech.swiftinterface` 与 `.swiftdoc`）：
/// 1. `SpeechTranscriber` 的初始化器仅接受 `locale`、`preset` 或 `transcriptionOptions`（仅含 `.etiquetteReplacements`）、
///    `reportingOptions`、`attributeOptions`，**无** `ContentHint`、**无**自定义词表或 `SFSpeechLanguageModel.Configuration` 参数；
/// 2. `SpeechAnalyzer` 虽提供 `AnalysisContext.contextualStrings`，但 SDK 官方文档仅在 `DictationTranscriber`（面向旧系统听写模型的模块）
///    的 *"Improve accuracy"* 章节声明支持通过 `AnalysisContext.contextualStrings` 与
///    `DictationTranscriber.ContentHint.customizedLanguage(modelConfiguration:)` 注入上下文词汇；
///    `SpeechTranscriber` 文档未声明消费 `AnalysisContext.contextualStrings`，也未暴露任何热词/自定义词汇接口（与 AGENTS.md 第 9 节一致）。
/// 3. 因此 **`AppleSpeechTranscriber` 不支持热词**。当 `ASRConfig.hotwords` 非空时，热词对该引擎无效，
///    引擎与 `ASRFactoryDecision` 会在日志和决策说明中明确记录。
@available(macOS 26.0, *)
public final class AppleSpeechTranscriber: Transcriber, @unchecked Sendable {
    /// 当前引擎是否支持 `ASRConfig.hotwords` 热词注入（固定为 `false`，见类型文档注释）。
    public static let supportsHotwords: Bool = false
    /// 实验性 `AnalysisContext.contextualStrings` 注入的最大词条数量上限。
    public static let maxContextualStringsCount: Int = 100
    /// ASR 配置。
    public let config: ASRConfig
    /// 时间戳转换器。
    public let timeConverter: TimeConverter
    /// 内部音频缓冲容量上限（默认 1000）。
    public let bufferLimit: Int
    /// 简繁文字规范化器。
    public let scriptNormalizer: any ChineseScriptNormalizing
    /// 运行期自动恢复与时间轴配置。
    public let recoveryOptions: AppleSpeechRecoveryOptions
    /// 可选的带权重热词列表（仅在 `experimentalContextualStrings == true` 时参与排序截断）。
    public let weightedHotwords: [WeightedHotword]
    /// 实验性开关：是否在 `SpeechAnalyzer` 开始分析前通过 `AnalysisContext.contextualStrings` 注入热词（默认 `false`）。
    public let experimentalContextualStrings: Bool

    /// 成功入队待处理的音频 buffer 计数（用于可观测性与测试验证）。
    public private(set) var enqueuedBufferCount: Int = 0
    /// 因队列满、引擎未启动或已结束而被丢弃的音频 buffer 计数。
    public private(set) var droppedBufferCount: Int = 0
    /// 运行期自动重建次数（用于可观测性与测试验证）。
    public private(set) var rebuildCount: Int = 0

    /// 输出的文字片段流。
    ///
    /// 缓冲策略说明：
    /// `segments` 输出流保持无界缓冲（默认 policy）。
    /// 理由：Segment 片段输出频率低，数据量小，属于不可丢失的转写业务结果，
    /// 必须完整交付给下游会话管理器（SessionManager），因此无需也决不能丢弃。
    public var segments: AsyncThrowingStream<Segment, Error> {
        _segmentsStream
    }

    private let _segmentsStream: AsyncThrowingStream<Segment, Error>
    private let _segmentsContinuation: AsyncThrowingStream<Segment, Error>.Continuation

    private let stateLock = NSLock()
    private var isStarted = false
    private var isFinished = false
    private var isInputClosed = false
    private var sessionOrigin: UInt64 = 0

    private var activeRunContinuation: AsyncStream<TimedBuffer>.Continuation?
    private var pendingRebuildBuffers: [TimedBuffer] = []
    private var rebuildSleepTask: Task<Void, Never>?
    private var processingTask: Task<Void, Never>?
    private var dropTracker = DropSummaryTracker(logIntervalSeconds: 2.0)

    // 跨重建代际的 segment ID 隔离：确保重建后绝不复用旧 ID
    private var retiredSegmentIds: Set<UUID> = []
    private var currentGenerationOriginalIds: Set<UUID> = []
    private var currentGenerationIdRemap: [UUID: UUID] = [:]
    private var currentGenerationProducedSegment = false

    private let runner: any AppleSpeechRunnerProtocol
    private let logger = Logger(subsystem: "com.scribe.asr", category: "AppleSpeechTranscriber")

    // MARK: - 静态能力检查与资源准备方法

    /// 检查 SpeechTranscriber 在当前系统上是否可用。
    public static var isAvailable: Bool {
        SpeechTranscriber.isAvailable
    }

    /// 获取 SpeechTranscriber 支持的所有 Locale 列表。
    public static var supportedLocales: [Locale] {
        get async {
            await SpeechTranscriber.supportedLocales
        }
    }

    /// 检查指定 Locale 是否在候选列表中受支持。
    ///
    /// 匹配策略：
    /// 1. 优先精确匹配：标识符完全一致（忽略大小写及下划线/连字符差异），或语言、脚本（Script）、地区（Region）三者完全一致；
    /// 2. 地区与文字限制匹配：若输入明确指定了地区（如 `zh-CN`、`zh-TW`）或文字脚本（如 `zh-Hans`、`zh-Hant`），
    ///    则候选列表中必须存在完全吻合该地区或脚本的项，绝不会将 `zh-TW` 错误回退到 `zh-CN`；
    /// 3. 纯语言代码回退：仅当输入未指定地区且未指定脚本（例如仅提供 `"zh"` 或 `"en"`）时，才回退至按语言代码匹配任意支持项。
    public static func isLocaleSupported(_ locale: Locale, in supportedLocales: [Locale]) -> Bool {
        let targetId = locale.identifier.replacingOccurrences(of: "-", with: "_").lowercased()

        // 1. 规范化标识符精确匹配
        if supportedLocales.contains(where: {
            $0.identifier.replacingOccurrences(of: "-", with: "_").lowercased() == targetId
        }) {
            return true
        }

        let targetLang = locale.language.languageCode?.identifier.lowercased()
        guard let targetLang = targetLang, !targetLang.isEmpty else { return false }
        let targetRegion = locale.region?.identifier.lowercased()
        let targetScript = locale.language.script?.identifier.lowercased()

        // 2. 若指定了 region 或 script，必须严格匹配对应的 region / script
        if targetRegion != nil || targetScript != nil {
            return supportedLocales.contains { candidate in
                guard candidate.language.languageCode?.identifier.lowercased() == targetLang else {
                    return false
                }
                let candRegion = candidate.region?.identifier.lowercased()
                let candScript = candidate.language.script?.identifier.lowercased()

                if let targetRegion = targetRegion, candRegion != targetRegion {
                    return false
                }
                if let targetScript = targetScript, candScript != targetScript {
                    return false
                }
                return true
            }
        }

        // 3. 纯语言代码回退：仅当输入无 region 且无 script 时
        return supportedLocales.contains { candidate in
            candidate.language.languageCode?.identifier.lowercased() == targetLang
        }
    }

    /// 检查指定的 Locale 是否被系统 SpeechTranscriber 支持。
    /// - Parameter locale: 待检查的 Locale。
    /// - Returns: 若系统支持则返回 true。
    public static func isLocaleSupported(_ locale: Locale) async -> Bool {
        let locales = await supportedLocales
        return isLocaleSupported(locale, in: locales)
    }

    /// 下载并保留指定语言的模型资产（若尚未安装）。
    /// - Parameter locale: 需要准备资产的 Locale。
    public static func downloadAssetsIfNeeded(for locale: Locale) async throws {
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .installed:
            return
        case .supported, .downloading:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        case .unsupported:
            throw ScribeError.unsupportedLocale(locale.identifier)
        @unknown default:
            break
        }
        _ = try await AssetInventory.reserve(locale: locale)
    }

    /// 获取针对该语言模块的最佳音频格式。
    /// - Parameter locale: 语言区域。
    /// - Returns: 最佳音频格式。
    public static func bestAvailableAudioFormat(for locale: Locale) async -> AVAudioFormat? {
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        if let preferred = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: AudioConverter.standard16kMonoFloat32
        ) {
            return preferred
        }
        return await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
    }

    // MARK: - 初始化与生命周期

    /// 创建 AppleSpeechTranscriber 实例。
    /// - Parameters:
    ///   - config: ASR 配置。
    ///   - timeConverter: 时间戳转换器。
    ///   - runner: 可选的内部运行器（用于单元测试注入）。
    ///   - bufferLimit: 内部音频缓冲容量上限，默认为 1000。
    ///   - enableScriptNormalization: 是否启用简繁归一化至简体（nil 时根据 config.locale 自动判定）。
    ///   - scriptNormalizer: 可选的简繁规范化器（nil 时根据 enableScriptNormalization 自动配置）。
    ///   - recoveryOptions: 运行期自动恢复与时间轴配置（默认最多重试 3 次，间隔递增）。
    ///   - weightedHotwords: 可选的带权重热词列表（默认为空）。
    ///   - experimentalContextualStrings: 实验性开关，是否在分析前注入 `AnalysisContext.contextualStrings`（默认 `false`）。
    public init(
        config: ASRConfig,
        timeConverter: TimeConverter = TimeConverter(),
        runner: (any AppleSpeechRunnerProtocol)? = nil,
        bufferLimit: Int = 1000,
        enableScriptNormalization: Bool? = nil,
        scriptNormalizer: (any ChineseScriptNormalizing)? = nil,
        recoveryOptions: AppleSpeechRecoveryOptions = .init(),
        weightedHotwords: [WeightedHotword] = [],
        experimentalContextualStrings: Bool = false
    ) {
        self.config = config
        self.timeConverter = timeConverter
        self.bufferLimit = max(1, bufferLimit)
        self.recoveryOptions = recoveryOptions
        self.weightedHotwords = weightedHotwords
        self.experimentalContextualStrings = experimentalContextualStrings
        self.runner = runner ?? DefaultAppleSpeechRunner(
            bufferLimit: bufferLimit,
            reanchorThreshold: recoveryOptions.reanchorThreshold,
            experimentalContextualStrings: experimentalContextualStrings,
            weightedHotwords: weightedHotwords
        )

        let shouldNormalize = enableScriptNormalization ?? ChineseScriptNormalizer.shouldNormalize(for: config.locale)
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
            throw ScribeError.underlying("AppleSpeechTranscriber already started")
        }
        if isFinished {
            throw ScribeError.underlying("AppleSpeechTranscriber has already finished")
        }
        self.sessionOrigin = sessionOrigin
        self.isStarted = true
    }

    /// 创建新一次 `runner.run` 使用的输入流，并将重建期间缓冲的音频按 FIFO 顺序灌入。
    private func syncPrepareNextRunStream() -> AsyncStream<TimedBuffer>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isStarted, !isFinished, !isInputClosed else { return nil }

        let (stream, continuation) = AsyncStream<TimedBuffer>.makeStream(
            bufferingPolicy: .bufferingNewest(bufferLimit)
        )
        if !pendingRebuildBuffers.isEmpty {
            for buffered in pendingRebuildBuffers {
                _ = continuation.yield(buffered)
            }
            pendingRebuildBuffers.removeAll(keepingCapacity: true)
        }
        self.activeRunContinuation = continuation
        self.currentGenerationProducedSegment = false
        return stream
    }

    /// 处理一次 `runner.run` 失败：立即断开并取出旧流 continuation、退休本代所有 segment ID。
    private func syncHandleRunFailure() -> (
        oldContinuation: AsyncStream<TimedBuffer>.Continuation?,
        producedSegment: Bool,
        inputClosed: Bool
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let oldCont = activeRunContinuation
        activeRunContinuation = nil
        let produced = currentGenerationProducedSegment
        currentGenerationProducedSegment = false

        // 退休本代所有已发出的 ID，保证重建后绝不复用
        retiredSegmentIds.formUnion(currentGenerationOriginalIds)
        for remapped in currentGenerationIdRemap.values {
            retiredSegmentIds.insert(remapped)
        }
        currentGenerationOriginalIds.removeAll(keepingCapacity: true)
        currentGenerationIdRemap.removeAll(keepingCapacity: true)

        return (oldCont, produced, isInputClosed || isFinished)
    }

    /// 为当前代际发出的片段解析安全 ID，确保绝不复用重建前的旧 ID，同时保持同代 volatile→final 的 ID 稳定。
    private func syncResolveSegmentId(_ incomingId: UUID) -> UUID {
        stateLock.lock()
        defer { stateLock.unlock() }
        currentGenerationProducedSegment = true

        if let remapped = currentGenerationIdRemap[incomingId] {
            return remapped
        }
        if retiredSegmentIds.contains(incomingId) {
            let freshId = UUID()
            currentGenerationIdRemap[incomingId] = freshId
            return freshId
        }
        currentGenerationOriginalIds.insert(incomingId)
        return incomingId
    }

    private func syncIncrementRebuildCount() {
        stateLock.lock()
        defer { stateLock.unlock() }
        rebuildCount += 1
    }

    private func syncSetRebuildSleepTask(_ task: Task<Void, Never>?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        rebuildSleepTask = task
    }

    private func syncIsInputClosedOrFinished() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isInputClosed || isFinished
    }

    private func syncBeginFinish() -> (
        continuation: AsyncStream<TimedBuffer>.Continuation?,
        sleepTask: Task<Void, Never>?,
        processingTask: Task<Void, Never>?
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isStarted, !isFinished else { return (nil, nil, nil) }
        isInputClosed = true
        let cont = activeRunContinuation
        activeRunContinuation = nil
        let sleep = rebuildSleepTask
        let task = processingTask
        return (cont, sleep, task)
    }

    private func syncFinalizeAndFlushDropSummary() -> DropSummaryTracker.Summary? {
        stateLock.lock()
        defer { stateLock.unlock() }
        isFinished = true
        isInputClosed = true
        activeRunContinuation = nil
        pendingRebuildBuffers.removeAll()
        rebuildSleepTask = nil
        return dropTracker.flushPending()
    }

    private func syncHandleFailureAndTerminate() -> (
        continuation: AsyncStream<TimedBuffer>.Continuation?,
        sleepTask: Task<Void, Never>?,
        dropSummary: DropSummaryTracker.Summary?
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        isFinished = true
        isInputClosed = true
        let cont = activeRunContinuation
        activeRunContinuation = nil
        let sleep = rebuildSleepTask
        rebuildSleepTask = nil
        pendingRebuildBuffers.removeAll()
        let summary = dropTracker.flushPending()
        return (cont, sleep, summary)
    }

    private func appendToPendingRebuildLocked(_ input: TimedBuffer) -> DropSummaryTracker.Summary? {
        var summary: DropSummaryTracker.Summary?
        if pendingRebuildBuffers.count >= bufferLimit {
            let oldest = pendingRebuildBuffers.removeFirst()
            droppedBufferCount += 1
            summary = dropTracker.recordDrop(
                buffer: oldest.buffer,
                now: mach_absolute_time(),
                timeConverter: timeConverter
            )
        }
        pendingRebuildBuffers.append(input)
        enqueuedBufferCount += 1
        return summary
    }

    /// 构造传入 `AnalysisContext.contextualStrings` 的热词列表（纯函数）。
    ///
    /// 规则：
    /// 1. 合并 `weightedHotwords` 与 `hotwords`（`hotwords` 默认权重 `1.0`）；
    /// 2. 修剪首尾空白、过滤空字符串，并按大小写不敏感去重（保留最高权重与最早出现位置）；
    /// 3. 按权重降序排序（相同权重保持原始顺序）；
    /// 4. 截断至 `maxCount`（默认 100 条）。
    public static func buildContextualStrings(
        hotwords: [String],
        weightedHotwords: [WeightedHotword] = [],
        maxCount: Int = maxContextualStringsCount
    ) -> [String] {
        let limit = max(0, maxCount)
        guard limit > 0 else { return [] }
        let ordered = WhisperHotwordPromptBuilder.resolveOrderedHotwords(
            configHotwords: hotwords,
            weightedHotwords: weightedHotwords
        )
        return Array(ordered.prefix(limit).map(\.word))
    }

    // MARK: - Transcriber 接口

    /// 启动引擎。
    /// - Parameter sessionOrigin: 会话起点的主机时间（mach ticks）。
    public func start(sessionOrigin: UInt64) async throws {
        try syncMarkStarted(sessionOrigin: sessionOrigin)

        if experimentalContextualStrings {
            let contextualCount = Self.buildContextualStrings(
                hotwords: config.hotwords,
                weightedHotwords: weightedHotwords
            ).count
            if contextualCount > 0 {
                logger.info(
                    "AppleSpeechTranscriber experimental contextualStrings enabled with \(contextualCount, privacy: .public) term(s) (speaker=\(self.config.speaker.rawValue, privacy: .public))"
                )
            }
        } else {
            let nonEmptyHotwordsCount = config.hotwords
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .count
            if nonEmptyHotwordsCount > 0 {
                logger.info(
                    "AppleSpeechTranscriber does not support hotwords; \(nonEmptyHotwordsCount, privacy: .public) configured hotword(s) will be ignored (speaker=\(self.config.speaker.rawValue, privacy: .public))"
                )
            }
        }

        do {
            guard runner.isAvailable else {
                throw ScribeError.engineUnavailable(.appleSpeech)
            }

            let supported = await runner.isLocaleSupported(config.locale)
            try Task.checkCancellation()
            guard supported else {
                throw ScribeError.unsupportedLocale(config.locale.identifier)
            }

            guard let initialStream = syncPrepareNextRunStream() else {
                throw ScribeError.underlying("AppleSpeechTranscriber failed to initialize input stream")
            }

            let runner = self.runner
            let config = self.config
            let timeConverter = self.timeConverter
            let segContinuation = self._segmentsContinuation
            let scriptNormalizer = self.scriptNormalizer
            let recoveryOptions = self.recoveryOptions
            let logger = self.logger

            self.processingTask = Task { [weak self] in
                guard let self else { return }

                var currentStream: AsyncStream<TimedBuffer>? = initialStream
                var consecutiveFailures = 0

                while let runStream = currentStream {
                    do {
                        try await runner.run(
                            config: config,
                            sessionOrigin: sessionOrigin,
                            timeConverter: timeConverter,
                            bufferStream: runStream,
                            segmentSink: { [weak self] segment in
                                guard let self else { return }
                                let safeId = self.syncResolveSegmentId(segment.id)
                                let normalizedText = scriptNormalizer.normalize(segment.text)
                                let finalSeg = Segment(
                                    id: safeId,
                                    speaker: segment.speaker,
                                    start: segment.start,
                                    end: segment.end,
                                    text: normalizedText,
                                    isFinal: segment.isFinal,
                                    confidence: segment.confidence
                                )
                                segContinuation.yield(finalSeg)
                            }
                        )
                        // 正常完成（输入流已关闭并完成全部 flush）
                        return
                    } catch {
                        let (oldCont, producedSegment, inputClosed) = self.syncHandleRunFailure()
                        oldCont?.finish()

                        if ASRErrorClassifier.isCancellation(error) {
                            let errorType = String(describing: type(of: error))
                            logger.info(
                                "AppleSpeechTranscriber cancelled; finishing segments stream normally (speaker=\(config.speaker.rawValue, privacy: .public), errorType=\(errorType, privacy: .public))"
                            )
                            let (bCont, sleepTask, dropSummary) = self.syncHandleFailureAndTerminate()
                            bCont?.finish()
                            sleepTask?.cancel()
                            if let dropSummary { self.logDropSummary(dropSummary, context: "cancelled") }
                            segContinuation.finish()
                            return
                        }

                        let scribeErr = ASRErrorClassifier.wrapAsScribeError(error)
                        let errorType = String(describing: type(of: error))
                        let errorDesc = ASRErrorClassifier.safeErrorDescription(error)

                        if inputClosed {
                            logger.error(
                                "AppleSpeechTranscriber stopped with error after input closed (speaker=\(config.speaker.rawValue, privacy: .public), errorType=\(errorType, privacy: .public), description=\(errorDesc, privacy: .public))"
                            )
                            let (bCont, sleepTask, dropSummary) = self.syncHandleFailureAndTerminate()
                            bCont?.finish()
                            sleepTask?.cancel()
                            if let dropSummary { self.logDropSummary(dropSummary, context: "shutdown-error") }
                            segContinuation.finish(throwing: scribeErr)
                            return
                        }

                        if producedSegment {
                            consecutiveFailures = 0
                        }

                        consecutiveFailures += 1
                        let maxRetries = recoveryOptions.maxRebuildRetries
                        if consecutiveFailures > maxRetries {
                            logger.error(
                                "AppleSpeechTranscriber rebuild retries exhausted; track stopped (speaker=\(config.speaker.rawValue, privacy: .public), consecutiveFailures=\(consecutiveFailures, privacy: .public), maxRetries=\(maxRetries, privacy: .public), errorType=\(errorType, privacy: .public), description=\(errorDesc, privacy: .public))"
                            )
                            let (bCont, sleepTask, dropSummary) = self.syncHandleFailureAndTerminate()
                            bCont?.finish()
                            sleepTask?.cancel()
                            if let dropSummary { self.logDropSummary(dropSummary, context: "retries-exhausted") }
                            segContinuation.finish(throwing: scribeErr)
                            return
                        }

                        let delay = recoveryOptions.delay(forAttempt: consecutiveFailures)
                        let delayStr = String(format: "%.2f", delay)
                        self.syncIncrementRebuildCount()
                        logger.warning(
                            "AppleSpeechTranscriber rebuilding SpeechAnalyzer (speaker=\(config.speaker.rawValue, privacy: .public), retry=\(consecutiveFailures, privacy: .public)/\(maxRetries, privacy: .public), delay=\(delayStr, privacy: .public)s, errorType=\(errorType, privacy: .public), reason=\(errorDesc, privacy: .public))"
                        )

                        if delay > 0 {
                            let sleepTask = Task<Void, Never> {
                                _ = try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                            }
                            self.syncSetRebuildSleepTask(sleepTask)
                            await sleepTask.value
                            self.syncSetRebuildSleepTask(nil)
                        }

                        if Task.isCancelled || self.syncIsInputClosedOrFinished() {
                            logger.info(
                                "AppleSpeechTranscriber rebuild cancelled (speaker=\(config.speaker.rawValue, privacy: .public))"
                            )
                            if Task.isCancelled {
                                let (bCont, sleepTask, dropSummary) = self.syncHandleFailureAndTerminate()
                                bCont?.finish()
                                sleepTask?.cancel()
                                if let dropSummary { self.logDropSummary(dropSummary, context: "rebuild-cancelled") }
                                segContinuation.finish()
                            }
                            return
                        }

                        currentStream = self.syncPrepareNextRunStream()
                    }
                }
            }
        } catch {
            let (bCont, sleepTask, _) = syncHandleFailureAndTerminate()
            bCont?.finish()
            sleepTask?.cancel()
            if ASRErrorClassifier.isCancellation(error) {
                let errorType = String(describing: type(of: error))
                logger.info(
                    "AppleSpeechTranscriber start cancelled (speaker=\(self.config.speaker.rawValue, privacy: .public), errorType=\(errorType, privacy: .public))"
                )
                _segmentsContinuation.finish()
                throw error
            }
            let scribeError = ASRErrorClassifier.wrapAsScribeError(error)
            let errorType = String(describing: type(of: error))
            let errorDesc = ASRErrorClassifier.safeErrorDescription(error)
            logger.error(
                "AppleSpeechTranscriber failed to start (speaker=\(self.config.speaker.rawValue, privacy: .public), errorType=\(errorType, privacy: .public), description=\(errorDesc, privacy: .public))"
            )
            _segmentsContinuation.finish(throwing: scribeError)
            throw scribeError
        }
    }

    /// 输入一段音频。可在任意线程调用，非阻塞。
    /// - Parameter input: 带时间戳的音频 buffer。若引擎未启动、已结束或缓冲区满，多余数据会被丢弃。
    public func feed(_ input: TimedBuffer) {
        stateLock.lock()

        guard isStarted, !isFinished, !isInputClosed else {
            droppedBufferCount += 1
            stateLock.unlock()
            return
        }

        if let continuation = activeRunContinuation {
            let result = continuation.yield(input)
            switch result {
            case .enqueued:
                enqueuedBufferCount += 1
                stateLock.unlock()
            case .dropped:
                droppedBufferCount += 1
                let summary = dropTracker.recordDrop(
                    buffer: input.buffer,
                    now: mach_absolute_time(),
                    timeConverter: timeConverter
                )
                stateLock.unlock()
                if let summary {
                    logDropSummary(summary, context: "active-stream")
                }
            case .terminated:
                // 失败的 run 刚结束尚未清空 activeRunContinuation：缓存至重建缓冲队列
                let summary = appendToPendingRebuildLocked(input)
                stateLock.unlock()
                if let summary {
                    logDropSummary(summary, context: "rebuild-buffer")
                }
            @unknown default:
                stateLock.unlock()
            }
        } else {
            // 重建退避期间：按上限缓冲，超出时丢弃最旧的
            let summary = appendToPendingRebuildLocked(input)
            stateLock.unlock()
            if let summary {
                logDropSummary(summary, context: "rebuild-buffer")
            }
        }
    }

    /// 结束输入并等待所有结果输出。
    public func finish() async {
        let (continuation, sleepTask, task) = syncBeginFinish()
        continuation?.finish()
        sleepTask?.cancel()
        if let task = task {
            await task.value
        }
        if let dropSummary = syncFinalizeAndFlushDropSummary() {
            logDropSummary(dropSummary, context: "finish")
        }
        _segmentsContinuation.finish()
    }

    /// 强制提交分析器缓冲中的剩余音频并完成。
    public func finalizeAndFinishThroughEndOfInput() async throws {
        try await runner.finalizeAndFinishThroughEndOfInput()
    }

    // MARK: - 内部辅助方法

    private func logDropSummary(_ summary: DropSummaryTracker.Summary, context: String) {
        let winDur = String(format: "%.2f", summary.windowDurationSeconds)
        let totDur = String(format: "%.2f", summary.totalDurationSeconds)
        logger.warning(
            "AppleSpeechTranscriber audio buffer dropped (speaker=\(self.config.speaker.rawValue, privacy: .public), context=\(context, privacy: .public), dropped=\(summary.windowCount, privacy: .public), audioDuration=\(winDur, privacy: .public)s, totalDropped=\(summary.totalCount, privacy: .public), totalAudioDuration=\(totDur, privacy: .public)s)"
        )
    }
}
