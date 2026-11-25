import Accelerate
import Foundation

/// 能量 VAD（Voice Activity Detection）计算与切窗分析工具。
public struct AudioVAD: Sendable {
    /// 计算音频采样的均方根能量（RMS）。
    /// - Parameter samples: Float32 采样数组。
    /// - Returns: 能量均方根（RMS，范围 0.0 ... 1.0）。
    public static func calculateRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var rms: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            vDSP_rmsqv(baseAddress, 1, &rms, vDSP_Length(buffer.count))
        }
        return rms
    }

    /// 分析结果。
    public struct AnalysisResult: Sendable, Equatable {
        /// 该区间内是否检测到有效语音帧（RMS >= silenceThreshold）。
        public let hasSpeech: Bool
        /// 触发连续静音提前切窗的采样索引位置。若为 nil 表示未达到提前切窗条件。
        public let earlyCutSampleIndex: Int?
    }

    /// 对累积的音频采样进行帧级别能量扫描与静音分析。
    /// - Parameters:
    ///   - samples: 累积音频采样数组（16 kHz Float32 单声道）。
    ///   - frameSamples: 每帧采样数（如 30 ms 对应 480 采样）。
    ///   - silenceThreshold: 判定为静音的 RMS 阈值。
    ///   - silenceFramesThreshold: 连续静音达到多少帧触发提前切窗（如 0.6s 对应 20 帧）。
    /// - Returns: 分析结果。
    public static func analyze(
        samples: [Float],
        frameSamples: Int,
        silenceThreshold: Float,
        silenceFramesThreshold: Int
    ) -> AnalysisResult {
        guard frameSamples > 0, samples.count >= frameSamples else {
            return AnalysisResult(hasSpeech: false, earlyCutSampleIndex: nil)
        }

        let totalFrames = samples.count / frameSamples
        var hasSpeech = false
        var consecutiveSilence = 0

        for frameIndex in 0..<totalFrames {
            let start = frameIndex * frameSamples
            let end = start + frameSamples
            let frameSlice = Array(samples[start..<end])
            let rms = calculateRMS(frameSlice)

            if rms >= silenceThreshold {
                hasSpeech = true
                consecutiveSilence = 0
            } else {
                if hasSpeech {
                    consecutiveSilence += 1
                    if consecutiveSilence >= silenceFramesThreshold {
                        // 出现有效语音后紧接着达到了连续静音阈值：在此帧末尾提前切窗
                        return AnalysisResult(hasSpeech: true, earlyCutSampleIndex: end)
                    }
                }
            }
        }

        return AnalysisResult(hasSpeech: hasSpeech, earlyCutSampleIndex: nil)
    }

    /// 快速检测整个采样数组是否全为静音（整窗无任何有效语音）。
    /// - Parameters:
    ///   - samples: 音频采样数组。
    ///   - frameSamples: 帧采样数。
    ///   - silenceThreshold: 静音 RMS 阈值。
    /// - Returns: 若没有任何一帧 RMS >= silenceThreshold 则返回 true。
    public static func isEntirelySilent(
        samples: [Float],
        frameSamples: Int,
        silenceThreshold: Float
    ) -> Bool {
        guard frameSamples > 0, !samples.isEmpty else { return true }
        let totalFrames = max(1, samples.count / frameSamples)
        for frameIndex in 0..<totalFrames {
            let start = frameIndex * frameSamples
            let end = min(samples.count, start + frameSamples)
            let frameSlice = Array(samples[start..<end])
            let rms = calculateRMS(frameSlice)
            if rms >= silenceThreshold {
                return false
            }
        }
        return true
    }
}
