import Accelerate
import AudioToolbox
@preconcurrency import AVFoundation
import Foundation
import os
import ScribeCore

/// VPIO 对其他应用音频的压低（ducking）与底层 AudioUnit 实验配置。
///
/// 默认值保持历史行为（`enableAdvancedDucking = false`、`duckingLevel = .min`、在 `prepare()` 前通过 `AVAudioInputNode` 设置）。
public struct VPIODuckingConfiguration: Sendable, Equatable {
    public enum DuckingLevel: String, Sendable, CaseIterable {
        case `default`
        case min
        case mid
        case max

        @available(macOS 14.0, *)
        var avLevel: AVAudioVoiceProcessingOtherAudioDuckingConfiguration.Level {
            switch self {
            case .default: return .default
            case .min: return .min
            case .mid: return .mid
            case .max: return .max
            }
        }

        @available(macOS 14.0, *)
        var auLevel: AUVoiceIOOtherAudioDuckingLevel {
            switch self {
            case .default: return .default
            case .min: return .min
            case .mid: return .mid
            case .max: return .max
            }
        }
    }

    public enum ApplyTiming: String, Sendable, CaseIterable {
        case beforePrepare = "before-prepare"
        case afterStart = "after-start"
    }

    public var enableAdvancedDucking: Bool
    public var duckingLevel: DuckingLevel
    public var applyTiming: ApplyTiming
    public var useDirectAudioUnitAPI: Bool
    public var tryLegacyDuckNonVoiceAudioZero: Bool
    public var enableAGC: Bool?
    public var muteOutput: Bool?
    public var bypassVoiceProcessing: Bool?

    public init(
        enableAdvancedDucking: Bool = false,
        duckingLevel: DuckingLevel = .min,
        applyTiming: ApplyTiming = .beforePrepare,
        useDirectAudioUnitAPI: Bool = false,
        tryLegacyDuckNonVoiceAudioZero: Bool = false,
        enableAGC: Bool? = nil,
        muteOutput: Bool? = nil,
        bypassVoiceProcessing: Bool? = nil
    ) {
        self.enableAdvancedDucking = enableAdvancedDucking
        self.duckingLevel = duckingLevel
        self.applyTiming = applyTiming
        self.useDirectAudioUnitAPI = useDirectAudioUnitAPI
        self.tryLegacyDuckNonVoiceAudioZero = tryLegacyDuckNonVoiceAudioZero
        self.enableAGC = enableAGC
        self.muteOutput = muteOutput
        self.bypassVoiceProcessing = bypassVoiceProcessing
    }
}

/// VPIO 麦克风采集内部协议（便于 `ScreenCaptureKitCapture` 在单元测试中注入失败替身）。
protocol VPIOMicCapturing: AnyObject, Sendable {
    var micAudio: AsyncStream<TimedBuffer> { get }
    var nativeFormat: String? { get }
    var rawPeak: Float { get }
    var channelPeaks: [Float] { get }
    var callbackTimingSamples: [BufferTimingSample] { get }
    func setRawTimingHandler(_ handler: (@Sendable (BufferTimingSample) -> Void)?)
    func start() throws
    func stop() async
}

/// 基于 `AVAudioEngine` + `VoiceProcessingIO`（`setVoiceProcessingEnabled(true)`）的麦克风采集器。
///
/// - 目的：在系统扬声器外放场景下利用 macOS VPIO 进行回声消除（AEC）。
/// - 时间轴对齐：`AVAudioEngine` tap 回调给出的 `AVAudioTime.hostTime` 与 `SCStream` PTS 转换后的 `hostTime`
///   同属 mach absolute time ticks 时基；在重采样 Task 中按样本推进 `hostTime`，与现有 `micAudio` 路径一致。
/// - 线程约束：audio tap 回调线程只做快速拷贝与 `AsyncStream.Continuation.yield`，不做格式转换或阻塞操作。
final class VPIOMicCapture: VPIOMicCapturing, @unchecked Sendable {
    /// 标准化后的 16 kHz 单声道 Float32 麦克风流。
    ///
    /// - 缓冲上限：3000 个 buffer（与 `ScreenCaptureKitCapture.Configuration.micAudioBufferLimit` 一致，对应约 30 秒）。
    /// - 溢出策略：`.bufferingNewest`，下游消费不及时时丢弃最旧数据以保证内存有界。
    let micAudio: AsyncStream<TimedBuffer>

    private let micContinuation: AsyncStream<TimedBuffer>.Continuation

    /// 原始回调流上限：1024 个 buffer（约 20 秒），与 `ScreenCaptureKitCapture.rawBufferLimit` 一致。
    /// 采用 `.bufferingNewest` 丢弃最旧数据。
    private static let rawBufferLimit = 1024

    private struct RawTapSample: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        let hostTime: UInt64
    }

    private let rawStream: AsyncStream<RawTapSample>
    private let rawContinuation: AsyncStream<RawTapSample>.Continuation

    private let engine = AVAudioEngine()
    private let duckingConfiguration: VPIODuckingConfiguration
    private let logger = Logger(subsystem: "com.scribe.capture", category: "VPIOMicCapture")
    private var silentSourceNode: AVAudioSourceNode?
    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let rawTimingHandlerLock = OSAllocatedUnfairLock<(@Sendable (BufferTimingSample) -> Void)?>(initialState: nil)
    private var pumpTask: Task<Void, Never>?

    private struct State {
        var isRunning = false
        var isStopped = false
        var tapInstalled = false
        var nativeFormat: String?
        var rawPeak: Float = 0
        var channelPeaks: [Float] = []
        var callbackTimingSamples: [BufferTimingSample] = []
    }

    var nativeFormat: String? {
        stateLock.withLock { $0.nativeFormat }
    }

    var rawPeak: Float {
        stateLock.withLock { $0.rawPeak }
    }

    var channelPeaks: [Float] {
        stateLock.withLock { $0.channelPeaks }
    }

    var callbackTimingSamples: [BufferTimingSample] {
        stateLock.withLock { $0.callbackTimingSamples }
    }

    func setRawTimingHandler(_ handler: (@Sendable (BufferTimingSample) -> Void)?) {
        let previous = rawTimingHandlerLock.withLock { current -> (@Sendable (BufferTimingSample) -> Void)? in
            let old = current
            current = handler
            return old
        }
        _ = previous
    }

    init(duckingConfiguration: VPIODuckingConfiguration = VPIODuckingConfiguration()) {
        self.duckingConfiguration = duckingConfiguration
        var micCont: AsyncStream<TimedBuffer>.Continuation!
        self.micAudio = AsyncStream(bufferingPolicy: .bufferingNewest(3000)) { micCont = $0 }
        self.micContinuation = micCont

        var rawCont: AsyncStream<RawTapSample>.Continuation!
        self.rawStream = AsyncStream(bufferingPolicy: .bufferingNewest(Self.rawBufferLimit)) { rawCont = $0 }
        self.rawContinuation = rawCont
    }

    func start() throws {
        let shouldStart = stateLock.withLock { state -> Bool in
            guard !state.isRunning, !state.isStopped else { return false }
            state.isRunning = true
            state.callbackTimingSamples.reserveCapacity(1500)
            return true
        }
        guard shouldStart else { return }

        do {
            let inputNode = engine.inputNode
            try inputNode.setVoiceProcessingEnabled(true)

            if duckingConfiguration.applyTiming == .beforePrepare {
                applyDuckingAndAudioUnitOptions(to: inputNode)
            }

            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw ScribeError.deviceUnavailable("VPIO inputNode format invalid: \(inputFormat)")
            }

            let formatDesc = "\(Int(inputFormat.sampleRate)) Hz / \(inputFormat.channelCount) ch / "
                + (inputFormat.commonFormat == .pcmFormatFloat32 ? "Float32" : "\(inputFormat.commonFormat.rawValue)")
            stateLock.withLock { $0.nativeFormat = formatDesc }

            // AVAudioIONode.h: Voice processing 仅在引擎向音频设备渲染时生效；
            // 连接静音 sourceNode -> mainMixerNode(音量 0) -> outputNode 以驱动 VPIO 输出端渲染而不发声。
            // AVAudioIONode.h 要求 inputNode.outputFormat 与 outputNode.inputFormat 完全一致，故统一传 inputFormat。
            let outputNode = engine.outputNode
            let mainMixer = engine.mainMixerNode
            let silentSource = AVAudioSourceNode(format: inputFormat) { _, _, _, audioBufferList in
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                for buf in abl {
                    if let ptr = buf.mData {
                        memset(ptr, 0, Int(buf.mDataByteSize))
                    }
                }
                return noErr
            }
            engine.attach(silentSource)
            engine.connect(silentSource, to: mainMixer, format: inputFormat)
            engine.connect(mainMixer, to: outputNode, format: inputFormat)
            mainMixer.outputVolume = 0
            silentSourceNode = silentSource

            let rawCont = rawContinuation
            let stateLock = stateLock
            let rawTimingHandlerLock = rawTimingHandlerLock

            // tap 格式传 nil 使用节点输出原生格式，避免 VPIO 声道/采样率不匹配错误
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, time in
                let wallClock = mach_absolute_time()
                let hostTime = time.isHostTimeValid ? time.hostTime : wallClock
                guard let copied = Self.copyPCMBuffer(buffer) else { return }
                let timing = BufferTimingSample(
                    hostTime: hostTime,
                    frameCount: Int(copied.frameLength),
                    sampleRate: copied.format.sampleRate,
                    callbackWallClock: wallClock
                )
                stateLock.withLock { $0.callbackTimingSamples.append(timing) }
                if let handler = rawTimingHandlerLock.withLock({ $0 }) {
                    handler(timing)
                }
                rawCont.yield(RawTapSample(buffer: copied, hostTime: hostTime))
            }
            stateLock.withLock { $0.tapInstalled = true }

            pumpTask = makePumpTask()

            engine.prepare()
            try engine.start()

            if duckingConfiguration.applyTiming == .afterStart {
                applyDuckingAndAudioUnitOptions(to: inputNode)
            }
        } catch {
            cleanupEngineOnStartFailure()
            throw error
        }
    }

    func stop() async {
        let (wasRunning, tapInstalled) = stateLock.withLock { state -> (Bool, Bool) in
            if state.isStopped { return (false, false) }
            state.isStopped = true
            let running = state.isRunning
            let tap = state.tapInstalled
            state.isRunning = false
            state.tapInstalled = false
            return (running, tap)
        }

        if wasRunning {
            if tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
            }
            engine.stop()
            if let silentSourceNode {
                engine.detach(silentSourceNode)
                self.silentSourceNode = nil
            }
        }

        rawContinuation.finish()
        if let task = pumpTask {
            await task.value
            pumpTask = nil
        }
        micContinuation.finish()
    }

    private func cleanupEngineOnStartFailure() {
        let tapInstalled = stateLock.withLock { state -> Bool in
            let tap = state.tapInstalled
            state.tapInstalled = false
            state.isRunning = false
            return tap
        }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
        if let silentSourceNode {
            engine.detach(silentSourceNode)
            self.silentSourceNode = nil
        }
    }

    private func applyDuckingAndAudioUnitOptions(to inputNode: AVAudioInputNode) {
        let cfg = duckingConfiguration
        if #available(macOS 14.0, *) {
            if cfg.useDirectAudioUnitAPI, let au = inputNode.audioUnit {
                var auConfig = AUVoiceIOOtherAudioDuckingConfiguration(
                    mEnableAdvancedDucking: DarwinBoolean(cfg.enableAdvancedDucking),
                    mDuckingLevel: cfg.duckingLevel.auLevel
                )
                let status = AudioUnitSetProperty(
                    au,
                    kAUVoiceIOProperty_OtherAudioDuckingConfiguration,
                    kAudioUnitScope_Global,
                    0,
                    &auConfig,
                    UInt32(MemoryLayout<AUVoiceIOOtherAudioDuckingConfiguration>.size)
                )
                logger.info("VPIO AU ducking set (adv=\(cfg.enableAdvancedDucking, privacy: .public), level=\(cfg.duckingLevel.rawValue, privacy: .public), timing=\(cfg.applyTiming.rawValue, privacy: .public)) status=\(status, privacy: .public)")
            } else {
                inputNode.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: ObjCBool(cfg.enableAdvancedDucking),
                    duckingLevel: cfg.duckingLevel.avLevel
                )
                logger.info("VPIO AV ducking set (adv=\(cfg.enableAdvancedDucking, privacy: .public), level=\(cfg.duckingLevel.rawValue, privacy: .public), timing=\(cfg.applyTiming.rawValue, privacy: .public))")
            }
        }

        guard let au = inputNode.audioUnit else { return }

        if cfg.tryLegacyDuckNonVoiceAudioZero {
            var zero: UInt32 = 0
            let status = AudioUnitSetProperty(
                au,
                2102, // kAUVoiceIOProperty_DuckNonVoiceAudio (iOS-only deprecated)
                kAudioUnitScope_Global,
                0,
                &zero,
                UInt32(MemoryLayout<UInt32>.size)
            )
            logger.info("VPIO legacy kAUVoiceIOProperty_DuckNonVoiceAudio=0 status=\(status, privacy: .public)")
        }

        if let enableAGC = cfg.enableAGC {
            var val: UInt32 = enableAGC ? 1 : 0
            let status = AudioUnitSetProperty(
                au,
                kAUVoiceIOProperty_VoiceProcessingEnableAGC,
                kAudioUnitScope_Global,
                0,
                &val,
                UInt32(MemoryLayout<UInt32>.size)
            )
            logger.info("VPIO AGC=\(val, privacy: .public) status=\(status, privacy: .public)")
        }

        if let muteOutput = cfg.muteOutput {
            var val: UInt32 = muteOutput ? 1 : 0
            let status = AudioUnitSetProperty(
                au,
                kAUVoiceIOProperty_MuteOutput,
                kAudioUnitScope_Global,
                0,
                &val,
                UInt32(MemoryLayout<UInt32>.size)
            )
            logger.info("VPIO MuteOutput=\(val, privacy: .public) status=\(status, privacy: .public)")
        }

        if let bypassVP = cfg.bypassVoiceProcessing {
            var val: UInt32 = bypassVP ? 1 : 0
            let status = AudioUnitSetProperty(
                au,
                kAUVoiceIOProperty_BypassVoiceProcessing,
                kAudioUnitScope_Global,
                0,
                &val,
                UInt32(MemoryLayout<UInt32>.size)
            )
            logger.info("VPIO BypassVoiceProcessing=\(val, privacy: .public) status=\(status, privacy: .public)")
        }
    }

    // MARK: - Pump & Resample

    private func makePumpTask() -> Task<Void, Never> {
        let rawStream = rawStream
        let micContinuation = micContinuation
        let stateLock = stateLock
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!

        return Task.detached(priority: .userInitiated) {
            var converter: AVAudioConverter?
            var lastInputFormat: AVAudioFormat?

            for await sample in rawStream {
                let inputBuffer = sample.buffer
                let inFormat = inputBuffer.format
                let perChannelPeaks = Self.computePerChannelPeaks(inputBuffer)
                let peak = perChannelPeaks.max() ?? 0
                stateLock.withLock { state in
                    state.rawPeak = max(state.rawPeak, peak)
                    if state.channelPeaks.count != perChannelPeaks.count {
                        state.channelPeaks = perChannelPeaks
                    } else {
                        for i in perChannelPeaks.indices {
                            state.channelPeaks[i] = max(state.channelPeaks[i], perChannelPeaks[i])
                        }
                    }
                }

                if lastInputFormat == nil ||
                    lastInputFormat!.sampleRate != inFormat.sampleRate ||
                    lastInputFormat!.channelCount != inFormat.channelCount ||
                    lastInputFormat!.commonFormat != inFormat.commonFormat ||
                    lastInputFormat!.isInterleaved != inFormat.isInterleaved {
                    converter = AVAudioConverter(from: inFormat, to: targetFormat)
                    if let converter, inFormat.channelCount > 1, targetFormat.channelCount == 1 {
                        // VPIO 多声道（如 9ch）取第 0 声道；其余声道峰值记录在 channelPeaks 供自检核对。
                        converter.channelMap = [0]
                    }
                    lastInputFormat = inFormat
                }

                // 若原生已经是 16kHz 单声道 Float32 非交错，直接透传
                if inFormat.sampleRate == targetFormat.sampleRate,
                   inFormat.channelCount == targetFormat.channelCount,
                   inFormat.commonFormat == targetFormat.commonFormat,
                   !inFormat.isInterleaved {
                    micContinuation.yield(TimedBuffer(buffer: inputBuffer, hostTime: sample.hostTime))
                    continue
                }

                guard let conv = converter else { continue }
                let ratio = targetFormat.sampleRate / inFormat.sampleRate
                let estimatedFrames = AVAudioFrameCount((Double(inputBuffer.frameLength) * ratio).rounded(.up)) + 32
                guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else {
                    continue
                }

                var provided = false
                var convertError: NSError?
                let status = conv.convert(to: outBuffer, error: &convertError) { _, outStatus in
                    if provided {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    provided = true
                    outStatus.pointee = .haveData
                    return inputBuffer
                }

                if status != .error, convertError == nil, outBuffer.frameLength > 0 {
                    micContinuation.yield(TimedBuffer(buffer: outBuffer, hostTime: sample.hostTime))
                }
            }
        }
    }

    private static func copyPCMBuffer(_ src: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: src.frameLength) else {
            return nil
        }
        copy.frameLength = src.frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: src.audioBufferList))
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        let count = min(srcList.count, dstList.count)
        for i in 0..<count {
            guard let srcData = srcList[i].mData, let dstData = dstList[i].mData else { continue }
            let bytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            memcpy(dstData, srcData, bytes)
            dstList[i].mDataByteSize = UInt32(bytes)
        }
        return copy
    }

    static func computePerChannelPeaks(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, buffer.format.commonFormat == .pcmFormatFloat32 else { return [] }

        if !buffer.format.isInterleaved, let channelData = buffer.floatChannelData {
            var peaks = [Float](repeating: 0, count: channels)
            for ch in 0..<channels {
                var p: Float = 0
                vDSP_maxmgv(channelData[ch], 1, &p, vDSP_Length(frames))
                peaks[ch] = min(max(p, 0), 1)
            }
            return peaks
        }

        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        guard let buf = abl.first, let ptr = buf.mData else { return [] }
        let floatPtr = ptr.assumingMemoryBound(to: Float.self)
        var peaks = [Float](repeating: 0, count: channels)
        for ch in 0..<channels {
            var p: Float = 0
            vDSP_maxmgv(floatPtr + ch, vDSP_Stride(channels), &p, vDSP_Length(frames))
            peaks[ch] = min(max(p, 0), 1)
        }
        return peaks
    }
}
