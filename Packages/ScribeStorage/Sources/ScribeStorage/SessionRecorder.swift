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
///
/// ### 生命周期（KI-6）
/// 同一个实例可以依次服务多个会话：`begin` → `record`* → `end` → `begin` → …
/// - `end` 完成冲刷与 `endedAt` 更新后回到空闲状态，可以再次 `begin`；
/// - `end` 进行中调用 `begin`，会先等待该 `end` 完成，保证新旧会话的片段不串；
/// - 已有未结束的会话时调用 `begin` 抛出 `StorageError.invalidData`；
/// - 空闲时（未 `begin` 或已 `end`）调用 `record` 会被忽略并计入 `ignoredInactiveCount`，
///   每个空闲期只记录一条日志。
/// 指标（`writtenCount` 等）为实例生命周期内的累计值。
public actor SessionRecorder {
    private enum Phase: Equatable { case idle, recording, ending }

    private let repository: ScribeRepository
    public let configuration: SessionRecorderConfiguration
    private let clockWrapper: any ClockWrapper
    private let logger = Logger(subsystem: "com.scribe.storage", category: "SessionRecorder")

    private var activeSession: SessionRecord?
    private var pendingSegments: [Segment] = []
    private var isFlushing: Bool = false
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastFlushTime: Duration = .zero
    private var timerTask: Task<Void, Never>?
    private var phase: Phase = .idle
    private var endTask: Task<Void, Never>?
    private var hasLoggedInactiveRecord = false

    // MARK: - 可观测性指标
    public private(set) var writtenCount: Int = 0
    public private(set) var failureCount: Int = 0
    public private(set) var ignoredNonFinalCount: Int = 0
    public private(set) var droppedCount: Int = 0
    /// 空闲时（未 begin 或已 end）收到而被忽略的片段总数。
    public private(set) var ignoredInactiveCount: Int = 0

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
        phase == .recording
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
    /// - Throws: 若已有未结束的会话或底层插入失败则抛出错误。
    public func begin(session: SessionRecord) async throws {
        // 上一个会话的 end 仍在进行：等待其完成，避免新旧会话片段交错
        if let pendingEnd = endTask {
            await pendingEnd.value
        }
        guard phase == .idle else {
            throw StorageError.invalidData("SessionRecorder already has an active session.")
        }
        var recordToInsert = session
        // 确保新开始的会话 endedAt 为 nil，供 D-5 识别崩溃未完成会话
        recordToInsert.endedAt = nil
        try await repository.insertSessionAsync(recordToInsert)
        self.activeSession = recordToInsert
        self.pendingSegments = []
        self.phase = .recording
        self.hasLoggedInactiveRecord = false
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
        guard phase == .recording else {
            ignoredInactiveCount += 1
            if !hasLoggedInactiveRecord {
                hasLoggedInactiveRecord = true
                logger.warning("SessionRecorder received a segment while no session is recording; ignoring until next begin (KI-6).")
            }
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
        defer {
            isFlushing = false
            resumeFlushWaiters()
        }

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

    /// 删除指定 ID 的片段（先等待在途 flush 完成，再从待写缓冲与数据库中移除）。
    /// - Parameter id: 待删除片段的 `UUID`。
    public func deleteSegment(id: UUID) async {
        await waitForFlushIfNeeded()
        pendingSegments.removeAll { $0.id == id }
        do {
            try await repository.deleteSegmentAsync(id: id)
        } catch {
            logger.error("SessionRecorder failed to delete segment \(id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 更新当前活跃会话的音频相对路径（D-6b）。
    /// - Parameter audioPath: 相对 `Application Support` 的路径（例如 `"Scribe/Audio/<sessionId>"`）。
    public func setAudioPath(_ audioPath: String?) {
        activeSession?.audioPath = audioPath
    }

    /// 结束会话记录：冲刷全部剩余片段并持久化更新会话的 `endedAt`（及可选的 `audioPath`）。
    /// - Parameters:
    ///   - endedAt: 会话结束时间，默认为当前时间。
    ///   - audioPath: 可选的音频归档相对路径（相对 `Application Support`）；若非 `nil` 则一并写入 `SessionRecord.audioPath`。
    public func end(endedAt: Date = Date(), audioPath: String? = nil) async {
        if let audioPath {
            activeSession?.audioPath = audioPath
        }
        if let pendingEnd = endTask {
            await pendingEnd.value
            return
        }
        guard phase == .recording else { return }
        phase = .ending
        timerTask?.cancel()
        timerTask = nil

        let task = Task { await self.performEnd(endedAt: endedAt) }
        endTask = task
        await task.value
        endTask = nil
    }

    private func performEnd(endedAt: Date) async {
        // 等待 record 触发的批量写入完成（actor 重入期间 flush 会因 isFlushing 直接返回）
        await waitForFlushIfNeeded()
        // 冲刷剩余待落盘片段（失败时再试一次）
        await flush()
        if !pendingSegments.isEmpty {
            await flush()
        }
        if !pendingSegments.isEmpty {
            droppedCount += pendingSegments.count
            logger.error("SessionRecorder end: \(self.pendingSegments.count, privacy: .public) segment(s) could not be written and were dropped.")
        }

        // 更新会话的 endedAt
        if var session = activeSession {
            session.endedAt = endedAt
            do {
                try await repository.updateSessionAsync(session)
            } catch {
                logger.error("Failed to update session endedAt: \(error.localizedDescription, privacy: .public)")
            }
        }

        // 回到空闲状态，允许下一次 begin
        activeSession = nil
        pendingSegments = []
        hasLoggedInactiveRecord = false
        phase = .idle
    }

    /// 定时器周期触发检查（也可供测试在时间推进后手动调用）。
    public func timerTick() async {
        guard phase == .recording, activeSession != nil else { return }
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

    private func waitForFlushIfNeeded() async {
        guard isFlushing else { return }
        await withCheckedContinuation { continuation in
            flushWaiters.append(continuation)
        }
    }

    private func resumeFlushWaiters() {
        guard !flushWaiters.isEmpty else { return }
        let waiters = flushWaiters
        flushWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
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
