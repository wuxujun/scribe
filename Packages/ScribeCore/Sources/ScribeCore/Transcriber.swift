import AVFoundation

/// 转写引擎协议。每个实例只负责一路音频（一个 `Speaker`，由 `ASRConfig.speaker` 决定）。
///
/// 生命周期：`start(sessionOrigin:)` → 多次 `feed(_:)` → `finish()`。实例不可重复使用。
///
/// 线程约束：
/// - `feed(_:)` 可在任意线程调用（包括实时音频回调线程），必须线程安全、立即返回，
///   不得加锁等待、不得做推理或 I/O；实现应只把输入放进队列或 `AsyncStream`，由独立 Task 处理。
/// - `start(sessionOrigin:)` 与 `finish()` 可从任意 Task 调用，但不得并发调用。
/// - `segments` 只允许一个消费者，多次迭代的结果未定义。
public protocol Transcriber: AnyObject, Sendable {
    /// 输出的片段流。
    ///
    /// - 同一句的 volatile 与 final 片段共享 `id`。
    /// - `finish()` 输出完所有 final 片段后正常结束。
    /// - 运行期出错时以 `ScribeError` 结束（`finish(throwing:)`）。
    var segments: AsyncThrowingStream<Segment, Error> { get }

    /// 启动引擎（加载模型等）。
    /// - Parameter sessionOrigin: 会话起点的主机时间（mach ticks）。
    ///   实现用 `(input.hostTime - sessionOrigin)` 换算出 `Segment.start/end`（秒）。
    /// - Throws: `ScribeError`，例如 `.engineUnavailable`、`.unsupportedLocale`。
    func start(sessionOrigin: UInt64) async throws

    /// 输入一段音频。可在任意线程调用，不得阻塞。
    ///
    /// 调用后 `input.buffer` 的所有权转移给转写器。在 `start` 之前或 `finish` 之后调用时，
    /// 实现应静默丢弃输入。
    /// - Parameter input: 带主机时间戳的音频。
    func feed(_ input: TimedBuffer)

    /// 结束输入：处理完剩余音频，输出最后的 final 片段，然后结束 `segments` 流。
    func finish() async
}
