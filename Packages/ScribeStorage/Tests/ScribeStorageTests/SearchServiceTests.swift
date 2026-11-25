import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class SearchServiceTests: XCTestCase {
    var db: ScribeDatabase!
    var session1: SessionRecord!
    var session2: SessionRecord!

    override func setUpWithError() throws {
        db = try ScribeDatabase.inMemory()
        session1 = SessionRecord(title: "技术研讨会", startedAt: Date(), engine: .whisper)
        session2 = SessionRecord(title: "日常站会", startedAt: Date().addingTimeInterval(3600), engine: .whisper)
        try db.repository.insertSession(session1)
        try db.repository.insertSession(session2)
    }

    // MARK: - 基础搜索与词汇匹配

    func testSearchChinesePhraseMeetingMinutes() async throws {
        let seg1 = Segment(speaker: .remote, start: 1.0, end: 3.0, text: "请大家核对一下昨天的会议纪要。", isFinal: true)
        let seg2 = Segment(speaker: .me, start: 4.0, end: 6.0, text: "今天天气真不错，适合出去散步。", isFinal: true)
        try db.repository.saveSegments([seg1, seg2], forSession: session1.id)

        let results = try await db.searchService.search(query: "会议纪要", sessionId: nil)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.id, seg1.id)
        XCTAssertEqual(results.first?.text, seg1.text)

        // 验证高亮范围
        let hit = try XCTUnwrap(results.first)
        XCTAssertEqual(hit.highlightRanges.count, 1)
        let highlightedText = String(hit.text[hit.highlightRanges[0]])
        XCTAssertEqual(highlightedText, "会议纪要")
    }

    func testSearchMixedChineseAndEnglish() async throws {
        let seg1 = Segment(speaker: .me, start: 0.0, end: 2.0, text: "关于Q3预算的规划，我们还需要进一步确认。", isFinal: true)
        let seg2 = Segment(speaker: .remote, start: 2.5, end: 4.0, text: "Q2预算已经审批通过了。", isFinal: true)
        try db.repository.saveSegments([seg1, seg2], forSession: session1.id)

        // 中英混搜
        let results = try await db.searchService.search(query: "Q3 预算")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.id, seg1.id)

        // 高亮应该包含 Q3 与 预算
        let hit = try XCTUnwrap(results.first)
        let highlights = hit.highlightRanges.map { String(hit.text[$0]) }
        XCTAssertTrue(highlights.contains("Q3") || highlights.contains("Q3预算"))
    }

    func testCaseInsensitiveEnglishSearch() async throws {
        let seg = Segment(speaker: .remote, start: 0.0, end: 2.0, text: "我们计划在Apple Silicon上测试新的CoreML模型。", isFinal: true)
        try db.repository.saveSegment(seg, forSession: session1.id)

        // 小写搜索
        let resultsLower = try await db.searchService.search(query: "apple")
        XCTAssertEqual(resultsLower.count, 1)
        XCTAssertEqual(resultsLower.first?.id, seg.id)

        // 大写搜索
        let resultsUpper = try await db.searchService.search(query: "APPLE")
        XCTAssertEqual(resultsUpper.count, 1)
        XCTAssertEqual(resultsUpper.first?.id, seg.id)

        let hit = try XCTUnwrap(resultsLower.first)
        let highlight = hit.highlightRanges.map { String(hit.text[$0]) }
        XCTAssertEqual(highlight, ["Apple"])
    }

    func testTraditionalChineseSearchNormalizedToSimplified() async throws {
        let seg = Segment(speaker: .remote, start: 0.0, end: 2.0, text: "关于下半年预算的会议纪要已经整理完毕。", isFinal: true)
        try db.repository.saveSegment(seg, forSession: session1.id)

        // 用繁体搜索「會議紀要」
        let results = try await db.searchService.search(query: "會議紀要")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.id, seg.id)

        // 高亮简体文本中的对应文字
        let hit = try XCTUnwrap(results.first)
        let highlight = hit.highlightRanges.map { String(hit.text[$0]) }
        XCTAssertEqual(highlight, ["会议纪要"])
    }

    // MARK: - 特殊字符容错

    func testSpecialCharactersDoNotThrowSQLError() async throws {
        let seg = Segment(speaker: .remote, start: 0.0, end: 2.0, text: "Q3预算案已经提交审批。", isFinal: true)
        try db.repository.saveSegment(seg, forSession: session1.id)

        // 仅特殊符号
        let empty1 = try await db.searchService.search(query: "\"\"\"***---")
        XCTAssertEqual(empty1, [])

        let empty2 = try await db.searchService.search(query: "   ")
        XCTAssertEqual(empty2, [])

        // 混合特殊符号
        let results = try await db.searchService.search(query: "\"Q3-预算*\"")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.id, seg.id)
    }

    // MARK: - 单字搜索与上限保护

    func testSingleCharacterSearchHasHardLimit() async throws {
        // 插入 250 条均包含单字「会」的片段
        var segments: [Segment] = []
        for i in 1...250 {
            segments.append(
                Segment(
                    speaker: .me,
                    start: Double(i),
                    end: Double(i) + 0.8,
                    text: "这是第\(i)次会议的讨论记录。",
                    isFinal: true
                )
            )
        }
        try db.repository.saveSegments(segments, forSession: session1.id)

        // 请求 limit = 500，单字查询应被硬上限截断为 200
        let resultsCapped = try await db.searchService.search(query: "会", limit: 500)
        XCTAssertEqual(resultsCapped.count, 200)

        // 请求 limit = 20，小于 200 时应遵守传入的 limit
        let resultsSmall = try await db.searchService.search(query: "会", limit: 20)
        XCTAssertEqual(resultsSmall.count, 20)
    }

    // MARK: - 高亮范围验证

    func testHighlightRangesMultipleOccurrencesAndUTF16() async throws {
        let text = "预算不仅关系到研发预算，还关系到市场预算。"
        let seg = Segment(speaker: .me, start: 0.0, end: 3.0, text: text, isFinal: true)
        try db.repository.saveSegment(seg, forSession: session1.id)

        let results = try await db.searchService.search(query: "预算")
        XCTAssertEqual(results.count, 1)

        let hit = try XCTUnwrap(results.first)
        // 应该命中 3 处「预算」
        XCTAssertEqual(hit.highlightRanges.count, 3)

        // 验证每一处高亮文本
        for range in hit.highlightRanges {
            XCTAssertEqual(String(hit.text[range]), "预算")
        }

        // 验证 nsHighlightRanges (NSRange)
        XCTAssertEqual(hit.nsHighlightRanges.count, 3)
        let nsString = text as NSString
        for nsRange in hit.nsHighlightRanges {
            XCTAssertEqual(nsString.substring(with: nsRange), "预算")
        }

        // 验证 utf16HighlightRanges
        XCTAssertEqual(hit.utf16HighlightRanges.count, 3)
        for intRange in hit.utf16HighlightRanges {
            XCTAssertEqual(intRange.count, 2) // "预算" 占 2 个 UTF-16 单元
        }
    }

    // MARK: - 分页与排序

    func testPaginationAndSorting() async throws {
        let seg1 = Segment(speaker: .me, start: 10.0, end: 12.0, text: "关于预算的第一项内容。", isFinal: true)
        let seg2 = Segment(speaker: .me, start: 20.0, end: 22.0, text: "关于预算的第二项内容。", isFinal: true)
        let seg3 = Segment(speaker: .me, start: 30.0, end: 32.0, text: "关于预算的第三项内容。", isFinal: true)
        try db.repository.saveSegments([seg1, seg2, seg3], forSession: session1.id)

        // 时间升序
        let ascResults = try await db.searchService.search(query: "预算", sort: .timeAsc)
        XCTAssertEqual(ascResults.map(\.id), [seg1.id, seg2.id, seg3.id])

        // 时间降序
        let descResults = try await db.searchService.search(query: "预算", sort: .timeDesc)
        XCTAssertEqual(descResults.map(\.id), [seg3.id, seg2.id, seg1.id])

        // 分页测试: limit = 1, offset = 1 (时间升序下第 2 条为 seg2)
        let pageResults = try await db.searchService.search(query: "预算", sort: .timeAsc, limit: 1, offset: 1)
        XCTAssertEqual(pageResults.count, 1)
        XCTAssertEqual(pageResults.first?.id, seg2.id)
    }

    // MARK: - 会话隔离

    func testSessionIdFiltering() async throws {
        let seg1 = Segment(speaker: .me, start: 0.0, end: 2.0, text: "属于会话一的会议纪要。", isFinal: true)
        let seg2 = Segment(speaker: .remote, start: 0.0, end: 2.0, text: "属于会话二的会议纪要。", isFinal: true)
        try db.repository.saveSegment(seg1, forSession: session1.id)
        try db.repository.saveSegment(seg2, forSession: session2.id)

        // 仅查询 session1
        let res1 = try await db.searchService.search(query: "会议纪要", sessionId: session1.id)
        XCTAssertEqual(res1.count, 1)
        XCTAssertEqual(res1.first?.id, seg1.id)

        // 仅查询 session2
        let res2 = try await db.searchService.search(query: "会议纪要", sessionId: session2.id)
        XCTAssertEqual(res2.count, 1)
        XCTAssertEqual(res2.first?.id, seg2.id)

        // 跨会话查询
        let resAll = try await db.searchService.search(query: "会议纪要", sessionId: nil)
        XCTAssertEqual(resAll.count, 2)
    }

    // MARK: - 1 万条性能实测

    func testBenchmark10000Segments() async throws {
        // 创建独立 DatabasePool 进行真实持久化测试
        let (pool, tempDir) = try ScribeDatabase.makeTemporaryPool()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }
        let testDb = try ScribeDatabase(writer: pool)
        let benchSession = SessionRecord(title: "性能测试会话", startedAt: Date(), engine: .whisper)
        try testDb.repository.insertSession(benchSession)

        // 批量插入 10,000 条数据
        var segments: [Segment] = []
        segments.reserveCapacity(10000)
        for i in 1...10000 {
            let text: String
            switch i % 5 {
            case 0: text = "这是关于Q3预算的会议纪要详细讨论内容，编号\(i)。"
            case 1: text = "今天我们重点讨论了Apple Silicon芯片架构设计，编号\(i)。"
            case 2: text = "项目整体开发进度汇报与自动化测试验证情况，编号\(i)。"
            case 3: text = "团队对下半年研发预算有什么其他具体的建议吗，编号\(i)。"
            default: text = "团队日常站会日常沟通交流，编号\(i)。"
            }
            segments.append(
                Segment(
                    speaker: (i % 2 == 0) ? .me : .remote,
                    start: Double(i),
                    end: Double(i) + 0.9,
                    text: text,
                    isFinal: true
                )
            )
        }

        let insertStart = CFAbsoluteTimeGetCurrent()
        try testDb.repository.saveSegments(segments, forSession: benchSession.id)
        let insertDuration = (CFAbsoluteTimeGetCurrent() - insertStart) * 1000
        print("[性能测试] 插入 10,000 条片段耗时: \(String(format: "%.2f", insertDuration)) ms")

        // 评测常见检索耗时
        struct BenchmarkItem {
            let label: String
            let query: String
            let limit: Int
        }

        let queries: [BenchmarkItem] = [
            BenchmarkItem(label: "中文短语「会议纪要」", query: "会议纪要", limit: 50),
            BenchmarkItem(label: "中英混合「Q3 预算」", query: "Q3 预算", limit: 50),
            BenchmarkItem(label: "纯英文「Apple」", query: "Apple", limit: 50),
            BenchmarkItem(label: "高频单字「会」(受200上限约束)", query: "会", limit: 500),
            BenchmarkItem(label: "长短语「自动化测试验证」", query: "自动化测试验证", limit: 50),
            BenchmarkItem(label: "不匹配查询「量子力学计算」", query: "量子力学计算", limit: 50),
        ]

        for item in queries {
            // 预热 1 次
            _ = try await testDb.searchService.search(query: item.query, limit: item.limit)

            // 实测
            let start = CFAbsoluteTimeGetCurrent()
            let results = try await testDb.searchService.search(query: item.query, limit: item.limit)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            print("[性能测试] 查询: \(item.label) -> 命中: \(results.count) 条, 耗时: \(String(format: "%.2f", elapsedMs)) ms")
            XCTAssertLessThan(elapsedMs, 100.0, "单次检索应在 100ms 内完成")
        }
    }
}
