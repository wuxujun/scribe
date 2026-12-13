import AVFoundation
import Foundation
import Observation
import os
import ScribeAI
import ScribeASR
import ScribeCapture
import ScribeCore
import ScribeStorage

/// LLM 客户端构建闭包类型（用于测试连接时注入 MockLLMClient）。
public typealias LLMClientFactory = @Sendable (LLMConfiguration) -> any LLMClient

/// Scribe 应用全部用户设置的唯一入口（`@Observable`, `@MainActor`）。
///
/// ## 持久化与线程模型
/// - 普通设置通过 `ScribeRepository.settingValue(forKey:)` / `setSettingValue(_:forKey:)` 持久化到
///   SQLite `settings` 表，值统一使用 `Codable` JSON 字符串编解码，类型安全；
/// - 所有写入操作均通过串行后台任务链（`Task.detached(priority: .utility)`）在非主线程执行，不阻塞 UI；
/// - API Key 仅通过 `KeychainStoring` 存入 macOS Keychain（`kSecClassGenericPassword`），
///   绝不写入 `settings` 表、绝不输出到日志。
///
/// ## 迁移说明
/// - **新增设置键**：采用增量键设计，旧库中不存在的新键自动使用默认值，无需修改 SQLite schema；
/// - **类型错误/损坏旧值**：解码失败时记录 warning 日志（不含敏感信息）并安全回退到默认值，不崩溃；
/// - **F-2 UserDefaults 迁移**：
///   - `ScribeSubtitleOpacity` 首次加载时若 `settings` 表中无值则自动迁移到 `subtitle.opacity`；
///   - 字幕窗几何位置（`ScribeSubtitleWindowFrame`）、临时交互态（`ScribeSubtitleClickThrough`、
///     `ScribeSubtitleVisible`）属于纯窗口界面状态，继续保留在 `UserDefaults`。
@Observable
@MainActor
public final class SettingsStore {
    /// Keychain 中保存 AI API Key 的账号名。
    public nonisolated static let aiAPIKeyAccount = "ai.apiKey"

    /// 常见 WhisperKit 模型预设名列表。
    public static let whisperModelPresets: [String] = [
        "openai_whisper-tiny",
        "openai_whisper-base",
        "openai_whisper-small",
        "openai_whisper-large-v3-turbo"
    ]

    // MARK: - 默认值常量

    public static let defaultEnginePreference: EnginePreference = .auto
    public static let defaultWhisperModelName: String = ""
    public static let defaultEnableInterimResults: Bool = false
    public static let defaultEnableScriptNormalization: Bool = true
    public static let defaultLocaleIdentifier: String = "zh-CN"

    public static let defaultIsWearingHeadphones: Bool = false
    public static let defaultCrosstalkEnabled: Bool = true
    public static let defaultCrosstalkSimilarityThreshold: Double = 0.8
    public static let defaultSpeakerEchoSuppression: Bool = false
    public static let defaultCaptureScopeMode: CaptureScopeMode = .allSystemAudio
    public static let defaultCaptureTargetBundleIDs: [String] = []

    public static let defaultSubtitleMeColor: CodableColor = .defaultMe
    public static let defaultSubtitleRemoteColor: CodableColor = .defaultRemote
    public static let defaultSubtitleFontSize: Double = 15.0
    public static let defaultSubtitleOpacity: Double = 0.85
    public static let defaultSubtitleMaxSegments: Int = 50

    public static let defaultAIEnabled: Bool = false
    public static let defaultAIBaseURL: String = "https://api.openai.com/v1"
    public static let defaultAIModel: String = "gpt-4o-mini"
    public static let defaultAICleaningMode: AICleaningPreference = .off

    /// 保留天数：0 表示永久保留（清理逻辑留给后续任务）。
    public static let defaultRetentionDays: Int = 0
    /// 是否保存录音音频（默认 false，不产生 .m4a 文件）。
    public static let defaultSaveAudioRecording: Bool = false

    /// 应用界面语言（默认跟随系统）。
    public static let defaultAppLanguage: AppLanguage = .system
    /// 是否自动检查更新（默认开启，对应 Info.plist `SUEnableAutomaticChecks = true`）。
    public nonisolated static let defaultAutomaticallyChecksForUpdates: Bool = true

    /// 全局快捷键默认绑定表。
    public static let defaultShortcuts: [ShortcutAction: KeyCombination] = ShortcutAction.defaultBindings

    // MARK: - 依赖与环境

    /// 当前运行环境的 macOS 主版本号（可注入用于测试 macOS 15 不可选 AppleSpeech）。
    public let macOSMajorVersion: Int

    /// 热词管理存储（共享同一 `ScribeRepository`，所有数据库操作后台执行）。
    public let hotwordStore: HotwordStore

    private let repository: (any ScribeRepository)?
    private let keychain: any KeychainStoring
    private let microphoneProvider: any MicrophoneDeviceProviding
    private let runningApplicationProvider: any RunningApplicationProviding
    private let llmClientFactory: LLMClientFactory
    private let userDefaults: UserDefaults
    private let logger = Logger(subsystem: "com.scribe.app", category: "SettingsStore")

    private final class ObserverBag: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [NSObjectProtocol] = []

        func add(_ token: NSObjectProtocol) {
            lock.withLock { tokens.append(token) }
        }

        deinit {
            let toRemove = lock.withLock { tokens }
            for token in toRemove {
                NotificationCenter.default.removeObserver(token)
            }
        }
    }

    private var writeTail: Task<Void, Never>?
    private var initialLoadTask: Task<Void, Never>?
    private var isApplyingLoadedValues: Bool = false
    private var dirtyKeys: Set<SettingKey> = []
    private var isAPIKeyDirty: Bool = false
    private let deviceObservers = ObserverBag()

    /// 字幕样式变更回调（供 `AppModel` / `SubtitleViewModel` 立即同步）。
    public var onSubtitleStyleChanged: ((SubtitleStyleSnapshot) -> Void)?

    /// 全局快捷键配置变更回调（供 `AppModel` / `GlobalShortcutManager` 同步注册）。
    public var onShortcutsChanged: (([ShortcutAction: KeyCombination]) -> Void)?

    /// 自动检查更新开关变更回调（供 `AppModel` / `UpdaterController` 同步到 Sparkle）。
    public var onAutomaticallyChecksForUpdatesChanged: ((Bool) -> Void)?

    // MARK: - 转写设置（下一次录制生效）

    /// 转写引擎偏好。在 macOS 15 下若被设置为 `.appleSpeech`，会自动回退为 `.auto`。
    public var enginePreference: EnginePreference = defaultEnginePreference {
        didSet {
            if enginePreference == .appleSpeech && !isAppleSpeechSelectable {
                enginePreference = .auto
                return
            }
            guard !isApplyingLoadedValues else { return }
            persist(enginePreference, forKey: .enginePreference)
        }
    }

    /// Whisper 模型名（空字符串表示使用默认模型 `WhisperEngine.defaultModelName`）。
    public var whisperModelName: String = defaultWhisperModelName {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(whisperModelName, forKey: .whisperModelName)
        }
    }

    /// 是否启用 Whisper 中间推理（volatile 草稿，B-3）。
    public var enableInterimResults: Bool = defaultEnableInterimResults {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(enableInterimResults, forKey: .enableInterimResults)
        }
    }

    /// 是否启用简繁统一（转为简体，B-4）。
    public var enableScriptNormalization: Bool = defaultEnableScriptNormalization {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(enableScriptNormalization, forKey: .enableScriptNormalization)
        }
    }

    /// 识别语言区域标识（目前提供 `zh-CN`，结构上支持扩展）。
    public var localeIdentifier: String = defaultLocaleIdentifier {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(localeIdentifier, forKey: .localeIdentifier)
        }
    }

    // MARK: - 音频设置（下一次录制生效）

    /// 选定的麦克风设备 `uniqueID`；`nil` 表示系统默认麦克风。
    public var microphoneDeviceID: String? = nil {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persistOptional(microphoneDeviceID, forKey: .microphoneDeviceID)
            if let id = microphoneDeviceID,
               let device = availableMicrophones.first(where: { $0.id == id }) {
                selectedMicrophoneName = device.name
                disconnectedMicrophoneNotice = nil
            } else if microphoneDeviceID == nil {
                selectedMicrophoneName = nil
                disconnectedMicrophoneNotice = nil
            }
        }
    }

    /// 已选择麦克风的名称缓存（用于设备拔出后提示具体名称）。
    public private(set) var selectedMicrophoneName: String? = nil {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persistOptional(selectedMicrophoneName, forKey: .microphoneDeviceName)
        }
    }

    /// 当前可用麦克风设备列表。
    public private(set) var availableMicrophones: [MicrophoneDevice] = []

    /// 当已选麦克风拔出时展示的回退提示（为 `nil` 表示无异常）。
    public private(set) var disconnectedMicrophoneNotice: String? = nil

    /// 系统声音采集范围偏好（全部系统声音 / 只采集指定应用；下一次录制生效）。
    public var captureScopeMode: CaptureScopeMode = defaultCaptureScopeMode {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(captureScopeMode, forKey: .captureScopeMode)
        }
    }

    /// 指定采集目标应用的 Bundle ID 列表（下一次录制生效）。
    public var captureTargetBundleIDs: [String] = defaultCaptureTargetBundleIDs {
        didSet {
            let normalized = Self.normalizeBundleIDs(captureTargetBundleIDs)
            if captureTargetBundleIDs != normalized {
                captureTargetBundleIDs = normalized
                return
            }
            guard !isApplyingLoadedValues else { return }
            persist(captureTargetBundleIDs, forKey: .captureTargetBundleIDs)
        }
    }

    /// 是否选择了「只采集指定应用」但尚未勾选任何应用。
    public var isSelectedAppsScopeEmpty: Bool {
        captureScopeMode == .selectedApps && captureTargetBundleIDs.isEmpty
    }

    /// 当前可共享的运行中应用列表（通过 `RunningApplicationProviding` 刷新）。
    public private(set) var availableRunningApplications: [ShareableApplication] = []

    /// 是否正在刷新运行中应用列表。
    public private(set) var isLoadingRunningApplications: Bool = false

    /// 刷新运行中应用列表失败时的提示。
    public private(set) var runningApplicationsErrorMessage: String? = nil

    /// 「我在戴耳机」快捷开关：开启后自动关闭串音去重，关闭后恢复开启串音去重。
    public var isWearingHeadphones: Bool = defaultIsWearingHeadphones {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(isWearingHeadphones, forKey: .isWearingHeadphones)
            let targetCrosstalk = !isWearingHeadphones
            if crosstalkEnabled != targetCrosstalk {
                crosstalkEnabled = targetCrosstalk
            }
        }
    }

    /// 是否启用串音去重（C-3，高级选项）。
    public var crosstalkEnabled: Bool = defaultCrosstalkEnabled {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(crosstalkEnabled, forKey: .crosstalkEnabled)
            if crosstalkEnabled && isWearingHeadphones {
                isWearingHeadphones = false
            }
        }
    }

    /// 串音去重相似度阈值（0.5 ... 0.95，默认 0.8）。
    public var crosstalkSimilarityThreshold: Double = defaultCrosstalkSimilarityThreshold {
        didSet {
            let clamped = min(max(crosstalkSimilarityThreshold, 0.5), 0.95)
            if crosstalkSimilarityThreshold != clamped {
                crosstalkSimilarityThreshold = clamped
                return
            }
            guard !isApplyingLoadedValues else { return }
            persist(crosstalkSimilarityThreshold, forKey: .crosstalkSimilarityThreshold)
        }
    }

    /// 是否启用扬声器外放防回声（VPIO，默认 false；戴耳机时自动失效）。
    public var speakerEchoSuppression: Bool = defaultSpeakerEchoSuppression {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(speakerEchoSuppression, forKey: .speakerEchoSuppression)
        }
    }

    // MARK: - 字幕样式设置（立即生效）

    /// 我方说话颜色。
    public var subtitleMeColor: CodableColor = defaultSubtitleMeColor {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(subtitleMeColor, forKey: .subtitleMeColor)
            notifySubtitleStyleChanged()
        }
    }

    /// 对方说话颜色。
    public var subtitleRemoteColor: CodableColor = defaultSubtitleRemoteColor {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(subtitleRemoteColor, forKey: .subtitleRemoteColor)
            notifySubtitleStyleChanged()
        }
    }

    /// 字幕字号（11 ... 28 pt，默认 15）。
    public var subtitleFontSize: Double = defaultSubtitleFontSize {
        didSet {
            let clamped = min(max(subtitleFontSize, 11.0), 28.0)
            if subtitleFontSize != clamped {
                subtitleFontSize = clamped
                return
            }
            guard !isApplyingLoadedValues else { return }
            persist(subtitleFontSize, forKey: .subtitleFontSize)
            notifySubtitleStyleChanged()
        }
    }

    /// 字幕窗透明度（0.2 ... 1.0，默认 0.85）。
    public var subtitleOpacity: Double = defaultSubtitleOpacity {
        didSet {
            let clamped = min(max(subtitleOpacity, 0.2), 1.0)
            if subtitleOpacity != clamped {
                subtitleOpacity = clamped
                return
            }
            guard !isApplyingLoadedValues else { return }
            persist(subtitleOpacity, forKey: .subtitleOpacity)
            notifySubtitleStyleChanged()
        }
    }

    /// 字幕窗保留最大条数（10 ... 200，默认 50）。
    public var subtitleMaxSegments: Int = defaultSubtitleMaxSegments {
        didSet {
            let clamped = min(max(subtitleMaxSegments, 10), 200)
            if subtitleMaxSegments != clamped {
                subtitleMaxSegments = clamped
                return
            }
            guard !isApplyingLoadedValues else { return }
            persist(subtitleMaxSegments, forKey: .subtitleMaxSegments)
            notifySubtitleStyleChanged()
        }
    }

    // MARK: - AI 设置（默认关闭；API Key 仅存 Keychain）

    /// 是否启用 AI 后处理（默认 false）。
    public var aiEnabled: Bool = defaultAIEnabled {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(aiEnabled, forKey: .aiEnabled)
        }
    }

    /// OpenAI 兼容服务 Base URL。
    public var aiBaseURL: String = defaultAIBaseURL {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(aiBaseURL, forKey: .aiBaseURL)
        }
    }

    /// 模型名称。
    public var aiModel: String = defaultAIModel {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(aiModel, forKey: .aiModel)
        }
    }

    /// API Key（仅持久化到 Keychain，绝不写入 settings 表、绝不记入日志）。
    public var aiAPIKey: String = "" {
        didSet {
            guard !isApplyingLoadedValues else { return }
            isAPIKeyDirty = true
            persistAPIKeyToKeychain(aiAPIKey)
        }
    }

    /// 文本清理模式（关闭 / 本地规则 / LLM）。
    public var aiCleaningMode: AICleaningPreference = defaultAICleaningMode {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(aiCleaningMode, forKey: .aiCleaningMode)
        }
    }

    /// AI 连接测试结果状态（纯内存状态，不持久化）。
    public private(set) var aiConnectionTestState: AIConnectionTestState = .idle

    // MARK: - 存储设置

    /// 数据库保留天数（0 = 永久保留；清理逻辑留给后续任务）。
    public var retentionDays: Int = defaultRetentionDays {
        didSet {
            let clamped = max(0, retentionDays)
            if retentionDays != clamped {
                retentionDays = clamped
                return
            }
            guard !isApplyingLoadedValues else { return }
            persist(retentionDays, forKey: .retentionDays)
        }
    }

    /// 是否保存录音文件（默认 false，开启后每次录制创建 AudioArchiveWriter 保存 me.m4a 与 remote.m4a）。
    public var saveAudioRecording: Bool = defaultSaveAudioRecording {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(saveAudioRecording, forKey: .saveAudioRecording)
        }
    }

    // MARK: - 通用 / 语言与更新设置

    /// 应用界面语言（持久化到 `settings` 表并同步 `AppleLanguages`，重启 Scribe 后生效）。
    public var appLanguage: AppLanguage = defaultAppLanguage {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(appLanguage, forKey: .appLanguage)
            AppLanguageBootstrap.apply(appLanguage, to: userDefaults)
        }
    }

    /// 是否自动检查更新（持久化到 `settings` 表，并与 `UpdaterController` 同步）。
    public var automaticallyChecksForUpdates: Bool = defaultAutomaticallyChecksForUpdates {
        didSet {
            guard !isApplyingLoadedValues else { return }
            persist(automaticallyChecksForUpdates, forKey: .automaticallyChecksForUpdates)
            notifyAutomaticallyChecksForUpdatesChanged()
        }
    }

    // MARK: - 全局快捷键设置（立即生效）

    /// 各动作当前绑定的全局快捷键（缺席表示用户主动清除）。
    public private(set) var shortcutBindings: [ShortcutAction: KeyCombination] = defaultShortcuts

    /// 读取指定动作当前绑定的快捷键（`nil` 表示未设置）。
    public func shortcut(for action: ShortcutAction) -> KeyCombination? {
        shortcutBindings[action]
    }

    /// 更新或清除指定动作的快捷键并持久化。
    public func setShortcut(_ combination: KeyCombination?, for action: ShortcutAction) {
        if let combination {
            shortcutBindings[action] = combination
        } else {
            shortcutBindings.removeValue(forKey: action)
        }
        guard !isApplyingLoadedValues else { return }
        persistShortcuts()
        notifyShortcutsChanged()
    }

    /// 恢复全部全局快捷键为默认组合并持久化。
    public func resetShortcutsToDefault() {
        shortcutBindings = Self.defaultShortcuts
        guard !isApplyingLoadedValues else { return }
        persistShortcuts()
        notifyShortcutsChanged()
    }

    private func persistShortcuts() {
        var payload: [String: StoredShortcutSlot] = [:]
        for action in ShortcutAction.allCases {
            payload[action.rawValue] = StoredShortcutSlot(combination: shortcutBindings[action])
        }
        persist(payload, forKey: .globalShortcuts)
    }

    // MARK: - 初始化

    /// 初始化 `SettingsStore`。
    /// - Parameters:
    ///   - repository: `ScribeStorage` 仓储；传入 `nil` 时仅内存生效（如 Preview 或数据库打开失败）。
    ///   - keychain: Keychain 存储实现，默认使用系统 `SystemKeychainStore`。
    ///   - microphoneProvider: 麦克风设备枚举器，默认使用 `SystemMicrophoneDeviceProvider`。
    ///   - llmClientFactory: 测试连接时构建 `LLMClient` 的工厂，默认使用 `OpenAICompatibleClient`。
    ///   - macOSMajorVersion: 系统主版本号，默认取当前运行环境。
    ///   - userDefaults: 用于一次性迁移旧 `ScribeSubtitleOpacity` 的 UserDefaults。
    ///   - autoLoad: 是否在初始化时异步加载持久化设置。
    ///   - observeDeviceNotifications: 是否自动监听麦克风插拔通知。
    public init(
        repository: (any ScribeRepository)? = nil,
        hotwordStore: HotwordStore? = nil,
        keychain: any KeychainStoring = SystemKeychainStore(),
        microphoneProvider: any MicrophoneDeviceProviding = SystemMicrophoneDeviceProvider(),
        runningApplicationProvider: any RunningApplicationProviding = RuntimeEnvironment.isIsolated
            ? EmptyRunningApplicationProvider()
            : SystemRunningApplicationProvider(),
        llmClientFactory: @escaping LLMClientFactory = { OpenAICompatibleClient(configuration: $0) },
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        userDefaults: UserDefaults = .standard,
        autoLoad: Bool = true,
        observeDeviceNotifications: Bool = true
    ) {
        self.repository = repository
        self.hotwordStore = hotwordStore ?? HotwordStore(repository: repository, autoLoad: autoLoad)
        self.keychain = keychain
        self.microphoneProvider = microphoneProvider
        self.runningApplicationProvider = runningApplicationProvider
        self.llmClientFactory = llmClientFactory
        self.macOSMajorVersion = macOSMajorVersion
        self.userDefaults = userDefaults

        self.availableMicrophones = microphoneProvider.availableMicrophones()

        if observeDeviceNotifications {
            registerDeviceObservers()
        }

        if autoLoad {
            self.initialLoadTask = Task { @MainActor [weak self] in
                await self?.load(respectDirtyKeys: true)
            }
        }
    }

    // MARK: - 计算属性

    /// Apple SpeechAnalyzer 在当前系统版本是否可选（仅 macOS 26+ 可选）。
    public var isAppleSpeechSelectable: Bool {
        macOSMajorVersion >= 26
    }

    /// 按 `ASRFactory.defaultEngine(for:)` 与当前 `enginePreference` 判断下一次录制将请求的引擎是否为 Apple Speech（用于展示「当前引擎为 Apple Speech,热词仅对 Whisper 生效」提示）。
    public var isEffectiveEngineAppleSpeech: Bool {
        let effectivePreference: EnginePreference = (enginePreference == .appleSpeech && !isAppleSpeechSelectable)
            ? .auto
            : enginePreference
        switch effectivePreference {
        case .appleSpeech:
            return true
        case .whisper:
            return false
        case .auto:
            let env = SettingsASREnvironmentProxy(macOSMajorVersion: macOSMajorVersion)
            return ASRFactory.defaultEngine(for: env) == .appleSpeech
        }
    }

    /// 当前系统版本下可选的转写引擎偏好列表。
    public var availableEnginePreferences: [EnginePreference] {
        if isAppleSpeechSelectable {
            return EnginePreference.allCases
        } else {
            return [.auto, .whisper]
        }
    }

    /// 实际生效的麦克风设备 ID（若已选设备已断开，则回退为 `nil` 即系统默认）。
    public var effectiveMicrophoneDeviceID: String? {
        guard let selectedID = microphoneDeviceID else { return nil }
        let isConnected = availableMicrophones.contains(where: { $0.id == selectedID })
        return isConnected ? selectedID : nil
    }

    /// 当前字幕样式快照。
    public var subtitleStyleSnapshot: SubtitleStyleSnapshot {
        SubtitleStyleSnapshot(
            meColor: subtitleMeColor,
            remoteColor: subtitleRemoteColor,
            fontSize: subtitleFontSize,
            opacity: subtitleOpacity,
            maxSegments: subtitleMaxSegments
        )
    }

    /// 生成下一次录制使用的会话配置快照。
    public func makeSessionConfiguration() -> SessionConfigurationSnapshot {
        let trimmedModel = whisperModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePreference: EnginePreference = (enginePreference == .appleSpeech && !isAppleSpeechSelectable)
            ? .auto
            : enginePreference

        let effectiveFilter: CaptureFilter = (captureScopeMode == .selectedApps)
            ? .apps(bundleIDs: Self.normalizeBundleIDs(captureTargetBundleIDs))
            : .allSystemAudio

        return SessionConfigurationSnapshot(
            enginePreference: effectivePreference,
            whisperModelName: trimmedModel.isEmpty ? nil : trimmedModel,
            enableInterimResults: enableInterimResults,
            enableScriptNormalization: enableScriptNormalization,
            localeIdentifier: localeIdentifier,
            microphoneDeviceID: effectiveMicrophoneDeviceID,
            captureFilter: effectiveFilter,
            crosstalkEnabled: crosstalkEnabled,
            crosstalkSimilarityThreshold: crosstalkSimilarityThreshold,
            speakerEchoSuppression: speakerEchoSuppression && !isWearingHeadphones,
            saveAudioRecording: saveAudioRecording,
            hotwords: hotwordStore.orderedWeightedHotwords
        )
    }

    /// 生成当前的 `LLMConfiguration`（用于后续 AI 处理或连接测试）。
    /// - Parameter forceEnabled: 为 `true` 时忽略 `aiEnabled` 开关（仅用于测试连接）。
    public func makeLLMConfiguration(forceEnabled: Bool = false) -> LLMConfiguration? {
        let trimmedURL = aiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL), url.scheme != nil, url.host != nil else {
            return nil
        }
        let trimmedModel = aiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            return nil
        }
        return LLMConfiguration(
            isEnabled: forceEnabled ? true : aiEnabled,
            baseURL: url,
            apiKey: aiAPIKey,
            model: trimmedModel
        )
    }

    // MARK: - 加载与刷新

    /// 等待初始化阶段的异步加载完成。
    public func waitForInitialLoad() async {
        await initialLoadTask?.value
        await hotwordStore.waitForInitialLoad()
    }

    /// 等待全部排队的后台持久化写入完成（单元测试与退出前调用）。
    public func flushPendingWrites() async {
        await writeTail?.value
        await hotwordStore.flushPendingWrites()
    }

    /// 从数据库与 Keychain 重新加载全部设置。
    public func reload() async {
        await load(respectDirtyKeys: false)
        await hotwordStore.reload()
    }

    private func load(respectDirtyKeys: Bool) async {
        let repo = self.repository
        let kc = self.keychain

        let (rawSettings, loadedAPIKey) = await Task.detached(priority: .utility) { () -> ([SettingKey: String], String?) in
            var dict: [SettingKey: String] = [:]
            if let repo {
                for key in SettingKey.allCases {
                    if let value = try? repo.settingValue(forKey: key.rawValue) {
                        dict[key] = value
                    }
                }
            }
            let keyVal = try? kc.read(account: Self.aiAPIKeyAccount)
            return (dict, keyVal)
        }.value

        isApplyingLoadedValues = true
        defer { isApplyingLoadedValues = false }

        func shouldApply(_ key: SettingKey) -> Bool {
            !(respectDirtyKeys && dirtyKeys.contains(key))
        }

        if shouldApply(.enginePreference) {
            let decoded = decode(EnginePreference.self, from: rawSettings[.enginePreference], defaultValue: Self.defaultEnginePreference, key: .enginePreference)
            self.enginePreference = (decoded == .appleSpeech && !isAppleSpeechSelectable) ? .auto : decoded
        }
        if shouldApply(.whisperModelName) {
            self.whisperModelName = decode(String.self, from: rawSettings[.whisperModelName], defaultValue: Self.defaultWhisperModelName, key: .whisperModelName)
        }
        if shouldApply(.enableInterimResults) {
            self.enableInterimResults = decode(Bool.self, from: rawSettings[.enableInterimResults], defaultValue: Self.defaultEnableInterimResults, key: .enableInterimResults)
        }
        if shouldApply(.enableScriptNormalization) {
            self.enableScriptNormalization = decode(Bool.self, from: rawSettings[.enableScriptNormalization], defaultValue: Self.defaultEnableScriptNormalization, key: .enableScriptNormalization)
        }
        if shouldApply(.localeIdentifier) {
            self.localeIdentifier = decode(String.self, from: rawSettings[.localeIdentifier], defaultValue: Self.defaultLocaleIdentifier, key: .localeIdentifier)
        }

        if shouldApply(.microphoneDeviceID) {
            self.microphoneDeviceID = decodeOptional(String.self, from: rawSettings[.microphoneDeviceID], key: .microphoneDeviceID)
        }
        if shouldApply(.microphoneDeviceName) {
            self.selectedMicrophoneName = decodeOptional(String.self, from: rawSettings[.microphoneDeviceName], key: .microphoneDeviceName)
        }
        if shouldApply(.captureScopeMode) {
            self.captureScopeMode = decode(CaptureScopeMode.self, from: rawSettings[.captureScopeMode], defaultValue: Self.defaultCaptureScopeMode, key: .captureScopeMode)
        }
        if shouldApply(.captureTargetBundleIDs) {
            let decoded = decode([String].self, from: rawSettings[.captureTargetBundleIDs], defaultValue: Self.defaultCaptureTargetBundleIDs, key: .captureTargetBundleIDs)
            self.captureTargetBundleIDs = Self.normalizeBundleIDs(decoded)
        }
        if shouldApply(.isWearingHeadphones) {
            self.isWearingHeadphones = decode(Bool.self, from: rawSettings[.isWearingHeadphones], defaultValue: Self.defaultIsWearingHeadphones, key: .isWearingHeadphones)
        }
        if shouldApply(.crosstalkEnabled) {
            self.crosstalkEnabled = decode(Bool.self, from: rawSettings[.crosstalkEnabled], defaultValue: Self.defaultCrosstalkEnabled, key: .crosstalkEnabled)
        }
        if shouldApply(.crosstalkSimilarityThreshold) {
            let value = decode(Double.self, from: rawSettings[.crosstalkSimilarityThreshold], defaultValue: Self.defaultCrosstalkSimilarityThreshold, key: .crosstalkSimilarityThreshold)
            self.crosstalkSimilarityThreshold = min(max(value, 0.5), 0.95)
        }
        if shouldApply(.speakerEchoSuppression) {
            self.speakerEchoSuppression = decode(Bool.self, from: rawSettings[.speakerEchoSuppression], defaultValue: Self.defaultSpeakerEchoSuppression, key: .speakerEchoSuppression)
        }

        if shouldApply(.subtitleMeColor) {
            self.subtitleMeColor = decode(CodableColor.self, from: rawSettings[.subtitleMeColor], defaultValue: Self.defaultSubtitleMeColor, key: .subtitleMeColor)
        }
        if shouldApply(.subtitleRemoteColor) {
            self.subtitleRemoteColor = decode(CodableColor.self, from: rawSettings[.subtitleRemoteColor], defaultValue: Self.defaultSubtitleRemoteColor, key: .subtitleRemoteColor)
        }
        if shouldApply(.subtitleFontSize) {
            let value = decode(Double.self, from: rawSettings[.subtitleFontSize], defaultValue: Self.defaultSubtitleFontSize, key: .subtitleFontSize)
            self.subtitleFontSize = min(max(value, 11.0), 28.0)
        }
        if shouldApply(.subtitleOpacity) {
            if let rawOpacity = rawSettings[.subtitleOpacity] {
                let value = decode(Double.self, from: rawOpacity, defaultValue: Self.defaultSubtitleOpacity, key: .subtitleOpacity)
                self.subtitleOpacity = min(max(value, 0.2), 1.0)
            } else if let legacyOpacity = userDefaults.object(forKey: "ScribeSubtitleOpacity") as? Double {
                // F-2 一次性迁移：将旧 UserDefaults 中的透明度迁入 settings 表
                let clamped = min(max(legacyOpacity, 0.2), 1.0)
                self.subtitleOpacity = clamped
                persist(clamped, forKey: .subtitleOpacity)
            } else {
                self.subtitleOpacity = Self.defaultSubtitleOpacity
            }
        }
        if shouldApply(.subtitleMaxSegments) {
            let value = decode(Int.self, from: rawSettings[.subtitleMaxSegments], defaultValue: Self.defaultSubtitleMaxSegments, key: .subtitleMaxSegments)
            self.subtitleMaxSegments = min(max(value, 10), 200)
        }

        if shouldApply(.aiEnabled) {
            self.aiEnabled = decode(Bool.self, from: rawSettings[.aiEnabled], defaultValue: Self.defaultAIEnabled, key: .aiEnabled)
        }
        if shouldApply(.aiBaseURL) {
            self.aiBaseURL = decode(String.self, from: rawSettings[.aiBaseURL], defaultValue: Self.defaultAIBaseURL, key: .aiBaseURL)
        }
        if shouldApply(.aiModel) {
            self.aiModel = decode(String.self, from: rawSettings[.aiModel], defaultValue: Self.defaultAIModel, key: .aiModel)
        }
        if shouldApply(.aiCleaningMode) {
            self.aiCleaningMode = decode(AICleaningPreference.self, from: rawSettings[.aiCleaningMode], defaultValue: Self.defaultAICleaningMode, key: .aiCleaningMode)
        }
        if shouldApply(.retentionDays) {
            let value = decode(Int.self, from: rawSettings[.retentionDays], defaultValue: Self.defaultRetentionDays, key: .retentionDays)
            self.retentionDays = max(0, value)
        }
        if shouldApply(.saveAudioRecording) {
            self.saveAudioRecording = decode(
                Bool.self,
                from: rawSettings[.saveAudioRecording],
                defaultValue: Self.defaultSaveAudioRecording,
                key: .saveAudioRecording
            )
        }
        if shouldApply(.appLanguage) {
            self.appLanguage = decode(
                AppLanguage.self,
                from: rawSettings[.appLanguage],
                defaultValue: Self.defaultAppLanguage,
                key: .appLanguage
            )
            AppLanguageBootstrap.apply(self.appLanguage, to: userDefaults)
        }
        if shouldApply(.automaticallyChecksForUpdates) {
            self.automaticallyChecksForUpdates = decode(
                Bool.self,
                from: rawSettings[.automaticallyChecksForUpdates],
                defaultValue: Self.defaultAutomaticallyChecksForUpdates,
                key: .automaticallyChecksForUpdates
            )
        }
        if shouldApply(.globalShortcuts) {
            if let rawShortcuts = rawSettings[.globalShortcuts] {
                let decoded = decode(
                    [String: StoredShortcutSlot].self,
                    from: rawShortcuts,
                    defaultValue: [:],
                    key: .globalShortcuts
                )
                var merged = Self.defaultShortcuts
                for (rawKey, slot) in decoded {
                    guard let action = ShortcutAction(rawValue: rawKey) else { continue }
                    if let combo = slot.combination {
                        merged[action] = combo
                    } else {
                        merged.removeValue(forKey: action)
                    }
                }
                self.shortcutBindings = merged
            } else {
                self.shortcutBindings = Self.defaultShortcuts
            }
        }

        if !(respectDirtyKeys && isAPIKeyDirty) {
            self.aiAPIKey = loadedAPIKey ?? ""
        }

        validateSelectedMicrophone()
        notifySubtitleStyleChanged()
        notifyShortcutsChanged()
        notifyAutomaticallyChecksForUpdatesChanged()
    }

    // MARK: - 麦克风设备刷新与拔出回退

    /// 刷新可用麦克风列表；若当前选择的麦克风已拔出，自动回退为系统默认并更新提示。
    public func refreshMicrophones() {
        availableMicrophones = microphoneProvider.availableMicrophones()
        validateSelectedMicrophone()
    }

    /// 清除麦克风断开提示，并将选择重置为系统默认。
    public func resetMicrophoneToSystemDefault() {
        microphoneDeviceID = nil
        disconnectedMicrophoneNotice = nil
    }

    // MARK: - 采集应用列表与选择（A-4）

    /// 刷新当前可共享的运行中应用列表（含应用图标）。
    public func refreshRunningApplications() async {
        isLoadingRunningApplications = true
        runningApplicationsErrorMessage = nil
        defer { isLoadingRunningApplications = false }

        do {
            availableRunningApplications = try await runningApplicationProvider.availableApplications(includeIcons: true)
        } catch {
            runningApplicationsErrorMessage = AppErrorLocalization.message(for: error)
            logger.warning("Failed to load running applications: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 判断预设应用是否已全部勾选。
    public func isPresetSelected(_ preset: AppFilterPreset) -> Bool {
        !preset.bundleIDs.isEmpty && preset.bundleIDs.allSatisfy { captureTargetBundleIDs.contains($0) }
    }

    /// 勾选或取消勾选一个预设应用（同步增删其全部关联 Bundle ID）。
    public func setPreset(_ preset: AppFilterPreset, selected: Bool) {
        var updated = captureTargetBundleIDs
        if selected {
            for id in preset.bundleIDs where !updated.contains(id) {
                updated.append(id)
            }
        } else {
            let removeSet = Set(preset.bundleIDs)
            updated.removeAll { removeSet.contains($0) }
        }
        captureTargetBundleIDs = updated
    }

    /// 判断单个 Bundle ID 是否已勾选。
    public func isBundleIDSelected(_ bundleID: String) -> Bool {
        captureTargetBundleIDs.contains(bundleID)
    }

    /// 勾选或取消勾选单个 Bundle ID。
    public func setBundleID(_ bundleID: String, selected: Bool) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = captureTargetBundleIDs
        if selected {
            if !updated.contains(trimmed) {
                updated.append(trimmed)
            }
        } else {
            updated.removeAll { $0 == trimmed }
        }
        captureTargetBundleIDs = updated
    }

    /// 去重并清理空白 Bundle ID，保持选择顺序。
    public nonisolated static func normalizeBundleIDs(_ bundleIDs: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in bundleIDs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private func validateSelectedMicrophone() {
        guard let selectedID = microphoneDeviceID else {
            disconnectedMicrophoneNotice = nil
            return
        }
        if let matched = availableMicrophones.first(where: { $0.id == selectedID }) {
            if selectedMicrophoneName != matched.name {
                selectedMicrophoneName = matched.name
            }
            disconnectedMicrophoneNotice = nil
        } else {
            let missingName = selectedMicrophoneName ?? selectedID
            disconnectedMicrophoneNotice = String(
                format: NSLocalizedString("已选择的麦克风「%@」已断开，已自动回退为系统默认麦克风", comment: ""),
                missingName
            )
            logger.info("Selected microphone disconnected; falling back to system default")
        }
    }

    private func registerDeviceObservers() {
        let center = NotificationCenter.default
        let connected = center.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshMicrophones()
            }
        }
        let disconnected = center.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshMicrophones()
            }
        }
        deviceObservers.add(connected)
        deviceObservers.add(disconnected)
    }

    // MARK: - AI 测试连接

    /// 向已配置的 OpenAI 兼容服务发送极短测试消息，并在原位更新 `aiConnectionTestState`。
    public func testAIConnection() async {
        guard let config = makeLLMConfiguration(forceEnabled: true) else {
            aiConnectionTestState = .failure(NSLocalizedString("请填写有效的 Base URL 与模型名称", comment: ""))
            return
        }

        aiConnectionTestState = .testing
        let client = llmClientFactory(config)
        let startedAt = Date()

        do {
            let reply = try await client.complete(messages: [
                LLMMessage(role: .user, content: "ping")
            ])
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            let trimmedReply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedReply.isEmpty {
                aiConnectionTestState = .success(
                    String(format: NSLocalizedString("连接成功（%d ms）", comment: ""), elapsedMs)
                )
            } else {
                let preview = String(trimmedReply.prefix(40))
                aiConnectionTestState = .success(
                    String(format: NSLocalizedString("连接成功（%d ms）：%@", comment: ""), elapsedMs, preview)
                )
            }
        } catch {
            aiConnectionTestState = .failure(AppErrorLocalization.message(for: error))
        }
    }

    // MARK: - 内部编解码与后台写入

    private func persist<T: Codable>(_ value: T, forKey key: SettingKey) {
        dirtyKeys.insert(key)
        guard let repo = repository else { return }
        guard let encoded = encode(value) else {
            logger.error("Failed to encode setting for key \(key.rawValue, privacy: .public)")
            return
        }
        enqueueWrite { [logger] in
            do {
                try repo.setSettingValue(encoded, forKey: key.rawValue)
            } catch {
                logger.error("Failed to save setting \(key.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func persistOptional<T: Codable>(_ value: T?, forKey key: SettingKey) {
        dirtyKeys.insert(key)
        guard let repo = repository else { return }
        let encoded: String?
        if let value {
            encoded = encode(value)
        } else {
            encoded = nil
        }
        enqueueWrite { [logger] in
            do {
                try repo.setSettingValue(encoded, forKey: key.rawValue)
            } catch {
                logger.error("Failed to save setting \(key.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func persistAPIKeyToKeychain(_ value: String) {
        let kc = keychain
        enqueueWrite { [logger] in
            do {
                if value.isEmpty {
                    try kc.delete(account: Self.aiAPIKeyAccount)
                } else {
                    try kc.save(value, account: Self.aiAPIKeyAccount)
                }
            } catch {
                logger.error("Failed to update API key in Keychain: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func enqueueWrite(_ operation: @escaping @Sendable () -> Void) {
        let previous = writeTail
        writeTail = Task.detached(priority: .utility) {
            await previous?.value
            operation()
        }
    }

    private func encode<T: Codable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func decode<T: Codable>(
        _ type: T.Type,
        from raw: String?,
        defaultValue: T,
        key: SettingKey
    ) -> T {
        guard let raw else { return defaultValue }
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(T.self, from: data) else {
            logger.warning("Corrupted or incompatible setting value for key \(key.rawValue, privacy: .public); falling back to default")
            return defaultValue
        }
        return decoded
    }

    private func decodeOptional<T: Codable>(
        _ type: T.Type,
        from raw: String?,
        key: SettingKey
    ) -> T? {
        guard let raw else { return nil }
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(T.self, from: data) else {
            logger.warning("Corrupted or incompatible optional setting value for key \(key.rawValue, privacy: .public); falling back to nil")
            return nil
        }
        return decoded
    }

    private func notifySubtitleStyleChanged() {
        onSubtitleStyleChanged?(subtitleStyleSnapshot)
    }

    private func notifyShortcutsChanged() {
        onShortcutsChanged?(shortcutBindings)
    }

    private func notifyAutomaticallyChecksForUpdatesChanged() {
        onAutomaticallyChecksForUpdatesChanged?(automaticallyChecksForUpdates)
    }
}

/// 供 `SettingsStore` 调用 `ASRFactory.defaultEngine(for:)` 时使用的轻量环境代理（支持按注入的 `macOSMajorVersion` 进行单元测试）。
private struct SettingsASREnvironmentProxy: ASREnvironment {
    let macOSMajorVersion: Int

    var isAppleSpeechAvailable: Bool {
        DefaultASREnvironment.shared.isAppleSpeechAvailable
    }

    func isAppleSpeechLocaleSupported(_ locale: Locale) async -> Bool {
        await DefaultASREnvironment.shared.isAppleSpeechLocaleSupported(locale)
    }
}
