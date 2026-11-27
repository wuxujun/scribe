import Foundation
import ScribeCore

/// Scribe 数据库访问仓储协议，定义会话、片段、热词与设置的增删改查。
///
/// 约束：
/// - 转写片段仅保存 `isFinal == true` 的记录；非 final 片段尝试写入时抛出 `StorageError.nonFinalSegmentRejected`。
///
/// ## 线程与调用规范
/// - `ScribeRepository` 的同步读写方法（如 `insertSession`, `saveSegment`, `saveSegments`）
///   直接调用底层数据库事务锁，如果在 `@MainActor`（主线程）上调用可能会阻塞 UI 渲染与事件循环。
/// - **推荐调用方式**：
///   1. 实时录制转写链路：务必使用 `SessionRecorder`（Actor）。它在独立 Actor 隔离上下文中以单个事务批量落盘，
///      保证不阻塞转写流水线和主线程。
///   2. UI 界面或主线程调用：优先使用 `*Async` 异步接口（如 `insertSessionAsync`, `fetchAllSessionsAsync`），
///      这些方法在后台执行数据库操作并挂起等待，绝不阻塞主线程。
///   3. 或在独立的后台 `Task.detached` / `actor` 中调用同步接口。
public protocol ScribeRepository: Sendable {
    // MARK: - Sessions
    /// 插入新会话。
    func insertSession(_ session: SessionRecord) throws
    /// 更新已有会话。
    func updateSession(_ session: SessionRecord) throws
    /// 保存会话（若已存在则更新，不存在则插入）。
    func saveSession(_ session: SessionRecord) throws
    /// 按 ID 删除会话（级联删除其关联的所有片段）。
    func deleteSession(id: UUID) throws
    /// 按 ID 查询指定会话。
    func fetchSession(id: UUID) throws -> SessionRecord?
    /// 查询所有会话（默认按开始时间倒序排列）。
    func fetchAllSessions() throws -> [SessionRecord]

    // MARK: - Segments
    /// 保存单个片段。仅允许 `isFinal == true`，否则抛出 `StorageError.nonFinalSegmentRejected`。
    func saveSegment(_ segment: Segment, forSession sessionId: UUID) throws
    /// 批量保存片段。仅允许所有片段 `isFinal == true`，若包含非 final 片段则抛出 `StorageError.nonFinalSegmentRejected` 并回滚。
    func saveSegments(_ segments: [Segment], forSession sessionId: UUID) throws
    /// 按 ID 删除单个片段。
    func deleteSegment(id: UUID) throws
    /// 删除指定会话下的所有片段。
    func deleteSegments(forSession sessionId: UUID) throws
    /// 按 ID 查询单个片段（返回 ScribeCore.Segment）。
    func fetchSegment(id: UUID) throws -> Segment?
    /// 按 ID 查询单个存储片段（含 sessionId）。
    func fetchStoredSegment(id: UUID) throws -> StoredSegment?
    /// 查询指定会话的所有片段（返回 ScribeCore.Segment，按 start 升序排列）。
    func fetchSegments(forSession sessionId: UUID) throws -> [Segment]
    /// 查询指定会话的所有存储片段（按 start 升序排列）。
    func fetchStoredSegments(forSession sessionId: UUID) throws -> [StoredSegment]

    // MARK: - Hotwords
    /// 查询所有热词。
    func fetchHotwords() throws -> [HotwordRecord]
    /// 保存热词（插入或更新）。
    @discardableResult
    func saveHotword(_ hotword: HotwordRecord) throws -> HotwordRecord
    /// 按 ID 删除热词。
    func deleteHotword(id: Int64) throws
    /// 按词内容删除热词。
    func deleteHotword(word: String) throws

    // MARK: - Settings
    /// 获取指定 key 的配置值。
    func settingValue(forKey key: String) throws -> String?
    /// 设置或清除指定 key 的配置值（值为 nil 时删除）。
    func setSettingValue(_ value: String?, forKey key: String) throws

    // MARK: - ValueObservation Streams
    /// 观察所有会话变化（AsyncStream 封装，缓存策略为 .bufferingNewest(1)）。
    func observeSessionsStream() -> AsyncStream<[SessionRecord]>
    /// 观察指定会话的片段变化（AsyncStream 封装，缓存策略为 .bufferingNewest(1)）。
    func observeSegmentsStream(forSession sessionId: UUID) -> AsyncStream<[Segment]>

    // MARK: - Async Operations (Off Main Thread)
    /// 异步插入新会话。
    func insertSessionAsync(_ session: SessionRecord) async throws
    /// 异步更新已有会话。
    func updateSessionAsync(_ session: SessionRecord) async throws
    /// 异步保存会话（插入或更新）。
    func saveSessionAsync(_ session: SessionRecord) async throws
    /// 异步删除会话。
    func deleteSessionAsync(id: UUID) async throws
    /// 异步查询会话。
    func fetchSessionAsync(id: UUID) async throws -> SessionRecord?
    /// 异步查询所有会话。
    func fetchAllSessionsAsync() async throws -> [SessionRecord]
    /// 异步保存单个片段。
    func saveSegmentAsync(_ segment: Segment, forSession sessionId: UUID) async throws
    /// 异步批量保存片段。
    func saveSegmentsAsync(_ segments: [Segment], forSession sessionId: UUID) async throws
    /// 异步删除单个片段。
    func deleteSegmentAsync(id: UUID) async throws
    /// 异步查询指定会话的所有片段。
    func fetchSegmentsAsync(forSession sessionId: UUID) async throws -> [Segment]

    // MARK: - Crash Recovery (D-5)
    /// 异步查询所有未正常结束（`endedAt == nil`）的会话及其片段统计信息，按开始时间倒序排列。
    /// - Parameter activeSessionId: 当前正在录制的活跃会话 ID（可选）；传入时该会话将被排除，避免误判为崩溃会话。
    func fetchUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> [UnfinishedSession]
    /// 异步恢复指定未完成会话（单事务）：
    /// 将 `endedAt` 设为 `startedAt + 最后片段 end`（无片段时为 `startedAt`），并在标题末尾追加 `"(已恢复)"`。
    /// 若会话已存在 `endedAt`（非未完成状态），则保持原样返回。
    /// - Parameter sessionId: 待恢复的会话 ID。
    /// - Returns: 更新后的会话记录。
    /// - Throws: 会话不存在时抛出 `StorageError.sessionNotFound`。
    @discardableResult
    func recover(sessionId: UUID) async throws -> SessionRecord
    /// 异步丢弃指定会话（单事务）：删除会话并级联删除其全部片段及 FTS 索引。
    /// - Parameter sessionId: 待删除的会话 ID。
    func discard(sessionId: UUID) async throws
    /// 异步清理所有无片段的未完成会话（单事务）：直接删除并返回删除条数。
    /// - Parameter activeSessionId: 当前正在录制的活跃会话 ID（可选）；传入时该会话不会被清理。
    /// - Returns: 实际删除的空会话条数。
    @discardableResult
    func cleanupEmptyUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> Int

    // MARK: - Audio Archive Cleanup (D-6b)
    /// 删除指定会话关联的音频归档目录（`<baseDirectoryURL>/Scribe/Audio/<sessionId>/`）。
    /// - Parameter sessionId: 会话 ID。
    /// - Returns: 若目录原本存在且被成功删除返回 `true`，否则返回 `false`。
    @discardableResult
    func deleteAudio(sessionId: UUID) -> Bool
}

// MARK: - Default Async Implementations
extension ScribeRepository {
    @discardableResult
    public func deleteAudio(sessionId: UUID) -> Bool {
        AudioArchiveWriter.deleteAudio(sessionId: sessionId)
    }
    public func insertSessionAsync(_ session: SessionRecord) async throws {
        try await Task.detached {
            try self.insertSession(session)
        }.value
    }

    public func updateSessionAsync(_ session: SessionRecord) async throws {
        try await Task.detached {
            try self.updateSession(session)
        }.value
    }

    public func saveSessionAsync(_ session: SessionRecord) async throws {
        try await Task.detached {
            try self.saveSession(session)
        }.value
    }

    public func deleteSessionAsync(id: UUID) async throws {
        try await Task.detached {
            try self.deleteSession(id: id)
        }.value
    }

    public func fetchSessionAsync(id: UUID) async throws -> SessionRecord? {
        try await Task.detached {
            try self.fetchSession(id: id)
        }.value
    }

    public func fetchAllSessionsAsync() async throws -> [SessionRecord] {
        try await Task.detached {
            try self.fetchAllSessions()
        }.value
    }

    public func saveSegmentAsync(_ segment: Segment, forSession sessionId: UUID) async throws {
        try await Task.detached {
            try self.saveSegment(segment, forSession: sessionId)
        }.value
    }

    public func saveSegmentsAsync(_ segments: [Segment], forSession sessionId: UUID) async throws {
        try await Task.detached {
            try self.saveSegments(segments, forSession: sessionId)
        }.value
    }

    public func deleteSegmentAsync(id: UUID) async throws {
        try await Task.detached {
            try self.deleteSegment(id: id)
        }.value
    }

    public func fetchSegmentsAsync(forSession sessionId: UUID) async throws -> [Segment] {
        try await Task.detached {
            try self.fetchSegments(forSession: sessionId)
        }.value
    }

    /// 异步查询所有未正常结束的会话（不排除任何活跃会话）。
    public func fetchUnfinishedSessions() async throws -> [UnfinishedSession] {
        try await fetchUnfinishedSessions(excluding: nil)
    }

    /// 异步清理所有无片段的未完成会话（不排除任何活跃会话），返回删除条数。
    @discardableResult
    public func cleanupEmptyUnfinishedSessions() async throws -> Int {
        try await cleanupEmptyUnfinishedSessions(excluding: nil)
    }
}
