import XCTest
import ScribeCore
@testable import ScribeAI

final class TranscriptChunkerTests: XCTestCase {
    func testEmptySegmentsReturnsEmptyChunks() {
        let chunks = TranscriptChunker.chunk(segments: [])
        XCTAssertTrue(chunks.isEmpty)
    }

    func testFiltersNonFinalSegments() {
        let seg1 = Segment(speaker: .remote, start: 0, end: 5, text: "草稿", isFinal: false)
        let seg2 = Segment(speaker: .me, start: 6, end: 10, text: "最终版", isFinal: true)
        let chunks = TranscriptChunker.chunk(segments: [seg1, seg2])
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].segments.count, 1)
        XCTAssertEqual(chunks[0].segments[0].text, "最终版")
    }

    func testChunkingUnderBudgetProducesSingleChunk() {
        let seg1 = Segment(speaker: .remote, start: 0, end: 5, text: "第一句", isFinal: true)
        let seg2 = Segment(speaker: .me, start: 6, end: 10, text: "第二句", isFinal: true)

        let chunks = TranscriptChunker.chunk(
            segments: [seg1, seg2],
            configuration: ChunkingConfiguration(maxTokenBudget: 1000, overlapTokenBudget: 100)
        )

        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].id, 0)
        XCTAssertEqual(chunks[0].segments.count, 2)
        XCTAssertEqual(chunks[0].startTime, 0)
        XCTAssertEqual(chunks[0].endTime, 10)
    }

    func testChunkingMultipleChunksAlignsToSegmentBoundaries() {
        // 创建 10 个片段，每个片段约 20-30 tokens
        var segments: [Segment] = []
        for i in 0..<10 {
            segments.append(Segment(
                speaker: i % 2 == 0 ? .remote : .me,
                start: Double(i * 10),
                end: Double(i * 10 + 8),
                text: "这是第 \(i + 1) 个片段，包含一些用于测试分块切片的讨论内容。",
                isFinal: true
            ))
        }

        // 设置较小的单块 Token 预算，如 80 tokens，无重叠
        let config = ChunkingConfiguration(maxTokenBudget: 80, overlapTokenBudget: 0)
        let chunks = TranscriptChunker.chunk(segments: segments, configuration: config)

        XCTAssertGreaterThan(chunks.count, 1)

        // 验证每块的边界对齐并且没有截断片段
        var collectedSegmentTexts: [String] = []
        for chunk in chunks {
            XCTAssertFalse(chunk.segments.isEmpty)
            XCTAssertEqual(chunk.startTime, chunk.segments.first!.start)
            XCTAssertEqual(chunk.endTime, chunk.segments.last!.end)
            collectedSegmentTexts.append(contentsOf: chunk.segments.map { $0.text })
        }

        // 无重叠时，所有切片的片段数量之和等于原始片段数
        XCTAssertEqual(collectedSegmentTexts.count, segments.count)
    }

    func testChunkOverlapPreservesContext() {
        var segments: [Segment] = []
        for i in 0..<10 {
            segments.append(Segment(
                speaker: .me,
                start: Double(i * 10),
                end: Double(i * 10 + 8),
                text: "测试会议记录内容句子编号为 \(i)",
                isFinal: true
            ))
        }

        // 允许重叠
        let config = ChunkingConfiguration(maxTokenBudget: 80, overlapTokenBudget: 30)
        let chunks = TranscriptChunker.chunk(segments: segments, configuration: config)

        XCTAssertGreaterThan(chunks.count, 1)
        // 有重叠时，chunk 1 的起始片段应该在 chunk 0 内部存在
        if chunks.count >= 2 {
            let chunk0IDs = Set(chunks[0].segments.map { $0.id })
            let chunk1FirstID = chunks[1].segments.first?.id
            XCTAssertNotNil(chunk1FirstID)
            XCTAssertTrue(chunk0IDs.contains(chunk1FirstID!))
        }
    }

    func testSingleOversizedSegmentAdvancesWithoutHanging() {
        // 单个超大片段（超过 maxTokenBudget）
        let hugeText = String(repeating: "超大转写长句测试。", count: 100)
        let seg1 = Segment(speaker: .remote, start: 0, end: 10, text: hugeText, isFinal: true)
        let seg2 = Segment(speaker: .me, start: 11, end: 20, text: "正常句子", isFinal: true)

        let config = ChunkingConfiguration(maxTokenBudget: 200, overlapTokenBudget: 0)
        let chunks = TranscriptChunker.chunk(segments: [seg1, seg2], configuration: config)

        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].segments.count, 1)
        XCTAssertEqual(chunks[0].segments[0].id, seg1.id)
        XCTAssertEqual(chunks[1].segments.count, 1)
        XCTAssertEqual(chunks[1].segments[0].id, seg2.id)
    }
}
