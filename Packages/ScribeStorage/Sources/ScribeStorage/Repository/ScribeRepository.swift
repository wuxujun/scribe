import Foundation
import GRDB
import ScribeCore

/// Scribe 数据库访问仓储协议，定义会话、片段、热词与设置的增删改查。
///
/// 约束：
/// - 转写片段仅保存 `isFinal == true` 的记录；非 final 片段尝试写入时抛出 `StorageError.nonFinalSegmentRejected`。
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

    // MARK: - ValueObservation
    /// 观察所有会话变化（AsyncValueObservation）。
    func observeAllSessions() -> AsyncValueObservation<[SessionRecord]>
    /// 观察所有会话变化（AsyncStream 封装）。
    func observeSessionsStream() -> AsyncStream<[SessionRecord]>
    /// 观察指定会话的片段变化（AsyncValueObservation）。
    func observeSegments(forSession sessionId: UUID) -> AsyncValueObservation<[Segment]>
    /// 观察指定会话的片段变化（AsyncStream 封装）。
    func observeSegmentsStream(forSession sessionId: UUID) -> AsyncStream<[Segment]>
}
