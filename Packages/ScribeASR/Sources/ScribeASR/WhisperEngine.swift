import AVFoundation
import Foundation
import os
import ScribeCore
import WhisperKit

/// Whisper 转写后端协议，解耦具体 WhisperKit 实例以支持测试注入与 Mock。
public protocol WhisperTranscribing: AnyObject, Sendable {
    /// 对给定的浮点采样数组进行转写。
    /// - Parameters:
    ///   - audioArray: 16 kHz 单声道 Float32 采样数组。
    ///   - decodeOptions: 解码参数配置（语言、温度、特殊 token 过滤等）。
    /// - Returns: 转写结果列表。
    func transcribe(
        audioArray: [Float],
        decodeOptions: DecodingOptions?
    ) async throws -> [TranscriptionResult]
}

/// 默认的 WhisperKit 后端封装。
public final class WhisperKitBackend: WhisperTranscribing, @unchecked Sendable {
    /// 底层持有的 WhisperKit 实例。
    public let whisperKit: WhisperKit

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
/// 实现 `Transcriber` 协议：
/// - `feed(_:)` 只入队，非阻塞，可在任意线程调用；
/// - `start(sessionOrigin:)` 记录会话起点并启动后台处理；
/// - 输出 `Segment.start/end` 为相对会话起点的秒数；
/// - `speaker` 取自 `ASRConfig.speaker`；
/// - 内部音频缓冲有界（`.bufferingNewest(bufferLimit)`），防止处理变慢时内存无限堆积；
/// - 运行期错误或启动失败时以 `ScribeError` 结束 `segments` 流；
/// - `finish()` flush 剩余音频、输出最后的 final 片段并正常结束流。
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

    /// 成功入队待处理的音频 buffer 计数（用于可观测性与测试验证）。
    public private(set) var enqueuedBufferCount: Int = 0
    /// 因队列满、引擎未启动或已结束而被丢弃的音频 buffer 计数。
    public private(set) var droppedBufferCount: Int = 0

    /// 输出的文字片段流。
    ///
    /// 缓冲策略说明：
    /// `segments` 输出流保持无界缓冲（默认 policy）。
    /// 理由：Segment 片段生成频率较低（通常数秒才产生一条），数据量极小（仅包含短文本和时间戳元数据），
    /// 且属于绝对不可丢弃的最终/临时转写业务数据，下游消费者（如 SessionManager）必须完整接收，因此不得进行丢弃截断。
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

    private let logger = Logger(subsystem: "com.scribe.asr", category: "WhisperEngine")
    private var lastDropLogHostTime: UInt64 = 0

    /// 创建 Whisper 引擎实例。
    /// - Parameters:
    ///   - config: ASR 配置（包含语言、热词、引擎种类、说话方）。
    ///   - modelName: Whisper 模型名（如 "openai_whisper-tiny"），为 nil 时使用默认轻量模型。
    ///   - modelFolder: 本地已有 CoreML 模型目录路径（为 nil 时从 Hub 下载）。
    ///   - backend: 可选的转写后端，主要用于单元测试注入 Mock。
    ///   - timeConverter: 时间戳转换器。
    ///   - bufferLimit: 内部音频缓冲容量上限，默认为 1000（约 30 秒音频）。
    public init(
        config: ASRConfig,
        modelName: String? = nil,
        modelFolder: String? = nil,
        backend: (any WhisperTranscribing)? = nil,
        timeConverter: TimeConverter = TimeConverter(),
        bufferLimit: Int = 1000
    ) {
        self.config = config
        self.modelName = modelName
        self.modelFolder = modelFolder
        self.backend = backend
        self.timeConverter = timeConverter
        self.bufferLimit = max(1, bufferLimit)

        var continuation: AsyncThrowingStream<Segment, Error>.Continuation!
        self._segmentsStream = AsyncThrowingStream<Segment, Error> { c in
            continuation = c
        }
        self._segmentsContinuation = continuation
    }

    // MARK: - 同步状态管理方法（避免在 async 语境中调用 NSLock 导致编译器警告）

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
            // 验证语言配置
            let languageCode = config.locale.language.languageCode?.identifier ?? config.locale.identifier
            if languageCode.isEmpty {
                throw ScribeError.unsupportedLocale(config.locale.identifier)
            }

            // 初始化后端（如果未注入）
            if self.backend == nil {
                do {
                    let resolvedModel = modelFolder != nil ? nil : (modelName ?? "openai_whisper-tiny")
                    // verbose 改为 false，logLevel 改为 .error，避免转写文本进入控制台日志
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

            // 启动后台处理 Task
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

    // MARK: - 内部处理逻辑

    private func logDropRateLimited(droppedCount: Int) {
        let now = mach_absolute_time()
        if timeConverter.ticksToSeconds(now >= lastDropLogHostTime ? now - lastDropLogHostTime : 0) >= 2.0 {
            lastDropLogHostTime = now
            logger.warning("WhisperEngine audio buffer dropped due to backpressure (total dropped: \(droppedCount, privacy: .public))")
        }
    }

    private func processAudioStream(_ stream: AsyncStream<TimedBuffer>) async {
        guard let backend = self.backend else {
            let bContinuation = syncHandleFailureAndTerminate()
            bContinuation?.finish()
            _segmentsContinuation.finish(throwing: ScribeError.engineUnavailable(.whisper))
            return
        }

        var accumulatedSamples: [Float] = []
        var chunkStartHostTime: UInt64?
        // 默认按 ~3 秒切块（3 * 16000 = 48000 samples）
        let chunkThreshold = 48000

        var decodeOptions = DecodingOptions()
        let lang = config.locale.language.languageCode?.identifier ?? "zh"
        decodeOptions.language = lang
        decodeOptions.task = .transcribe
        decodeOptions.temperature = 0.0
        decodeOptions.suppressBlank = true
        decodeOptions.skipSpecialTokens = true
        decodeOptions.verbose = false

        do {
            for await timedBuffer in stream {
                // 重采样为 16 kHz Float32 单声道（复用实例级别的 AudioConverter）
                let converted = try audioConverter.convert(buffer: timedBuffer.buffer)
                let samples = AudioConverter.extractFloatChannel(from: converted)
                guard !samples.isEmpty else { continue }

                if chunkStartHostTime == nil {
                    chunkStartHostTime = timedBuffer.hostTime
                }
                accumulatedSamples.append(contentsOf: samples)

                if accumulatedSamples.count >= chunkThreshold {
                    let samplesToTranscribe = accumulatedSamples
                    let hostTime = chunkStartHostTime ?? timedBuffer.hostTime
                    accumulatedSamples.removeAll(keepingCapacity: true)
                    chunkStartHostTime = nil

                    try await transcribeChunk(
                        samples: samplesToTranscribe,
                        chunkHostTime: hostTime,
                        backend: backend,
                        decodeOptions: decodeOptions
                    )
                }
            }

            // 处理尾部剩余音频
            if !accumulatedSamples.isEmpty, let hostTime = chunkStartHostTime {
                try await transcribeChunk(
                    samples: accumulatedSamples,
                    chunkHostTime: hostTime,
                    backend: backend,
                    decodeOptions: decodeOptions
                )
            }
        } catch {
            let scribeError = (error as? ScribeError) ?? ScribeError.underlying("Whisper transcription failed: \(error.localizedDescription)")
            let bContinuation = syncHandleFailureAndTerminate()
            bContinuation?.finish()
            _segmentsContinuation.finish(throwing: scribeError)
        }
    }

    private func transcribeChunk(
        samples: [Float],
        chunkHostTime: UInt64,
        backend: any WhisperTranscribing,
        decodeOptions: DecodingOptions
    ) async throws {
        let results = try await backend.transcribe(
            audioArray: samples,
            decodeOptions: decodeOptions
        )

        let chunkStartRelSec = timeConverter.secondsBetween(origin: sessionOrigin, target: chunkHostTime)

        for result in results {
            for segment in result.segments {
                let cleanedText = Self.sanitizeSpecialTokens(segment.text)
                guard !cleanedText.isEmpty else { continue }

                let segStart = max(0, chunkStartRelSec + TimeInterval(segment.start))
                let segEnd = max(segStart, chunkStartRelSec + TimeInterval(segment.end))

                let s = Segment(
                    id: UUID(),
                    speaker: config.speaker,
                    start: segStart,
                    end: segEnd,
                    text: cleanedText,
                    isFinal: true
                )
                _segmentsContinuation.yield(s)
            }
        }
    }

    /// 兜底去除形如 `<|...|>` 的 Whisper 特殊 token 并修剪空白。
    /// - Parameter text: 原始转写文本。
    /// - Returns: 去除特殊 token 后的正文。
    public static func sanitizeSpecialTokens(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|.*?\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
