import Foundation

/// Scribe 存储层相关错误定义。
public enum StorageError: Error, LocalizedError, Equatable, Sendable {
    /// 拒绝保存非 final 片段（Storage 仅保存 isFinal == true 的片段）。
    case nonFinalSegmentRejected(UUID)
    /// 未找到指定的会话。
    case sessionNotFound(UUID)
    /// 未找到指定的记录。
    case recordNotFound(String)
    /// 数据格式或内容无效。
    case invalidData(String)
    /// 数据库迁移失败。
    case migrationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .nonFinalSegmentRejected(let id):
            return "Attempted to save non-final segment with id \(id). ScribeStorage only accepts final segments."
        case .sessionNotFound(let id):
            return "Session with id \(id) was not found."
        case .recordNotFound(let message):
            return "Record not found: \(message)"
        case .invalidData(let message):
            return "Invalid data: \(message)"
        case .migrationFailed(let message):
            return "Database migration failed: \(message)"
        }
    }
}
