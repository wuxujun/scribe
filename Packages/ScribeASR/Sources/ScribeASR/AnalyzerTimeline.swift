import CoreMedia
import Foundation

/// 为 `SpeechAnalyzer` 计算严格单调、无重叠音频时间轴的纯值类型。
///
/// ### macOS 26 SDK `AnalyzerInput.bufferStartTime` 行为说明
/// 根据 MacOSX 26.2 SDK (`Speech.framework`) 官方文档：
/// - `AnalyzerInput(buffer:bufferStartTime:)` 明确要求新输入的音频不得与先前输入重叠或早于先前输入；
/// - 当 `bufferStartTime == nil` 时，`SpeechAnalyzer` 将该 buffer 视为紧接在上一 buffer 之后
///   （若为首个 buffer 则从时间 0 开始），按实际样本数无缝拼接；
/// - 当输入音频经过 `AVAudioConverter` 重采样（含 priming 延迟）或存在采集回调抖动（实测麦克风抖动最大约 48 ms）时，
///   逐 buffer 按采集 `hostTime` 传入 `bufferStartTime` 极易产生毫秒级重叠或倒退，从而触发分析器失败。
///
/// ### 本类型的时间轴策略
/// 1. **首个 buffer**：使用相对 `sessionOrigin` 的起始时间（夹紧至 `>= 0`）作为初始锚点，并返回非 `nil` 的 `bufferStartTime`；
/// 2. **后续连续 buffer**：默认按已送入的精确整数样本数（`Int64`）累加，返回 `bufferStartTime = nil`，
///    交由 `SpeechAnalyzer` 按样本连续推进；同时使用整数帧计数避免 1 小时以上长会话的浮点累计漂移；
/// 3. **重新定位（Reanchor）**：仅当观测到的 `hostTime` 相对时间比累加结束时间晚出超过 `reanchorThreshold`（默认 0.2 秒，
///    例如暂停/恢复或上游丢弃音频）时，才重新锚定并返回新的 `bufferStartTime`。
///    新锚点经向上取整到 `timescale` 刻度，保证 `newStart >= currentEnd`（只允许正向间隙，绝不重叠或倒退）。
public struct AnalyzerTimeline: Sendable, Equatable {
    /// 单次推进时间轴的计算结果。
    public struct Step: Sendable, Equatable {
        /// 本 buffer 在时间轴上的起始时间（秒，相对 sessionOrigin）。
        public let startSeconds: TimeInterval
        /// 本 buffer 在时间轴上的结束时间（秒，相对 sessionOrigin）。
        public let endSeconds: TimeInterval
        /// 应传给 `AnalyzerInput(buffer:bufferStartTime:)` 的起始时间；
        /// 连续模式下为 `nil`，首包或重新定位时为非 `nil` 的 `CMTime`。
        public let bufferStartTime: CMTime?
        /// 本次推进是否触发了重新定位（不含首个 buffer 的初始锚定）。
        public let didReanchor: Bool
        /// 若触发重新定位，产生的正向间隙时长（秒）；否则为 0。
        public let gapSeconds: TimeInterval

        public init(
            startSeconds: TimeInterval,
            endSeconds: TimeInterval,
            bufferStartTime: CMTime?,
            didReanchor: Bool,
            gapSeconds: TimeInterval
        ) {
            self.startSeconds = startSeconds
            self.endSeconds = endSeconds
            self.bufferStartTime = bufferStartTime
            self.didReanchor = didReanchor
            self.gapSeconds = gapSeconds
        }
    }

    /// 触发重新定位的最小正向间隙阈值（秒），默认 0.2 秒。
    public let reanchorThreshold: TimeInterval

    /// 生成 `CMTime` 时使用的 timescale，默认微秒级（1_000_000）。
    public let timescale: CMTimeScale

    /// 已发生时间轴重新定位的次数（不含首个 buffer 的初始锚定）。
    public private(set) var reanchorCount: Int = 0

    /// 累计已送入的总样本帧数。
    public private(set) var totalFrames: Int64 = 0

    /// 是否已完成首个 buffer 的初始锚定。
    public private(set) var isAnchored: Bool = false

    private var anchorSeconds: TimeInterval = 0
    private var framesSinceAnchor: Int64 = 0
    private var activeSampleRate: Double = 0

    /// 当前时间轴已累加到的结束时间（秒）。
    public var currentEndSeconds: TimeInterval {
        guard isAnchored, activeSampleRate > 0 else { return anchorSeconds }
        return anchorSeconds + Double(framesSinceAnchor) / activeSampleRate
    }

    /// 创建时间轴状态机。
    /// - Parameters:
    ///   - reanchorThreshold: 触发重新定位的最小正向时间跳变阈值（秒），默认 `0.2`。
    ///   - timescale: 构造 `CMTime` 的时间刻度，默认 `1_000_000`（1 微秒精度）。
    public init(
        reanchorThreshold: TimeInterval = 0.2,
        timescale: CMTimeScale = 1_000_000
    ) {
        self.reanchorThreshold = max(0, reanchorThreshold)
        self.timescale = max(1, timescale)
    }

    /// 推进时间轴，计算当前 buffer 的起始/结束时间及 `AnalyzerInput.bufferStartTime`。
    /// - Parameters:
    ///   - observedStartSeconds: 采集端观测到的相对 `sessionOrigin` 起始秒数（可为负，内部夹紧到 `>= 0`）。
    ///   - frameCount: 转换后实际送入分析器的音频帧数。
    ///   - sampleRate: 转换后音频的采样率（Hz）。
    /// - Returns: 本次推进的 `Step` 决策。
    public mutating func advance(
        observedStartSeconds: TimeInterval,
        frameCount: Int,
        sampleRate: Double
    ) -> Step {
        let clampedObserved = max(0, observedStartSeconds)
        let safeFrames = max(0, frameCount)
        let safeRate = sampleRate > 0 ? sampleRate : (activeSampleRate > 0 ? activeSampleRate : 16_000)

        // 首次锚定
        if !isAnchored {
            let cmStart = makeCeilingCMTime(seconds: clampedObserved)
            let startSec = cmStart.seconds
            anchorSeconds = startSec
            activeSampleRate = safeRate
            framesSinceAnchor = Int64(safeFrames)
            totalFrames += Int64(safeFrames)
            isAnchored = true

            let endSec = currentEndSeconds
            return Step(
                startSeconds: startSec,
                endSeconds: endSec,
                bufferStartTime: cmStart,
                didReanchor: false,
                gapSeconds: 0
            )
        }

        let expectedStart = currentEndSeconds

        // 空帧不改变连续状态，也不触发重定位
        if safeFrames == 0 {
            return Step(
                startSeconds: expectedStart,
                endSeconds: expectedStart,
                bufferStartTime: nil,
                didReanchor: false,
                gapSeconds: 0
            )
        }

        let gap = clampedObserved - expectedStart
        if gap > reanchorThreshold {
            // 正向跳变超过阈值：重新锚定，向上取整确保 CMTime 绝不小于 expectedStart
            let candidateStart = max(expectedStart, clampedObserved)
            var cmStart = makeCeilingCMTime(seconds: candidateStart)
            if cmStart.seconds < expectedStart {
                cmStart = CMTime(value: cmStart.value + 1, timescale: timescale)
            }
            let newStart = cmStart.seconds
            let actualGap = max(0, newStart - expectedStart)

            anchorSeconds = newStart
            activeSampleRate = safeRate
            framesSinceAnchor = Int64(safeFrames)
            totalFrames += Int64(safeFrames)
            reanchorCount += 1

            let endSec = currentEndSeconds
            return Step(
                startSeconds: newStart,
                endSeconds: endSec,
                bufferStartTime: cmStart,
                didReanchor: true,
                gapSeconds: actualGap
            )
        }

        // 连续模式：若采样率发生变化则折叠当前锚点后按新采样率累计
        if abs(safeRate - activeSampleRate) > 1e-6 {
            anchorSeconds = expectedStart
            framesSinceAnchor = 0
            activeSampleRate = safeRate
        }

        framesSinceAnchor += Int64(safeFrames)
        totalFrames += Int64(safeFrames)
        let endSec = currentEndSeconds

        return Step(
            startSeconds: expectedStart,
            endSeconds: endSec,
            bufferStartTime: nil,
            didReanchor: false,
            gapSeconds: 0
        )
    }

    /// 使用主机时间戳（mach ticks）推进时间轴的便捷重载。
    /// - Parameters:
    ///   - hostTime: 本 buffer 的主机时间（mach ticks）。
    ///   - sessionOrigin: 会话起点（mach ticks）。
    ///   - timeConverter: ticks 到秒的换算器。
    ///   - frameCount: 转换后的音频帧数。
    ///   - sampleRate: 转换后的采样率（Hz）。
    /// - Returns: 本次推进的 `Step` 决策。
    public mutating func advance(
        hostTime: UInt64,
        sessionOrigin: UInt64,
        timeConverter: TimeConverter,
        frameCount: Int,
        sampleRate: Double
    ) -> Step {
        let observed = timeConverter.secondsBetween(origin: sessionOrigin, target: hostTime)
        return advance(
            observedStartSeconds: observed,
            frameCount: frameCount,
            sampleRate: sampleRate
        )
    }

    /// 将秒数向上取整到 `timescale` 整数刻度，避免浮点舍入导致时间倒退。
    private func makeCeilingCMTime(seconds: TimeInterval) -> CMTime {
        let clamped = max(0, seconds)
        let scaled = ceil(clamped * Double(timescale))
        let value = Int64(min(scaled, Double(Int64.max - 1)))
        return CMTime(value: value, timescale: timescale)
    }
}
