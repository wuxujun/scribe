@preconcurrency import AVFoundation
import Foundation
import os
import ScribeCore

/// 音频文件写入器抽象协议（支持生产 `AVAudioFile` 与测试故障注入替身）。
public protocol AudioTrackFileWriting: AnyObject, Sendable {
    /// 文件 URL。
    var fileURL: URL { get }
    /// 写入时的客户端处理格式（16 kHz 单声道 Float32 PCM）。
    var processingFormat: AVAudioFormat { get }
    /// 将一段 PCM buffer 写入底层文件。
    func write(from buffer: AVAudioPCMBuffer) throws
    /// 冲刷并关闭底层音频文件（幂等）。
    func close()
}

/// 基于 `AVAudioFile` 的 AAC (`.m4a`) 单声道音频文件写入器。
public final class AVAudioTrackFileWriter: AudioTrackFileWriting, @unchecked Sendable {
    public let fileURL: URL
    public let processingFormat: AVAudioFormat
    private var audioFile: AVAudioFile?

    /// 创建并打开 AAC `.m4a` 音频文件。
    /// - Parameters:
    ///   - fileURL: 目标 `.m4a` 文件路径。
    ///   - sampleRate: 采样率（默认 16,000 Hz）。
    ///   - bitRate: AAC 编码目标比特率（bps，例如 32,000）。
    public init(fileURL: URL, sampleRate: Double, bitRate: Int) throws {
        self.fileURL = fileURL
        guard let procFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw StorageError.invalidData("Failed to create 16 kHz mono Float32 processing format")
        }
        self.processingFormat = procFormat

        let settings: [String: Any]
        if fileURL.pathExtension.lowercased() == "caf" {
            // 录制期暂存 CAF：LPCM 16-bit 单声道，崩溃时已刷盘样本可直接修复头并恢复
            settings = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        } else {
            settings = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: bitRate,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
            ]
        }

        self.audioFile = try AVAudioFile(
            forWriting: fileURL,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    public func write(from buffer: AVAudioPCMBuffer) throws {
        guard buffer.frameLength > 0 else { return }
        guard let file = audioFile else {
            throw StorageError.invalidData("AVAudioFile is already closed for \(fileURL.lastPathComponent)")
        }
        try file.write(from: buffer)
    }

    public func close() {
        // macOS 15+ 提供显式 close()；同时置 nil 释放句柄以确保立即冲刷 m4a 尾部元数据与 moov atom
        audioFile?.close()
        audioFile = nil
    }

    deinit {
        audioFile?.close()
    }
}

/// 创建单轨音频文件写入器的工厂闭包类型（`(fileURL, sampleRate, bitRate) throws -> AudioTrackFileWriting`）。
public typealias AudioTrackFileWriterFactory = @Sendable (URL, Double, Int) throws -> any AudioTrackFileWriting

/// 单轨 CAF -> M4A 转码闭包类型（`(cafURL, m4aURL, sampleRate, bitRate) async throws -> Void`）。
public typealias AudioTrackTranscoder = @Sendable (URL, URL, Double, Int) async throws -> Void

/// `AudioArchiveWriter` 配置项。
///
/// ### AAC 语音比特率选择依据（任务 D-6b 第 1 条）
/// - Scribe 采集管线（`ScreenCaptureKitCapture`）输出的 `me` 与 `remote` 均为 **16 kHz 单声道** 语音流
///   （奈奎斯特截止频率 8 kHz，覆盖完整宽带语音 Wideband Speech 50 Hz–7 kHz 的基频与谐波共振峰）。
/// - 根据 **ITU-T P.863 (POLQA)** 与 **EBU Tech 3324 / MPEG-4 Audio (ISO/IEC 14496-3)** 针对单声道语音的听感评测：
///   - MPEG-4 AAC-LC 在 16 kHz–24 kHz 采样率、单声道下，每位（bit/sample）压缩比在 **2.0–3.0 bits/sample**（即 16 kHz 下 **32–48 kbps**）时可达到接近透明的语音清晰度（MOS > 4.0），无明显金属伪影或预回声；
///   - Apple `CoreAudio` 硬件/软件 AAC-LC 编码器在 16 kHz 单声道下的推荐码率区间即为 **24–48 kbps**；
///   - 默认选用 **32 kbps (`32_000` bps)**：单轨每小时仅约 **14.4 MB**，双轨（`me.m4a` + `remote.m4a`）合计每小时仅约 **28.8 MB**（若配置为 48 kbps 则双轨约 43.2 MB/小时），
///     在长时间（2 小时以上）会议存档的磁盘占用与语音回放清晰度之间取得最佳平衡。
public struct AudioArchiveConfiguration: Sendable, Equatable {
    /// 默认 AAC 编码比特率：32,000 bps (32 kbps)，适合 16 kHz 单声道宽带语音。
    public static let defaultBitRate: Int = 32_000
    /// 推荐的语音比特率范围：32 kbps – 48 kbps（允许调用方按需自定义，内部夹紧至合理范围 16–128 kbps）。
    public static let recommendedSpeechBitRateRange: ClosedRange<Int> = 32_000...48_000

    /// AAC 编码比特率（bps），默认 `32_000`（32 kbps）。
    public var bitRate: Int
    /// 归档文件目标采样率（Hz），默认 `16_000`（与采集输出一致）。
    public var sampleRate: Double
    /// 每路异步写入流的最大积压 buffer 数量，默认 `1500`（约 15–30 秒音频）。
    /// 积压超过上限时采用 `.bufferingNewest` 策略丢弃最旧 buffer 并计数。
    public var maxBufferBacklog: Int
    /// 后续连续包触发重新定位并补静音的正向时间间隙阈值（秒），默认 `0.2`（200 ms）。
    public var reanchorThreshold: TimeInterval
    /// 后续连续包触发时钟漂移兜底裁剪的累计偏早阈值（秒），默认 `0.5`（500 ms）。
    public var driftLimit: TimeInterval
    /// 单次补静音分块写入的最大帧数，默认 `16_000`（1 秒静音块），避免长暂停一次性分配超大内存。
    public var silenceChunkFrames: AVAudioFrameCount

    /// 兼容属性：等同于 `reanchorThreshold`。
    public var gapThreshold: TimeInterval {
        get { reanchorThreshold }
        set { reanchorThreshold = max(0, newValue) }
    }

    /// 兼容属性：等同于 `driftLimit`。
    public var jitterTolerance: TimeInterval {
        get { driftLimit }
        set { driftLimit = max(0, newValue) }
    }

    /// 创建音频归档配置。
    /// - Parameters:
    ///   - bitRate: AAC 比特率（bps），默认 `32_000`（32 kbps）。
    ///   - sampleRate: 目标采样率（Hz），默认 `16_000`。
    ///   - maxBufferBacklog: 单轨异步缓冲队列上限，默认 `1500`。
    ///   - reanchorThreshold: 触发重新定位补静音的正向间隙阈值（秒），默认 `0.2`。
    ///   - driftLimit: 触发时钟漂移兜底裁剪的负向偏早阈值（秒），默认 `0.5`。
    ///   - silenceChunkFrames: 分块写入静音的单块帧数，默认 `16_000`。
    public init(
        bitRate: Int = AudioArchiveConfiguration.defaultBitRate,
        sampleRate: Double = 16_000,
        maxBufferBacklog: Int = 1500,
        reanchorThreshold: TimeInterval = AudioArchiveTimeline.defaultReanchorThreshold,
        driftLimit: TimeInterval = AudioArchiveTimeline.defaultDriftLimit,
        silenceChunkFrames: AVAudioFrameCount = 16_000
    ) {
        self.bitRate = min(max(16_000, bitRate), 128_000)
        self.sampleRate = max(8_000, sampleRate)
        self.maxBufferBacklog = max(1, maxBufferBacklog)
        self.reanchorThreshold = max(0, reanchorThreshold)
        self.driftLimit = max(0, driftLimit)
        self.silenceChunkFrames = max(256, silenceChunkFrames)
    }

    /// 兼容旧参数名的初始化方法。
    public init(
        bitRate: Int = AudioArchiveConfiguration.defaultBitRate,
        sampleRate: Double = 16_000,
        maxBufferBacklog: Int = 1500,
        gapThreshold: TimeInterval,
        jitterTolerance: TimeInterval,
        silenceChunkFrames: AVAudioFrameCount = 16_000
    ) {
        self.init(
            bitRate: bitRate,
            sampleRate: sampleRate,
            maxBufferBacklog: maxBufferBacklog,
            reanchorThreshold: gapThreshold,
            driftLimit: jitterTolerance,
            silenceChunkFrames: silenceChunkFrames
        )
    }
}

/// `AudioArchiveWriter` 运行指标快照（用于可观测性与单元测试断言）。
public struct AudioArchiveMetrics: Sendable, Equatable {
    /// 我方（`me.m4a`）已写入的总样本帧数（含补齐的静音帧）。
    public var meWrittenFrames: Int64
    /// 对方（`remote.m4a`）已写入的总样本帧数（含补齐的静音帧）。
    public var remoteWrittenFrames: Int64
    /// 我方已插入的静音帧总数。
    public var meSilenceFramesInserted: Int64
    /// 对方已插入的静音帧总数。
    public var remoteSilenceFramesInserted: Int64
    /// 我方因时间重叠或早于起点被丢弃的样本帧总数。
    public var meOverlapFramesDropped: Int64
    /// 对方因时间重叠或早于起点被丢弃的样本帧总数。
    public var remoteOverlapFramesDropped: Int64
    /// 我方发生正向大间隙重新定位（Reanchor）的次数（不含首包初始定位）。
    public var meReanchorCount: Int
    /// 对方发生正向大间隙重新定位（Reanchor）的次数（不含首包初始定位）。
    public var remoteReanchorCount: Int
    /// 我方观测到的最大正向时间偏差（秒，`>= 0`）。
    public var meMaxPositiveDriftSeconds: TimeInterval
    /// 对方观测到的最大正向时间偏差（秒，`>= 0`）。
    public var remoteMaxPositiveDriftSeconds: TimeInterval
    /// 我方观测到的最大负向时间偏差（秒，`<= 0`）。
    public var meMaxNegativeDriftSeconds: TimeInterval
    /// 对方观测到的最大负向时间偏差（秒，`<= 0`）。
    public var remoteMaxNegativeDriftSeconds: TimeInterval
    /// 因有界缓冲队列满而被丢弃的最旧 buffer 总数（两路合计）。
    public var droppedBacklogBufferCount: Int
    /// 底层文件打开或写入失败的次数（两路合计；任何失败均不抛给调用方）。
    public var writeFailureCount: Int

    public init(
        meWrittenFrames: Int64 = 0,
        remoteWrittenFrames: Int64 = 0,
        meSilenceFramesInserted: Int64 = 0,
        remoteSilenceFramesInserted: Int64 = 0,
        meOverlapFramesDropped: Int64 = 0,
        remoteOverlapFramesDropped: Int64 = 0,
        meReanchorCount: Int = 0,
        remoteReanchorCount: Int = 0,
        meMaxPositiveDriftSeconds: TimeInterval = 0,
        remoteMaxPositiveDriftSeconds: TimeInterval = 0,
        meMaxNegativeDriftSeconds: TimeInterval = 0,
        remoteMaxNegativeDriftSeconds: TimeInterval = 0,
        droppedBacklogBufferCount: Int = 0,
        writeFailureCount: Int = 0
    ) {
        self.meWrittenFrames = meWrittenFrames
        self.remoteWrittenFrames = remoteWrittenFrames
        self.meSilenceFramesInserted = meSilenceFramesInserted
        self.remoteSilenceFramesInserted = remoteSilenceFramesInserted
        self.meOverlapFramesDropped = meOverlapFramesDropped
        self.remoteOverlapFramesDropped = remoteOverlapFramesDropped
        self.meReanchorCount = meReanchorCount
        self.remoteReanchorCount = remoteReanchorCount
        self.meMaxPositiveDriftSeconds = meMaxPositiveDriftSeconds
        self.remoteMaxPositiveDriftSeconds = remoteMaxPositiveDriftSeconds
        self.meMaxNegativeDriftSeconds = meMaxNegativeDriftSeconds
        self.remoteMaxNegativeDriftSeconds = remoteMaxNegativeDriftSeconds
        self.droppedBacklogBufferCount = droppedBacklogBufferCount
        self.writeFailureCount = writeFailureCount
    }
}

/// 进程运行环境检测（包内独立判断，遵守 AGENTS.md 第 1 节第 14 条测试隔离约束）。
enum StorageRuntimeEnvironment {
    /// 当前进程是否由 XCTest 单元测试驱动。
    static let isRunningUnitTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }()

    /// 单元测试进程专用的隔离临时 Application Support 根目录（进程生命周期内保持一致）。
    static let isolatedTestBaseDirectoryURL: URL = {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeAudioTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }()
}

/// 会话双路音频归档写入器（Actor，任务 D-6b）。
///
/// 核心职责与契约：
/// 1. **目录与编码格式**：
///    - 每个会话对应一个独立目录：`Application Support/Scribe/Audio/<sessionId>/`；
///    - 目录内包含 `me.m4a`（麦克风）与 `remote.m4a`（系统声音）两个单声道 AAC 文件（`AVAudioFile` + `kAudioFormatMPEG4AAC`）；
///    - 比特率可配置，默认 `32 kbps`（适合 16 kHz 单声道语音，双路每小时合计约 28.8 MB）；
/// 2. **时间轴对齐**：
///    - 两个文件均以同一个 `sessionOrigin`（mach ticks）为 `0.0` 秒起点；
///    - 根据 `TimedBuffer.hostTime` 计算写入位置：出现正向间隙（暂停/恢复、上游丢弃、单路晚启动）时自动补齐静音帧，
///      出现重叠时裁剪丢弃重叠部分；以 `Int64` 样本帧计数追踪时间轴，累计误差有界；
/// 3. **非阻塞入队与独立写入 Task**：
///    - 提供 `nonisolated func append(_ buffer: TimedBuffer, speaker: Speaker)`（以及可直接赋值给 `SessionManager.AudioTap` 的 `audioTap` 属性）；
///    - 入队时立即在内存中完成只读 PCM 采样拷贝并送入有界 `AsyncStream`（`.bufferingNewest(maxBufferBacklog)`），
///      积压超过上限时自动丢弃最旧 buffer 并计数（限频日志）；
///    - 实际文件打开、重采样/裁剪、静音填充与 `AVAudioFile.write` 全部在独立后台 `Task` 中串行执行，绝不阻塞音频转发任务；
///    - **容错隔离**：任何目录创建失败、编码器初始化失败或磁盘写入错误均在内部捕获并记录到 `os.Logger`（`privacy: .public`），
///      绝不向调用方抛出，绝不影响实时转写与 `SessionRecorder` 片段落盘；
/// 4. **收尾与持久化写回（`finish`）**：
///    - `finish(updating:in:)` 停止接收新音频、等待后台写入任务冲刷并关闭两个 `.m4a` 文件，
///      返回相对 `Application Support` 的目录路径 `"Scribe/Audio/<sessionId>"`；
///    - 若传入了 `repository`（或会话 ID 已存在于数据库），自动将相对路径写入 `SessionRecord.audioPath`；
/// 5. **清理与测试隔离**：
///    - 提供 `AudioArchiveWriter.deleteAudio(sessionId:baseDirectoryURL:)`，且 `GRDBScribeRepository.deleteSession` / `discard` 删除会话时一并清理对应音频目录；
///    - 当 `StorageRuntimeEnvironment.isRunningUnitTests` 为 `true` 且未显式指定 `baseDirectoryURL` 时，
///      默认基目录自动切换到临时目录（遵守 AGENTS.md 第 1 节第 14 条测试隔离要求）。
public actor AudioArchiveWriter {
    /// 会话 ID。
    public nonisolated let sessionId: UUID
    /// 音频归档配置。
    public nonisolated let configuration: AudioArchiveConfiguration
    /// 时间戳换算器。
    public nonisolated let timeConverter: AudioHostTimeConverter
    /// 对应 `Application Support` 的根目录 URL（生产环境为 `~/Library/Application Support`，测试中为临时目录）。
    public nonisolated let baseDirectoryURL: URL

    /// 当前会话在 `Application Support` 下的相对路径（格式：`"Scribe/Audio/<sessionId>"`），用于写入 `SessionRecord.audioPath`。
    public nonisolated var relativeAudioPath: String {
        Self.relativeAudioPath(for: sessionId)
    }

    /// 当前会话音频目录的绝对 URL（`<baseDirectoryURL>/Scribe/Audio/<sessionId>`）。
    public nonisolated var sessionDirectoryURL: URL {
        Self.sessionDirectoryURL(for: sessionId, baseDirectoryURL: baseDirectoryURL)
    }

    /// 我方（麦克风）录制期暂存 CAF 文件 `me.caf` 的绝对 URL。
    public nonisolated var meStagingFileURL: URL {
        sessionDirectoryURL.appendingPathComponent("me.caf", isDirectory: false)
    }

    /// 对方（系统声音）录制期暂存 CAF 文件 `remote.caf` 的绝对 URL。
    public nonisolated var remoteStagingFileURL: URL {
        sessionDirectoryURL.appendingPathComponent("remote.caf", isDirectory: false)
    }

    /// 我方（麦克风）音频文件 `me.m4a` 的绝对 URL。
    public nonisolated var meFileURL: URL {
        sessionDirectoryURL.appendingPathComponent("me.m4a", isDirectory: false)
    }

    /// 对方（系统声音）音频文件 `remote.m4a` 的绝对 URL。
    public nonisolated var remoteFileURL: URL {
        sessionDirectoryURL.appendingPathComponent("remote.m4a", isDirectory: false)
    }

    /// 可直接注入给 `SessionManager(audioTap:)` 的非阻塞旁路闭包。
    public nonisolated var audioTap: @Sendable (TimedBuffer, Speaker) -> Void {
        { [weak self] timedBuffer, speaker in
            self?.append(timedBuffer, speaker: speaker)
        }
    }

    // MARK: - 内部输入流与状态

    /// 入队时拷贝后的独立音频块（避免与转写器共享可变 `AVAudioPCMBuffer` 引用）。
    struct QueuedAudioChunk: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        let hostTime: UInt64
    }

    /// 跨线程原子指标与会话起点状态（供 `nonisolated func append` 与 `actor` 共享）。
    final class SharedState: @unchecked Sendable {
        private let lock = NSLock()
        private var _sessionOrigin: UInt64?
        private var _isAcceptingInput: Bool = true
        private var _droppedBacklogCount: Int = 0
        private var _writeFailureCount: Int = 0

        init(initialOrigin: UInt64?) {
            self._sessionOrigin = initialOrigin
        }

        var sessionOrigin: UInt64? {
            lock.withLock { _sessionOrigin }
        }

        func setSessionOrigin(_ origin: UInt64) {
            lock.withLock {
                _sessionOrigin = origin
            }
        }

        /// 若尚未显式设置 `sessionOrigin`，则以首个到达的 `hostTime` 兜底初始化并返回当前 `sessionOrigin`。
        func resolveOrInitializeOrigin(fallbackHostTime: UInt64) -> UInt64 {
            lock.withLock {
                if let existing = _sessionOrigin {
                    return existing
                }
                _sessionOrigin = fallbackHostTime
                return fallbackHostTime
            }
        }

        var isAcceptingInput: Bool {
            lock.withLock { _isAcceptingInput }
        }

        func closeInput() -> Bool {
            lock.withLock {
                let wasOpen = _isAcceptingInput
                _isAcceptingInput = false
                return wasOpen
            }
        }

        @discardableResult
        func incrementDroppedBacklog() -> Int {
            lock.withLock {
                _droppedBacklogCount += 1
                return _droppedBacklogCount
            }
        }

        @discardableResult
        func incrementWriteFailure() -> Int {
            lock.withLock {
                _writeFailureCount += 1
                return _writeFailureCount
            }
        }

        var counts: (droppedBacklog: Int, writeFailures: Int) {
            lock.withLock { (_droppedBacklogCount, _writeFailureCount) }
        }
    }

    private nonisolated let sharedState: SharedState
    private nonisolated let transcoder: AudioTrackTranscoder
    private nonisolated let meContinuation: AsyncStream<QueuedAudioChunk>.Continuation
    private nonisolated let remoteContinuation: AsyncStream<QueuedAudioChunk>.Continuation
    private nonisolated let logger = Logger(subsystem: "com.scribe.storage", category: "AudioArchiveWriter")

    private var meWriterTask: Task<AudioArchiveTimeline, Never>?
    private var remoteWriterTask: Task<AudioArchiveTimeline, Never>?
    private var completedMeTimeline = AudioArchiveTimeline()
    private var completedRemoteTimeline = AudioArchiveTimeline()
    private var isFinished = false
    private var finishedRelativePath: String?

    // MARK: - 初始化

    /// 创建会话双路音频归档写入器。
    ///
    /// - Parameters:
    ///   - sessionId: 会话唯一标识（对应子目录 `<sessionId>`）。
    ///   - sessionOrigin: 会话起点（mach ticks）；若在构造时尚未启动 `SessionManager`，可传 `nil`，
    ///     随后通过 `start(sessionOrigin:)` 设置，或在首包到达时自动以首包 `hostTime` 锚定。
    ///   - configuration: 编码与时间轴配置（默认 32 kbps AAC、16 kHz 单声道、上限 1500 buffer）。
    ///   - baseDirectoryURL: 对应 `Application Support` 的基目录；传 `nil` 时自动调用 `AudioArchiveWriter.defaultBaseDirectoryURL()`
    ///     （单元测试环境下自动隔离到临时目录，生产环境下为系统 `Application Support`）。
    ///   - timeConverter: mach ticks 与秒的换算器，默认使用系统时基。
    ///   - fileWriterFactory: 单轨文件写入器工厂，默认使用 `AVAudioTrackFileWriter`（单元测试可注入故障替身）。
    ///   - transcoder: `finish()` 时将暂存 `.caf` 转码为 `.m4a` 的执行器，默认使用 `AudioArchiveRecovery.transcodeCAFToM4A`。
    public init(
        sessionId: UUID,
        sessionOrigin: UInt64? = nil,
        configuration: AudioArchiveConfiguration = AudioArchiveConfiguration(),
        baseDirectoryURL: URL? = nil,
        timeConverter: AudioHostTimeConverter = AudioHostTimeConverter(),
        fileWriterFactory: @escaping AudioTrackFileWriterFactory = { url, sampleRate, bitRate in
            try AVAudioTrackFileWriter(fileURL: url, sampleRate: sampleRate, bitRate: bitRate)
        },
        transcoder: @escaping AudioTrackTranscoder = { cafURL, m4aURL, sampleRate, bitRate in
            try await AudioArchiveRecovery.transcodeCAFToM4A(
                from: cafURL,
                to: m4aURL,
                sampleRate: sampleRate,
                bitRate: bitRate
            )
        }
    ) {
        self.sessionId = sessionId
        self.configuration = configuration
        self.timeConverter = timeConverter
        self.baseDirectoryURL = baseDirectoryURL ?? Self.defaultBaseDirectoryURL()
        self.transcoder = transcoder
        let state = SharedState(initialOrigin: sessionOrigin)
        self.sharedState = state

        // 显式设置有界缓冲策略：.bufferingNewest(maxBufferBacklog)
        // 上限：默认 1500 个 buffer（约 15–30 秒音频）。
        // 丢弃策略：当磁盘 I/O 变慢导致积压超过上限时，丢弃最旧的 buffer（drop oldest），
        // 后续到达的 buffer 会经由 AudioArchiveTimeline 按 hostTime 自动补齐静音，保证时间轴不漂移、内存有界。
        let (meStream, meCont) = AsyncStream<QueuedAudioChunk>.makeStream(
            bufferingPolicy: .bufferingNewest(configuration.maxBufferBacklog)
        )
        let (remoteStream, remoteCont) = AsyncStream<QueuedAudioChunk>.makeStream(
            bufferingPolicy: .bufferingNewest(configuration.maxBufferBacklog)
        )
        self.meContinuation = meCont
        self.remoteContinuation = remoteCont

        let sessionDir = Self.sessionDirectoryURL(for: sessionId, baseDirectoryURL: self.baseDirectoryURL)
        let meCAFURL = sessionDir.appendingPathComponent("me.caf", isDirectory: false)
        let remoteCAFURL = sessionDir.appendingPathComponent("remote.caf", isDirectory: false)
        let logger = self.logger

        self.meWriterTask = Self.spawnTrackWriterTask(
            speaker: .me,
            fileURL: meCAFURL,
            sessionDirectoryURL: sessionDir,
            stream: meStream,
            configuration: configuration,
            timeConverter: timeConverter,
            sharedState: state,
            fileWriterFactory: fileWriterFactory,
            logger: logger
        )
        self.remoteWriterTask = Self.spawnTrackWriterTask(
            speaker: .remote,
            fileURL: remoteCAFURL,
            sessionDirectoryURL: sessionDir,
            stream: remoteStream,
            configuration: configuration,
            timeConverter: timeConverter,
            sharedState: state,
            fileWriterFactory: fileWriterFactory,
            logger: logger
        )
    }

    deinit {
        meContinuation.finish()
        remoteContinuation.finish()
    }

    // MARK: - 会话起点与非阻塞写入

    /// 设置或更新会话起点时间戳（mach ticks）。
    /// - Parameter sessionOrigin: 与 `SessionManager.sessionOrigin` 相同的会话起点。
    public nonisolated func setSessionOrigin(_ sessionOrigin: UInt64) {
        sharedState.setSessionOrigin(sessionOrigin)
    }

    /// 非阻塞入队一段音频 buffer（可在 `SessionManager.audioTap` 或任意线程直接调用）。
    ///
    /// - 遵守 `SessionManager.AudioTap` 约束：
    ///   1. 对传入的 `timedBuffer.buffer` 仅做只读拷贝，绝不修改原 buffer；
    ///   2. 仅通过 `AsyncStream.Continuation.yield` 非阻塞入队，不做磁盘 I/O 或编码；
    ///   3. 若积压超过 `configuration.maxBufferBacklog`，由 `.bufferingNewest` 自动丢弃最旧 buffer 并计数（限频日志）。
    /// - Parameters:
    ///   - timedBuffer: 采集输出的带时间戳音频 buffer。
    ///   - speaker: 说话人通道（`.me` 或 `.remote`）。
    public nonisolated func append(_ timedBuffer: TimedBuffer, speaker: Speaker) {
        guard sharedState.isAcceptingInput else { return }
        guard timedBuffer.buffer.frameLength > 0 else { return }

        guard let copiedBuffer = Self.copyPCMBufferReadOnly(timedBuffer.buffer) else {
            let failures = sharedState.incrementWriteFailure()
            if failures == 1 || failures % 100 == 0 {
                logger.error("AudioArchiveWriter failed to copy incoming PCM buffer (speaker=\(speaker.rawValue, privacy: .public), count=\(failures, privacy: .public))")
            }
            return
        }

        let chunk = QueuedAudioChunk(buffer: copiedBuffer, hostTime: timedBuffer.hostTime)
        let continuation = (speaker == .me) ? meContinuation : remoteContinuation
        let yieldResult = continuation.yield(chunk)
        if case .dropped = yieldResult {
            let dropped = sharedState.incrementDroppedBacklog()
            if dropped == 1 || dropped % 100 == 0 {
                logger.warning("AudioArchiveWriter backlog full, dropped oldest buffer (speaker=\(speaker.rawValue, privacy: .public), totalDropped=\(dropped, privacy: .public))")
            }
        }
    }

    /// Actor 隔离的写入便捷方法（内部转发至 `append(_:speaker:)`，绝不抛错）。
    public func write(_ timedBuffer: TimedBuffer, speaker: Speaker) {
        append(timedBuffer, speaker: speaker)
    }

    // MARK: - 收尾与持久化 (finish)

    /// 冲刷剩余缓冲并关闭 `me.m4a` 与 `remote.m4a`，可选将相对路径写回 `SessionRecord` 与数据库。
    ///
    /// - Parameters:
    ///   - sessionRecord: 可选的 `SessionRecord` inout 引用；若完成时至少有一个音频文件成功落盘，
    ///     则将其 `audioPath` 设为相对 `Application Support` 的目录路径（`"Scribe/Audio/<sessionId>"`）。
    ///   - repository: 可选的 `ScribeRepository`；若提供，自动更新数据库中对应会话的 `audioPath`（失败只记录日志，不抛给调用方）。
    /// - Returns: 若成功生成归档目录，返回相对 `Application Support` 的路径（`"Scribe/Audio/<sessionId>"`）；
    ///   若因磁盘故障未能创建任何有效音频文件则返回 `nil`。
    @discardableResult
    public func finish(
        repository: (any ScribeRepository)? = nil
    ) async -> String? {
        if isFinished {
            if let path = finishedRelativePath, let repository {
                await persistAudioPath(path, to: repository)
            }
            return finishedRelativePath
        }

        _ = sharedState.closeInput()
        meContinuation.finish()
        remoteContinuation.finish()

        if let meTask = meWriterTask {
            completedMeTimeline = await meTask.value
            meWriterTask = nil
        }
        if let remoteTask = remoteWriterTask {
            completedRemoteTimeline = await remoteTask.value
            remoteWriterTask = nil
        }

        await Self.finalizeTrack(
            speaker: .me,
            cafURL: meStagingFileURL,
            m4aURL: meFileURL,
            writtenFrames: completedMeTimeline.writtenFrames,
            sampleRate: configuration.sampleRate,
            bitRate: configuration.bitRate,
            transcoder: transcoder,
            sharedState: sharedState,
            logger: logger
        )
        await Self.finalizeTrack(
            speaker: .remote,
            cafURL: remoteStagingFileURL,
            m4aURL: remoteFileURL,
            writtenFrames: completedRemoteTimeline.writtenFrames,
            sampleRate: configuration.sampleRate,
            bitRate: configuration.bitRate,
            transcoder: transcoder,
            sharedState: sharedState,
            logger: logger
        )

        isFinished = true

        // 检查两个音轨是否至少有一个 .m4a 或保留的 .caf 存在于目录中
        let fm = FileManager.default
        let hasMeFile = fm.fileExists(atPath: meFileURL.path) || fm.fileExists(atPath: meStagingFileURL.path)
        let hasRemoteFile = fm.fileExists(atPath: remoteFileURL.path) || fm.fileExists(atPath: remoteStagingFileURL.path)

        guard hasMeFile || hasRemoteFile else {
            finishedRelativePath = nil
            return nil
        }

        let relPath = relativeAudioPath
        finishedRelativePath = relPath

        if let repository {
            await persistAudioPath(relPath, to: repository)
        }

        return relPath
    }

    /// 冲刷并关闭音频文件，同时原地更新传入的 `SessionRecord.audioPath` 并可选持久化到仓储。
    /// - Parameters:
    ///   - session: 需要原地更新 `audioPath` 的 `SessionRecord`。
    ///   - repository: 可选的数据库仓储；若提供则将更新后的会话写回数据库。
    /// - Returns: 相对 `Application Support` 的音频目录路径（若写入完全失败则为 `nil`）。
    @discardableResult
    public func finish(
        updating session: inout SessionRecord,
        in repository: (any ScribeRepository)? = nil
    ) async -> String? {
        let relPath = await finish(repository: nil)
        if let relPath {
            session.audioPath = relPath
            if let repository {
                let updatedSession = session
                do {
                    if try await repository.fetchSessionAsync(id: updatedSession.id) != nil {
                        try await repository.updateSessionAsync(updatedSession)
                    } else {
                        try await repository.saveSessionAsync(updatedSession)
                    }
                } catch {
                    logger.error("AudioArchiveWriter failed to update SessionRecord.audioPath in repository: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        return relPath
    }

    /// 获取当前（或 `finish()` 后）的运行指标快照。
    public var metrics: AudioArchiveMetrics {
        let (dropped, failures) = sharedState.counts
        return AudioArchiveMetrics(
            meWrittenFrames: completedMeTimeline.writtenFrames,
            remoteWrittenFrames: completedRemoteTimeline.writtenFrames,
            meSilenceFramesInserted: completedMeTimeline.totalSilenceFramesInserted,
            remoteSilenceFramesInserted: completedRemoteTimeline.totalSilenceFramesInserted,
            meOverlapFramesDropped: completedMeTimeline.totalOverlapFramesDropped,
            remoteOverlapFramesDropped: completedRemoteTimeline.totalOverlapFramesDropped,
            meReanchorCount: completedMeTimeline.reanchorCount,
            remoteReanchorCount: completedRemoteTimeline.reanchorCount,
            meMaxPositiveDriftSeconds: completedMeTimeline.maxPositiveDriftSeconds,
            remoteMaxPositiveDriftSeconds: completedRemoteTimeline.maxPositiveDriftSeconds,
            meMaxNegativeDriftSeconds: completedMeTimeline.maxNegativeDriftSeconds,
            remoteMaxNegativeDriftSeconds: completedRemoteTimeline.maxNegativeDriftSeconds,
            droppedBacklogBufferCount: dropped,
            writeFailureCount: failures
        )
    }

    private func persistAudioPath(_ relativePath: String, to repository: any ScribeRepository) async {
        do {
            if var existing = try await repository.fetchSessionAsync(id: sessionId) {
                existing.audioPath = relativePath
                try await repository.updateSessionAsync(existing)
            }
        } catch {
            logger.error("AudioArchiveWriter failed to persist audioPath for session \(self.sessionId.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - 目录路径与清理 (deleteAudio)

    /// 返回默认的 `Application Support` 基目录 URL。
    /// - 生产环境：`~/Library/Application Support`
    /// - 单元测试环境（`StorageRuntimeEnvironment.isRunningUnitTests == true`）：进程级隔离临时目录（遵守 AGENTS.md 第 1 节第 14 条）。
    public nonisolated static func defaultBaseDirectoryURL() -> URL {
        if StorageRuntimeEnvironment.isRunningUnitTests {
            return StorageRuntimeEnvironment.isolatedTestBaseDirectoryURL
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    /// 生成指定会话相对 `Application Support` 的路径（`"Scribe/Audio/<sessionId>"`）。
    public nonisolated static func relativeAudioPath(for sessionId: UUID) -> String {
        "Scribe/Audio/\(sessionId.uuidString)"
    }

    /// 生成指定会话音频目录的绝对 URL（`<baseDirectoryURL>/Scribe/Audio/<sessionId>`）。
    public nonisolated static func sessionDirectoryURL(
        for sessionId: UUID,
        baseDirectoryURL: URL? = nil
    ) -> URL {
        let base = baseDirectoryURL ?? defaultBaseDirectoryURL()
        return base
            .appendingPathComponent("Scribe", isDirectory: true)
            .appendingPathComponent("Audio", isDirectory: true)
            .appendingPathComponent(sessionId.uuidString, isDirectory: true)
    }

    /// 根据 `SessionRecord.audioPath`（相对 `Application Support` 的路径）解析出绝对目录 URL。
    public nonisolated static func resolveDirectoryURL(
        relativeAudioPath: String,
        baseDirectoryURL: URL? = nil
    ) -> URL {
        let base = baseDirectoryURL ?? defaultBaseDirectoryURL()
        return base.appendingPathComponent(relativeAudioPath, isDirectory: true)
    }

    /// 删除指定会话的音频归档目录（`<baseDirectoryURL>/Scribe/Audio/<sessionId>/`）。
    ///
    /// - 目录不存在时静默成功（幂等）；
    /// - 删除失败时记录日志但不向调用方抛错，保证会话删除流程不因残留文件权限问题而中断。
    /// - Parameters:
    ///   - sessionId: 要清理音频的会话 ID。
    ///   - baseDirectoryURL: 对应 `Application Support` 的基目录；默认使用 `defaultBaseDirectoryURL()`。
    /// - Returns: 若目录原本存在且被成功删除返回 `true`，目录不存在或删除失败返回 `false`。
    @discardableResult
    public nonisolated static func deleteAudio(
        sessionId: UUID,
        baseDirectoryURL: URL? = nil
    ) -> Bool {
        let dirURL = sessionDirectoryURL(for: sessionId, baseDirectoryURL: baseDirectoryURL)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dirURL.path) else {
            return false
        }
        do {
            try fm.removeItem(at: dirURL)
            return true
        } catch {
            let log = Logger(subsystem: "com.scribe.storage", category: "AudioArchiveWriter")
            log.error("Failed to delete audio directory for session \(sessionId.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - 独立写入 Task 与 PCM 处理

    private nonisolated static func finalizeTrack(
        speaker: Speaker,
        cafURL: URL,
        m4aURL: URL,
        writtenFrames: Int64,
        sampleRate: Double,
        bitRate: Int,
        transcoder: @escaping AudioTrackTranscoder,
        sharedState: SharedState,
        logger: Logger
    ) async {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cafURL.path) else { return }

        if writtenFrames <= 0 {
            try? fm.removeItem(at: cafURL)
            return
        }

        do {
            try await Task.detached(priority: .utility) {
                try await transcoder(cafURL, m4aURL, sampleRate, bitRate)
            }.value
            do {
                try fm.removeItem(at: cafURL)
            } catch {
                logger.warning("AudioArchiveWriter transcoded \(m4aURL.lastPathComponent, privacy: .public) but failed to remove staging \(cafURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        } catch {
            _ = sharedState.incrementWriteFailure()
            logger.error("AudioArchiveWriter failed to transcode \(cafURL.lastPathComponent, privacy: .public) to \(m4aURL.lastPathComponent, privacy: .public) (speaker=\(speaker.rawValue, privacy: .public), CAF preserved): \(error.localizedDescription, privacy: .public)")
        }
    }

    private nonisolated static func spawnTrackWriterTask(
        speaker: Speaker,
        fileURL: URL,
        sessionDirectoryURL: URL,
        stream: AsyncStream<QueuedAudioChunk>,
        configuration: AudioArchiveConfiguration,
        timeConverter: AudioHostTimeConverter,
        sharedState: SharedState,
        fileWriterFactory: @escaping AudioTrackFileWriterFactory,
        logger: Logger
    ) -> Task<AudioArchiveTimeline, Never> {
        Task.detached(priority: .utility) {
            var timeline = AudioArchiveTimeline(
                sampleRate: configuration.sampleRate,
                reanchorThreshold: configuration.reanchorThreshold,
                driftLimit: configuration.driftLimit
            )

            // 1. 创建会话目录并打开 AAC 文件
            var trackWriter: (any AudioTrackFileWriting)?
            do {
                try FileManager.default.createDirectory(
                    at: sessionDirectoryURL,
                    withIntermediateDirectories: true
                )
                trackWriter = try fileWriterFactory(
                    fileURL,
                    configuration.sampleRate,
                    configuration.bitRate
                )
            } catch {
                _ = sharedState.incrementWriteFailure()
                logger.error("AudioArchiveWriter failed to initialize \(fileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }

            defer {
                trackWriter?.close()
            }

            let targetFormat = trackWriter?.processingFormat
                ?? AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: configuration.sampleRate,
                    channels: 1,
                    interleaved: false
                )!

            var converter: AVAudioConverter?
            var converterSourceFormat: AVAudioFormat?

            for await chunk in stream {
                guard let writer = trackWriter else {
                    // 文件初始化已失败：继续排空流，统计失败，不阻塞上游
                    continue
                }

                let origin = sharedState.resolveOrInitializeOrigin(fallbackHostTime: chunk.hostTime)

                // 2. 如输入格式与目标 16kHz Mono Float32 不同，执行格式转换
                let normalizedBuffer: AVAudioPCMBuffer
                do {
                    normalizedBuffer = try Self.normalizeBuffer(
                        chunk.buffer,
                        targetFormat: targetFormat,
                        converter: &converter,
                        converterSourceFormat: &converterSourceFormat
                    )
                } catch {
                    let failures = sharedState.incrementWriteFailure()
                    if failures <= 5 || failures % 100 == 0 {
                        logger.error("AudioArchiveWriter format conversion failed (speaker=\(speaker.rawValue, privacy: .public), count=\(failures, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                    }
                    continue
                }

                guard normalizedBuffer.frameLength > 0 else { continue }

                // 3. 推进时间轴：计算需要前置插入的静音帧数、以及重叠裁剪后的有效区间
                let plan = timeline.advance(
                    hostTime: chunk.hostTime,
                    sessionOrigin: origin,
                    timeConverter: timeConverter,
                    frameCount: normalizedBuffer.frameLength
                )

                if plan.didTriggerDriftTrim {
                    let count = timeline.driftTrimCount
                    if count <= 5 || count % 100 == 0 {
                        logger.warning(
                            "AudioArchiveWriter negative drift exceeded driftLimit (\(configuration.driftLimit, privacy: .public)s), trimmed \(plan.droppedOverlapFrames, privacy: .public) overlapping frame(s) (speaker=\(speaker.rawValue, privacy: .public), drift=\(plan.observedDriftSeconds, privacy: .public)s, count=\(count, privacy: .public))"
                        )
                    }
                }

                // 4. 如存在正向间隙（暂停/晚启动/丢包），分块写入静音帧
                if plan.silenceFramesToPrepend > 0 {
                    do {
                        try Self.writeSilenceFrames(
                            count: plan.silenceFramesToPrepend,
                            chunkSize: configuration.silenceChunkFrames,
                            format: targetFormat,
                            to: writer
                        )
                    } catch {
                        let failures = sharedState.incrementWriteFailure()
                        if failures <= 5 || failures % 100 == 0 {
                            logger.error("AudioArchiveWriter failed writing silence padding (speaker=\(speaker.rawValue, privacy: .public), count=\(failures, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                        }
                    }
                }

                // 5. 写入裁剪重叠后的实际音频帧
                if plan.framesToWrite > 0 {
                    do {
                        let slice = try Self.sliceBuffer(
                            normalizedBuffer,
                            offset: plan.sourceFrameOffset,
                            length: plan.framesToWrite,
                            format: targetFormat
                        )
                        try writer.write(from: slice)
                    } catch {
                        let failures = sharedState.incrementWriteFailure()
                        if failures <= 5 || failures % 100 == 0 {
                            logger.error("AudioArchiveWriter failed writing audio frames (speaker=\(speaker.rawValue, privacy: .public), count=\(failures, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                        }
                    }
                }
            }

            return timeline
        }
    }

    /// 只读深拷贝输入 `AVAudioPCMBuffer`，遵守 `SessionManager.AudioTap` 不得修改原 buffer 的契约。
    private nonisolated static func copyPCMBufferReadOnly(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = source.frameLength
        guard frames > 0 else { return nil }
        let format = source.format
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return nil
        }
        copy.frameLength = frames
        let channels = Int(format.channelCount)

        switch format.commonFormat {
        case .pcmFormatFloat32:
            if format.isInterleaved {
                guard let srcPtr = source.floatChannelData?[0],
                      let dstPtr = copy.floatChannelData?[0] else { return nil }
                dstPtr.update(from: srcPtr, count: Int(frames) * channels)
            } else {
                guard let srcChannels = source.floatChannelData,
                      let dstChannels = copy.floatChannelData else { return nil }
                for ch in 0..<channels {
                    dstChannels[ch].update(from: srcChannels[ch], count: Int(frames))
                }
            }
        case .pcmFormatInt16:
            if format.isInterleaved {
                guard let srcPtr = source.int16ChannelData?[0],
                      let dstPtr = copy.int16ChannelData?[0] else { return nil }
                dstPtr.update(from: srcPtr, count: Int(frames) * channels)
            } else {
                guard let srcChannels = source.int16ChannelData,
                      let dstChannels = copy.int16ChannelData else { return nil }
                for ch in 0..<channels {
                    dstChannels[ch].update(from: srcChannels[ch], count: Int(frames))
                }
            }
        case .pcmFormatInt32:
            if format.isInterleaved {
                guard let srcPtr = source.int32ChannelData?[0],
                      let dstPtr = copy.int32ChannelData?[0] else { return nil }
                dstPtr.update(from: srcPtr, count: Int(frames) * channels)
            } else {
                guard let srcChannels = source.int32ChannelData,
                      let dstChannels = copy.int32ChannelData else { return nil }
                for ch in 0..<channels {
                    dstChannels[ch].update(from: srcChannels[ch], count: Int(frames))
                }
            }
        default:
            let srcList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
            let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            guard srcList.count == dstList.count else { return nil }
            for i in 0..<srcList.count {
                guard let srcData = srcList[i].mData,
                      let dstData = dstList[i].mData else { return nil }
                let byteCount = Int(min(srcList[i].mDataByteSize, dstList[i].mDataByteSize))
                memcpy(dstData, srcData, byteCount)
                dstList[i].mDataByteSize = UInt32(byteCount)
            }
        }
        return copy
    }

    /// 将输入 buffer 统一为目标单声道 Float32 格式（若已是相同格式则直接 O(1) 返回）。
    private nonisolated static func normalizeBuffer(
        _ buffer: AVAudioPCMBuffer,
        targetFormat: AVAudioFormat,
        converter: inout AVAudioConverter?,
        converterSourceFormat: inout AVAudioFormat?
    ) throws -> AVAudioPCMBuffer {
        let srcFormat = buffer.format
        if srcFormat.sampleRate == targetFormat.sampleRate &&
           srcFormat.channelCount == targetFormat.channelCount &&
           srcFormat.commonFormat == .pcmFormatFloat32 &&
           !srcFormat.isInterleaved {
            return buffer
        }

        if converter == nil || converterSourceFormat != srcFormat {
            guard let newConverter = AVAudioConverter(from: srcFormat, to: targetFormat) else {
                throw StorageError.invalidData("Failed to create AVAudioConverter from \(srcFormat) to \(targetFormat)")
            }
            converter = newConverter
            converterSourceFormat = srcFormat
        }

        guard let activeConverter = converter else {
            throw StorageError.invalidData("AVAudioConverter unavailable")
        }

        let ratio = targetFormat.sampleRate / max(1, srcFormat.sampleRate)
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio) + 32)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(1, capacity)) else {
            throw StorageError.invalidData("Failed to allocate converted AVAudioPCMBuffer")
        }

        var hasProvidedInput = false
        var conversionError: NSError?
        let status = activeConverter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if hasProvidedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            hasProvidedInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        if let conversionError {
            throw conversionError
        }
        if status == .error {
            throw StorageError.invalidData("AVAudioConverter returned error status")
        }
        return outputBuffer
    }

    /// 分块向文件写入指定帧数的静音数据。
    private nonisolated static func writeSilenceFrames(
        count totalSilenceFrames: AVAudioFrameCount,
        chunkSize: AVAudioFrameCount,
        format: AVAudioFormat,
        to writer: any AudioTrackFileWriting
    ) throws {
        var remaining = totalSilenceFrames
        let blockCapacity = min(remaining, max(256, chunkSize))
        guard let silenceBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockCapacity) else {
            throw StorageError.invalidData("Failed to allocate silence buffer")
        }
        if let chData = silenceBuffer.floatChannelData {
            for ch in 0..<Int(format.channelCount) {
                chData[ch].initialize(repeating: 0, count: Int(blockCapacity))
            }
        }

        while remaining > 0 {
            let currentFrames = min(remaining, blockCapacity)
            silenceBuffer.frameLength = currentFrames
            try writer.write(from: silenceBuffer)
            remaining -= currentFrames
        }
    }

    /// 截取单声道 Float32 PCM buffer 的子区间（当 offset == 0 且 length == buffer.frameLength 时零拷贝返回原 buffer）。
    private nonisolated static func sliceBuffer(
        _ buffer: AVAudioPCMBuffer,
        offset: AVAudioFrameCount,
        length: AVAudioFrameCount,
        format: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        if offset == 0 && length == buffer.frameLength {
            return buffer
        }
        guard offset + length <= buffer.frameLength, length > 0 else {
            throw StorageError.invalidData("Invalid slice range offset=\(offset), length=\(length), total=\(buffer.frameLength)")
        }
        guard let sliced = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
              let srcPtr = buffer.floatChannelData?[0],
              let dstPtr = sliced.floatChannelData?[0] else {
            throw StorageError.invalidData("Failed to allocate sliced buffer")
        }
        sliced.frameLength = length
        dstPtr.update(from: srcPtr.advanced(by: Int(offset)), count: Int(length))
        return sliced
    }
}
