import AVFoundation
import CoreMedia
import Foundation
import os
import ScribeCore
import Speech

/// macOS 26 SpeechAnalyzer 运行协议，支持测试 Mock 注入。
@available(macOS 26.0, *)
public protocol AppleSpeechRunnerProtocol: Sendable {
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

/// 默认的 macOS 26 SpeechAnalyzer / SpeechTranscriber 运行器。
@available(macOS 26.0, *)
public final class DefaultAppleSpeechRunner: AppleSpeechRunnerProtocol, @unchecked Sendable {
    /// 内部 AnalyzerInput 缓冲容量上限。
    public let bufferLimit: Int

    private var analyzer: SpeechAnalyzer?
    private let logger = Logger(subsystem: "com.scribe.asr", category: "AppleSpeechRunner")
    private var lastDropLogHostTime: UInt64 = 0

    /// 初始化默认运行器。
    /// - Parameter bufferLimit: 内部 AnalyzerInput 缓冲上限，默认为 1000。
    public init(bufferLimit: Int = 1000) {
        self.bufferLimit = max(1, bufferLimit)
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
        return await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
    }

    /// 启动 SpeechAnalyzer 并消费音频流。
    public func run(
        config: ASRConfig,
        sessionOrigin: UInt64,
        timeConverter: TimeConverter,
        bufferStream: AsyncStream<TimedBuffer>,
        segmentSink: @Sendable @escaping (Segment) -> Void
    ) async throws {
        let transcriber = SpeechTranscriber(locale: config.locale, preset: .timeIndexedProgressiveTranscription)
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            ?? AudioConverter.standard16kMonoFloat32

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        try await analyzer.prepareToAnalyze(in: format)

        // 复用单实例 AudioConverter，避免在 buffer 边界丢失滤波/重采样历史
        let audioConverter = AudioConverter(targetFormat: format)

        let (analyzerInputStream, analyzerInputContinuation) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(bufferLimit)
        )

        // 启动分析器
        let analyzerTask = Task {
            try await analyzer.start(inputSequence: analyzerInputStream)
        }

        // 收集结果 Task
        var currentSegmentId = UUID()
        let resultTask = Task {
            for try await result in transcriber.results {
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
        }

        // 消费输入的 TimedBuffer 并转为 AnalyzerInput（带基于 sessionOrigin 的相对起始时间）
        for await timedBuffer in bufferStream {
            let converted = try audioConverter.convert(buffer: timedBuffer.buffer)
            let relSec = timeConverter.secondsBetween(origin: sessionOrigin, target: timedBuffer.hostTime)
            let cmStartTime = CMTime(seconds: max(0, relSec), preferredTimescale: 10_000_000)
            let yieldResult = analyzerInputContinuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: cmStartTime))
            if case .dropped = yieldResult {
                let now = mach_absolute_time()
                if timeConverter.ticksToSeconds(now >= lastDropLogHostTime ? now - lastDropLogHostTime : 0) >= 2.0 {
                    lastDropLogHostTime = now
                    logger.warning("DefaultAppleSpeechRunner AnalyzerInput buffer dropped due to backpressure")
                }
            }
        }

        analyzerInputContinuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        _ = try await analyzerTask.value
        _ = try await resultTask.value
    }

    /// 强制提交分析器缓冲中的剩余音频并完成。
    public func finalizeAndFinishThroughEndOfInput() async throws {
        try await analyzer?.finalizeAndFinishThroughEndOfInput()
    }
}

/// 基于 Apple SpeechAnalyzer 的语音转写引擎（仅限 macOS 26.0+）。
///
/// 实现 `Transcriber` 协议：
/// - `feed(_:)` 只入队，非阻塞，可在任意线程调用；
/// - `start(sessionOrigin:)` 记录会话起点并启动后台处理；
/// - 输出 `Segment.start/end` 为相对起点秒数；
/// - `speaker` 取自 `ASRConfig.speaker`；
/// - 内部音频缓冲有界（`.bufferingNewest(bufferLimit)`），防止处理变慢时内存无限堆积；
/// - 运行期错误或启动失败时以 `ScribeError` 结束 `segments` 流；
/// - `finish()` flush 剩余音频、输出最后的 final 片段并结束流。
@available(macOS 26.0, *)
public final class AppleSpeechTranscriber: Transcriber, @unchecked Sendable {
    /// ASR 配置。
    public let config: ASRConfig
    /// 时间戳转换器。
    public let timeConverter: TimeConverter
    /// 内部音频缓冲容量上限（默认 1000）。
    public let bufferLimit: Int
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
    private var sessionOrigin: UInt64 = 0

    private var bufferStreamContinuation: AsyncStream<TimedBuffer>.Continuation?
    private var processingTask: Task<Void, Never>?
    private let runner: any AppleSpeechRunnerProtocol

    private let logger = Logger(subsystem: "com.scribe.asr", category: "AppleSpeechTranscriber")
    private var lastDropLogHostTime: UInt64 = 0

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
    public init(
        config: ASRConfig,
        timeConverter: TimeConverter = TimeConverter(),
        runner: (any AppleSpeechRunnerProtocol)? = nil,
        bufferLimit: Int = 1000,
        enableScriptNormalization: Bool? = nil,
        scriptNormalizer: (any ChineseScriptNormalizing)? = nil
    ) {
        self.config = config
        self.timeConverter = timeConverter
        self.bufferLimit = max(1, bufferLimit)
        self.runner = runner ?? DefaultAppleSpeechRunner(bufferLimit: bufferLimit)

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
            guard Self.isAvailable else {
                throw ScribeError.engineUnavailable(.appleSpeech)
            }

            let supported = await runner.isLocaleSupported(config.locale)
            guard supported else {
                throw ScribeError.unsupportedLocale(config.locale.identifier)
            }

            let (bufferStream, continuation) = AsyncStream<TimedBuffer>.makeStream(
                bufferingPolicy: .bufferingNewest(bufferLimit)
            )

            syncSetupBufferStream(continuation)

            let runner = self.runner
            let config = self.config
            let timeConverter = self.timeConverter
            let segContinuation = self._segmentsContinuation
            let scriptNormalizer = self.scriptNormalizer

            self.processingTask = Task { [weak self] in
                do {
                    try await runner.run(
                        config: config,
                        sessionOrigin: sessionOrigin,
                        timeConverter: timeConverter,
                        bufferStream: bufferStream,
                        segmentSink: { segment in
                            let normalizedText = scriptNormalizer.normalize(segment.text)
                            let finalSeg = Segment(
                                id: segment.id,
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
                } catch {
                    let scribeErr = (error as? ScribeError) ?? ScribeError.underlying(error.localizedDescription)
                    let bContinuation = self?.syncHandleFailureAndTerminate()
                    bContinuation?.finish()
                    segContinuation.finish(throwing: scribeErr)
                }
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
    /// - Parameter input: 带时间戳的音频 buffer。若引擎未启动、已结束或缓冲区满，多余数据会被丢弃。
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

    /// 结束输入并等待所有结果输出。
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

    /// 强制提交分析器缓冲中的剩余音频并完成。
    public func finalizeAndFinishThroughEndOfInput() async throws {
        try await runner.finalizeAndFinishThroughEndOfInput()
    }

    // MARK: - 内部辅助方法

    private func logDropRateLimited(droppedCount: Int) {
        let now = mach_absolute_time()
        if timeConverter.ticksToSeconds(now >= lastDropLogHostTime ? now - lastDropLogHostTime : 0) >= 2.0 {
            lastDropLogHostTime = now
            logger.warning("AppleSpeechTranscriber audio buffer dropped due to backpressure (total dropped: \(droppedCount, privacy: .public))")
        }
    }
}
