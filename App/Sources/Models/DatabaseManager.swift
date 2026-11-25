import Foundation
import os
import ScribeStorage

/// 数据库管理工具，负责 Application Support/Scribe/scribe.sqlite 的打开与路径管理。
public final class DatabaseManager: Sendable {
    public static let shared = DatabaseManager()
    private let logger = Logger(subsystem: "com.scribe.app", category: "DatabaseManager")

    public static func defaultDatabaseURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Scribe/scribe.sqlite")
    }

    /// 打开位于默认路径的 ScribeDatabase。
    public func openDatabase(at url: URL = defaultDatabaseURL()) -> ScribeDatabase? {
        do {
            let database = try ScribeDatabase.open(at: url)
            logger.info("Successfully opened Scribe database at \(url.path, privacy: .public)")
            return database
        } catch {
            logger.error("Failed to open Scribe database at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
