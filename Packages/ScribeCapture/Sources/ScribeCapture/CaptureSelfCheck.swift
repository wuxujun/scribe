import AVFoundation
import Foundation
import ScribeCore

/// S-1 采集自检与设备热插拔诊断组件。
///
/// 提供：
/// - 16 kHz 单声道 PCM16 WAV 原样写出（`CaptureWavWriter`）
/// - 相邻 buffer 抖动（`hostTime 差 − 帧时长`）与超过阈值间隙的统计（`CaptureTimingAnalyzer`），同时覆盖原始回调抖动与输出时间戳抖动
/// - 统一约定 JSON 自检报告模型与检查项构造（`CaptureSelfCheckReport` / `CaptureSelfCheckEvaluator`）
/// - 设备热插拔恢复耗时统计（`DeviceRecoveryTracker`）
public enum CaptureSelfCheck {
    /// 报告 schema 版本。
    public static let reportVersion: Int = 1
    /// 工具标识。
    public static let toolName: String = "CaptureDemo"
    /// 默认间隙判定阈值（毫秒）。
    public static let defaultGapThresholdMs: Double = 200.0
    /// 默认 WAV 时长偏差容忍阈值（秒）。
    public static let defaultDurationToleranceSec: Double = 0.5
    /// `--expect-mic` / `--expect-remote` 时，电平非零样本比例最低阈值（默认 0.05）。
    public static let defaultMinLevelNonZeroRatio: Double = 0.05
    /// `--expect-mic` / `--expect-remote` 时，电平峰值 RMS 最低阈值（默认 0.001）。
    public static let defaultMinLevelMaxRMS: Double = 0.001
}

// MARK: - JSON Report Schema (统一约定)

/// 单项自检结果状态。
public enum CaptureCheckStatus: String, Codable, Sendable, Equatable {
    case pass
    case fail
    case skip
}

/// 单个自检项的 JSON 值载体，支持标量、对象与数组。
public enum CaptureJSONValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case object([String: CaptureJSONValue])
    case array([CaptureJSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let obj = try? container.decode([String: CaptureJSONValue].self) {
            self = .object(obj)
        } else if let arr = try? container.decode([CaptureJSONValue].self) {
            self = .array(arr)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s):
            try container.encode(s)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode((d * 1000).rounded() / 1000)
        case .bool(let b):
            try container.encode(b)
        case .object(let obj):
            try container.encode(obj)
        case .array(let arr):
            try container.encode(arr)
        case .null:
            try container.encodeNil()
        }
    }
}

/// 单项检查结果，遵循第八批任务顶部统一约定：
/// `{"id": "...", "status": "pass|fail|skip", "value": ..., "threshold": ..., "detail": "..."}`
public struct CaptureCheckItem: Codable, Sendable, Equatable {
    public var id: String
    public var status: CaptureCheckStatus
    public var value: CaptureJSONValue
    public var threshold: CaptureJSONValue
    public var detail: String

    public init(id: String,
                status: CaptureCheckStatus,
                value: CaptureJSONValue,
                threshold: CaptureJSONValue = .null,
                detail: String) {
        self.id = id
        self.status = status
        self.value = value
        self.threshold = threshold
        self.detail = detail
    }
}

/// 顶层自检报告，遵循第八批任务顶部统一约定：
/// `{"tool": "...", "version": 1, "startedAt": "...", "durationSec": ..., "checks": [...]}`
public struct CaptureSelfCheckReport: Codable, Sendable, Equatable {
    public var tool: String
    public var version: Int
    public var startedAt: String
    public var durationSec: Double
    public var checks: [CaptureCheckItem]

    public init(tool: String = CaptureSelfCheck.toolName,
                version: Int = CaptureSelfCheck.reportVersion,
                startedAt: String,
                durationSec: Double,
                checks: [CaptureCheckItem]) {
        self.tool = tool
        self.version = version
        self.startedAt = startedAt
        self.durationSec = (durationSec * 1000).rounded() / 1000
        self.checks = checks
    }

    /// 是否存在任一 `fail` 检查项（决定退出码是否为 1）。
    public var hasFailures: Bool {
        checks.contains { $0.status == .fail }
    }

    /// 序列化为格式化 UTF-8 JSON 数据。
    public func encodePrettyJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

// MARK: - Timing & Jitter Statistics

/// 单个音频 buffer 的时间戳与帧数摘要（可用合成 hostTime / callbackWallClock 直接构造以便单元测试）。
public struct BufferTimingSample: Sendable, Equatable {
    /// 第一帧的主机时间（PTS，mach ticks）。
    public var hostTime: UInt64
    /// 帧数（FrameLength）。
    public var frameCount: Int
    /// 采样率（Hz）。
    public var sampleRate: Double
    /// 回调被系统调度器实际唤醒时的墙钟时刻（`mach_absolute_time()`，mach ticks）。
    /// 对公开输出流样本或未提供墙钟时刻的合成样本可为 `nil`（统计调度延迟时若为 `nil` 则回退为 `hostTime`）。
    public var callbackWallClock: UInt64?

    public init(
        hostTime: UInt64,
        frameCount: Int,
        sampleRate: Double,
        callbackWallClock: UInt64? = nil
    ) {
        self.hostTime = hostTime
        self.frameCount = frameCount
        self.sampleRate = sampleRate
        self.callbackWallClock = callbackWallClock
    }

    /// 该 buffer 的音频帧时长（秒）。
    public var frameDurationSeconds: Double {
        guard sampleRate > 0, frameCount > 0 else { return 0 }
        return Double(frameCount) / sampleRate
    }
}

/// 原始回调调度延迟（`callbackWallClock − PTS`）及其相邻差分布统计结果。
///
/// 同时统计：
/// 1. `callbackWallClock − PTS` 的相邻差的绝对值分布（`p50Ms / p95Ms / maxMs`）及有符号范围（`minSignedMs / maxSignedMs`）；
/// 2. `callbackWallClock − PTS` 该值本身（非差值，即「回调晚于 PTS 多久」）的 `delayP50Ms / delayP95Ms / delayMaxMs / delayMinMs`。
public struct CallbackSchedulingDelayStats: Sendable, Equatable {
    /// 参与统计的回调样本数。
    public var sampleCount: Int
    /// 参与相邻差统计的间隔数（`max(0, sampleCount - 1)`）。
    public var pairCount: Int
    /// `callbackWallClock − PTS` 相邻差绝对值 `|Δdelay|` 的 p50（ms）。
    public var p50Ms: Double
    /// `callbackWallClock − PTS` 相邻差绝对值 `|Δdelay|` 的 p95（ms）。
    public var p95Ms: Double
    /// `callbackWallClock − PTS` 相邻差绝对值 `|Δdelay|` 的 max（ms）。
    public var maxMs: Double
    /// `callbackWallClock − PTS` 相邻差的有符号最小值（ms）。
    public var minSignedMs: Double
    /// `callbackWallClock − PTS` 相邻差的有符号最大值（ms）。
    public var maxSignedMs: Double
    /// `callbackWallClock − PTS` 该值本身（非差值）的 p50（ms）。
    public var delayP50Ms: Double
    /// `callbackWallClock − PTS` 该值本身（非差值）的 p95（ms）。
    public var delayP95Ms: Double
    /// `callbackWallClock − PTS` 该值本身（非差值）的 max（ms）。
    public var delayMaxMs: Double
    /// `callbackWallClock − PTS` 该值本身（非差值）的 min（ms）。
    public var delayMinMs: Double

    public init(
        sampleCount: Int = 0,
        pairCount: Int = 0,
        p50Ms: Double = 0,
        p95Ms: Double = 0,
        maxMs: Double = 0,
        minSignedMs: Double = 0,
        maxSignedMs: Double = 0,
        delayP50Ms: Double = 0,
        delayP95Ms: Double = 0,
        delayMaxMs: Double = 0,
        delayMinMs: Double = 0
    ) {
        self.sampleCount = sampleCount
        self.pairCount = pairCount
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.maxMs = maxMs
        self.minSignedMs = minSignedMs
        self.maxSignedMs = maxSignedMs
        self.delayP50Ms = delayP50Ms
        self.delayP95Ms = delayP95Ms
        self.delayMaxMs = delayMaxMs
        self.delayMinMs = delayMinMs
    }
}

/// 相邻 buffer 抖动与间隙统计结果。
///
/// 定义：对于相邻两个 buffer `(i-1, i)`：
/// - `hostTimeDeltaSec = signedSeconds(hostTime[i] - hostTime[i-1])`
/// - `prevFrameDurationSec = frameCount[i-1] / sampleRate[i-1]`
/// - `deltaMs = (hostTimeDeltaSec - prevFrameDurationSec) * 1000`
/// - `jitterMs = abs(deltaMs)`（偏离理想连续帧间隔的绝对抖动幅度，同时记录有符号最大值）
/// - 当 `deltaMs > gapThresholdMs`（默认 200 ms）时计入一次间隙（gap）。
public struct TimingStats: Sendable, Equatable {
    /// 参与统计的相邻间隔数量（`max(0, bufferCount - 1)`）。
    public var pairCount: Int
    /// 相邻 buffer `|hostTime 差 − 帧时长|` 的 p50（ms）。
    public var p50Ms: Double
    /// 相邻 buffer `|hostTime 差 − 帧时长|` 的 p95（ms）。
    public var p95Ms: Double
    /// 相邻 buffer `|hostTime 差 − 帧时长|` 的 max（ms）。
    public var maxMs: Double
    /// 相邻 buffer `hostTime 差 − 帧时长` 的有符号最小值（ms）。
    public var minSignedMs: Double
    /// 相邻 buffer `hostTime 差 − 帧时长` 的有符号最大值（ms）。
    public var maxSignedMs: Double
    /// 超过阈值（默认 200 ms）的正向间隙次数。
    public var gapCount: Int
    /// 最大正向间隙（ms）；无正向间隙时为 0。
    public var maxGapMs: Double

    public init(pairCount: Int = 0,
                p50Ms: Double = 0,
                p95Ms: Double = 0,
                maxMs: Double = 0,
                minSignedMs: Double = 0,
                maxSignedMs: Double = 0,
                gapCount: Int = 0,
                maxGapMs: Double = 0) {
        self.pairCount = pairCount
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.maxMs = maxMs
        self.minSignedMs = minSignedMs
        self.maxSignedMs = maxSignedMs
        self.gapCount = gapCount
        self.maxGapMs = maxGapMs
    }
}

/// 时间轴抖动与间隙计算器。
public enum CaptureTimingAnalyzer {

    /// 将两个 mach hostTime 之差转换为有符号秒数。
    public static func signedSecondsBetween(from start: UInt64, to end: UInt64) -> Double {
        if end >= start {
            return Double(end - start) / HostClock.ticksPerSecond
        } else {
            return -Double(start - end) / HostClock.ticksPerSecond
        }
    }

    /// 根据秒数偏移合成下一个 mach hostTime（供单元测试构造合成序列）。
    public static func offsetHostTime(_ base: UInt64, bySeconds seconds: Double) -> UInt64 {
        HostClock.offset(base, bySeconds: seconds)
    }

    /// 分析一组按到达顺序排列的 buffer 时间戳样本，计算抖动（p50 / p95 / max）与超过阈值的间隙。
    /// - Parameters:
    ///   - samples: buffer 时间样本序列。
    ///   - gapThresholdMs: 判定为间隙的阈值（毫秒），默认 200 ms。
    /// - Returns: 抖动与间隙统计。
    public static func analyze(
        _ samples: [BufferTimingSample],
        gapThresholdMs: Double = CaptureSelfCheck.defaultGapThresholdMs
    ) -> TimingStats {
        guard samples.count >= 2 else {
            return TimingStats()
        }

        var signedDeltasMs: [Double] = []
        signedDeltasMs.reserveCapacity(samples.count - 1)
        var absJittersMs: [Double] = []
        absJittersMs.reserveCapacity(samples.count - 1)

        var gapCount = 0
        var maxGapMs = 0.0

        for i in 1..<samples.count {
            let prev = samples[i - 1]
            let curr = samples[i]
            let hostDeltaSec = signedSecondsBetween(from: prev.hostTime, to: curr.hostTime)
            let expectedSec = prev.frameDurationSeconds
            let deltaMs = (hostDeltaSec - expectedSec) * 1000.0
            let absMs = abs(deltaMs)

            signedDeltasMs.append(deltaMs)
            absJittersMs.append(absMs)

            if deltaMs > gapThresholdMs {
                gapCount += 1
            }
            if deltaMs > maxGapMs {
                maxGapMs = deltaMs
            }
        }

        let sortedAbs = absJittersMs.sorted()
        let p50 = percentile(sortedAbs, p: 0.50)
        let p95 = percentile(sortedAbs, p: 0.95)
        let maxAbs = sortedAbs.last ?? 0.0
        let minSigned = signedDeltasMs.min() ?? 0.0
        let maxSigned = signedDeltasMs.max() ?? 0.0

        return TimingStats(
            pairCount: samples.count - 1,
            p50Ms: p50,
            p95Ms: p95,
            maxMs: maxAbs,
            minSignedMs: minSigned,
            maxSignedMs: maxSigned,
            gapCount: gapCount,
            maxGapMs: maxGapMs
        )
    }

    /// 分析一组原始回调样本的调度延迟（`callbackWallClock − PTS`），同时统计：
    /// 1. `callbackWallClock − PTS` 相邻差的绝对值分布（`p50Ms / p95Ms / maxMs`）及有符号范围；
    /// 2. `callbackWallClock − PTS` 该值本身（非差值，即「回调晚于 PTS 多久」）的 `delayP50Ms / delayP95Ms / delayMaxMs / delayMinMs`。
    public static func analyzeSchedulingDelay(
        _ samples: [BufferTimingSample]
    ) -> CallbackSchedulingDelayStats {
        guard !samples.isEmpty else {
            return CallbackSchedulingDelayStats()
        }

        var delaysMs: [Double] = []
        delaysMs.reserveCapacity(samples.count)
        for sample in samples {
            let wallClock = sample.callbackWallClock ?? sample.hostTime
            let delayMs = signedSecondsBetween(from: sample.hostTime, to: wallClock) * 1000.0
            delaysMs.append(delayMs)
        }

        let sortedDelays = delaysMs.sorted()
        let delayP50 = percentile(sortedDelays, p: 0.50)
        let delayP95 = percentile(sortedDelays, p: 0.95)
        let delayMax = sortedDelays.last ?? 0.0
        let delayMin = sortedDelays.first ?? 0.0

        guard samples.count >= 2 else {
            return CallbackSchedulingDelayStats(
                sampleCount: samples.count,
                pairCount: 0,
                delayP50Ms: delayP50,
                delayP95Ms: delayP95,
                delayMaxMs: delayMax,
                delayMinMs: delayMin
            )
        }

        var signedDeltasMs: [Double] = []
        signedDeltasMs.reserveCapacity(samples.count - 1)
        var absDeltasMs: [Double] = []
        absDeltasMs.reserveCapacity(samples.count - 1)

        for i in 1..<delaysMs.count {
            let deltaMs = delaysMs[i] - delaysMs[i - 1]
            signedDeltasMs.append(deltaMs)
            absDeltasMs.append(abs(deltaMs))
        }

        let sortedAbsDeltas = absDeltasMs.sorted()
        let p50 = percentile(sortedAbsDeltas, p: 0.50)
        let p95 = percentile(sortedAbsDeltas, p: 0.95)
        let maxAbs = sortedAbsDeltas.last ?? 0.0
        let minSigned = signedDeltasMs.min() ?? 0.0
        let maxSigned = signedDeltasMs.max() ?? 0.0

        return CallbackSchedulingDelayStats(
            sampleCount: samples.count,
            pairCount: samples.count - 1,
            p50Ms: p50,
            p95Ms: p95,
            maxMs: maxAbs,
            minSignedMs: minSigned,
            maxSignedMs: maxSigned,
            delayP50Ms: delayP50,
            delayP95Ms: delayP95,
            delayMaxMs: delayMax,
            delayMinMs: delayMin
        )
    }

    /// 计算已排序非空数组的分位数（线性插值）。
    public static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        if sorted.count == 1 { return sorted[0] }
        let clamped = min(max(p, 0.0), 1.0)
        let pos = clamped * Double(sorted.count - 1)
        let lower = Int(pos.rounded(.down))
        let upper = Int(pos.rounded(.up))
        if lower == upper { return sorted[lower] }
        let weight = pos - Double(lower)
        return sorted[lower] * (1.0 - weight) + sorted[upper] * weight
    }
}

// MARK: - Stream, Level & Event Metrics

/// 单路音频流在自检期间的汇总指标。
public struct StreamMetrics: Sendable, Equatable {
    /// 收到的输出 buffer 总数。
    public var bufferCount: Int
    /// 收到的输出总帧数。
    public var totalFrames: Int64
    /// 采集输出采样率（Hz，如 16000）。
    public var sampleRate: Double
    /// 转换前原生采样率或格式描述（如 `"48000 Hz, 1 ch, Float32, interleaved"`）。
    public var nativeFormat: String?
    /// SCStream / 麦克风回调收到的原始 `CMSampleBuffer` 呈现时间样本（转换与重采样前，用于 `timing.*.callbackJitter`）。
    public var callbackTimingSamples: [BufferTimingSample]
    /// 采集公开流输出 `TimedBuffer.hostTime` 样本（重采样后，用于 `timing.*.outputJitter`，同时提供 `timingSamples` 兼容别名）。
    public var timingSamples: [BufferTimingSample]
    /// 写出 WAV 文件的帧数与时长（秒）。
    public var wavDurationSec: Double

    /// 输出时间戳样本（与 `timingSamples` 等价）。
    public var outputTimingSamples: [BufferTimingSample] {
        get { timingSamples }
        set { timingSamples = newValue }
    }

    public init(bufferCount: Int = 0,
                totalFrames: Int64 = 0,
                sampleRate: Double = 0,
                nativeFormat: String? = nil,
                callbackTimingSamples: [BufferTimingSample] = [],
                timingSamples: [BufferTimingSample] = [],
                wavDurationSec: Double = 0) {
        self.bufferCount = bufferCount
        self.totalFrames = totalFrames
        self.sampleRate = sampleRate
        self.nativeFormat = nativeFormat
        self.callbackTimingSamples = callbackTimingSamples
        self.timingSamples = timingSamples
        self.wavDurationSec = wavDurationSec
    }

    /// 按总帧数与采样率计算的音频时长（秒）。
    public var frameDurationSec: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(totalFrames) / sampleRate
    }
}

/// 单路电平在自检期间的汇总指标。
public struct LevelChannelMetrics: Sendable, Equatable {
    /// 采样总次数。
    public var sampleCount: Int
    /// RMS 最大值（0...1）。
    public var maxRMS: Float
    /// 非零（`> 0`）样本数量。
    public var nonZeroCount: Int
    /// 原始回调峰值（重采样前，0...1），用于在 `maxRMS == 0` 时定位静音发生阶段。
    public var rawCallbackPeak: Float?

    public init(sampleCount: Int = 0, maxRMS: Float = 0, nonZeroCount: Int = 0, rawCallbackPeak: Float? = nil) {
        self.sampleCount = sampleCount
        self.maxRMS = maxRMS
        self.nonZeroCount = nonZeroCount
        self.rawCallbackPeak = rawCallbackPeak
    }

    /// 非零比例（0...1）。
    public var nonZeroRatio: Double {
        guard sampleCount > 0 else { return 0 }
        return Double(nonZeroCount) / Double(sampleCount)
    }
}

/// 自检期间收到的单条 `CaptureEvent` 及其相对会话起点的秒数。
public struct TimestampedCaptureEvent: Sendable, Equatable {
    public var event: CaptureEvent
    public var relativeSeconds: Double

    public init(event: CaptureEvent, relativeSeconds: Double) {
        self.event = event
        self.relativeSeconds = relativeSeconds
    }

    /// 事件类型名称。
    public var kindName: String {
        switch event {
        case .deviceChanged:
            return "deviceChanged"
        case .noTargetAppsRunning:
            return "noTargetAppsRunning"
        case .permissionLost:
            return "permissionLost"
        case .error:
            return "error"
        }
    }

    /// 转换为 JSON 结构化对象（不含敏感信息）。
    public func toJSONValue() -> CaptureJSONValue {
        var dict: [String: CaptureJSONValue] = [
            "type": .string(kindName),
            "relativeSec": .double(relativeSeconds)
        ]
        switch event {
        case .deviceChanged:
            break
        case .noTargetAppsRunning(let bundleIDs):
            dict["bundleIDs"] = .array(bundleIDs.map { .string($0) })
        case .permissionLost(let status):
            dict["screenRecording"] = .string(status.screenRecording.rawValue)
            dict["microphone"] = .string(status.microphone.rawValue)
        case .error(let err):
            dict["error"] = .string(String(describing: err))
        }
        return .object(dict)
    }
}

// MARK: - Self-Check Evaluator

/// 自检输入配置与采集结果汇总，用于纯函数式生成 `CaptureSelfCheckReport`（便于单元测试全面覆盖）。
public struct CaptureSelfCheckInput: Sendable {
    public var startedAt: Date
    public var requestedDurationSec: Double
    public var actualElapsedSec: Double
    public var expectMic: Bool
    public var expectRemote: Bool
    public var permissionStatus: PermissionStatus
    public var startError: String?
    public var micStream: StreamMetrics
    public var remoteStream: StreamMetrics
    public var micLevels: LevelChannelMetrics
    public var remoteLevels: LevelChannelMetrics
    public var events: [TimestampedCaptureEvent]
    public var gapThresholdMs: Double
    public var durationToleranceSec: Double
    /// `--expect-*` 时要求该路电平 `nonZeroRatio >= minLevelNonZeroRatio`（默认 0.05），低于此值判 fail。
    public var minLevelNonZeroRatio: Double
    /// `--expect-*` 时要求该路电平 `maxRMS >= minLevelMaxRMS`（默认 0.001），低于此值判 fail。
    public var minLevelMaxRMS: Double
    /// 可选的外放泄漏分析指标（`CaptureLeakageAnalyzer` 结果）。
    public var leakageMetrics: CaptureLeakageMetrics?

    public init(startedAt: Date = Date(),
                requestedDurationSec: Double,
                actualElapsedSec: Double,
                expectMic: Bool = false,
                expectRemote: Bool = false,
                permissionStatus: PermissionStatus,
                startError: String? = nil,
                micStream: StreamMetrics = StreamMetrics(),
                remoteStream: StreamMetrics = StreamMetrics(),
                micLevels: LevelChannelMetrics = LevelChannelMetrics(),
                remoteLevels: LevelChannelMetrics = LevelChannelMetrics(),
                events: [TimestampedCaptureEvent] = [],
                gapThresholdMs: Double = CaptureSelfCheck.defaultGapThresholdMs,
                durationToleranceSec: Double = CaptureSelfCheck.defaultDurationToleranceSec,
                minLevelNonZeroRatio: Double = CaptureSelfCheck.defaultMinLevelNonZeroRatio,
                minLevelMaxRMS: Double = CaptureSelfCheck.defaultMinLevelMaxRMS,
                leakageMetrics: CaptureLeakageMetrics? = nil) {
        self.startedAt = startedAt
        self.requestedDurationSec = requestedDurationSec
        self.actualElapsedSec = actualElapsedSec
        self.expectMic = expectMic
        self.expectRemote = expectRemote
        self.permissionStatus = permissionStatus
        self.startError = startError
        self.micStream = micStream
        self.remoteStream = remoteStream
        self.micLevels = micLevels
        self.remoteLevels = remoteLevels
        self.events = events
        self.gapThresholdMs = gapThresholdMs
        self.durationToleranceSec = durationToleranceSec
        self.minLevelNonZeroRatio = minLevelNonZeroRatio
        self.minLevelMaxRMS = minLevelMaxRMS
        self.leakageMetrics = leakageMetrics
    }
}

/// 自检报告生成器。
public enum CaptureSelfCheckEvaluator {

    /// 根据采集自检输入生成完整报告。
    public static func evaluate(_ input: CaptureSelfCheckInput) -> CaptureSelfCheckReport {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let startedAtString = isoFormatter.string(from: input.startedAt)

        var checks: [CaptureCheckItem] = []

        // 1. permission.screenRecording & permission.microphone
        let srState = input.permissionStatus.screenRecording
        let micState = input.permissionStatus.microphone

        checks.append(CaptureCheckItem(
            id: "permission.screenRecording",
            status: srState == .granted ? .pass : .fail,
            value: .string(srState.rawValue),
            threshold: .string(PermissionState.granted.rawValue),
            detail: srState == .granted
                ? "Screen recording permission granted"
                : "Screen recording permission is \(srState.rawValue); grant access in System Settings > Privacy & Security > Screen & System Audio Recording"
        ))

        checks.append(CaptureCheckItem(
            id: "permission.microphone",
            status: micState == .granted ? .pass : .fail,
            value: .string(micState.rawValue),
            threshold: .string(PermissionState.granted.rawValue),
            detail: micState == .granted
                ? "Microphone permission granted"
                : "Microphone permission is \(micState.rawValue); grant access in System Settings > Privacy & Security > Microphone"
        ))

        // 若未完全授权或启动失败，其余检查全部记为 skip 并写明原因（遵循统一约定：未授权时其余检查 skip 并写原因，不得写成 pass）
        let skipReason: String? = {
            if !input.permissionStatus.isFullyGranted {
                var missing: [String] = []
                if srState != .granted { missing.append("screenRecording=\(srState.rawValue)") }
                if micState != .granted { missing.append("microphone=\(micState.rawValue)") }
                return "Skipped because required permissions are not granted (\(missing.joined(separator: ", ")))"
            }
            if let startError = input.startError {
                return "Skipped because capture failed to start: \(startError)"
            }
            return nil
        }()

        if let reason = skipReason {
            let skippedIDs = [
                "stream.mic.buffers",
                "stream.remote.buffers",
                "timing.mic.callbackPTSJitter",
                "timing.mic.callbackSchedulingDelay",
                "timing.mic.outputJitter",
                "timing.remote.callbackPTSJitter",
                "timing.remote.callbackSchedulingDelay",
                "timing.remote.outputJitter",
                "timing.gaps",
                "levels.mic",
                "levels.remote",
                "events",
                "duration.wav"
            ]
            for id in skippedIDs {
                checks.append(CaptureCheckItem(
                    id: id,
                    status: .skip,
                    value: .null,
                    threshold: .null,
                    detail: reason
                ))
            }
            return CaptureSelfCheckReport(
                startedAt: startedAtString,
                durationSec: input.actualElapsedSec,
                checks: checks
            )
        }

        // 2. stream.mic.buffers & stream.remote.buffers
        checks.append(evaluateStreamBuffers(
            id: "stream.mic.buffers",
            label: "mic",
            metrics: input.micStream,
            expectNonZero: input.expectMic
        ))
        checks.append(evaluateStreamBuffers(
            id: "stream.remote.buffers",
            label: "remote",
            metrics: input.remoteStream,
            expectNonZero: input.expectRemote
        ))

        // 3. timing.*.callbackPTSJitter（相邻 PTS 差 − 帧时长）、timing.*.callbackSchedulingDelay（callbackWallClock − PTS 的相邻差绝对值与该值本身分布）
        //    与 timing.*.outputJitter（重采样输出 hostTime 抖动）
        // 当单元测试只填了 timingSamples 而未单独填 callbackTimingSamples 时，回退使用 timingSamples，同时支持显式传入两组不同样本。
        let micCallbackSamples = input.micStream.callbackTimingSamples.isEmpty
            ? input.micStream.timingSamples
            : input.micStream.callbackTimingSamples
        let remoteCallbackSamples = input.remoteStream.callbackTimingSamples.isEmpty
            ? input.remoteStream.timingSamples
            : input.remoteStream.callbackTimingSamples

        let micCallbackTiming = CaptureTimingAnalyzer.analyze(
            micCallbackSamples,
            gapThresholdMs: input.gapThresholdMs
        )
        let micSchedulingDelay = CaptureTimingAnalyzer.analyzeSchedulingDelay(micCallbackSamples)
        let micOutputTiming = CaptureTimingAnalyzer.analyze(
            input.micStream.timingSamples,
            gapThresholdMs: input.gapThresholdMs
        )
        let remoteCallbackTiming = CaptureTimingAnalyzer.analyze(
            remoteCallbackSamples,
            gapThresholdMs: input.gapThresholdMs
        )
        let remoteSchedulingDelay = CaptureTimingAnalyzer.analyzeSchedulingDelay(remoteCallbackSamples)
        let remoteOutputTiming = CaptureTimingAnalyzer.analyze(
            input.remoteStream.timingSamples,
            gapThresholdMs: input.gapThresholdMs
        )

        checks.append(evaluateJitter(
            id: "timing.mic.callbackPTSJitter",
            label: "mic",
            kindDescription: "raw callback PTS",
            sampleCount: micCallbackSamples.count,
            timing: micCallbackTiming,
            expectBuffers: input.expectMic
        ))
        checks.append(evaluateSchedulingDelay(
            id: "timing.mic.callbackSchedulingDelay",
            label: "mic",
            sampleCount: micCallbackSamples.count,
            scheduling: micSchedulingDelay,
            expectBuffers: input.expectMic
        ))
        checks.append(evaluateJitter(
            id: "timing.mic.outputJitter",
            label: "mic",
            kindDescription: "normalized output hostTime",
            sampleCount: input.micStream.timingSamples.count,
            timing: micOutputTiming,
            expectBuffers: input.expectMic
        ))
        checks.append(evaluateJitter(
            id: "timing.remote.callbackPTSJitter",
            label: "remote",
            kindDescription: "raw callback PTS",
            sampleCount: remoteCallbackSamples.count,
            timing: remoteCallbackTiming,
            expectBuffers: input.expectRemote
        ))
        checks.append(evaluateSchedulingDelay(
            id: "timing.remote.callbackSchedulingDelay",
            label: "remote",
            sampleCount: remoteCallbackSamples.count,
            scheduling: remoteSchedulingDelay,
            expectBuffers: input.expectRemote
        ))
        checks.append(evaluateJitter(
            id: "timing.remote.outputJitter",
            label: "remote",
            kindDescription: "normalized output hostTime",
            sampleCount: input.remoteStream.timingSamples.count,
            timing: remoteOutputTiming,
            expectBuffers: input.expectRemote
        ))

        // 4. timing.gaps (超过 200 ms 的间隙次数与最大值，同时覆盖 callback 与 output)
        let totalPairCount = micCallbackTiming.pairCount + remoteCallbackTiming.pairCount
            + micOutputTiming.pairCount + remoteOutputTiming.pairCount
        let callbackGapCount = micCallbackTiming.gapCount + remoteCallbackTiming.gapCount
        let outputGapCount = micOutputTiming.gapCount + remoteOutputTiming.gapCount
        let totalGapCount = max(callbackGapCount, outputGapCount)
        let maxGapMs = max(
            max(micCallbackTiming.maxGapMs, remoteCallbackTiming.maxGapMs),
            max(micOutputTiming.maxGapMs, remoteOutputTiming.maxGapMs)
        )
        let gapsValue: CaptureJSONValue = .object([
            "totalGapCount": .int(totalGapCount),
            "maxGapMs": .double(maxGapMs),
            "mic": .object([
                "gapCount": .int(max(micCallbackTiming.gapCount, micOutputTiming.gapCount)),
                "maxGapMs": .double(max(micCallbackTiming.maxGapMs, micOutputTiming.maxGapMs)),
                "callbackGapCount": .int(micCallbackTiming.gapCount),
                "callbackMaxGapMs": .double(micCallbackTiming.maxGapMs),
                "outputGapCount": .int(micOutputTiming.gapCount),
                "outputMaxGapMs": .double(micOutputTiming.maxGapMs)
            ]),
            "remote": .object([
                "gapCount": .int(max(remoteCallbackTiming.gapCount, remoteOutputTiming.gapCount)),
                "maxGapMs": .double(max(remoteCallbackTiming.maxGapMs, remoteOutputTiming.maxGapMs)),
                "callbackGapCount": .int(remoteCallbackTiming.gapCount),
                "callbackMaxGapMs": .double(remoteCallbackTiming.maxGapMs),
                "outputGapCount": .int(remoteOutputTiming.gapCount),
                "outputMaxGapMs": .double(remoteOutputTiming.maxGapMs)
            ])
        ])
        let gapsThreshold: CaptureJSONValue = .object([
            "gapThresholdMs": .double(input.gapThresholdMs)
        ])
        if totalPairCount == 0 {
            checks.append(CaptureCheckItem(
                id: "timing.gaps",
                status: .skip,
                value: gapsValue,
                threshold: gapsThreshold,
                detail: "Skipped gap analysis because neither stream had >= 2 buffers"
            ))
        } else {
            checks.append(CaptureCheckItem(
                id: "timing.gaps",
                status: .pass,
                value: gapsValue,
                threshold: gapsThreshold,
                detail: String(
                    format: "Gaps > %.0f ms: total=%d (callback: mic=%d, remote=%d; output: mic=%d, remote=%d), max=%.2f ms",
                    input.gapThresholdMs,
                    totalGapCount,
                    micCallbackTiming.gapCount,
                    remoteCallbackTiming.gapCount,
                    micOutputTiming.gapCount,
                    remoteOutputTiming.gapCount,
                    maxGapMs
                )
            ))
        }

        // 5. levels.mic & levels.remote (RMS 的 max 与非零比例；--expect-* 时若静音判 fail)
        checks.append(evaluateLevels(
            id: "levels.mic",
            label: "mic",
            metrics: input.micLevels,
            expectNonSilent: input.expectMic,
            minNonZeroRatio: input.minLevelNonZeroRatio,
            minMaxRMS: input.minLevelMaxRMS
        ))
        checks.append(evaluateLevels(
            id: "levels.remote",
            label: "remote",
            metrics: input.remoteLevels,
            expectNonSilent: input.expectRemote,
            minNonZeroRatio: input.minLevelNonZeroRatio,
            minMaxRMS: input.minLevelMaxRMS
        ))

        // 6. events (期间收到的 CaptureEvent 列表，含 deviceChanged、noTargetAppsRunning 及相对时间)
        let hasErrorEvent = input.events.contains {
            switch $0.event {
            case .error, .permissionLost: return true
            case .deviceChanged, .noTargetAppsRunning: return false
            }
        }
        let eventsArray: [CaptureJSONValue] = input.events.map { $0.toJSONValue() }
        checks.append(CaptureCheckItem(
            id: "events",
            status: hasErrorEvent ? .fail : .pass,
            value: .array(eventsArray),
            threshold: .string("no error or permissionLost events"),
            detail: input.events.isEmpty
                ? "No CaptureEvents emitted during session"
                : "Received \(input.events.count) event(s): " + input.events.map {
                    String(format: "%@@%.2fs", $0.kindName, $0.relativeSeconds)
                }.joined(separator: ", ")
        ))

        // 7. duration.wav (写出文件时长与 --duration 的差，±0.5 s 内 pass)
        checks.append(evaluateWavDuration(input))

        // 8. 可选外放泄漏分析（mic_remote_leakage）
        if let leakage = input.leakageMetrics {
            checks.append(leakage.toCheckItem())
        }

        return CaptureSelfCheckReport(
            startedAt: startedAtString,
            durationSec: input.actualElapsedSec,
            checks: checks
        )
    }

    private static func evaluateStreamBuffers(
        id: String,
        label: String,
        metrics: StreamMetrics,
        expectNonZero: Bool
    ) -> CaptureCheckItem {
        var valueDict: [String: CaptureJSONValue] = [
            "buffers": .int(metrics.bufferCount),
            "frames": .int(Int(metrics.totalFrames)),
            "sampleRate": .double(metrics.sampleRate),
            "durationSec": .double(metrics.frameDurationSec)
        ]
        if let native = metrics.nativeFormat {
            valueDict["nativeFormat"] = .string(native)
        }
        let threshold: CaptureJSONValue = .object([
            "minBuffers": .int(expectNonZero ? 1 : 0)
        ])

        if metrics.bufferCount == 0 {
            if expectNonZero {
                return CaptureCheckItem(
                    id: id,
                    status: .fail,
                    value: .object(valueDict),
                    threshold: threshold,
                    detail: "Expected non-zero \(label) buffers (--expect-\(label)), but received 0"
                )
            } else {
                return CaptureCheckItem(
                    id: id,
                    status: .pass,
                    value: .object(valueDict),
                    threshold: threshold,
                    detail: "\(label) received 0 buffers (not required by --expect-\(label))"
                )
            }
        }

        return CaptureCheckItem(
            id: id,
            status: .pass,
            value: .object(valueDict),
            threshold: threshold,
            detail: String(
                format: "%@ captured %d buffers, %lld frames (%.2f s @ %.0f Hz)",
                label, metrics.bufferCount, metrics.totalFrames, metrics.frameDurationSec, metrics.sampleRate
            )
        )
    }

    private static func evaluateJitter(
        id: String,
        label: String,
        kindDescription: String,
        sampleCount: Int,
        timing: TimingStats,
        expectBuffers: Bool
    ) -> CaptureCheckItem {
        let value: CaptureJSONValue = .object([
            "pairs": .int(timing.pairCount),
            "p50Ms": .double(timing.p50Ms),
            "p95Ms": .double(timing.p95Ms),
            "maxMs": .double(timing.maxMs),
            "minSignedMs": .double(timing.minSignedMs),
            "maxSignedMs": .double(timing.maxSignedMs)
        ])
        if timing.pairCount == 0 {
            return CaptureCheckItem(
                id: id,
                status: expectBuffers ? .fail : .skip,
                value: value,
                threshold: .null,
                detail: expectBuffers
                    ? "Insufficient \(label) \(kindDescription) samples (\(sampleCount)) to compute jitter while --expect-\(label) is set"
                    : "Skipped \(label) \(kindDescription) jitter statistics because sampleCount=\(sampleCount) (< 2)"
            )
        }
        return CaptureCheckItem(
            id: id,
            status: .pass,
            value: value,
            threshold: .null,
            detail: String(
                format: "%@ %@ jitter |timeDelta - frameDuration|: p50=%.2f ms, p95=%.2f ms, max=%.2f ms (signed [%.2f, %.2f] ms, %d pairs)",
                label, kindDescription, timing.p50Ms, timing.p95Ms, timing.maxMs, timing.minSignedMs, timing.maxSignedMs, timing.pairCount
            )
        )
    }

    private static func evaluateSchedulingDelay(
        id: String,
        label: String,
        sampleCount: Int,
        scheduling: CallbackSchedulingDelayStats,
        expectBuffers: Bool
    ) -> CaptureCheckItem {
        let value: CaptureJSONValue = .object([
            "samples": .int(scheduling.sampleCount),
            "pairs": .int(scheduling.pairCount),
            "p50Ms": .double(scheduling.p50Ms),
            "p95Ms": .double(scheduling.p95Ms),
            "maxMs": .double(scheduling.maxMs),
            "minSignedMs": .double(scheduling.minSignedMs),
            "maxSignedMs": .double(scheduling.maxSignedMs),
            "delayP50Ms": .double(scheduling.delayP50Ms),
            "delayP95Ms": .double(scheduling.delayP95Ms),
            "delayMaxMs": .double(scheduling.delayMaxMs),
            "delayMinMs": .double(scheduling.delayMinMs),
            "adjacentDiffMs": .object([
                "p50Ms": .double(scheduling.p50Ms),
                "p95Ms": .double(scheduling.p95Ms),
                "maxMs": .double(scheduling.maxMs),
                "minSignedMs": .double(scheduling.minSignedMs),
                "maxSignedMs": .double(scheduling.maxSignedMs)
            ]),
            "delayMs": .object([
                "p50Ms": .double(scheduling.delayP50Ms),
                "p95Ms": .double(scheduling.delayP95Ms),
                "maxMs": .double(scheduling.delayMaxMs),
                "minMs": .double(scheduling.delayMinMs)
            ])
        ])
        if scheduling.pairCount == 0 {
            return CaptureCheckItem(
                id: id,
                status: expectBuffers ? .fail : .skip,
                value: value,
                threshold: .null,
                detail: expectBuffers
                    ? "Insufficient \(label) callback samples (\(sampleCount)) to compute scheduling delay while --expect-\(label) is set"
                    : "Skipped \(label) callback scheduling delay statistics because sampleCount=\(sampleCount) (< 2)"
            )
        }
        return CaptureCheckItem(
            id: id,
            status: .pass,
            value: value,
            threshold: .null,
            detail: String(
                format: "%@ callback scheduling delay (wallClock - PTS): adjacent |Δdelay| p50=%.2f ms, p95=%.2f ms, max=%.2f ms (signed [%.2f, %.2f] ms, %d pairs); raw delay p50=%.2f ms, p95=%.2f ms, max=%.2f ms (min=%.2f ms, %d samples)",
                label,
                scheduling.p50Ms,
                scheduling.p95Ms,
                scheduling.maxMs,
                scheduling.minSignedMs,
                scheduling.maxSignedMs,
                scheduling.pairCount,
                scheduling.delayP50Ms,
                scheduling.delayP95Ms,
                scheduling.delayMaxMs,
                scheduling.delayMinMs,
                scheduling.sampleCount
            )
        )
    }

    private static func evaluateLevels(
        id: String,
        label: String,
        metrics: LevelChannelMetrics,
        expectNonSilent: Bool,
        minNonZeroRatio: Double,
        minMaxRMS: Double
    ) -> CaptureCheckItem {
        var valueDict: [String: CaptureJSONValue] = [
            "samples": .int(metrics.sampleCount),
            "maxRMS": .double(Double(metrics.maxRMS)),
            "nonZeroCount": .int(metrics.nonZeroCount),
            "nonZeroRatio": .double(metrics.nonZeroRatio)
        ]
        if metrics.maxRMS == 0, let rawPeak = metrics.rawCallbackPeak {
            valueDict["rawCallbackPeak"] = .double(Double(rawPeak))
        }
        let value: CaptureJSONValue = .object(valueDict)
        let threshold: CaptureJSONValue = expectNonSilent
            ? .object([
                "minNonZeroRatio": .double(minNonZeroRatio),
                "minMaxRMS": .double(minMaxRMS)
            ])
            : .null

        let rawPeakNote: String = {
            guard metrics.maxRMS == 0, let rawPeak = metrics.rawCallbackPeak else { return "" }
            if rawPeak == 0 {
                return String(format: "; rawCallbackPeak=%.6f（原始回调即全零，非重采样导致）", rawPeak)
            } else {
                return String(format: "; rawCallbackPeak=%.6f（原始回调非零但重采样/电平窗口为零）", rawPeak)
            }
        }()

        if metrics.sampleCount == 0 {
            return CaptureCheckItem(
                id: id,
                status: expectNonSilent ? .fail : .skip,
                value: value,
                threshold: threshold,
                detail: (expectNonSilent
                    ? "该路全程静音：未采集到任何 \(label) 电平样本（--expect-\(label)）"
                    : "No level samples collected for \(label)") + rawPeakNote
            )
        }

        if expectNonSilent && (metrics.nonZeroRatio < minNonZeroRatio || Double(metrics.maxRMS) < minMaxRMS) {
            return CaptureCheckItem(
                id: id,
                status: .fail,
                value: value,
                threshold: threshold,
                detail: String(
                    format: "该路全程静音：%@ levels maxRMS=%.4f (阈值 >= %.4f), nonZeroRatio=%.2f (%d/%d, 阈值 >= %.2f)%@",
                    label,
                    metrics.maxRMS,
                    minMaxRMS,
                    metrics.nonZeroRatio,
                    metrics.nonZeroCount,
                    metrics.sampleCount,
                    minNonZeroRatio,
                    rawPeakNote
                )
            )
        }

        return CaptureCheckItem(
            id: id,
            status: .pass,
            value: value,
            threshold: threshold,
            detail: String(
                format: "%@ levels: maxRMS=%.4f, nonZeroRatio=%.2f (%d/%d)%@",
                label, metrics.maxRMS, metrics.nonZeroRatio, metrics.nonZeroCount, metrics.sampleCount, rawPeakNote
            )
        )
    }

    private static func evaluateWavDuration(_ input: CaptureSelfCheckInput) -> CaptureCheckItem {
        let target = input.requestedDurationSec
        let tol = input.durationToleranceSec
        let micDur = input.micStream.wavDurationSec
        let remoteDur = input.remoteStream.wavDurationSec
        let micDiff = micDur - target
        let remoteDiff = remoteDur - target

        let value: CaptureJSONValue = .object([
            "requestedSec": .double(target),
            "meWavSec": .double(micDur),
            "meDiffSec": .double(micDiff),
            "remoteWavSec": .double(remoteDur),
            "remoteDiffSec": .double(remoteDiff)
        ])
        let threshold: CaptureJSONValue = .object([
            "maxAbsDiffSec": .double(tol)
        ])

        // 判断需要校验哪些通道的 WAV 时长：
        // - 若显式指定了 --expect-mic 或 --expect-remote，或者该路实际收到了 buffer，则校验该路 WAV 时长与 --duration 的差在 ±0.5 s 内；
        // - 若两路都未收到任何 buffer，则判 fail。
        let checkMic = input.expectMic || input.micStream.bufferCount > 0
        let checkRemote = input.expectRemote || input.remoteStream.bufferCount > 0

        if !checkMic && !checkRemote {
            return CaptureCheckItem(
                id: "duration.wav",
                status: .fail,
                value: value,
                threshold: threshold,
                detail: "Neither me.wav nor remote.wav captured any audio frames"
            )
        }

        let micPass = !checkMic || abs(micDiff) <= tol
        let remotePass = !checkRemote || abs(remoteDiff) <= tol
        let status: CaptureCheckStatus = (micPass && remotePass) ? .pass : .fail

        var parts: [String] = []
        if checkMic {
            parts.append(String(format: "me.wav=%.2fs (diff %+.2fs)", micDur, micDiff))
        } else {
            parts.append(String(format: "me.wav=%.2fs (unchecked, 0 buffers)", micDur))
        }
        if checkRemote {
            parts.append(String(format: "remote.wav=%.2fs (diff %+.2fs)", remoteDur, remoteDiff))
        } else {
            parts.append(String(format: "remote.wav=%.2fs (unchecked, 0 buffers)", remoteDur))
        }

        return CaptureCheckItem(
            id: "duration.wav",
            status: status,
            value: value,
            threshold: threshold,
            detail: "\(parts.joined(separator: ", ")) vs target \(String(format: "%.2fs", target)) (±\(String(format: "%.2fs", tol)))"
        )
    }
}

// MARK: - 16 kHz Mono PCM16 WAV Writer

/// 16 kHz 单声道 PCM16 RIFF WAV 文件写入器。
///
/// 原样写入采集输出的音频帧，不做时间轴补齐。当收到 0 个 buffer 时也能写出合法的 0 帧 WAV 头。
public final class CaptureWavWriter {
    public let url: URL
    public let sampleRate: UInt32
    public let channels: UInt16 = 1
    public let bitsPerSample: UInt16 = 16

    private let fileHandle: FileHandle
    private(set) public var totalFrames: Int64 = 0
    private var isClosed: Bool = false

    /// 创建并打开 WAV 文件，立即写入占位 44 字节 RIFF WAV 头。
    public init(url: URL, sampleRate: UInt32 = 16_000) throws {
        self.url = url
        self.sampleRate = sampleRate
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        self.fileHandle = try FileHandle(forWritingTo: url)
        try writeHeader(dataByteCount: 0)
    }

    /// 已写出的音频时长（秒）。
    public var durationSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(totalFrames) / Double(sampleRate)
    }

    /// 原样追加一个 `AVAudioPCMBuffer` 的第 0 声道样本（转换为小端 PCM16）。
    public func append(_ buffer: AVAudioPCMBuffer) throws {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }

        var pcm16 = [Int16](repeating: 0, count: frames)
        if let floatData = buffer.floatChannelData {
            let channel0 = floatData[0]
            for i in 0..<frames {
                let clamped = min(max(channel0[i], -1.0), 1.0)
                let scaled = (clamped * 32767.0).rounded()
                pcm16[i] = Int16(clamped >= 1.0 ? 32767 : (clamped <= -1.0 ? -32768 : Int(scaled)))
            }
        } else if let int16Data = buffer.int16ChannelData {
            let channel0 = int16Data[0]
            let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
            for i in 0..<frames {
                pcm16[i] = channel0[i * stride]
            }
        } else {
            return
        }

        let data = pcm16.withUnsafeBufferPointer { ptr -> Data in
            let le = ptr.map { $0.littleEndian }
            return le.withUnsafeBytes { Data($0) }
        }
        try fileHandle.write(contentsOf: data)
        totalFrames += Int64(frames)
    }

    /// 回填实际数据长度到 RIFF/data 头并关闭文件。
    public func close() throws {
        guard !isClosed else { return }
        isClosed = true
        let bytesPerFrame = Int64(channels) * Int64(bitsPerSample / 8)
        let dataBytes = UInt32(clamping: totalFrames * bytesPerFrame)
        try writeHeader(dataByteCount: dataBytes)
        try fileHandle.close()
    }

    deinit {
        if !isClosed {
            try? close()
        }
    }

    private func writeHeader(dataByteCount: UInt32) throws {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let riffChunkSize = UInt32(36) &+ dataByteCount

        var header = Data(capacity: 44)
        header.append(contentsOf: "RIFF".utf8)
        header.appendLittleEndian(riffChunkSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.appendLittleEndian(UInt32(16))          // PCM fmt chunk size
        header.appendLittleEndian(UInt16(1))           // AudioFormat = 1 (PCM)
        header.appendLittleEndian(channels)
        header.appendLittleEndian(sampleRate)
        header.appendLittleEndian(byteRate)
        header.appendLittleEndian(blockAlign)
        header.appendLittleEndian(bitsPerSample)
        header.append(contentsOf: "data".utf8)
        header.appendLittleEndian(dataByteCount)

        try fileHandle.seek(toOffset: 0)
        try fileHandle.write(contentsOf: header)
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

// MARK: - Device Watch Tracker (--watch-devices)

/// 单次 `deviceChanged` 事件及其后两路首个 buffer 的恢复耗时记录。
public struct DeviceChangeRecoveryRecord: Sendable, Equatable {
    /// 第几次 `deviceChanged`（从 1 开始）。
    public var index: Int
    /// 事件发生时相对监听起点的秒数。
    public var eventRelativeSec: Double
    /// 事件发生的 hostTime（mach ticks）。
    public var eventHostTime: UInt64
    /// 事件后首个 mic buffer 到达的恢复耗时（毫秒）；若未到达则为 `nil`。
    public var micRecoveryMs: Double?
    /// 事件后首个 remote buffer 到达的恢复耗时（毫秒）；若未到达则为 `nil`。
    public var remoteRecoveryMs: Double?

    public init(index: Int,
                eventRelativeSec: Double,
                eventHostTime: UInt64,
                micRecoveryMs: Double? = nil,
                remoteRecoveryMs: Double? = nil) {
        self.index = index
        self.eventRelativeSec = eventRelativeSec
        self.eventHostTime = eventHostTime
        self.micRecoveryMs = micRecoveryMs
        self.remoteRecoveryMs = remoteRecoveryMs
    }

    /// 任一通道最快恢复耗时（毫秒）。
    public var firstAnyBufferRecoveryMs: Double? {
        switch (micRecoveryMs, remoteRecoveryMs) {
        case let (m?, r?): return min(m, r)
        case let (m?, nil): return m
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }
}

/// 跟踪 `deviceChanged` 事件与之后首个音频 buffer 的恢复耗时状态机。
public struct DeviceRecoveryTracker: Sendable {
    public let sessionOriginHostTime: UInt64
    private(set) public var records: [DeviceChangeRecoveryRecord] = []

    public init(sessionOriginHostTime: UInt64) {
        self.sessionOriginHostTime = sessionOriginHostTime
    }

    /// 记录一次 `deviceChanged` 事件。
    /// - Parameter hostTime: 事件到达时的主机时间（mach ticks）。
    /// - Returns: 新建的记录索引（1-based）及相对起点秒数。
    @discardableResult
    public mutating func recordDeviceChanged(at hostTime: UInt64) -> DeviceChangeRecoveryRecord {
        let relSec = max(0, CaptureTimingAnalyzer.signedSecondsBetween(from: sessionOriginHostTime, to: hostTime))
        let record = DeviceChangeRecoveryRecord(
            index: records.count + 1,
            eventRelativeSec: relSec,
            eventHostTime: hostTime
        )
        records.append(record)
        return record
    }

    /// 记录一个到达的 buffer，若当前最新的 `deviceChanged` 尚未记录对应通道的首个 buffer，则填入恢复耗时。
    /// - Parameters:
    ///   - source: `.mic` 或 `.remote`。
    ///   - arrivalHostTime: buffer 到达时的主机时间（mach ticks）。
    /// - Returns: 若本次触发了该通道的首个 buffer 恢复确认，返回 `(recordIndex, recoveryMs)`；否则返回 `nil`。
    @discardableResult
    public mutating func recordBufferArrival(
        isMic: Bool,
        at arrivalHostTime: UInt64
    ) -> (index: Int, recoveryMs: Double)? {
        guard !records.isEmpty else { return nil }
        let lastIdx = records.count - 1
        let eventTime = records[lastIdx].eventHostTime
        let deltaMs = max(0, CaptureTimingAnalyzer.signedSecondsBetween(from: eventTime, to: arrivalHostTime) * 1000.0)

        if isMic {
            guard records[lastIdx].micRecoveryMs == nil else { return nil }
            records[lastIdx].micRecoveryMs = deltaMs
            return (records[lastIdx].index, deltaMs)
        } else {
            guard records[lastIdx].remoteRecoveryMs == nil else { return nil }
            records[lastIdx].remoteRecoveryMs = deltaMs
            return (records[lastIdx].index, deltaMs)
        }
    }
}
