import Foundation
import GRDB
import ScribeCore

/// 基于 GRDB 实现的 Scribe 数据库仓储。
public final class GRDBScribeRepository: ScribeRepository {
    public let database: any DatabaseWriter

    public init(database: any DatabaseWriter) {
        self.database = database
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

    // MARK: - ValueObservation

    public func observeAllSessions() -> AsyncValueObservation<[SessionRecord]> {
        ValueObservation.tracking { db in
            try SessionRecord
                .order(SessionRecord.Columns.startedAt.desc)
                .fetchAll(db)
        }.values(in: database)
    }

    public func observeSessionsStream() -> AsyncStream<[SessionRecord]> {
        AsyncStream { continuation in
            let observation = observeAllSessions()
            let task = Task {
                do {
                    for try await sessions in observation {
                        continuation.yield(sessions)
                    }
                } catch {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func observeSegments(forSession sessionId: UUID) -> AsyncValueObservation<[Segment]> {
        ValueObservation.tracking { db in
            let stored = try StoredSegment
                .filter(StoredSegment.Columns.sessionId == sessionId.uuidString)
                .order(StoredSegment.Columns.start.asc)
                .fetchAll(db)
            return stored.map(\.asSegment)
        }.values(in: database)
    }

    public func observeSegmentsStream(forSession sessionId: UUID) -> AsyncStream<[Segment]> {
        AsyncStream { continuation in
            let observation = observeSegments(forSession: sessionId)
            let task = Task {
                do {
                    for try await segments in observation {
                        continuation.yield(segments)
                    }
                } catch {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
