import Foundation
import GRDB
import OSLog
import ScribeCore

private let logger = Logger(subsystem: "com.scribe.storage", category: "GRDBScribeRepository")

/// 基于 GRDB 实现的 Scribe 数据库仓储。
public final class GRDBScribeRepository: ScribeRepository {
    public let database: any DatabaseWriter
    /// 对应 `Application Support` 的音频归档基目录（传 `nil` 时使用 `AudioArchiveWriter.defaultBaseDirectoryURL()`）。
    public let audioBaseDirectoryURL: URL?

    public init(database: any DatabaseWriter, audioBaseDirectoryURL: URL? = nil) {
        self.database = database
        self.audioBaseDirectoryURL = audioBaseDirectoryURL
    }

    @discardableResult
    public func deleteAudio(sessionId: UUID) -> Bool {
        AudioArchiveWriter.deleteAudio(
            sessionId: sessionId,
            baseDirectoryURL: audioBaseDirectoryURL
        )
    }

    // MARK: - Sessions

    public func insertSession(_ session: SessionRecord) throws {
        try database.write { db in
            try session.insert(db)
        }
    }

    public func updateSession(_ session: SessionRecord) throws {
        try database.write { db in
            try session.update(db)
        }
    }

    public func saveSession(_ session: SessionRecord) throws {
        try database.write { db in
            try session.save(db)
        }
    }

    public func deleteSession(id: UUID) throws {
        try database.write { db in
            _ = try SessionRecord.deleteOne(db, key: id.uuidString)
        }
        _ = deleteAudio(sessionId: id)
    }

    public func fetchSession(id: UUID) throws -> SessionRecord? {
        try database.read { db in
            try SessionRecord.fetchOne(db, key: id.uuidString)
        }
    }

    public func fetchAllSessions() throws -> [SessionRecord] {
        try database.read { db in
            try SessionRecord
                .order(SessionRecord.Columns.startedAt.desc)
                .fetchAll(db)
        }
    }

    // MARK: - Segments

    public func saveSegment(_ segment: Segment, forSession sessionId: UUID) throws {
        guard segment.isFinal else {
            throw StorageError.nonFinalSegmentRejected(segment.id)
        }
        try database.write { db in
            let stored = StoredSegment(sessionId: sessionId, segment: segment)
            try stored.save(db)
        }
    }

    public func saveSegments(_ segments: [Segment], forSession sessionId: UUID) throws {
        // 先检查所有片段是否均为 final
        for segment in segments {
            guard segment.isFinal else {
                throw StorageError.nonFinalSegmentRejected(segment.id)
            }
        }

        try database.write { db in
            for segment in segments {
                let stored = StoredSegment(sessionId: sessionId, segment: segment)
                try stored.save(db)
            }
        }
    }

    public func deleteSegment(id: UUID) throws {
        try database.write { db in
            _ = try StoredSegment.deleteOne(db, key: id.uuidString)
        }
    }

    public func deleteSegments(forSession sessionId: UUID) throws {
        try database.write { db in
            _ = try StoredSegment
                .filter(StoredSegment.Columns.sessionId == sessionId.uuidString)
                .deleteAll(db)
        }
    }

    public func fetchSegment(id: UUID) throws -> Segment? {
        try database.read { db in
            try StoredSegment.fetchOne(db, key: id.uuidString)?.asSegment
        }
    }

    public func fetchStoredSegment(id: UUID) throws -> StoredSegment? {
        try database.read { db in
            try StoredSegment.fetchOne(db, key: id.uuidString)
        }
    }

    public func fetchSegments(forSession sessionId: UUID) throws -> [Segment] {
        try database.read { db in
            let stored = try StoredSegment
                .filter(StoredSegment.Columns.sessionId == sessionId.uuidString)
                .order(StoredSegment.Columns.start.asc)
                .fetchAll(db)
            return stored.map(\.asSegment)
        }
    }

    public func fetchStoredSegments(forSession sessionId: UUID) throws -> [StoredSegment] {
        try database.read { db in
            try StoredSegment
                .filter(StoredSegment.Columns.sessionId == sessionId.uuidString)
                .order(StoredSegment.Columns.start.asc)
                .fetchAll(db)
        }
    }

    // MARK: - Hotwords

    public func fetchHotwords() throws -> [HotwordRecord] {
        try database.read { db in
            try HotwordRecord
                .order(HotwordRecord.Columns.word.asc)
                .fetchAll(db)
        }
    }

    @discardableResult
    public func saveHotword(_ hotword: HotwordRecord) throws -> HotwordRecord {
        try database.write { db in
            var record = hotword
            try record.save(db)
            return record
        }
    }

    public func deleteHotword(id: Int64) throws {
        try database.write { db in
            _ = try HotwordRecord.deleteOne(db, key: id)
        }
    }

    public func deleteHotword(word: String) throws {
        try database.write { db in
            _ = try HotwordRecord
                .filter(HotwordRecord.Columns.word == word)
                .deleteAll(db)
        }
    }

    // MARK: - Settings

    public func settingValue(forKey key: String) throws -> String? {
        try database.read { db in
            try SettingRecord.fetchOne(db, key: key)?.value
        }
    }

    public func setSettingValue(_ value: String?, forKey key: String) throws {
        try database.write { db in
            if let value = value {
                let setting = SettingRecord(key: key, value: value)
                try setting.save(db)
            } else {
                _ = try SettingRecord.deleteOne(db, key: key)
            }
        }
    }

    // MARK: - ValueObservation (GRDB Specific)

    /// 观察所有会话变化（GRDB 原生 AsyncValueObservation）。
    public func observeAllSessions() -> AsyncValueObservation<[SessionRecord]> {
        ValueObservation.tracking { db in
            try SessionRecord
                .order(SessionRecord.Columns.startedAt.desc)
                .fetchAll(db)
        }.values(in: database)
    }

    /// 观察指定会话的片段变化（GRDB 原生 AsyncValueObservation）。
    public func observeSegments(forSession sessionId: UUID) -> AsyncValueObservation<[Segment]> {
        ValueObservation.tracking { db in
            let stored = try StoredSegment
                .filter(StoredSegment.Columns.sessionId == sessionId.uuidString)
                .order(StoredSegment.Columns.start.asc)
                .fetchAll(db)
            return stored.map(\.asSegment)
        }.values(in: database)
    }

    // MARK: - Observation Streams (ScribeRepository)

    public func observeSessionsStream() -> AsyncStream<[SessionRecord]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observation = observeAllSessions()
            let task = Task {
                do {
                    for try await sessions in observation {
                        continuation.yield(sessions)
                    }
                } catch {
                    logger.error("Failed observing sessions: \(error.localizedDescription, privacy: .public)")
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func observeSegmentsStream(forSession sessionId: UUID) -> AsyncStream<[Segment]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observation = observeSegments(forSession: sessionId)
            let task = Task {
                do {
                    for try await segments in observation {
                        continuation.yield(segments)
                    }
                } catch {
                    logger.error("Failed observing segments for session \(sessionId.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Async Operations (Off Main Thread)

    public func insertSessionAsync(_ session: SessionRecord) async throws {
        try await database.write { db in
            try session.insert(db)
        }
    }

    public func updateSessionAsync(_ session: SessionRecord) async throws {
        try await database.write { db in
            try session.update(db)
        }
    }

    public func saveSessionAsync(_ session: SessionRecord) async throws {
        try await database.write { db in
            try session.save(db)
        }
    }

    public func deleteSessionAsync(id: UUID) async throws {
        try await database.write { db in
            _ = try SessionRecord.deleteOne(db, key: id.uuidString)
        }
        _ = deleteAudio(sessionId: id)
    }

    public func fetchSessionAsync(id: UUID) async throws -> SessionRecord? {
        try await database.read { db in
            try SessionRecord.fetchOne(db, key: id.uuidString)
        }
    }

    public func fetchAllSessionsAsync() async throws -> [SessionRecord] {
        try await database.read { db in
            try SessionRecord
                .order(SessionRecord.Columns.startedAt.desc)
                .fetchAll(db)
        }
    }

    public func saveSegmentAsync(_ segment: Segment, forSession sessionId: UUID) async throws {
        guard segment.isFinal else {
            throw StorageError.nonFinalSegmentRejected(segment.id)
        }
        try await database.write { db in
            let stored = StoredSegment(sessionId: sessionId, segment: segment)
            try stored.save(db)
        }
    }

    public func saveSegmentsAsync(_ segments: [Segment], forSession sessionId: UUID) async throws {
        for segment in segments {
            guard segment.isFinal else {
                throw StorageError.nonFinalSegmentRejected(segment.id)
            }
        }

        try await database.write { db in
            for segment in segments {
                let stored = StoredSegment(sessionId: sessionId, segment: segment)
                try stored.save(db)
            }
        }
    }

    public func deleteSegmentAsync(id: UUID) async throws {
        try await database.write { db in
            _ = try StoredSegment.deleteOne(db, key: id.uuidString)
        }
    }

    public func fetchSegmentsAsync(forSession sessionId: UUID) async throws -> [Segment] {
        try await database.read { db in
            let stored = try StoredSegment
                .filter(StoredSegment.Columns.sessionId == sessionId.uuidString)
                .order(StoredSegment.Columns.start.asc)
                .fetchAll(db)
            return stored.map(\.asSegment)
        }
    }

    // MARK: - Crash Recovery (D-5)

    public func fetchUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> [UnfinishedSession] {
        try await database.read { db in
            var sql = """
                SELECT
                    s.id,
                    s.title,
                    s.started_at,
                    s.ended_at,
                    s.engine,
                    s.audio_path,
                    s.summary,
                    COUNT(seg.id) AS segment_count,
                    MAX(seg.end) AS last_segment_end
                FROM sessions s
                LEFT JOIN segments seg ON seg.session_id = s.id
                WHERE s.ended_at IS NULL
                """
            var arguments: [any DatabaseValueConvertible] = []
            if let activeSessionId {
                sql += " AND s.id != ?"
                arguments.append(activeSessionId.uuidString)
            }
            sql += """

                GROUP BY s.id
                ORDER BY s.started_at DESC
                """

            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            return try rows.map { row in
                let session = try SessionRecord(row: row)
                let segmentCount: Int = row["segment_count"]
                let lastSegmentEnd: Double? = row["last_segment_end"]
                return UnfinishedSession(
                    session: session,
                    segmentCount: segmentCount,
                    lastSegmentEnd: lastSegmentEnd
                )
            }
        }
    }

    @discardableResult
    public func recover(sessionId: UUID) async throws -> SessionRecord {
        try await database.write { db in
            guard var session = try SessionRecord.fetchOne(db, key: sessionId.uuidString) else {
                throw StorageError.sessionNotFound(sessionId)
            }
            guard session.endedAt == nil else {
                return session
            }
            let lastSegmentEnd = try Double.fetchOne(
                db,
                sql: "SELECT MAX(end) FROM segments WHERE session_id = ?",
                arguments: [sessionId.uuidString]
            )
            let duration = max(0, lastSegmentEnd ?? 0)
            session.endedAt = session.startedAt.addingTimeInterval(duration)
            if !session.title.hasSuffix("(已恢复)") {
                session.title += "(已恢复)"
            }
            try session.update(db)
            return session
        }
    }

    public func discard(sessionId: UUID) async throws {
        try await database.write { db in
            _ = try SessionRecord.deleteOne(db, key: sessionId.uuidString)
        }
        _ = deleteAudio(sessionId: sessionId)
    }

    @discardableResult
    public func cleanupEmptyUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> Int {
        let (deletedCount, deletedIDs) = try await database.write { db -> (Int, [UUID]) in
            var selectSQL = """
                SELECT id FROM sessions
                WHERE ended_at IS NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM segments WHERE segments.session_id = sessions.id
                  )
                """
            var arguments: [any DatabaseValueConvertible] = []
            if let activeSessionId {
                selectSQL += " AND id != ?"
                arguments.append(activeSessionId.uuidString)
            }
            let idStrings = try String.fetchAll(db, sql: selectSQL, arguments: StatementArguments(arguments))
            let ids = idStrings.compactMap(UUID.init(uuidString:))

            var deleteSQL = """
                DELETE FROM sessions
                WHERE ended_at IS NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM segments WHERE segments.session_id = sessions.id
                  )
                """
            if activeSessionId != nil {
                deleteSQL += " AND id != ?"
            }
            try db.execute(sql: deleteSQL, arguments: StatementArguments(arguments))
            return (db.changesCount, ids)
        }
        for id in deletedIDs {
            _ = deleteAudio(sessionId: id)
        }
        return deletedCount
    }
}
