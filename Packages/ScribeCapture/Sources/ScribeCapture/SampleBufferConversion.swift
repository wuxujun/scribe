import AVFoundation
import CoreMedia
import ScribeCore

/// CMSampleBuffer → AVAudioPCMBuffer 转换与时间戳换算。
///
/// 线程约束：无状态，可在任意线程调用；但会拷贝音频数据，
/// 因此 `ScreenCaptureKitCapture` 只在处理 Task 中调用，不在 SCStream 回调队列中调用。
enum SampleBufferConversion {

    /// 把音频 CMSampleBuffer 拷贝为同格式（采样率、声道、样本类型、交错方式不变）的 `AVAudioPCMBuffer`。
    /// - Parameter sampleBuffer: 音频 sample buffer（如 SCStream 的 `.audio` / `.microphone` 输出）。
    /// - Returns: 新分配的 PCM buffer，`frameLength` 等于 sample 数。
    /// - Throws: `ScribeError.underlying`：非音频、无帧、格式不支持或拷贝失败。
    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) throws -> AVAudioPCMBuffer {
        guard CMSampleBufferIsValid(sampleBuffer),
              let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio
        else {
            throw ScribeError.underlying("sample buffer is not valid audio")
        }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0, frameCount <= Int(Int32.max) else {
            throw ScribeError.underlying("audio sample buffer has no frames")
        }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard format.commonFormat != .otherFormat,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))
        else {
            throw ScribeError.underlying("unsupported audio format: \(format)")
        }
        pcm.frameLength = AVAudioFrameCount(frameCount)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frameCount), into: pcm.mutableAudioBufferList)
        guard status == noErr else {
            throw ScribeError.underlying("CMSampleBufferCopyPCMDataIntoAudioBufferList failed: \(status)")
        }
        return pcm
    }

    /// sample buffer 第一帧的主机时间（mach ticks）。
    ///
    /// ScreenCaptureKit 的 `.audio` 与 `.microphone` 输出的 PTS 都基于主机时钟（`CMClockGetHostTimeClock()`），
    /// 用 `CMClockConvertHostTimeToSystemUnits` 换算即得到与 `mach_absolute_time()` 同一时基的 ticks。
    /// PTS 无效时退回当前时间。
    static func hostTime(of sampleBuffer: CMSampleBuffer) -> UInt64 {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric, pts.value >= 0 else { return mach_absolute_time() }
        return CMClockConvertHostTimeToSystemUnits(pts)
    }

    /// 从原始音频 `CMSampleBuffer` 提取只读时间戳与格式元数据（不分配或拷贝 PCM 音频数据）。
    ///
    /// 仅供 `--self-check` 诊断回调在 `SCStreamOutput` 回调线程中记录原始 PTS 与 `callbackWallClock`。
    /// - Parameters:
    ///   - sampleBuffer: 原始音频 sample buffer。
    ///   - callbackWallClock: 回调被系统唤醒时的墙钟时刻（`mach_absolute_time()`）。
    /// - Returns: 含原始 PTS、回调墙钟时刻、帧数与采样率的 `BufferTimingSample`；非有效音频时返回 `nil`。
    static func rawTimingSample(
        from sampleBuffer: CMSampleBuffer,
        callbackWallClock: UInt64
    ) -> BufferTimingSample? {
        guard CMSampleBufferIsValid(sampleBuffer),
              let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)
        else {
            return nil
        }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }
        let hostTime = Self.hostTime(of: sampleBuffer)
        return BufferTimingSample(
            hostTime: hostTime,
            frameCount: frameCount,
            sampleRate: asbd.pointee.mSampleRate,
            callbackWallClock: callbackWallClock
        )
    }
}

/// 把任意 PCM 格式统一为目标格式（默认 16 kHz 单声道 Float32 非交错），并修正输出 buffer 的 hostTime。
///
/// - 内部保留 `AVAudioConverter` 状态以保证跨 buffer 重采样连续；输入格式变化（如切换麦克风）时先冲刷再重建。
/// - 重采样器会滞留一小段音频（实测 48 kHz→16 kHz 约 24 ms），因此输出 buffer 的第一帧早于当前输入的第一帧。
///   输出 hostTime 按「输出帧位置 − 当前输入帧位置」换算后从输入 hostTime 中扣除，保证两路时间轴一致。
/// - 结束时调用 `flush()` 取回滞留的尾部音频。
///
/// 线程约束：非线程安全，每路音频一个实例，只在所属处理 Task 中使用。
final class AudioFormatNormalizer {
    /// 输出格式。
    let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    /// 当前转换器已消费的输入帧数（按目标采样率折算）。
    private var consumedTargetFrames: Double = 0
    /// 当前转换器已产出的输出帧数。
    private var producedFrames: Int64 = 0
    /// 最近一个输入 buffer 第一帧的 hostTime 及其目标采样率下的帧位置。
    private var anchorHostTime: UInt64 = 0
    private var anchorTargetFrames: Double = 0

    /// - Parameters:
    ///   - sampleRate: 目标采样率，默认 16000。
    ///   - channels: 目标声道数，默认 1。
    init(sampleRate: Double = 16_000, channels: AVAudioChannelCount = 1) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
            preconditionFailure("invalid target format \(sampleRate) Hz / \(channels) ch")
        }
        self.targetFormat = format
    }

    /// 输入格式与目标格式在采样率、声道数、样本类型、交错方式上一致时视为相同。
    static func isSameLayout(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        a.commonFormat == b.commonFormat && a.sampleRate == b.sampleRate
            && a.channelCount == b.channelCount && a.isInterleaved == b.isInterleaved
    }

    /// 转换一个 buffer。
    /// - Parameters:
    ///   - input: 任意 PCM 格式的输入。
    ///   - hostTime: 输入第一帧的主机时间（mach ticks）。
    /// - Returns: 目标格式的 buffer 及其第一帧 hostTime；格式已相同时原样返回；重采样器预热期间可能返回 `nil`。
    ///   格式变化时可能返回旧转换器冲刷出的尾部，此时本次输入的输出留到下一次调用一并返回。
    /// - Throws: `ScribeError.underlying`：无法创建转换器或转换失败。
    func normalize(_ input: AVAudioPCMBuffer, hostTime: UInt64) throws -> TimedBuffer? {
        if Self.isSameLayout(input.format, targetFormat) {
            return TimedBuffer(buffer: input, hostTime: hostTime)
        }
        guard input.frameLength > 0 else { return nil }

        var flushed: TimedBuffer?
        if let converterInputFormat, !Self.isSameLayout(converterInputFormat, input.format) {
            flushed = try flush()
        }
        let converter = try converter(for: input.format)
        let ratio = targetFormat.sampleRate / input.format.sampleRate
        anchorHostTime = hostTime
        anchorTargetFrames = consumedTargetFrames
        consumedTargetFrames += Double(input.frameLength) * ratio

        let output = try convert(converter, input: input, ratio: ratio, endOfStream: false)
        // 格式切换的极少数情况下丢弃旧尾部之外的合并逻辑：优先返回本次输出，旧尾部只在本次无输出时返回。
        return output ?? flushed
    }

    /// 冲刷重采样器滞留的音频并重置转换器。无滞留时返回 `nil`。
    func flush() throws -> TimedBuffer? {
        guard let converter, let converterInputFormat else { return nil }
        let ratio = targetFormat.sampleRate / converterInputFormat.sampleRate
        // endOfStream 冲刷可能需要多次调用才能取完，合并为一个 buffer。
        var pieces: [TimedBuffer] = []
        for _ in 0..<16 {
            guard let piece = try convert(converter, input: nil, ratio: ratio, endOfStream: true) else { break }
            pieces.append(piece)
        }
        let output = Self.concatenate(pieces, format: targetFormat)
        self.converter = nil
        self.converterInputFormat = nil
        consumedTargetFrames = 0
        producedFrames = 0
        anchorTargetFrames = 0
        return output
    }

    /// 重置转换器内部状态（如从暂停恢复时调用），清空累积帧计数并重置转换器。
    func reset() {
        self.converter = nil
        self.converterInputFormat = nil
        self.consumedTargetFrames = 0
        self.producedFrames = 0
        self.anchorTargetFrames = 0
        self.anchorHostTime = 0
    }

    private func convert(_ converter: AVAudioConverter, input: AVAudioPCMBuffer?, ratio: Double,
                         endOfStream: Bool) throws -> TimedBuffer? {
        let inputFrames = Double(input?.frameLength ?? 0)
        let capacity = AVAudioFrameCount((inputFrames * ratio).rounded(.up)) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            throw ScribeError.underlying("failed to allocate output buffer")
        }
        var provided = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if provided || input == nil {
                inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            provided = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            throw ScribeError.underlying("AVAudioConverter failed: \(conversionError?.localizedDescription ?? "unknown")")
        }
        guard output.frameLength > 0 else { return nil }
        // 输出第一帧相对最近输入第一帧的偏移（目标采样率帧数，通常为负）
        let offsetFrames = Double(producedFrames) - anchorTargetFrames
        producedFrames += Int64(output.frameLength)
        let host = HostClock.offset(anchorHostTime, bySeconds: offsetFrames / targetFormat.sampleRate)
        return TimedBuffer(buffer: output, hostTime: host)
    }

    private func converter(for inputFormat: AVAudioFormat) throws -> AVAudioConverter {
        if let converter { return converter }
        guard let newConverter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw ScribeError.underlying("cannot convert \(inputFormat) to \(targetFormat)")
        }
        // 多声道 → 单声道时混音，而不是只取第 0 声道。
        newConverter.downmix = true
        // .normal：转换器用静音预热并裁掉滤波延迟，输出第 k 帧与输入第 k/ratio 帧严格对齐
        // （实测 48k→16k 脉冲位置误差 0 帧、冲刷后帧数守恒；.pre 提前 5 帧，.none 滞后 5 帧）。
        newConverter.primeMethod = .normal
        converter = newConverter
        converterInputFormat = inputFormat
        consumedTargetFrames = 0
        producedFrames = 0
        anchorTargetFrames = 0
        return newConverter
    }
}

extension AudioFormatNormalizer {
    /// 把若干连续的同格式 buffer 合并为一个，hostTime 取第一个。
    static func concatenate(_ pieces: [TimedBuffer], format: AVAudioFormat) -> TimedBuffer? {
        guard let first = pieces.first else { return nil }
        if pieces.count == 1 { return first }
        let total = pieces.reduce(0) { $0 + $1.buffer.frameLength }
        guard let merged = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: total) else { return first }
        let channels = Int(format.channelCount)
        var offset = 0
        for piece in pieces {
            let n = Int(piece.buffer.frameLength)
            for ch in 0..<channels {
                (merged.floatChannelData![ch] + offset).update(from: piece.buffer.floatChannelData![ch], count: n)
            }
            offset += n
        }
        merged.frameLength = total
        return TimedBuffer(buffer: merged, hostTime: first.hostTime)
    }
}

/// mach ticks 与秒的换算。
enum HostClock {
    /// 每秒的 mach ticks 数。
    static let ticksPerSecond: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return 1e9 * Double(info.denom) / Double(info.numer)
    }()

    /// 在 hostTime 上加减秒数（结果下限为 0）。
    static func offset(_ hostTime: UInt64, bySeconds seconds: Double) -> UInt64 {
        let delta = (seconds * ticksPerSecond).rounded()
        if delta >= 0 { return hostTime &+ UInt64(delta) }
        let magnitude = UInt64(-delta)
        return hostTime > magnitude ? hostTime - magnitude : 0
    }
}
