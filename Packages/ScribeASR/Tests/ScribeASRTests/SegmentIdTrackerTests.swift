import Foundation
import ScribeCore
import XCTest
@testable import ScribeASR

final class SegmentIdTrackerTests: XCTestCase {
    func testSingleSentenceVolatileToFinalSharesId() {
        let tracker = SegmentIdTracker()

        // 1. 第一次 volatile 草稿
        let v1 = Segment(id: UUID(), speaker: .me, start: 0.0, end: 1.0, text: "你好", isFinal: false)
        let outV1 = tracker.assignStableIds(to: [v1], isFinal: false)
        XCTAssertEqual(outV1.count, 1)
        let id1 = outV1[0].id
        XCTAssertFalse(outV1[0].isFinal)

        // 2. 第二次 volatile 草稿（延伸）
        let v2 = Segment(id: UUID(), speaker: .me, start: 0.0, end: 2.0, text: "你好，请问今天", isFinal: false)
        let outV2 = tracker.assignStableIds(to: [v2], isFinal: false)
        XCTAssertEqual(outV2.count, 1)
        XCTAssertEqual(outV2[0].id, id1, "同一句话的后续 volatile 应共享稳定 id")
        XCTAssertFalse(outV2[0].isFinal)

        // 3. 最终 final 确认
        let f = Segment(id: UUID(), speaker: .me, start: 0.0, end: 3.0, text: "你好，请问今天有什么事？", isFinal: true)
        let outF = tracker.assignStableIds(to: [f], isFinal: true, lastFinalEnd: 3.0)
        XCTAssertEqual(outF.count, 1)
        XCTAssertEqual(outF[0].id, id1, "最终 final 应继承 volatile 的稳定 id")
        XCTAssertTrue(outF[0].isFinal)

        // 4. final 确认后，该 id 绝不再以 volatile 输出
        XCTAssertTrue(tracker.finalizedIdSet.contains(id1))
        let vNext = Segment(id: UUID(), speaker: .me, start: 3.5, end: 4.5, text: "你好，新的句子", isFinal: false)
        let outVNext = tracker.assignStableIds(to: [vNext], isFinal: false)
        XCTAssertEqual(outVNext.count, 1)
        XCTAssertNotEqual(outVNext[0].id, id1, "已 final 确认的 id 不得再次分配给 volatile")
    }

    func testTemporalProximityFallbackWhenPrefixModifiedByModel() {
        let tracker = SegmentIdTracker()

        // volatile: "他说了"
        let v = Segment(id: UUID(), speaker: .me, start: 1.0, end: 2.0, text: "他说了", isFinal: false)
        let outV = tracker.assignStableIds(to: [v], isFinal: false)
        let id = outV[0].id

        // final 时模型修正句首字: "她说了完整的话"（时间区间高度吻合，start 相同）
        let f = Segment(id: UUID(), speaker: .me, start: 1.0, end: 3.0, text: "她说了完整的话", isFinal: true)
        let outF = tracker.assignStableIds(to: [f], isFinal: true, lastFinalEnd: 3.0)
        XCTAssertEqual(outF[0].id, id, "句首微调但在极接近时间槽应延续同一 id")
    }

    func testCrossWindowUnfinalizedDraftRetention() {
        let tracker = SegmentIdTracker()

        // 窗口 1 末尾产生 volatile，延伸到了 4.8s
        let v1 = Segment(id: UUID(), speaker: .me, start: 4.2, end: 4.8, text: "跨窗句子讨论", isFinal: false)
        let outV1 = tracker.assignStableIds(to: [v1], isFinal: false)
        let crossId = outV1[0].id

        // 窗口 1 结束时，final 片段只确认到了 4.0s（跨窗草稿未被本次 final 覆盖）
        let f1 = Segment(id: UUID(), speaker: .me, start: 0.0, end: 4.0, text: "前置完整句子", isFinal: true)
        _ = tracker.assignStableIds(to: [f1], isFinal: true, lastFinalEnd: 4.0)

        // 验证：由于 v1 的 end(4.8) > lastFinalEnd(4.0)，v1 作为活跃草稿被保留
        XCTAssertEqual(tracker.activeDraftCount, 1)

        // 窗口 2 步进后，candidate 继续补充完整句子
        let f2 = Segment(id: UUID(), speaker: .me, start: 4.2, end: 6.0, text: "跨窗句子讨论新技术发展", isFinal: true)
        let outF2 = tracker.assignStableIds(to: [f2], isFinal: true, lastFinalEnd: 6.0)

        XCTAssertEqual(outF2[0].id, crossId, "跨窗口未确认句子的 final 应延续前窗草稿的同一 id")
        XCTAssertEqual(tracker.activeDraftCount, 0, "final 后活跃草稿应清空")
    }

    func testDiscardedVolatileCleanedUpWhenBeforeLastFinalEnd() {
        let tracker = SegmentIdTracker()

        // 产生了一个 volatile，区间为 1.0s ~ 2.0s
        let v = Segment(id: UUID(), speaker: .me, start: 1.0, end: 2.0, text: "被模型后续丢弃的杂音", isFinal: false)
        _ = tracker.assignStableIds(to: [v], isFinal: false)
        XCTAssertEqual(tracker.activeDraftCount, 1)

        // 最终该窗口没有产出任何包含该杂音的 final，且 final 的 end 已经推进到了 3.0s
        let f = Segment(id: UUID(), speaker: .me, start: 2.2, end: 3.0, text: "真正的正文", isFinal: true)
        _ = tracker.assignStableIds(to: [f], isFinal: true, lastFinalEnd: 3.0)

        // 验证：未确认的杂音草稿（end 2.0 <= 3.0）已被引擎注销，不再遗留活跃草稿
        XCTAssertEqual(tracker.activeDraftCount, 0)
    }
}
