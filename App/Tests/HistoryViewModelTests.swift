import Foundation
@testable import Scribe
import ScribeAI
import ScribeCore
import ScribeStorage
import SwiftUI
import XCTest

// MARK: - 测试替身与可控时钟

/// 可控异步时钟：用于确定性测试搜索防抖（300 ms）与删除撤销窗口（5 s），无需真实等待。
private actor ControlledSleeper {
    struct PendingSleep {
        let id: UUID
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private var pending: [PendingSleep] = []
    private var sleepWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var recordedDurations: [Duration] = []

    func sleep(_ duration: Duration) async throws {
        recordedDurations.append(duration)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                pending.append(PendingSleep(id: id, duration: duration, continuation: cont))
                let waiters = sleepWaiters
                sleepWaiters.removeAll()
                for w in waiters { w.resume() }
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    private func cancel(id: UUID) {
        if let idx = pending.firstIndex(where: { $0.id == id }) {
            let item = pending.remove(at: idx)
            item.continuation.resume(throwing: CancellationError())
        }
    }

    /// 等待直到至少有 `count` 个挂起中的 sleep（或已记录到该数量）。
    func waitUntilRecorded(count: Int) async {
        while recordedDurations.count < count {
            await withCheckedContinuation { cont in
                sleepWaiters.append(cont)
            }
        }
    }

    /// 放行最早的一个挂起 sleep。
    func resumeNext() {
        guard !pending.isEmpty else { return }
        let first = pending.removeFirst()
        first.continuation.resume(returning: ())
    }

    /// 放行所有挂起 sleep。
    func resumeAll() {
        let items = pending
        pending.removeAll()
        for item in items {
            item.continuation.resume(returning: ())
        }
    }

    var pendingCount: Int {
        pending.count
    }
}

/// 导出服务测试替身：记录所有传入参数，支持模拟失败。
private final class SpyHistoryExporter: HistoryExporting, @unchecked Sendable {
    struct Call: Equatable {
        let session: SessionRecord
        let segments: [Segment]
        let format: ExportFormat
        let options: ExportOptions
        let destinationURL: URL
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _errorToThrow: Error?

    var calls: [Call] {
        lock.withLock { _calls }
    }

    func setError(_ error: Error?) {
        lock.withLock { _errorToThrow = error }
    }

    func export(
        session: SessionRecord,
        segments: [Segment],
        format: ExportFormat,
        options: ExportOptions,
        to destinationURL: URL
    ) async throws {
        let err: Error? = lock.withLock {
            _calls.append(Call(
                session: session,
                segments: segments,
                format: format,
                options: options,
                destinationURL: destinationURL
            ))
            return _errorToThrow
        }
        if let err {
            throw err
        }
    }
}

/// 搜索服务测试替身：记录调用次数与参数。
private final class SpySearchService: SearchService, @unchecked Sendable {
    private let lock = NSLock()
    private var _queries: [String] = []
    private var _resultsProvider: @Sendable (String) -> [SearchResult]

    init(resultsProvider: @escaping @Sendable (String) -> [SearchResult]) {
        self._resultsProvider = resultsProvider
    }

    var queries: [String] {
        lock.withLock { _queries }
    }

    func search(
        query: String,
        sessionId: UUID?,
        sort: SearchSortOrder,
        limit: Int,
        offset: Int
    ) async throws -> [SearchResult] {
        let provider = lock.withLock { () -> (@Sendable (String) -> [SearchResult]) in
            _queries.append(query)
            return _resultsProvider
        }
        return provider(query)
    }
}

/// 后处理器测试替身：支持控制多块进度、挂起以测试取消、记录调用次数。
private final class StubHistoryPostProcessor: HistoryPostProcessing, @unchecked Sendable {
    private let lock = NSLock()
    private var _summarizeCallCount = 0
    private var _actionItemsCallCount = 0
    private var _translateCallCount = 0

    var summarizeCallCount: Int { lock.withLock { _summarizeCallCount } }
    var actionItemsCallCount: Int { lock.withLock { _actionItemsCallCount } }
    var translateCallCount: Int { lock.withLock { _translateCallCount } }

    var onSummarize: (@Sendable ([Segment], SessionRecord?, AsyncStream<PostProcessingProgress>.Continuation?) async throws -> MeetingSummary)?
    var onExtractActionItems: (@Sendable ([Segment], AsyncStream<PostProcessingProgress>.Continuation?) async throws -> ActionItemResult)?
    var onTranslate: (@Sendable ([Segment], String, AsyncStream<PostProcessingProgress>.Continuation?) async throws -> TranslationResult)?

    func summarize(
        segments: [Segment],
        session: SessionRecord?,
        progress: AsyncStream<PostProcessingProgress>.Continuation?
    ) async throws -> MeetingSummary {
        lock.withLock { _summarizeCallCount += 1 }
        if let onSummarize {
            return try await onSummarize(segments, session, progress)
        }
        return MeetingSummary(
            title: session?.title ?? "测试会议",
            keyPoints: ["要点 1", "要点 2"],
            conclusion: "达成一致",
            promptVersion: "v1"
        )
    }

    func extractActionItems(
        segments: [Segment],
        progress: AsyncStream<PostProcessingProgress>.Continuation?
    ) async throws -> ActionItemResult {
        lock.withLock { _actionItemsCallCount += 1 }
        if let onExtractActionItems {
            return try await onExtractActionItems(segments, progress)
        }
        return ActionItemResult(items: [], promptVersion: "v1")
    }

    func translate(
        segments: [Segment],
        to targetLanguage: String,
        progress: AsyncStream<PostProcessingProgress>.Continuation?
    ) async throws -> TranslationResult {
        lock.withLock { _translateCallCount += 1 }
        if let onTranslate {
            return try await onTranslate(segments, targetLanguage, progress)
        }
        return TranslationResult(
            segments: segments.map {
                TranslatedSegment(
                    id: $0.id,
                    speaker: $0.speaker,
                    start: $0.start,
                    end: $0.end,
                    sourceText: $0.text,
                    translatedText: "[\(targetLanguage)] \($0.text)",
                    isFallback: false
                )
            },
            targetLanguage: targetLanguage,
            promptVersion: "v1"
        )
    }
}

/// 文本清理器测试替身。
private final class StubHistoryCleaner: HistoryCleaning, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    var callCount: Int { lock.withLock { _callCount } }
    var onClean: (@Sendable ([Segment], AsyncStream<CleaningProgress>.Continuation?) async throws -> TranscriptCleaningResult)?

    func clean(
        segments: [Segment],
        progress: AsyncStream<CleaningProgress>.Continuation?
    ) async throws -> TranscriptCleaningResult {
        lock.withLock { _callCount += 1 }
        if let onClean {
            return try await onClean(segments, progress)
        }
        let cleaned = segments.map {
            CleanedSegment(
                id: $0.id,
                speaker: $0.speaker,
                start: $0.start,
                end: $0.end,
                originalText: $0.text,
                cleanedText: $0.text.replacingOccurrences(of: "嗯那个", with: ""),
                isFallback: false,
                fallbackReason: nil
            )
        }
        return TranscriptCleaningResult(
            segments: cleaned,
            mode: .ruleBased,
            totalCount: cleaned.count,
            cleanedCount: cleaned.count,
            fallbackCount: 0
        )
    }
}

// MARK: - 单元测试套件

@MainActor
final class HistoryViewModelTests: XCTestCase {

    // MARK: - 辅助工具

    private func makeSettingsStore(
        aiEnabled: Bool = false,
        aiBaseURL: String = "https://api.example.com/v1",
        aiModel: String = "gpt-4o-mini",
        cleaningMode: AICleaningPreference = .off
    ) -> SettingsStore {
        let store = SettingsStore(
            repository: nil,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        store.aiEnabled = aiEnabled
        store.aiBaseURL = aiBaseURL
        store.aiModel = aiModel
        store.aiCleaningMode = cleaningMode
        return store
    }

    private func waitUntil(
        timeout: TimeInterval = 3.0,
        condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - 1. 列表随数据库变化更新

    func testSessionListUpdatesWithDatabaseChanges() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store
        )
        defer { vm.stopObserving() }

        let older = SessionRecord(
            id: UUID(),
            title: "早会",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_000_600),
            engine: .whisper
        )
        let newerIncomplete = SessionRecord(
            id: UUID(),
            title: "未结束的评审会",
            startedAt: Date(timeIntervalSince1970: 1_700_003_600),
            endedAt: nil,
            engine: .appleSpeech
        )

        try await db.repository.insertSessionAsync(older)
        try await db.repository.insertSessionAsync(newerIncomplete)

        await waitUntil { vm.visibleSessions.count == 2 }

        XCTAssertEqual(vm.visibleSessions.map(\.id), [newerIncomplete.id, older.id], "应按开始时间倒序排列")
        XCTAssertNil(vm.visibleSessions[0].endedAt, "未正常结束的会话 endedAt 为 nil")

        // 数据库更新标题后，列表应自动同步
        var updatedOlder = older
        updatedOlder.title = "产品早会（已更新）"
        try await db.repository.saveSessionAsync(updatedOlder)

        await waitUntil { vm.visibleSessions.last?.title == "产品早会（已更新）" }
        XCTAssertEqual(vm.visibleSessions.last?.title, "产品早会（已更新）")
    }

    // MARK: - 2. 搜索防抖（测试时钟）与结果分组跳转

    func testSearchDebounceAndResultSelection() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let sleeper = ControlledSleeper()

        let sessionA = SessionRecord(
            id: UUID(),
            title: "项目复盘",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_001_000),
            engine: .whisper
        )
        let seg1 = Segment(id: UUID(), speaker: .remote, start: 10, end: 15, text: "请整理会议纪要并同步给所有人", isFinal: true)
        let seg2 = Segment(id: UUID(), speaker: .me, start: 20, end: 25, text: "收到，我马上发会议纪要", isFinal: true)
        try await db.repository.insertSessionAsync(sessionA)
        try await db.repository.saveSegmentsAsync([seg1, seg2], forSession: sessionA.id)

        let spySearch = SpySearchService { query in
            [
                SearchResult(
                    id: seg2.id,
                    sessionId: sessionA.id,
                    speaker: seg2.speaker,
                    start: seg2.start,
                    end: seg2.end,
                    text: seg2.text,
                    highlightRanges: [seg2.text.range(of: query)!]
                )
            ]
        }

        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: spySearch,
            settingsStore: store,
            sleeper: { try await sleeper.sleep($0) },
            searchDebounceDuration: .milliseconds(300)
        )
        defer { vm.stopObserving() }

        await waitUntil { vm.visibleSessions.count == 1 }

        // 连续输入，前两次应被防抖取消，不会触发 SearchService
        vm.searchQuery = "会"
        await sleeper.waitUntilRecorded(count: 1)
        vm.searchQuery = "会议"
        await sleeper.waitUntilRecorded(count: 2)
        vm.searchQuery = "会议纪要"
        await sleeper.waitUntilRecorded(count: 3)

        XCTAssertTrue(spySearch.queries.isEmpty, "防抖时间未到前不应触发搜索")

        // 推进测试时钟完成 300 ms 等待
        await sleeper.resumeAll()
        await waitUntil { !vm.isSearching && !vm.searchGroups.isEmpty }

        XCTAssertEqual(spySearch.queries, ["会议纪要"], "仅最终关键词触发一次搜索")
        XCTAssertEqual(vm.searchGroups.count, 1)
        XCTAssertEqual(vm.searchGroups[0].sessionId, sessionA.id)
        XCTAssertEqual(vm.searchGroups[0].sessionTitle, "项目复盘")
        XCTAssertEqual(vm.searchGroups[0].hits.count, 1)

        // 点击命中结果：应选中会话并滚动高亮对应片段
        vm.selectSearchResult(vm.searchGroups[0].hits[0])
        await waitUntil { !vm.isLoadingSegments && vm.segments.count == 2 && vm.scrollTargetSegmentID == seg2.id }

        XCTAssertEqual(vm.selectedSessionID, sessionA.id)
        XCTAssertEqual(vm.highlightedSegmentID, seg2.id)
        XCTAssertEqual(vm.scrollTargetSegmentID, seg2.id)
    }

    // MARK: - 3. 高亮范围转换（UTF-16 偏移含 Emoji / 代理对与越界防护）

    func testSearchHighlightBuilderUTF16Conversion() {
        // 包含 emoji（😀 占 2 个 UTF-16 code unit）与中英文混排
        let text = "😀今天讨论会议纪要AI项目"
        let matchRange = text.range(of: "会议纪要")!
        let nsRange = NSRange(matchRange, in: text)
        let utf16Range = nsRange.location..<(nsRange.location + nsRange.length)

        // 验证 emoji 确实造成 UTF-16 偏移大于 Character 索引
        XCTAssertEqual(nsRange.location, 6, "😀(2) + 今天讨论(4) = UTF-16 偏移 6")

        let attributed = SearchHighlightBuilder.attributedString(
            text: text,
            utf16Ranges: [utf16Range]
        )
        XCTAssertEqual(String(attributed.characters), text)

        var highlightedTexts: [String] = []
        for run in attributed.runs {
            if run.inlinePresentationIntent == .stronglyEmphasized {
                highlightedTexts.append(String(attributed[run.range].characters))
            }
        }
        XCTAssertEqual(highlightedTexts, ["会议纪要"])

        // 越界与空范围应安全忽略，不崩溃
        let safe = SearchHighlightBuilder.attributedString(
            text: "短文本",
            utf16Ranges: [-5..<2, 100..<200, 1..<1]
        )
        XCTAssertEqual(String(safe.characters), "短文本")
    }

    // MARK: - 4. 重命名与删除/撤销

    func testRenameAndDeleteWithUndoAndExpiration() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let sleeper = ControlledSleeper()

        let session = SessionRecord(
            id: UUID(),
            title: "原始标题",
            startedAt: Date(),
            endedAt: Date(),
            engine: .whisper
        )
        try await db.repository.insertSessionAsync(session)

        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            sleeper: { try await sleeper.sleep($0) },
            undoDeleteDuration: .seconds(5)
        )
        defer { vm.stopObserving() }

        await waitUntil { vm.visibleSessions.count == 1 }

        // 1) 重命名
        await vm.renameSession(id: session.id, newTitle: "重命名后的会议")
        await waitUntil { vm.visibleSessions.first?.title == "重命名后的会议" }
        let fetchedAfterRename = try await db.repository.fetchSessionAsync(id: session.id)
        XCTAssertEqual(fetchedAfterRename?.title, "重命名后的会议")

        // 2) 删除并撤销
        let renamedSession = vm.visibleSessions[0]
        vm.requestDeleteSession(renamedSession)
        await sleeper.waitUntilRecorded(count: 1)

        XCTAssertTrue(vm.visibleSessions.isEmpty, "删除请求后应立即从列表移除")
        XCTAssertEqual(vm.pendingDeletion?.session.id, session.id)
        // 数据库此时尚未真正删除
        let stillInDB = try await db.repository.fetchSessionAsync(id: session.id)
        XCTAssertNotNil(stillInDB, "撤销窗口内数据库记录仍应存在")

        // 撤销删除
        vm.undoDelete()
        XCTAssertNil(vm.pendingDeletion)
        XCTAssertEqual(vm.visibleSessions.count, 1, "撤销后应立即恢复到列表")

        // 3) 再次删除并让 5 秒超时到期
        vm.requestDeleteSession(renamedSession)
        await sleeper.waitUntilRecorded(count: 2)
        await sleeper.resumeAll()

        await waitUntil {
            (try? db.repository.fetchSession(id: session.id)) == nil && vm.pendingDeletion == nil
        }

        let deletedInDB = try await db.repository.fetchSessionAsync(id: session.id)
        XCTAssertNil(deletedInDB, "5 秒超时后应真正从数据库删除")
    }

    // MARK: - 5. 导出调用参数正确与失败原位提示

    func testExportPassesExactParametersAndHandlesError() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let spyExporter = SpyHistoryExporter()

        let session = SessionRecord(
            id: UUID(),
            title: "季度评审",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_000_300),
            engine: .whisper
        )
        let seg = Segment(id: UUID(), speaker: .me, start: 1.0, end: 3.5, text: "测试导出内容", isFinal: true)
        try await db.repository.insertSessionAsync(session)
        try await db.repository.saveSegmentAsync(seg, forSession: session.id)

        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            exporter: spyExporter
        )
        defer { vm.stopObserving() }

        await waitUntil { vm.visibleSessions.count == 1 }
        vm.selectedSessionID = session.id
        await waitUntil { !vm.isLoadingSegments && vm.segments.count == 1 }

        let options = ExportOptions(
            showSpeaker: true,
            meSpeakerLabel: "主持人",
            remoteSpeakerLabel: "嘉宾",
            showTimestamp: true,
            mergeAdjacentSpeakerSegments: true,
            maxCharactersPerLine: 24,
            maxSubtitleDuration: 6.0
        )
        let targetURL = FileManager.default.temporaryDirectory.appendingPathComponent("test-export.srt")

        await vm.exportCurrentSession(format: .srt, options: options, to: targetURL)

        XCTAssertEqual(spyExporter.calls.count, 1)
        let call = spyExporter.calls[0]
        XCTAssertEqual(call.session.id, session.id)
        XCTAssertEqual(call.segments, [seg])
        XCTAssertEqual(call.format, .srt)
        XCTAssertEqual(call.options, options)
        XCTAssertEqual(call.destinationURL, targetURL)
        XCTAssertNil(vm.exportErrorMessage)
        XCTAssertNotNil(vm.exportSuccessMessage)

        // 模拟导出失败：应原位提示错误
        spyExporter.setError(NSError(domain: "ExportTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "磁盘已满"]))
        await vm.exportCurrentSession(format: .markdown, options: options, to: targetURL)
        XCTAssertNotNil(vm.exportErrorMessage)
        XCTAssertTrue(vm.exportErrorMessage?.contains("磁盘已满") == true)
    }

    // MARK: - 6. AI 未启用时不显示入口；发送前必须确认

    func testAIDisabledHidesEntryAndRequiresConfirmationBeforeSending() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore(
            aiEnabled: false,
            aiBaseURL: "https://llm.internal.example.com:8443/v1",
            aiModel: "qwen2.5:7b",
            cleaningMode: .llm
        )
        let stubProcessor = StubHistoryPostProcessor()
        let stubCleaner = StubHistoryCleaner()

        let session = SessionRecord(id: UUID(), title: "AI 测试会话", startedAt: Date(), endedAt: Date(), engine: .whisper)
        let seg = Segment(id: UUID(), speaker: .remote, start: 0, end: 4, text: "这是一段十个字的测试内容", isFinal: true)
        try await db.repository.insertSessionAsync(session)
        try await db.repository.saveSegmentAsync(seg, forSession: session.id)

        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            postProcessorFactory: { _ in stubProcessor },
            cleanerFactory: { _, _ in stubCleaner }
        )
        defer { vm.stopObserving() }

        await waitUntil { vm.visibleSessions.count == 1 }
        vm.selectedSessionID = session.id
        await waitUntil { !vm.isLoadingSegments && vm.segments.count == 1 }

        // AI 未启用时
        XCTAssertFalse(vm.isAIEnabled)
        vm.requestSummarize()
        vm.requestTranslate(targetLanguage: "英语")
        vm.requestCleanTranscript()
        XCTAssertNil(vm.pendingAIConfirmation, "AI 未启用时不应弹出确认或触发请求")
        XCTAssertEqual(stubProcessor.summarizeCallCount, 0)
        XCTAssertEqual(stubProcessor.translateCallCount, 0)
        XCTAssertEqual(stubCleaner.callCount, 0)

        // 开启 AI 后，必须先弹确认框，确认前 0 次调用
        store.aiEnabled = true
        XCTAssertTrue(vm.isAIEnabled)

        vm.requestSummarize()
        let confirm = try XCTUnwrap(vm.pendingAIConfirmation)
        XCTAssertEqual(confirm.action, .summarize)
        XCTAssertEqual(confirm.segmentCount, 1)
        XCTAssertEqual(confirm.characterCount, seg.text.count)
        XCTAssertEqual(confirm.targetHost, "llm.internal.example.com:8443")
        XCTAssertEqual(confirm.modelName, "qwen2.5:7b")
        XCTAssertEqual(stubProcessor.summarizeCallCount, 0, "用户确认前绝不能发起网络请求")

        // 用户取消确认：仍为 0 次调用
        vm.cancelPendingAIAction()
        XCTAssertNil(vm.pendingAIConfirmation)
        XCTAssertEqual(stubProcessor.summarizeCallCount, 0)
    }

    // MARK: - 7. 摘要进度、取消与写回 SessionRecord.summary

    func testSummarizeProgressCancellationAndPersistence() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore(aiEnabled: true, aiBaseURL: "http://localhost:11434/v1", aiModel: "qwen2.5:7b")

        let session = SessionRecord(id: UUID(), title: "架构讨论", startedAt: Date(), endedAt: Date(), engine: .whisper)
        let seg1 = Segment(id: UUID(), speaker: .remote, start: 5.0, end: 10.0, text: "我们需要完成接口冻结", isFinal: true)
        let seg2 = Segment(id: UUID(), speaker: .me, start: 65.0, end: 70.0, text: "我周五前提交文档", isFinal: true)
        try await db.repository.insertSessionAsync(session)
        try await db.repository.saveSegmentsAsync([seg1, seg2], forSession: session.id)

        // A) 先测试取消路径：在分块进行到第 1/3 块时取消
        let stubCancelProcessor = StubHistoryPostProcessor()
        stubCancelProcessor.onSummarize = { _, _, progress in
            progress?.yield(PostProcessingProgress(currentStep: 1, totalSteps: 3, stage: .chunkSummarizing, message: "正在生成第 1/2 块要点"))
            // 挂起直到取消
            try await Task.sleep(for: .seconds(30))
            return MeetingSummary(title: "不应写入", keyPoints: [], conclusion: "", promptVersion: "v1")
        }

        let cancelVM = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            postProcessorFactory: { _ in stubCancelProcessor }
        )
        defer { cancelVM.stopObserving() }

        await waitUntil { cancelVM.visibleSessions.count == 1 }
        cancelVM.selectedSessionID = session.id
        await waitUntil { !cancelVM.isLoadingSegments && cancelVM.segments.count == 2 }

        cancelVM.requestSummarize()
        cancelVM.confirmPendingAIAction()

        await waitUntil {
            if case let .running(_, current, total, _) = cancelVM.aiStatus {
                return current == 1 && total == 3
            }
            return false
        }

        // 取消运行中的摘要任务
        cancelVM.cancelRunningAIAction()
        await waitUntil { cancelVM.aiStatus == .idle }
        let afterCancelSession = try await db.repository.fetchSessionAsync(id: session.id)
        XCTAssertNil(afterCancelSession?.summary, "取消后不应写回 summary")

        // B) 再测试正常完成路径：进度推进并写回 SessionRecord.summary + 可点击跳转的待办
        let stubSuccessProcessor = StubHistoryPostProcessor()
        stubSuccessProcessor.onSummarize = { _, sess, progress in
            progress?.yield(PostProcessingProgress(currentStep: 1, totalSteps: 2, stage: .chunkSummarizing, message: "第 1 块"))
            progress?.yield(PostProcessingProgress(currentStep: 2, totalSteps: 2, stage: .aggregating, message: "汇总中"))
            return MeetingSummary(
                title: sess?.title ?? "架构讨论",
                keyPoints: ["确定接口契约"],
                conclusion: "按计划推进",
                promptVersion: "v1"
            )
        }
        stubSuccessProcessor.onExtractActionItems = { _, _ in
            ActionItemResult(
                items: [
                    ActionItem(
                        content: "提交接口文档",
                        assignee: "我",
                        dueDate: "周五",
                        timestamp: 65.0,
                        sourceSegmentId: seg2.id
                    )
                ],
                promptVersion: "v1"
            )
        }

        let successVM = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            postProcessorFactory: { _ in stubSuccessProcessor }
        )
        defer { successVM.stopObserving() }

        await waitUntil { successVM.visibleSessions.count == 1 }
        successVM.selectedSessionID = session.id
        await waitUntil { !successVM.isLoadingSegments && successVM.segments.count == 2 }

        successVM.requestSummarize()
        successVM.confirmPendingAIAction()

        await waitUntil { !successVM.aiStatus.isRunning && successVM.selectedSession?.summary != nil }

        let persisted = try await db.repository.fetchSessionAsync(id: session.id)
        XCTAssertNotNil(persisted?.summary)
        XCTAssertTrue(persisted?.summary?.contains("确定接口契约") == true)
        XCTAssertTrue(persisted?.summary?.contains("[01:05] 提交接口文档") == true)
        XCTAssertEqual(successVM.actionItems.count, 1)

        // 点击待办来源时间戳应跳转到对应片段
        let item = successVM.actionItems[0]
        successVM.jumpToSegment(id: item.sourceSegmentId, timestamp: item.timestamp)
        XCTAssertEqual(successVM.highlightedSegmentID, seg2.id)
        XCTAssertEqual(successVM.scrollTargetSegmentID, seg2.id)
    }

    // MARK: - 8. 翻译与清理仅并排展示，不修改数据库原始片段

    func testTranslateAndCleanDoNotModifyDatabaseSegments() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore(aiEnabled: true, cleaningMode: .ruleBased)
        let stubProcessor = StubHistoryPostProcessor()
        let stubCleaner = StubHistoryCleaner()

        let session = SessionRecord(id: UUID(), title: "双语同步", startedAt: Date(), endedAt: Date(), engine: .whisper)
        let seg1 = Segment(id: UUID(), speaker: .me, start: 0, end: 3, text: "嗯那个我们今天有 100 个任务", isFinal: true)
        let seg2 = Segment(id: UUID(), speaker: .remote, start: 4, end: 7, text: "API 版本是 v2", isFinal: true)
        try await db.repository.insertSessionAsync(session)
        try await db.repository.saveSegmentsAsync([seg1, seg2], forSession: session.id)

        stubCleaner.onClean = { segs, _ in
            TranscriptCleaningResult(
                segments: [
                    CleanedSegment(
                        id: segs[0].id,
                        speaker: segs[0].speaker,
                        start: segs[0].start,
                        end: segs[0].end,
                        originalText: segs[0].text,
                        cleanedText: "我们今天有 100 个任务。",
                        isFallback: false,
                        fallbackReason: nil
                    ),
                    CleanedSegment(
                        id: segs[1].id,
                        speaker: segs[1].speaker,
                        start: segs[1].start,
                        end: segs[1].end,
                        originalText: segs[1].text,
                        cleanedText: segs[1].text,
                        isFallback: true,
                        fallbackReason: .englishMismatch
                    )
                ],
                mode: .ruleBased,
                totalCount: 2,
                cleanedCount: 1,
                fallbackCount: 1
            )
        }

        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            postProcessorFactory: { _ in stubProcessor },
            cleanerFactory: { _, _ in stubCleaner }
        )
        defer { vm.stopObserving() }

        await waitUntil { vm.visibleSessions.count == 1 }
        vm.selectedSessionID = session.id
        await waitUntil { !vm.isLoadingSegments && vm.segments.count == 2 }

        // 翻译：需确认，结果按 ID 对应，不写库
        vm.requestTranslate(targetLanguage: "英语")
        XCTAssertNotNil(vm.pendingAIConfirmation)
        vm.confirmPendingAIAction()
        await waitUntil { vm.translationResult != nil }

        XCTAssertEqual(vm.translatedBySegmentID[seg1.id]?.translatedText, "[英语] \(seg1.text)")
        XCTAssertEqual(vm.translatedBySegmentID[seg2.id]?.translatedText, "[英语] \(seg2.text)")

        // 清理（本地规则模式直接执行，回退片段标注原因）
        vm.requestCleanTranscript()
        await waitUntil { vm.cleaningResult != nil }

        XCTAssertEqual(vm.cleanedBySegmentID[seg1.id]?.cleanedText, "我们今天有 100 个任务。")
        XCTAssertEqual(vm.cleanedBySegmentID[seg2.id]?.isFallback, true)
        XCTAssertEqual(vm.cleanedBySegmentID[seg2.id]?.fallbackReason, .englishMismatch)

        // 验证数据库中的原始片段未被改动
        let storedSegments = try await db.repository.fetchSegmentsAsync(forSession: session.id)
        XCTAssertEqual(storedSegments.map(\.text), [seg1.text, seg2.text])
    }

    // MARK: - 9. 数据库打开失败状态

    func testDatabaseOpenFailureShowsErrorMessage() {
        let store = makeSettingsStore()
        let vm = HistoryViewModel(
            repository: nil,
            searchService: nil,
            settingsStore: store
        )
        XCTAssertNotNil(vm.databaseErrorMessage)
        XCTAssertTrue(vm.visibleSessions.isEmpty)
    }

    // MARK: - 10. 10,000 条片段加载与搜索性能基准

    func testTenThousandSegmentsLoadAndSearchPerformance() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            sleeper: { _ in },
            searchDebounceDuration: .zero
        )
        defer { vm.stopObserving() }

        let insertStart = ContinuousClock.now
        await vm.insertBenchmarkSession(segmentCount: 10_000)
        let insertElapsed = ContinuousClock.now - insertStart

        await waitUntil(timeout: 5.0) { !vm.isLoadingSegments && vm.segments.count == 10_000 }
        XCTAssertEqual(vm.segments.count, 10_000)

        let searchStart = ContinuousClock.now
        vm.searchQuery = "会议纪要"
        await waitUntil(timeout: 5.0) { !vm.isSearching && !vm.searchGroups.isEmpty }
        let searchElapsed = ContinuousClock.now - searchStart

        XCTAssertFalse(vm.searchGroups.isEmpty)
        XCTAssertGreaterThan(vm.searchGroups[0].hits.count, 0)

        // 记录性能数据到测试日志
        print("[F-4 Benchmark] 10,000 segments insert+load: \(insertElapsed), FTS search '会议纪要': \(searchElapsed)")
    }

    // MARK: - 11. D-5 崩溃恢复视图模型测试

    func testCrashRecoveryNoUnfinishedSessionsAfterEmptyCleanup() async throws {
        let db = try ScribeDatabase.inMemory()
        let spy = SpyCrashRecoveryRepository(underlying: db.repository)
        let store = makeSettingsStore()

        // 插入一个已完成会话和一个无片段的未完成会话（应被 cleanupEmptyUnfinishedSessions 清理）
        let finished = SessionRecord(
            id: UUID(),
            title: "已完成会话",
            startedAt: Date().addingTimeInterval(-300),
            endedAt: Date().addingTimeInterval(-100),
            engine: .whisper
        )
        let emptyUnfinished = SessionRecord(
            id: UUID(),
            title: "空崩溃会话",
            startedAt: Date().addingTimeInterval(-50),
            endedAt: nil,
            engine: .whisper
        )
        try await db.repository.insertSessionAsync(finished)
        try await db.repository.insertSessionAsync(emptyUnfinished)

        let vm = HistoryViewModel(
            repository: spy,
            searchService: db.searchService,
            settingsStore: store
        )
        defer { vm.stopObserving() }

        await vm.checkUnfinishedSessions()

        XCTAssertFalse(vm.hasUnfinishedSessions)
        XCTAssertNil(vm.unfinishedSessionsBannerTitle)
        XCTAssertTrue(vm.unfinishedSessions.isEmpty)
        XCTAssertEqual(spy.cleanupCalls, [nil])
        XCTAssertEqual(spy.fetchUnfinishedCalls, [nil])
        let remaining = try await db.repository.fetchSessionAsync(id: emptyUnfinished.id)
        XCTAssertNil(remaining)
    }

    func testCrashRecoveryWithUnfinishedSessionsRecoverAndDiscardAll() async throws {
        let db = try ScribeDatabase.inMemory()
        let spy = SpyCrashRecoveryRepository(underlying: db.repository)
        let store = makeSettingsStore()

        let u1 = SessionRecord(
            id: UUID(),
            title: "崩溃会话一",
            startedAt: Date().addingTimeInterval(-200),
            endedAt: nil,
            engine: .whisper
        )
        let u2 = SessionRecord(
            id: UUID(),
            title: "崩溃会话二",
            startedAt: Date().addingTimeInterval(-100),
            endedAt: nil,
            engine: .appleSpeech
        )
        try await db.repository.insertSessionAsync(u1)
        try await db.repository.insertSessionAsync(u2)
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .remote, start: 0, end: 12.5, text: "第一段内容", isFinal: true),
            forSession: u1.id
        )
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .me, start: 0, end: 8.0, text: "第二段内容", isFinal: true),
            forSession: u2.id
        )

        let vm = HistoryViewModel(
            repository: spy,
            searchService: db.searchService,
            settingsStore: store
        )
        defer { vm.stopObserving() }

        await vm.checkUnfinishedSessions()

        XCTAssertTrue(vm.hasUnfinishedSessions)
        XCTAssertEqual(vm.visibleUnfinishedSessions.count, 2)
        XCTAssertEqual(
            vm.unfinishedSessionsBannerTitle,
            String(format: NSLocalizedString("发现 %d 个未正常结束的会话", comment: ""), 2)
        )

        // 逐个查看：选中首个未完成会话
        vm.inspectFirstUnfinishedSession()
        XCTAssertEqual(vm.selectedSessionID, u2.id) // 按开始时间倒序
        XCTAssertTrue(vm.isRecoverableUnfinishedSession(u2))

        // 单个恢复
        await vm.recoverSession(id: u2.id)
        XCTAssertEqual(spy.recoverCalls, [u2.id])
        XCTAssertEqual(vm.visibleUnfinishedSessions.count, 1)
        XCTAssertEqual(
            vm.unfinishedSessionsBannerTitle,
            String(format: NSLocalizedString("发现 %d 个未正常结束的会话", comment: ""), 1)
        )

        // 恢复全部（剩余 u1）
        await vm.recoverAllUnfinishedSessions()
        XCTAssertEqual(spy.recoverCalls, [u2.id, u1.id])
        XCTAssertFalse(vm.hasUnfinishedSessions)
        XCTAssertNil(vm.unfinishedSessionsBannerTitle)

        let recovered1 = try await db.repository.fetchSessionAsync(id: u1.id)
        XCTAssertNotNil(recovered1?.endedAt)
        XCTAssertTrue(recovered1?.title.hasSuffix("(已恢复)") == true)
    }

    func testCrashRecoveryUndoDeleteAndDiscardCallsRepositoryDiscard() async throws {
        let db = try ScribeDatabase.inMemory()
        let spy = SpyCrashRecoveryRepository(underlying: db.repository)
        let store = makeSettingsStore()
        let sleeper = ControlledSleeper()

        let u1 = SessionRecord(
            id: UUID(),
            title: "待删除崩溃会话",
            startedAt: Date().addingTimeInterval(-120),
            endedAt: nil,
            engine: .whisper
        )
        let u2 = SessionRecord(
            id: UUID(),
            title: "批量丢弃崩溃会话",
            startedAt: Date().addingTimeInterval(-60),
            endedAt: nil,
            engine: .whisper
        )
        try await db.repository.insertSessionAsync(u1)
        try await db.repository.insertSessionAsync(u2)
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .me, start: 0, end: 5, text: "内容1", isFinal: true),
            forSession: u1.id
        )
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .me, start: 0, end: 5, text: "内容2", isFinal: true),
            forSession: u2.id
        )

        let vm = HistoryViewModel(
            repository: spy,
            searchService: db.searchService,
            settingsStore: store,
            sleeper: { try await sleeper.sleep($0) },
            undoDeleteDuration: .seconds(5)
        )
        defer { vm.stopObserving() }

        await vm.checkUnfinishedSessions()
        XCTAssertEqual(vm.visibleUnfinishedSessions.count, 2)

        // 1. 详情页触发可撤销删除 -> 5 秒内先隐藏，撤销后恢复可见
        vm.requestDeleteSession(u1)
        await sleeper.waitUntilRecorded(count: 1)
        XCTAssertEqual(vm.visibleUnfinishedSessions.count, 1)
        XCTAssertTrue(spy.discardCalls.isEmpty)

        vm.undoDelete()
        XCTAssertEqual(vm.visibleUnfinishedSessions.count, 2)

        // 2. 再次删除并让 5 秒倒计时结束 -> 调用 discard(sessionId:)
        vm.requestDeleteSession(u1)
        await sleeper.waitUntilRecorded(count: 2)
        await sleeper.resumeNext()
        await waitUntil { spy.discardCalls == [u1.id] }

        // 3. 横幅「删除」-> 调用 discard(sessionId:) 清理剩余未完成会话
        await vm.discardAllUnfinishedSessions()
        XCTAssertEqual(spy.discardCalls, [u1.id, u2.id])
        XCTAssertFalse(vm.hasUnfinishedSessions)
    }

    func testDeletingCompletedAndUnfinishedSessionsRemovesAudioFiles() async throws {
        let tempBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HistoryViewModelAudioDelete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBaseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBaseDir) }

        let db = try ScribeDatabase(
            writer: try ScribeDatabase.makeInMemory(),
            audioBaseDirectoryURL: tempBaseDir
        )
        let store = makeSettingsStore()

        let completed = SessionRecord(
            id: UUID(),
            title: "已完成带录音会话",
            startedAt: Date().addingTimeInterval(-300),
            endedAt: Date().addingTimeInterval(-200),
            engine: .whisper
        )
        let unfinishedSingle = SessionRecord(
            id: UUID(),
            title: "未完成单删会话",
            startedAt: Date().addingTimeInterval(-150),
            endedAt: nil,
            engine: .whisper
        )
        let unfinishedBatch = SessionRecord(
            id: UUID(),
            title: "未完成批量丢弃会话",
            startedAt: Date().addingTimeInterval(-60),
            endedAt: nil,
            engine: .whisper
        )

        for session in [completed, unfinishedSingle, unfinishedBatch] {
            try await db.repository.insertSessionAsync(session)
            let audioDir = AudioArchiveWriter.sessionDirectoryURL(
                for: session.id,
                baseDirectoryURL: tempBaseDir
            )
            try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
            let audioFile = audioDir.appendingPathComponent("recording.m4a")
            try Data("mock-m4a".utf8).write(to: audioFile)
            XCTAssertTrue(FileManager.default.fileExists(atPath: audioFile.path))
        }

        // 未完成会话需有片段，避免 checkUnfinishedSessions 将其作为空会话清理
        for id in [unfinishedSingle.id, unfinishedBatch.id] {
            try await db.repository.saveSegmentAsync(
                Segment(speaker: .me, start: 0, end: 2, text: "片段", isFinal: true),
                forSession: id
            )
        }

        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store
        )
        defer { vm.stopObserving() }

        await waitUntil { vm.visibleSessions.count == 1 }
        await vm.checkUnfinishedSessions()
        XCTAssertEqual(vm.visibleUnfinishedSessions.count, 2)

        // 1. 删除已完成会话（走 deleteSessionAsync）-> 录音目录一并删除
        vm.requestDeleteSession(completed)
        await vm.commitPendingDeletionImmediately()
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: AudioArchiveWriter.sessionDirectoryURL(
                    for: completed.id,
                    baseDirectoryURL: tempBaseDir
                ).path
            ),
            "删除已完成会话后录音目录应不存在"
        )

        // 2. 删除单个未完成会话（走 discard(sessionId:)）-> 录音目录一并删除
        vm.requestDeleteSession(unfinishedSingle)
        await vm.commitPendingDeletionImmediately()
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: AudioArchiveWriter.sessionDirectoryURL(
                    for: unfinishedSingle.id,
                    baseDirectoryURL: tempBaseDir
                ).path
            ),
            "丢弃单个未完成会话后录音目录应不存在"
        )

        // 3. 批量丢弃剩余未完成会话（走 discard(sessionId:)）-> 录音目录一并删除
        await vm.discardAllUnfinishedSessions()
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: AudioArchiveWriter.sessionDirectoryURL(
                    for: unfinishedBatch.id,
                    baseDirectoryURL: tempBaseDir
                ).path
            ),
            "批量丢弃未完成会话后录音目录应不存在"
        )
    }

    func testCrashRecoveryExcludesActiveRecordingSession() async throws {
        let db = try ScribeDatabase.inMemory()
        let spy = SpyCrashRecoveryRepository(underlying: db.repository)
        let store = makeSettingsStore()

        let active = SessionRecord(
            id: UUID(),
            title: "正在录制中的会话",
            startedAt: Date(),
            endedAt: nil,
            engine: .whisper
        )
        let crashed = SessionRecord(
            id: UUID(),
            title: "历史崩溃会话",
            startedAt: Date().addingTimeInterval(-300),
            endedAt: nil,
            engine: .whisper
        )
        try await db.repository.insertSessionAsync(active)
        try await db.repository.insertSessionAsync(crashed)
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .remote, start: 0, end: 4, text: "崩溃前片段", isFinal: true),
            forSession: crashed.id
        )

        let vm = HistoryViewModel(
            repository: spy,
            searchService: db.searchService,
            settingsStore: store
        )
        defer { vm.stopObserving() }

        await vm.checkUnfinishedSessions(excluding: active.id)

        XCTAssertEqual(spy.cleanupCalls, [active.id])
        XCTAssertEqual(spy.fetchUnfinishedCalls, [active.id])
        XCTAssertEqual(vm.visibleUnfinishedSessions.map(\.id), [crashed.id])
        XCTAssertFalse(vm.isRecoverableUnfinishedSession(active))
        XCTAssertTrue(vm.isRecoverableUnfinishedSession(crashed))
        let activeInDB = try await db.repository.fetchSessionAsync(id: active.id)
        XCTAssertNotNil(activeInDB)
    }

    func testScheduleAudioRecoveryIdempotentSkipsFinishingAndRetriesAfterLeavingSession() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let tempBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeD7bTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBaseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBaseDir) }

        let sessionID = UUID()
        let session = SessionRecord(
            id: sessionID,
            title: "崩溃录音会话",
            startedAt: Date().addingTimeInterval(-30),
            endedAt: Date(),
            engine: .whisper,
            audioPath: nil
        )
        try await db.repository.insertSessionAsync(session)

        // 创建 me.caf 占位以触发修复逻辑
        let sessionDir = AudioArchiveWriter.sessionDirectoryURL(for: sessionID, baseDirectoryURL: tempBaseDir)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: sessionDir.appendingPathComponent("me.caf").path, contents: Data([1, 2, 3]))

        let counterLock = NSLock()
        var runCount = 0
        var shouldFail = true

        let playerController = SessionAudioPlayerController(baseDirectoryURLProvider: { tempBaseDir })
        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            audioPlayerController: playerController,
            audioRecoveryRunner: { dir in
                let failNow = counterLock.withLock { () -> Bool in
                    runCount += 1
                    return shouldFail
                }
                if failNow {
                    throw StorageError.invalidData("simulated caf error")
                }
                return AudioArchiveRecoveryResult(
                    sessionDirectory: dir,
                    meStatus: .recoveredFromCAF,
                    remoteStatus: .missing
                )
            }
        )
        defer { vm.stopObserving() }

        // 1. 保存中会话跳过修复且标记 isSelectedSessionFinishingAudio
        vm.updateFinishingAudioSessionIDs([sessionID])
        vm.selectedSessionID = sessionID
        XCTAssertTrue(vm.isSelectedSessionFinishingAudio)
        XCTAssertNil(vm.scheduleAudioRecoveryIfNeeded(for: session))
        XCTAssertEqual(counterLock.withLock { runCount }, 0)

        // 2. 保存完成后触发一次修复（本次模拟失败）
        vm.updateFinishingAudioSessionIDs([])
        XCTAssertFalse(vm.isSelectedSessionFinishingAudio)
        await vm.scheduleAudioRecoveryIfNeeded(for: session)?.value
        XCTAssertEqual(counterLock.withLock { runCount }, 1)

        // 3. 停留在同一会话上再次调度，因失败记录未清除而不再重复执行
        XCTAssertNil(vm.scheduleAudioRecoveryIfNeeded(for: session))
        XCTAssertEqual(counterLock.withLock { runCount }, 1)

        // 4. 离开会话后清除失败记录，再次选中并模拟成功，可重试一次并更新 audioPath
        counterLock.withLock { shouldFail = false }
        vm.selectedSessionID = nil
        vm.selectedSessionID = sessionID
        await vm.scheduleAudioRecoveryIfNeeded(for: session)?.value
        XCTAssertEqual(counterLock.withLock { runCount }, 2)
        XCTAssertTrue(vm.didRecoverAudio(for: sessionID))

        let updated = try await db.repository.fetchSessionAsync(id: sessionID)
        XCTAssertEqual(updated?.audioPath, AudioArchiveWriter.relativeAudioPath(for: sessionID))
    }

    func testCrashRecoveryRunsAudioRecoveryOnceWithoutBlockingStartupCheck() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let tempBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeD7bCrash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBaseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBaseDir) }

        let sessionID = UUID()
        let crashed = SessionRecord(
            id: sessionID,
            title: "崩溃待恢复",
            startedAt: Date().addingTimeInterval(-30),
            endedAt: nil,
            engine: .whisper,
            audioPath: nil
        )
        try await db.repository.insertSessionAsync(crashed)
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .me, start: 0, end: 2, text: "崩溃前片段", isFinal: true),
            forSession: sessionID
        )

        let sessionDir = AudioArchiveWriter.sessionDirectoryURL(for: sessionID, baseDirectoryURL: tempBaseDir)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let cafURL = sessionDir.appendingPathComponent("me.caf")
        FileManager.default.createFile(atPath: cafURL.path, contents: Data([1, 2, 3]))

        let gate = RecoveryAsyncGate()
        let runCounter = LockedCounter()
        let playerController = SessionAudioPlayerController(
            playerFactory: { url in StubHistoryAudioPlayer(url: url, duration: 5.0) },
            baseDirectoryURLProvider: { tempBaseDir }
        )

        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            audioPlayerController: playerController,
            audioRecoveryRunner: { dir in
                runCounter.increment()
                await gate.enterAndWait()
                let m4aURL = dir.appendingPathComponent("me.m4a")
                FileManager.default.createFile(atPath: m4aURL.path, contents: Data("m4a".utf8))
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("me.caf"))
                return AudioArchiveRecoveryResult(
                    sessionDirectory: dir,
                    meStatus: .recoveredFromCAF,
                    remoteStatus: .missing
                )
            }
        )
        defer { vm.stopObserving() }

        // 启动检测不阻塞，也不触发 audioRecoveryRunner
        await vm.checkUnfinishedSessions()
        XCTAssertEqual(runCounter.value, 0)
        XCTAssertEqual(vm.visibleUnfinishedSessions.map(\.id), [sessionID])

        // 选中并恢复会话：恢复期间 isSelectedSessionRecoveringAudio == true
        vm.selectedSessionID = sessionID
        let recoverTask = Task { @MainActor in
            await vm.recoverSession(id: sessionID)
        }
        await gate.waitUntilEntered()
        XCTAssertTrue(vm.isSelectedSessionRecoveringAudio)
        XCTAssertEqual(runCounter.value, 1)

        await gate.release()
        await recoverTask.value

        XCTAssertFalse(vm.isSelectedSessionRecoveringAudio)
        XCTAssertEqual(runCounter.value, 1)
        XCTAssertTrue(vm.isAudioPlayable)
        XCTAssertTrue(vm.didRecoverAudio(for: sessionID))
    }

    func testCrashRecoveryAudioFailureLogsOnlyAndSessionStillRecoversUnavailable() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let tempBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeD7bFail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBaseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBaseDir) }

        let sessionID = UUID()
        let crashed = SessionRecord(
            id: sessionID,
            title: "修复失败会话",
            startedAt: Date().addingTimeInterval(-30),
            endedAt: nil,
            engine: .whisper,
            audioPath: AudioArchiveWriter.relativeAudioPath(for: sessionID)
        )
        try await db.repository.insertSessionAsync(crashed)
        try await db.repository.saveSegmentAsync(
            Segment(speaker: .remote, start: 0, end: 2, text: "内容", isFinal: true),
            forSession: sessionID
        )

        let sessionDir = AudioArchiveWriter.sessionDirectoryURL(for: sessionID, baseDirectoryURL: tempBaseDir)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: sessionDir.appendingPathComponent("me.caf").path, contents: Data([1, 2]))

        let playerController = SessionAudioPlayerController(baseDirectoryURLProvider: { tempBaseDir })
        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            audioPlayerController: playerController,
            audioRecoveryRunner: { _ in
                throw StorageError.invalidData("corrupt caf")
            }
        )
        defer { vm.stopObserving() }

        vm.selectedSessionID = sessionID
        await vm.recoverSession(id: sessionID)

        XCTAssertNil(vm.recoveryErrorMessage)
        XCTAssertTrue(vm.unfinishedSessions.isEmpty)
        let recoveredInDB = try await db.repository.fetchSessionAsync(id: sessionID)
        XCTAssertNotNil(recoveredInDB?.endedAt)
        if case .unavailable = vm.audioAvailability {
            // pass
        } else {
            XCTFail("Expected .unavailable when recovery fails and no m4a exists, got \(vm.audioAvailability)")
        }
    }

    func testNormalSessionWithExistingM4aSkipsRecoveryAndNoPlayableTracksRemainsUnavailable() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let tempBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeD7bSkip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBaseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBaseDir) }

        // 1. 已有 m4a 无 caf -> 不触发修复
        let m4aID = UUID()
        let m4aDir = AudioArchiveWriter.sessionDirectoryURL(for: m4aID, baseDirectoryURL: tempBaseDir)
        try FileManager.default.createDirectory(at: m4aDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: m4aDir.appendingPathComponent("me.m4a").path, contents: Data("m4a".utf8))
        let m4aSession = SessionRecord(
            id: m4aID,
            title: "正常完成有m4a",
            startedAt: Date().addingTimeInterval(-10),
            endedAt: Date(),
            engine: .whisper,
            audioPath: AudioArchiveWriter.relativeAudioPath(for: m4aID)
        )
        try await db.repository.insertSessionAsync(m4aSession)

        // 2. 只有 caf 且修复返回 hasPlayableAudio == false -> 保持不可用
        let emptyCafID = UUID()
        let emptyCafDir = AudioArchiveWriter.sessionDirectoryURL(for: emptyCafID, baseDirectoryURL: tempBaseDir)
        try FileManager.default.createDirectory(at: emptyCafDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: emptyCafDir.appendingPathComponent("me.caf").path, contents: Data([0]))
        let emptyCafSession = SessionRecord(
            id: emptyCafID,
            title: "空caf",
            startedAt: Date().addingTimeInterval(-10),
            endedAt: Date(),
            engine: .whisper,
            audioPath: nil
        )
        try await db.repository.insertSessionAsync(emptyCafSession)

        let runCounter = LockedCounter()
        let playerController = SessionAudioPlayerController(
            playerFactory: { url in StubHistoryAudioPlayer(url: url, duration: 5.0) },
            baseDirectoryURLProvider: { tempBaseDir }
        )
        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            audioPlayerController: playerController,
            audioRecoveryRunner: { dir in
                runCounter.increment()
                return AudioArchiveRecoveryResult(
                    sessionDirectory: dir,
                    meStatus: .missing,
                    remoteStatus: .missing
                )
            }
        )
        defer { vm.stopObserving() }

        XCTAssertNil(vm.scheduleAudioRecoveryIfNeeded(for: m4aSession))
        XCTAssertEqual(runCounter.value, 0)

        vm.selectedSessionID = emptyCafID
        await vm.scheduleAudioRecoveryIfNeeded(for: emptyCafSession)?.value
        XCTAssertEqual(runCounter.value, 1)
        XCTAssertFalse(vm.isAudioPlayable)
        let fetchedEmpty = try await db.repository.fetchSessionAsync(id: emptyCafID)
        XCTAssertNil(fetchedEmpty?.audioPath)
    }

    func testFinishingSessionSkipsRecoveryThenPlayableOrRecoversCAFOnReopen() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let tempBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeD7bFinish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBaseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBaseDir) }

        let sessionID = UUID()
        let sessionDir = AudioArchiveWriter.sessionDirectoryURL(for: sessionID, baseDirectoryURL: tempBaseDir)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: sessionDir.appendingPathComponent("me.caf").path, contents: Data([1, 2]))

        let session = SessionRecord(
            id: sessionID,
            title: "保存中会话",
            startedAt: Date().addingTimeInterval(-10),
            endedAt: Date(),
            engine: .whisper,
            audioPath: nil
        )
        try await db.repository.insertSessionAsync(session)

        let runCounter = LockedCounter()
        let playerController = SessionAudioPlayerController(
            playerFactory: { url in StubHistoryAudioPlayer(url: url, duration: 5.0) },
            baseDirectoryURLProvider: { tempBaseDir }
        )
        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            audioPlayerController: playerController,
            audioRecoveryRunner: { dir in
                runCounter.increment()
                FileManager.default.createFile(atPath: dir.appendingPathComponent("me.m4a").path, contents: Data("m4a".utf8))
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("me.caf"))
                return AudioArchiveRecoveryResult(
                    sessionDirectory: dir,
                    meStatus: .recoveredFromCAF,
                    remoteStatus: .missing
                )
            }
        )
        defer { vm.stopObserving() }
        await waitUntil { vm.visibleSessions.count == 1 }

        // A. finish 进行中打开详情：不调用修复、显示保存中
        vm.updateFinishingAudioSessionIDs([sessionID])
        vm.selectedSessionID = sessionID
        XCTAssertTrue(vm.isSelectedSessionFinishingAudio)
        XCTAssertNil(vm.scheduleAudioRecoveryIfNeeded(for: session))
        XCTAssertEqual(runCounter.value, 0)

        // B. finish 后仍只有 CAF -> 离开再打开（或调用 schedule）才触发一次修复并变为可播放
        vm.updateFinishingAudioSessionIDs([])
        XCTAssertFalse(vm.isSelectedSessionFinishingAudio)
        vm.selectedSessionID = nil
        vm.selectedSessionID = sessionID
        await vm.scheduleAudioRecoveryIfNeeded(for: session)?.value
        XCTAssertEqual(runCounter.value, 1)
        XCTAssertTrue(vm.isAudioPlayable)
    }

    func testSummaryPreviewTruncationAndFullSummarySheetState() async throws {
        XCTAssertFalse(HistoryViewModel.shouldTruncateSummaryPreview(""))
        XCTAssertFalse(HistoryViewModel.shouldTruncateSummaryPreview("   \n  "))
        XCTAssertFalse(HistoryViewModel.shouldTruncateSummaryPreview("短摘要：本次会议确认下周发布计划。"))
        XCTAssertFalse(HistoryViewModel.shouldTruncateSummaryPreview("1\n2\n3\n4\n5\n6"))
        XCTAssertTrue(HistoryViewModel.shouldTruncateSummaryPreview("1\n2\n3\n4\n5\n6\n7"))
        XCTAssertTrue(HistoryViewModel.shouldTruncateSummaryPreview(String(repeating: "a", count: 241)))

        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store
        )
        defer { vm.stopObserving() }

        let emptyID = UUID()
        let longID = UUID()
        let longBody = String(repeating: "这是一段长摘要正文。", count: 60)
        let longMarkdown = """
        \(longBody)

        ## 待办事项
        - [00:10] 跟进发布验收
        """

        try await db.repository.insertSessionAsync(SessionRecord(
            id: emptyID,
            title: "无摘要",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_000_100),
            engine: .whisper,
            summary: nil
        ))
        try await db.repository.insertSessionAsync(SessionRecord(
            id: longID,
            title: "有长摘要",
            startedAt: Date(timeIntervalSince1970: 1_700_000_200),
            endedAt: Date(timeIntervalSince1970: 1_700_000_500),
            engine: .appleSpeech,
            summary: longMarkdown
        ))

        await waitUntil { vm.visibleSessions.count == 2 }

        vm.selectedSessionID = emptyID
        XCTAssertEqual(vm.selectedSummaryBody, "")
        XCTAssertFalse(vm.shouldShowExpandSummaryButton)
        vm.presentFullSummarySheet()
        XCTAssertFalse(vm.isShowingFullSummarySheet, "无摘要会话不应打开全文弹窗")

        vm.selectedSessionID = longID
        XCTAssertEqual(vm.selectedSummaryBody, longBody)
        XCTAssertTrue(vm.shouldShowExpandSummaryButton)
        vm.presentFullSummarySheet()
        XCTAssertTrue(vm.isShowingFullSummarySheet)

        vm.dismissFullSummarySheet()
        XCTAssertFalse(vm.isShowingFullSummarySheet)

        vm.presentFullSummarySheet()
        XCTAssertTrue(vm.isShowingFullSummarySheet)
        vm.selectedSessionID = emptyID
        XCTAssertFalse(vm.isShowingFullSummarySheet, "切换会话后应自动关闭全文弹窗")
    }

    func testHistoryWindowLayoutWithLongSummaryAndActionItems() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = makeSettingsStore()
        let vm = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store
        )
        defer { vm.stopObserving() }

        let plainID = UUID()
        let longID = UUID()

        let plainSession = SessionRecord(
            id: plainID,
            title: "无摘要会话",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_000_600),
            engine: .whisper,
            summary: nil
        )

        let paragraph = String(repeating: "这是一段用于测试长摘要布局的中文会议纪要内容，包含产品设计、性能指标与跨团队协作结论。", count: 100)
        let longUnspacedURL = "https://example.com/" + String(repeating: "very-long-unspaced-segment-", count: 18)
        var actionLines: [String] = ["## 待办事项"]
        for i in 1...30 {
            actionLines.append("- [00:\(String(format: "%02d", i))] 待办事项 \(i)：跟进历史窗口布局与滚动性能验证")
        }
        let longSummary = paragraph + "\n\n" + longUnspacedURL + "\n\n" + actionLines.joined(separator: "\n")
        XCTAssertGreaterThanOrEqual(longSummary.count, 4000)

        let longSession = SessionRecord(
            id: longID,
            title: "长摘要测试会话",
            startedAt: Date(timeIntervalSince1970: 1_700_003_600),
            endedAt: Date(timeIntervalSince1970: 1_700_007_200),
            engine: .appleSpeech,
            summary: longSummary
        )

        try await db.repository.insertSessionAsync(plainSession)
        try await db.repository.insertSessionAsync(longSession)

        let plainSegments = (0..<50).map { idx in
            Segment(
                speaker: idx % 2 == 0 ? .me : .remote,
                start: TimeInterval(idx * 5),
                end: TimeInterval(idx * 5 + 4),
                text: "无摘要会话片段 \(idx)"
            )
        }
        let longSegments = (0..<200).map { idx in
            Segment(
                speaker: idx % 2 == 0 ? .me : .remote,
                start: TimeInterval(idx * 5),
                end: TimeInterval(idx * 5 + 4),
                text: "长摘要会话片段 \(idx)：讨论系统架构与界面响应表现。"
            )
        }
        try await db.repository.saveSegmentsAsync(plainSegments, forSession: plainID)
        try await db.repository.saveSegmentsAsync(longSegments, forSession: longID)

        await waitUntil { vm.visibleSessions.count == 2 }

        let hosting = NSHostingController(rootView: HistoryWindowView(viewModel: vm))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func pumpLayout(seconds: TimeInterval = 0.2) {
            let until = Date().addingTimeInterval(seconds)
            while Date() < until {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                window.layoutIfNeeded()
            }
        }

        pumpLayout()

        vm.selectedSessionID = plainID
        await waitUntil { vm.segments.count == 50 }
        pumpLayout()
        XCTAssertLessThanOrEqual(hosting.view.frame.height, 680)
        XCTAssertLessThanOrEqual(hosting.view.frame.width, 1000)

        vm.selectedSessionID = longID
        await waitUntil { vm.segments.count == 200 }
        pumpLayout(seconds: 0.35)
        XCTAssertEqual(vm.actionItems.count, 30)
        XCTAssertTrue(vm.shouldShowExpandSummaryButton)
        XCTAssertLessThanOrEqual(hosting.view.frame.height, 680, "长摘要+30条待办不应撑大窗口高度")
        XCTAssertLessThanOrEqual(hosting.view.frame.width, 1000, "超长无空格URL不应撑宽窗口")

        window.setContentSize(NSSize(width: 1120, height: 740))
        pumpLayout(seconds: 0.25)
        XCTAssertLessThanOrEqual(hosting.view.frame.height, 740)
        XCTAssertLessThanOrEqual(hosting.view.frame.width, 1120)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private actor RecoveryAsyncGate {
    private var entered = false
    private var released = false
    private var enterContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        for cont in enterContinuations { cont.resume() }
        enterContinuations.removeAll()
        if !released {
            await withCheckedContinuation { cont in
                releaseContinuations.append(cont)
            }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { cont in
            enterContinuations.append(cont)
        }
    }

    func release() {
        released = true
        for cont in releaseContinuations { cont.resume() }
        releaseContinuations.removeAll()
    }
}

private final class StubHistoryAudioPlayer: SingleTrackAudioPlaying {
    let url: URL
    let duration: TimeInterval
    var currentTime: TimeInterval = 0
    var isPlaying: Bool = false
    var volume: Float = 1.0
    init(url: URL, duration: TimeInterval) {
        self.url = url
        self.duration = duration
    }
    @discardableResult
    func prepareToPlay() -> Bool { true }
    @discardableResult
    func play() -> Bool { isPlaying = true; return true }
    func pause() { isPlaying = false }
    func stop() { isPlaying = false; currentTime = 0 }
    func seek(to time: TimeInterval) { currentTime = min(max(0, time), duration) }
}

/// 崩溃恢复仓储间谍：转发真实内存库操作，同时记录 D-5 接口调用参数。
private final class SpyCrashRecoveryRepository: ScribeRepository, @unchecked Sendable {
    private let underlying: any ScribeRepository
    private let lock = NSLock()
    private var _cleanupCalls: [UUID?] = []
    private var _fetchUnfinishedCalls: [UUID?] = []
    private var _recoverCalls: [UUID] = []
    private var _discardCalls: [UUID] = []

    var cleanupCalls: [UUID?] { lock.withLock { _cleanupCalls } }
    var fetchUnfinishedCalls: [UUID?] { lock.withLock { _fetchUnfinishedCalls } }
    var recoverCalls: [UUID] { lock.withLock { _recoverCalls } }
    var discardCalls: [UUID] { lock.withLock { _discardCalls } }

    init(underlying: any ScribeRepository) {
        self.underlying = underlying
    }

    func insertSession(_ session: SessionRecord) throws { try underlying.insertSession(session) }
    func updateSession(_ session: SessionRecord) throws { try underlying.updateSession(session) }
    func saveSession(_ session: SessionRecord) throws { try underlying.saveSession(session) }
    func deleteSession(id: UUID) throws { try underlying.deleteSession(id: id) }
    func fetchSession(id: UUID) throws -> SessionRecord? { try underlying.fetchSession(id: id) }
    func fetchAllSessions() throws -> [SessionRecord] { try underlying.fetchAllSessions() }
    func saveSegment(_ segment: Segment, forSession sessionId: UUID) throws { try underlying.saveSegment(segment, forSession: sessionId) }
    func saveSegments(_ segments: [Segment], forSession sessionId: UUID) throws { try underlying.saveSegments(segments, forSession: sessionId) }
    func deleteSegment(id: UUID) throws { try underlying.deleteSegment(id: id) }
    func deleteSegments(forSession sessionId: UUID) throws { try underlying.deleteSegments(forSession: sessionId) }
    func fetchSegment(id: UUID) throws -> Segment? { try underlying.fetchSegment(id: id) }
    func fetchStoredSegment(id: UUID) throws -> StoredSegment? { try underlying.fetchStoredSegment(id: id) }
    func fetchSegments(forSession sessionId: UUID) throws -> [Segment] { try underlying.fetchSegments(forSession: sessionId) }
    func fetchStoredSegments(forSession sessionId: UUID) throws -> [StoredSegment] { try underlying.fetchStoredSegments(forSession: sessionId) }
    func fetchHotwords() throws -> [HotwordRecord] { try underlying.fetchHotwords() }
    func saveHotword(_ hotword: HotwordRecord) throws -> HotwordRecord { try underlying.saveHotword(hotword) }
    func deleteHotword(id: Int64) throws { try underlying.deleteHotword(id: id) }
    func deleteHotword(word: String) throws { try underlying.deleteHotword(word: word) }
    func settingValue(forKey key: String) throws -> String? { try underlying.settingValue(forKey: key) }
    func setSettingValue(_ value: String?, forKey key: String) throws { try underlying.setSettingValue(value, forKey: key) }
    func observeSessionsStream() -> AsyncStream<[SessionRecord]> { underlying.observeSessionsStream() }
    func observeSegmentsStream(forSession sessionId: UUID) -> AsyncStream<[Segment]> { underlying.observeSegmentsStream(forSession: sessionId) }

    func fetchUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> [UnfinishedSession] {
        lock.withLock { _fetchUnfinishedCalls.append(activeSessionId) }
        return try await underlying.fetchUnfinishedSessions(excluding: activeSessionId)
    }

    func recover(sessionId: UUID) async throws -> SessionRecord {
        lock.withLock { _recoverCalls.append(sessionId) }
        return try await underlying.recover(sessionId: sessionId)
    }

    func discard(sessionId: UUID) async throws {
        lock.withLock { _discardCalls.append(sessionId) }
        try await underlying.discard(sessionId: sessionId)
    }

    func cleanupEmptyUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> Int {
        lock.withLock { _cleanupCalls.append(activeSessionId) }
        return try await underlying.cleanupEmptyUnfinishedSessions(excluding: activeSessionId)
    }
}
