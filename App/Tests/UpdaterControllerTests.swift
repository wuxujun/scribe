import Combine
import Foundation
@testable import Scribe
import XCTest

/// 测试用 Sparkle updater 替身。
@MainActor
private final class MockSparkleUpdaterBackend: SparkleUpdaterControlling {
    var canCheckForUpdates: Bool = true {
        didSet {
            canCheckSubject.send(canCheckForUpdates)
        }
    }

    var automaticallyChecksForUpdates: Bool = true
    var startCallCount: Int = 0
    var checkForUpdatesCallCount: Int = 0
    var startError: Error?

    private let canCheckSubject = PassthroughSubject<Bool, Never>()

    func startUpdater() throws {
        startCallCount += 1
        if let startError {
            throw startError
        }
    }

    func checkForUpdates() {
        checkForUpdatesCallCount += 1
    }

    func observeCanCheckForUpdates(_ handler: @escaping @MainActor (Bool) -> Void) -> AnyCancellable? {
        canCheckSubject.sink { value in
            handler(value)
        }
    }
}

@MainActor
final class UpdaterControllerTests: XCTestCase {

    // MARK: - 测试宿主隔离（AGENTS.md §1.14）

    func testTestHostDoesNotCreateUpdaterEvenWithValidConfiguration() {
        var factoryCalled = false
        let validConfig = UpdaterConfiguration(
            feedURL: "https://example.com/scribe/appcast.xml",
            publicEDKey: "MCowBQYDK2VwAyEA1234567890abcdef1234567890abcdef="
        )

        let controller = UpdaterController(
            configuration: validConfig,
            isRunningUnitTests: true,
            backendFactory: {
                factoryCalled = true
                return MockSparkleUpdaterBackend()
            }
        )

        XCTAssertFalse(factoryCalled, "测试宿主进程中不得创建底层 Sparkle updater")
        XCTAssertNil(controller.backend)
        XCTAssertFalse(controller.isUpdaterStarted)
        XCTAssertFalse(controller.canCheckForUpdates)
    }

    // MARK: - 配置为空时不启动 updater、菜单状态正确

    func testEmptyConfigurationDoesNotStartUpdaterAndDisablesMenu() {
        var factoryCalled = false
        let emptyConfig = UpdaterConfiguration(feedURL: "", publicEDKey: "")

        let controller = UpdaterController(
            configuration: emptyConfig,
            isRunningUnitTests: false,
            backendFactory: {
                factoryCalled = true
                return MockSparkleUpdaterBackend()
            }
        )

        XCTAssertFalse(controller.isConfigured)
        XCTAssertFalse(factoryCalled, "SUFeedURL 与 SUPublicEDKey 为空时不得创建或启动 updater")
        XCTAssertNil(controller.backend)
        XCTAssertFalse(controller.isUpdaterStarted)
        XCTAssertFalse(controller.canCheckForUpdates)
        XCTAssertEqual(controller.unconfiguredStatusReason, NSLocalizedString("未配置更新源", comment: ""))
        XCTAssertTrue(controller.menuDisplayTitle.contains(NSLocalizedString("检查更新…", comment: "")))
        XCTAssertTrue(controller.menuDisplayTitle.contains(NSLocalizedString("未配置更新源", comment: "")))

        // 调用 checkForUpdates 应安全无副作用
        controller.checkForUpdates()
    }

    func testMissingFeedURLOrMissingPublicKeyDoesNotStartUpdater() {
        let missingFeed = UpdaterConfiguration(
            feedURL: "   ",
            publicEDKey: "MCowBQYDK2VwAyEA1234567890abcdef="
        )
        let missingKey = UpdaterConfiguration(
            feedURL: "https://example.com/scribe/appcast.xml",
            publicEDKey: "  "
        )

        for config in [missingFeed, missingKey] {
            var factoryCalled = false
            let controller = UpdaterController(
                configuration: config,
                isRunningUnitTests: false,
                backendFactory: {
                    factoryCalled = true
                    return MockSparkleUpdaterBackend()
                }
            )
            XCTAssertFalse(config.isConfigured)
            XCTAssertFalse(factoryCalled)
            XCTAssertFalse(controller.isUpdaterStarted)
            XCTAssertFalse(controller.canCheckForUpdates)
            XCTAssertEqual(controller.unconfiguredStatusReason, NSLocalizedString("未配置更新源", comment: ""))
        }
    }

    func testBundleInfoPlistPlaceholdersAreEmptyAndUnconfigured() {
        // 验证 Info.plist 中 SUFeedURL 与 SUPublicEDKey 均为空占位，未写入任何临时值
        let bundleConfig = UpdaterConfiguration.fromBundle(.main)
        XCTAssertEqual(bundleConfig.feedURL, "")
        XCTAssertEqual(bundleConfig.publicEDKey, "")
        XCTAssertFalse(bundleConfig.isConfigured)
    }

    // MARK: - 配置完整时正常启动并同步设置

    func testValidConfigurationStartsUpdaterAndSyncsAutomaticChecks() {
        let mockBackend = MockSparkleUpdaterBackend()
        let validConfig = UpdaterConfiguration(
            feedURL: "https://example.com/scribe/appcast.xml",
            publicEDKey: "MCowBQYDK2VwAyEA1234567890abcdef="
        )

        let controller = UpdaterController(
            configuration: validConfig,
            isRunningUnitTests: false,
            initialAutomaticallyChecksForUpdates: false,
            backendFactory: { mockBackend }
        )

        XCTAssertTrue(controller.isConfigured)
        XCTAssertTrue(controller.isUpdaterStarted)
        XCTAssertEqual(mockBackend.startCallCount, 1)
        XCTAssertFalse(mockBackend.automaticallyChecksForUpdates)
        XCTAssertTrue(controller.canCheckForUpdates)
        XCTAssertNil(controller.unconfiguredStatusReason)
        XCTAssertEqual(controller.menuDisplayTitle, NSLocalizedString("检查更新…", comment: ""))

        // 手动检查更新
        controller.checkForUpdates()
        XCTAssertEqual(mockBackend.checkForUpdatesCallCount, 1)

        // 切换自动检查更新
        controller.setAutomaticallyChecksForUpdates(true)
        XCTAssertTrue(mockBackend.automaticallyChecksForUpdates)

        // 模拟底层 canCheckForUpdates 变化
        mockBackend.canCheckForUpdates = false
        XCTAssertFalse(controller.canCheckForUpdates)
    }

    func testUnconfiguredStatusReasonCoversUnconfiguredStartupFailureAndNormal() {
        // 1. 未配置更新源
        let unconfigured = UpdaterController(
            configuration: UpdaterConfiguration(feedURL: "", publicEDKey: ""),
            isRunningUnitTests: false,
            backendFactory: { MockSparkleUpdaterBackend() }
        )
        XCTAssertFalse(unconfigured.isConfigured)
        XCTAssertFalse(unconfigured.isUpdaterStarted)
        XCTAssertEqual(unconfigured.unconfiguredStatusReason, NSLocalizedString("未配置更新源", comment: ""))
        XCTAssertTrue(unconfigured.menuDisplayTitle.contains(NSLocalizedString("未配置更新源", comment: "")))

        // 2. 已配置但启动失败
        let validConfig = UpdaterConfiguration(
            feedURL: "https://example.com/scribe/appcast.xml",
            publicEDKey: "MCowBQYDK2VwAyEA1234567890abcdef="
        )
        let failingBackend = MockSparkleUpdaterBackend()
        failingBackend.startError = NSError(
            domain: "UpdaterControllerTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "mock start failure"]
        )
        let failed = UpdaterController(
            configuration: validConfig,
            isRunningUnitTests: false,
            backendFactory: { failingBackend }
        )
        XCTAssertTrue(failed.isConfigured)
        XCTAssertFalse(failed.isUpdaterStarted)
        XCTAssertFalse(failed.canCheckForUpdates)
        XCTAssertNotNil(failed.startupErrorDescription)
        XCTAssertEqual(failed.unconfiguredStatusReason, NSLocalizedString("更新组件启动失败", comment: ""))
        XCTAssertTrue(failed.menuDisplayTitle.contains(NSLocalizedString("更新组件启动失败", comment: "")))

        // 3. 正常启动
        let started = UpdaterController(
            configuration: validConfig,
            isRunningUnitTests: false,
            backendFactory: { MockSparkleUpdaterBackend() }
        )
        XCTAssertTrue(started.isConfigured)
        XCTAssertTrue(started.isUpdaterStarted)
        XCTAssertNil(started.unconfiguredStatusReason)
        XCTAssertEqual(started.menuDisplayTitle, NSLocalizedString("检查更新…", comment: ""))
    }
}
