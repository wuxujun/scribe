import Foundation
@testable import Scribe
import ScribeCore
import ScribeStorage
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

    func testAudioArchiveDefaultBaseDirectoryIsIsolatedInUnitTests() {
        let baseURL = AudioArchiveWriter.defaultBaseDirectoryURL()
        let audioRootURL = StorageSettingsTab.defaultAudioRootDirectoryURL()
        XCTAssertTrue(
            baseURL.path.contains("ScribeAudioTests-"),
            "单元测试宿主进程中音频默认目录必须位于临时隔离目录，实际为: \(baseURL.path)"
        )
        XCTAssertTrue(
            audioRootURL.path.hasPrefix(baseURL.path),
            "存储设置页默认音频目录必须继承测试隔离基目录"
        )
    }
}
