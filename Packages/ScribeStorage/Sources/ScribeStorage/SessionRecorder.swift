import Foundation
import OSLog
import ScribeCore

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

/// 会话转写记录器指标快照。
public struct SessionRecorderMetrics: Sendable, Equatable {
    /// 成功写入数据库的片段总数。
    public var writtenCount: Int
    /// 当前在内存缓冲中等待写入的片段条数。
    public var pendingCount: Int
    /// 写入失败重试次数。
    public var failureCount: Int
    /// 被忽略的非 final 片段总数。
    public var ignoredNonFinalCount: Int
    /// 因超出积压上限而被丢弃的最旧片段总数。
    public var droppedCount: Int

    public init(
        writtenCount: Int = 0,
        pendingCount: Int = 0,
        failureCount: Int = 0,
        ignoredNonFinalCount: Int = 0,
        droppedCount: Int = 0
    ) {
        self.writtenCount = writtenCount
        self.pendingCount = pendingCount
        self.failureCount = failureCount
        self.ignoredNonFinalCount = ignoredNonFinalCount
        self.droppedCount = droppedCount
    }
}

/// 会话转写记录器配置。
public struct SessionRecorderConfiguration: Sendable, Equatable {
    /// 触发批量写入的最大缓冲条数，默认 20 条。
    public var batchSize: Int
    /// 触发批量写入的时间间隔（秒），默认 2.0 秒。
    public var flushInterval: TimeInterval
    /// 失败积压最大条数上限，默认 500 条。超过时丢弃最旧的记录。
    public var maxBacklogSize: Int

    public init(
        batchSize: Int = 20,
        flushInterval: TimeInterval = 2.0,
        maxBacklogSize: Int = 500
    ) {
        self.batchSize = batchSize
        self.flushInterval = flushInterval
        self.maxBacklogSize = maxBacklogSize
    }

    public var flushIntervalDuration: Duration {
        .nanoseconds(Int64(flushInterval * 1_000_000_000))
    }
}

/// 会话转写实时落盘记录器（Actor）。
///
/// 核心契约与职责：
/// 1. `begin(session:)`: 立即将初始会话记录插入数据库（此时 `endedAt == nil`，供崩溃恢复 D-5 识别未完成会话）；
/// 2. `record(_:)`: 只接受 `isFinal == true` 片段，非 final 片段直接忽略并计数；
/// 3. 支持同 ID 片段按 ID upsert（适配 C-2 的迟到片段更新）；
/// 4. 批量落盘：缓冲达到 `batchSize`（默认 20 条）或距离上次写入达到 `flushInterval`（默认 2 秒）触发单事务写入；
/// 5. 写入失败保护：通过 `os.Logger` 记录错误信息（不记录文本内容），保留失败批次在下次重试；
///    当积压超过 `maxBacklogSize`（默认 500 条）时丢弃最旧的记录并记录警告；任何写入失败绝不抛给转写链路或阻塞调用方；
/// 6. `end(endedAt:)`: 冲刷剩余待落盘批次，并持久化更新会话的 `endedAt`。
/// 7. 强杀约束：进程在任意时刻被强杀时，最多丢失一个批次（≤ 20 条或 ≤ 2 秒）。
public actor SessionRecorder {
    private let repository: ScribeRepository
    public let configuration: SessionRecorderConfiguration
    private let clockWrapper: any ClockWrapper
    private let logger = Logger(subsystem: "com.scribe.storage", category: "SessionRecorder")

    private var activeSession: SessionRecord?
    private var pendingSegments: [Segment] = []
    private var isFlushing: Bool = false
    private var lastFlushTime: Duration = .zero
    private var timerTask: Task<Void, Never>?
    private var isEnded: Bool = false

    // MARK: - 可观测性指标
    public private(set) var writtenCount: Int = 0
    public private(set) var failureCount: Int = 0
    public private(set) var ignoredNonFinalCount: Int = 0
    public private(set) var droppedCount: Int = 0

    public var pendingCount: Int {
        pendingSegments.count
    }

    public var metrics: SessionRecorderMetrics {
        SessionRecorderMetrics(
            writtenCount: writtenCount,
            pendingCount: pendingCount,
            failureCount: failureCount,
            ignoredNonFinalCount: ignoredNonFinalCount,
            droppedCount: droppedCount
        )
    }

    /// 当前记录的会话 ID。
    public var sessionId: UUID? {
        activeSession?.id
    }

    /// 会话是否处于活跃记录状态。
    public var isRecording: Bool {
        activeSession != nil && !isEnded
    }

    // MARK: - 初始化

    /// 使用仓储接口初始化记录器。
    /// - Parameters:
    ///   - repository: 数据库仓储实现。
    ///   - configuration: 批量写入与重试积压配置。
    ///   - clock: 注入的时钟，默认 `ContinuousClock()`；测试中使用 `TestClock`。
    public init(
        repository: ScribeRepository,
        configuration: SessionRecorderConfiguration = SessionRecorderConfiguration(),
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.repository = repository
        self.configuration = configuration
        self.clockWrapper = eraseClockToWrapper(clock)
    }

    /// 使用 `ScribeDatabase` 初始化记录器。
    public init(
        database: ScribeDatabase,
        configuration: SessionRecorderConfiguration = SessionRecorderConfiguration(),
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.init(repository: database.repository, configuration: configuration, clock: clock)
    }

    deinit {
        timerTask?.cancel()
    }

    // MARK: - 生命周期与写入

    /// 开始会话记录：立即将初始会话插入数据库（确保 `endedAt == nil`），并启动定时写入检查。
    /// - Parameter session: 会话记录。
    /// - Throws: 若已有活跃会话或底层插入失败则抛出错误。
    public func begin(session: SessionRecord) async throws {
        guard activeSession == nil else {
            throw StorageError.invalidData("SessionRecorder already has an active session.")
        }
        var recordToInsert = session
        // 确保新开始的会话 endedAt 为 nil，供 D-5 识别崩溃未完成会话
        recordToInsert.endedAt = nil
        try await repository.insertSessionAsync(recordToInsert)
        self.activeSession = recordToInsert
        self.lastFlushTime = clockWrapper.now()
        startTimer()
    }

    /// 记录转写片段。
    /// - 仅接收 `isFinal == true` 片段，非 final 片段被忽略并计入 `ignoredNonFinalCount`；
    /// - 支持按 ID upsert：若 pending 缓冲区中已存在相同 ID，则原位更新；
    /// - 达到 `batchSize` 时立即触发批量写入；
    /// - 绝不抛错，绝不阻塞调用方。
    /// - Parameter segment: 转写片段。
    public func record(_ segment: Segment) async {
        guard !isEnded else {
            logger.warning("Attempted to record segment after session has ended. Ignored.")
            return
        }

        guard segment.isFinal else {
            ignoredNonFinalCount += 1
            return
        }

        // 按 ID upsert：若缓冲中已有同 id 则原位更新
        if let existingIndex = pendingSegments.firstIndex(where: { $0.id == segment.id }) {
            pendingSegments[existingIndex] = segment
        } else {
            pendingSegments.append(segment)
        }

        checkBacklogLimit()

        if pendingSegments.count >= configuration.batchSize {
            await flush()
        }
    }

    /// 冲刷当前缓冲的所有未落盘片段（单个数据库事务）。
    /// - 任何写入失败均被捕获并使用 os.Logger 记录，保留批次在下次重试；
    /// - 绝不向调用方抛出异常。
    public func flush() async {
        guard let session = activeSession else { return }
        guard !pendingSegments.isEmpty else { return }
        guard !isFlushing else { return }

        isFlushing = true
        defer { isFlushing = false }

        let batch = pendingSegments
        do {
            try await repository.saveSegmentsAsync(batch, forSession: session.id)

            // 写入成功：从待写缓冲区中移除已成功持久化的片段
            var batchDict: [UUID: Segment] = [:]
            for s in batch { batchDict[s.id] = s }

            var remaining: [Segment] = []
            for s in pendingSegments {
                if let written = batchDict[s.id], written == s {
                    // 相同内容已成功落盘，予以移除
                } else {
                    // 在 await 期间新到达或被更新的片段予以保留
                    remaining.append(s)
                }
            }
            pendingSegments = remaining
            writtenCount += batch.count
            lastFlushTime = clockWrapper.now()
        } catch {
            failureCount += 1
            logger.error("SessionRecorder write failure (count: \(self.failureCount, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            checkBacklogLimit()
        }
    }

    /// 结束会话记录：冲刷全部剩余片段并持久化更新会话的 `endedAt`。
    /// - Parameter endedAt: 会话结束时间，默认为当前时间。
    public func end(endedAt: Date = Date()) async {
        guard !isEnded else { return }
        isEnded = true
        timerTask?.cancel()
        timerTask = nil

        // 冲刷剩余待落盘片段
        await flush()

        // 更新会话的 endedAt
        if var session = activeSession {
            session.endedAt = endedAt
            do {
                try await repository.updateSessionAsync(session)
                self.activeSession = session
            } catch {
                logger.error("Failed to update session endedAt: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 定时器周期触发检查（也可供测试在时间推进后手动调用）。
    public func timerTick() async {
        guard !isEnded, activeSession != nil else { return }
        guard !pendingSegments.isEmpty else { return }

        let now = clockWrapper.now()
        if now - lastFlushTime >= configuration.flushIntervalDuration {
            await flush()
        }
    }

    // MARK: - 内部辅助方法

    private func startTimer() {
        timerTask?.cancel()
        let interval = configuration.flushIntervalDuration
        timerTask = Task { [weak self, clockWrapper = self.clockWrapper] in
            while !Task.isCancelled {
                do {
                    try await clockWrapper.sleep(for: interval)
                } catch {
                    break
                }
                guard let self else { break }
                await self.timerTick()
            }
        }
    }

    private func checkBacklogLimit() {
        if pendingSegments.count > configuration.maxBacklogSize {
            let overflow = pendingSegments.count - configuration.maxBacklogSize
            pendingSegments.removeFirst(overflow)
            droppedCount += overflow
            logger.warning("SessionRecorder backlog exceeded limit (\(self.configuration.maxBacklogSize, privacy: .public)). Dropped \(overflow, privacy: .public) oldest segment(s).")
        }
    }
}
