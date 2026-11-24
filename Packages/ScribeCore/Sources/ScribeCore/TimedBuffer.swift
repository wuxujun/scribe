import AVFoundation

/// 带主机时间戳的音频 buffer，是采集端与转写端之间传递音频的唯一载体。
///
/// - `hostTime` 单位为 mach absolute time ticks（与 `AVAudioTime.hostTime`、`mach_absolute_time()` 同一时基），
///   不是纳秒。换算秒数需使用 `mach_timebase_info`（或 `AVAudioTime.seconds(forHostTime:)`）。
/// - 所有权约定：buffer 一旦通过 `AsyncStream` 发出或传给 `Transcriber.feed(_:)`，
///   发送方不得再修改或复用该 buffer 的内存。
///
/// 线程约束：标记为 `@unchecked Sendable`，安全性依赖上面的所有权约定，而不是编译器检查。
public struct TimedBuffer: @unchecked Sendable {
    /// PCM 音频数据。格式（采样率、声道数）由采集端决定，转写端需自行重采样。
    public let buffer: AVAudioPCMBuffer
    /// 该 buffer 第一帧对应的主机时间（mach ticks）。
    public let hostTime: UInt64

    /// 创建带时间戳的 buffer。
    /// - Parameters:
    ///   - buffer: PCM 数据，调用后所有权转移给接收方。
    ///   - hostTime: 第一帧的主机时间（mach ticks）。
    public init(buffer: AVAudioPCMBuffer, hostTime: UInt64) {
        self.buffer = buffer
        self.hostTime = hostTime
    }
}
