import AppKit
import Carbon.HIToolbox
import Foundation

/// 全局快捷键支持的动作列表（F-6）。
public enum ShortcutAction: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    /// 开始 / 停止录制。
    case toggleRecording
    /// 暂停 / 继续录制。
    case togglePauseResume
    /// 显示 / 隐藏悬浮字幕窗。
    case toggleSubtitleVisibility
    /// 切换悬浮字幕窗点击穿透。
    case toggleSubtitleClickThrough

    public var id: String { rawValue }

    /// Carbon EventHotKeyID 对应的稳定整型标识。
    public var hotKeyID: UInt32 {
        switch self {
        case .toggleRecording:
            return 1
        case .togglePauseResume:
            return 2
        case .toggleSubtitleVisibility:
            return 3
        case .toggleSubtitleClickThrough:
            return 4
        }
    }

    /// 根据 Carbon EventHotKeyID 还原动作。
    public static func from(hotKeyID: UInt32) -> ShortcutAction? {
        allCases.first { $0.hotKeyID == hotKeyID }
    }

    /// 设置页展示标题。
    public var displayName: String {
        switch self {
        case .toggleRecording:
            return NSLocalizedString("开始 / 停止录制", comment: "")
        case .togglePauseResume:
            return NSLocalizedString("暂停 / 继续录制", comment: "")
        case .toggleSubtitleVisibility:
            return NSLocalizedString("显示 / 隐藏字幕窗", comment: "")
        case .toggleSubtitleClickThrough:
            return NSLocalizedString("切换字幕窗点击穿透", comment: "")
        }
    }

    /// 设置页辅助说明。
    public var subtitle: String {
        switch self {
        case .toggleRecording:
            return NSLocalizedString("空闲时开始录制，录制或暂停时停止录制", comment: "")
        case .togglePauseResume:
            return NSLocalizedString("仅在录制中或已暂停时生效", comment: "")
        case .toggleSubtitleVisibility:
            return NSLocalizedString("随时呼出或隐藏置顶悬浮字幕窗", comment: "")
        case .toggleSubtitleClickThrough:
            return NSLocalizedString("开启后鼠标将穿透字幕窗操作底层应用", comment: "")
        }
    }

    /// 默认组合键（统一采用 ⌃⌥⌘ 修饰键组合，避免与 macOS 系统快捷键及常见应用快捷键冲突）。
    public var defaultCombination: KeyCombination {
        switch self {
        case .toggleRecording:
            // ⌃⌥⌘R (Record)
            return KeyCombination(keyCode: UInt32(kVK_ANSI_R), modifiers: [.control, .option, .command])
        case .togglePauseResume:
            // ⌃⌥⌘P (Pause)
            return KeyCombination(keyCode: UInt32(kVK_ANSI_P), modifiers: [.control, .option, .command])
        case .toggleSubtitleVisibility:
            // ⌃⌥⌘S (Subtitle)
            return KeyCombination(keyCode: UInt32(kVK_ANSI_S), modifiers: [.control, .option, .command])
        case .toggleSubtitleClickThrough:
            // ⌃⌥⌘T (Through)
            return KeyCombination(keyCode: UInt32(kVK_ANSI_T), modifiers: [.control, .option, .command])
        }
    }

    /// 全部动作的默认映射表。
    public static var defaultBindings: [ShortcutAction: KeyCombination] {
        var result: [ShortcutAction: KeyCombination] = [:]
        for action in allCases {
            result[action] = action.defaultCombination
        }
        return result
    }
}

/// 快捷键修饰键集合（独立于 AppKit / Carbon 位掩码，便于持久化与跨层测试）。
public struct KeyModifiers: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue & 0b1111
    }

    public static let control = KeyModifiers(rawValue: 1 << 0)
    public static let option = KeyModifiers(rawValue: 1 << 1)
    public static let shift = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)

    /// 从 `NSEvent.ModifierFlags` 构造。
    public init(eventFlags: NSEvent.ModifierFlags) {
        var mods: KeyModifiers = []
        if eventFlags.contains(.control) { mods.insert(.control) }
        if eventFlags.contains(.option) { mods.insert(.option) }
        if eventFlags.contains(.shift) { mods.insert(.shift) }
        if eventFlags.contains(.command) { mods.insert(.command) }
        self = mods
    }

    /// 从 Carbon 修饰键掩码（`cmdKey` / `optionKey` / `shiftKey` / `controlKey`）构造。
    public init(carbonModifiers: UInt32) {
        var mods: KeyModifiers = []
        if (carbonModifiers & UInt32(controlKey)) != 0 { mods.insert(.control) }
        if (carbonModifiers & UInt32(optionKey)) != 0 { mods.insert(.option) }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { mods.insert(.shift) }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { mods.insert(.command) }
        self = mods
    }

    /// 转换为 Carbon `RegisterEventHotKey` 所需的修饰键掩码。
    public var carbonModifiers: UInt32 {
        var mask: UInt32 = 0
        if contains(.control) { mask |= UInt32(controlKey) }
        if contains(.option) { mask |= UInt32(optionKey) }
        if contains(.shift) { mask |= UInt32(shiftKey) }
        if contains(.command) { mask |= UInt32(cmdKey) }
        return mask
    }

    /// 是否包含主要全局修饰键（Control / Option / Command 至少其一）。
    public var hasPrimaryModifier: Bool {
        contains(.command) || contains(.option) || contains(.control)
    }

    /// 按 macOS 标准顺序（⌃⌥⇧⌘）格式化符号字符串。
    public var displaySymbols: String {
        var symbols = ""
        if contains(.control) { symbols += "⌃" }
        if contains(.option) { symbols += "⌥" }
        if contains(.shift) { symbols += "⇧" }
        if contains(.command) { symbols += "⌘" }
        return symbols
    }
}

/// 单个全局快捷键组合（虚拟键码 + 修饰键）。
public struct KeyCombination: Codable, Sendable, Hashable, Equatable {
    /// macOS 虚拟键码（对应 `Carbon.HIToolbox` 中的 `kVK_*`）。
    public var keyCode: UInt32
    /// 修饰键集合。
    public var modifiers: KeyModifiers

    public init(keyCode: UInt32, modifiers: KeyModifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// 从 `NSEvent`（`.keyDown`）解析按键组合；若为纯修饰键则返回 `nil`。
    public init?(event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let code = UInt32(event.keyCode)
        if Self.modifierOnlyKeyCodes.contains(code) {
            return nil
        }
        let mods = KeyModifiers(eventFlags: event.modifierFlags)
        self.init(keyCode: code, modifiers: mods)
    }

    /// 是否为合法的全局快捷键组合。
    ///
    /// 规则：
    /// - 功能键（F1–F20）允许单独或配合修饰键使用；
    /// - 普通字符/方向键必须至少包含 ⌘ / ⌥ / ⌃ 之一，避免误拦截正常输入。
    public var isValidGlobalShortcut: Bool {
        if Self.modifierOnlyKeyCodes.contains(keyCode) {
            return false
        }
        if Self.functionKeyCodes.contains(keyCode) {
            return true
        }
        return modifiers.hasPrimaryModifier
    }

    /// 面向用户的可读展示字符串（如 `⌃⌥⌘R`、`⌘⇧F1`）。
    public var displayString: String {
        modifiers.displaySymbols + KeyCodeDisplay.label(for: keyCode)
    }

    /// 仅修饰键本身的虚拟键码集合（不作为主键触发）。
    public static let modifierOnlyKeyCodes: Set<UInt32> = [
        UInt32(kVK_Command),
        UInt32(kVK_RightCommand),
        UInt32(kVK_Shift),
        UInt32(kVK_RightShift),
        UInt32(kVK_CapsLock),
        UInt32(kVK_Option),
        UInt32(kVK_RightOption),
        UInt32(kVK_Control),
        UInt32(kVK_RightControl),
        UInt32(kVK_Function)
    ]

    /// 功能键虚拟键码集合（F1–F20）。
    public static let functionKeyCodes: Set<UInt32> = [
        UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
        UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
        UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12),
        UInt32(kVK_F13), UInt32(kVK_F14), UInt32(kVK_F15), UInt32(kVK_F16),
        UInt32(kVK_F17), UInt32(kVK_F18), UInt32(kVK_F19), UInt32(kVK_F20)
    ]
}

/// 持久化到 `SettingsStore` 的单个快捷键槽位（区分「未配置过」与「用户主动清除」）。
public struct StoredShortcutSlot: Codable, Sendable, Equatable {
    /// `nil` 表示用户主动清除了该动作的快捷键。
    public var combination: KeyCombination?

    public init(combination: KeyCombination?) {
        self.combination = combination
    }
}

/// 快捷键注册与校验错误。
public enum ShortcutRegistrationError: Error, Sendable, Equatable, LocalizedError {
    /// 组合键不符合全局快捷键规范（例如缺少 ⌘/⌥/⌃ 修饰键）。
    case invalidCombination
    /// 与应用内另一个动作的快捷键重复。
    case conflictWithAppAction(ShortcutAction)
    /// 与 macOS 系统快捷键冲突。
    case occupiedBySystem
    /// 系统注册失败（通常已被其他应用独占占用）。
    case registrationFailed(osStatus: Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidCombination:
            return NSLocalizedString("请至少包含 ⌘、⌥ 或 ⌃ 修饰键（或使用功能键 F1–F20）", comment: "")
        case let .conflictWithAppAction(other):
            return String(
                format: NSLocalizedString("与「%@」的快捷键冲突", comment: ""),
                other.displayName
            )
        case .occupiedBySystem:
            return NSLocalizedString("该快捷键已被 macOS 系统占用，请更换其他组合", comment: "")
        case let .registrationFailed(status):
            if status == Int32(eventHotKeyExistsErr) {
                return NSLocalizedString("该快捷键已被其他应用占用，请更换其他组合", comment: "")
            }
            return String(
                format: NSLocalizedString("快捷键注册失败（错误码 %d），请更换其他组合", comment: ""),
                status
            )
        }
    }
}

/// 虚拟键码到可视化符号/名称的映射表。
public enum KeyCodeDisplay {
    private static let keyNames: [UInt32: String] = [
        // 字母键
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C",
        UInt32(kVK_ANSI_D): "D", UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F",
        UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H", UInt32(kVK_ANSI_I): "I",
        UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O",
        UInt32(kVK_ANSI_P): "P", UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R",
        UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T", UInt32(kVK_ANSI_U): "U",
        UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
        // 数字键
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2",
        UInt32(kVK_ANSI_3): "3", UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5",
        UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7", UInt32(kVK_ANSI_8): "8",
        UInt32(kVK_ANSI_9): "9",
        // 标点键
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Backslash): "\\", UInt32(kVK_ANSI_Semicolon): ";",
        UInt32(kVK_ANSI_Quote): "'", UInt32(kVK_ANSI_Comma): ",",
        UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Grave): "`",
        // 控制与导航键
        UInt32(kVK_Space): "Space",
        UInt32(kVK_Return): "↩",
        UInt32(kVK_Tab): "⇥",
        UInt32(kVK_Delete): "⌫",
        UInt32(kVK_ForwardDelete): "⌦",
        UInt32(kVK_Escape): "⎋",
        UInt32(kVK_LeftArrow): "←",
        UInt32(kVK_RightArrow): "→",
        UInt32(kVK_UpArrow): "↑",
        UInt32(kVK_DownArrow): "↓",
        UInt32(kVK_Home): "↖",
        UInt32(kVK_End): "↘",
        UInt32(kVK_PageUp): "⇞",
        UInt32(kVK_PageDown): "⇟",
        // 功能键
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12",
        UInt32(kVK_F13): "F13", UInt32(kVK_F14): "F14", UInt32(kVK_F15): "F15", UInt32(kVK_F16): "F16",
        UInt32(kVK_F17): "F17", UInt32(kVK_F18): "F18", UInt32(kVK_F19): "F19", UInt32(kVK_F20): "F20",
        // 小键盘
        UInt32(kVK_ANSI_Keypad0): "Num0", UInt32(kVK_ANSI_Keypad1): "Num1",
        UInt32(kVK_ANSI_Keypad2): "Num2", UInt32(kVK_ANSI_Keypad3): "Num3",
        UInt32(kVK_ANSI_Keypad4): "Num4", UInt32(kVK_ANSI_Keypad5): "Num5",
        UInt32(kVK_ANSI_Keypad6): "Num6", UInt32(kVK_ANSI_Keypad7): "Num7",
        UInt32(kVK_ANSI_Keypad8): "Num8", UInt32(kVK_ANSI_Keypad9): "Num9",
        UInt32(kVK_ANSI_KeypadEnter): "⌤", UInt32(kVK_ANSI_KeypadClear): "⌧"
    ]

    /// 返回虚拟键码对应的展示标签。
    public static func label(for keyCode: UInt32) -> String {
        keyNames[keyCode] ?? "Key(\(keyCode))"
    }
}
