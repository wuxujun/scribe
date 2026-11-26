import AppKit
import Carbon.HIToolbox
import Foundation
@testable import Scribe
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import ScribeStorage
import XCTest

@MainActor
final class GlobalShortcutTests: XCTestCase {

    /// 辅助方法：轮询等待直到满足条件或超时。
    private func waitForCondition(
        timeoutSeconds: TimeInterval = 3.0,
        intervalNanoseconds: UInt64 = 20_000_000,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: intervalNanoseconds)
        }
        XCTFail("Timed out waiting for condition after \(timeoutSeconds)s")
    }

    private func makeIsolatedUserDefaults() -> UserDefaults {
        let suiteName = "com.scribe.tests.shortcuts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    // MARK: - 1. 编码 / 解码与格式化

    func testKeyCombinationCodableAndCarbonModifierRoundTrip() throws {
        let combo = KeyCombination(
            keyCode: UInt32(kVK_ANSI_K),
            modifiers: [.control, .option, .shift, .command]
        )

        let data = try JSONEncoder().encode(combo)
        let decoded = try JSONDecoder().decode(KeyCombination.self, from: data)
        XCTAssertEqual(decoded, combo)
        XCTAssertEqual(decoded.displayString, "⌃⌥⇧⌘K")

        // Carbon 修饰键位掩码双向转换
        let carbonMask = combo.modifiers.carbonModifiers
        XCTAssertEqual(
            carbonMask,
            UInt32(controlKey) | UInt32(optionKey) | UInt32(shiftKey) | UInt32(cmdKey)
        )
        XCTAssertEqual(KeyModifiers(carbonModifiers: carbonMask), combo.modifiers)

        // NSEvent.ModifierFlags 转换
        let eventMods = KeyModifiers(eventFlags: [.command, .option, .capsLock])
        XCTAssertEqual(eventMods, [.command, .option])
        XCTAssertEqual(eventMods.displaySymbols, "⌥⌘")
    }

    func testDefaultCombinationsAreDistinctAndValid() {
        let defaults = ShortcutAction.defaultBindings
        XCTAssertEqual(defaults.count, ShortcutAction.allCases.count)
        XCTAssertEqual(Set(defaults.values).count, ShortcutAction.allCases.count)

        for (action, combo) in defaults {
            XCTAssertTrue(combo.isValidGlobalShortcut, "Default combo for \(action) must be valid")
        }

        XCTAssertEqual(ShortcutAction.toggleRecording.defaultCombination.displayString, "⌃⌥⌘R")
        XCTAssertEqual(ShortcutAction.togglePauseResume.defaultCombination.displayString, "⌃⌥⌘P")
        XCTAssertEqual(ShortcutAction.toggleSubtitleVisibility.defaultCombination.displayString, "⌃⌥⌘S")
        XCTAssertEqual(ShortcutAction.toggleSubtitleClickThrough.defaultCombination.displayString, "⌃⌥⌘T")
    }

    func testShortcutValidityRules() {
        // 无修饰键普通字符键不合法
        XCTAssertFalse(KeyCombination(keyCode: UInt32(kVK_ANSI_A), modifiers: []).isValidGlobalShortcut)
        // 仅 Shift + 普通字符不合法（避免拦截正常大写输入）
        XCTAssertFalse(KeyCombination(keyCode: UInt32(kVK_ANSI_A), modifiers: [.shift]).isValidGlobalShortcut)
        // 纯修饰键不合法
        XCTAssertFalse(KeyCombination(keyCode: UInt32(kVK_Command), modifiers: [.command]).isValidGlobalShortcut)

        // 含 Command / Option / Control 之一合法
        XCTAssertTrue(KeyCombination(keyCode: UInt32(kVK_ANSI_A), modifiers: [.command]).isValidGlobalShortcut)
        XCTAssertTrue(KeyCombination(keyCode: UInt32(kVK_ANSI_A), modifiers: [.option]).isValidGlobalShortcut)
        XCTAssertTrue(KeyCombination(keyCode: UInt32(kVK_ANSI_A), modifiers: [.control]).isValidGlobalShortcut)

        // 功能键 F1–F20 允许单独使用
        XCTAssertTrue(KeyCombination(keyCode: UInt32(kVK_F6), modifiers: []).isValidGlobalShortcut)
    }

    // MARK: - 2. SettingsStore 持久化

    func testShortcutPersistenceCustomClearAndReset() async throws {
        let db = try ScribeDatabase.inMemory()
        let defaults = makeIsolatedUserDefaults()

        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            userDefaults: defaults,
            autoLoad: false,
            observeDeviceNotifications: false
        )

        let customRecord = KeyCombination(keyCode: UInt32(kVK_ANSI_G), modifiers: [.control, .option, .command])
        store.setShortcut(customRecord, for: .toggleRecording)
        store.setShortcut(nil, for: .togglePauseResume)
        await store.flushPendingWrites()

        // 新建 SettingsStore 从同一数据库加载，验证自定义与清除状态均保留
        let reloaded = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            userDefaults: defaults,
            autoLoad: true,
            observeDeviceNotifications: false
        )
        await reloaded.waitForInitialLoad()

        XCTAssertEqual(reloaded.shortcut(for: .toggleRecording), customRecord)
        XCTAssertNil(reloaded.shortcut(for: .togglePauseResume))
        XCTAssertEqual(
            reloaded.shortcut(for: .toggleSubtitleVisibility),
            ShortcutAction.toggleSubtitleVisibility.defaultCombination
        )

        // 恢复默认并持久化
        reloaded.resetShortcutsToDefault()
        await reloaded.flushPendingWrites()

        let afterReset = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            userDefaults: defaults,
            autoLoad: true,
            observeDeviceNotifications: false
        )
        await afterReset.waitForInitialLoad()
        XCTAssertEqual(afterReset.shortcutBindings, ShortcutAction.defaultBindings)
    }

    func testCorruptedShortcutSettingFallsBackToDefaults() async throws {
        let db = try ScribeDatabase.inMemory()
        try db.repository.setSettingValue("{not-valid-json", forKey: SettingKey.globalShortcuts.rawValue)

        let store = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: true,
            observeDeviceNotifications: false
        )
        await store.waitForInitialLoad()

        XCTAssertEqual(store.shortcutBindings, ShortcutAction.defaultBindings)
    }

    // MARK: - 3. 冲突检测与注册失败回滚

    func testConflictDetectionInternalSystemAndExternal() throws {
        let spotlightCombo = KeyCombination(keyCode: UInt32(kVK_Space), modifiers: [.command])
        let externalOccupied = KeyCombination(keyCode: UInt32(kVK_ANSI_K), modifiers: [.command, .option])

        let backend = MockHotKeyBackend(
            systemOccupiedCombinations: [spotlightCombo],
            externallyOccupiedCombinations: [externalOccupied]
        )
        let store = SettingsStore(
            repository: nil,
            keychain: InMemoryKeychainStore(),
            userDefaults: makeIsolatedUserDefaults(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        let model = AppModel(
            settingsStore: store,
            permissionChecker: MockPermissionChecker(),
            windowManager: MockPermissionsWindowManager(),
            subtitleViewModel: SubtitleViewModel(isClickThrough: false, isVisible: true),
            subtitleWindowManager: MockSubtitleWindowManager(),
            sessionRecorder: nil,
            hotKeyBackend: backend,
            autoRegisterGlobalShortcuts: true
        )

        let originalRecordCombo = ShortcutAction.toggleRecording.defaultCombination
        XCTAssertEqual(backend.registered[.toggleRecording], originalRecordCombo)

        // 3.1 应用内冲突（与 togglePauseResume 相同）
        let appConflictErr = model.updateShortcut(
            ShortcutAction.togglePauseResume.defaultCombination,
            for: .toggleRecording
        )
        XCTAssertEqual(appConflictErr, .conflictWithAppAction(.togglePauseResume))
        XCTAssertNotNil(model.shortcutManager.errorMessage(for: .toggleRecording))
        XCTAssertEqual(store.shortcut(for: .toggleRecording), originalRecordCombo)
        XCTAssertEqual(backend.registered[.toggleRecording], originalRecordCombo)

        // 3.2 系统快捷键占用（⌘Space）
        let systemConflictErr = model.updateShortcut(spotlightCombo, for: .toggleRecording)
        XCTAssertEqual(systemConflictErr, .occupiedBySystem)
        XCTAssertNotNil(model.shortcutManager.errorMessage(for: .toggleRecording))
        XCTAssertEqual(store.shortcut(for: .toggleRecording), originalRecordCombo)

        // 3.3 第三方应用独占热键注册失败（eventHotKeyExistsErr）
        let externalConflictErr = model.updateShortcut(externalOccupied, for: .toggleRecording)
        XCTAssertEqual(externalConflictErr, .registrationFailed(osStatus: Int32(eventHotKeyExistsErr)))
        XCTAssertNotNil(model.shortcutManager.errorMessage(for: .toggleRecording))
        // 失败时原有绑定保持不变且在底层恢复注册
        XCTAssertEqual(store.shortcut(for: .toggleRecording), originalRecordCombo)
        XCTAssertEqual(backend.registered[.toggleRecording], originalRecordCombo)

        // 3.4 非法组合键
        let invalidErr = model.updateShortcut(
            KeyCombination(keyCode: UInt32(kVK_ANSI_A), modifiers: []),
            for: .toggleRecording
        )
        XCTAssertEqual(invalidErr, .invalidCombination)

        // 3.5 更换为可用组合键后成功注册并清除错误提示
        let availableCombo = KeyCombination(keyCode: UInt32(kVK_ANSI_J), modifiers: [.control, .option, .command])
        let okErr = model.updateShortcut(availableCombo, for: .toggleRecording)
        XCTAssertNil(okErr)
        XCTAssertNil(model.shortcutManager.errorMessage(for: .toggleRecording))
        XCTAssertEqual(store.shortcut(for: .toggleRecording), availableCombo)
        XCTAssertEqual(backend.registered[.toggleRecording], availableCombo)
    }

    func testSuspendPreventsTriggerUntilResumed() {
        let backend = MockHotKeyBackend()
        let manager = GlobalShortcutManager(backend: backend)
        var triggered: [ShortcutAction] = []
        manager.onActionTriggered = { action in
            triggered.append(action)
        }

        manager.applyBindings(ShortcutAction.defaultBindings)
        XCTAssertEqual(backend.registered.count, ShortcutAction.allCases.count)

        manager.setSuspended(true)
        XCTAssertTrue(backend.registered.isEmpty)
        XCTAssertFalse(backend.simulateKeyPress(ShortcutAction.toggleRecording.defaultCombination))
        XCTAssertTrue(triggered.isEmpty)

        manager.setSuspended(false)
        XCTAssertEqual(backend.registered.count, ShortcutAction.allCases.count)
        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.toggleRecording.defaultCombination))
        XCTAssertEqual(triggered, [.toggleRecording])
    }

    // MARK: - 4. 动作分发到 AppModel（注入替身，不注册真实热键）

    func testShortcutDispatchesRecordingPauseAndSubtitleActionsToAppModel() async throws {
        let backend = MockHotKeyBackend()
        let capture = MockCaptureService()
        let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
        let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote))
        let checker = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        let subVM = SubtitleViewModel(isClickThrough: false, isVisible: true)

        let model = AppModel(
            sessionManagerFactory: {
                SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            settingsStore: SettingsStore(
                repository: nil,
                keychain: InMemoryKeychainStore(),
                userDefaults: makeIsolatedUserDefaults(),
                autoLoad: false,
                observeDeviceNotifications: false
            ),
            permissionChecker: checker,
            windowManager: MockPermissionsWindowManager(),
            subtitleViewModel: subVM,
            subtitleWindowManager: MockSubtitleWindowManager(),
            sessionRecorder: nil,
            hotKeyBackend: backend,
            autoRegisterGlobalShortcuts: true
        )

        // 1. 切换字幕窗显示 / 隐藏
        XCTAssertTrue(subVM.isVisible)
        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.toggleSubtitleVisibility.defaultCombination))
        try await waitForCondition { !subVM.isVisible }
        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.toggleSubtitleVisibility.defaultCombination))
        try await waitForCondition { subVM.isVisible }

        // 2. 切换字幕窗点击穿透
        XCTAssertFalse(subVM.isClickThrough)
        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.toggleSubtitleClickThrough.defaultCombination))
        try await waitForCondition { subVM.isClickThrough }
        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.toggleSubtitleClickThrough.defaultCombination))
        try await waitForCondition { !subVM.isClickThrough }

        // 3. 空闲时按「暂停 / 继续」安全忽略
        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.togglePauseResume.defaultCombination))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.sessionState, .idle)

        // 4. 按「开始 / 停止录制」开始录制
        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.toggleRecording.defaultCombination))
        try await waitForCondition { model.sessionState == .recording }

        // 5. 按「暂停 / 继续」暂停，再按一次继续
        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.togglePauseResume.defaultCombination))
        try await waitForCondition { model.sessionState == .paused }

        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.togglePauseResume.defaultCombination))
        try await waitForCondition { model.sessionState == .recording }

        // 6. 再按「开始 / 停止录制」停止录制
        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.toggleRecording.defaultCombination))
        try await waitForCondition { model.sessionState == .idle }
    }

    func testShortcutToggleRecordingChecksPermissionsLikeMenuBarButton() async throws {
        let backend = MockHotKeyBackend()
        let checker = MockPermissionChecker(screenRecording: .denied, microphone: .granted)
        let windowManager = MockPermissionsWindowManager()

        let model = AppModel(
            settingsStore: SettingsStore(
                repository: nil,
                keychain: InMemoryKeychainStore(),
                userDefaults: makeIsolatedUserDefaults(),
                autoLoad: false,
                observeDeviceNotifications: false
            ),
            permissionChecker: checker,
            windowManager: windowManager,
            subtitleViewModel: SubtitleViewModel(isClickThrough: false, isVisible: true),
            subtitleWindowManager: MockSubtitleWindowManager(),
            sessionRecorder: nil,
            hotKeyBackend: backend,
            autoRegisterGlobalShortcuts: true
        )

        XCTAssertTrue(backend.simulateKeyPress(ShortcutAction.toggleRecording.defaultCombination))
        try await waitForCondition {
            model.permissionAlertKind == .screenRecording && windowManager.showCallCount == 1
        }
        XCTAssertEqual(model.sessionState, .idle)
    }
}
