import AVFoundation
import ScribeCore

/// 音频格式转换与重采样工具类。
///
/// 实例内部维护 `AVAudioConverter` 状态缓存，在输入格式保持一致时复用底层转换器，
/// 避免在非 16 kHz 音频的 buffer 边界丢失滤波和重采样状态。
public final class AudioConverter: @unchecked Sendable {
    /// 标准 16 kHz 单声道 Float32 格式（Whisper 标准输入格式）。
    public static let standard16kMonoFloat32: AVAudioFormat = {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ) else {
            fatalError("Failed to initialize standard 16kHz mono Float32 audio format")
        }
        return format
    }()

    /// 目标音频格式。
    public let targetFormat: AVAudioFormat

    private var cachedConverter: AVAudioConverter?
    private var cachedInputFormat: AVAudioFormat?
    private let lock = NSLock()

    /// 创建音频转换器实例。
    /// - Parameter targetFormat: 期望转换的目标音频格式，默认为标准 16kHz Float32 单声道。
    public init(targetFormat: AVAudioFormat = AudioConverter.standard16kMonoFloat32) {
        self.targetFormat = targetFormat
    }

    /// 将 PCM buffer 转换为 `targetFormat`。
    /// 若输入格式与上次一致，则复用内部 `AVAudioConverter` 保持重采样状态；若格式变更，则自动重建转换器。
    /// - Parameter buffer: 输入音频 PCM buffer。
    /// - Returns: 转换后的目标格式 PCM buffer。
    public func convert(buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        if buffer.format == targetFormat {
            return buffer
        }

        lock.lock()
        defer { lock.unlock() }

        if cachedConverter == nil || cachedInputFormat != buffer.format {
            guard let converter = AVAudioConverter(from: buffer.format, to: targetFormat) else {
                throw ScribeError.underlying("Failed to create AVAudioConverter from \(buffer.format) to \(targetFormat)")
            }
            cachedConverter = converter
            cachedInputFormat = buffer.format
        }

        guard let converter = cachedConverter else {
            throw ScribeError.underlying("AVAudioConverter unexpectedly unavailable")
        }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let estimatedOutputFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedOutputFrames) else {
            throw ScribeError.underlying("Failed to allocate AVAudioPCMBuffer for targetFormat \(targetFormat)")
        }

        var error: NSError?
        var hasSuppliedInput = false
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if hasSuppliedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            hasSuppliedInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        if let error = error {
            throw ScribeError.underlying("Audio conversion failed: \(error.localizedDescription)")
        }
        if status == .error {
            throw ScribeError.underlying("Audio conversion returned error status")
        }
        return outBuffer
    }

    /// 重置内部转换器状态。
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        cachedConverter?.reset()
    }

    /// 单次将 PCM buffer 转换为指定目标格式（向后兼容的静态方法）。
    /// - Parameters:
    ///   - buffer: 输入音频 buffer。
    ///   - targetFormat: 目标音频格式。
    /// - Returns: 转换后的音频 buffer。
    public static func convert(
        buffer: AVAudioPCMBuffer,
        to targetFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        if buffer.format == targetFormat {
            return buffer
        }
        let converter = AudioConverter(targetFormat: targetFormat)
        return try converter.convert(buffer: buffer)
    }

    /// 从 Float32 单声道 PCM buffer 中提取 [Float] 采样数组。
    /// - Parameter buffer: 单声道 Float32 PCM buffer。
    /// - Returns: 浮点采样数组。
    public static func extractFloatChannel(from buffer: AVAudioPCMBuffer) -> [Float] {
        guard let floatChannelData = buffer.floatChannelData else {
            return []
        }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return [] }
        let channel0 = floatChannelData[0]
        return Array(UnsafeBufferPointer(start: channel0, count: frameLength))
    }
}
