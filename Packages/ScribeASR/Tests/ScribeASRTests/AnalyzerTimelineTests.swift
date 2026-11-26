import CoreMedia
import Foundation
import XCTest
@testable import ScribeASR

final class AnalyzerTimelineTests: XCTestCase {
    /// 连续输入：时间严格单调递增、首尾无缝衔接无重叠，仅首个 buffer 带 bufferStartTime，后续均为 nil。
    func testContiguousInputIsStrictlyMonotonicWithoutOverlap() {
        var timeline = AnalyzerTimeline(reanchorThreshold: 0.2)
        let sampleRate = 16_000.0
        let frameCount = 320 // 20 ms
        let initialOffset = 0.08 // 80 ms

        var previousEnd: TimeInterval = 0
        for i in 0..<200 {
            let observed = initialOffset + Double(i) * 0.02
            let step = timeline.advance(
                observedStartSeconds: observed,
                frameCount: frameCount,
                sampleRate: sampleRate
            )

            if i == 0 {
                XCTAssertNotNil(step.bufferStartTime, "首个 buffer 应携带相对 sessionOrigin 的 bufferStartTime")
                XCTAssertEqual(step.startSeconds, initialOffset, accuracy: 1e-5)
                XCTAssertFalse(step.didReanchor)
            } else {
                XCTAssertNil(step.bufferStartTime, "连续 buffer 应传 nil 交由 SpeechAnalyzer 按样本无缝衔接")
                XCTAssertEqual(step.startSeconds, previousEnd, accuracy: 1e-12, "连续输入不得产生重叠或意外间隙")
                XCTAssertGreaterThanOrEqual(step.startSeconds, previousEnd)
                XCTAssertFalse(step.didReanchor)
            }

            XCTAssertGreaterThan(step.endSeconds, step.startSeconds)
            previousEnd = step.endSeconds
        }

        XCTAssertEqual(timeline.reanchorCount, 0)
        XCTAssertEqual(timeline.totalFrames, Int64(200 * frameCount))
        XCTAssertEqual(timeline.currentEndSeconds, initialOffset + 4.0, accuracy: 1e-5)
    }

    /// 带 ±50 ms 抖动的 hostTime 不触发重定位，且不产生任何重叠或倒退。
    func testHostTimeJitterWithin50msDoesNotCauseOverlapOrReanchor() {
        var timeline = AnalyzerTimeline(reanchorThreshold: 0.2)
        let sampleRate = 16_000.0
        let frameCount = 320 // 20 ms

        // 构造包含 ±50 ms 剧烈抖动（甚至相邻包时间戳倒退）的观测序列
        let jitters: [TimeInterval] = [
            0.0, -0.048, +0.050, -0.035, +0.049, -0.050, +0.020, -0.045, +0.048, -0.010
        ]

        var previousEnd: TimeInterval = -1
        for i in 0..<500 {
            let nominal = 0.1 + Double(i) * 0.02
            let jitter = jitters[i % jitters.count]
            let step = timeline.advance(
                observedStartSeconds: nominal + jitter,
                frameCount: frameCount,
                sampleRate: sampleRate
            )

            if i > 0 {
                XCTAssertGreaterThanOrEqual(step.startSeconds, previousEnd, "第 \(i) 包不得早于上一包结束时间")
                XCTAssertEqual(step.startSeconds, previousEnd, accuracy: 1e-12)
                XCTAssertNil(step.bufferStartTime)
                XCTAssertFalse(step.didReanchor)
            }
            previousEnd = step.endSeconds
        }

        XCTAssertEqual(timeline.reanchorCount, 0)
    }

    /// 长间隙（暂停 3 秒后恢复）：正确触发重新定位，产生正向间隙且绝不重叠，之后恢复连续模式。
    func testLongPauseReanchorsCorrectlyAndResumesContiguousMode() {
        var timeline = AnalyzerTimeline(reanchorThreshold: 0.2)
        let sampleRate = 16_000.0
        let frameCount = 320 // 20 ms

        // 暂停前：输入 1 秒（50 包）
        var lastEnd: TimeInterval = 0
        for i in 0..<50 {
            let step = timeline.advance(
                observedStartSeconds: Double(i) * 0.02,
                frameCount: frameCount,
                sampleRate: sampleRate
            )
            lastEnd = step.endSeconds
        }
        XCTAssertEqual(lastEnd, 1.0, accuracy: 1e-6)
        XCTAssertEqual(timeline.reanchorCount, 0)

        // 暂停 3 秒：下一包在 t = 4.0s 到达
        let resumedStep = timeline.advance(
            observedStartSeconds: 4.0,
            frameCount: frameCount,
            sampleRate: sampleRate
        )
        XCTAssertTrue(resumedStep.didReanchor)
        XCTAssertNotNil(resumedStep.bufferStartTime)
        XCTAssertGreaterThanOrEqual(resumedStep.startSeconds, lastEnd)
        XCTAssertEqual(resumedStep.startSeconds, 4.0, accuracy: 1e-5)
        XCTAssertEqual(resumedStep.gapSeconds, 3.0, accuracy: 1e-5)
        XCTAssertEqual(resumedStep.bufferStartTime!.seconds, resumedStep.startSeconds, accuracy: 1e-9)
        XCTAssertEqual(timeline.reanchorCount, 1)

        // 恢复后的下一包应回到连续模式（bufferStartTime == nil）
        let afterResume = timeline.advance(
            observedStartSeconds: 4.02,
            frameCount: frameCount,
            sampleRate: sampleRate
        )
        XCTAssertFalse(afterResume.didReanchor)
        XCTAssertNil(afterResume.bufferStartTime)
        XCTAssertEqual(afterResume.startSeconds, resumedStep.endSeconds, accuracy: 1e-12)
        XCTAssertEqual(timeline.reanchorCount, 1)
    }

    /// 上游丢弃造成的间隙：只产生正向间隙，绝不产生重叠；多次丢包累计统计 reanchorCount。
    func testUpstreamDropsProduceGapsOnlyNeverOverlap() {
        var timeline = AnalyzerTimeline(reanchorThreshold: 0.2)
        let sampleRate = 16_000.0
        let frameCount = 320 // 20 ms

        var previousEnd: TimeInterval = 0
        // 模拟：0.0s..0.4s 连续 → 丢 0.5s → 0.9s..1.3s 连续 → 丢 0.35s → 1.65s..2.05s 连续
        let part1: [TimeInterval] = (0..<20).map { Double($0) * 0.02 }
        let part2: [TimeInterval] = (0..<20).map { 0.90 + Double($0) * 0.02 }
        let part3: [TimeInterval] = (0..<20).map { 1.65 + Double($0) * 0.02 }
        let observedStarts: [TimeInterval] = part1 + part2 + part3

        for (idx, observed) in observedStarts.enumerated() {
            let step = timeline.advance(
                observedStartSeconds: observed,
                frameCount: frameCount,
                sampleRate: sampleRate
            )
            if idx > 0 {
                XCTAssertGreaterThanOrEqual(step.startSeconds, previousEnd, "索引 \(idx) 不得重叠")
            }
            if step.didReanchor {
                XCTAssertNotNil(step.bufferStartTime)
                XCTAssertGreaterThanOrEqual(step.bufferStartTime!.seconds, previousEnd)
                XCTAssertGreaterThan(step.gapSeconds, 0.2)
            }
            previousEnd = step.endSeconds
        }

        XCTAssertEqual(timeline.reanchorCount, 2)
    }

    /// 负相对时间（早于 sessionOrigin）与后续倒退时间：夹紧到 >= 0 且绝不倒退。
    func testNegativeAndBackwardObservedTimesNeverOverlap() {
        var timeline = AnalyzerTimeline(reanchorThreshold: 0.2)
        let first = timeline.advance(observedStartSeconds: -0.15, frameCount: 320, sampleRate: 16_000)
        XCTAssertEqual(first.startSeconds, 0.0, accuracy: 1e-9)
        XCTAssertEqual(first.bufferStartTime?.seconds ?? -1, 0.0, accuracy: 1e-9)

        let second = timeline.advance(observedStartSeconds: -0.05, frameCount: 320, sampleRate: 16_000)
        XCTAssertEqual(second.startSeconds, first.endSeconds, accuracy: 1e-12)
        XCTAssertNil(second.bufferStartTime)
        XCTAssertFalse(second.didReanchor)
        XCTAssertEqual(timeline.reanchorCount, 0)
    }

    /// 累计 1 小时误差有界（16 kHz 与 48 kHz 连续 180,000 包，误差远小于 1 ms）。
    func testOneHourAccumulationErrorIsBounded() {
        // 16 kHz, 20 ms/包, 180,000 包 = 3600.0 s
        var timeline16k = AnalyzerTimeline(reanchorThreshold: 0.2)
        let frames16k = 320
        let count = 180_000
        for i in 0..<count {
            _ = timeline16k.advance(
                observedStartSeconds: Double(i) * 0.02,
                frameCount: frames16k,
                sampleRate: 16_000.0
            )
        }
        let error16k = abs(timeline16k.currentEndSeconds - 3600.0)
        XCTAssertLessThan(error16k, 1e-6, "1 小时 16kHz 累计误差应小于 1 微秒，实际为 \(error16k)s")
        XCTAssertEqual(timeline16k.reanchorCount, 0)
        XCTAssertEqual(timeline16k.totalFrames, Int64(count * frames16k))

        // 48 kHz, 512 帧/包（模拟麦克风原生帧长，含非整数毫秒周期），1 小时 = 337,500 包 = 172,800,000 帧 = 3600.0 s
        var timeline48k = AnalyzerTimeline(reanchorThreshold: 0.2)
        let frames48k = 512
        let count48k = 337_500
        for i in 0..<count48k {
            _ = timeline48k.advance(
                observedStartSeconds: Double(i) * (512.0 / 48_000.0),
                frameCount: frames48k,
                sampleRate: 48_000.0
            )
        }
        let error48k = abs(timeline48k.currentEndSeconds - 3600.0)
        XCTAssertLessThan(error48k, 1e-6, "1 小时 48kHz 非整毫秒包累计误差应小于 1 微秒，实际为 \(error48k)s")
        XCTAssertEqual(timeline48k.reanchorCount, 0)
    }

    /// 使用 mach ticks + TimeConverter 重载正确工作。
    func testHostTimeConvenienceOverload() {
        let converter = TimeConverter(numer: 1, denom: 1) // 1 tick = 1 ns
        let origin: UInt64 = 10_000_000_000 // 10 s
        var timeline = AnalyzerTimeline(reanchorThreshold: 0.2)

        let step0 = timeline.advance(
            hostTime: origin + 100_000_000, // +0.1s
            sessionOrigin: origin,
            timeConverter: converter,
            frameCount: 320,
            sampleRate: 16_000
        )
        XCTAssertEqual(step0.startSeconds, 0.1, accuracy: 1e-5)
        XCTAssertNotNil(step0.bufferStartTime)

        // 模拟 1.5s 暂停
        let step1 = timeline.advance(
            hostTime: origin + 1_620_000_000, // +1.62s
            sessionOrigin: origin,
            timeConverter: converter,
            frameCount: 320,
            sampleRate: 16_000
        )
        XCTAssertTrue(step1.didReanchor)
        XCTAssertEqual(step1.startSeconds, 1.62, accuracy: 1e-5)
        XCTAssertEqual(timeline.reanchorCount, 1)
    }
}
