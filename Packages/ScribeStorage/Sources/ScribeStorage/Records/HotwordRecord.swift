import Foundation
import GRDB

/// 热词记录，对应 `hotwords` 表。
public struct HotwordRecord: Codable, Sendable, Identifiable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "hotwords"

    public enum Columns {
        public static let id = Column("id")
        public static let word = Column("word")
        public static let weight = Column("weight")
    }

    public var id: Int64?
    public var word: String
    public var weight: Double

    public init(id: Int64? = nil, word: String, weight: Double = 1.0) {
        self.id = id
        self.word = word
        self.weight = weight
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
