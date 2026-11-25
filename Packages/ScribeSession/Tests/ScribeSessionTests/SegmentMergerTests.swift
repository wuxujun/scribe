import XCTest
import ScribeCore
@testable import ScribeSession

final class SegmentMergerTests: XCTestCase {
    private struct TimeoutError: Error {}

    private func withTimeout<T: Sendable>(
        seconds: TimeInterval = 2.0,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimeoutError()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func collect<T: Sendable>(_ stream: AsyncStream<T>, timeoutSeconds: TimeInterval = 2.0) async throws -> [T] {
        try await withTimeout(seconds: timeoutSeconds) {
            var items: [T] = []
            for await item in stream {
                items.append(item)
            }
            return items
        }
    }

    /// 1. 乱序验收：remote 的 final 比 me 的 final 晚到，但 start 更早 → 输出按 start 排序。
    func testOutOfOrderSegmentsSortedByStart() async throws {
        let clock = TestClock()
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 1.0, maxHoldDuration: 5.0),
            clock: clock
        )

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        // me 先到达，start=3.0, end=4.0
        let meFinal = Segment(speaker: .me, start: 3.0, end: 4.0, text: "我说的后一句", isFinal: true)
        await merger.feed(meFinal)

        // remote 晚到达，start=1.0, end=2.0
        let remoteFinal = Segment(speaker: .remote, start: 1.0, end: 2.0, text: "对方说的前一句", isFinal: true)
        await merger.feed(remoteFinal)

        // 两路都结束
        await merger.trackDidFinish(speaker: .me)
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].segment?.speaker, .remote)
        XCTAssertEqual(results[0].segment?.text, "对方说的前一句")
        XCTAssertEqual(results[0].segment?.start, 1.0)

        XCTAssertEqual(results[1].segment?.speaker, .me)
        XCTAssertEqual(results[1].segment?.text, "我说的后一句")
        XCTAssertEqual(results[1].segment?.start, 3.0)
    }

    /// 2. 交叠验收：两路时间区间重叠的 final 都输出，顺序按 (start, speaker, id) 稳定。
    func testOverlappingFinalsOrderedDeterministically() async throws {
        let clock = TestClock()
        let merger = SegmentMerger(clock: clock)

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        let id1 = UUID()
        let id2 = UUID()
        // 同一 start=2.0，重叠时间
        let meSegment = Segment(id: id1, speaker: .me, start: 2.0, end: 3.5, text: "我的重叠句", isFinal: true)
        let remoteSegment = Segment(id: id2, speaker: .remote, start: 2.0, end: 3.8, text: "对方的重叠句", isFinal: true)

        // 以任意顺序送入
        await merger.feed(remoteSegment)
        await merger.feed(meSegment)

        await merger.trackDidFinish(speaker: .me)
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 2)
        // me < remote 稳定排序
        XCTAssertEqual(results[0].segment?.speaker, .me)
        XCTAssertEqual(results[0].segment?.id, id1)
        XCTAssertEqual(results[1].segment?.speaker, .remote)
        XCTAssertEqual(results[1].segment?.id, id2)
    }

    /// 3. 单路沉默验收：只有一路有输出时，final 在 silenceTimeout 后按时输出，不会无限等待另一路。
    func testSingleTrackSilenceEmitsAfterToleranceWindow() async throws {
        let clock = TestClock()
        // toleranceWindow = 1.0 秒, silenceTimeout = 1.0 秒
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 1.0, silenceTimeout: 1.0, maxHoldDuration: 5.0),
            clock: clock
        )

        var received: [MergedSegmentMutation] = []
        let stream = await merger.output
        let iterator = stream.makeAsyncIterator()

        // 仅 me 发送片段，remote 保持完全沉默
        let meSegment = Segment(speaker: .me, start: 0.5, end: 1.5, text: "单路说话", isFinal: true)
        await merger.feed(meSegment)

        // 此时由于 remote 尚未被判定沉默，final 停留在缓冲区
        let bufferedCountInitial = await merger.bufferedCount
        XCTAssertEqual(bufferedCountInitial, 1)

        // 推进时钟 0.5 秒（未达到 toleranceWindow 1.0 秒）
        clock.advance(by: .milliseconds(500))
        await merger.tick()
        let bufferedCountAfterHalf = await merger.bufferedCount
        XCTAssertEqual(bufferedCountAfterHalf, 1)

        // 推进时钟至 1.1 秒（超过 toleranceWindow），触发单路沉默判定
        clock.advance(by: .milliseconds(600))
        await merger.tick()

        // 此时已满足单路沉默条件，final 被按时输出
        let bufferedCountAfterWindow = await merger.bufferedCount
        XCTAssertEqual(bufferedCountAfterWindow, 0)

        // 结束合并器
        await merger.finish()

        var mutIterator = iterator
        while let item = await mutIterator.next() {
            received.append(item)
        }
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.segment?.text, "单路说话")
    }

    /// 4. volatile → final 验收：同 id 先 upsert volatile，再 upsert final；final 只输出一次。
    func testVolatileToFinalSameId() async throws {
        let clock = TestClock()
        let merger = SegmentMerger(clock: clock)

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        let segmentId = UUID()
        let v1 = Segment(id: segmentId, speaker: .remote, start: 0.1, end: 0.8, text: "草稿一", isFinal: false)
        let v2 = Segment(id: segmentId, speaker: .remote, start: 0.1, end: 1.2, text: "草稿一更新", isFinal: false)
        let f = Segment(id: segmentId, speaker: .remote, start: 0.1, end: 1.5, text: "草稿一最终确定", isFinal: true)

        // volatile 应该立即透传输出
        await merger.feed(v1)
        await merger.feed(v2)
        await merger.feed(f)

        await merger.trackDidFinish(speaker: .me)
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 3)

        // 前两次是 volatile
        XCTAssertEqual(results[0].segment?.id, segmentId)
        XCTAssertEqual(results[0].segment?.text, "草稿一")
        XCTAssertFalse(results[0].isFinal)

        XCTAssertEqual(results[1].segment?.id, segmentId)
        XCTAssertEqual(results[1].segment?.text, "草稿一更新")
        XCTAssertFalse(results[1].isFinal)

        // 第三次是 final
        XCTAssertEqual(results[2].segment?.id, segmentId)
        XCTAssertEqual(results[2].segment?.text, "草稿一最终确定")
        XCTAssertTrue(results[2].isFinal)
    }

    /// 5. 迟到验收：超过窗口的迟到 final 仍会输出，lateCount 增加。
    func testLateFinalSegmentEmitsDirectlyAndIncrementsLateCount() async throws {
        let clock = TestClock()
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 0.5, maxHoldDuration: 2.0),
            clock: clock
        )

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        // 先送入 start=5.0 并触发输出
        let seg1 = Segment(speaker: .me, start: 5.0, end: 6.0, text: "片段5.0", isFinal: true)
        await merger.feed(seg1)

        // 推进时钟让 seg1 超过 maxHoldDuration 输出
        clock.advance(by: .seconds(3))
        await merger.tick()

        let lastStart = await merger.lastEmittedFinalStart
        XCTAssertEqual(lastStart, 5.0)

        // 现在送入 start=2.0（迟到：早于已输出的最后一个 final 的 start 5.0）
        let lateSeg = Segment(speaker: .remote, start: 2.0, end: 3.0, text: "迟到片段2.0", isFinal: true)
        await merger.feed(lateSeg)

        let lateCount = await merger.lateCount
        XCTAssertEqual(lateCount, 1)

        await merger.trackDidFinish(speaker: .me)
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].segment?.text, "片段5.0")
        XCTAssertEqual(results[1].segment?.text, "迟到片段2.0")
    }

    /// 6. maxHoldDuration 验收：推进测试时钟超过该时长，缓冲中的 final 被强制输出。
    func testMaxHoldDurationForcesOutput() async throws {
        let clock = TestClock()
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 10.0, maxHoldDuration: 5.0),
            clock: clock
        )

        let seg = Segment(speaker: .me, start: 1.0, end: 2.0, text: "滞留测试", isFinal: true)
        await merger.feed(seg)

        // 尚未超过 maxHoldDuration
        clock.advance(by: .seconds(3))
        await merger.tick()
        var count = await merger.bufferedCount
        XCTAssertEqual(count, 1)

        // 推进时钟至 5.1 秒（超过 maxHoldDuration 5.0 秒）
        clock.advance(by: .milliseconds(2100))
        await merger.tick()

        count = await merger.bufferedCount
        XCTAssertEqual(count, 0)

        await merger.finish()
        let results = try await collect(merger.output)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].segment?.text, "滞留测试")
    }

    /// 7. 结束冲刷验收：两路流结束后，缓冲全部按序输出，mergedSegments 正常结束。
    func testEndFlushFlushesAllAndFinishesStream() async throws {
        let clock = TestClock()
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 10.0, maxHoldDuration: 20.0),
            clock: clock
        )

        let s1 = Segment(speaker: .me, start: 3.0, end: 4.0, text: "句子3", isFinal: true)
        let s2 = Segment(speaker: .remote, start: 1.0, end: 2.0, text: "句子1", isFinal: true)
        let s3 = Segment(speaker: .me, start: 2.0, end: 2.5, text: "句子2", isFinal: true)

        await merger.feed(s1)
        await merger.feed(s2)
        await merger.feed(s3)

        // 未结束前全部在缓冲中
        let beforeFinishCount = await merger.bufferedCount
        XCTAssertEqual(beforeFinishCount, 3)

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        // 两路均结束
        await merger.trackDidFinish(speaker: .me)
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results.map { $0.segment!.text }, ["句子1", "句子2", "句子3"])
    }

    /// 8. 单路出错验收：一路以错误结束，另一路继续合并，最终正常结束。
    func testSingleTrackErrorContinuesOtherTrackAndFinishesNormally() async throws {
        let clock = TestClock()
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 1.0, maxHoldDuration: 5.0),
            clock: clock
        )

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        // me 出错结束
        await merger.trackDidFail(speaker: .me, error: ScribeError.deviceUnavailable("mic failed"))

        // remote 仍然正常产出
        let r1 = Segment(speaker: .remote, start: 0.5, end: 1.5, text: "对方单路1", isFinal: true)
        let r2 = Segment(speaker: .remote, start: 1.6, end: 2.5, text: "对方单路2", isFinal: true)
        await merger.feed(r1)
        await merger.feed(r2)

        // remote 正常结束
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].segment?.text, "对方单路1")
        XCTAssertEqual(results[1].segment?.text, "对方单路2")
    }

    /// 9. 缓冲有界验收：超出最大缓冲数量强制输出最旧的，不丢 final。
    func testBufferOverflowProtection() async throws {
        let clock = TestClock()
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 100.0, maxHoldDuration: 100.0, maxBufferSize: 3),
            clock: clock
        )

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        // 送入 4 条 final
        let s1 = Segment(speaker: .me, start: 1.0, end: 2.0, text: "s1", isFinal: true)
        let s2 = Segment(speaker: .me, start: 2.0, end: 3.0, text: "s2", isFinal: true)
        let s3 = Segment(speaker: .me, start: 3.0, end: 4.0, text: "s3", isFinal: true)
        let s4 = Segment(speaker: .me, start: 4.0, end: 5.0, text: "s4", isFinal: true)

        await merger.feed(s1)
        await merger.feed(s2)
        await merger.feed(s3)
        // 达到 3 条
        var count = await merger.bufferedCount
        XCTAssertEqual(count, 3)

        // 送入第 4 条，触发溢出保护，s1 强制被输出
        await merger.feed(s4)
        count = await merger.bufferedCount
        XCTAssertEqual(count, 3)

        await merger.trackDidFinish(speaker: .me)
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 4)
        XCTAssertEqual(results.map { $0.segment!.text }, ["s1", "s2", "s3", "s4"])
    }

    /// 10. 重复 final 去重验收：相同 id 的 final 重复到达，在缓冲中更新为最新版本。
    func testDeduplicationOfSameIdFinal() async throws {
        let clock = TestClock()
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 10.0, maxHoldDuration: 10.0),
            clock: clock
        )

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        let id = UUID()
        let f1 = Segment(id: id, speaker: .me, start: 1.0, end: 2.0, text: "初始版本", isFinal: true)
        let f2 = Segment(id: id, speaker: .me, start: 1.0, end: 2.0, text: "校正版本", isFinal: true)

        await merger.feed(f1)
        var count = await merger.bufferedCount
        XCTAssertEqual(count, 1)

        await merger.feed(f2)
        count = await merger.bufferedCount
        XCTAssertEqual(count, 1) // 保持 1 条，原位替换

        await merger.trackDidFinish(speaker: .me)
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].segment?.text, "校正版本")
    }

    /// 11. 过滤器扩展点验收（C-3 预留扩展）：可拦截或修改即将输出的片段变更。
    func testMergedSegmentFilterExtensionPoint() async throws {
        struct DropRemoteFilter: MergedSegmentFilter {
            func filter(_ mutation: MergedSegmentMutation) async -> MergedSegmentMutation? {
                if mutation.segment?.speaker == .remote {
                    return nil // 丢弃所有 remote
                }
                return mutation
            }
        }

        let clock = TestClock()
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 0.1, maxHoldDuration: 0.2),
            filter: DropRemoteFilter(),
            clock: clock
        )

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        let meSeg = Segment(speaker: .me, start: 1.0, end: 2.0, text: "我说的", isFinal: true)
        let remoteSeg = Segment(speaker: .remote, start: 0.5, end: 1.5, text: "对方说的（被过滤）", isFinal: true)

        await merger.feed(meSeg)
        await merger.feed(remoteSeg)

        await merger.trackDidFinish(speaker: .me)
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].segment?.speaker, .me)
        XCTAssertEqual(results[0].segment?.text, "我说的")
    }

    /// 12. C-2 后续第 1 条验收：Whisper 每 3 秒切块输出 final（无 volatile），默认 silenceTimeout 4.0 秒下不会被提前判为沉默，另一路的 final 不会被提前输出，两路合并后 lateCount 为 0。
    func testThreeSecondFinalsDoNotTriggerPrematureSilenceAndLateCountIsZero() async throws {
        let clock = TestClock()
        // 默认 silenceTimeout 为 4.0 秒，toleranceWindow 为 1.5 秒
        let merger = SegmentMerger(
            configuration: SegmentMergerConfiguration(toleranceWindow: 1.5, silenceTimeout: 4.0, maxHoldDuration: 10.0),
            clock: clock
        )

        let consumerTask = Task {
            try await self.collect(merger.output)
        }

        // t=0s: remote 产出第一个 3 秒 chunk [0.0, 3.0]
        let r1 = Segment(speaker: .remote, start: 0.0, end: 3.0, text: "对方第一句", isFinal: true)
        await merger.feed(r1)

        // t=1.0s: me 产出 [2.0, 2.5]
        clock.advance(by: .seconds(1))
        let m1 = Segment(speaker: .me, start: 2.0, end: 2.5, text: "我的一句插话", isFinal: true)
        await merger.feed(m1)

        // t=2.0s: 距离 remote 上次活跃过去 2.0 秒（< silenceTimeout 4.0 秒），remote 未被判为沉默！
        // me 片段（start=2.0）不应被提前强制输出
        clock.advance(by: .seconds(1))
        await merger.tick()

        let bufferedCountAt2s = await merger.bufferedCount
        // r1 与 m1 均仍在缓冲中
        XCTAssertGreaterThanOrEqual(bufferedCountAt2s, 1)

        // t=3.0s: remote 经过 3 秒推理后产出下一个 chunk，假设由于滑动窗口重叠，第二个 chunk 的 start 为 1.8（晚于 r1，但早于 m1）
        clock.advance(by: .seconds(1))
        let r2 = Segment(speaker: .remote, start: 1.8, end: 4.5, text: "对方第二句", isFinal: true)
        await merger.feed(r2)

        // 验证此时 lateCount 仍为 0！因为 m1 没有被提前错误输出
        let lateCount = await merger.lateCount
        XCTAssertEqual(lateCount, 0)

        await merger.trackDidFinish(speaker: .me)
        await merger.trackDidFinish(speaker: .remote)

        let results = try await consumerTask.value
        XCTAssertEqual(results.count, 3)
        // 排序严格按 start：r1(0.0) -> r2(1.8) -> m1(2.0)
        XCTAssertEqual(results[0].segment?.text, "对方第一句")
        XCTAssertEqual(results[1].segment?.text, "对方第二句")
        XCTAssertEqual(results[2].segment?.text, "我的一句插话")
    }
}
