import Foundation
import ScribeCore

/// 音频转发门控（线程安全，非阻塞）。
private final class FeedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var _isOpen = true

    var isOpen: Bool {
        lock.withLock { _isOpen }
    }

    func close() {
        lock.withLock { _isOpen = false }
    }
}

/// 录制会话管理器（Actor）。
///
/// 职责：
/// - 驱动会话状态机：`idle` → `preparing` → `recording` ⇄ `paused` → `finishing` → `done`。
/// - 构造器注入 `AudioCaptureService` 以及两路 `Transcriber` 工厂（`me` 与 `remote`）。
/// - 每次会话启动新建转写与采集实例，协调生命周期与状态回滚。
/// - 启动时获取 `sessionOrigin`（mach absolute ticks）并同步给两路转写器，统一时间基准。
/// - 对外暴露状态流、两路 Segment 流、合并后的有序片段流 mergedSegments、levels 电平流、错误流与 CaptureEvent 事件流。
/// - 暴露当前会话元数据 `SessionRecord`（开始时创建，结束时填充 `endedAt`）。
/// - 停止时保证停止前已送入的音频产生的 final 片段全部输出（尾句不丢）。
/// - 运行期单路转写器出错时该路停止产出并抛错，另一路不受影响继续运行，不中断会话。
/// - 权限丢失或恢复失败时自动收尾，保存已产生片段并填入结束时间。
///
/// 约定：
/// - 一个 `SessionManager` 实例只服务一次会话；一旦进入 `done` 状态，所有对外流均已结束，不能再次 `start`；
///   App 层每次开始新的录制必须新建 `SessionManager` 实例。
/// - 工厂参数的作用是：当在 `preparing` 阶段启动失败回滚回到 `idle` 后，若需重试启动，可通过工厂重新取得全新的采集与转写实例。
///
/// 线程约束：`actor` 隔离，保证状态转移与资源生命周期的线程安全；音频转发任务只做转发不阻塞。
public actor SessionManager {
    /// mach absolute time 的提供者闭包类型。
    public typealias MachTimeProvider = @Sendable () -> UInt64
    /// Transcriber 工厂闭包类型。
    public typealias TranscriberFactory = @Sendable () -> Transcriber
    /// AudioCaptureService 工厂闭包类型。
    public typealias CaptureServiceFactory = @Sendable () -> AudioCaptureService
    /// 音频旁路回调闭包类型。
    ///
    /// - Parameters:
    ///   - buffer: 采集到的音频帧及其宿主机时间戳。**所有权与只读约束**：`buffer` 由转写器与旁路共享引用，旁路实现严禁就地修改 `buffer.buffer` 中的音频采样数据或帧长；如需异步处理或修改，必须在旁路内部自行拷贝或消费。
    ///   - speaker: 该路音频对应的说话人（`.me` 表示麦克风，`.remote` 表示系统声音）。
    /// - Note:
    ///   - **调用线程**：在 `SessionManager` 内部的两路音频转发 `Task`（Swift Concurrency 协作线程池，非实时音频硬件回调线程）中、紧随 `Transcriber.feed(_:)` 之后同步调用；两路（`.me` 与 `.remote`）可能并发触发回调。
    ///   - **非阻塞约束**：旁路实现必须非阻塞（仅做轻量入队，如 `AsyncStream.Continuation.yield`），不得执行耗时 I/O、重计算或阻塞等待；`SessionManager` 不会等待旁路的后续异步落盘完成。
    ///   - **生命周期**：暂停期间采集服务不输出 buffer，旁路自然不会收到回调；停止流程中，旁路的最后一次调用发生在采集流结束、`Transcriber.finish()` 之前。
    public typealias AudioTap = @Sendable (TimedBuffer, Speaker) -> Void

    /// 当前会话状态。
    public private(set) var state: SessionState = .idle

    /// 会话起点时间戳（mach absolute ticks）。未启动时为 `nil`。
    public private(set) var sessionOrigin: UInt64?

    /// 当前会话的持久化记录（开始时生成，结束时填写 `endedAt`）。
    public private(set) var currentRecord: SessionRecord?

    /// 当前会话记录的只读别名。
    public var sessionRecord: SessionRecord? { currentRecord }

    /// 运行期发生的最近一次错误。无错误时为 `nil`。
    public private(set) var lastError: Error?

    /// 状态变化流。
    public let states: AsyncStream<SessionState>

    /// 本地麦克风（我）的转写片段流。
    /// - 缓冲策略：使用 `.unbounded`。因为转写片段数据量小且不可丢失，消费方为 UI 与存储，必须持续消费。
    public let meSegments: AsyncThrowingStream<Segment, Error>

    /// 远端系统音频（对方）的转写片段流。
    /// - 缓冲策略：使用 `.unbounded`。因为转写片段数据量小且不可丢失，消费方为 UI 与存储，必须持续消费。
    public let remoteSegments: AsyncThrowingStream<Segment, Error>

    /// 双路合并后的片段变更流（有序，由内部 `SegmentMerger` 与 `CrosstalkFilter` 驱动）。
    /// - 元素类型为 `MergedSegmentMutation`（包含 `.upsert` 与 `.remove`），已按时间戳 `(start, speaker, id)` 排序输出，
    ///   处理了 volatile 草稿原位替换、外放串音回声去重与撤销、单路沉默超时释放、迟到片段保全与双路结束冲刷。
    /// - 缓冲策略：使用 `.unbounded`。由于转写引擎（特别是 Apple SpeechAnalyzer）在输出 volatile 草稿时频率极高（几乎逐字推送），
    ///   且 final 片段作为核心业务数据绝不可丢失，若使用有界丢弃缓冲可能导致关键 final 丢失或草稿更新顺序错乱。
    ///   因此采用无界流设计，消费方（如 App UI 与 SessionRecorder）必须持续消费该流；UI 层在收到变更后应按 `id` 原位快速更新草稿展示，避免在消费侧造成积压。
    public let mergedSegments: AsyncStream<MergedSegmentMutation>

    /// 两路音频 RMS 电平流（透传自采集服务）。
    public let levels: AsyncStream<AudioLevels>

    /// 运行期错误流。
    /// - 元素类型为 `Error`，其中混有两类错误：
    ///   1. `SessionError`（如非法的状态转换、会话已终结等）；
    ///   2. `ScribeError`（如麦克风/屏幕录制权限拒绝、设备不可用、引擎不可用或底层错误）。
    ///   如未来希望对外统一为 `ScribeError`，应由 Agent-0 发起接口变更流程，而不是自行修改 ScribeCore。
    public let errors: AsyncStream<Error>

    /// 采集事件流（设备变更、非致命错误、权限丢失等通知）。
    public let events: AsyncStream<CaptureEvent>

    private let captureServiceFactory: CaptureServiceFactory
    private let meTranscriberFactory: TranscriberFactory
    private let remoteTranscriberFactory: TranscriberFactory
    private let machTimeProvider: MachTimeProvider
    private let clock: any Clock<Duration>
    private let filter: any MergedSegmentFilter
    private let mergerConfiguration: SegmentMergerConfiguration
    private let audioTap: AudioTap?

    private let statesContinuation: AsyncStream<SessionState>.Continuation
    private let meContinuation: AsyncThrowingStream<Segment, Error>.Continuation
    private let remoteContinuation: AsyncThrowingStream<Segment, Error>.Continuation
    private let mergedContinuation: AsyncStream<MergedSegmentMutation>.Continuation
    private let levelsContinuation: AsyncStream<AudioLevels>.Continuation
    private let errorContinuation: AsyncStream<Error>.Continuation
    private let eventsContinuation: AsyncStream<CaptureEvent>.Continuation

    private var captureService: AudioCaptureService?
    private var meTranscriber: Transcriber?
    private var remoteTranscriber: Transcriber?
    private var segmentMerger: SegmentMerger?

    private let meGate = FeedGate()
    private let remoteGate = FeedGate()

    private var micAudioTask: Task<Void, Never>?
    private var remoteAudioTask: Task<Void, Never>?
    private var audioWatcherTask: Task<Void, Never>?
    private var meSegmentTask: Task<Void, Never>?
    private var remoteSegmentTask: Task<Void, Never>?
    private var mergedPumpTask: Task<Void, Never>?
    private var captureEventTask: Task<Void, Never>?
    private var levelsTask: Task<Void, Never>?

    /// 串音去重过滤器（若使用的为 CrosstalkFilter 则返回，否则为 nil）。
    public var crosstalkFilter: CrosstalkFilter? {
        filter as? CrosstalkFilter
    }

    /// 串音去重已丢弃片段计数。
    public var crosstalkDroppedCount: Int {
        get async {
            await crosstalkFilter?.droppedCount ?? 0
        }
    }

    /// 使用采集工厂与两个转写器工厂创建会话管理器。
    /// - Parameters:
    ///   - captureServiceFactory: 采集服务工厂。
    ///   - meTranscriberFactory: 我方（麦克风）转写器工厂。
    ///   - remoteTranscriberFactory: 对方（系统声音）转写器工厂。
    ///   - machTimeProvider: mach ticks 提供者，默认 `mach_absolute_time()`。
    ///   - clock: 时间逻辑时钟，默认 `ContinuousClock()`；传入内部 `SegmentMerger` 与 `CrosstalkFilter`。
    ///   - crosstalkConfiguration: 串音去重过滤器配置，默认启用（戴耳机时可通过设置关闭）。
    ///   - filter: 自定义合并片段过滤器；若提供则使用该过滤器，否则默认使用基于 `crosstalkConfiguration` 与 `clock` 构建的 `CrosstalkFilter`。
    ///   - mergerConfiguration: 片段合并器配置，默认 1.5 秒容忍窗口、4.0 秒沉默超时、5.0 秒最大滞留。
    ///   - audioTap: 可选的音频旁路回调，在两路转发 `Task` 中 `feed` 之后调用。
    ///     - **调用线程**：在 `SessionManager` 内部的两路音频转发 `Task`（Swift Concurrency 协作线程池）中调用，`.me` 与 `.remote` 两路可能并发调用。
    ///     - **所有权**：传入的 `TimedBuffer` 为只读共享引用，旁路实现**不得修改** `buffer` 内容。
    ///     - **非阻塞**：旁路实现**不得阻塞**（只做非阻塞入队），`SessionManager` 不等待其后续工作；停止流程中最后一次调用发生在采集流结束之前。
    public init(
        captureServiceFactory: @escaping CaptureServiceFactory,
        meTranscriberFactory: @escaping TranscriberFactory,
        remoteTranscriberFactory: @escaping TranscriberFactory,
        machTimeProvider: @escaping MachTimeProvider = { mach_absolute_time() },
        clock: any Clock<Duration> = ContinuousClock(),
        crosstalkConfiguration: CrosstalkFilterConfiguration = .init(),
        filter: (any MergedSegmentFilter)? = nil,
        mergerConfiguration: SegmentMergerConfiguration = .init(),
        audioTap: AudioTap? = nil
    ) {
        self.captureServiceFactory = captureServiceFactory
        self.meTranscriberFactory = meTranscriberFactory
        self.remoteTranscriberFactory = remoteTranscriberFactory
        self.machTimeProvider = machTimeProvider
        self.clock = clock
        self.filter = filter ?? CrosstalkFilter(configuration: crosstalkConfiguration, clock: clock)
        self.mergerConfiguration = mergerConfiguration
        self.audioTap = audioTap

        (self.states, self.statesContinuation) = AsyncStream.makeStream(
            of: SessionState.self,
            bufferingPolicy: .bufferingNewest(32)
        )
        (self.meSegments, self.meContinuation) = AsyncThrowingStream.makeStream(
            of: Segment.self,
            throwing: Error.self,
            bufferingPolicy: .unbounded
        )
        (self.remoteSegments, self.remoteContinuation) = AsyncThrowingStream.makeStream(
            of: Segment.self,
            throwing: Error.self,
            bufferingPolicy: .unbounded
        )
        (self.mergedSegments, self.mergedContinuation) = AsyncStream.makeStream(
            of: MergedSegmentMutation.self,
            bufferingPolicy: .unbounded
        )
        (self.levels, self.levelsContinuation) = AsyncStream.makeStream(
            of: AudioLevels.self,
            bufferingPolicy: .bufferingNewest(32)
        )
        (self.errors, self.errorContinuation) = AsyncStream.makeStream(
            of: Error.self,
            bufferingPolicy: .bufferingNewest(32)
        )
        (self.events, self.eventsContinuation) = AsyncStream.makeStream(
            of: CaptureEvent.self,
            bufferingPolicy: .bufferingNewest(32)
        )

        self.statesContinuation.yield(.idle)
    }

    /// 使用采集实例与两个转写器工厂创建会话管理器。
    /// - Note: 传入的是固定采集实例，启动失败回滚会 stop 该实例，之后重试必然失败。仅适合单次尝试与测试，生产代码请使用全工厂版 init。
    /// - Parameters:
    ///   - captureService: 音频采集服务实例。
    ///   - meTranscriberFactory: 我方（麦克风）转写器工厂。
    ///   - remoteTranscriberFactory: 对方（系统声音）转写器工厂。
    ///   - machTimeProvider: mach ticks 提供者，默认 `mach_absolute_time()`。
    ///   - clock: 时间逻辑时钟，默认 `ContinuousClock()`。
    ///   - crosstalkConfiguration: 串音去重过滤器配置。
    ///   - filter: 自定义合并片段过滤器。
    ///   - mergerConfiguration: 片段合并器配置。
    ///   - audioTap: 可选的音频旁路回调（在两路转发 `Task` 中调用；`buffer` 只读不得修改；必须非阻塞只入队）。
    public init(
        captureService: AudioCaptureService,
        meTranscriberFactory: @escaping TranscriberFactory,
        remoteTranscriberFactory: @escaping TranscriberFactory,
        machTimeProvider: @escaping MachTimeProvider = { mach_absolute_time() },
        clock: any Clock<Duration> = ContinuousClock(),
        crosstalkConfiguration: CrosstalkFilterConfiguration = .init(),
        filter: (any MergedSegmentFilter)? = nil,
        mergerConfiguration: SegmentMergerConfiguration = .init(),
        audioTap: AudioTap? = nil
    ) {
        self.init(
            captureServiceFactory: { captureService },
            meTranscriberFactory: meTranscriberFactory,
            remoteTranscriberFactory: remoteTranscriberFactory,
            machTimeProvider: machTimeProvider,
            clock: clock,
            crosstalkConfiguration: crosstalkConfiguration,
            filter: filter,
            mergerConfiguration: mergerConfiguration,
            audioTap: audioTap
        )
    }

    /// 使用现存实例直接创建会话管理器（便捷构造器，用于单次会话与测试）。
    /// - Note: 传入的是固定实例，启动失败回滚会 stop/finish 它们，之后重试必然失败。仅适合单次尝试与测试，生产代码请使用全工厂版 init。
    /// - Parameters:
    ///   - captureService: 音频采集服务。
    ///   - meTranscriber: 我方转写器。
    ///   - remoteTranscriber: 对方转写器。
    ///   - machTimeProvider: mach ticks 提供者，默认 `mach_absolute_time()`。
    ///   - clock: 时间逻辑时钟，默认 `ContinuousClock()`。
    ///   - crosstalkConfiguration: 串音去重过滤器配置。
    ///   - filter: 自定义合并片段过滤器。
    ///   - mergerConfiguration: 片段合并器配置。
    ///   - audioTap: 可选的音频旁路回调（在两路转发 `Task` 中调用；`buffer` 只读不得修改；必须非阻塞只入队）。
    public init(
        captureService: AudioCaptureService,
        meTranscriber: Transcriber,
        remoteTranscriber: Transcriber,
        machTimeProvider: @escaping MachTimeProvider = { mach_absolute_time() },
        clock: any Clock<Duration> = ContinuousClock(),
        crosstalkConfiguration: CrosstalkFilterConfiguration = .init(),
        filter: (any MergedSegmentFilter)? = nil,
        mergerConfiguration: SegmentMergerConfiguration = .init(),
        audioTap: AudioTap? = nil
    ) {
        self.init(
            captureServiceFactory: { captureService },
            meTranscriberFactory: { meTranscriber },
            remoteTranscriberFactory: { remoteTranscriber },
            machTimeProvider: machTimeProvider,
            clock: clock,
            crosstalkConfiguration: crosstalkConfiguration,
            filter: filter,
            mergerConfiguration: mergerConfiguration,
            audioTap: audioTap
        )
    }

    deinit {
        meGate.close()
        remoteGate.close()
        micAudioTask?.cancel()
        remoteAudioTask?.cancel()
        audioWatcherTask?.cancel()
        meSegmentTask?.cancel()
        remoteSegmentTask?.cancel()
        mergedPumpTask?.cancel()
        captureEventTask?.cancel()
        levelsTask?.cancel()
        meContinuation.finish()
        remoteContinuation.finish()
        mergedContinuation.finish()
        statesContinuation.finish()
        errorContinuation.finish()
        levelsContinuation.finish()
        eventsContinuation.finish()
    }

    /// 获取指定说话人的转写片段流。
    /// - Parameter speaker: 说话方（`.me` 或 `.remote`）。
    /// - Returns: 对应的片段流。
    public func segments(for speaker: Speaker) -> AsyncThrowingStream<Segment, Error> {
        switch speaker {
        case .me:
            return meSegments
        case .remote:
            return remoteSegments
        }
    }

    /// 启动会话。
    ///
    /// 流程：
    /// 1. 检查状态为 `idle` 并转移到 `preparing`；
    /// 2. 获取 `sessionOrigin`（mach ticks）并创建 `SessionRecord`；
    /// 3. 通过工厂新建转写器与采集实例；
    /// 4. 依次启动两个转写器，再启动采集服务；
    /// 5. 任一步失败则回滚已启动的部分（`finish` 转写器、`stop` 采集），状态回到 `idle` 并重新抛出原错误；
    /// 6. 全部成功后启动转发与监听任务，转移到 `recording`。
    /// - Parameters:
    ///   - filter: 采集过滤条件，默认全系统声音。
    ///   - title: 会话标题；为 `nil` 时自动生成默认标题。
    ///   - engine: 转写引擎类别，默认 `.whisper`。
    /// - Throws: `SessionError.invalidStateTransition`（非 idle 状态调用），或启动阶段底层错误。
    public func start(
        filter: CaptureFilter = .allSystemAudio,
        title: String? = nil,
        engine: ASREngineKind = .whisper
    ) async throws {
        guard state == .idle else {
            throw SessionError.invalidStateTransition(from: state, to: .preparing)
        }
        transition(to: .preparing)

        let origin = machTimeProvider()
        self.sessionOrigin = origin

        let sessionTitle = title ?? "会话 \(DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium))"
        let record = SessionRecord(
            title: sessionTitle,
            startedAt: Date(),
            engine: engine
        )
        self.currentRecord = record

        // 每次会话新建转写与采集实例
        let me = meTranscriberFactory()
        let remote = remoteTranscriberFactory()
        let capture = captureServiceFactory()

        // 1. 启动 meTranscriber
        do {
            try await me.start(sessionOrigin: origin)
        } catch {
            await handleStartupFailure(error: error, transcribersToFinish: [], captureToStop: nil)
            throw error
        }

        // 2. 启动 remoteTranscriber
        do {
            try await remote.start(sessionOrigin: origin)
        } catch {
            await handleStartupFailure(error: error, transcribersToFinish: [me], captureToStop: nil)
            throw error
        }

        // 3. 启动 captureService
        do {
            try await capture.start(filter: filter)
        } catch {
            await handleStartupFailure(error: error, transcribersToFinish: [me, remote], captureToStop: capture)
            throw error
        }

        self.meTranscriber = me
        self.remoteTranscriber = remote
        self.captureService = capture

        // 创建双路片段合并器并启动输出泵送 Task
        let merger = SegmentMerger(configuration: mergerConfiguration, filter: self.filter, clock: clock)
        self.segmentMerger = merger

        let mergedContinuation = self.mergedContinuation
        mergedPumpTask = Task {
            for await mutation in merger.output {
                mergedContinuation.yield(mutation)
            }
        }

        // 启动两路音频转发 Task
        startAudioPumps(capture: capture, me: me, remote: remote)

        // 启动片段输出监听 Task（同时喂入 SegmentMerger）
        startSegmentListeners(me: me, remote: remote)

        // 启动采集事件监听 Task
        startCaptureEventListener(capture: capture)

        // 启动电平监听 Task
        startLevelsListener(capture: capture)

        transition(to: .recording)
    }

    /// 暂停会话。
    ///
    /// 只能在 `recording` 状态下调用。转移为 `paused`。
    /// 采集侧不再输出 buffer 与电平，转写器保持打开不 finish。
    /// - Throws: `SessionError.invalidStateTransition`（非 recording 状态调用）。
    public func pause() async throws {
        guard state == .recording else {
            throw SessionError.invalidStateTransition(from: state, to: .paused)
        }
        await captureService?.pause()
        transition(to: .paused)
    }

    /// 恢复会话。
    ///
    /// 只能在 `paused` 状态下调用。转移为 `recording`。
    /// 若 resume 失败（权限撤销或设备丢失），按异常路径 1 收尾并抛出原错误。
    /// - Throws: `SessionError.invalidStateTransition`（非 paused 状态调用），或采集恢复错误。
    public func resume() async throws {
        guard state == .paused else {
            throw SessionError.invalidStateTransition(from: state, to: .recording)
        }
        do {
            try await captureService?.resume()
            transition(to: .recording)
        } catch {
            await performTeardown(error: error)
            throw error
        }
    }

    /// 停止会话并完成所有转写。
    ///
    /// 只能在 `recording` 或 `paused` 状态下调用。
    /// 流程：
    /// 1. 转移为 `finishing`；
    /// 2. `stop` 采集服务；
    /// 3. 等待两路音频转发 Task 结束；
    /// 4. `finish` 两个转写器；
    /// 5. 等待两路片段流结束（保证停止前送入的音频产生的 final 片段全部输出）；
    /// 6. 填充 `SessionRecord.endedAt`；
    /// 7. 转移为 `done` 并结束所有对外流。
    /// - Throws: `SessionError.invalidStateTransition`（非 recording/paused 状态调用）。
    public func stop() async throws {
        guard state == .recording || state == .paused else {
            throw SessionError.invalidStateTransition(from: state, to: .finishing)
        }
        await performTeardown(error: nil)
    }

    // MARK: - Private Implementations

    private func transition(to newState: SessionState) {
        state = newState
        statesContinuation.yield(newState)
    }

    /// 启动失败回滚：清理已启动的部分，状态回到 idle，重置起点与记录。
    private func handleStartupFailure(
        error: Error,
        transcribersToFinish: [Transcriber],
        captureToStop: AudioCaptureService?
    ) async {
        for transcriber in transcribersToFinish {
            await transcriber.finish()
        }
        if let captureToStop {
            await captureToStop.stop()
        }
        mergedPumpTask?.cancel()
        mergedPumpTask = nil
        self.segmentMerger = nil
        self.sessionOrigin = nil
        self.currentRecord = nil
        self.meTranscriber = nil
        self.remoteTranscriber = nil
        self.captureService = nil
        transition(to: .idle)
    }

    /// 统一收尾流程（正常停止、权限丢失、恢复失败、底层音频流结束）。
    private func performTeardown(error: Error?) async {
        if let error, self.lastError == nil {
            self.lastError = error
            self.errorContinuation.yield(error)
        }
        guard state == .recording || state == .paused else { return }
        transition(to: .finishing)

        audioWatcherTask?.cancel()
        audioWatcherTask = nil

        // 1. stop 采集（关闭所有采集流）
        await captureService?.stop()
        levelsTask?.cancel()
        levelsTask = nil

        // 2. 等两路音频转发 Task 消费完已收到的 buffer 并结束
        _ = await micAudioTask?.result
        _ = await remoteAudioTask?.result
        micAudioTask = nil
        remoteAudioTask = nil

        // 3. finish 两个转写器（flush 尾部音频并产出 final 片段）
        await meTranscriber?.finish()
        await remoteTranscriber?.finish()

        // 4. 等两路 segments 监听 Task 结束（它们结束时会通知 SegmentMerger trackDidFinish / trackDidFail）
        _ = await meSegmentTask?.result
        _ = await remoteSegmentTask?.result
        meSegmentTask = nil
        remoteSegmentTask = nil

        // 5. 等待 SegmentMerger 冲刷完毕后 output 结束，进而 mergedPumpTask 结束
        _ = await mergedPumpTask?.result
        mergedPumpTask = nil
        self.segmentMerger = nil

        // 6. 填 endedAt
        currentRecord?.endedAt = Date()

        // 7. 状态进入 done
        transition(to: .done)
        finishContinuations()
    }

    private func finishContinuations() {
        meContinuation.finish()
        remoteContinuation.finish()
        mergedContinuation.finish()
        statesContinuation.finish()
        errorContinuation.finish()
        levelsContinuation.finish()
        eventsContinuation.finish()
    }

    private func startAudioPumps(capture: AudioCaptureService, me: Transcriber, remote: Transcriber) {
        let meGate = self.meGate
        let audioTap = self.audioTap
        let micTask = Task {
            for await buffer in capture.micAudio {
                if meGate.isOpen {
                    me.feed(buffer)
                }
                audioTap?(buffer, .me)
            }
        }
        micAudioTask = micTask

        let remoteGate = self.remoteGate
        let remoteTask = Task {
            for await buffer in capture.remoteAudio {
                if remoteGate.isOpen {
                    remote.feed(buffer)
                }
                audioTap?(buffer, .remote)
            }
        }
        remoteAudioTask = remoteTask

        audioWatcherTask = Task { [weak self] in
            _ = await micTask.result
            _ = await remoteTask.result
            guard let self else { return }
            await self.handleAudioStreamsEnded()
        }
    }

    private func handleAudioStreamsEnded() async {
        // 仅在 recording 运行期音频流异常结束时收尾；paused 状态等待 resume 处理
        guard state == .recording else { return }
        await performTeardown(error: nil)
    }

    private func startSegmentListeners(me: Transcriber, remote: Transcriber) {
        let meContinuation = self.meContinuation
        let merger = self.segmentMerger
        meSegmentTask = Task { [weak self] in
            do {
                for try await segment in me.segments {
                    meContinuation.yield(segment)
                    await merger?.feed(segment)
                }
                meContinuation.finish()
                await merger?.trackDidFinish(speaker: .me)
            } catch {
                if let self {
                    await self.handleTranscriberRuntimeError(speaker: .me, error: error)
                }
                await merger?.trackDidFail(speaker: .me, error: error)
            }
        }

        let remoteContinuation = self.remoteContinuation
        remoteSegmentTask = Task { [weak self] in
            do {
                for try await segment in remote.segments {
                    remoteContinuation.yield(segment)
                    await merger?.feed(segment)
                }
                remoteContinuation.finish()
                await merger?.trackDidFinish(speaker: .remote)
            } catch {
                if let self {
                    await self.handleTranscriberRuntimeError(speaker: .remote, error: error)
                }
                await merger?.trackDidFail(speaker: .remote, error: error)
            }
        }
    }

    /// 转写器运行期出错：该路以错误结束流并停止 feed，通过错误流报告，另一路继续，不中断会话。
    private func handleTranscriberRuntimeError(speaker: Speaker, error: Error) {
        self.lastError = error
        self.errorContinuation.yield(error)
        switch speaker {
        case .me:
            meGate.close()
            meContinuation.finish(throwing: error)
        case .remote:
            remoteGate.close()
            remoteContinuation.finish(throwing: error)
        }
    }

    private func startCaptureEventListener(capture: AudioCaptureService) {
        let eventsContinuation = self.eventsContinuation
        let errorContinuation = self.errorContinuation
        captureEventTask = Task { [weak self] in
            for await event in capture.events {
                eventsContinuation.yield(event)
                switch event {
                case .deviceChanged, .noTargetAppsRunning:
                    // 只转发给 UI,不改变会话状态(A-1 / A-4)
                    break
                case .error(let err):
                    errorContinuation.yield(err)
                case .permissionLost(let status):
                    guard let self else { break }
                    let kind: PermissionKind = (status.screenRecording != .granted) ? .screenRecording : .microphone
                    let permError = ScribeError.permissionDenied(kind)
                    await self.performTeardown(error: permError)
                }
            }
        }
    }

    private func startLevelsListener(capture: AudioCaptureService) {
        let levelsContinuation = self.levelsContinuation
        levelsTask = Task {
            for await level in capture.levels {
                levelsContinuation.yield(level)
            }
        }
    }
}
