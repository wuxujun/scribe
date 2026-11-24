import Foundation
import ScribeCore

/// 测试用的 `Transcriber`：返回预设的 `Segment`。
///
/// 行为：
/// - 启动后每次 `feed(_:)` 输出脚本中的下一个片段；
/// - `finish()` 输出剩余片段，然后结束流（如果给了 `finishError`，就以该错误结束）；
/// - 在 `start` 之前或 `finish` 之后调用 `feed(_:)` 会被静默忽略。
///
/// 线程约束：`feed(_:)` 可在任意线程调用，只持有短暂的锁，不阻塞。
public final class MockTranscriber: Transcriber, @unchecked Sendable {
    /// 生命周期状态。
    public enum State: Sendable, Equatable {
        /// 尚未启动。
        case idle
        /// 已启动，接受输入。
        case running
        /// 已结束。
        case finished
    }

    /// 构造时给出的配置。
    public let config: ASRConfig
    /// 片段输出流。
    public let segments: AsyncThrowingStream<Segment, Error>

    private let continuation: AsyncThrowingStream<Segment, Error>.Continuation
    private let lock = NSLock()
    private var pending: [Segment]
    private let startError: ScribeError?
    private let finishError: ScribeError?
    private var currentState: State = .idle
    private var origin: UInt64?
    private var fedTimes: [UInt64] = []

    /// 创建 Mock。
    /// - Parameters:
    ///   - config: 引擎配置，默认 Whisper、remote。
    ///   - script: 预设输出的片段，按顺序输出。
    ///   - startError: 非 `nil` 时 `start` 抛出该错误。
    ///   - finishError: 非 `nil` 时 `finish` 以该错误结束流。
    public init(
        config: ASRConfig = ASRConfig(engine: .whisper, speaker: .remote),
        script: [Segment] = [],
        startError: ScribeError? = nil,
        finishError: ScribeError? = nil
    ) {
        self.config = config
        self.pending = script
        self.startError = startError
        self.finishError = finishError
        (segments, continuation) = AsyncThrowingStream.makeStream(of: Segment.self, throwing: Error.self)
    }

    /// 当前状态。
    public var state: State { lock.withLock { currentState } }
    /// `start` 收到的会话起点。
    public var sessionOrigin: UInt64? { lock.withLock { origin } }
    /// 已接收的 buffer 的 hostTime，按接收顺序排列。
    public var fedHostTimes: [UInt64] { lock.withLock { fedTimes } }

    /// 启动。
    /// - Throws: `startError`；非 `idle` 状态下调用时抛出 `.underlying`。
    public func start(sessionOrigin: UInt64) async throws {
        try lock.withLock {
            guard currentState == .idle else {
                throw ScribeError.underlying("MockTranscriber.start called in state \(currentState)")
            }
            if let startError { throw startError }
            origin = sessionOrigin
            currentState = .running
        }
    }

    /// 接收音频；运行中时输出下一个预设片段。
    public func feed(_ input: TimedBuffer) {
        lock.withLock {
            guard currentState == .running else { return }
            fedTimes.append(input.hostTime)
            if !pending.isEmpty { continuation.yield(pending.removeFirst()) }
        }
    }

    /// 输出剩余片段并结束流。
    public func finish() async {
        lock.withLock {
            guard currentState != .finished else { return }
            currentState = .finished
            for s in pending { continuation.yield(s) }
            pending = []
            continuation.finish(throwing: finishError)
        }
    }

    /// 模拟运行期故障：立即以 `error` 结束流。
    /// - Parameter error: 结束流使用的错误。
    public func fail(_ error: ScribeError) {
        lock.withLock {
            guard currentState != .finished else { return }
            currentState = .finished
            continuation.finish(throwing: error)
        }
    }
}
