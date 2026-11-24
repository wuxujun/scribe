import Foundation
import GRDB
import ScribeCore

/// SessionRecord 在 ScribeStorage 中的数据库映射。
///
/// 字段映射规范（AGENTS.md 第 4 节与任务要求）：
/// - `id`: UUID ↔ TEXT (`uuidString`)
/// - `startedAt`: Date ↔ REAL 秒 (`timeIntervalSince1970`)
/// - `endedAt`: Date? ↔ REAL 秒 (`timeIntervalSince1970`)
/// - `engine`: ASREngineKind ↔ TEXT (`rawValue`)
/// - `audioPath`: String? ↔ TEXT
/// - `summary`: String? ↔ TEXT
extension SessionRecord: @retroactive TableRecord, @retroactive FetchableRecord, @retroactive PersistableRecord {
    public static let databaseTableName = "sessions"

    public enum Columns {
        public static let id = Column("id")
        public static let title = Column("title")
        public static let startedAt = Column("started_at")
        public static let endedAt = Column("ended_at")
        public static let engine = Column("engine")
        public static let audioPath = Column("audio_path")
        public static let summary = Column("summary")
    }

    public init(row: Row) throws {
        let idString: String = row[Columns.id]
        guard let id = UUID(uuidString: idString) else {
            throw StorageError.invalidData("Invalid UUID in sessions.id: \(idString)")
        }
        let title: String = row[Columns.title]
        let startedAtSeconds: Double = row[Columns.startedAt]
        let endedAtSeconds: Double? = row[Columns.endedAt]
        let engineRaw: String = row[Columns.engine]
        guard let engine = ASREngineKind(rawValue: engineRaw) else {
            throw StorageError.invalidData("Unknown ASREngineKind in sessions.engine: \(engineRaw)")
        }
        let audioPath: String? = row[Columns.audioPath]
        let summary: String? = row[Columns.summary]

        self.init(
            id: id,
            title: title,
            startedAt: Date(timeIntervalSince1970: startedAtSeconds),
            endedAt: endedAtSeconds.map { Date(timeIntervalSince1970: $0) },
            engine: engine,
            audioPath: audioPath,
            summary: summary
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container[Columns.id] = id.uuidString
        container[Columns.title] = title
        container[Columns.startedAt] = startedAt.timeIntervalSince1970
        container[Columns.endedAt] = endedAt?.timeIntervalSince1970
        container[Columns.engine] = engine.rawValue
        container[Columns.audioPath] = audioPath
        container[Columns.summary] = summary
    }
}
