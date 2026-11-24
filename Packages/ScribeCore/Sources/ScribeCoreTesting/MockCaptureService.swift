import Foundation
import ScribeCore

/// 测试用的 `AudioCaptureService`：按脚本推送 buffer 与事件。
///
/// 行为：
/// - `start(filter:)` 时按顺序推送构造时给出的脚本；之后可以用 `push(_:)` 继续推送。
/// - 只有 `running` 状态下才会输出 buffer 与电平；`paused` 时丢弃 buffer 与电平，事件照常输出；`stop()` 后什么都不输出。
///
/// 线程约束：所有成员线程安全，可从任意线程或 Task 调用；内部只用短暂的锁保护状态。
public final class MockCaptureService: AudioCaptureService, @unchecked Sendable {
    /// 脚本中的一步。
    public enum Step: Sendable {
        /// 向 `remoteAudio` 推送 buffer。
        case remote(TimedBuffer)
        /// 向 `micAudio` 推送 buffer。
        case mic(TimedBuffer)
        /// 向 `events` 推送事件。
        case event(CaptureEvent)
        /// 向 `levels` 推送电平。
        case levels(AudioLevels)
    }

    /// Mock 的生命周期状态。
    public enum State: Sendable, Equatable {
        /// 尚未启动。
        case idle
        /// 采集中。
        case running
        /// 已暂停。
        case paused
        /// 已停止，流已结束。
        case stopped
    }

    /// 系统声音流。
    public let remoteAudio: AsyncStream<TimedBuffer>
    /// 麦克风流。
    public let micAudio: AsyncStream<TimedBuffer>
    /// 事件流。
    public let events: AsyncStream<CaptureEvent>
    /// 电平流。
    public let levels: AsyncStream<AudioLevels>

    private let remoteContinuation: AsyncStream<TimedBuffer>.Continuation
    private let micContinuation: AsyncStream<TimedBuffer>.Continuation
    private let eventContinuation: AsyncStream<CaptureEvent>.Continuation
    private let levelsContinuation: AsyncStream<AudioLevels>.Continuation
    private let lock = NSLock()
    private var pendingScript: [Step]
    private let startError: ScribeError?
    private var currentState: State = .idle
    private var recordedFilter: CaptureFilter?

    /// 创建 Mock。
    /// - Parameters:
    ///   - script: `start(filter:)` 时按顺序推送的步骤。
    ///   - startError: 非 `nil` 时 `start(filter:)` 抛出该错误，用于测试异常路径。
    public init(script: [Step] = [], startError: ScribeError? = nil) {
        (remoteAudio, remoteContinuation) = AsyncStream.makeStream(of: TimedBuffer.self)
        (micAudio, micContinuation) = AsyncStream.makeStream(of: TimedBuffer.self)
        (events, eventContinuation) = AsyncStream.makeStream(of: CaptureEvent.self)
        (levels, levelsContinuation) = AsyncStream.makeStream(of: AudioLevels.self)
        self.pendingScript = script
        self.startError = startError
    }

    /// 当前状态。
    public var state: State { lock.withLock { currentState } }

    /// 最近一次 `start(filter:)` 收到的过滤条件。
    public var lastFilter: CaptureFilter? { lock.withLock { recordedFilter } }

    /// 开始采集并推送脚本。
    /// - Throws: 构造时给出的 `startError`；非 `idle` 状态下调用时抛出 `.underlying`。
    public func start(filter: CaptureFilter) async throws {
        let steps: [Step] = try lock.withLock {
            guard currentState == .idle else {
                throw ScribeError.underlying("MockCaptureService.start called in state \(currentState)")
            }
            if let startError { throw startError }
            currentState = .running
            recordedFilter = filter
            defer { pendingScript = [] }
            return pendingScript
        }
        for step in steps { push(step) }
    }

    /// 手动推送一步。
    /// - Parameter step: 要推送的内容。
    /// - Returns: 内容是否真的被发出（暂停时 buffer 会被丢弃，停止后全部丢弃）。
    @discardableResult
    public func push(_ step: Step) -> Bool {
        lock.withLock {
            switch (step, currentState) {
            case (.remote(let b), .running):
                remoteContinuation.yield(b); return true
            case (.mic(let b), .running):
                micContinuation.yield(b); return true
            case (.levels(let l), .running):
                levelsContinuation.yield(l); return true
            case (.event(let e), .running), (.event(let e), .paused):
                eventContinuation.yield(e); return true
            default:
                return false
            }
        }
    }

    /// 暂停输出 buffer。
    public func pause() async {
        lock.withLock { if currentState == .running { currentState = .paused } }
    }

    /// 恢复输出。
    /// - Throws: 在 `stopped` 状态下调用时抛出 `.deviceUnavailable`。
    public func resume() async throws {
        try lock.withLock {
            if currentState == .stopped { throw ScribeError.deviceUnavailable("mock stopped") }
            if currentState == .paused { currentState = .running }
        }
    }

    /// 停止并结束所有流。
    public func stop() async {
        lock.withLock {
            guard currentState != .stopped else { return }
            currentState = .stopped
            remoteContinuation.finish()
            micContinuation.finish()
            eventContinuation.finish()
            levelsContinuation.finish()
        }
    }
}
