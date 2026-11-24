import AVFoundation
import CoreMedia
import XCTest
import ScribeCore
import ScribeCoreTesting
@testable import ScribeCapture

/// 用合成 buffer 测试格式转换与 RMS，不依赖任何系统权限。
final class ConversionTests: XCTestCase {

    // MARK: 合成数据

    /// 生成正弦波 PCM buffer（所有声道同一波形）。
    static func sine(format: AVAudioFormat, frames: AVAudioFrameCount, frequency: Double = 440,
                     amplitude: Double = 0.5) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let channels = Int(format.channelCount)
        let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for i in 0..<Int(frames) {
            let v = amplitude * sin(2 * .pi * frequency * Double(i) / format.sampleRate)
            for ch in 0..<channels {
                switch format.commonFormat {
                case .pcmFormatFloat32:
                    if format.isInterleaved {
                        abl[0].mData!.assumingMemoryBound(to: Float.self)[i * channels + ch] = Float(v)
                    } else {
                        abl[ch].mData!.assumingMemoryBound(to: Float.self)[i] = Float(v)
                    }
                case .pcmFormatInt16:
                    let s = Int16(clamping: Int((v * 32767).rounded()))
                    if format.isInterleaved {
                        abl[0].mData!.assumingMemoryBound(to: Int16.self)[i * channels + ch] = s
                    } else {
                        abl[ch].mData!.assumingMemoryBound(to: Int16.self)[i] = s
                    }
                default:
                    XCTFail("unsupported test format")
                }
            }
        }
        return buffer
    }

    /// 把 PCM buffer 包装成音频 CMSampleBuffer（模拟 SCStream 输出）。
    static func sampleBuffer(from pcm: AVAudioPCMBuffer, pts: CMTime) throws -> CMSampleBuffer {
        var sampleBuffer: CMSampleBuffer?
        var status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: pcm.format.formatDescription,
            sampleCount: CMItemCount(pcm.frameLength), presentationTimeStamp: pts,
            packetDescriptions: nil, sampleBufferOut: &sampleBuffer)
        XCTAssertEqual(status, noErr)
        let sb = try XCTUnwrap(sampleBuffer)
        status = CMSampleBufferSetDataBufferFromAudioBufferList(
            sb, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: pcm.audioBufferList)
        XCTAssertEqual(status, noErr)
        return sb
    }

    static func floats(_ buffer: AVAudioPCMBuffer, channel: Int = 0) -> [Float] {
        Array(UnsafeBufferPointer(start: buffer.floatChannelData![channel], count: Int(buffer.frameLength)))
    }

    // MARK: CMSampleBuffer → AVAudioPCMBuffer

    func testFloat32MonoRoundTripPreservesSamplesAndFormat() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let source = Self.sine(format: format, frames: 1600)
        let sb = try Self.sampleBuffer(from: source, pts: CMClockMakeHostTimeFromSystemUnits(1_000_000))

        let pcm = try SampleBufferConversion.pcmBuffer(from: sb)

        XCTAssertEqual(pcm.frameLength, 1600)
        XCTAssertEqual(pcm.format.sampleRate, 16_000)
        XCTAssertEqual(pcm.format.channelCount, 1)
        XCTAssertEqual(pcm.format.commonFormat, .pcmFormatFloat32)
        XCTAssertEqual(Self.floats(pcm), Self.floats(source))
    }

    func testInt16InterleavedStereoIsCopied() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true)!
        let source = Self.sine(format: format, frames: 480)
        let sb = try Self.sampleBuffer(from: source, pts: .zero)

        let pcm = try SampleBufferConversion.pcmBuffer(from: sb)

        XCTAssertEqual(pcm.frameLength, 480)
        XCTAssertEqual(pcm.format.commonFormat, .pcmFormatInt16)
        XCTAssertTrue(pcm.format.isInterleaved)
        XCTAssertEqual(pcm.format.channelCount, 2)
        let a = UnsafeBufferPointer(start: pcm.int16ChannelData![0], count: 960)
        let b = UnsafeBufferPointer(start: source.int16ChannelData![0], count: 960)
        XCTAssertEqual(Array(a), Array(b))
    }

    func testNonAudioSampleBufferThrows() throws {
        // 无数据的视频格式 sample buffer
        var videoFormat: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCVPixelFormatType_32BGRA,
                                       width: 2, height: 2, extensions: nil, formatDescriptionOut: &videoFormat)
        var sb: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil,
                             refcon: nil, formatDescription: videoFormat, sampleCount: 0,
                             sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 0,
                             sampleSizeArray: nil, sampleBufferOut: &sb)
        let buffer = try XCTUnwrap(sb)
        XCTAssertThrowsError(try SampleBufferConversion.pcmBuffer(from: buffer)) { error in
            guard case ScribeError.underlying = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testHostTimeUsesMachTicks() throws {
        let ticks: UInt64 = 123_456_789_012
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let sb = try Self.sampleBuffer(from: Self.sine(format: format, frames: 160),
                                       pts: CMClockMakeHostTimeFromSystemUnits(ticks))
        let host = SampleBufferConversion.hostTime(of: sb)
        XCTAssertLessThanOrEqual(host > ticks ? host - ticks : ticks - host, 1)
    }

    // MARK: 格式统一

    func testNormalizerPassesThroughTargetFormat() throws {
        let normalizer = AudioFormatNormalizer()
        let input = Self.sine(format: normalizer.targetFormat, frames: 320)
        let output = try XCTUnwrap(try normalizer.normalize(input, hostTime: 42))
        XCTAssertTrue(output.buffer === input)
        XCTAssertEqual(output.hostTime, 42)
        XCTAssertNil(try normalizer.flush())
    }

    func testNormalizerResamples48kStereoInt16To16kMonoFloat() throws {
        let normalizer = AudioFormatNormalizer()
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true)!
        let origin: UInt64 = 1_000_000_000
        var outputs: [TimedBuffer] = []
        // 10 个连续的 100 ms buffer，hostTime 按 48 kHz 帧位置递增
        let whole = Self.sine(format: format, frames: 48_000)
        for chunk in 0..<10 {
            let part = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
            part.frameLength = 4800
            memcpy(part.int16ChannelData![0], whole.int16ChannelData![0] + chunk * 4800 * 2, 4800 * 2 * 2)
            let sb = try Self.sampleBuffer(from: part, pts: .zero)
            let pcm = try SampleBufferConversion.pcmBuffer(from: sb)
            let host = HostClock.offset(origin, bySeconds: Double(chunk) * 0.1)
            if let out = try normalizer.normalize(pcm, hostTime: host) { outputs.append(out) }
        }
        if let tail = try normalizer.flush() { outputs.append(tail) }

        XCTAssertFalse(outputs.isEmpty)
        var position = 0
        for out in outputs {
            XCTAssertEqual(out.buffer.format.sampleRate, 16_000)
            XCTAssertEqual(out.buffer.format.channelCount, 1)
            XCTAssertEqual(out.buffer.format.commonFormat, .pcmFormatFloat32)
            XCTAssertFalse(out.buffer.format.isInterleaved)
            // 每个输出 buffer 的 hostTime 应对应其在连续输出中的帧位置（容差 1 ms）
            let expected = HostClock.offset(origin, bySeconds: Double(position) / 16_000)
            let diff = out.hostTime > expected ? out.hostTime - expected : expected - out.hostTime
            XCTAssertLessThan(Double(diff) / HostClock.ticksPerSecond, 0.001)
            position += Int(out.buffer.frameLength)
        }
        // 冲刷后：1 秒 48 kHz 输入 → 约 16000 帧
        XCTAssertEqual(Double(position), 16_000, accuracy: 4)
        // 振幅 0.5 的正弦，两声道相同；混音后 RMS 应在合理范围（取决于混音增益）
        let rms = LevelMath.rms(outputs[outputs.count / 2].buffer)
        XCTAssertGreaterThan(rms, 0.2)
        XCTAssertLessThan(rms, 0.75)
    }

    /// 脉冲在 48 kHz 第 24000 帧（0.5 s）：重采样后应出现在 16 kHz 第 8000 帧，
    /// 且该帧所在输出 buffer 的 hostTime + 帧内偏移 ≈ origin + 0.5 s。
    func testResampledImpulseKeepsHostTimeAlignment() throws {
        let normalizer = AudioFormatNormalizer()
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let origin: UInt64 = 5_000_000_000
        var outputs: [TimedBuffer] = []
        for chunk in 0..<10 {
            let part = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
            part.frameLength = 4800
            for ch in 0..<2 { for i in 0..<4800 { part.floatChannelData![ch][i] = (chunk * 4800 + i == 24_000) ? 1 : 0 } }
            let host = HostClock.offset(origin, bySeconds: Double(chunk) * 0.1)
            if let out = try normalizer.normalize(part, hostTime: host) { outputs.append(out) }
        }
        if let tail = try normalizer.flush() { outputs.append(tail) }

        var best: (value: Float, host: UInt64, index: Int) = (0, 0, 0)
        var position = 0
        for out in outputs {
            let samples = out.buffer.floatChannelData![0]
            for i in 0..<Int(out.buffer.frameLength) where abs(samples[i]) > best.value {
                best = (abs(samples[i]), HostClock.offset(out.hostTime, bySeconds: Double(i) / 16_000), position + i)
            }
            position += Int(out.buffer.frameLength)
        }
        XCTAssertEqual(best.index, 8000, accuracy: 1)
        let seconds = Double(best.host - origin) / HostClock.ticksPerSecond
        XCTAssertEqual(seconds, 0.5, accuracy: 0.0005)
    }

    func testHostClockOffset() {
        XCTAssertEqual(HostClock.offset(1000, bySeconds: 0), 1000)
        XCTAssertEqual(HostClock.offset(10, bySeconds: -1), 0)
        let oneSecond = HostClock.offset(0, bySeconds: 1)
        XCTAssertEqual(AVAudioTime.seconds(forHostTime: oneSecond), 1, accuracy: 1e-6)
    }

    // MARK: RMS

    func testRMSOfKnownSignals() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let silence = TimedBuffer.silence(frames: 1600, hostTime: 0).buffer
        XCTAssertEqual(LevelMath.rms(silence), 0)

        let constant = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 100)!
        constant.frameLength = 100
        for i in 0..<100 { constant.floatChannelData![0][i] = i.isMultiple(of: 2) ? 0.5 : -0.5 }
        XCTAssertEqual(LevelMath.rms(constant), 0.5, accuracy: 1e-6)

        let sine = Self.sine(format: format, frames: 16_000, frequency: 100, amplitude: 1)
        XCTAssertEqual(LevelMath.rms(sine), Float(1 / 2.0.squareRoot()), accuracy: 1e-3)
    }

    func testRMSClampsToOne() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let loud = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 10)!
        loud.frameLength = 10
        for i in 0..<10 { loud.floatChannelData![0][i] = 3 }
        XCTAssertEqual(LevelMath.rms(loud), 1)
    }

    func testRMSOfInt16Stereo() {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true)!
        let sine = Self.sine(format: format, frames: 48_000, frequency: 100, amplitude: 0.5)
        XCTAssertEqual(LevelMath.rms(sine), Float(0.5 / 2.0.squareRoot()), accuracy: 2e-3)
    }

    func testRMSOfEmptyBufferIsZero() {
        let buffer = TimedBuffer.silence(frames: 10, hostTime: 0).buffer
        buffer.frameLength = 0
        XCTAssertEqual(LevelMath.rms(buffer), 0)
    }

    func testLevelMeterWindowsAndResets() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        func filled(_ value: Float) -> AVAudioPCMBuffer {
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 100)!
            b.frameLength = 100
            for i in 0..<100 { b.floatChannelData![0][i] = value }
            return b
        }
        let meter = LevelMeter()
        meter.add(filled(0.3), source: .remote)
        meter.add(filled(0.4), source: .remote)  // 窗口 RMS = sqrt((0.09+0.16)/2)
        meter.add(filled(0.2), source: .mic)

        let first = meter.drain()
        XCTAssertEqual(first.remote, Float((0.125).squareRoot()), accuracy: 1e-5)
        XCTAssertEqual(first.mic, 0.2, accuracy: 1e-6)

        let second = meter.drain()
        XCTAssertEqual(second.remote, 0)
        XCTAssertEqual(second.mic, 0)
    }
}
