import Foundation
import Observation
import os
import ScribeAI
import ScribeCore
import ScribeStorage

/// 历史列表、全文搜索与会话详情视图模型（`@Observable`, `@MainActor`）。
///
/// 职责：
/// - 订阅 `ScribeRepository.observeSessionsStream()`，按开始时间倒序维护会话列表；
/// - 支持重命名、可撤销删除（先从列表隐藏，5 秒超时后真正从数据库删除）；
/// - 300 ms 防抖调用 `SearchService`，按会话分组结果，支持点击命中条目跳转并高亮对应片段；
/// - 按需异步加载选中会话的转写片段（支持 1 万条以上片段流畅滚动，未完成会话自动监听新增）；
/// - 支持后台导出（TXT / Markdown / SRT / VTT / JSON）与失败原位提示；
/// - 仅在 F-5 设置启用 AI 后暴露摘要/待办、翻译、清理文本入口，并在网络发送前强制弹出确认对话框。
@Observable
@MainActor
public final class HistoryViewModel {
    // MARK: - 依赖

    private let repository: (any ScribeRepository)?
    private let searchService: (any SearchService)?
    public let settingsStore: SettingsStore
    private let exporter: any HistoryExporting
    private let postProcessorFactory: @Sendable (LLMConfiguration) -> any HistoryPostProcessing
    private let cleanerFactory: @Sendable (CleaningConfiguration, LLMConfiguration?) -> any HistoryCleaning
    private let sleeper: AsyncSleeper
    private let searchDebounceDuration: Duration
    private let undoDeleteDuration: Duration
    private let audioPlayerController: SessionAudioPlayerController
    private let audioRecoveryRunner: @Sendable (URL) async throws -> AudioArchiveRecoveryResult
    private let logger = Logger(subsystem: "com.scribe.app", category: "HistoryViewModel")

    // MARK: - 数据库与会话列表状态

    /// 数据库打开或操作失败时的错误提示（为 nil 表示正常）。
    public private(set) var databaseErrorMessage: String?

    /// 从数据库观察到的全部会话（按开始时间倒序）。
    public private(set) var allSessions: [SessionRecord] = []

    /// 待撤销的删除会话（5 秒内有效）。
    public private(set) var pendingDeletion: PendingSessionDeletion?

    /// 当前界面可见的会话列表（已过滤待删除项）。
    public var visibleSessions: [SessionRecord] {
        guard let pendingID = pendingDeletion?.session.id else {
            return allSessions
        }
        return allSessions.filter { $0.id != pendingID }
    }

    /// 当前选中的会话 ID。
    public var selectedSessionID: UUID? {
        didSet {
            guard oldValue != selectedSessionID else { return }
            if let oldID = oldValue {
                failedAudioRecoverySessionIDs.remove(oldID)
            }
            handleSelectionChanged()
        }
    }

    /// 当前选中的会话记录。
    public var selectedSession: SessionRecord? {
        guard let id = selectedSessionID else { return nil }
        return visibleSessions.first(where: { $0.id == id })
    }

    // MARK: - 搜索状态

    /// 搜索框输入文本（变更时触发 300 ms 防抖搜索）。
    public var searchQuery: String = "" {
        didSet {
            guard oldValue != searchQuery else { return }
            scheduleDebouncedSearch()
        }
    }

    /// 是否正在执行搜索。
    public private(set) var isSearching: Bool = false

    /// 搜索失败提示。
    public private(set) var searchErrorMessage: String?

    /// 按会话分组的搜索结果。
    public private(set) var searchGroups: [SearchSessionGroup] = []

    /// 当前是否处于搜索模式。
    public var isSearchActive: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - 详情片段与高亮跳转状态

    /// 当前会话的转写片段列表（按 start 升序）。
    public private(set) var segments: [Segment] = []

    /// 是否正在加载当前会话片段。
    public private(set) var isLoadingSegments: Bool = false

    /// 片段加载失败提示。
    public private(set) var detailErrorMessage: String?

    /// 当前高亮的片段 ID（点击时间戳或搜索命中跳转后设置）。
    public var highlightedSegmentID: UUID?

    /// 音频正在播放时命中的当前片段 ID（用于播放中实时高亮，D-6c）。
    public private(set) var playingSegmentID: UUID?

    /// 需要滚动定位的目标片段 ID。
    public private(set) var scrollTargetSegmentID: UUID?

    /// 每次跳转自增，确保重复点击同一目标也能触发滚动。
    public private(set) var scrollRequestNonce: Int = 0

    // MARK: - 音频回放状态 (D-6c)

    /// 当前会话的音频可用性状态（`.none` 时界面不显示播放控件，不做假按钮）。
    public private(set) var audioAvailability: SessionAudioAvailability = .none

    /// 当前会话是否应当显示音频播放区域（`.playable` 或 `.unavailable`）。
    public var shouldShowAudioPlayerSection: Bool {
        audioAvailability.shouldShowPlayerSection
    }

    /// 当前会话是否具有可播放的录音。
    public var isAudioPlayable: Bool {
        audioAvailability.isPlayable
    }

    /// 正在后台执行 `AudioArchiveWriter.finish` 保存录音的会话 ID 集合（D-7b 修订 2）。
    public private(set) var finishingAudioSessionIDs: Set<UUID> = []

    /// 正在后台执行 `.caf` 修复转码的会话 ID 集合（D-7b）。
    public private(set) var recoveringAudioSessionIDs: Set<UUID> = []

    /// 当前选中会话是否正在后台保存录音。
    public var isSelectedSessionFinishingAudio: Bool {
        selectedSessionID.map { finishingAudioSessionIDs.contains($0) } ?? false
    }

    /// 当前选中会话是否正在后台修复录音。
    public var isSelectedSessionRecoveringAudio: Bool {
        selectedSessionID.map { recoveringAudioSessionIDs.contains($0) } ?? false
    }

    /// 指定会话是否曾通过 `AudioArchiveRecovery` 从 `.caf` 恢复过音频（D-7b）。
    public func didRecoverAudio(for sessionID: UUID) -> Bool {
        recoveredAudioSessionIDs.contains(sessionID)
    }

    /// 由 `AppModel` 同步正在保存录音的会话 ID 集合（D-7b 修订 2）。
    public func updateFinishingAudioSessionIDs(_ ids: Set<UUID>) {
        let removedIDs = finishingAudioSessionIDs.subtracting(ids)
        finishingAudioSessionIDs = ids
        if let selectedID = selectedSessionID {
            if ids.contains(selectedID) {
                stopAudioPlaybackAndUnload()
            } else if removedIDs.contains(selectedID) {
                reloadAudioPlayerForSelectedSession()
                if let session = selectedSession {
                    scheduleAudioRecoveryIfNeeded(for: session)
                }
            }
        }
    }

    /// 录音是否正在播放中。
    public private(set) var isAudioPlaying: Bool = false

    /// 当前音频播放进度（秒，相对会话起点 0.0）。
    public private(set) var audioCurrentTime: TimeInterval = 0

    /// 当前音频总时长（秒）。
    public private(set) var audioDuration: TimeInterval = 0

    /// 当前音频播放声道模式（混合 / 仅我 / 仅对方）。
    public var audioTrackMode: AudioPlaybackTrackMode = .both {
        didSet {
            guard oldValue != audioTrackMode else { return }
            audioPlayerController.setTrackMode(audioTrackMode)
        }
    }

    /// 我方（麦克风）音轨是否可用。
    public var hasMeAudioTrack: Bool {
        audioPlayerController.hasMeTrack
    }

    /// 对方（系统声音）音轨是否可用。
    public var hasRemoteAudioTrack: Bool {
        audioPlayerController.hasRemoteTrack
    }

    // MARK: - 导出状态

    /// 是否正在后台执行导出。
    public private(set) var isExporting: Bool = false

    /// 导出失败原位提示。
    public private(set) var exportErrorMessage: String?

    /// 导出成功原位提示。
    public private(set) var exportSuccessMessage: String?

    // MARK: - AI 后处理状态

    /// F-5 是否启用了 AI 后处理（未启用时界面不显示 AI 入口）。
    public var isAIEnabled: Bool {
        settingsStore.aiEnabled
    }

    /// 发送前确认对话框模型（非 nil 时弹窗提示范围与目标 host）。
    public var pendingAIConfirmation: AISendConfirmation?

    /// AI 后处理当前进度状态。
    public private(set) var aiStatus: AIProcessingStatus = .idle

    /// AI 后处理原位错误提示。
    public private(set) var aiErrorMessage: String?

    /// 当前会话解析/生成的待办事项列表（来源时间戳可点击跳转）。
    public private(set) var actionItems: [ActionItem] = []

    /// 摘要详情全文弹窗展示状态（F-17）。
    public var isShowingFullSummarySheet: Bool = false

    /// 详情页摘要预览默认最大行数（避免嵌套滚动容器导致的布局膨胀）。
    public static let summaryPreviewLineLimit: Int = 6

    /// 详情页摘要预览触发「展开全文」的字符阈值。
    public static let summaryPreviewCharacterThreshold: Int = 240

    /// 当前选中会话去除待办部分后的纯摘要正文。
    public var selectedSummaryBody: String {
        guard let summary = selectedSession?.summary, !summary.isEmpty else { return "" }
        return SummaryStorageCodec.summaryBodyWithoutActionItems(from: summary)
    }

    /// 当前选中会话的摘要是否需要显示「展开全文」按钮。
    public var shouldShowExpandSummaryButton: Bool {
        Self.shouldTruncateSummaryPreview(selectedSummaryBody)
    }

    /// 判断给定摘要正文在详情卡片中是否会被截断，需要提供「展开全文」入口。
    public static func shouldTruncateSummaryPreview(
        _ text: String,
        lineLimit: Int = summaryPreviewLineLimit,
        characterThreshold: Int = summaryPreviewCharacterThreshold
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.count > characterThreshold {
            return true
        }
        return trimmed.components(separatedBy: .newlines).count > lineLimit
    }

    /// 打开完整摘要弹窗（仅当当前会话存在非空摘要时生效）。
    public func presentFullSummarySheet() {
        guard !selectedSummaryBody.isEmpty else { return }
        isShowingFullSummarySheet = true
    }

    /// 关闭完整摘要弹窗。
    public func dismissFullSummarySheet() {
        isShowingFullSummarySheet = false
    }

    /// 逐片段翻译结果（仅展示，不写库）。
    public private(set) var translationResult: TranslationResult?

    /// 文本清理结果（并排展示原文与清理结果，不修改数据库原始片段）。
    public private(set) var cleaningResult: TranscriptCleaningResult?

    /// 便捷字典：按片段 ID 快速查找翻译结果（O(1) 避免 1 万条渲染卡顿）。
    public private(set) var translatedBySegmentID: [UUID: TranslatedSegment] = [:]

    /// 便捷字典：按片段 ID 快速查找清理结果（O(1) 避免 1 万条渲染卡顿）。
    public private(set) var cleanedBySegmentID: [UUID: CleanedSegment] = [:]

    // MARK: - 崩溃恢复状态 (D-5)

    /// 未正常结束（`endedAt == nil`）且有片段的会话列表。
    public private(set) var unfinishedSessions: [UnfinishedSession] = []

    /// 是否正在后台检测或执行崩溃恢复。
    public private(set) var isCheckingUnfinishedSessions: Bool = false

    /// 崩溃恢复或丢弃操作失败时的错误提示。
    public private(set) var recoveryErrorMessage: String?

    /// 当前正在录制的活跃会话 ID；用于从崩溃恢复列表与详情操作中排除。
    public var activeSessionId: UUID?

    /// 当前界面可见的未正常结束会话（自动排除正在录制的会话与待撤销删除的会话）。
    public var visibleUnfinishedSessions: [UnfinishedSession] {
        let pendingID = pendingDeletion?.session.id
        return unfinishedSessions.filter { item in
            item.id != activeSessionId && item.id != pendingID
        }
    }

    /// 是否存在需要提示恢复的未正常结束会话。
    public var hasUnfinishedSessions: Bool {
        !visibleUnfinishedSessions.isEmpty
    }

    /// 崩溃恢复横幅标题（例如：「发现 2 个未正常结束的会话」）。
    public var unfinishedSessionsBannerTitle: String? {
        let count = visibleUnfinishedSessions.count
        guard count > 0 else { return nil }
        return String(
            format: NSLocalizedString("发现 %d 个未正常结束的会话", comment: ""),
            count
        )
    }

    /// 判断指定会话是否为可恢复/删除的未完成会话（`endedAt == nil` 且非当前录制中的会话）。
    public func isRecoverableUnfinishedSession(_ session: SessionRecord) -> Bool {
        session.endedAt == nil && session.id != activeSessionId
    }

    // MARK: - 内部任务句柄

    private var sessionsObservationTask: Task<Void, Never>?
    private var segmentsLoadTask: Task<Void, Never>?
    private var liveSegmentsObservationTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var undoDeleteTask: Task<Void, Never>?
    private var aiTask: Task<Void, Never>?
    private var audioProgressTimerTask: Task<Void, Never>?
    private var pendingScrollSegmentIDAfterLoad: UUID?
    private var audioRecoveryTasks: [UUID: Task<Void, Never>] = [:]
    private var recoveredAudioSessionIDs: Set<UUID> = []
    private var completedAudioRecoveryCheckSessionIDs: Set<UUID> = []
    private var failedAudioRecoverySessionIDs: Set<UUID> = []

    // MARK: - 初始化

    /// 初始化历史视图模型。
    /// - Parameters:
    ///   - repository: 数据库仓储（为 nil 表示数据库打开失败）。
    ///   - searchService: 全文检索服务。
    ///   - settingsStore: 全局设置存储。
    ///   - databaseErrorMessage: 可选的数据库打开失败说明。
    ///   - exporter: 导出执行器（可注入测试替身）。
    ///   - postProcessorFactory: 会议后处理器工厂（可注入测试替身）。
    ///   - cleanerFactory: 文本清理器工厂（可注入测试替身）。
    ///   - sleeper: 异步休眠函数（可注入测试时钟）。
    ///   - searchDebounceDuration: 搜索防抖时长（默认 300 ms）。
    ///   - undoDeleteDuration: 删除可撤销窗口时长（默认 5 秒）。
    ///   - autoStartObserving: 是否自动开始订阅 `observeSessionsStream()`。
    public init(
        repository: (any ScribeRepository)?,
        searchService: (any SearchService)?,
        settingsStore: SettingsStore,
        databaseErrorMessage: String? = nil,
        exporter: any HistoryExporting = DefaultHistoryExporter(),
        postProcessorFactory: @escaping @Sendable (LLMConfiguration) -> any HistoryPostProcessing = {
            DefaultHistoryPostProcessor(configuration: $0)
        },
        cleanerFactory: @escaping @Sendable (CleaningConfiguration, LLMConfiguration?) -> any HistoryCleaning = {
            DefaultHistoryCleaner(configuration: $0, llmConfiguration: $1)
        },
        sleeper: @escaping AsyncSleeper = defaultAsyncSleeper,
        searchDebounceDuration: Duration = .milliseconds(300),
        undoDeleteDuration: Duration = .seconds(5),
        audioPlayerController: SessionAudioPlayerController? = nil,
        audioRecoveryRunner: @escaping @Sendable (URL) async throws -> AudioArchiveRecoveryResult = {
            try await AudioArchiveRecovery.recoverIfNeeded(sessionDirectory: $0)
        },
        autoStartObserving: Bool = true
    ) {
        self.repository = repository
        self.searchService = searchService
        self.settingsStore = settingsStore
        self.exporter = exporter
        self.postProcessorFactory = postProcessorFactory
        self.cleanerFactory = cleanerFactory
        self.sleeper = sleeper
        self.searchDebounceDuration = searchDebounceDuration
        self.undoDeleteDuration = undoDeleteDuration
        self.audioPlayerController = audioPlayerController ?? SessionAudioPlayerController()
        self.audioRecoveryRunner = audioRecoveryRunner

        if repository == nil {
            self.databaseErrorMessage = databaseErrorMessage
                ?? NSLocalizedString("无法打开历史记录数据库，请检查磁盘空间或文件权限后重试。", comment: "")
        } else {
            self.databaseErrorMessage = databaseErrorMessage
        }

        if autoStartObserving {
            startObservingSessions()
        }
    }

    // MARK: - 会话列表观察

    /// 启动数据库会话列表实时观察流。
    public func startObservingSessions() {
        sessionsObservationTask?.cancel()
        guard let repository else { return }

        let stream = repository.observeSessionsStream()
        sessionsObservationTask = Task { @MainActor [weak self] in
            for await updated in stream {
                guard let self else { break }
                self.applyObservedSessions(updated)
            }
        }
    }

    /// 停止所有后台观察与待定任务（窗口关闭或测试清理时调用）。
    public func stopObserving() {
        sessionsObservationTask?.cancel()
        sessionsObservationTask = nil
        segmentsLoadTask?.cancel()
        segmentsLoadTask = nil
        liveSegmentsObservationTask?.cancel()
        liveSegmentsObservationTask = nil
        searchTask?.cancel()
        searchTask = nil
        aiTask?.cancel()
        aiTask = nil
        stopAudioPlaybackAndUnload()
    }

    private func applyObservedSessions(_ sessions: [SessionRecord]) {
        let previousSelected = selectedSession
        self.allSessions = sessions.sorted { $0.startedAt > $1.startedAt }

        // 同步清理已恢复或已删除的未完成会话条目
        let unfinishedIDs = Set(sessions.filter { $0.endedAt == nil }.map(\.id))
        unfinishedSessions.removeAll { !unfinishedIDs.contains($0.id) }

        // 若当前选中会话的 summary 或 audioPath 更新了，同步刷新
        if let current = selectedSession {
            if actionItems.isEmpty, let summary = current.summary {
                self.actionItems = SummaryStorageCodec.parseActionItems(from: summary, matching: segments)
            }
            if previousSelected?.audioPath != current.audioPath || (previousSelected?.endedAt == nil && current.endedAt != nil) {
                reloadAudioPlayerForSelectedSession()
            }
        } else if let selectedID = selectedSessionID,
                  pendingDeletion?.session.id != selectedID,
                  !allSessions.contains(where: { $0.id == selectedID }) {
            // 选中会话已从库中移除
            self.selectedSessionID = nil
        }
    }

    // MARK: - 重命名与可撤销删除

    /// 重命名指定会话并持久化到数据库。
    public func renameSession(id: UUID, newTitle: String) async {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let repository,
              var session = allSessions.first(where: { $0.id == id }) else {
            return
        }
        session.title = trimmed
        do {
            try await repository.saveSessionAsync(session)
        } catch {
            logger.error("Failed to rename session: \(error.localizedDescription, privacy: .public)")
            detailErrorMessage = String(
                format: NSLocalizedString("重命名失败：%@", comment: ""),
                error.localizedDescription
            )
        }
    }

    /// 请求删除会话：先从列表隐藏，5 秒内可撤销，超时后真正从数据库删除。
    public func requestDeleteSession(_ session: SessionRecord) {
        // 若已有上一个待删除会话，先立即提交删除，避免遗漏
        if pendingDeletion != nil {
            Task { @MainActor [weak self] in
                await self?.commitPendingDeletionImmediately()
            }
        }

        if selectedSessionID == session.id {
            stopAudioPlaybackAndUnload()
            selectedSessionID = nil
        }
        pendingDeletion = PendingSessionDeletion(session: session)

        let targetID = session.id
        let duration = undoDeleteDuration
        let sleepFn = sleeper

        undoDeleteTask?.cancel()
        undoDeleteTask = Task { @MainActor [weak self] in
            do {
                try await sleepFn(duration)
            } catch {
                // 被撤销或取消
                return
            }
            guard let self, self.pendingDeletion?.session.id == targetID else { return }
            await self.performPermanentDelete(id: targetID)
        }
    }

    /// 撤销待删除的会话（5 秒窗口内调用）。
    public func undoDelete() {
        undoDeleteTask?.cancel()
        undoDeleteTask = nil
        pendingDeletion = nil
    }

    /// 立即提交待删除的会话（跳过剩余倒计时）。
    public func commitPendingDeletionImmediately() async {
        undoDeleteTask?.cancel()
        undoDeleteTask = nil
        guard let targetID = pendingDeletion?.session.id else { return }
        await performPermanentDelete(id: targetID)
    }

    private func performPermanentDelete(id: UUID) async {
        pendingDeletion = nil
        undoDeleteTask = nil
        guard let repository else { return }
        let isUnfinished = allSessions.first(where: { $0.id == id })?.endedAt == nil
            || unfinishedSessions.contains(where: { $0.id == id })
        do {
            if isUnfinished {
                try await repository.discard(sessionId: id)
            } else {
                try await repository.deleteSessionAsync(id: id)
            }
            unfinishedSessions.removeAll { $0.id == id }
            allSessions.removeAll { $0.id == id }
        } catch {
            logger.error("Failed to delete session: \(error.localizedDescription, privacy: .public)")
            detailErrorMessage = String(
                format: NSLocalizedString("删除会话失败：%@", comment: ""),
                error.localizedDescription
            )
        }
    }

    // MARK: - 崩溃恢复操作 (D-5)

    /// 清理无片段的空未完成会话并查询剩余未正常结束的会话（排除指定活跃会话）。
    public func checkUnfinishedSessions(excluding activeSessionId: UUID? = nil) async {
        let excludedID = activeSessionId ?? self.activeSessionId
        if let activeSessionId {
            self.activeSessionId = activeSessionId
        }
        guard let repository else { return }

        isCheckingUnfinishedSessions = true
        defer { isCheckingUnfinishedSessions = false }

        do {
            _ = try await repository.cleanupEmptyUnfinishedSessions(excluding: excludedID)
            let fetched = try await repository.fetchUnfinishedSessions(excluding: excludedID)
            let finalExcludedID = self.activeSessionId ?? excludedID
            self.unfinishedSessions = fetched.filter { $0.id != finalExcludedID }
            self.recoveryErrorMessage = nil
        } catch {
            logger.error("Failed to check unfinished sessions: \(error.localizedDescription, privacy: .public)")
            self.recoveryErrorMessage = String(
                format: NSLocalizedString("检查未完成会话失败：%@", comment: ""),
                error.localizedDescription
            )
        }
    }

    /// 恢复指定的未完成会话（补全 `endedAt` 并在标题追加 `(已恢复)`）。
    public func recoverSession(id: UUID) async {
        guard let repository else { return }
        do {
            let updated = try await repository.recover(sessionId: id)
            await scheduleAudioRecoveryIfNeeded(for: updated)?.value
            let latest = (try? await repository.fetchSessionAsync(id: id)) ?? updated
            unfinishedSessions.removeAll { $0.id == id }
            if let index = allSessions.firstIndex(where: { $0.id == id }) {
                allSessions[index] = latest
            }
            if selectedSessionID == id {
                reloadAudioPlayerForSelectedSession()
            }
            recoveryErrorMessage = nil
        } catch {
            logger.error("Failed to recover session: \(error.localizedDescription, privacy: .public)")
            let message = String(
                format: NSLocalizedString("恢复会话失败：%@", comment: ""),
                error.localizedDescription
            )
            recoveryErrorMessage = message
            detailErrorMessage = message
        }
    }

    /// 恢复全部可见的未完成会话。
    public func recoverAllUnfinishedSessions() async {
        guard let repository else { return }
        let targets = visibleUnfinishedSessions
        guard !targets.isEmpty else { return }

        do {
            for item in targets {
                let updated = try await repository.recover(sessionId: item.id)
                await scheduleAudioRecoveryIfNeeded(for: updated)?.value
                let latest = (try? await repository.fetchSessionAsync(id: item.id)) ?? updated
                unfinishedSessions.removeAll { $0.id == item.id }
                if let index = allSessions.firstIndex(where: { $0.id == item.id }) {
                    allSessions[index] = latest
                }
            }
            recoveryErrorMessage = nil
        } catch {
            logger.error("Failed to recover all unfinished sessions: \(error.localizedDescription, privacy: .public)")
            recoveryErrorMessage = String(
                format: NSLocalizedString("批量恢复会话失败：%@", comment: ""),
                error.localizedDescription
            )
        }
    }

    /// 删除全部可见的未完成会话（直接调用 `discard(sessionId:)`）。
    public func discardAllUnfinishedSessions() async {
        guard let repository else { return }
        let targets = visibleUnfinishedSessions
        guard !targets.isEmpty else { return }

        do {
            for item in targets {
                try await repository.discard(sessionId: item.id)
                unfinishedSessions.removeAll { $0.id == item.id }
                allSessions.removeAll { $0.id == item.id }
                if selectedSessionID == item.id {
                    selectedSessionID = nil
                }
            }
            recoveryErrorMessage = nil
        } catch {
            logger.error("Failed to discard all unfinished sessions: \(error.localizedDescription, privacy: .public)")
            recoveryErrorMessage = String(
                format: NSLocalizedString("删除未完成会话失败：%@", comment: ""),
                error.localizedDescription
            )
        }
    }

    /// 逐个查看：清除搜索过滤并在历史窗口中选中首个未完成会话。
    public func inspectFirstUnfinishedSession() {
        guard let first = visibleUnfinishedSessions.first else { return }
        if isSearchActive {
            clearSearch()
        }
        selectedSessionID = first.id
    }

    // MARK: - 搜索（300 ms 防抖 + 按会话分组 + 跳转高亮）

    private func scheduleDebouncedSearch() {
        searchTask?.cancel()
        searchErrorMessage = nil

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            isSearching = false
            searchGroups = []
            return
        }

        guard let searchService else {
            isSearching = false
            searchGroups = []
            return
        }

        isSearching = true
        let debounce = searchDebounceDuration
        let sleepFn = sleeper

        searchTask = Task { @MainActor [weak self] in
            do {
                try await sleepFn(debounce)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }

            do {
                let results = try await searchService.search(
                    query: trimmed,
                    sessionId: nil,
                    sort: .relevance,
                    limit: 100,
                    offset: 0
                )
                guard !Task.isCancelled else { return }
                self.searchGroups = self.groupSearchResults(results)
                self.isSearching = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.logger.error("Search failed: \(error.localizedDescription, privacy: .public)")
                self.searchErrorMessage = String(
                    format: NSLocalizedString("搜索失败：%@", comment: ""),
                    error.localizedDescription
                )
                self.searchGroups = []
                self.isSearching = false
            }
        }
    }

    private func groupSearchResults(_ results: [SearchResult]) -> [SearchSessionGroup] {
        let sessionMap = Dictionary(uniqueKeysWithValues: visibleSessions.map { ($0.id, $0) })
        let pendingID = pendingDeletion?.session.id

        var groupedOrder: [UUID] = []
        var groupedHits: [UUID: [SearchResult]] = [:]

        for hit in results {
            if hit.sessionId == pendingID { continue }
            if groupedHits[hit.sessionId] == nil {
                groupedOrder.append(hit.sessionId)
                groupedHits[hit.sessionId] = []
            }
            groupedHits[hit.sessionId]?.append(hit)
        }

        return groupedOrder.map { sessionID in
            let session = sessionMap[sessionID]
            return SearchSessionGroup(
                sessionId: sessionID,
                sessionTitle: session?.title ?? NSLocalizedString("未命名会话", comment: ""),
                sessionStartedAt: session?.startedAt,
                hits: groupedHits[sessionID] ?? []
            )
        }
    }

    /// 点击搜索命中条目：打开对应会话并滚动高亮该片段。
    public func selectSearchResult(_ result: SearchResult) {
        if selectedSessionID == result.sessionId {
            jumpToSegment(id: result.id, timestamp: result.start)
        } else {
            pendingScrollSegmentIDAfterLoad = result.id
            highlightedSegmentID = result.id
            selectedSessionID = result.sessionId
        }
    }

    /// 清除搜索条件。
    public func clearSearch() {
        searchQuery = ""
    }

    // MARK: - 会话详情片段加载与跳转

    private func handleSelectionChanged() {
        segmentsLoadTask?.cancel()
        liveSegmentsObservationTask?.cancel()
        aiTask?.cancel()
        stopAudioPlaybackAndUnload()

        aiStatus = .idle
        aiErrorMessage = nil
        exportErrorMessage = nil
        exportSuccessMessage = nil
        detailErrorMessage = nil
        translationResult = nil
        translatedBySegmentID = [:]
        cleaningResult = nil
        cleanedBySegmentID = [:]
        actionItems = []
        isShowingFullSummarySheet = false
        highlightedSegmentID = nil
        playingSegmentID = nil

        guard let sessionID = selectedSessionID, let repository else {
            segments = []
            isLoadingSegments = false
            return
        }

        reloadAudioPlayerForSelectedSession()
        if let session = selectedSession {
            scheduleAudioRecoveryIfNeeded(for: session)
        }

        isLoadingSegments = true
        let targetAfterLoad = pendingScrollSegmentIDAfterLoad
        pendingScrollSegmentIDAfterLoad = nil

        segmentsLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded = try await repository.fetchSegmentsAsync(forSession: sessionID)
                guard !Task.isCancelled, self.selectedSessionID == sessionID else { return }
                self.segments = loaded
                self.isLoadingSegments = false

                // 重新结合片段时长校验恢复会话的音频完整性提示
                self.reloadAudioPlayerForSelectedSession()

                // 解析已保存的摘要中的待办事项
                if let summary = self.selectedSession?.summary {
                    self.actionItems = SummaryStorageCodec.parseActionItems(from: summary, matching: loaded)
                }

                if let targetID = targetAfterLoad {
                    self.jumpToSegment(id: targetID, timestamp: nil)
                }

                // 若该会话未正常结束（录制中/未完成），订阅实时片段流以便新片段自动出现
                if self.selectedSession?.endedAt == nil {
                    self.observeLiveSegments(for: sessionID)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.selectedSessionID == sessionID else { return }
                self.logger.error("Failed to load segments: \(error.localizedDescription, privacy: .public)")
                self.detailErrorMessage = String(
                    format: NSLocalizedString("加载转写片段失败：%@", comment: ""),
                    error.localizedDescription
                )
                self.segments = []
                self.isLoadingSegments = false
            }
        }
    }

    private func observeLiveSegments(for sessionID: UUID) {
        liveSegmentsObservationTask?.cancel()
        guard let repository else { return }
        let stream = repository.observeSegmentsStream(forSession: sessionID)
        liveSegmentsObservationTask = Task { @MainActor [weak self] in
            for await updated in stream {
                guard let self, self.selectedSessionID == sessionID else { break }
                self.segments = updated
            }
        }
    }

    /// 跳转到指定片段（或最接近指定时间戳的片段）并高亮；若当前会话有可播放音频，同时定位音频到对应时间戳。
    public func jumpToSegment(id: UUID?, timestamp: TimeInterval?) {
        let resolvedSegment: Segment?
        if let id, let matched = segments.first(where: { $0.id == id }) {
            resolvedSegment = matched
        } else if let timestamp, !segments.isEmpty {
            resolvedSegment = segments.min(by: { abs($0.start - timestamp) < abs($1.start - timestamp) })
        } else {
            resolvedSegment = nil
        }

        let resolvedID = resolvedSegment?.id ?? id
        guard let resolvedID else { return }
        highlightedSegmentID = resolvedID
        scrollTargetSegmentID = resolvedID
        scrollRequestNonce += 1

        if isAudioPlayable, let seekTime = timestamp ?? resolvedSegment?.start {
            seekAudio(to: seekTime, autoPlay: isAudioPlaying)
        }
    }

    /// 点击某条片段的时间戳：高亮该片段；若当前会话有可播放音频，则跳转到 `segment.start` 并开始播放（D-6c）。
    public func selectSegmentTimestamp(_ segment: Segment) {
        highlightedSegmentID = segment.id
        if isAudioPlayable {
            seekAudio(to: segment.start, autoPlay: true)
            playingSegmentID = segment.id
        }
    }

    // MARK: - 音频播放控制 (D-6c)

    /// 切换音频播放 / 暂停。
    public func toggleAudioPlayPause() {
        guard isAudioPlayable else { return }
        audioPlayerController.togglePlayPause()
        syncStateFromAudioPlayer()
        if isAudioPlaying {
            startAudioProgressTimer()
        } else {
            stopAudioProgressTimer()
        }
    }

    /// 开始或继续播放录音。
    public func playAudio() {
        guard isAudioPlayable else { return }
        audioPlayerController.play()
        syncStateFromAudioPlayer()
        if isAudioPlaying {
            startAudioProgressTimer()
        }
    }

    /// 暂停播放录音。
    public func pauseAudio() {
        audioPlayerController.pause()
        syncStateFromAudioPlayer()
        stopAudioProgressTimer()
    }

    /// 跳转音频到指定秒数（例如拖动进度条或点击片段时间戳）。
    /// - Parameters:
    ///   - timestamp: 目标相对秒数（相对会话起点 0.0）。
    ///   - autoPlay: 跳转后是否自动播放。
    @discardableResult
    public func seekAudio(to timestamp: TimeInterval, autoPlay: Bool = false) -> TimeInterval {
        let clamped = audioPlayerController.seek(to: timestamp, autoPlay: autoPlay)
        syncStateFromAudioPlayer()
        if isAudioPlaying {
            startAudioProgressTimer()
        } else {
            stopAudioProgressTimer()
        }
        return clamped
    }

    /// 手动刷新一次音频播放进度与当前高亮片段（供定时器与单元测试直接驱动）。
    public func refreshAudioPlaybackProgress() {
        _ = audioPlayerController.pollPlaybackProgress()
        syncStateFromAudioPlayer()
        if !isAudioPlaying {
            stopAudioProgressTimer()
        }
    }

    /// 判断某条片段在详情列表中是否应处于高亮状态（手动点击高亮或当前正在播放命中）。
    public func isSegmentHighlighted(_ segment: Segment) -> Bool {
        if let playingID = playingSegmentID, isAudioPlaying {
            return playingID == segment.id
        }
        return highlightedSegmentID == segment.id || playingSegmentID == segment.id
    }

    private func reloadAudioPlayerForSelectedSession() {
        let session = selectedSession
        // 若该会话当前正在录制中，不提前打开正在写入的 m4a
        if let session, session.id == activeSessionId {
            stopAudioPlaybackAndUnload()
            return
        }
        let wasPlaying = isAudioPlaying
        let previousTime = audioCurrentTime
        let expectedDur: TimeInterval? = {
            if let s = session, let end = s.endedAt {
                return max(0, end.timeIntervalSince(s.startedAt))
            }
            if let maxEnd = segments.map(\.end).max() {
                return max(0, maxEnd)
            }
            return nil
        }()

        if let session, (finishingAudioSessionIDs.contains(session.id) || recoveringAudioSessionIDs.contains(session.id)) {
            stopAudioPlaybackAndUnload()
            return
        }

        let didRecover = session.map { recoveredAudioSessionIDs.contains($0.id) } ?? false
        audioPlayerController.load(
            session: session,
            expectedDuration: expectedDur,
            didRecoverAudio: didRecover
        )
        if wasPlaying && audioPlayerController.availability.isPlayable {
            _ = audioPlayerController.seek(to: previousTime, autoPlay: true)
        }
        syncStateFromAudioPlayer()
    }

    /// 幂等调度会话残留 `.caf` 录音修复（D-7b）：
    /// - 保存中（`finishingAudioSessionIDs`）、正在修复、已完成或本次停留已失败的会话均跳过；
    /// - 仅当磁盘存在 `me.caf` 或 `remote.caf` 时才进入修复状态并执行转码。
    @discardableResult
    public func scheduleAudioRecoveryIfNeeded(for session: SessionRecord) -> Task<Void, Never>? {
        let sessionID = session.id
        if let existingTask = audioRecoveryTasks[sessionID] {
            return existingTask
        }
        guard !finishingAudioSessionIDs.contains(sessionID),
              !completedAudioRecoveryCheckSessionIDs.contains(sessionID),
              !failedAudioRecoverySessionIDs.contains(sessionID),
              sessionID != activeSessionId else {
            return nil
        }

        let baseDir = audioPlayerController.baseDirectoryURLProvider()
        let sessionDir = AudioArchiveWriter.sessionDirectoryURL(for: sessionID, baseDirectoryURL: baseDir)
        let fm = FileManager.default
        let hasCAF = fm.fileExists(atPath: sessionDir.appendingPathComponent("me.caf", isDirectory: false).path)
            || fm.fileExists(atPath: sessionDir.appendingPathComponent("remote.caf", isDirectory: false).path)
        guard hasCAF else {
            completedAudioRecoveryCheckSessionIDs.insert(sessionID)
            return nil
        }

        recoveringAudioSessionIDs.insert(sessionID)
        if selectedSessionID == sessionID {
            stopAudioPlaybackAndUnload()
        }

        let runner = audioRecoveryRunner
        let repo = repository
        let task = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.recoveringAudioSessionIDs.remove(sessionID)
                    self.audioRecoveryTasks[sessionID] = nil
                }
            }
            do {
                let result = try await Task.detached(priority: .utility) {
                    try await runner(sessionDir)
                }.value
                guard let self else { return }
                if result.didRecoverAnyTrack {
                    self.recoveredAudioSessionIDs.insert(sessionID)
                }
                if result.hasPlayableAudio,
                   let repo,
                   var current = (try? await repo.fetchSessionAsync(id: sessionID)),
                   current.audioPath == nil {
                    let relPath = AudioArchiveWriter.relativeAudioPath(for: sessionID)
                    current.audioPath = relPath
                    try? await repo.updateSessionAsync(current)
                    if let idx = self.allSessions.firstIndex(where: { $0.id == sessionID }) {
                        self.allSessions[idx].audioPath = relPath
                    }
                }
                self.completedAudioRecoveryCheckSessionIDs.insert(sessionID)
                self.recoveringAudioSessionIDs.remove(sessionID)
                if self.selectedSessionID == sessionID {
                    self.reloadAudioPlayerForSelectedSession()
                }
            } catch {
                guard let self else { return }
                self.failedAudioRecoverySessionIDs.insert(sessionID)
                self.recoveringAudioSessionIDs.remove(sessionID)
                self.logger.warning(
                    "Audio archive recovery failed for session \(sessionID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                if self.selectedSessionID == sessionID {
                    self.reloadAudioPlayerForSelectedSession()
                }
            }
        }
        audioRecoveryTasks[sessionID] = task
        return task
    }

    private func stopAudioPlaybackAndUnload() {
        stopAudioProgressTimer()
        audioPlayerController.stopAndUnload()
        syncStateFromAudioPlayer()
        playingSegmentID = nil
    }

    private func syncStateFromAudioPlayer() {
        audioAvailability = audioPlayerController.availability
        isAudioPlaying = audioPlayerController.isPlaying
        audioCurrentTime = audioPlayerController.currentTime
        audioDuration = audioPlayerController.duration
        if audioTrackMode != audioPlayerController.trackMode {
            audioTrackMode = audioPlayerController.trackMode
        }

        if audioAvailability.isPlayable {
            let matchedID = SessionAudioPlayerController.activeSegmentID(
                at: audioCurrentTime,
                in: segments
            )
            if isAudioPlaying {
                if let matchedID {
                    playingSegmentID = matchedID
                    highlightedSegmentID = matchedID
                }
            } else if audioCurrentTime > 0, let matchedID {
                playingSegmentID = matchedID
            } else if !isAudioPlaying && audioCurrentTime == 0 {
                playingSegmentID = nil
            }
        } else {
            playingSegmentID = nil
        }
    }

    private func startAudioProgressTimer() {
        guard audioProgressTimerTask == nil else { return }
        audioProgressTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000) // 10 Hz (100 ms)
                guard let self, !Task.isCancelled else { break }
                self.refreshAudioPlaybackProgress()
            }
        }
    }

    private func stopAudioProgressTimer() {
        audioProgressTimerTask?.cancel()
        audioProgressTimerTask = nil
    }

    // MARK: - 导出（后台执行，失败原位提示）

    /// 将当前会话以指定格式与选项后台导出至目标文件 URL。
    public func exportCurrentSession(
        format: ExportFormat,
        options: ExportOptions,
        to destinationURL: URL
    ) async {
        guard let session = selectedSession else {
            exportErrorMessage = NSLocalizedString("请先选择一个会话再导出。", comment: "")
            return
        }

        isExporting = true
        exportErrorMessage = nil
        exportSuccessMessage = nil

        let segmentsSnapshot = self.segments
        do {
            try await exporter.export(
                session: session,
                segments: segmentsSnapshot,
                format: format,
                options: options,
                to: destinationURL
            )
            exportSuccessMessage = String(
                format: NSLocalizedString("已导出至 %@", comment: ""),
                destinationURL.lastPathComponent
            )
        } catch {
            logger.error("Export failed: \(error.localizedDescription, privacy: .public)")
            exportErrorMessage = String(
                format: NSLocalizedString("导出失败：%@", comment: ""),
                error.localizedDescription
            )
        }

        isExporting = false
    }

    /// 根据会话标题和格式生成安全默认文件名。
    public func suggestedExportFileName(for format: ExportFormat) -> String {
        let rawTitle = selectedSession?.title ?? "Scribe"
        let invalidChars = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let sanitized = rawTitle
            .components(separatedBy: invalidChars)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = sanitized.isEmpty ? "Scribe" : sanitized
        return "\(baseName).\(format.fileExtension)"
    }

    // MARK: - AI 后处理：发送前确认与执行

    /// 请求生成摘要与待办（先弹出发送确认对话框，不直接发送）。
    public func requestSummarize() {
        guard isAIEnabled else { return }
        prepareNetworkConfirmation(for: .summarize)
    }

    /// 请求逐片段翻译（先弹出发送确认对话框，不直接发送）。
    public func requestTranslate(targetLanguage: String) {
        guard isAIEnabled else { return }
        let trimmed = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        prepareNetworkConfirmation(for: .translate(targetLanguage: trimmed))
    }

    /// 请求文本清理：
    /// - `.off`：提示用户在设置中开启清理模式；
    /// - `.ruleBased`：本地规则清理，不联网，直接执行；
    /// - `.llm`：需要发送文本至配置的 LLM 服务，先弹出发送前确认对话框。
    public func requestCleanTranscript() {
        guard isAIEnabled else { return }
        aiErrorMessage = nil

        switch settingsStore.aiCleaningMode {
        case .off:
            aiErrorMessage = NSLocalizedString("文本清理当前为「关闭」状态，请先在设置 → AI 中选择清理模式。", comment: "")
        case .ruleBased:
            guard !finalSegments.isEmpty else {
                aiErrorMessage = NSLocalizedString("当前会话没有可清理的转写片段。", comment: "")
                return
            }
            executeCleanTranscript(mode: .ruleBased, llmConfig: nil)
        case .llm:
            prepareNetworkConfirmation(for: .cleanLLM)
        }
    }

    /// 取消待确认的 AI 发送请求。
    public func cancelPendingAIAction() {
        pendingAIConfirmation = nil
    }

    /// 用户确认发送后，正式启动对应的 AI 后处理任务。
    public func confirmPendingAIAction() {
        guard let confirmation = pendingAIConfirmation else { return }
        pendingAIConfirmation = nil

        guard let llmConfig = settingsStore.makeLLMConfiguration(forceEnabled: false) else {
            aiErrorMessage = NSLocalizedString("AI 服务配置无效或未启用，请检查设置中的 Base URL 与模型名称。", comment: "")
            return
        }

        switch confirmation.action {
        case .summarize:
            executeSummarize(llmConfig: llmConfig)
        case let .translate(targetLanguage):
            executeTranslate(targetLanguage: targetLanguage, llmConfig: llmConfig)
        case .cleanLLM:
            executeCleanTranscript(mode: .llm, llmConfig: llmConfig)
        }
    }

    /// 取消正在运行中的 AI 后处理任务。
    public func cancelRunningAIAction() {
        aiTask?.cancel()
        aiTask = nil
        aiStatus = .idle
    }

    /// 关闭翻译并排展示。
    public func clearTranslation() {
        translationResult = nil
        translatedBySegmentID = [:]
    }

    /// 关闭清理并排展示。
    public func clearCleaning() {
        cleaningResult = nil
        cleanedBySegmentID = [:]
    }

    private var finalSegments: [Segment] {
        segments.filter { $0.isFinal }
    }

    private func prepareNetworkConfirmation(for action: PendingAIAction) {
        aiErrorMessage = nil
        let finals = finalSegments
        guard !finals.isEmpty else {
            aiErrorMessage = NSLocalizedString("当前会话没有可处理的转写片段。", comment: "")
            return
        }
        guard let llmConfig = settingsStore.makeLLMConfiguration(forceEnabled: false) else {
            aiErrorMessage = NSLocalizedString("AI 服务配置无效或未启用，请检查设置中的 Base URL 与模型名称。", comment: "")
            return
        }

        let hostDisplay: String
        if let host = llmConfig.baseURL.host {
            if let port = llmConfig.baseURL.port {
                hostDisplay = "\(host):\(port)"
            } else {
                hostDisplay = host
            }
        } else {
            hostDisplay = llmConfig.baseURL.absoluteString
        }

        let totalChars = finals.reduce(0) { $0 + $1.text.count }
        pendingAIConfirmation = AISendConfirmation(
            action: action,
            segmentCount: finals.count,
            characterCount: totalChars,
            targetHost: hostDisplay,
            modelName: llmConfig.model
        )
    }

    private func executeSummarize(llmConfig: LLMConfiguration) {
        guard let session = selectedSession else { return }
        let finals = finalSegments
        let processor = postProcessorFactory(llmConfig)
        let repo = repository
        let actionTitle = NSLocalizedString("生成摘要", comment: "")

        aiTask?.cancel()
        aiErrorMessage = nil
        aiStatus = .running(
            actionTitle: actionTitle,
            currentStep: 0,
            totalSteps: 1,
            message: NSLocalizedString("准备生成摘要…", comment: "")
        )

        aiTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (summaryStream, summaryCont) = AsyncStream<PostProcessingProgress>.makeStream()
                let progressTask = Task { @MainActor [weak self] in
                    for await event in summaryStream {
                        guard let self, !Task.isCancelled else { break }
                        self.aiStatus = .running(
                            actionTitle: actionTitle,
                            currentStep: event.currentStep,
                            totalSteps: event.totalSteps,
                            message: AIProgressLocalizer.message(for: event, operation: .summarize)
                        )
                    }
                }

                let summary: MeetingSummary
                do {
                    summary = try await processor.summarize(
                        segments: finals,
                        session: session,
                        progress: summaryCont
                    )
                    summaryCont.finish()
                    await progressTask.value
                } catch {
                    summaryCont.finish()
                    progressTask.cancel()
                    throw error
                }

                try Task.checkCancellation()

                // 提取待办事项（带来源时间戳）
                let (todoStream, todoCont) = AsyncStream<PostProcessingProgress>.makeStream()
                let todoProgressTask = Task { @MainActor [weak self] in
                    for await event in todoStream {
                        guard let self, !Task.isCancelled else { break }
                        self.aiStatus = .running(
                            actionTitle: NSLocalizedString("提取待办", comment: ""),
                            currentStep: event.currentStep,
                            totalSteps: event.totalSteps,
                            message: AIProgressLocalizer.message(for: event, operation: .extractActionItems)
                        )
                    }
                }

                let actionResult: ActionItemResult
                do {
                    actionResult = try await processor.extractActionItems(
                        segments: finals,
                        progress: todoCont
                    )
                    todoCont.finish()
                    await todoProgressTask.value
                } catch is CancellationError {
                    todoCont.finish()
                    todoProgressTask.cancel()
                    throw CancellationError()
                } catch {
                    // 待办提取失败不阻断已生成的摘要保存，仅记录警告
                    todoCont.finish()
                    todoProgressTask.cancel()
                    self.logger.warning("Action item extraction failed: \(error.localizedDescription, privacy: .public)")
                    actionResult = ActionItemResult(items: [], promptVersion: "")
                }

                try Task.checkCancellation()

                let combinedMarkdown = SummaryStorageCodec.encode(
                    summary: summary,
                    actionItems: actionResult.items
                )

                var updatedSession = session
                updatedSession.summary = combinedMarkdown
                if let repo {
                    try await repo.saveSessionAsync(updatedSession)
                }

                guard !Task.isCancelled, self.selectedSessionID == session.id else { return }
                // 同步本地缓存（即便观察流尚未推送）
                if let idx = self.allSessions.firstIndex(where: { $0.id == session.id }) {
                    self.allSessions[idx] = updatedSession
                }
                self.actionItems = actionResult.items
                self.aiStatus = .idle
                self.aiTask = nil
            } catch is CancellationError {
                self.aiStatus = .idle
                self.aiTask = nil
            } catch {
                self.logger.error("Summarize failed: \(error.localizedDescription, privacy: .public)")
                self.aiErrorMessage = String(
                    format: NSLocalizedString("生成摘要失败：%@", comment: ""),
                    error.localizedDescription
                )
                self.aiStatus = .idle
                self.aiTask = nil
            }
        }
    }

    private func executeTranslate(targetLanguage: String, llmConfig: LLMConfiguration) {
        guard let sessionID = selectedSessionID else { return }
        let finals = finalSegments
        let processor = postProcessorFactory(llmConfig)
        let actionTitle = String(format: NSLocalizedString("翻译（%@）", comment: ""), targetLanguage)

        aiTask?.cancel()
        aiErrorMessage = nil
        aiStatus = .running(
            actionTitle: actionTitle,
            currentStep: 0,
            totalSteps: 1,
            message: NSLocalizedString("准备翻译…", comment: "")
        )

        aiTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (stream, cont) = AsyncStream<PostProcessingProgress>.makeStream()
                let progressTask = Task { @MainActor [weak self] in
                    for await event in stream {
                        guard let self, !Task.isCancelled else { break }
                        self.aiStatus = .running(
                            actionTitle: actionTitle,
                            currentStep: event.currentStep,
                            totalSteps: event.totalSteps,
                            message: AIProgressLocalizer.message(for: event, operation: .translate)
                        )
                    }
                }

                let result: TranslationResult
                do {
                    result = try await processor.translate(
                        segments: finals,
                        to: targetLanguage,
                        progress: cont
                    )
                    cont.finish()
                    await progressTask.value
                } catch {
                    cont.finish()
                    progressTask.cancel()
                    throw error
                }

                try Task.checkCancellation()
                guard self.selectedSessionID == sessionID else { return }

                self.cleaningResult = nil
                self.cleanedBySegmentID = [:]
                self.translationResult = result
                self.translatedBySegmentID = Dictionary(
                    uniqueKeysWithValues: result.segments.map { ($0.id, $0) }
                )
                self.aiStatus = .idle
                self.aiTask = nil
            } catch is CancellationError {
                self.aiStatus = .idle
                self.aiTask = nil
            } catch {
                self.logger.error("Translate failed: \(error.localizedDescription, privacy: .public)")
                self.aiErrorMessage = String(
                    format: NSLocalizedString("翻译失败：%@", comment: ""),
                    error.localizedDescription
                )
                self.aiStatus = .idle
                self.aiTask = nil
            }
        }
    }

    private func executeCleanTranscript(mode: CleaningMode, llmConfig: LLMConfiguration?) {
        guard let sessionID = selectedSessionID else { return }
        let finals = finalSegments
        let cleaningConfig = CleaningConfiguration(isEnabled: true, mode: mode)
        let cleaner = cleanerFactory(cleaningConfig, llmConfig)
        let actionTitle = NSLocalizedString("清理文本", comment: "")

        aiTask?.cancel()
        aiErrorMessage = nil
        aiStatus = .running(
            actionTitle: actionTitle,
            currentStep: 0,
            totalSteps: 1,
            message: NSLocalizedString("准备清理文本…", comment: "")
        )

        aiTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (stream, cont) = AsyncStream<CleaningProgress>.makeStream()
                let progressTask = Task { @MainActor [weak self] in
                    for await event in stream {
                        guard let self, !Task.isCancelled else { break }
                        self.aiStatus = .running(
                            actionTitle: actionTitle,
                            currentStep: event.currentStep,
                            totalSteps: event.totalSteps,
                            message: AIProgressLocalizer.message(for: event, mode: mode)
                        )
                    }
                }

                let result: TranscriptCleaningResult
                do {
                    result = try await cleaner.clean(segments: finals, progress: cont)
                    cont.finish()
                    await progressTask.value
                } catch {
                    cont.finish()
                    progressTask.cancel()
                    throw error
                }

                try Task.checkCancellation()
                guard self.selectedSessionID == sessionID else { return }

                self.translationResult = nil
                self.translatedBySegmentID = [:]
                self.cleaningResult = result
                self.cleanedBySegmentID = Dictionary(
                    uniqueKeysWithValues: result.segments.map { ($0.id, $0) }
                )
                self.aiStatus = .idle
                self.aiTask = nil
            } catch is CancellationError {
                self.aiStatus = .idle
                self.aiTask = nil
            } catch {
                self.logger.error("Cleaning failed: \(error.localizedDescription, privacy: .public)")
                self.aiErrorMessage = String(
                    format: NSLocalizedString("清理文本失败：%@", comment: ""),
                    error.localizedDescription
                )
                self.aiStatus = .idle
                self.aiTask = nil
            }
        }
    }

    // MARK: - Debug 性能测试会话生成

#if DEBUG
    /// 插入一个包含指定条数（默认 10,000 条）片段的测试会话，用于手测滚动性能与全文检索。
    public func insertBenchmarkSession(segmentCount: Int = 10_000) async {
        guard let repository else { return }
        let sessionID = UUID()
        let startedAt = Date().addingTimeInterval(-Double(segmentCount) * 1.5)
        let session = SessionRecord(
            id: sessionID,
            title: String(format: "性能测试会话（%d 条片段）", segmentCount),
            startedAt: startedAt,
            endedAt: Date(),
            engine: .whisper,
            audioPath: nil,
            summary: nil
        )

        let generatedSegments: [Segment] = await Task.detached(priority: .userInitiated) {
            let sampleLines = [
                "大家好，今天我们来同步一下本周的研发进度和里程碑。",
                "好的，我这边先汇报一下会议纪要的整理情况，核心模块已经完成联调。",
                "音频采集与实时转写链路在长时测试下表现稳定，延迟控制在预期范围内。",
                "下一步我们需要重点验证导出 SRT 字幕以及全文检索的响应速度。",
                "没问题，我会把今天的会议纪要发到群里，大家核对一下待办事项。"
            ]
            var result: [Segment] = []
            result.reserveCapacity(segmentCount)
            for i in 0..<segmentCount {
                let start = Double(i) * 1.5
                let speaker: Speaker = (i % 2 == 0) ? .remote : .me
                let baseText = sampleLines[i % sampleLines.count]
                result.append(Segment(
                    id: UUID(),
                    speaker: speaker,
                    start: start,
                    end: start + 1.4,
                    text: "#\(i + 1) \(baseText)",
                    isFinal: true,
                    confidence: 0.95
                ))
            }
            return result
        }.value

        do {
            try await repository.insertSessionAsync(session)
            // 分批写入避免单事务过大
            let batchSize = 1000
            for startIdx in stride(from: 0, to: generatedSegments.count, by: batchSize) {
                let endIdx = min(startIdx + batchSize, generatedSegments.count)
                let batch = Array(generatedSegments[startIdx..<endIdx])
                try await repository.saveSegmentsAsync(batch, forSession: sessionID)
            }
            self.selectedSessionID = sessionID
        } catch {
            logger.error("Failed to insert benchmark session: \(error.localizedDescription, privacy: .public)")
            detailErrorMessage = error.localizedDescription
        }
    }
#endif
}
