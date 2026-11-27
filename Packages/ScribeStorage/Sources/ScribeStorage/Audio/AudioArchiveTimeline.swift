import AVFoundation
import Darwin
import Foundation

/// 将 `mach_absolute_time()` ticks（与 `AVAudioTime.hostTime` 同一时基）与秒进行换算的轻量值类型。
///
/// 供 `ScribeStorage` 内部 `AudioArchiveWriter` 与 `AudioArchiveTimeline` 计算音频时间轴使用，
/// 不依赖 `ScribeASR`（遵守 AGENTS.md 第 1 节第 12 条包间零耦合约束）。
public struct AudioHostTimeConverter: Sendable, Equatable {
    /// Mach 时基分子。
    public let numer: UInt32
    /// Mach 时基分母。
    public let denom: UInt32

    /// 使用当前主机的 `mach_timebase_info` 初始化。
    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.numer = info.numer
        self.denom = info.denom
    }

    /// 使用指定的时基分子和分母初始化（便于确定性单元测试）。
    public init(numer: UInt32, denom: UInt32) {
        self.numer = numer
        self.denom = denom
    }

    /// 将 ticks 转换为秒。
    public func ticksToSeconds(_ ticks: UInt64) -> TimeInterval {
        guard denom > 0 else { return 0 }
        let nanos = Double(ticks) * Double(numer) / Double(denom)
        return nanos / 1_000_000_000.0
    }

    /// 计算目标主机时间相对会话起点（`sessionOrigin`）的秒数差。
    /// - Parameters:
    ///   - origin: 会话起点的主机时间（mach ticks）。
    ///   - target: 目标音频帧的主机时间（mach ticks）。
    /// - Returns: 相对秒数（`target >= origin` 时为非负，反之为负）。
    public func secondsBetween(origin: UInt64, target: UInt64) -> TimeInterval {
        if target >= origin {
            return ticksToSeconds(target - origin)
        } else {
            return -ticksToSeconds(origin - target)
        }
    }

    /// 将秒转换为 ticks。
    public func secondsToTicks(_ seconds: TimeInterval) -> UInt64 {
        guard numer > 0, seconds > 0 else { return 0 }
        let nanos = seconds * 1_000_000_000.0
        let ticks = nanos * Double(denom) / Double(numer)
        return UInt64(ticks.rounded())
    }
}

/// 单声道音频归档时间轴对齐状态机（纯值类型）。
///
/// ### 设计目标（任务 D-6b 第 2 条）
/// 1. **以 `sessionOrigin` 为 0 秒起点**：`me.m4a` 与 `remote.m4a` 两路文件均以同一个 `sessionOrigin` 为 `0.0 s` 基准；
/// 2. **整数帧计数器消除浮点累计漂移**：以精确的已写入总帧数 `writtenFrames: Int64` 维护当前文件末尾位置
///    `currentEndSeconds = Double(writtenFrames) / sampleRate`，保证数小时长会话不会因逐包浮点累加产生漂移；
/// 3. **正向间隙补静音（暂停、上游丢弃、单路晚启动）**：
///    - 当观测时间比当前已写末尾 `currentEndSeconds` 超出 `gapThreshold`（默认 `0.02 s`，即 20 ms）时，
///      精确补齐 `round(delta * sampleRate)` 帧静音，使写入位置重新锚定到真实时间轴
///      （例如单路晚启动 `0.15 s` 或暂停 `3 s`，均超过 `0.02 s` 阈值，会被精确补齐静音；
///      而首包 2 ms 以内的微小回调抖动不会误插入额外静音帧）；
/// 4. **负向偏差与重叠裁剪（Overlap Dropping）**：
///    - 在抖动容忍窗口 `jitterTolerance`（默认 `0.02 s`）以内的微小正负抖动（例如采集回调抖动或重采样分块边界），
///      直接按样本无缝拼接，避免产生咔哒声（click/pop）；
///    - 当 `observedStartSeconds < currentEndSeconds - jitterTolerance`（出现明显时间重叠或时间戳回退）时，
///      计算重叠帧数 `overlapFrames = round((currentEndSeconds - observedStartSeconds) * sampleRate)`：
///      若整包都在已写入区间内则整包丢弃；若部分重叠则丢弃前部重叠帧、仅写入尾部新增帧；
///    - 若传入帧的起始时间早于 `sessionOrigin`（`observedStartSeconds < 0`），自动裁剪 `t < 0` 的部分。
public struct AudioArchiveTimeline: Sendable, Equatable {
    /// 单次输入 buffer 经时间轴计算后的写入计划。
    public struct Plan: Sendable, Equatable {
        /// 在写入本 buffer 音频之前需要补充的静音帧数（`>= 0`）。
        public let silenceFramesToPrepend: AVAudioFrameCount
        /// 本 buffer 中需要跳过的头部重叠帧偏移（`>= 0`）。
        public let sourceFrameOffset: AVAudioFrameCount
        /// 本 buffer 中实际需要写入的音频帧数（`>= 0`）。
        public let framesToWrite: AVAudioFrameCount
        /// 本次被丢弃的重叠/早于起点帧数（`>= 0`）。
        public let droppedOverlapFrames: AVAudioFrameCount
        /// 本次操作完成后时间轴的最新总帧数。
        public let totalWrittenFramesAfter: Int64
        /// 本次操作完成后时间轴的最新结束秒数（相对 `sessionOrigin`）。
        public let endSecondsAfter: TimeInterval
    }

    /// 目标文件采样率（Hz），默认 `16_000`。
    public let sampleRate: Double
    /// 后续连续包触发补静音的正向间隙阈值（秒），默认 `0.02`（20 ms）。
    public let gapThreshold: TimeInterval
    /// 后续连续包触发重叠丢弃的负向偏差阈值（秒），默认 `0.02`（20 ms）。
    public let jitterTolerance: TimeInterval

    /// 当前轨道已写入文件的总样本帧数（含静音帧与实际音频帧）。
    public private(set) var writtenFrames: Int64 = 0
    /// 累计已补充的静音总帧数。
    public private(set) var totalSilenceFramesInserted: Int64 = 0
    /// 累计已丢弃的重叠总帧数。
    public private(set) var totalOverlapFramesDropped: Int64 = 0
    /// 触发正向间隙重对齐（补静音）的次数。
    public private(set) var gapCorrectionCount: Int = 0
    /// 触发重叠裁剪的次数。
    public private(set) var overlapDropCount: Int = 0

    /// 当前已写入音频对应的文件时长（秒，相对 `sessionOrigin`）。
    public var currentEndSeconds: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(writtenFrames) / sampleRate
    }

    /// 创建音频归档时间轴对齐器。
    /// - Parameters:
    ///   - sampleRate: 文件采样率（Hz），默认 `16_000`。
    ///   - gapThreshold: 后续包触发补静音的最小正向间隙（秒），默认 `0.02`（20 ms）。
    ///   - jitterTolerance: 后续包触发丢弃重叠的最小负向偏差（秒），默认 `0.02`（20 ms）。
    public init(
        sampleRate: Double = 16_000,
        gapThreshold: TimeInterval = 0.02,
        jitterTolerance: TimeInterval = 0.02
    ) {
        self.sampleRate = max(1, sampleRate)
        self.gapThreshold = max(0, gapThreshold)
        self.jitterTolerance = max(0, jitterTolerance)
    }

    /// 根据输入音频块的观测起始时间（相对 `sessionOrigin` 秒数）与帧数推进时间轴，返回写入计划。
    /// - Parameters:
    ///   - observedStartSeconds: 该 buffer 相对 `sessionOrigin` 的起始秒数（可为负数）。
    ///   - frameCount: 该 buffer 转换到 `sampleRate` 后的总帧数。
    /// - Returns: 本次写入计划 `Plan`。
    public mutating func advance(
        observedStartSeconds: TimeInterval,
        frameCount: AVAudioFrameCount
    ) -> Plan {
        guard frameCount > 0 else {
            return Plan(
                silenceFramesToPrepend: 0,
                sourceFrameOffset: 0,
                framesToWrite: 0,
                droppedOverlapFrames: 0,
                totalWrittenFramesAfter: writtenFrames,
                endSecondsAfter: currentEndSeconds
            )
        }

        let totalInputFrames = Int64(frameCount)
        var effectiveStartSeconds = observedStartSeconds
        var initialOffsetFrames: Int64 = 0

        // 1. 若 buffer 起始时间早于 sessionOrigin (t < 0)，先裁剪掉 t < 0 的头部帧
        if effectiveStartSeconds < 0 {
            let framesBeforeOrigin = Int64((-effectiveStartSeconds * sampleRate).rounded())
            if framesBeforeOrigin >= totalInputFrames {
                totalOverlapFramesDropped += totalInputFrames
                overlapDropCount += 1
                return Plan(
                    silenceFramesToPrepend: 0,
                    sourceFrameOffset: frameCount,
                    framesToWrite: 0,
                    droppedOverlapFrames: frameCount,
                    totalWrittenFramesAfter: writtenFrames,
                    endSecondsAfter: currentEndSeconds
                )
            } else if framesBeforeOrigin > 0 {
                initialOffsetFrames = framesBeforeOrigin
                effectiveStartSeconds = 0
            } else {
                effectiveStartSeconds = 0
            }
        }

        let remainingFramesAfterOriginTrim = totalInputFrames - initialOffsetFrames
        let expectedEndSeconds = currentEndSeconds
        let deltaSeconds = effectiveStartSeconds - expectedEndSeconds

        // 2. 判断是正向间隙、重叠还是连续拼接
        let isFirstWrite = (writtenFrames == 0)

        // 情况 A：正向间隙超出阈值（如晚启动 0.15s、暂停 3s、上游丢包） → 补静音
        if deltaSeconds > gapThreshold {
            let targetStartFrame = max(writtenFrames, Int64((effectiveStartSeconds * sampleRate).rounded()))
            let silenceFrames = max(0, targetStartFrame - writtenFrames)

            writtenFrames += silenceFrames + remainingFramesAfterOriginTrim
            if silenceFrames > 0 {
                totalSilenceFramesInserted += silenceFrames
                gapCorrectionCount += 1
            }
            if initialOffsetFrames > 0 {
                totalOverlapFramesDropped += initialOffsetFrames
                overlapDropCount += 1
            }

            return Plan(
                silenceFramesToPrepend: AVAudioFrameCount(clamping: silenceFrames),
                sourceFrameOffset: AVAudioFrameCount(clamping: initialOffsetFrames),
                framesToWrite: AVAudioFrameCount(clamping: remainingFramesAfterOriginTrim),
                droppedOverlapFrames: AVAudioFrameCount(clamping: initialOffsetFrames),
                totalWrittenFramesAfter: writtenFrames,
                endSecondsAfter: currentEndSeconds
            )
        }

        // 情况 B：负向重叠超出容忍阈值（effectiveStartSeconds < expectedEndSeconds - jitterTolerance）→ 丢弃重叠部分
        if !isFirstWrite && deltaSeconds < -jitterTolerance {
            let targetStartFrame = max(0, Int64((effectiveStartSeconds * sampleRate).rounded()))
            let overlapWithWritten = max(0, writtenFrames - targetStartFrame)

            if overlapWithWritten >= remainingFramesAfterOriginTrim {
                // 整包均落在已写入的时间区间内，全部丢弃
                let totalDropped = totalInputFrames
                totalOverlapFramesDropped += totalDropped
                overlapDropCount += 1
                return Plan(
                    silenceFramesToPrepend: 0,
                    sourceFrameOffset: frameCount,
                    framesToWrite: 0,
                    droppedOverlapFrames: frameCount,
                    totalWrittenFramesAfter: writtenFrames,
                    endSecondsAfter: currentEndSeconds
                )
            } else {
                // 部分重叠：跳过前部 overlapWithWritten 帧，仅写入后部新帧
                let finalOffset = initialOffsetFrames + overlapWithWritten
                let writeCount = totalInputFrames - finalOffset
                writtenFrames += writeCount
                totalOverlapFramesDropped += finalOffset
                overlapDropCount += 1

                return Plan(
                    silenceFramesToPrepend: 0,
                    sourceFrameOffset: AVAudioFrameCount(clamping: finalOffset),
                    framesToWrite: AVAudioFrameCount(clamping: writeCount),
                    droppedOverlapFrames: AVAudioFrameCount(clamping: finalOffset),
                    totalWrittenFramesAfter: writtenFrames,
                    endSecondsAfter: currentEndSeconds
                )
            }
        }

        // 情况 C：正常连续帧（抖动在 [-jitterTolerance, +gapThreshold] 范围内）→ 无缝拼接
        if initialOffsetFrames > 0 {
            totalOverlapFramesDropped += initialOffsetFrames
            overlapDropCount += 1
        }
        writtenFrames += remainingFramesAfterOriginTrim

        return Plan(
            silenceFramesToPrepend: 0,
            sourceFrameOffset: AVAudioFrameCount(clamping: initialOffsetFrames),
            framesToWrite: AVAudioFrameCount(clamping: remainingFramesAfterOriginTrim),
            droppedOverlapFrames: AVAudioFrameCount(clamping: initialOffsetFrames),
            totalWrittenFramesAfter: writtenFrames,
            endSecondsAfter: currentEndSeconds
        )
    }

    /// 使用宿主机时间戳（mach ticks）推进时间轴的便捷重载。
    /// - Parameters:
    ///   - hostTime: 当前 buffer 的宿主机时间（mach ticks）。
    ///   - sessionOrigin: 会话起点（mach ticks）。
    ///   - timeConverter: ticks 到秒的换算器。
    ///   - frameCount: 转换到目标采样率后的帧数。
    /// - Returns: 本次写入计划 `Plan`。
    public mutating func advance(
        hostTime: UInt64,
        sessionOrigin: UInt64,
        timeConverter: AudioHostTimeConverter,
        frameCount: AVAudioFrameCount
    ) -> Plan {
        let observed = timeConverter.secondsBetween(origin: sessionOrigin, target: hostTime)
        return advance(observedStartSeconds: observed, frameCount: frameCount)
    }
}
