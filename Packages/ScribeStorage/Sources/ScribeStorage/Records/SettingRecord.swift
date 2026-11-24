import Foundation
import GRDB

/// 设置键值对记录，对应 `settings` 表。
public struct SettingRecord: Codable, Sendable, Equatable, TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "settings"

    public enum Columns {
        public static let key = Column("key")
        public static let value = Column("value")
    }

    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}
