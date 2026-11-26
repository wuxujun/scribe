import Carbon.HIToolbox
import Foundation
import Observation
import os

/// 全局热键底层注册协议（用于将 Carbon HIToolbox 与业务逻辑解耦，便于单元测试注入替身）。
@MainActor
public protocol HotKeyRegistering: AnyObject {
    /// 设置热键触发回调。
    func setHandler(_ handler: @escaping @MainActor (ShortcutAction) -> Void)
    /// 查询该按键组合是否已被 macOS 系统符号快捷键占用。
    func isOccupiedBySystem(_ combination: KeyCombination) -> Bool
    /// 注册指定动作的全局热键；失败时抛出 `ShortcutRegistrationError`。
    func register(_ combination: KeyCombination, for action: ShortcutAction) throws
    /// 注销指定动作的全局热键。
    func unregister(action: ShortcutAction)
    /// 注销全部已注册的全局热键。
    func unregisterAll()
}

/// 基于 Carbon HIToolbox (`RegisterEventHotKey`) 的全局热键实现。
///
/// 选型说明：
/// - 无需「辅助功能（Accessibility）」或「输入监控」系统权限；
/// - 在 `LSUIElement` 后台菜单栏应用（无前台窗口）下稳定生效；
/// - 在 macOS 15 与 macOS 26 SDK (`HIToolbox/CarbonEvents.h`) 中均正式可用且未废弃；
/// - 结合 `CopySymbolicHotKeys` 与 `kEventHotKeyExclusive` 可识别系统快捷键及第三方独占热键冲突。
@MainActor
public final class CarbonHotKeyBackend: HotKeyRegistering {
    /// FourCharCode `'SCRB'` (`0x53435242`)。
    private static let hotKeySignature: OSType = 0x5343_5242

    private var eventHandlerRef: EventHandlerRef?
    private var registeredRefs: [ShortcutAction: EventHotKeyRef] = [:]
    private var handler: (@MainActor (ShortcutAction) -> Void)?
    private let logger = Logger(subsystem: "com.scribe.app", category: "CarbonHotKeyBackend")

    public init() {}

    deinit {
        for ref in registeredRefs.values {
            UnregisterEventHotKey(ref)
        }
        if let handlerRef = eventHandlerRef {
            RemoveEventHandler(handlerRef)
        }
    }

    public func setHandler(_ handler: @escaping @MainActor (ShortcutAction) -> Void) {
        self.handler = handler
        installEventHandlerIfNeeded()
    }

    public func isOccupiedBySystem(_ combination: KeyCombination) -> Bool {
        var unmanagedArray: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&unmanagedArray)
        guard status == noErr,
              let hotKeys = unmanagedArray?.takeRetainedValue() as? [[String: Any]] else {
            return false
        }

        let targetCode = Int(combination.keyCode)
        let targetMods = combination.modifiers

        for entry in hotKeys {
            guard let enabled = entry[kHISymbolicHotKeyEnabled as String] as? Bool, enabled else {
                continue
            }
            guard let code = entry[kHISymbolicHotKeyCode as String] as? Int, code == targetCode else {
                continue
            }
            guard let rawModifiers = entry[kHISymbolicHotKeyModifiers as String] as? UInt32 else {
                continue
            }
            let entryMods = KeyModifiers(carbonModifiers: rawModifiers)
            if entryMods == targetMods {
                return true
            }
        }

        return false
    }

    public func register(_ combination: KeyCombination, for action: ShortcutAction) throws {
        installEventHandlerIfNeeded()

        // 若该动作已有旧热键，先注销再重新注册
        unregister(action: action)

        var hotKeyRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: action.hotKeyID)
        let status = RegisterEventHotKey(
            combination.keyCode,
            combination.modifiers.carbonModifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            OptionBits(kEventHotKeyExclusive),
            &hotKeyRef
        )

        guard status == noErr, let ref = hotKeyRef else {
            logger.warning("Failed to register hotkey for \(action.rawValue, privacy: .public), OSStatus=\(status)")
            throw ShortcutRegistrationError.registrationFailed(osStatus: status)
        }

        registeredRefs[action] = ref
    }

    public func unregister(action: ShortcutAction) {
        if let ref = registeredRefs.removeValue(forKey: action) {
            UnregisterEventHotKey(ref)
        }
    }

    public func unregisterAll() {
        for ref in registeredRefs.values {
            UnregisterEventHotKey(ref)
        }
        registeredRefs.removeAll()
    }

    // MARK: - Carbon 事件分发

    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else {
                return OSStatus(eventNotHandledErr)
            }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == CarbonHotKeyBackend.hotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }

            let backend = Unmanaged<CarbonHotKeyBackend>.fromOpaque(userData).takeUnretainedValue()
            let triggeredID = hotKeyID.id
            Task { @MainActor [weak backend] in
                backend?.dispatchHotKey(id: triggeredID)
            }
            return noErr
        }

        var handlerRef: EventHandlerRef?
        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            callback,
            1,
            &eventType,
            userData,
            &handlerRef
        )
        if status == noErr {
            self.eventHandlerRef = handlerRef
        } else {
            logger.error("Failed to install Carbon hotkey event handler, OSStatus=\(status)")
        }
    }

    private func dispatchHotKey(id: UInt32) {
        guard let action = ShortcutAction.from(hotKeyID: id) else { return }
        handler?(action)
    }
}

/// 内存态热键替身（供单元测试与 SwiftUI Preview 使用，不向系统注册真实热键）。
@MainActor
public final class MockHotKeyBackend: HotKeyRegistering {
    /// 当前已注册的动作与组合键映射。
    public private(set) var registered: [ShortcutAction: KeyCombination] = [:]
    /// 模拟被 macOS 系统占用的组合键集合。
    public var systemOccupiedCombinations: Set<KeyCombination> = []
    /// 模拟被其他应用独占占用的组合键集合（注册时返回 `eventHotKeyExistsErr`）。
    public var externallyOccupiedCombinations: Set<KeyCombination> = []

    private var handler: (@MainActor (ShortcutAction) -> Void)?

    public init(
        systemOccupiedCombinations: Set<KeyCombination> = [],
        externallyOccupiedCombinations: Set<KeyCombination> = []
    ) {
        self.systemOccupiedCombinations = systemOccupiedCombinations
        self.externallyOccupiedCombinations = externallyOccupiedCombinations
    }

    public func setHandler(_ handler: @escaping @MainActor (ShortcutAction) -> Void) {
        self.handler = handler
    }

    public func isOccupiedBySystem(_ combination: KeyCombination) -> Bool {
        systemOccupiedCombinations.contains(combination)
    }

    public func register(_ combination: KeyCombination, for action: ShortcutAction) throws {
        if externallyOccupiedCombinations.contains(combination) {
            throw ShortcutRegistrationError.registrationFailed(osStatus: Int32(eventHotKeyExistsErr))
        }
        registered[action] = combination
    }

    public func unregister(action: ShortcutAction) {
        registered.removeValue(forKey: action)
    }

    public func unregisterAll() {
        registered.removeAll()
    }

    /// 模拟用户按下某个组合键；若已注册则触发对应动作。
    @discardableResult
    public func simulateKeyPress(_ combination: KeyCombination) -> Bool {
        guard let matched = registered.first(where: { $0.value == combination }) else {
            return false
        }
        handler?(matched.key)
        return true
    }

    /// 直接模拟某个已注册动作被触发。
    public func simulateTrigger(action: ShortcutAction) {
        guard registered[action] != nil else { return }
        handler?(action)
    }
}

/// 全局快捷键管理器（`@Observable`, `@MainActor`）。
///
/// 职责：
/// - 将 `SettingsStore` 中的快捷键配置同步注册到底层 `HotKeyRegistering`；
/// - 执行应用内冲突检测、系统快捷键占用检测与底层注册失败捕获，并将错误原位暴露给 UI；
/// - 在设置页录制快捷键期间支持临时挂起（`setSuspended(true)`），避免录制按键时误触发动作；
/// - 收到热键事件后，统一通过 `onActionTriggered` 派发给 `AppModel`。
@Observable
@MainActor
public final class GlobalShortcutManager {
    /// 每个动作当前的注册错误提示（`nil` 表示正常或未绑定）。
    public private(set) var errors: [ShortcutAction: String] = [:]

    /// 当前是否处于临时挂起状态（例如正在设置页录制新快捷键）。
    public private(set) var isSuspended: Bool = false

    /// 热键触发回调（由 `AppModel` 绑定，与菜单栏按钮走同一路径）。
    public var onActionTriggered: (@MainActor (ShortcutAction) -> Void)?

    private let backend: any HotKeyRegistering
    private var activeBindings: [ShortcutAction: KeyCombination] = [:]
    private let logger = Logger(subsystem: "com.scribe.app", category: "GlobalShortcutManager")

    public init(backend: (any HotKeyRegistering)? = nil) {
        self.backend = backend ?? CarbonHotKeyBackend()
        self.backend.setHandler { [weak self] action in
            guard let self, !self.isSuspended else { return }
            self.onActionTriggered?(action)
        }
    }

    /// 查询某动作当前的错误描述。
    public func errorMessage(for action: ShortcutAction) -> String? {
        errors[action]
    }

    /// 校验某个组合键能否分配给指定动作（不产生副作用）。
    /// - Parameters:
    ///   - combination: 待校验的按键组合。
    ///   - action: 目标动作。
    ///   - currentBindings: 当前全部动作的绑定映射。
    /// - Returns: 若冲突或不合法则返回错误；合法返回 `nil`。
    public func validate(
        _ combination: KeyCombination,
        for action: ShortcutAction,
        against currentBindings: [ShortcutAction: KeyCombination]
    ) -> ShortcutRegistrationError? {
        guard combination.isValidGlobalShortcut else {
            return .invalidCombination
        }

        if let conflictingAction = currentBindings.first(where: { $0.key != action && $0.value == combination })?.key {
            return .conflictWithAppAction(conflictingAction)
        }

        if backend.isOccupiedBySystem(combination) {
            return .occupiedBySystem
        }

        return nil
    }

    /// 尝试更新并注册单个动作的快捷键。
    /// - Returns: 注册成功返回 `nil`；失败返回具体错误并记录到 `errors[action]`，不静默失败。
    @discardableResult
    public func tryRegister(
        _ combination: KeyCombination,
        for action: ShortcutAction,
        against currentBindings: [ShortcutAction: KeyCombination]
    ) -> ShortcutRegistrationError? {
        if let validationError = validate(combination, for: action, against: currentBindings) {
            errors[action] = validationError.localizedDescription
            return validationError
        }

        if isSuspended {
            activeBindings[action] = combination
            errors.removeValue(forKey: action)
            return nil
        }

        let previousCombination = activeBindings[action]
        do {
            try backend.register(combination, for: action)
            activeBindings[action] = combination
            errors.removeValue(forKey: action)
            return nil
        } catch let regError as ShortcutRegistrationError {
            // 保留并恢复原有可用热键，避免失败后丢失旧绑定
            if let previousCombination {
                try? backend.register(previousCombination, for: action)
            }
            errors[action] = regError.localizedDescription
            logger.warning("Shortcut registration conflict for \(action.rawValue, privacy: .public)")
            return regError
        } catch {
            if let previousCombination {
                try? backend.register(previousCombination, for: action)
            }
            let wrapped = ShortcutRegistrationError.registrationFailed(osStatus: -1)
            errors[action] = wrapped.localizedDescription
            return wrapped
        }
    }

    /// 清除单个动作的快捷键并注销其热键。
    public func clear(action: ShortcutAction) {
        backend.unregister(action: action)
        activeBindings.removeValue(forKey: action)
        errors.removeValue(forKey: action)
    }

    /// 将整套绑定映射同步注册到底层后端（启动加载完成或恢复默认时调用）。
    public func applyBindings(_ bindings: [ShortcutAction: KeyCombination]) {
        backend.unregisterAll()
        activeBindings = bindings
        errors.removeAll()

        guard !isSuspended else { return }

        var seenCombinations: [KeyCombination: ShortcutAction] = [:]
        for action in ShortcutAction.allCases {
            guard let combination = bindings[action] else { continue }

            if !combination.isValidGlobalShortcut {
                errors[action] = ShortcutRegistrationError.invalidCombination.localizedDescription
                continue
            }

            if let existing = seenCombinations[combination] {
                errors[action] = ShortcutRegistrationError.conflictWithAppAction(existing).localizedDescription
                continue
            }

            if backend.isOccupiedBySystem(combination) {
                errors[action] = ShortcutRegistrationError.occupiedBySystem.localizedDescription
                continue
            }

            do {
                try backend.register(combination, for: action)
                seenCombinations[combination] = action
            } catch let regError as ShortcutRegistrationError {
                errors[action] = regError.localizedDescription
            } catch {
                errors[action] = ShortcutRegistrationError.registrationFailed(osStatus: -1).localizedDescription
            }
        }
    }

    /// 临时挂起或恢复全局热键（在设置页录制新快捷键时调用，避免误触发已有动作）。
    public func setSuspended(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        if suspended {
            backend.unregisterAll()
        } else {
            applyBindings(activeBindings)
        }
    }

    /// 注销全部热键（退出或销毁时调用）。
    public func unregisterAll() {
        backend.unregisterAll()
        activeBindings.removeAll()
        errors.removeAll()
    }
}
