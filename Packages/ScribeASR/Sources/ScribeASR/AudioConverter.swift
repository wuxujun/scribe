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
    private var reusableScratchBuffer: AVAudioPCMBuffer?
    private let lock = NSLock()

    /// 创建音频转换器实例。
    /// - Parameter targetFormat: 期望转换的目标音频格式，默认为标准 16kHz Float32 单声道。
    public init(targetFormat: AVAudioFormat = AudioConverter.standard16kMonoFloat32) {
        self.targetFormat = targetFormat
    }

    /// 将 PCM buffer 转换为 `targetFormat`。
    ///
    /// - Note: 当输入与目标格式一致时直接零拷贝返回原 buffer；否则复用缓存的 `AVAudioConverter` 保持重采样状态。
    ///   由于 `AnalyzerInput` 会在异步队列中持有返回的 `AVAudioPCMBuffer` 所有权，每次格式转换必须返回独立的
    ///   输出 buffer（避免后续转换覆盖队列中未消费的 PCM 内存），但在采样率相同时按精确帧数分配以减少内存开销。
    /// - Parameter buffer: 输入音频 PCM buffer。
    /// - Returns: 转换后的目标格式 PCM buffer。
    public func convert(buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        if buffer.format == targetFormat {
            return buffer
        }

        lock.lock()
        defer { lock.unlock() }

        let converter = try getOrCreateConverterLocked(for: buffer.format)
        let estimatedOutputFrames = estimateOutputFrameCapacity(for: buffer)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedOutputFrames) else {
            throw ScribeError.underlying("Failed to allocate AVAudioPCMBuffer for targetFormat \(targetFormat)")
        }

        try performConversionLocked(converter: converter, input: buffer, output: outBuffer)
        return outBuffer
    }

    /// 将 PCM buffer 转换为 `targetFormat`（单声道 Float32）并直接提取 `[Float]`，内部复用临时输出缓冲避免热路径重复分配。
    /// - Parameter buffer: 输入音频 PCM buffer。
    /// - Returns: 目标格式的浮点采样数组。
    public func convertToFloatSamples(buffer: AVAudioPCMBuffer) throws -> [Float] {
        if buffer.format == targetFormat {
            return Self.extractFloatChannel(from: buffer)
        }

        lock.lock()
        defer { lock.unlock() }

        let converter = try getOrCreateConverterLocked(for: buffer.format)
        let neededFrames = estimateOutputFrameCapacity(for: buffer)
        if reusableScratchBuffer == nil || (reusableScratchBuffer?.frameCapacity ?? 0) < neededFrames {
            guard let scratch = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: neededFrames) else {
                throw ScribeError.underlying("Failed to allocate reusable AVAudioPCMBuffer for targetFormat \(targetFormat)")
            }
            reusableScratchBuffer = scratch
        }

        guard let scratch = reusableScratchBuffer else {
            throw ScribeError.underlying("Reusable AVAudioPCMBuffer unexpectedly unavailable")
        }
        scratch.frameLength = 0
        try performConversionLocked(converter: converter, input: buffer, output: scratch)
        return Self.extractFloatChannel(from: scratch)
    }

    private func getOrCreateConverterLocked(for inputFormat: AVAudioFormat) throws -> AVAudioConverter {
        if cachedConverter == nil || cachedInputFormat != inputFormat {
            guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw ScribeError.underlying("Failed to create AVAudioConverter from \(inputFormat) to \(targetFormat)")
            }
            cachedConverter = converter
            cachedInputFormat = inputFormat
        }
        guard let converter = cachedConverter else {
            throw ScribeError.underlying("AVAudioConverter unexpectedly unavailable")
        }
        return converter
    }

    private func estimateOutputFrameCapacity(for buffer: AVAudioPCMBuffer) -> AVAudioFrameCount {
        let inRate = buffer.format.sampleRate
        let outRate = targetFormat.sampleRate
        if abs(inRate - outRate) < 1e-6 {
            return max(1, buffer.frameLength)
        }
        let ratio = outRate / max(1, inRate)
        let scaled = ceil(Double(buffer.frameLength) * ratio)
        // 重采样滤波器可能产生少量额外输出帧，留出合理余量而非固定 +1024 过度分配
        return AVAudioFrameCount(max(1.0, scaled + 64.0))
    }

    private func performConversionLocked(
        converter: AVAudioConverter,
        input: AVAudioPCMBuffer,
        output: AVAudioPCMBuffer
    ) throws {
        var error: NSError?
        var hasSuppliedInput = false
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if hasSuppliedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            hasSuppliedInput = true
            outStatus.pointee = .haveData
            return input
        }

        if let error = error {
            throw ScribeError.underlying("Audio conversion failed: \(error.localizedDescription)")
        }
        if status == .error {
            throw ScribeError.underlying("Audio conversion returned error status")
        }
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
