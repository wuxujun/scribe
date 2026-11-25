import Foundation
@testable import Scribe
import ScribeCore
import ScribeSession
import SwiftUI
import XCTest

@MainActor
final class SubtitleViewModelTests: XCTestCase {

    /// 验证 upsert 操作新增片段。
    func testUpsertInsertsNewSegment() {
        let vm = SubtitleViewModel(maxSegmentsCount: 10)
        XCTAssertTrue(vm.segments.isEmpty)

        let segment = Segment(
            id: UUID(),
            speaker: .remote,
            start: 1.0,
            end: 2.5,
            text: "第一句话",
            isFinal: false
        )

        vm.handleMutation(.upsert(segment))

        XCTAssertEqual(vm.segments.count, 1)
        XCTAssertEqual(vm.segments.first?.text, "第一句话")
        XCTAssertFalse(vm.segments.first?.isFinal ?? true)
    }

    /// 验证 volatile → final 原位更新（稳定 id，不重复追加）。
    func testUpsertUpdatesVolatileDraftInPlace() {
        let vm = SubtitleViewModel(maxSegmentsCount: 10)
        let sharedID = UUID()

        let draft1 = Segment(id: sharedID, speaker: .me, start: 1.0, end: 2.0, text: "正在", isFinal: false)
        let draft2 = Segment(id: sharedID, speaker: .me, start: 1.0, end: 2.5, text: "正在说话", isFinal: false)
        let finalSeg = Segment(id: sharedID, speaker: .me, start: 1.0, end: 3.0, text: "正在说话的内容已确定", isFinal: true)

        vm.handleMutation(.upsert(draft1))
        XCTAssertEqual(vm.segments.count, 1)
        XCTAssertEqual(vm.segments[0].text, "正在")
        XCTAssertFalse(vm.segments[0].isFinal)

        // 原位更新草稿
        vm.handleMutation(.upsert(draft2))
        XCTAssertEqual(vm.segments.count, 1)
        XCTAssertEqual(vm.segments[0].text, "正在说话")
        XCTAssertFalse(vm.segments[0].isFinal)

        // 原位转为 final 锁定
        vm.handleMutation(.upsert(finalSeg))
        XCTAssertEqual(vm.segments.count, 1)
        XCTAssertEqual(vm.segments[0].id, sharedID)
        XCTAssertEqual(vm.segments[0].text, "正在说话的内容已确定")
        XCTAssertTrue(vm.segments[0].isFinal)
    }

    /// 验证收到 .remove(id) 时准确移除对应片段。
    func testRemoveDeletesSegment() {
        let vm = SubtitleViewModel(maxSegmentsCount: 10)
        let id1 = UUID()
        let id2 = UUID()

        vm.handleMutation(.upsert(Segment(id: id1, speaker: .me, start: 1.0, end: 2.0, text: "保留片段", isFinal: true)))
        vm.handleMutation(.upsert(Segment(id: id2, speaker: .remote, start: 2.5, end: 3.5, text: "被放弃的草稿", isFinal: false)))
        XCTAssertEqual(vm.segments.count, 2)

        // 移除 id2
        vm.handleMutation(.remove(id2))
        XCTAssertEqual(vm.segments.count, 1)
        XCTAssertEqual(vm.segments[0].id, id1)

        // 移除不存在的 id，不崩溃且保持现状
        vm.handleMutation(.remove(UUID()))
        XCTAssertEqual(vm.segments.count, 1)
    }

    /// 验证最近 N 条上限（超出时自动丢弃最旧片段）。
    func testMaxSegmentsCountConstraint() {
        let limit = 3
        let vm = SubtitleViewModel(maxSegmentsCount: limit)

        for i in 1...5 {
            let seg = Segment(
                id: UUID(),
                speaker: (i % 2 == 0) ? .me : .remote,
                start: TimeInterval(i),
                end: TimeInterval(i) + 0.8,
                text: "句子 \(i)",
                isFinal: true
            )
            vm.handleMutation(.upsert(seg))
        }

        XCTAssertEqual(vm.segments.count, limit, "片段条数必须限制在最近 \(limit) 条")
        XCTAssertEqual(vm.segments.map { $0.text }, ["句子 3", "句子 4", "句子 5"])
    }

    /// 验证点击穿透与透明度属性及其边界限制。
    func testClickThroughAndOpacity() {
        let vm = SubtitleViewModel(opacity: 0.85, isClickThrough: false)
        XCTAssertFalse(vm.isClickThrough)
        XCTAssertEqual(vm.opacity, 0.85, accuracy: 0.001)

        // 切换点击穿透
        vm.toggleClickThrough()
        XCTAssertTrue(vm.isClickThrough)
        vm.toggleClickThrough()
        XCTAssertFalse(vm.isClickThrough)

        // 透明度边界限制（0.2 ... 1.0）
        vm.opacity = 0.05
        XCTAssertEqual(vm.opacity, 0.2, accuracy: 0.001, "透明度不得低于 0.2")

        vm.opacity = 1.5
        XCTAssertEqual(vm.opacity, 1.0, accuracy: 0.001, "透明度不得高于 1.0")
    }

    /// 验证我方与对方颜色配置。
    func testSpeakerColors() {
        let vm = SubtitleViewModel(
            meColor: .green,
            remoteColor: .yellow
        )
        XCTAssertEqual(vm.meColor, .green)
        XCTAssertEqual(vm.remoteColor, .yellow)
    }

    /// 验证清空操作。
    func testClear() {
        let vm = SubtitleViewModel()
        vm.handleMutation(.upsert(Segment(speaker: .me, start: 1, end: 2, text: "测试", isFinal: true)))
        XCTAssertFalse(vm.segments.isEmpty)

        vm.clear()
        XCTAssertTrue(vm.segments.isEmpty)
    }
}
