import Foundation
import GRDB
import ScribeCore

/// Scribe 数据库管理主类，负责 DatabasePool (WAL) / DatabaseQueue 的创建、迁移执行以及 Repository 暴露。
public final class ScribeDatabase: Sendable {
    /// 底层数据库写入器（DatabasePool 或 DatabaseQueue）。
    public let writer: any DatabaseWriter
    /// 仓储接口。
    public let repository: ScribeRepository
    /// 全文检索服务。
    public let searchService: SearchService

    /// 使用现有的 DatabaseWriter 初始化 ScribeDatabase 并执行迁移。
    /// - Parameters:
    ///   - writer: GRDB 数据库写入器。
    ///   - audioBaseDirectoryURL: 可选的音频归档基目录（对应 `Application Support`）；传 `nil` 时使用 `AudioArchiveWriter.defaultBaseDirectoryURL()`。
    public init(writer: any DatabaseWriter, audioBaseDirectoryURL: URL? = nil) throws {
        self.writer = writer
        try ScribeStorageMigrator.migrate(writer)
        self.repository = GRDBScribeRepository(database: writer, audioBaseDirectoryURL: audioBaseDirectoryURL)
        self.searchService = GRDBSearchService(database: writer)
    }

    /// 创建标准数据库配置：开启外键约束与递归触发器。
    public static func makeConfiguration() -> Configuration {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA recursive_triggers = ON;")
        }
        return config
    }

    /// 创建并打开一个基于磁盘文件的 DatabasePool（默认启用 WAL 模式）。
    /// - Parameters:
    ///   - url: 数据库 sqlite 文件路径。
    ///   - configuration: GRDB 配置，默认为 `makeConfiguration()`。
    public static func makePool(at url: URL, configuration: Configuration = makeConfiguration()) throws -> DatabasePool {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        try ScribeStorageMigrator.migrate(pool)
        return pool
    }

    /// 创建一个内存数据库（基于 DatabaseQueue，用于轻量单元测试）。
    public static func makeInMemory(configuration: Configuration = makeConfiguration()) throws -> DatabaseQueue {
        let queue = try DatabaseQueue(configuration: configuration)
        try ScribeStorageMigrator.migrate(queue)
        return queue
    }

    /// 在临时目录创建一个 DatabasePool（带真实 WAL 模式，供测试使用）。
    public static func makeTemporaryPool(configuration: Configuration = makeConfiguration()) throws -> (pool: DatabasePool, directoryURL: URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeTests-\(UUID().uuidString)")
        let dbURL = tempDir.appendingPathComponent("scribe.sqlite")
        let pool = try makePool(at: dbURL, configuration: configuration)
        return (pool, tempDir)
    }

    // MARK: - 便捷工厂方法

    /// 打开指定文件路径的数据库。
    public static func open(at fileURL: URL) throws -> ScribeDatabase {
        let pool = try makePool(at: fileURL)
        return try ScribeDatabase(writer: pool)
    }

    /// 创建内存数据库实例（测试用）。
    public static func inMemory() throws -> ScribeDatabase {
        let queue = try makeInMemory()
        return try ScribeDatabase(writer: queue)
    }

    /// 创建临时目录中的 DatabasePool 数据库实例（测试用）。
    public static func temporaryPool() throws -> (database: ScribeDatabase, directoryURL: URL) {
        let (pool, dir) = try makeTemporaryPool()
        let database = try ScribeDatabase(writer: pool)
        return (database, dir)
    }
}
