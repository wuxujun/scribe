import Foundation
import os
import ScribeCore

/// 音频转写片段合并器配置。
public struct SegmentMergerConfiguration: Sendable, Equatable {
    /// 乱序容忍窗口（秒），默认 1.5 秒（待实测，B-2 滑动窗口与 0-4 评测后由 Agent-0 校准）。
    /// - 允许 start <= watermark - toleranceWindow 的 final 片段输出。
    public var toleranceWindow: TimeInterval

    /// 单路沉默超时阈值（秒），默认 4.0 秒（待实测，与 Whisper 切块时长 + 推理耗时相关）。
    /// - 某一路超过 silenceTimeout 未收到任何片段，则判定为沉默，不再阻塞水位线。
    /// - 另一路处于活跃状态的 final 片段在等待 toleranceWindow 后按时输出，不无限等待。
    public var silenceTimeout: TimeInterval

    /// 缓冲中 final 片段允许停留的最大时间（秒），默认 5.0 秒（待实测，B-2 滑动窗口与 0-4 评测后由 Agent-0 校准）。
    /// - 缓冲中的 final 片段停留超过该时长后将被强制输出，保证端到端有界延迟。
    public var maxHoldDuration: TimeInterval

    /// 排序缓冲区最大容量（条数），默认 512。
    /// - 缓冲区溢出时强制输出时间戳最旧的 final 片段并记录日志，绝不丢弃 final。
    public var maxBufferSize: Int

    /// 创建合并器配置。
    /// - Parameters:
    ///   - toleranceWindow: 乱序容忍窗口（秒），默认 1.5。
    ///   - silenceTimeout: 单路沉默超时阈值（秒），默认 4.0。
    ///   - maxHoldDuration: 最大滞留时间（秒），默认 5.0。
    ///   - maxBufferSize: 排序缓冲上限条数，默认 512。
    public init(
        toleranceWindow: TimeInterval = 1.5,
        silenceTimeout: TimeInterval = 4.0,
        maxHoldDuration: TimeInterval = 5.0,
        maxBufferSize: Int = 512
    ) {
        self.toleranceWindow = toleranceWindow
        self.silenceTimeout = silenceTimeout
        self.maxHoldDuration = maxHoldDuration
        self.maxBufferSize = maxBufferSize
    }
}

/// 内部时钟包装协议，用于统一任意 `Clock<Duration>` 的时间测量与休眠。
protocol ClockWrapper: Sendable {
    func now() -> Duration
    func sleep(for duration: Duration) async throws
}

final class GenericClockBox<C: Clock<Duration>>: ClockWrapper, @unchecked Sendable {
    private let clock: C
    private let base: C.Instant

    init(clock: C) {
        self.clock = clock
        self.base = clock.now
    }

    func now() -> Duration {
        base.duration(to: clock.now)
    }

    func sleep(for duration: Duration) async throws {
        try await clock.sleep(for: duration)
    }
}

func eraseClockToWrapper(_ clock: any Clock<Duration>) -> any ClockWrapper {
    func open<C: Clock<Duration>>(_ c: C) -> any ClockWrapper {
        GenericClockBox(clock: c)
    }
    return open(clock)
}

/// 双路转写片段合并排序器（Actor）。
///
/// ### 选型理由（为何使用 actor）
/// 1. **线程安全与状态隔离**：合并器需要同时接收我方（me）与对方（remote）两条并发转写流的输入、
///    流结束与错误通知，并在内部运行定时检查任务（单路沉默、最大停留超时强制刷新）。
///    使用 `actor` 天然保证内部排序缓冲区、时间水位线、已知进度与迟到计数等关键状态的绝对互斥与数据安全，
///    避免了手动锁加锁不严或递归死锁的隐患。
/// 2. **异步契约高度一致**：输入流消费与输出流产生均为异步操作，与 `SessionManager`（同为 actor）
///    协作时语义自然顺畅，完全融入 Swift 结构化并发体系。
///
/// ### 输出流缓冲策略说明（为何使用 .unbounded）
/// 输出流 `output` 采用 `.unbounded` 缓冲策略。由于转写引擎（特别是 Apple SpeechAnalyzer）在输出
/// volatile 草稿时频率极高（几乎逐字推送），且 final 片段作为核心业务数据绝不可丢失，若使用有界丢弃缓冲
/// 可能导致关键 final 丢失或草稿更新顺序错乱。因此采用无界流设计，消费方（如 App UI 与 SessionRecorder）
/// 必须持续消费该流；UI 层在收到变更后应按 `id` 原位快速更新草稿展示，避免在消费侧造成积压。
///
/// ### 核心合并策略
/// - **volatile（草稿）**：立即透传输出（`.upsert`），不进排序缓冲，便于 UI 实时展示草稿。
/// - **final（确定片段）**：进入内部排序缓冲，按 `(start, speaker, id)` 严格有序输出；
///   同 id 的 final 替换先前的 volatile 草稿。
/// - **水位线（Watermark）**：为每一路维护已知进度（最大 end，含 volatile）。
///   水位线 = 仍活跃各路进度的最小值；缓冲中 `start <= watermark - toleranceWindow` 的 final 可以输出。
/// - **单路沉默（silenceTimeout）**：某一路超过 `silenceTimeout`（默认 4.0 秒）未到达任何片段（按注入的时钟计时），
///   不再阻塞水位线；后续重新收到片段时恢复参与。缓冲中属于活跃路的 final 在等待 `toleranceWindow` 后按时输出，不无限等待。
/// - **最大滞留（maxHoldDuration）**：缓冲中的 final 停留超过 `maxHoldDuration`（默认 5 秒）强制输出，保证有界延迟。
/// - **迟到（Late）**：若 final 的 `start` 早于已输出的最后一个 final，不重排已输出内容，直接输出并增加 `lateCount`。
/// - **去重**：同 id 的 final 重复到达时在缓冲中更新为最新（upsert 语义）。
/// - **结束冲刷**：某一路流结束（正常或出错）不再阻塞水位线；两路均结束时按序冲刷缓冲并结束输出流。
/// - **缓冲有界**：缓冲达到 `maxBufferSize` 时强制输出最旧的 final 并限频记录警告，不丢片段。
public actor SegmentMerger {
    private static let logger = Logger(subsystem: "com.scribe.session", category: "SegmentMerger")

    /// 排序缓冲区中的元素。
    private struct BufferedItem: Identifiable {
        var segment: Segment
        var arrivalTime: Duration
        var id: UUID { segment.id }
    }

    /// 合并器配置。
    public let configuration: SegmentMergerConfiguration

    /// 合并片段输出流。
    public let output: AsyncStream<MergedSegmentMutation>

    /// 迟到片段计数（可观测，用于参数调优）。
    public private(set) var lateCount: Int = 0

    /// 当前排序缓冲区中的片段数量。
    public var bufferedCount: Int {
        buffer.count
    }

    /// 已输出的最后一个 final 片段的起始时间（秒）。
    public private(set) var lastEmittedFinalStart: TimeInterval?

    /// 当前使用的合并片段过滤器。
    public var currentFilter: any MergedSegmentFilter {
        filter
    }

    private let filter: any MergedSegmentFilter
    private let clockWrapper: any ClockWrapper
    private let outputContinuation: AsyncStream<MergedSegmentMutation>.Continuation

    private var buffer: [BufferedItem] = []
    private var knownProgress: [Speaker: TimeInterval] = [:]
    private var lastActivityTime: [Speaker: Duration] = [:]
    private var endedTracks: Set<Speaker> = []
    private var isFinished: Bool = false
    private var lastOverflowLogTime: Duration?

    private var monitorTask: Task<Void, Never>?

    /// 创建片段合并器。
    /// - Parameters:
    ///   - configuration: 合并策略配置，默认 1.5 秒容忍窗口、4.0 秒沉默超时、5.0 秒最大滞留。
    ///   - filter: 输出过滤器扩展点（默认直通，C-3 串音去重接在此处）。
    ///   - clock: 注入的时钟，默认 `ContinuousClock()`；测试中使用可手动推进的测试时钟。
    public init(
        configuration: SegmentMergerConfiguration = .init(),
        filter: any MergedSegmentFilter = PassthroughSegmentFilter(),
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.configuration = configuration
        self.filter = filter
        let wrapper = eraseClockToWrapper(clock)
        self.clockWrapper = wrapper

        (self.output, self.outputContinuation) = AsyncStream.makeStream(
            of: MergedSegmentMutation.self,
            bufferingPolicy: .unbounded
        )

        let initialNow = wrapper.now()
        for speaker in [Speaker.me, Speaker.remote] {
            self.lastActivityTime[speaker] = initialNow
            self.knownProgress[speaker] = 0.0
        }
    }

    deinit {
        monitorTask?.cancel()
        outputContinuation.finish()
    }

    /// 送入一路转写片段。
    /// - Parameter segment: 转写片段（volatile 或 final）。
    public func feed(_ segment: Segment) async {
        guard !isFinished else { return }
        ensureMonitorTaskStarted()

        let now = clockWrapper.now()
        let speaker = segment.speaker

        // 更新该路最新活跃时间与已知进度（含 volatile）
        lastActivityTime[speaker] = now
        knownProgress[speaker] = max(knownProgress[speaker] ?? 0.0, segment.end)

        if !segment.isFinal {
            // volatile：立即透传输出，不进排序缓冲
            await emitMutation(.upsert(segment))
            // 推进进度后尝试触发缓冲中满足水位线的 final 输出
            await drainEligible()
            return
        }

        // final：检查是否迟到
        if let lastStart = lastEmittedFinalStart, segment.start < lastStart {
            // 迟到片段：不重排已输出内容，直接 upsert 输出，并计入 lateCount
            lateCount += 1
            await emitMutation(.upsert(segment))
            await drainEligible()
            return
        }

        // 去重与缓冲就地更新：若缓冲区内已存在同 id final，替换为最新
        if let existingIndex = buffer.firstIndex(where: { $0.id == segment.id }) {
            buffer[existingIndex].segment = segment
            buffer[existingIndex].arrivalTime = now
        } else {
            buffer.append(BufferedItem(segment: segment, arrivalTime: now))
        }

        // 按 (start, speaker, id) 严格稳定排序
        sortBuffer()

        // 缓冲区有界检查：若溢出，强制输出最旧的片段并限频记录日志，不丢 final
        if buffer.count > configuration.maxBufferSize {
            let oldest = buffer.removeFirst()
            let shouldLog: Bool = {
                guard let last = lastOverflowLogTime else { return true }
                return (now - last) >= .seconds(1)
            }()
            if shouldLog {
                lastOverflowLogTime = now
                Self.logger.warning("Buffer overflow (\(self.buffer.count + 1) > \(self.configuration.maxBufferSize)), forcing output of oldest segment id=\(oldest.id.uuidString, privacy: .public) start=\(oldest.segment.start)")
            }
            await emitFinal(oldest.segment)
        }

        // 尝试冲刷满足输出条件的片段
        await drainEligible()
    }

    /// 标记某一路音频转写正常结束。
    /// - Parameter speaker: 结束的说话人通道。
    public func trackDidFinish(speaker: Speaker) async {
        guard !isFinished else { return }
        let released = await filter.trackDidFinish(speaker: speaker)
        for m in released {
            outputContinuation.yield(m)
        }
        endedTracks.insert(speaker)
        await checkAllTracksEndedOrDrain()
    }

    /// 标记某一路音频转写异常出错（该路视为结束，不再阻塞水位线）。
    /// - Parameters:
    ///   - speaker: 出错的说话人通道。
    ///   - error: 发生的转写错误。
    public func trackDidFail(speaker: Speaker, error: Error) async {
        guard !isFinished else { return }
        let released = await filter.trackDidFinish(speaker: speaker)
        for m in released {
            outputContinuation.yield(m)
        }
        endedTracks.insert(speaker)
        await checkAllTracksEndedOrDrain()
    }

    /// 手动推进时钟或触发超时检查（单路沉默判定、maxHoldDuration 超时输出、过滤器超时检查）。
    public func tick() async {
        guard !isFinished else { return }
        await drainEligible()
        let timedOut = await filter.tick()
        for m in timedOut {
            outputContinuation.yield(m)
        }
    }

    private func ensureMonitorTaskStarted() {
        guard monitorTask == nil, !isFinished else { return }
        let checkIntervalSeconds = max(min(configuration.toleranceWindow / 4.0, 0.25), 0.05)
        let checkDuration = Duration.milliseconds(Int(checkIntervalSeconds * 1000))
        monitorTask = Task { [weak self, clockWrapper] in
            while !Task.isCancelled {
                do {
                    try await clockWrapper.sleep(for: checkDuration)
                } catch {
                    break
                }
                guard let self else { break }
                await self.tick()
            }
        }
    }

    /// 主动完成合并器并冲刷所有剩余缓冲片段。
    public func finish() async {
        guard !isFinished else { return }
        isFinished = true
        monitorTask?.cancel()
        monitorTask = nil
        await drainAll()
        let flushed = await filter.finish()
        for m in flushed {
            outputContinuation.yield(m)
        }
        outputContinuation.finish()
    }

    // MARK: - Private Implementations

    private func sortBuffer() {
        buffer.sort { a, b in
            if a.segment.start != b.segment.start {
                return a.segment.start < b.segment.start
            }
            if a.segment.speaker != b.segment.speaker {
                return a.segment.speaker.rawValue < b.segment.speaker.rawValue
            }
            return a.segment.id.uuidString < b.segment.id.uuidString
        }
    }

    private func checkAllTracksEndedOrDrain() async {
        if endedTracks.count >= 2 {
            // 两路均已结束：冲刷全部缓冲并结束输出流
            await finish()
        } else {
            // 单路结束：该路不再阻塞水位线，重新评估当前缓冲
            await drainEligible()
        }
    }

    private func drainAll() async {
        sortBuffer()
        let itemsToDrain = buffer
        buffer.removeAll()
        for item in itemsToDrain {
            await emitFinal(item.segment)
        }
    }

    private func drainEligible() async {
        guard !isFinished else { return }
        let now = clockWrapper.now()
        let toleranceDuration = Duration.milliseconds(Int(configuration.toleranceWindow * 1000))
        let silenceDuration = Duration.milliseconds(Int(configuration.silenceTimeout * 1000))
        let maxHoldDuration = Duration.milliseconds(Int(configuration.maxHoldDuration * 1000))

        while !buffer.isEmpty {
            let head = buffer[0]

            // 1. 判断是否超过 maxHoldDuration 强制输出
            let holdDuration = now - head.arrivalTime
            if holdDuration >= maxHoldDuration {
                buffer.removeFirst()
                await emitFinal(head.segment)
                continue
            }

            // 2. 检查单路沉默：若另一路已结束或沉默超过 silenceTimeout，且该片段已等待 toleranceWindow，则按时输出
            let otherSpeaker: Speaker = (head.segment.speaker == .me) ? .remote : .me
            let isOtherEnded = endedTracks.contains(otherSpeaker)
            let isOtherSilent: Bool = {
                if isOtherEnded { return true }
                guard let lastActive = lastActivityTime[otherSpeaker] else { return false }
                return (now - lastActive) > silenceDuration
            }()

            if isOtherSilent && holdDuration >= toleranceDuration {
                buffer.removeFirst()
                await emitFinal(head.segment)
                continue
            }

            // 3. 检查水位线输出条件：活跃各路最小已知进度（未超过 silenceTimeout 的轨道）
            let activeSpeakers = [Speaker.me, Speaker.remote].filter { speaker in
                if endedTracks.contains(speaker) { return false }
                guard let lastActive = lastActivityTime[speaker] else { return true }
                return (now - lastActive) <= silenceDuration
            }

            if !activeSpeakers.isEmpty {
                let watermark = activeSpeakers.compactMap { knownProgress[$0] }.min() ?? 0.0
                if head.segment.start <= (watermark - configuration.toleranceWindow) {
                    buffer.removeFirst()
                    await emitFinal(head.segment)
                    continue
                }
            }

            // 缓冲头部未达到任何输出条件，退出当前冲刷循环
            break
        }
    }

    private func emitFinal(_ segment: Segment) async {
        // 更新最后输出的 final 起始时间
        if let currentLast = lastEmittedFinalStart {
            lastEmittedFinalStart = max(currentLast, segment.start)
        } else {
            lastEmittedFinalStart = segment.start
        }
        await emitMutation(.upsert(segment))
    }

    private func emitMutation(_ mutation: MergedSegmentMutation) async {
        let mutations = await filter.process(mutation)
        for m in mutations {
            outputContinuation.yield(m)
        }
    }
}
