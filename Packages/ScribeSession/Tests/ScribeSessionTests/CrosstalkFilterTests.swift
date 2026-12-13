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

    /// 验收 4：短句防误杀：归一化字符数小于 4（如「好的」「嗯」）不误杀，正常放行
    func testShortSentenceNotKilled() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let remoteFinal = Segment(speaker: .remote, start: 1.0, end: 1.8, text: "好的！", isFinal: true)
        _ = await filter.process(.upsert(remoteFinal))

        // me 也在该时间段回复了「好的」（归一化后长度 2，remote 长度 < 4，不判串音）
        let meFinal = Segment(speaker: .me, start: 1.1, end: 1.9, text: "好的", isFinal: true)
        let meEmitted = await filter.process(.upsert(meFinal))
        let flushed = await filter.finish()
        let allOut = meEmitted + flushed

        // 绝不判定为串音，最终放行
        XCTAssertTrue(allOut.contains(where: { $0.segment?.id == meFinal.id && $0.segment?.text == "好的" }))
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 0)

        // 单字「嗯」（长度 <= 1 立即放行）
        let filter2 = CrosstalkFilter(clock: clock)
        let meUh = Segment(speaker: .me, start: 2.0, end: 2.3, text: "嗯", isFinal: true)
        let uhEmitted = await filter2.process(.upsert(meUh))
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

    // MARK: - 9. R-C4 串音片段包含匹配与回归样本

    func testPartialSimilarityAndCompactSubsequence() {
        let remote = "现在基地在黑龙江 ，他动不动原来都是什么上万人的大型兵工厂专门生产炮弹的子弹的是吧很多起名叫和平厂对不对是吧那么这个改制后"
        let me = "黑人动不动原来都是上万人的发型电动场专门是有点炮弹的其他是吧都起比较和平对不对"
        let partial = TextNormalizer.partialSimilarity(me, in: remote)
        XCTAssertGreaterThanOrEqual(partial, 0.55)

        // isCompactSubsequence 跨度 <= 2 * count
        let chars = Array("等政治格局的重要力量")
        XCTAssertTrue(TextNormalizer.isCompactSubsequence(Array("政治局"), in: chars[0..<chars.count]))
        // 跨度过大（> 6）应返回 false
        let sparse = Array("政abcdef治局")
        XCTAssertFalse(TextNormalizer.isCompactSubsequence(Array("政治局"), in: sparse[0..<sparse.count]))
    }

    func testShortSegmentMatchedAgainstRemoteVolatileAndSingleCharPassthrough() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        // 长度 <= 1 直接放行
        let remoteFinal = Segment(speaker: .remote, start: 1.0, end: 5.0, text: "今天天气嗯确实不错", isFinal: true)
        _ = await filter.process(.upsert(remoteFinal))
        let oneChar = Segment(speaker: .me, start: 2.0, end: 2.5, text: "嗯", isFinal: true)
        let oneOut = await filter.process(.upsert(oneChar))
        XCTAssertEqual(oneOut.count, 1)
        XCTAssertEqual(oneOut.first?.segment?.text, "嗯")

        // 2–3 字短片段命中 remoteVolatiles
        let remoteVol = Segment(speaker: .remote, start: 10.0, end: 20.0, text: "等政治格局的重要力量可以说他们是时代催生的", isFinal: false)
        _ = await filter.process(.upsert(remoteVol))
        let meShort = Segment(speaker: .me, start: 10.2, end: 13.0, text: "政治局", isFinal: true)
        let shortOut = await filter.process(.upsert(meShort))
        XCTAssertEqual(shortOut, [.remove(meShort.id)])
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 1)
    }

    func testRemoteProgressOnlyAdvancesOnRemoteFinal() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        // me final 先到达 (1.0...3.0)
        let meFinal = Segment(speaker: .me, start: 1.0, end: 3.0, text: "我方需要等待远端定稿的发言", isFinal: true)
        let mOut = await filter.process(.upsert(meFinal))
        XCTAssertEqual(mOut.count, 0)

        // remote volatile 到达 (3.5...5.0)，不应推进 remoteProgress 导致 meFinal 提前放行
        let remoteVol = Segment(speaker: .remote, start: 3.5, end: 5.0, text: "远端正在说话的草稿", isFinal: false)
        let vOut = await filter.process(.upsert(remoteVol))
        XCTAssertEqual(vOut.count, 1)
        XCTAssertEqual(vOut.first?.segment?.id, remoteVol.id)

        // remote final 到达 (3.5...5.0)，此时 remoteProgress 推进到 5.0 >= 3.0 + 0.3，放行 meFinal
        let remoteFinal = Segment(id: remoteVol.id, speaker: .remote, start: 3.5, end: 5.0, text: "远端正在说话的草稿", isFinal: true)
        let fOut = await filter.process(.upsert(remoteFinal))
        XCTAssertTrue(fOut.contains(where: { $0.segment?.id == meFinal.id && $0.isFinal }))
    }

    /// R-C4 回归样本：会话 A
    func testRegressionSessionA() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let remote1 = Segment(
            speaker: .remote,
            start: 3.7,
            end: 17.4,
            text: "等政治格局的重要力量可以说他们是时代催生的政治新生代未必有元老和红二代的背景或者说背景并不明显",
            isFinal: true
        )
        _ = await filter.process(.upsert(remote1))

        let me1 = Segment(speaker: .me, start: 3.9, end: 7.7, text: "政治局", isFinal: true)
        let out1 = await filter.process(.upsert(me1))
        XCTAssertEqual(out1, [.remove(me1.id)])

        let me2 = Segment(speaker: .me, start: 7.7, end: 16.9, text: "据说他们是时代行的政治新生未必则原", isFinal: true)
        let out2 = await filter.process(.upsert(me2))
        XCTAssertEqual(out2, [.remove(me2.id)])

        let me3 = Segment(speaker: .me, start: 21.6, end: 29.9, text: "那个工作流程一些转到 EXR以后的话都要到你这里就是", isFinal: true)
        let out3 = await filter.process(.upsert(me3))
        XCTAssertEqual(out3.count, 0) // 等待 remoteProgress 推进

        // 推进 remoteProgress 越过 29.9 + 0.3，或者 finish 放行
        let flushed = await filter.finish()
        XCTAssertEqual(flushed.count, 1)
        XCTAssertEqual(flushed.first?.segment?.id, me3.id)

        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 2)
    }

    /// R-C4 回归样本：会话 B
    func testRegressionSessionB() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let remote1 = Segment(
            speaker: .remote,
            start: 6.1,
            end: 15.9,
            text: "专门卖坦克呀 ，大炮呀 ，这个朋友们应该知道在现在的东北再辽宁。",
            isFinal: true
        )
        _ = await filter.process(.upsert(remote1))

        let me1 = Segment(
            speaker: .me,
            start: 6.2,
            end: 15.0,
            text: "专门买坦克呀大炮呀这个我们应该知道在现在的东北大赛",
            isFinal: true
        )
        let out1 = await filter.process(.upsert(me1))
        XCTAssertEqual(out1, [.remove(me1.id)])

        let meGreeting1 = Segment(speaker: .me, start: 18.0, end: 19.0, text: "喂喂", isFinal: true)
        _ = await filter.process(.upsert(meGreeting1))
        let meGreeting2 = Segment(speaker: .me, start: 20.0, end: 21.5, text: "好的你好。", isFinal: true)
        _ = await filter.process(.upsert(meGreeting2))

        let remote2 = Segment(
            speaker: .remote,
            start: 27.9,
            end: 42.1,
            text: "现在基地在黑龙江 ，他动不动原来都是什么上万人的大型兵工厂专门生产炮弹的子弹的是吧很多起名叫和平厂对不对是吧那么这个改制后",
            isFinal: true
        )
        let r2Out = await filter.process(.upsert(remote2))
        // remote2 推进了 remoteProgress 到 42.1，meGreeting1 和 meGreeting2 均应被保留放行
        XCTAssertTrue(r2Out.contains(where: { $0.segment?.id == meGreeting1.id && $0.isFinal }))
        XCTAssertTrue(r2Out.contains(where: { $0.segment?.id == meGreeting2.id && $0.isFinal }))

        let me2 = Segment(
            speaker: .me,
            start: 27.6,
            end: 39.7,
            text: "黑人动不动原来都是上万人的发型电动场专门是有点炮弹的其他是吧都起比较和平对不对",
            isFinal: true
        )
        let out2 = await filter.process(.upsert(me2))
        XCTAssertEqual(out2, [.remove(me2.id)])

        let me3 = Segment(speaker: .me, start: 39.7, end: 44.6, text: "这个改制后", isFinal: true)
        let out3 = await filter.process(.upsert(me3))
        XCTAssertEqual(out3, [.remove(me3.id)])

        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 3)
    }

    // MARK: - 10. R-C5 串音事后撤回与 volatile 预判

    func testRegressionR_C5_RetractionWithRealTranscript() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let remote1 = Segment(
            speaker: .remote,
            start: 59.2,
            end: 80.1,
            text: "人你都有一个基本常识不管配哪个行业比比方说呃可能在这个古代的某一个时候你知道地球绕着太阳转这基本上是你作为一个公民应该基本如果不知道你就会很很可笑对吧我为什么觉得这个量子力学这事儿可以一聊呢",
            isFinal: true
        )
        _ = await filter.process(.upsert(remote1))

        let meRetained1 = Segment(
            speaker: .me,
            start: 67.3,
            end: 76.0,
            text: "你地着这几位呢是一个应该我觉得对不对",
            isFinal: true
        )
        let outRetained1 = await filter.process(.upsert(meRetained1))
        XCTAssertEqual(outRetained1.count, 1)
        XCTAssertEqual(outRetained1.first?.segment?.id, meRetained1.id)

        let meRetained2 = Segment(
            speaker: .me,
            start: 93.6,
            end: 100.7,
            text: "有点乱。好的 ，我知道不起。",
            isFinal: true
        )
        _ = await filter.process(.upsert(meRetained2))

        let meGreeting1 = Segment(speaker: .me, start: 101.0, end: 102.0, text: "喂喂喂喂", isFinal: true)
        _ = await filter.process(.upsert(meGreeting1))
        let meGreeting2 = Segment(speaker: .me, start: 102.5, end: 103.5, text: "你好", isFinal: true)
        _ = await filter.process(.upsert(meGreeting2))

        // me 113.7-124.6 先到达并因超时放行
        let meCrosstalk = Segment(
            speaker: .me,
            start: 113.7,
            end: 124.6,
            text: "从小学到高毕业的时候基础教育刚好讲到 19世纪",
            isFinal: true
        )
        let crosstalkInitial = await filter.process(.upsert(meCrosstalk))
        XCTAssertEqual(crosstalkInitial.count, 0)

        clock.advance(by: .seconds(5))
        let timeoutReleased = await filter.tick()
        XCTAssertTrue(timeoutReleased.contains(where: { $0.segment?.id == meCrosstalk.id && $0.isFinal }))
        XCTAssertTrue(timeoutReleased.contains(where: { $0.segment?.id == meRetained2.id && $0.isFinal }))
        XCTAssertTrue(timeoutReleased.contains(where: { $0.segment?.id == meGreeting1.id && $0.isFinal }))
        XCTAssertTrue(timeoutReleased.contains(where: { $0.segment?.id == meGreeting2.id && $0.isFinal }))

        // 随后 remote2 到达，事后撤回 meCrosstalk
        let remote2 = Segment(
            speaker: .remote,
            start: 95.2,
            end: 130.3,
            text: "曹老师一般会说第一句是什么不是这样。就是你可以想起来像我们这个知识结构 ，我们已经形成了大量的谬有物也好或者叫那种偏见。嗯。就是我们自以为的那种东西其实都是错掉的。其实是这样的 ，就这个设及到我们国家的基础教育就是从小学到初中到高中其实我们看一下到我们高中毕业的时候。我们基础教育就是刚好讲到 19世纪末 20世纪初那一会儿的这个科学发现然后把之前的后有这个 200多年的断代对 200多年",
            isFinal: true
        )
        let r2Out = await filter.process(.upsert(remote2))
        XCTAssertTrue(r2Out.contains(.remove(meCrosstalk.id)))
        XCTAssertFalse(r2Out.contains(.remove(meRetained2.id)))
        XCTAssertFalse(r2Out.contains(.remove(meGreeting1.id)))
        XCTAssertFalse(r2Out.contains(.remove(meGreeting2.id)))

        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 1)
    }

    func testRetractionWithinWindowLate20s() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let me = Segment(speaker: .me, start: 10.0, end: 14.0, text: "这是一段被超时放行的串音测试文本", isFinal: true)
        _ = await filter.process(.upsert(me))

        clock.advance(by: .seconds(5))
        let released = await filter.tick()
        XCTAssertEqual(released.first?.segment?.id, me.id)

        // 晚 20s 到达（在 40s 窗口内）
        clock.advance(by: .seconds(20))
        let remote = Segment(speaker: .remote, start: 9.8, end: 14.2, text: "这是一段被超时放行的串音测试文本内容", isFinal: true)
        let rOut = await filter.process(.upsert(remote))

        XCTAssertTrue(rOut.contains(.remove(me.id)))
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 1)
    }

    func testNoRetractionOutsideWindow() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let me = Segment(speaker: .me, start: 10.0, end: 14.0, text: "这是一段超过撤回窗口的文本内容", isFinal: true)
        _ = await filter.process(.upsert(me))

        clock.advance(by: .seconds(5))
        _ = await filter.tick()

        // 超过 40s 窗口
        clock.advance(by: .seconds(45))
        let remote = Segment(speaker: .remote, start: 9.8, end: 14.2, text: "这是一段超过撤回窗口的文本内容", isFinal: true)
        let rOut = await filter.process(.upsert(remote))

        XCTAssertFalse(rOut.contains(.remove(me.id)))
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 0)
    }

    func testDuplicateRemoteDoesNotEmitDuplicateRemove() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let me = Segment(speaker: .me, start: 10.0, end: 14.0, text: "防止重复撤回的串音测试片段", isFinal: true)
        _ = await filter.process(.upsert(me))

        clock.advance(by: .seconds(5))
        _ = await filter.tick()

        let remote1 = Segment(speaker: .remote, start: 9.8, end: 14.2, text: "防止重复撤回的串音测试片段", isFinal: true)
        let out1 = await filter.process(.upsert(remote1))
        XCTAssertEqual(out1.filter { $0 == .remove(me.id) }.count, 1)

        // 第二个重叠的 remote final 到达，不得再次发出 .remove(me.id)
        let remote2 = Segment(speaker: .remote, start: 9.9, end: 14.3, text: "防止重复撤回的串音测试片段补充", isFinal: true)
        let out2 = await filter.process(.upsert(remote2))
        XCTAssertEqual(out2.filter { $0 == .remove(me.id) }.count, 0)
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 1)
    }

    func testVolatilePrecheckDropsBeforeTimeoutRelease() async {
        let clock = TestClock()
        let filter = CrosstalkFilter(clock: clock)

        let remoteVol = Segment(
            speaker: .remote,
            start: 10.0,
            end: 20.0,
            text: "今天我们来讨论一下这个项目的整体架构设计方案与后续排期",
            isFinal: false
        )
        _ = await filter.process(.upsert(remoteVol))

        let me = Segment(
            speaker: .me,
            start: 12.0,
            end: 16.0,
            text: "讨论一下这个项目的整体架构设计方案",
            isFinal: true
        )
        let initOut = await filter.process(.upsert(me))
        XCTAssertEqual(initOut.count, 0)

        // 达到 maxHoldDuration，触发 volatile_partial 预判直接丢弃，不放行 upsert
        clock.advance(by: .seconds(5))
        let tickOut = await filter.tick()
        XCTAssertEqual(tickOut, [.remove(me.id)])
        let dropped = await filter.droppedCount
        XCTAssertEqual(dropped, 1)
    }
}
