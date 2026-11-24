import AVFoundation
import ScribeCore

extension TimedBuffer {
    /// 生成一段静音 buffer，供测试使用（16 kHz 单声道 Float32）。
    ///
    /// - Parameters:
    ///   - frames: 帧数，必须大于 0。
    ///   - hostTime: 主机时间（mach ticks）。
    ///   - sampleRate: 采样率，默认 16000。
    /// - Returns: 帧长为 `frames` 的静音 buffer。
    public static func silence(frames: AVAudioFrameCount, hostTime: UInt64, sampleRate: Double = 16_000) -> TimedBuffer {
        precondition(frames > 0, "frames must be > 0")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
        else { preconditionFailure("failed to allocate test buffer") }
        buffer.frameLength = frames
        return TimedBuffer(buffer: buffer, hostTime: hostTime)
    }
}
