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
/// ### 设计目标（任务 D-6b 修订，对齐 `ScribeASR.AnalyzerTimeline` / KI-5）
/// `Docs/capture-notes.md` 实测记录麦克风回调抖动最大约 48 ms。若逐 buffer 按 20 ms 阈值依据 `hostTime` 裁剪或补静音，
/// 正常连续音频会被反复「裁剪真实样本 + 插入静音」，造成 `.m4a` 断字与咔哒声（click/pop）。
///
/// 因此本状态机采用**首包锚定 + 后续按样本数连续拼接 + 大间隙重定位 + 极端漂移兜底**策略：
/// 1. **首个有效 buffer 相对 `sessionOrigin` 定位**：
///    - 早于 `sessionOrigin`（`t < 0`）的部分先裁剪掉（若整包均在 `t < 0` 则整包丢弃，等待下一个有效包完成首包定位）；
///    - 晚于 `sessionOrigin`（`t > 0`）时前置补齐 `round(t * sampleRate)` 帧静音，保证单路晚启动（如 remote 晚 0.15 s）精确对齐；
/// 2. **后续 buffer 默认按已写入样本数连续拼接**：
///    - 完成首包定位后，默认按精确整数帧计数 `writtenFrames: Int64` 无缝追加，不因 `hostTime` 回调抖动（如 ±50 ms）插入静音或丢弃样本；
/// 3. **正向大间隙重新定位（Reanchor）**：
///    - 仅当观测时间比当前已写末尾 `currentEndSeconds` 晚出超过 `reanchorThreshold`（默认 `0.2 s`，可配置，如暂停/恢复或上游丢弃）时，
///      才重新定位并补齐 `round(delta * sampleRate)` 帧静音，同时 `reanchorCount += 1`；
/// 4. **负向偏差（偏早）保护与时钟漂移兜底（Drift Limit）**：
///    - 当 `observedStartSeconds < currentEndSeconds` 时，一律不因常规抖动裁剪真实样本、不倒退，仅更新 `maxNegativeDriftSeconds` 偏差统计；
///    - 仅当偏早幅度超过 `driftLimit`（默认 `0.5 s`，可配置，即 `currentEndSeconds - observedStartSeconds > driftLimit`）时才触发重叠裁剪，
///      并通过 `Plan.didTriggerDriftTrim` 通知调用方记录限频日志（`privacy: .public`）。这是对极端时钟漂移或重复包的兜底，正常录制不应触发；
/// 5. **可观测性指标**：
///    - 统计重新定位次数 `reanchorCount`、最大正偏差 `maxPositiveDriftSeconds`（`>= 0`）、最大负偏差 `maxNegativeDriftSeconds`（`<= 0`）。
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
        /// 本次推进是否触发了重新定位补静音（不含首个 buffer 的初始晚启动补静音）。
        public let didReanchor: Bool
        /// 本次推进是否因累计偏早超过 `driftLimit` 触发了兜底裁剪（供调用方记录限频日志）。
        public let didTriggerDriftTrim: Bool
        /// 本次观测到的时间偏差 `observedStartSeconds - expectedEndSeconds`（秒；正值表示偏晚，负值表示偏早）。
        public let observedDriftSeconds: TimeInterval

        public init(
            silenceFramesToPrepend: AVAudioFrameCount,
            sourceFrameOffset: AVAudioFrameCount,
            framesToWrite: AVAudioFrameCount,
            droppedOverlapFrames: AVAudioFrameCount,
            totalWrittenFramesAfter: Int64,
            endSecondsAfter: TimeInterval,
            didReanchor: Bool = false,
            didTriggerDriftTrim: Bool = false,
            observedDriftSeconds: TimeInterval = 0
        ) {
            self.silenceFramesToPrepend = silenceFramesToPrepend
            self.sourceFrameOffset = sourceFrameOffset
            self.framesToWrite = framesToWrite
            self.droppedOverlapFrames = droppedOverlapFrames
            self.totalWrittenFramesAfter = totalWrittenFramesAfter
            self.endSecondsAfter = endSecondsAfter
            self.didReanchor = didReanchor
            self.didTriggerDriftTrim = didTriggerDriftTrim
            self.observedDriftSeconds = observedDriftSeconds
        }
    }

    /// 默认触发重新定位的正向间隙阈值（0.2 秒）。
    public static let defaultReanchorThreshold: TimeInterval = 0.2
    /// 默认触发兜底裁剪的负向累计偏早上限（0.5 秒）。
    public static let defaultDriftLimit: TimeInterval = 0.5

    /// 目标文件采样率（Hz），默认 `16_000`。
    public let sampleRate: Double
    /// 后续连续包触发重新定位并补静音的正向间隙阈值（秒），默认 `0.2`（200 ms）。
    public let reanchorThreshold: TimeInterval
    /// 后续连续包触发兜底裁剪的累计偏早上限（秒），默认 `0.5`（500 ms）。
    public let driftLimit: TimeInterval

    /// 兼容属性：等同于 `reanchorThreshold`。
    public var gapThreshold: TimeInterval { reanchorThreshold }
    /// 兼容属性：等同于 `driftLimit`。
    public var jitterTolerance: TimeInterval { driftLimit }

    /// 是否已完成首个有效 buffer 的初始锚定。
    public private(set) var isAnchored: Bool = false
    /// 当前轨道已写入文件的总样本帧数（含静音帧与实际音频帧）。
    public private(set) var writtenFrames: Int64 = 0
    /// 累计已补充的静音总帧数（含首包晚启动静音与后续重定位静音）。
    public private(set) var totalSilenceFramesInserted: Int64 = 0
    /// 累计已丢弃的重叠或早于起点总帧数。
    public private(set) var totalOverlapFramesDropped: Int64 = 0
    /// 后续包因超过 `reanchorThreshold` 触发重新定位的次数（不含首包初始定位）。
    public private(set) var reanchorCount: Int = 0
    /// 触发正向间隙补静音的总次数（含首包晚启动补静音与后续重定位）。
    public private(set) var gapCorrectionCount: Int = 0
    /// 触发裁剪（首包早于起点或后续超过 `driftLimit` 兜底裁剪）的次数。
    public private(set) var overlapDropCount: Int = 0
    /// 后续包因累计偏早超过 `driftLimit` 触发兜底裁剪的次数。
    public private(set) var driftTrimCount: Int = 0
    /// 观测到的最大正向时间偏差（秒，`>= 0`，即 `max(0, observedStart - expectedEnd)`）。
    public private(set) var maxPositiveDriftSeconds: TimeInterval = 0
    /// 观测到的最大负向时间偏差（秒，`<= 0`，即 `min(0, observedStart - expectedEnd)`，越负表示偏早越多）。
    public private(set) var maxNegativeDriftSeconds: TimeInterval = 0

    /// 当前已写入音频对应的文件时长（秒，相对 `sessionOrigin`）。
    public var currentEndSeconds: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(writtenFrames) / sampleRate
    }

    /// 创建音频归档时间轴状态机。
    /// - Parameters:
    ///   - sampleRate: 文件采样率（Hz），默认 `16_000`。
    ///   - reanchorThreshold: 后续包触发重新定位补静音的最小正向间隙（秒），默认 `0.2`（200 ms）。
    ///   - driftLimit: 后续包触发兜底裁剪的最小负向偏早阈值（秒），默认 `0.5`（500 ms）。
    public init(
        sampleRate: Double = 16_000,
        reanchorThreshold: TimeInterval = AudioArchiveTimeline.defaultReanchorThreshold,
        driftLimit: TimeInterval = AudioArchiveTimeline.defaultDriftLimit
    ) {
        self.sampleRate = max(1, sampleRate)
        self.reanchorThreshold = max(0, reanchorThreshold)
        self.driftLimit = max(0, driftLimit)
    }

    /// 兼容旧参数名的初始化方法（将 `gapThreshold` 映射为 `reanchorThreshold`，`jitterTolerance` 映射为 `driftLimit`）。
    public init(
        sampleRate: Double = 16_000,
        gapThreshold: TimeInterval,
        jitterTolerance: TimeInterval
    ) {
        self.init(
            sampleRate: sampleRate,
            reanchorThreshold: gapThreshold,
            driftLimit: jitterTolerance
        )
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

        // MARK: 1. 首个有效 buffer：按 hostTime 相对 sessionOrigin 定位
        if !isAnchored {
            var effectiveStartSeconds = observedStartSeconds
            var initialOffsetFrames: Int64 = 0

            // 早于 sessionOrigin (t < 0) 的部分裁掉
            if effectiveStartSeconds < 0 {
                let framesBeforeOrigin = Int64((-effectiveStartSeconds * sampleRate).rounded())
                if framesBeforeOrigin >= totalInputFrames {
                    // 整包都在 sessionOrigin 之前：全部裁掉，保持 !isAnchored 等待下一个包定位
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

            let remainingFrames = totalInputFrames - initialOffsetFrames
            // 晚于 sessionOrigin (t > 0) 则补静音（精确到帧，保证单路晚启动对齐）
            let silenceFrames = max(0, Int64((effectiveStartSeconds * sampleRate).rounded()))

            writtenFrames = silenceFrames + remainingFrames
            isAnchored = true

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
                framesToWrite: AVAudioFrameCount(clamping: remainingFrames),
                droppedOverlapFrames: AVAudioFrameCount(clamping: initialOffsetFrames),
                totalWrittenFramesAfter: writtenFrames,
                endSecondsAfter: currentEndSeconds,
                didReanchor: false,
                didTriggerDriftTrim: false,
                observedDriftSeconds: 0
            )
        }

        // MARK: 2. 后续 buffer：记录相对当前累加末尾的偏差统计
        let expectedEndSeconds = currentEndSeconds
        let deltaSeconds = observedStartSeconds - expectedEndSeconds
        if deltaSeconds > maxPositiveDriftSeconds {
            maxPositiveDriftSeconds = deltaSeconds
        }
        if deltaSeconds < maxNegativeDriftSeconds {
            maxNegativeDriftSeconds = deltaSeconds
        }

        // MARK: 3. 正向大间隙（deltaSeconds > reanchorThreshold）：重新定位并补静音（暂停、上游丢弃）
        if deltaSeconds > reanchorThreshold {
            let targetStartFrame = max(writtenFrames, Int64((observedStartSeconds * sampleRate).rounded()))
            let silenceFrames = max(0, targetStartFrame - writtenFrames)

            writtenFrames += silenceFrames + totalInputFrames
            reanchorCount += 1
            if silenceFrames > 0 {
                totalSilenceFramesInserted += silenceFrames
                gapCorrectionCount += 1
            }

            return Plan(
                silenceFramesToPrepend: AVAudioFrameCount(clamping: silenceFrames),
                sourceFrameOffset: 0,
                framesToWrite: frameCount,
                droppedOverlapFrames: 0,
                totalWrittenFramesAfter: writtenFrames,
                endSecondsAfter: currentEndSeconds,
                didReanchor: true,
                didTriggerDriftTrim: false,
                observedDriftSeconds: deltaSeconds
            )
        }

        // MARK: 4. 负向偏早超过 driftLimit（deltaSeconds < -driftLimit）：时钟漂移兜底裁剪
        if deltaSeconds < -driftLimit {
            let targetStartFrame = max(0, Int64((observedStartSeconds * sampleRate).rounded()))
            let overlapWithWritten = max(0, writtenFrames - targetStartFrame)

            driftTrimCount += 1
            overlapDropCount += 1

            if overlapWithWritten >= totalInputFrames {
                // 整包均落在已写入区间内，全部裁剪丢弃
                totalOverlapFramesDropped += totalInputFrames
                return Plan(
                    silenceFramesToPrepend: 0,
                    sourceFrameOffset: frameCount,
                    framesToWrite: 0,
                    droppedOverlapFrames: frameCount,
                    totalWrittenFramesAfter: writtenFrames,
                    endSecondsAfter: currentEndSeconds,
                    didReanchor: false,
                    didTriggerDriftTrim: true,
                    observedDriftSeconds: deltaSeconds
                )
            } else {
                // 部分重叠：裁剪前部 overlapWithWritten 帧，仅写入尾部新增帧
                let writeCount = totalInputFrames - overlapWithWritten
                writtenFrames += writeCount
                totalOverlapFramesDropped += overlapWithWritten

                return Plan(
                    silenceFramesToPrepend: 0,
                    sourceFrameOffset: AVAudioFrameCount(clamping: overlapWithWritten),
                    framesToWrite: AVAudioFrameCount(clamping: writeCount),
                    droppedOverlapFrames: AVAudioFrameCount(clamping: overlapWithWritten),
                    totalWrittenFramesAfter: writtenFrames,
                    endSecondsAfter: currentEndSeconds,
                    didReanchor: false,
                    didTriggerDriftTrim: true,
                    observedDriftSeconds: deltaSeconds
                )
            }
        }

        // MARK: 5. 默认连续模式（[-driftLimit, +reanchorThreshold] 内）：按已写入样本数无缝拼接
        writtenFrames += totalInputFrames

        return Plan(
            silenceFramesToPrepend: 0,
            sourceFrameOffset: 0,
            framesToWrite: frameCount,
            droppedOverlapFrames: 0,
            totalWrittenFramesAfter: writtenFrames,
            endSecondsAfter: currentEndSeconds,
            didReanchor: false,
            didTriggerDriftTrim: false,
            observedDriftSeconds: deltaSeconds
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
