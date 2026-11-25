import Foundation
import GRDB
import ScribeCore

/// 数据库中存储的转写片段记录（对应 `segments` 表），包含所属会话的 `sessionId`。
///
/// 字段映射规范（AGENTS.md 第 4 节与任务要求）：
/// - `id`: UUID ↔ TEXT (`uuidString`)
/// - `sessionId`: UUID ↔ TEXT (`uuidString`)
/// - `speaker`: Speaker ↔ TEXT (`rawValue`)
/// - `start`: TimeInterval ↔ REAL 秒
/// - `end`: TimeInterval ↔ REAL 秒
/// - `text`: String ↔ TEXT
/// - `isFinal`: Bool ↔ INTEGER (1 / 0)
/// - `confidence`: Float? ↔ REAL
public struct StoredSegment: Codable, Sendable, Identifiable, Equatable, TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "segments"

    public enum Columns {
        public static let id = Column("id")
        public static let sessionId = Column("session_id")
        public static let speaker = Column("speaker")
        public static let start = Column("start")
        public static let end = Column("end")
        public static let text = Column("text")
        public static let isFinal = Column("is_final")
        public static let confidence = Column("confidence")
        public static let cjkText = Column("cjk_text")
    }

    public var id: UUID
    public var sessionId: UUID
    public var speaker: Speaker
    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String
    public var isFinal: Bool
    public var confidence: Float?
    public var cjkText: String?

    public init(
        id: UUID = UUID(),
        sessionId: UUID,
        speaker: Speaker,
        start: TimeInterval,
        end: TimeInterval,
        text: String,
        isFinal: Bool = true,
        confidence: Float? = nil,
        cjkText: String? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
        self.isFinal = isFinal
        self.confidence = confidence
        self.cjkText = cjkText ?? CJKTokenizer.tokenize(text)
    }

    public init(sessionId: UUID, segment: Segment, cjkText: String? = nil) {
        self.id = segment.id
        self.sessionId = sessionId
        self.speaker = segment.speaker
        self.start = segment.start
        self.end = segment.end
        self.text = segment.text
        self.isFinal = segment.isFinal
        self.confidence = segment.confidence
        self.cjkText = cjkText ?? CJKTokenizer.tokenize(segment.text)
    }

    /// 转换为 ScribeCore 中的 `Segment`（去除数据库特有的 sessionId）。
    public var asSegment: Segment {
        Segment(
            id: id,
            speaker: speaker,
            start: start,
            end: end,
            text: text,
            isFinal: isFinal,
            confidence: confidence
        )
    }

    public init(row: Row) throws {
        let idString: String = row[Columns.id]
        guard let id = UUID(uuidString: idString) else {
            throw StorageError.invalidData("Invalid UUID in segments.id: \(idString)")
        }
        let sessionString: String = row[Columns.sessionId]
        guard let sessionId = UUID(uuidString: sessionString) else {
            throw StorageError.invalidData("Invalid UUID in segments.session_id: \(sessionString)")
        }
        let speakerRaw: String = row[Columns.speaker]
        guard let speaker = Speaker(rawValue: speakerRaw) else {
            throw StorageError.invalidData("Unknown Speaker in segments.speaker: \(speakerRaw)")
        }
        let start: Double = row[Columns.start]
        let end: Double = row[Columns.end]
        let text: String = row[Columns.text]
        let isFinalInt: Int = row[Columns.isFinal]
        let confidence: Float? = row[Columns.confidence]

        self.init(
            id: id,
            sessionId: sessionId,
            speaker: speaker,
            start: start,
            end: end,
            text: text,
            isFinal: isFinalInt != 0,
            confidence: confidence,
            cjkText: row[Columns.cjkText]
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container[Columns.id] = id.uuidString
        container[Columns.sessionId] = sessionId.uuidString
        container[Columns.speaker] = speaker.rawValue
        container[Columns.start] = start
        container[Columns.end] = end
        container[Columns.text] = text
        container[Columns.isFinal] = isFinal ? 1 : 0
        container[Columns.confidence] = confidence
        container[Columns.cjkText] = cjkText ?? CJKTokenizer.tokenize(text)
    }
}

extension Segment {
    /// 从数据库 Row 创建 Segment。
    public init(row: Row) throws {
        let idString: String = row["id"]
        guard let id = UUID(uuidString: idString) else {
            throw StorageError.invalidData("Invalid UUID in segments.id: \(idString)")
        }
        let speakerRaw: String = row["speaker"]
        guard let speaker = Speaker(rawValue: speakerRaw) else {
            throw StorageError.invalidData("Unknown Speaker in segments.speaker: \(speakerRaw)")
        }
        let start: Double = row["start"]
        let end: Double = row["end"]
        let text: String = row["text"]
        let isFinalInt: Int = row["is_final"]
        let confidence: Float? = row["confidence"]

        self.init(
            id: id,
            speaker: speaker,
            start: start,
            end: end,
            text: text,
            isFinal: isFinalInt != 0,
            confidence: confidence
        )
    }

    /// 关联指定的 sessionId 包装为 StoredSegment。
    public func stored(sessionId: UUID) -> StoredSegment {
        StoredSegment(sessionId: sessionId, segment: self)
    }
}
