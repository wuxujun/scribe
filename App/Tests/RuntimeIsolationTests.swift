import Foundation
@testable import Scribe
import ScribeCore
import XCTest

/// KI-8:测试宿主进程不得触碰真实用户数据与系统资源。
@MainActor
final class RuntimeIsolationTests: XCTestCase {
    func testUnitTestEnvironmentIsDetected() {
        XCTAssertTrue(RuntimeEnvironment.isRunningUnitTests)
    }

    func testSharedDatabaseIsInMemoryDuringTests() {
        let db = DatabaseManager.shared.sharedDatabase()
        XCTAssertNotNil(db)
        XCTAssertTrue(DatabaseManager.shared.isUsingInMemoryDatabase,
                      "测试中不应打开 ~/Library/Application Support/Scribe/scribe.sqlite")
    }

    func testDefaultRecorderWritesToInMemoryDatabase() async throws {
        let before = try await DatabaseManager.shared.sharedDatabase()?.repository.fetchAllSessionsAsync().count ?? 0
        let recorder = try XCTUnwrap(AppModel.defaultSessionRecorder())
        let session = SessionRecord(title: "隔离测试", startedAt: Date(), engine: .whisper)
        try await recorder.begin(session: session)
        await recorder.end(endedAt: Date())
        let after = try await DatabaseManager.shared.sharedDatabase()?.repository.fetchAllSessionsAsync().count ?? 0
        XCTAssertEqual(after, before + 1)
        XCTAssertTrue(DatabaseManager.shared.isUsingInMemoryDatabase)
    }
}
