import Accelerate
import AVFoundation
import Foundation

/// 外放泄漏分析结果：包含两路 RMS / dBFS、相对泄漏电平（dB）、分窗人声/底噪指标及归一化互相关（NCC）峰值。
public struct CaptureLeakageMetrics: Sendable, Equatable {
    public var micSource: String
    public var meSamples: Int
    public var remoteSamples: Int
    public var meRMS: Double
    public var meDBFS: Double
    public var mePeakDBFS: Double
    public var remoteRMS: Double
    public var remoteDBFS: Double
    public var leakageRatioDB: Double?
    public var activeRemoteQuietMeDBFS: Double?
    public var activeRemoteMedianMeDBFS: Double?
    public var meSpeechPeakDBFS: Double?
    public var nccPeak: Double
    public var nccLagMs: Double

    public init(
        micSource: String,
        meSamples: Int,
        remoteSamples: Int,
        meRMS: Double,
        meDBFS: Double,
        mePeakDBFS: Double,
        remoteRMS: Double,
        remoteDBFS: Double,
        leakageRatioDB: Double?,
        activeRemoteQuietMeDBFS: Double?,
        activeRemoteMedianMeDBFS: Double?,
        meSpeechPeakDBFS: Double?,
        nccPeak: Double,
        nccLagMs: Double
    ) {
        self.micSource = micSource
        self.meSamples = meSamples
        self.remoteSamples = remoteSamples
        self.meRMS = meRMS
        self.meDBFS = meDBFS
        self.mePeakDBFS = mePeakDBFS
        self.remoteRMS = remoteRMS
        self.remoteDBFS = remoteDBFS
        self.leakageRatioDB = leakageRatioDB
        self.activeRemoteQuietMeDBFS = activeRemoteQuietMeDBFS
        self.activeRemoteMedianMeDBFS = activeRemoteMedianMeDBFS
        self.meSpeechPeakDBFS = meSpeechPeakDBFS
        self.nccPeak = nccPeak
        self.nccLagMs = nccLagMs
    }

    /// 转换为自检报告的检查项（`id = "mic_remote_leakage"`）。
    public func toCheckItem() -> CaptureCheckItem {
        var obj: [String: CaptureJSONValue] = [
            "mic_source": .string(micSource),
            "me_samples": .int(meSamples),
            "remote_samples": .int(remoteSamples),
            "me_rms": .double(meRMS),
            "me_dbfs": .double(meDBFS),
            "me_peak_dbfs": .double(mePeakDBFS),
            "remote_rms": .double(remoteRMS),
            "remote_dbfs": .double(remoteDBFS),
            "ncc_peak": .double(nccPeak),
            "ncc_lag_ms": .double(nccLagMs),
        ]
        if let v = leakageRatioDB { obj["leakage_ratio_db"] = .double(v) }
        if let v = activeRemoteQuietMeDBFS { obj["active_remote_quiet_me_dbfs"] = .double(v) }
        if let v = activeRemoteMedianMeDBFS { obj["active_remote_median_me_dbfs"] = .double(v) }
        if let v = meSpeechPeakDBFS { obj["me_speech_peak_dbfs"] = .double(v) }

        let ratioStr = leakageRatioDB.map { String(format: "%.1f dB", $0) } ?? "n/a"
        let quietStr = activeRemoteQuietMeDBFS.map { String(format: "%.1f dBFS", $0) } ?? "n/a"
        let peakStr = meSpeechPeakDBFS.map { String(format: "%.1f dBFS", $0) } ?? "n/a"
        let detail = String(
            format: "source=%@ me=%.1f dBFS remote=%.1f dBFS ratio=%@ quiet_me=%@ speech_peak=%@ ncc_peak=%.3f (lag=%.1f ms)",
            micSource, meDBFS, remoteDBFS, ratioStr, quietStr, peakStr, nccPeak, nccLagMs
        )

        return CaptureCheckItem(
            id: "mic_remote_leakage",
            status: .pass,
            value: .object(obj),
            threshold: .null,
            detail: detail
        )
    }
}

/// 外放泄漏分析器：输入 `me` / `remote` PCM（或 WAV 文件），
/// 计算 RMS、相对泄漏电平（dB）、分窗人声/底噪指标及与 `remote` 的归一化互相关（NCC）峰值。
public enum CaptureLeakageAnalyzer {
    /// 基于单声道 Float32 PCM 样本数组计算泄漏指标。
    public static func analyze(
        meSamples me: [Float],
        remoteSamples remote: [Float],
        sampleRate: Double = 16_000,
        micSource: String
    ) -> CaptureLeakageMetrics {
        let meRMS = rms(me)
        let remoteRMS = rms(remote)
        let meDBFS = toDBFS(meRMS)
        let remoteDBFS = toDBFS(remoteRMS)
        let mePeakDBFS = toDBFS(peakAbs(me))
        let leakageRatioDB: Double? = remoteRMS > 1e-7 ? 20.0 * log10(max(meRMS, 1e-9) / remoteRMS) : nil

        // 1 秒分窗统计（默认 16000 samples/window）
        let windowSize = max(1, Int(sampleRate.rounded()))
        let windowCount = min(me.count, remote.count) / windowSize
        var activeRemoteMeWindowDB: [Double] = []
        var allMeWindowDB: [Double] = []
        if windowCount > 0 {
            activeRemoteMeWindowDB.reserveCapacity(windowCount)
            allMeWindowDB.reserveCapacity(windowCount)
            for w in 0..<windowCount {
                let start = w * windowSize
                let end = start + windowSize
                let meWinDB = toDBFS(rmsSlice(me, start: start, end: end))
                let remWinDB = toDBFS(rmsSlice(remote, start: start, end: end))
                allMeWindowDB.append(meWinDB)
                if remWinDB > -45.0 {
                    activeRemoteMeWindowDB.append(meWinDB)
                }
            }
        }

        let sortedActive = activeRemoteMeWindowDB.sorted()
        let activeRemoteQuietMeDBFS = percentile(sortedActive, p: 0.25)
        let activeRemoteMedianMeDBFS = percentile(sortedActive, p: 0.50)
        let meSpeechPeakDBFS = percentile(allMeWindowDB.sorted(), p: 0.95)

        let (nccPeak, nccLagMs) = computeNormalizedCrossCorrelation(
            me: me,
            remote: remote,
            sampleRate: sampleRate > 0 ? sampleRate : 16_000,
            downsampleFactor: 4,
            maxLagMs: 500
        )

        return CaptureLeakageMetrics(
            micSource: micSource,
            meSamples: me.count,
            remoteSamples: remote.count,
            meRMS: meRMS,
            meDBFS: meDBFS,
            mePeakDBFS: mePeakDBFS,
            remoteRMS: remoteRMS,
            remoteDBFS: remoteDBFS,
            leakageRatioDB: leakageRatioDB,
            activeRemoteQuietMeDBFS: activeRemoteQuietMeDBFS,
            activeRemoteMedianMeDBFS: activeRemoteMedianMeDBFS,
            meSpeechPeakDBFS: meSpeechPeakDBFS,
            nccPeak: nccPeak,
            nccLagMs: nccLagMs
        )
    }

    /// 基于 `AVAudioPCMBuffer`（取第 0 声道 Float32）计算泄漏指标。
    public static func analyze(
        meBuffer: AVAudioPCMBuffer,
        remoteBuffer: AVAudioPCMBuffer,
        micSource: String
    ) -> CaptureLeakageMetrics {
        let me = extractMonoFloatSamples(from: meBuffer)
        let remote = extractMonoFloatSamples(from: remoteBuffer)
        let rate = meBuffer.format.sampleRate > 0 ? meBuffer.format.sampleRate : remoteBuffer.format.sampleRate
        return analyze(
            meSamples: me,
            remoteSamples: remote,
            sampleRate: rate > 0 ? rate : 16_000,
            micSource: micSource
        )
    }

    /// 读取 `me.wav` 与 `remote.wav`（16 kHz 单声道）并计算泄漏指标。
    public static func analyze(
        meWavURL: URL,
        remoteWavURL: URL,
        micSource: String
    ) -> CaptureLeakageMetrics {
        let (me, meRate) = loadMonoFloatSamples(url: meWavURL)
        let (remote, remRate) = loadMonoFloatSamples(url: remoteWavURL)
        let rate = meRate > 0 ? meRate : (remRate > 0 ? remRate : 16_000)
        return analyze(
            meSamples: me,
            remoteSamples: remote,
            sampleRate: rate,
            micSource: micSource
        )
    }

    // MARK: - Private Helpers

    private static func extractMonoFloatSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        guard frames > 0, buffer.format.commonFormat == .pcmFormatFloat32 else { return [] }
        if !buffer.format.isInterleaved, let data = buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: data, count: frames))
        }
        let channels = Int(buffer.format.channelCount)
        guard channels > 0 else { return [] }
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        guard let ptr = abl.first?.mData else { return [] }
        let floatPtr = ptr.assumingMemoryBound(to: Float.self)
        if channels == 1 {
            return Array(UnsafeBufferPointer(start: floatPtr, count: frames))
        }
        var mono = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            mono[i] = floatPtr[i * channels]
        }
        return mono
    }

    private static func loadMonoFloatSamples(url: URL) -> ([Float], Double) {
        guard let file = try? AVAudioFile(forReading: url) else { return ([], 0) }
        let frameCount = AVAudioFrameCount(file.length)
        let sampleRate = file.fileFormat.sampleRate
        guard frameCount > 0,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return ([], sampleRate)
        }
        do {
            try file.read(into: buffer)
        } catch {
            return ([], sampleRate)
        }
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return ([], sampleRate) }
        return (Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength))), sampleRate)
    }

    private static func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var meanSquare: Float = 0
        vDSP_measqv(samples, 1, &meanSquare, vDSP_Length(samples.count))
        return sqrt(Double(meanSquare))
    }

    private static func rmsSlice(_ samples: [Float], start: Int, end: Int) -> Double {
        let count = end - start
        guard count > 0 else { return 0 }
        var meanSquare: Float = 0
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            vDSP_measqv(base + start, 1, &meanSquare, vDSP_Length(count))
        }
        return sqrt(Double(meanSquare))
    }

    private static func peakAbs(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        return Double(peak)
    }

    private static func toDBFS(_ value: Double) -> Double {
        20.0 * log10(max(value, 1e-6))
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    /// 降采样后计算归一化互相关峰值，lag 定义为 `me[t + lag]` 与 `remote[t]` 对齐（正值表示 me 滞后于 remote）。
    private static func computeNormalizedCrossCorrelation(
        me: [Float],
        remote: [Float],
        sampleRate: Double,
        downsampleFactor: Int,
        maxLagMs: Double
    ) -> (peak: Double, lagMs: Double) {
        let meDS = downsampleMean(me, factor: downsampleFactor)
        let remDS = downsampleMean(remote, factor: downsampleFactor)
        let n = min(meDS.count, remDS.count)
        let dsRate = sampleRate / Double(downsampleFactor)
        let maxLag = Int((maxLagMs / 1000.0) * dsRate)
        guard n > maxLag * 2 + 16 else { return (0, 0) }

        var bestPeak = 0.0
        var bestLag = 0

        meDS.withUnsafeBufferPointer { mePtr in
            remDS.withUnsafeBufferPointer { remPtr in
                guard let mBase = mePtr.baseAddress, let rBase = remPtr.baseAddress else { return }
                for lag in (-maxLag)...maxLag {
                    let meOffset = lag >= 0 ? lag : 0
                    let remOffset = lag >= 0 ? 0 : -lag
                    let len = n - abs(lag)
                    guard len > 0 else { continue }

                    var dot: Float = 0
                    var meSq: Float = 0
                    var remSq: Float = 0
                    vDSP_dotpr(mBase + meOffset, 1, rBase + remOffset, 1, &dot, vDSP_Length(len))
                    vDSP_svesq(mBase + meOffset, 1, &meSq, vDSP_Length(len))
                    vDSP_svesq(rBase + remOffset, 1, &remSq, vDSP_Length(len))

                    let denom = sqrt(Double(meSq) * Double(remSq))
                    guard denom > 1e-9 else { continue }
                    let corr = abs(Double(dot)) / denom
                    if corr > bestPeak {
                        bestPeak = corr
                        bestLag = lag
                    }
                }
            }
        }

        let lagMs = Double(bestLag) / dsRate * 1000.0
        return (bestPeak, lagMs)
    }

    private static func downsampleMean(_ samples: [Float], factor: Int) -> [Float] {
        guard factor > 1, samples.count >= factor else { return samples }
        let outCount = samples.count / factor
        var out = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let base = i * factor
            var sum: Float = 0
            for j in 0..<factor {
                sum += samples[base + j]
            }
            out[i] = sum / Float(factor)
        }
        return out
    }
}
