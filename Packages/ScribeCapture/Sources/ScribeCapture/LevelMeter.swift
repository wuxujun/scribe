import AVFoundation
import Accelerate
import os

/// 电平计算工具。
enum LevelMath {
    /// 返回 buffer 所有声道、所有帧的平方和与样本数，用于窗口 RMS 累加。
    /// 支持 Float32 / Int16 / Int32（整数按满幅归一化），交错与非交错均可。
    static func sumOfSquares(_ buffer: AVAudioPCMBuffer) -> (sum: Double, count: Int) {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return (0, 0) }
        let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        var total: Double = 0
        var count = 0
        for audioBuffer in abl {
            guard let data = audioBuffer.mData else { continue }
            switch buffer.format.commonFormat {
            case .pcmFormatFloat32:
                let n = Int(audioBuffer.mDataByteSize) / MemoryLayout<Float>.size
                var s: Float = 0
                vDSP_svesq(data.assumingMemoryBound(to: Float.self), 1, &s, vDSP_Length(n))
                total += Double(s); count += n
            case .pcmFormatInt16:
                let n = Int(audioBuffer.mDataByteSize) / MemoryLayout<Int16>.size
                let p = data.assumingMemoryBound(to: Int16.self)
                var s: Double = 0
                for i in 0..<n { let v = Double(p[i]) / 32768; s += v * v }
                total += s; count += n
            case .pcmFormatInt32:
                let n = Int(audioBuffer.mDataByteSize) / MemoryLayout<Int32>.size
                let p = data.assumingMemoryBound(to: Int32.self)
                var s: Double = 0
                for i in 0..<n { let v = Double(p[i]) / 2_147_483_648; s += v * v }
                total += s; count += n
            case .pcmFormatFloat64:
                let n = Int(audioBuffer.mDataByteSize) / MemoryLayout<Double>.size
                var s: Double = 0
                vDSP_svesqD(data.assumingMemoryBound(to: Double.self), 1, &s, vDSP_Length(n))
                total += s; count += n
            default:
                continue
            }
        }
        return (total, count)
    }

    /// buffer 的 RMS，线性 0...1（超出满幅的样本被截断到 1）。
    static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        let (sum, count) = sumOfSquares(buffer)
        return rms(sum: sum, count: count)
    }

    /// 由平方和与样本数得到 RMS，截断到 0...1。
    static func rms(sum: Double, count: Int) -> Float {
        guard count > 0 else { return 0 }
        return Float(min(max((sum / Double(count)).squareRoot(), 0), 1))
    }
}

/// 两路窗口 RMS 累加器：处理 Task 调用 `add`，电平 Task 定时调用 `drain`。
///
/// 线程约束：内部用 `OSAllocatedUnfairLock` 保护，临界区只有几次加法；
/// 不在 SCStream 回调队列中调用。
final class LevelMeter: @unchecked Sendable {
    enum Source { case remote, mic }

    private struct Window {
        var remoteSum: Double = 0, remoteCount = 0
        var micSum: Double = 0, micCount = 0
    }

    private let window = OSAllocatedUnfairLock(initialState: Window())

    /// 累加一个 buffer 的能量（平方和在锁外计算）。
    func add(_ buffer: AVAudioPCMBuffer, source: Source) {
        let (sum, count) = LevelMath.sumOfSquares(buffer)
        guard count > 0 else { return }
        window.withLock { w in
            switch source {
            case .remote: w.remoteSum += sum; w.remoteCount += count
            case .mic: w.micSum += sum; w.micCount += count
            }
        }
    }

    /// 取出当前窗口的两路 RMS 并清零；窗口内无数据的一路为 0。
    func drain() -> (remote: Float, mic: Float) {
        let w = window.withLock { w -> Window in
            let snapshot = w
            w = Window()
            return snapshot
        }
        return (LevelMath.rms(sum: w.remoteSum, count: w.remoteCount),
                LevelMath.rms(sum: w.micSum, count: w.micCount))
    }
}
