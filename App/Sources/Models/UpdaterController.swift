import Combine
import Foundation
import Observation
import os
import Sparkle

/// Sparkle 更新配置（从 Info.plist 读取或由测试注入）。
public struct UpdaterConfiguration: Sendable, Equatable {
    /// `SUFeedURL`（去除首尾空白）。
    public let feedURL: String
    /// `SUPublicEDKey`（去除首尾空白）。
    public let publicEDKey: String

    public init(feedURL: String, publicEDKey: String) {
        self.feedURL = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.publicEDKey = publicEDKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 从指定 Bundle（默认 `.main`）的 Info.plist 读取 `SUFeedURL` 与 `SUPublicEDKey`。
    public static func fromBundle(_ bundle: Bundle = .main) -> UpdaterConfiguration {
        let dict = bundle.infoDictionary ?? [:]
        return fromInfoDictionary(dict)
    }

    /// 从 Info.plist 字典解析更新配置。
    public static func fromInfoDictionary(_ dictionary: [String: Any]) -> UpdaterConfiguration {
        let rawFeed = (dictionary["SUFeedURL"] as? String) ?? ""
        let rawKey = (dictionary["SUPublicEDKey"] as? String) ?? ""
        return UpdaterConfiguration(feedURL: rawFeed, publicEDKey: rawKey)
    }

    /// `SUFeedURL` 与 `SUPublicEDKey` 是否均非空且 `SUFeedURL` 为有效 URL。
    public var isConfigured: Bool {
        guard !feedURL.isEmpty, !publicEDKey.isEmpty else {
            return false
        }
        guard let url = URL(string: feedURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              url.host != nil else {
            return false
        }
        return true
    }
}

/// Sparkle 底层 updater 驱动协议，隔离 `SPUStandardUpdaterController` 便于单元测试。
@MainActor
public protocol SparkleUpdaterControlling: AnyObject {
    /// 当前是否可触发检查更新。
    var canCheckForUpdates: Bool { get }
    /// 是否启用自动检查更新。
    var automaticallyChecksForUpdates: Bool { get set }
    /// 启动 updater。
    func startUpdater() throws
    /// 手动触发检查更新。
    func checkForUpdates()
    /// 监听 `canCheckForUpdates` 变化（返回取消令牌）。
    func observeCanCheckForUpdates(_ handler: @escaping @MainActor (Bool) -> Void) -> AnyCancellable?
}

/// 生产环境下的 `SPUStandardUpdaterController` 包装器。
@MainActor
public final class StandardSparkleUpdaterBackend: SparkleUpdaterControlling {
    private let controller: SPUStandardUpdaterController

    public init() {
        // 先以 startingUpdater: false 创建，由 UpdaterController 在校验配置通过后显式启动
        self.controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    public var canCheckForUpdates: Bool {
        controller.updater.canCheckForUpdates
    }

    public var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    public func startUpdater() throws {
        try controller.updater.start()
    }

    public func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    public func observeCanCheckForUpdates(_ handler: @escaping @MainActor (Bool) -> Void) -> AnyCancellable? {
        controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { canCheck in
                handler(canCheck)
            }
    }
}

/// 应用更新控制器（包装 `SPUStandardUpdaterController`）。
///
/// 规则（G-4 / AGENTS.md §1.14）：
/// 1. 测试宿主进程（`isRunningUnitTests == true`）不创建底层 updater；
/// 2. `SUFeedURL` 或 `SUPublicEDKey` 为空（或无效）时不启动 updater，菜单中「检查更新…」禁用并注明「未配置更新源」；
/// 3. 与 `SettingsStore.automaticallyChecksForUpdates` 双向同步「自动检查更新」开关。
@Observable
@MainActor
public final class UpdaterController {
    /// 当前读取到的更新源配置。
    public let configuration: UpdaterConfiguration

    /// 是否在测试宿主环境中运行。
    public let isRunningUnitTests: Bool

    /// 底层 updater 实例（测试宿主或未配置更新源时为 `nil`）。
    public private(set) var backend: (any SparkleUpdaterControlling)?

    /// updater 是否已成功启动。
    public private(set) var isUpdaterStarted: Bool = false

    /// 底层 updater 报告的 `canCheckForUpdates` 状态。
    private var backendCanCheckForUpdates: Bool = false

    /// 启动失败时的错误描述（不含敏感信息）。
    public private(set) var startupErrorDescription: String?

    private var canCheckCancellable: AnyCancellable?
    private let logger = Logger(subsystem: "com.scribe.app", category: "UpdaterController")

    /// 更新源是否已完整配置（`SUFeedURL` 与 `SUPublicEDKey` 均有效）。
    public var isConfigured: Bool {
        configuration.isConfigured
    }

    /// 菜单与设置页中的「检查更新…」按钮是否可点击。
    public var canCheckForUpdates: Bool {
        isConfigured && isUpdaterStarted && backendCanCheckForUpdates
    }

    /// 菜单中「检查更新…」按钮标题。
    public var menuTitle: String {
        NSLocalizedString("检查更新…", comment: "")
    }

    /// 未配置更新源或启动失败时的附加说明文案（已配置且正常启动时为 `nil`）。
    public var unconfiguredStatusReason: String? {
        if !isConfigured {
            return NSLocalizedString("未配置更新源", comment: "")
        }
        if !isUpdaterStarted {
            return NSLocalizedString("未配置更新源", comment: "")
        }
        return nil
    }

    /// 菜单栏展示标签（未配置更新源时附带「未配置更新源」说明）。
    public var menuDisplayTitle: String {
        if let reason = unconfiguredStatusReason {
            return "\(menuTitle)（\(reason)）"
        }
        return menuTitle
    }

    /// 初始化更新控制器。
    /// - Parameters:
    ///   - configuration: 更新源配置，默认从 `Bundle.main` 的 `Info.plist` 读取。
    ///   - isRunningUnitTests: 是否处于单元测试宿主环境，默认读取 `RuntimeEnvironment.isRunningUnitTests`。
    ///   - initialAutomaticallyChecksForUpdates: 初始自动检查更新开关状态。
    ///   - backendFactory: 底层 `SparkleUpdaterControlling` 工厂，默认创建 `StandardSparkleUpdaterBackend`。
    public init(
        configuration: UpdaterConfiguration = .fromBundle(),
        isRunningUnitTests: Bool = RuntimeEnvironment.isRunningUnitTests,
        initialAutomaticallyChecksForUpdates: Bool = SettingsStore.defaultAutomaticallyChecksForUpdates,
        backendFactory: @MainActor () -> any SparkleUpdaterControlling = { StandardSparkleUpdaterBackend() }
    ) {
        self.configuration = configuration
        self.isRunningUnitTests = isRunningUnitTests

        // 1. 测试宿主进程中绝不创建真实 updater（AGENTS.md §1.14）
        guard !isRunningUnitTests else {
            self.backend = nil
            self.isUpdaterStarted = false
            return
        }

        // 2. SUFeedURL 或 SUPublicEDKey 为空时不创建/不启动 updater
        guard configuration.isConfigured else {
            logger.info("Sparkle updater skipped: SUFeedURL or SUPublicEDKey is empty")
            self.backend = nil
            self.isUpdaterStarted = false
            return
        }

        // 3. 配置完整时创建并启动 updater
        let createdBackend = backendFactory()
        self.backend = createdBackend
        createdBackend.automaticallyChecksForUpdates = initialAutomaticallyChecksForUpdates

        do {
            try createdBackend.startUpdater()
            self.isUpdaterStarted = true
            self.backendCanCheckForUpdates = createdBackend.canCheckForUpdates
            self.canCheckCancellable = createdBackend.observeCanCheckForUpdates { [weak self] canCheck in
                self?.backendCanCheckForUpdates = canCheck
            }
        } catch {
            let desc = error.localizedDescription
            self.startupErrorDescription = desc
            self.isUpdaterStarted = false
            self.backendCanCheckForUpdates = false
            logger.error("Failed to start Sparkle updater: \(desc, privacy: .public)")
        }
    }

    /// 手动触发检查更新（未配置或未启动时安全忽略）。
    public func checkForUpdates() {
        guard canCheckForUpdates, let backend else {
            logger.info("checkForUpdates ignored: updater not configured or not ready")
            return
        }
        backend.checkForUpdates()
    }

    /// 同步「自动检查更新」开关到底层 Sparkle updater。
    public func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        backend?.automaticallyChecksForUpdates = enabled
    }
}
