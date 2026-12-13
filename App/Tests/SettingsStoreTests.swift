import Foundation
@testable import Scribe
import ScribeAI
import ScribeASR
import ScribeCapture
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import ScribeStorage
import XCTest

/// 测试用麦克风设备枚举替身。
private final class MockMicrophoneDeviceProvider: MicrophoneDeviceProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [MicrophoneDevice]

    init(devices: [MicrophoneDevice]) {
        self.devices = devices
    }

    func setDevices(_ newDevices: [MicrophoneDevice]) {
        lock.withLock { devices = newDevices }
    }

    func availableMicrophones() -> [MicrophoneDevice] {
        lock.withLock { devices }
    }
}

/// 测试用运行中应用枚举替身（隔离 ScreenCaptureKit）。
private final class MockRunningApplicationProvider: RunningApplicationProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var applications: [ShareableApplication]

    init(applications: [ShareableApplication] = []) {
        self.applications = applications
    }

    func setApplications(_ newApps: [ShareableApplication]) {
        lock.withLock { applications = newApps }
    }

    func availableApplications(includeIcons: Bool) async throws -> [ShareableApplication] {
        lock.withLock { applications }
    }
}

/// 测试用快照记录容器（线程安全）。
private final class SnapshotRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [SessionConfigurationSnapshot] = []

    func append(_ snapshot: SessionConfigurationSnapshot) {
        lock.withLock { snapshots.append(snapshot) }
    }

    var all: [SessionConfigurationSnapshot] {
        lock.withLock { snapshots }
    }
}

@MainActor
final class SettingsStoreTests: XCTestCase {

    // MARK: - 默认值测试

    func testDefaultValues() async throws {
        let db = try ScribeDatabase.inMemory()
        let keychain = InMemoryKeychainStore()
        let store = SettingsStore(
            repository: db.repository,
            keychain: keychain,
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            macOSMajorVersion: 15,
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        XCTAssertEqual(store.enginePreference, .auto)
        XCTAssertEqual(store.whisperModelName, "")
        XCTAssertFalse(store.enableInterimResults)
        XCTAssertTrue(store.enableScriptNormalization)
        XCTAssertEqual(store.localeIdentifier, "zh-CN")
        XCTAssertNil(store.microphoneDeviceID)
        XCTAssertFalse(store.isWearingHeadphones)
        XCTAssertTrue(store.crosstalkEnabled)
        XCTAssertEqual(store.crosstalkSimilarityThreshold, 0.8, accuracy: 0.0001)
        XCTAssertEqual(store.subtitleFontSize, 15.0, accuracy: 0.0001)
        XCTAssertEqual(store.subtitleOpacity, 0.85, accuracy: 0.0001)
        XCTAssertEqual(store.subtitleMaxSegments, 50)
        XCTAssertFalse(store.aiEnabled)
        XCTAssertEqual(store.aiBaseURL, "https://api.openai.com/v1")
        XCTAssertEqual(store.aiModel, "gpt-4o-mini")
        XCTAssertEqual(store.aiAPIKey, "")
        XCTAssertEqual(store.aiCleaningMode, .off)
        XCTAssertEqual(store.retentionDays, 0)
        XCTAssertFalse(store.saveAudioRecording)
        XCTAssertTrue(store.automaticallyChecksForUpdates)
    }

    // MARK: - 读写持久化测试

    func testSettingsReadWritePersistenceRoundTrip() async throws {
        let db = try ScribeDatabase.inMemory()
        let keychain = InMemoryKeychainStore()
        let micProvider = MockMicrophoneDeviceProvider(devices: [
            MicrophoneDevice(id: "mic-usb-1", name: "USB 麦克风")
        ])
        let defaults = makeIsolatedUserDefaults()

        let store = SettingsStore(
            repository: db.repository,
            keychain: keychain,
            microphoneProvider: micProvider,
            macOSMajorVersion: 26,
            userDefaults: defaults,
            autoLoad: false,
            observeDeviceNotifications: false
        )

        store.enginePreference = .appleSpeech
        store.whisperModelName = "openai_whisper-small"
        store.enableInterimResults = true
        store.enableScriptNormalization = false
        store.microphoneDeviceID = "mic-usb-1"
        store.crosstalkSimilarityThreshold = 0.75
        store.subtitleMeColor = CodableColor(red: 0.2, green: 0.8, blue: 0.4, alpha: 1.0)
        store.subtitleRemoteColor = CodableColor(red: 0.9, green: 0.7, blue: 0.2, alpha: 1.0)
        store.subtitleFontSize = 20.0
        store.subtitleOpacity = 0.65
        store.subtitleMaxSegments = 80
        store.aiEnabled = true
        store.aiBaseURL = "http://localhost:11434/v1"
        store.aiModel = "qwen2.5:7b"
        store.aiCleaningMode = .ruleBased
        store.retentionDays = 30
        store.saveAudioRecording = true
        store.automaticallyChecksForUpdates = false

        await store.flushPendingWrites()

        // 新建实例从同一数据库加载，验证持久化生效
        let reloaded = SettingsStore(
            repository: db.repository,
            keychain: keychain,
            microphoneProvider: micProvider,
            macOSMajorVersion: 26,
            userDefaults: defaults,
            autoLoad: false,
            observeDeviceNotifications: false
        )
        await reloaded.reload()

        XCTAssertEqual(reloaded.enginePreference, .appleSpeech)
        XCTAssertEqual(reloaded.whisperModelName, "openai_whisper-small")
        XCTAssertTrue(reloaded.enableInterimResults)
        XCTAssertFalse(reloaded.enableScriptNormalization)
        XCTAssertEqual(reloaded.microphoneDeviceID, "mic-usb-1")
        XCTAssertEqual(reloaded.crosstalkSimilarityThreshold, 0.75, accuracy: 0.0001)
        XCTAssertEqual(reloaded.subtitleMeColor, CodableColor(red: 0.2, green: 0.8, blue: 0.4, alpha: 1.0))
        XCTAssertEqual(reloaded.subtitleRemoteColor, CodableColor(red: 0.9, green: 0.7, blue: 0.2, alpha: 1.0))
        XCTAssertEqual(reloaded.subtitleFontSize, 20.0, accuracy: 0.0001)
        XCTAssertEqual(reloaded.subtitleOpacity, 0.65, accuracy: 0.0001)
        XCTAssertEqual(reloaded.subtitleMaxSegments, 80)
        XCTAssertTrue(reloaded.aiEnabled)
        XCTAssertEqual(reloaded.aiBaseURL, "http://localhost:11434/v1")
        XCTAssertEqual(reloaded.aiModel, "qwen2.5:7b")
        XCTAssertEqual(reloaded.aiCleaningMode, .ruleBased)
        XCTAssertEqual(reloaded.retentionDays, 30)
        XCTAssertTrue(reloaded.saveAudioRecording)
        XCTAssertFalse(reloaded.automaticallyChecksForUpdates)
    }

    // MARK: - 类型错误旧值回退默认

    func testCorruptedOrWrongTypeValuesFallbackToDefaults() async throws {
        let db = try ScribeDatabase.inMemory()
        // 写入类型错误或非法 JSON 的旧值
        try db.repository.setSettingValue("\"not-a-valid-engine\"", forKey: SettingKey.enginePreference.rawValue)
        try db.repository.setSettingValue("\"not-a-bool\"", forKey: SettingKey.enableInterimResults.rawValue)
        try db.repository.setSettingValue("{broken-json", forKey: SettingKey.subtitleMeColor.rawValue)
        try db.repository.setSettingValue("\"NaN\"", forKey: SettingKey.subtitleFontSize.rawValue)
        try db.repository.setSettingValue("true", forKey: SettingKey.subtitleMaxSegments.rawValue)
        try db.repository.setSettingValue("999", forKey: SettingKey.aiCleaningMode.rawValue)
        try db.repository.setSettingValue("\"bad-double\"", forKey: SettingKey.crosstalkSimilarityThreshold.rawValue)

        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            macOSMajorVersion: 26,
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        await store.reload()

        XCTAssertEqual(store.enginePreference, SettingsStore.defaultEnginePreference)
        XCTAssertEqual(store.enableInterimResults, SettingsStore.defaultEnableInterimResults)
        XCTAssertEqual(store.subtitleMeColor, SettingsStore.defaultSubtitleMeColor)
        XCTAssertEqual(store.subtitleFontSize, SettingsStore.defaultSubtitleFontSize, accuracy: 0.0001)
        XCTAssertEqual(store.subtitleMaxSegments, SettingsStore.defaultSubtitleMaxSegments)
        XCTAssertEqual(store.aiCleaningMode, SettingsStore.defaultAICleaningMode)
        XCTAssertEqual(store.crosstalkSimilarityThreshold, SettingsStore.defaultCrosstalkSimilarityThreshold, accuracy: 0.0001)
    }

    // MARK: - API Key 仅存 Keychain，不写入 settings 表

    func testAPIKeyStoredOnlyInKeychainAndNeverInSettingsTable() async throws {
        let db = try ScribeDatabase.inMemory()
        let keychain = InMemoryKeychainStore()
        let secretKey = "sk-test-secret-key-do-not-persist-in-sqlite-987654"

        let store = SettingsStore(
            repository: db.repository,
            keychain: keychain,
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        store.aiEnabled = true
        store.aiAPIKey = secretKey
        await store.flushPendingWrites()

        // 1. 验证 Keychain 中保存了 API Key
        XCTAssertEqual(try keychain.read(account: SettingsStore.aiAPIKeyAccount), secretKey)

        // 2. 验证 settings 表中任何 key 均不包含该密钥
        for key in SettingKey.allCases {
            let value = try db.repository.settingValue(forKey: key.rawValue)
            XCTAssertFalse(value?.contains(secretKey) ?? false, "settings 表键 \(key.rawValue) 不得包含 API Key")
        }
        XCTAssertNil(try db.repository.settingValue(forKey: "ai.apiKey"))
        XCTAssertNil(try db.repository.settingValue(forKey: "apiKey"))

        // 3. 验证重新加载能从 Keychain 恢复
        let reloaded = SettingsStore(
            repository: db.repository,
            keychain: keychain,
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        await reloaded.reload()
        XCTAssertEqual(reloaded.aiAPIKey, secretKey)

        // 4. 清空 API Key 会从 Keychain 删除
        reloaded.aiAPIKey = ""
        await reloaded.flushPendingWrites()
        XCTAssertNil(try keychain.read(account: SettingsStore.aiAPIKeyAccount))
    }

    // MARK: - AppleSpeech 在 macOS 15 不可选（注入系统版本）

    func testAppleSpeechNotSelectableOnMacOS15() async throws {
        let db = try ScribeDatabase.inMemory()
        // 模拟旧库中残留了 appleSpeech 配置
        try db.repository.setSettingValue("\"appleSpeech\"", forKey: SettingKey.enginePreference.rawValue)

        let store15 = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            macOSMajorVersion: 15,
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        XCTAssertFalse(store15.isAppleSpeechSelectable)
        XCTAssertEqual(store15.availableEnginePreferences, [.auto, .whisper])

        // 加载残留的 appleSpeech 时自动回退到 auto
        await store15.reload()
        XCTAssertEqual(store15.enginePreference, .auto)

        // 运行时尝试设为 appleSpeech 也会回退到 auto
        store15.enginePreference = .appleSpeech
        XCTAssertEqual(store15.enginePreference, .auto)

        // 对比：macOS 26 可选 AppleSpeech
        let store26 = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            macOSMajorVersion: 26,
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        XCTAssertTrue(store26.isAppleSpeechSelectable)
        XCTAssertTrue(store26.availableEnginePreferences.contains(.appleSpeech))
        store26.enginePreference = .appleSpeech
        XCTAssertEqual(store26.enginePreference, .appleSpeech)
    }

    // MARK: - 麦克风拔出回退与耳机快捷开关

    func testDisconnectedMicrophoneFallsBackToSystemDefaultWithNotice() {
        let provider = MockMicrophoneDeviceProvider(devices: [
            MicrophoneDevice(id: "mic-airpods", name: "AirPods Pro")
        ])
        let store = SettingsStore(
            repository: nil,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: provider,
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        store.microphoneDeviceID = "mic-airpods"
        XCTAssertEqual(store.effectiveMicrophoneDeviceID, "mic-airpods")
        XCTAssertNil(store.disconnectedMicrophoneNotice)

        // 模拟设备拔出
        provider.setDevices([])
        store.refreshMicrophones()

        XCTAssertNil(store.effectiveMicrophoneDeviceID, "已拔出设备必须回退为系统默认(nil)")
        XCTAssertNotNil(store.disconnectedMicrophoneNotice)
        XCTAssertTrue(store.disconnectedMicrophoneNotice?.contains("AirPods Pro") ?? false)

        // 用户确认切换为系统默认后提示消失
        store.resetMicrophoneToSystemDefault()
        XCTAssertNil(store.microphoneDeviceID)
        XCTAssertNil(store.disconnectedMicrophoneNotice)
    }

    func testHeadphonesToggleControlsCrosstalk() {
        let store = SettingsStore(
            repository: nil,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        XCTAssertFalse(store.isWearingHeadphones)
        XCTAssertTrue(store.crosstalkEnabled)

        store.isWearingHeadphones = true
        XCTAssertFalse(store.crosstalkEnabled, "开启戴耳机后应自动关闭串音去重")

        store.crosstalkEnabled = true
        XCTAssertFalse(store.isWearingHeadphones, "手动重新开启串音去重后应取消戴耳机状态")
    }

    // MARK: - 字幕样式立即生效与 F-2 UserDefaults 迁移

    func testSubtitleStyleAppliesImmediatelyAndMigratesLegacyOpacity() async throws {
        let db = try ScribeDatabase.inMemory()
        let defaults = makeIsolatedUserDefaults()
        defaults.set(0.6, forKey: "ScribeSubtitleOpacity")

        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            userDefaults: defaults,
            autoLoad: false,
            observeDeviceNotifications: false
        )
        let subtitleVM = SubtitleViewModel()
        store.onSubtitleStyleChanged = { [weak subtitleVM] style in
            subtitleVM?.applyStyle(style)
        }

        await store.reload()
        XCTAssertEqual(store.subtitleOpacity, 0.6, accuracy: 0.0001, "首次加载应迁移旧 UserDefaults 透明度")
        XCTAssertEqual(subtitleVM.opacity, 0.6, accuracy: 0.0001)

        // 修改字幕样式应立即反映到 SubtitleViewModel
        store.subtitleFontSize = 22.0
        store.subtitleMaxSegments = 30
        store.subtitleOpacity = 0.9

        XCTAssertEqual(subtitleVM.fontSize, 22.0, accuracy: 0.0001)
        XCTAssertEqual(subtitleVM.maxSegmentsCount, 30)
        XCTAssertEqual(subtitleVM.opacity, 0.9, accuracy: 0.0001)
    }

    // MARK: - AI 测试连接（成功与失败）

    func testAIConnectionTestSuccessAndFailure() async {
        // 1. 成功路径
        let successStore = SettingsStore(
            repository: nil,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            llmClientFactory: { _ in
                MockLLMClient(cannedCompletion: .success("pong"))
            },
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        await successStore.testAIConnection()
        if case let .success(msg) = successStore.aiConnectionTestState {
            XCTAssertTrue(msg.contains("pong"))
        } else {
            XCTFail("Expected .success, got \(successStore.aiConnectionTestState)")
        }

        // 2. 失败路径
        let failureStore = SettingsStore(
            repository: nil,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            llmClientFactory: { _ in
                MockLLMClient(cannedCompletion: .failure(LLMError.unauthorized))
            },
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        await failureStore.testAIConnection()
        if case let .failure(msg) = failureStore.aiConnectionTestState {
            XCTAssertFalse(msg.isEmpty)
        } else {
            XCTFail("Expected .failure, got \(failureStore.aiConnectionTestState)")
        }
    }

    // MARK: - 修改设置后下一次 SessionManager 工厂取到新配置

    func testNextSessionManagerFactoryReceivesUpdatedConfiguration() async throws {
        let db = try ScribeDatabase.inMemory()
        let micProvider = MockMicrophoneDeviceProvider(devices: [
            MicrophoneDevice(id: "mic-studio", name: "Studio Mic")
        ])
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: micProvider,
            macOSMajorVersion: 26,
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        let recorder = SnapshotRecorder()
        let expectedDecision = ASRFactoryDecision(
            requestedEngine: .whisper,
            selectedEngine: .whisper,
            isFallback: false,
            reason: .explicitSelection
        )

        let model = AppModel(
            configuredSessionManagerFactory: { snapshot in
                recorder.append(snapshot)
                let capture = MockCaptureService()
                let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
                let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote
                )
                return (manager, expectedDecision)
            },
            settingsStore: store,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            windowManager: MockPermissionsWindowManager(),
            subtitleViewModel: SubtitleViewModel(),
            subtitleWindowManager: MockSubtitleWindowManager(),
            sessionRecorder: nil
        )

        // 第一次录制：使用默认配置
        await model.start()
        try await waitForState(model, .recording)
        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(recorder.all[0].enginePreference, .auto)
        XCTAssertNil(recorder.all[0].microphoneDeviceID)
        XCTAssertTrue(recorder.all[0].crosstalkEnabled)
        XCTAssertFalse(recorder.all[0].enableInterimResults)
        XCTAssertEqual(model.lastASRDecision, expectedDecision)

        // 停止第一次录制
        await model.stop()
        try await waitForState(model, .idle)

        // 修改设置
        store.enginePreference = .whisper
        store.whisperModelName = "openai_whisper-base"
        store.enableInterimResults = true
        store.enableScriptNormalization = false
        store.microphoneDeviceID = "mic-studio"
        store.isWearingHeadphones = true
        store.crosstalkSimilarityThreshold = 0.7

        // 第二次录制：工厂必须取到最新配置
        await model.start()
        try await waitForState(model, .recording)
        XCTAssertEqual(recorder.all.count, 2)
        guard recorder.all.count == 2 else { return }
        let second = recorder.all[1]
        XCTAssertEqual(second.enginePreference, .whisper)
        XCTAssertEqual(second.whisperModelName, "openai_whisper-base")
        XCTAssertTrue(second.enableInterimResults)
        XCTAssertFalse(second.enableScriptNormalization)
        XCTAssertEqual(second.microphoneDeviceID, "mic-studio")
        XCTAssertFalse(second.crosstalkEnabled)
        XCTAssertEqual(second.crosstalkSimilarityThreshold, 0.7, accuracy: 0.0001)

        await model.stop()
        try await waitForState(model, .idle)
    }

    // MARK: - 采集范围（A-4）持久化、快照与替身隔离

    func testCaptureScopePersistenceAndSessionSnapshot() async throws {
        let db = try ScribeDatabase.inMemory()
        let appProvider = MockRunningApplicationProvider(applications: [
            ShareableApplication(bundleIdentifier: "com.google.Chrome", applicationName: "Google Chrome", processID: 101),
            ShareableApplication(bundleIdentifier: "com.spotify.client", applicationName: "Spotify", processID: 102)
        ])

        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            runningApplicationProvider: appProvider,
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        XCTAssertEqual(store.captureScopeMode, .allSystemAudio)
        XCTAssertEqual(store.captureTargetBundleIDs, [])
        XCTAssertEqual(store.makeSessionConfiguration().captureFilter, .allSystemAudio)

        await store.refreshRunningApplications()
        XCTAssertEqual(store.availableRunningApplications.count, 2)

        store.captureScopeMode = .selectedApps
        if let chromePreset = AppFilterPreset.meetingPresets.first(where: { $0.bundleIDs.contains("com.google.Chrome") }) {
            store.setPreset(chromePreset, selected: true)
            XCTAssertTrue(store.isPresetSelected(chromePreset))
        }
        store.setBundleID("com.spotify.client", selected: true)
        store.setBundleID("  com.spotify.client  ", selected: true) // 去重验证

        XCTAssertEqual(store.captureTargetBundleIDs, ["com.google.Chrome", "com.spotify.client"])
        XCTAssertEqual(
            store.makeSessionConfiguration().captureFilter,
            .apps(bundleIDs: ["com.google.Chrome", "com.spotify.client"])
        )

        await store.flushPendingWrites()

        // 重新从同一数据库加载验证持久化
        let reloaded = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            runningApplicationProvider: MockRunningApplicationProvider(),
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        await reloaded.reload()

        XCTAssertEqual(reloaded.captureScopeMode, .selectedApps)
        XCTAssertEqual(reloaded.captureTargetBundleIDs, ["com.google.Chrome", "com.spotify.client"])
        XCTAssertEqual(
            reloaded.makeSessionConfiguration().captureFilter,
            .apps(bundleIDs: ["com.google.Chrome", "com.spotify.client"])
        )
    }

    func testWhisperDefaultModelCopyIncludesDefaultModelNameAndPreservesTiny() async throws {
        let prompt = TranscriptionSettingsTab.defaultWhisperModelPrompt
        let menuTitle = TranscriptionSettingsTab.defaultWhisperModelMenuTitle
        XCTAssertTrue(prompt.contains(WhisperEngine.defaultModelName))
        XCTAssertTrue(menuTitle.contains(WhisperEngine.defaultModelName))

        let db = try ScribeDatabase.inMemory()
        let keychain = InMemoryKeychainStore()
        let defaults = makeIsolatedUserDefaults()
        let store = SettingsStore(
            repository: db.repository,
            keychain: keychain,
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            runningApplicationProvider: MockRunningApplicationProvider(),
            userDefaults: defaults,
            autoLoad: false,
            observeDeviceNotifications: false
        )
        XCTAssertEqual(store.whisperModelName, "")
        XCTAssertNil(store.makeSessionConfiguration().whisperModelName)

        store.whisperModelName = "openai_whisper-tiny"
        await store.flushPendingWrites()

        let reloaded = SettingsStore(
            repository: db.repository,
            keychain: keychain,
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            runningApplicationProvider: MockRunningApplicationProvider(),
            userDefaults: defaults,
            autoLoad: false,
            observeDeviceNotifications: false
        )
        await reloaded.reload()
        XCTAssertEqual(reloaded.whisperModelName, "openai_whisper-tiny")
        XCTAssertEqual(reloaded.makeSessionConfiguration().whisperModelName, "openai_whisper-tiny")
    }

    /// F-13: isSelectedAppsScopeEmpty 在 allSystemAudio / selectedApps 空 / 勾选应用后的状态切换。
    func testIsSelectedAppsScopeEmptyStates() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            runningApplicationProvider: MockRunningApplicationProvider(),
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        store.captureScopeMode = .allSystemAudio
        store.captureTargetBundleIDs = []
        XCTAssertFalse(store.isSelectedAppsScopeEmpty)

        store.captureScopeMode = .selectedApps
        XCTAssertTrue(store.isSelectedAppsScopeEmpty)

        store.setBundleID("com.tencent.meeting", selected: true)
        XCTAssertFalse(store.isSelectedAppsScopeEmpty)
    }

    /// F-15: speakerEchoSuppression 默认 false、持久化、重载及损坏值回退 false。
    func testSpeakerEchoSuppressionPersistenceReloadAndCorruptedFallback() async throws {
        let db = try ScribeDatabase.inMemory()
        let defaults = makeIsolatedUserDefaults()
        let keychain = InMemoryKeychainStore()

        let store = SettingsStore(
            repository: db.repository,
            keychain: keychain,
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            runningApplicationProvider: MockRunningApplicationProvider(),
            userDefaults: defaults,
            autoLoad: false,
            observeDeviceNotifications: false
        )
        XCTAssertFalse(store.speakerEchoSuppression)

        store.speakerEchoSuppression = true
        await store.flushPendingWrites()

        let reloaded = SettingsStore(
            repository: db.repository,
            keychain: keychain,
            microphoneProvider: MockMicrophoneDeviceProvider(devices: []),
            runningApplicationProvider: MockRunningApplicationProvider(),
            userDefaults: defaults,
            autoLoad: false,
            observeDeviceNotifications: false
        )
        await reloaded.reload()
        XCTAssertTrue(reloaded.speakerEchoSuppression)

        try db.repository.setSettingValue("{corrupted-json", forKey: SettingKey.speakerEchoSuppression.rawValue)
        await reloaded.reload()
        XCTAssertFalse(reloaded.speakerEchoSuppression)
    }

    // MARK: - 辅助方法

    private func makeIsolatedUserDefaults() -> UserDefaults {
        let suiteName = "com.scribe.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func waitForState(
        _ model: AppModel,
        _ expected: SessionState,
        timeoutSeconds: TimeInterval = 3.0
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if model.sessionState == expected {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for AppModel to reach \(expected), current: \(model.sessionState)")
    }
}
