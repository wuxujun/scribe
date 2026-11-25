import XCTest
import ScribeCore
import ScribeCoreTesting
@testable import ScribeSession

final class CrosstalkFilterTests: XCTestCase {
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

    // MARK: - 1. 文本归一化与相似度测试

    /// 验证中英文混杂、全半角、标点符号与大小写归一化
    func testTextNormalizationAndSimilarity() {
        let t1 = "Scribe 是一个 macOS 菜单栏应用，非常棒！"
        let t2 = "Ｓｃｒｉｂｅ 是 一个 macos 菜单栏应用，非常棒"
        let norm1 = TextNormalizer.normalize(t1)
        let norm2 = TextNormalizer.normalize(t2)
        XCTAssertEqual(norm1, "scribe是一个macos菜单栏应用非常棒")
        XCTAssertEqual(norm2, "scribe是一个macos菜单栏应用非常棒")

        let sim = TextNormalizer.similarity(t1, t2)
        XCTAssertEqual(sim, 1.0, accuracy: 0.001)

        // 中文标点与全角空格
        let ch1 = "你好，世界！这是一场【重要会议】……"
        let ch2 = "你好世界这是一场重要会议"
        XCTAssertEqual(TextNormalizer.normalize(ch1), TextNormalizer.normalize(ch2))
        XCTAssertEqual(TextNormalizer.similarity(ch1, ch2), 1.0, accuracy: 0.001)
    }

    // MARK: - 2. 完全重复与部分重复测试

    /// 验收 1：完全重复被丢弃，droppedCount 增加
    func testExactDuplicateDiscarded() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        // 远端先发出 final
        let remoteFinal = Segment(speaker: .remote, start: 1.0, end: 3.0, text: "今天天气真的很不错啊", isFinal: true)
        let remoteEmitted = await filter.process(.upsert(remoteFinal))
        XCTAssertEqual(remoteEmitted.count, 1)
        XCTAssertEqual(remoteEmitted.first?.segment?.text, "今天天气真的很不错啊")

        // 麦克风录到扬声器外放声音：时间重叠（start 偏移 0.1s）、内容完全相同
        let meFinal = Segment(speaker: .me, start: 1.1, end: 3.1, text: "今天天气真的很不错啊", isFinal: true)
        let meEmitted = await filter.process(.upsert(meFinal))

        // 命中串音：丢弃该 me final，droppedCount 变为 1
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 1)
        // 且输出为 .remove(meFinal.id)
        XCTAssertEqual(meEmitted.count, 1)
        XCTAssertEqual(meEmitted.first?.id, meFinal.id)
        if case .remove = meEmitted.first! {
            // 正确输出 remove
        } else {
            XCTFail("Expected .remove mutation")
        }
    }

    /// 验收 2a：部分重复且相似度高于阈值（默认 0.8）被丢弃
    func testPartialDuplicateAboveThresholdDiscarded() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let remoteFinal = Segment(speaker: .remote, start: 2.0, end: 5.0, text: "我们今天来讨论一下这个架构设计问题", isFinal: true)
        _ = await filter.process(.upsert(remoteFinal))

        // me 录到外放，末尾多了一个语气助词「吧」（18 个字中差 1 个字，相似度 17/18 = 0.944 >= 0.8）
        let meFinal = Segment(speaker: .me, start: 2.1, end: 5.1, text: "我们今天来讨论一下这个架构设计问题吧", isFinal: true)
        let meEmitted = await filter.process(.upsert(meFinal))

        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 1)
        XCTAssertEqual(meEmitted.count, 1)
        if case .remove = meEmitted.first! {} else {
            XCTFail("Expected .remove")
        }
    }

    /// 验收 2b：部分重复但相似度低于阈值（默认 0.8）保留放行
    func testPartialDuplicateBelowThresholdRetained() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let remoteFinal = Segment(speaker: .remote, start: 2.0, end: 5.0, text: "我们今天来讨论一下这个架构设计问题", isFinal: true)
        _ = await filter.process(.upsert(remoteFinal))

        // me 说了另一句话，虽有部分重叠字但整体相似度远低于 0.8
        let meFinal = Segment(speaker: .me, start: 2.1, end: 5.1, text: "我们明天来研究一下那个数据库优化方案", isFinal: true)
        _ = await filter.process(.upsert(meFinal))

        // 因为 remoteProgress 已经达到 5.0，而 me.end + 0.3 = 5.4，尚未跨越，所以暂时进入 pending
        // 当推进 remoteProgress 超过 5.4 时放行
        let rAdv = Segment(speaker: .remote, start: 5.1, end: 6.0, text: "继续说话", isFinal: true)
        let rAdvEmitted = await filter.process(.upsert(rAdv))

        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 0)
        // meFinal 在 rAdv 处理时被放行
        XCTAssertTrue(rAdvEmitted.contains(where: { $0.segment?.id == meFinal.id && $0.isFinal }))
    }

    /// 验收 3：完全不同内容保留放行
    func testCompletelyDifferentContentRetained() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let remoteFinal = Segment(speaker: .remote, start: 1.0, end: 3.0, text: "对方正在发言汇报进度", isFinal: true)
        _ = await filter.process(.upsert(remoteFinal))

        let meFinal = Segment(speaker: .me, start: 1.0, end: 2.5, text: "我在打字记录会议纪要", isFinal: true)
        let meEmitted = await filter.process(.upsert(meFinal))

        // remoteProgress 为 3.0 >= me.end(2.5) + 0.3(2.8)，直接确定不是串音，立即放行！
        XCTAssertEqual(meEmitted.count, 1)
        XCTAssertEqual(meEmitted.first?.segment?.id, meFinal.id)
        XCTAssertEqual(meEmitted.first?.segment?.text, "我在打字记录会议纪要")
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 0)
    }

    // MARK: - 3. 短句防误杀测试

    /// 验收 4：短句防误杀：归一化字符数小于 4（如「好的」「嗯」）不作判定，直接放行
    func testShortSentenceNotKilled() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let remoteFinal = Segment(speaker: .remote, start: 1.0, end: 1.8, text: "好的！", isFinal: true)
        _ = await filter.process(.upsert(remoteFinal))

        // me 也在该时间段回复了「好的」（归一化后长度 2 < 4）
        let meFinal = Segment(speaker: .me, start: 1.1, end: 1.9, text: "好的", isFinal: true)
        let meEmitted = await filter.process(.upsert(meFinal))

        // 绝不判定为串音，直接放行
        XCTAssertEqual(meEmitted.count, 1)
        XCTAssertEqual(meEmitted.first?.segment?.id, meFinal.id)
        XCTAssertEqual(meEmitted.first?.segment?.text, "好的")
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 0)

        // 单字「嗯」
        let meUh = Segment(speaker: .me, start: 2.0, end: 2.3, text: "嗯", isFinal: true)
        let uhEmitted = await filter.process(.upsert(meUh))
        XCTAssertEqual(uhEmitted.count, 1)
        XCTAssertEqual(uhEmitted.first?.segment?.text, "嗯")
    }

    // MARK: - 4. 时序容差与到达延迟测试

    /// 验收 5：remote 晚到 1 秒仍能正确识别并丢弃 me final
    func testRemoteDelayedByOneSecondDropsMe() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        // t=0s: 麦克风先产出 me final（start=2.0, end=4.0）
        let meFinal = Segment(speaker: .me, start: 2.0, end: 4.0, text: "扬声器漏进麦克风的声音", isFinal: true)
        let meEmitted = await filter.process(.upsert(meFinal))

        // 此时 remote 尚未推进到 4.3，me final 被短暂持有，返回空
        XCTAssertEqual(meEmitted.count, 0)

        // t=1.0s: 时钟推进 1 秒（未超过 maxHoldDuration 2.0s）
        clock.advance(by: .seconds(1))
        let tick1 = await filter.tick()
        XCTAssertEqual(tick1.count, 0)

        // remote final 迟到 1 秒才到达（start=1.9, end=4.1）
        let remoteFinal = Segment(speaker: .remote, start: 1.9, end: 4.1, text: "扬声器漏进麦克风的声音", isFinal: true)
        let remoteEmitted = await filter.process(.upsert(remoteFinal))

        // 匹配成功！meFinal 被判定为串音丢弃并发出 .remove
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 1)

        XCTAssertTrue(remoteEmitted.contains(where: {
            if case let .remove(id) = $0, id == meFinal.id { return true }
            return false
        }))
        XCTAssertTrue(remoteEmitted.contains(where: {
            if case let .upsert(s) = $0, s.id == remoteFinal.id { return true }
            return false
        }))
    }

    /// 验收 6：remote 一直不来时，me 在持有上限（默认 2 秒）后被强制放行
    func testRemoteNeverArrivesReleasesMeAfterMaxHold() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(
            configuration: CrosstalkFilterConfiguration(maxHoldDuration: 2.0),
            clock: clock
        )

        // t=0s: 送入 me final（没有 remote 音频）
        let meFinal = Segment(speaker: .me, start: 1.0, end: 3.0, text: "我自己说的一句很长的话语测试", isFinal: true)
        let initialEmitted = await filter.process(.upsert(meFinal))
        XCTAssertEqual(initialEmitted.count, 0) // 被短暂持有

        // t=1.0s: 未超时，依然持有
        clock.advance(by: .seconds(1))
        let tick1 = await filter.tick()
        XCTAssertEqual(tick1.count, 0)

        // t=2.1s: 超过 maxHoldDuration（2.0s）
        clock.advance(by: .milliseconds(1100))
        let tick2 = await filter.tick()

        // 强制放行！
        XCTAssertEqual(tick2.count, 1)
        XCTAssertEqual(tick2.first?.segment?.id, meFinal.id)
        XCTAssertEqual(tick2.first?.segment?.text, "我自己说的一句很长的话语测试")
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 0)
    }

    // MARK: - 5. volatile 草稿透传与撤销

    /// 验收 7：me 的 volatile 直接透传；若对应的 me final 被判为串音丢弃，输出 .remove(id)
    func testVolatilePassthroughAndRemoveOnFinalDrop() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let segmentId = UUID()
        let meVolatile1 = Segment(id: segmentId, speaker: .me, start: 1.0, end: 2.0, text: "外放草稿一", isFinal: false)
        let meVolatile2 = Segment(id: segmentId, speaker: .me, start: 1.0, end: 2.5, text: "外放草稿二", isFinal: false)

        // volatile 应立即透传
        let v1Out = await filter.process(.upsert(meVolatile1))
        XCTAssertEqual(v1Out.count, 1)
        XCTAssertEqual(v1Out.first?.segment?.text, "外放草稿一")
        XCTAssertFalse(v1Out.first!.isFinal)

        let v2Out = await filter.process(.upsert(meVolatile2))
        XCTAssertEqual(v2Out.count, 1)
        XCTAssertEqual(v2Out.first?.segment?.text, "外放草稿二")

        // 远端输出对应 final
        let remoteFinal = Segment(speaker: .remote, start: 0.9, end: 3.1, text: "外放草稿二定稿文本", isFinal: true)
        _ = await filter.process(.upsert(remoteFinal))

        // me final 到达
        let meFinal = Segment(id: segmentId, speaker: .me, start: 1.0, end: 3.0, text: "外放草稿二定稿文本", isFinal: true)
        let fOut = await filter.process(.upsert(meFinal))

        // 被判为串音，发出 .remove(segmentId)
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 1)
        XCTAssertEqual(fOut.count, 1)
        XCTAssertEqual(fOut.first, .remove(segmentId))
    }

    // MARK: - 6. 开关关闭直通

    /// 验收 8：开关关闭时（isEnabled == false）全部直通，不持有也不丢弃
    func testSwitchDisabledPassesThroughAll() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(
            configuration: CrosstalkFilterConfiguration(isEnabled: false),
            clock: clock
        )

        let remoteFinal = Segment(speaker: .remote, start: 1.0, end: 3.0, text: "完全相同的句子内容测试", isFinal: true)
        _ = await filter.process(.upsert(remoteFinal))

        let meFinal = Segment(speaker: .me, start: 1.0, end: 3.0, text: "完全相同的句子内容测试", isFinal: true)
        let meOut = await filter.process(.upsert(meFinal))

        // 直通：立即输出，droppedCount 为 0
        XCTAssertEqual(meOut.count, 1)
        XCTAssertEqual(meOut.first?.segment?.id, meFinal.id)
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 0)
    }

    // MARK: - 7. 轨道结束与流收尾

    /// 验收 9：remote 轨道结束时，立即放行所有待定 me 片段
    func testRemoteTrackFinishReleasesAllHeld() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let meFinal = Segment(speaker: .me, start: 1.0, end: 3.0, text: "待定的我方发言内容", isFinal: true)
        _ = await filter.process(.upsert(meFinal))

        // remote 结束
        let released = await filter.trackDidFinish(speaker: .remote)
        XCTAssertEqual(released.count, 1)
        XCTAssertEqual(released.first?.segment?.id, meFinal.id)
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 0)
    }

    /// 验收 10：finish 收尾时放行所有待定 me 片段
    func testFinishFlushesAllHeld() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let meFinal = Segment(speaker: .me, start: 1.0, end: 3.0, text: "待定的我方发言内容2", isFinal: true)
        _ = await filter.process(.upsert(meFinal))

        let flushed = await filter.finish()
        XCTAssertEqual(flushed.count, 1)
        XCTAssertEqual(flushed.first?.segment?.id, meFinal.id)
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 0)
    }

    // MARK: - 8. SessionManager 端到端集成

    /// 验收 11：SessionManager 接入 CrosstalkFilter，外放串音被有效剔除
    func testSessionManagerFullIntegrationWithCrosstalkDeduplication() async throws {
        // remote 先发出
        let remoteScript = [
            Segment(speaker: .remote, start: 1.0, end: 3.0, text: "会议对方正在发言", isFinal: true)
        ]
        // me 路外放录到相同的对方发言（串音）+ 我自己真实说的下一句
        let crosstalkMeId = UUID()
        let meScript = [
            Segment(id: crosstalkMeId, speaker: .me, start: 1.1, end: 3.1, text: "会议对方正在发言", isFinal: false),
            Segment(id: crosstalkMeId, speaker: .me, start: 1.1, end: 3.1, text: "会议对方正在发言", isFinal: true),
            Segment(speaker: .me, start: 3.5, end: 5.0, text: "我自己的真实发言内容", isFinal: true)
        ]

        let capture = MockCaptureService(script: [
            .remote(.silence(frames: 160, hostTime: 1)),
            .mic(.silence(frames: 160, hostTime: 2))
        ])
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me), script: meScript)
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote), script: remoteScript)

        let testClock = TestClock()
        let manager = SessionManager(
            captureService: capture,
            meTranscriber: me,
            remoteTranscriber: remote,
            clock: testClock
        )

        let mergedStream = await manager.mergedSegments
        let consumerTask = Task {
            try await self.collect(mergedStream) as [MergedSegmentMutation]
        }

        try await manager.start()
        try await manager.stop()

        let results = try await consumerTask.value

        // 串音 me 片段被丢弃，且发出了 .remove(crosstalkMeId)
        let droppedCount = await manager.crosstalkDroppedCount
        XCTAssertEqual(droppedCount, 1)

        // 检查最终结果包含：
        // 1. me volatile 草稿
        // 2. remote final
        // 3. .remove(crosstalkMeId) 撤销草稿
        // 4. me 真实的第二句 final
        XCTAssertTrue(results.contains(where: {
            if case let .remove(id) = $0, id == crosstalkMeId { return true }
            return false
        }))
        XCTAssertTrue(results.contains(where: {
            $0.segment?.text == "会议对方正在发言" && $0.segment?.speaker == .remote && $0.isFinal
        }))
        XCTAssertTrue(results.contains(where: {
            $0.segment?.text == "我自己的真实发言内容" && $0.segment?.speaker == .me && $0.isFinal
        }))
    }
}
