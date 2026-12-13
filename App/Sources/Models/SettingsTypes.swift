import AppKit
import Foundation
import ScribeAI
import ScribeASR
import ScribeCore
import SwiftUI

/// 转写引擎偏好设置。
public enum EnginePreference: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 自动按系统版本与 ASRFactory 策略选择。
    case auto
    /// 强制使用本地 Whisper 引擎。
    case whisper
    /// 使用 Apple SpeechAnalyzer（仅 macOS 26+ 可选）。
    case appleSpeech

    public var id: String { rawValue }

    /// 界面展示名称。
    public var displayName: String {
        switch self {
        case .auto:
            return NSLocalizedString("自动（推荐）", comment: "")
        case .whisper:
            return "Whisper"
        case .appleSpeech:
            return "Apple Speech"
        }
    }
}

/// AI 文本清理模式偏好。
public enum AICleaningPreference: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 关闭文本清理。
    case off
    /// 本地规则清理（无需联网）。
    case ruleBased
    /// 使用已配置的 LLM 进行清理。
    case llm

    public var id: String { rawValue }

    /// 界面展示名称。
    public var displayName: String {
        switch self {
        case .off:
            return NSLocalizedString("关闭", comment: "")
        case .ruleBased:
            return NSLocalizedString("本地规则", comment: "")
        case .llm:
            return NSLocalizedString("LLM", comment: "")
        }
    }

    /// 转换为 `ScribeAI.CleaningConfiguration`。
    public func toCleaningConfiguration() -> CleaningConfiguration {
        switch self {
        case .off:
            return CleaningConfiguration(isEnabled: false, mode: .ruleBased)
        case .ruleBased:
            return CleaningConfiguration(isEnabled: true, mode: .ruleBased)
        case .llm:
            return CleaningConfiguration(isEnabled: true, mode: .llm)
        }
    }
}

/// 支持的转写语言项（结构上允许未来扩展更多语言）。
public struct SupportedLanguage: Identifiable, Sendable, Equatable, Hashable {
    /// BCP-47 Locale 标识（例如 `zh-CN`）。
    public let id: String
    /// 展示名称。
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    /// 当前支持的语言列表（首期仅提供 `zh-CN`）。
    public static var allSupported: [SupportedLanguage] {
        allSupported(in: .main)
    }

    /// 使用指定 Bundle 解析支持的语言列表（便于测试指定语言资源）。
    public static func allSupported(in bundle: Bundle) -> [SupportedLanguage] {
        [
            SupportedLanguage(
                id: "zh-CN",
                displayName: NSLocalizedString("简体中文 (zh-CN)", bundle: bundle, comment: "")
            )
        ]
    }
}

/// 应用界面语言偏好（重启 Scribe 后生效）。
public enum AppLanguage: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 跟随系统语言。
    case system
    /// 简体中文。
    case zhHans = "zh-Hans"
    /// 英文。
    case en

    public var id: String { rawValue }

    /// 界面展示名称。
    public var displayName: String {
        switch self {
        case .system:
            return NSLocalizedString("跟随系统", comment: "")
        case .zhHans:
            return NSLocalizedString("简体中文", comment: "")
        case .en:
            return "English"
        }
    }
}

/// 可持久化编码的 sRGB 颜色值（用于字幕配色）。
public struct CodableColor: Codable, Sendable, Equatable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(max(red, 0.0), 1.0)
        self.green = min(max(green, 0.0), 1.0)
        self.blue = min(max(blue, 0.0), 1.0)
        self.alpha = min(max(alpha, 0.0), 1.0)
    }

    /// 从 SwiftUI `Color` 构造（通过 `NSColor` 转换至 sRGB 色彩空间）。
    public init(color: Color) {
        let nsColor = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.white
        self.init(
            red: Double(nsColor.redComponent),
            green: Double(nsColor.greenComponent),
            blue: Double(nsColor.blueComponent),
            alpha: Double(nsColor.alphaComponent)
        )
    }

    /// 转换为 SwiftUI `Color`。
    public var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    /// 默认我方颜色（青色）。
    public static let defaultMe = CodableColor(color: .cyan)
    /// 默认对方颜色（白色）。
    public static let defaultRemote = CodableColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
}

/// 字幕样式即时快照（修改后立即应用到悬浮字幕窗）。
public struct SubtitleStyleSnapshot: Sendable, Equatable {
    public var meColor: CodableColor
    public var remoteColor: CodableColor
    public var fontSize: Double
    public var opacity: Double
    public var maxSegments: Int

    public init(
        meColor: CodableColor,
        remoteColor: CodableColor,
        fontSize: Double,
        opacity: Double,
        maxSegments: Int
    ) {
        self.meColor = meColor
        self.remoteColor = remoteColor
        self.fontSize = fontSize
        self.opacity = opacity
        self.maxSegments = maxSegments
    }
}

/// 音频采集范围偏好（下一次录制生效）。
public enum CaptureScopeMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 采集全部系统声音（默认）。
    case allSystemAudio
    /// 仅采集指定应用的系统声音。
    case selectedApps

    public var id: String { rawValue }

    /// 界面展示名称。
    public var displayName: String {
        switch self {
        case .allSystemAudio:
            return NSLocalizedString("全部系统声音", comment: "")
        case .selectedApps:
            return NSLocalizedString("只采集指定应用", comment: "")
        }
    }
}

/// 录制会话配置快照（每次点击「开始录制」时从 `SettingsStore` 读取，确保下一次录制生效）。
public struct SessionConfigurationSnapshot: Sendable, Equatable {
    /// 转写引擎偏好。
    public var enginePreference: EnginePreference
    /// Whisper 模型名（`nil` 表示使用默认模型 `WhisperEngine.defaultModelName`）。
    public var whisperModelName: String?
    /// 是否启用 Whisper 中间推理（volatile 草稿）。
    public var enableInterimResults: Bool
    /// 是否启用简繁统一（转为简体）。
    public var enableScriptNormalization: Bool
    /// 识别语言区域标识（默认 `zh-CN`）。
    public var localeIdentifier: String
    /// 选定的麦克风设备 `uniqueID`（`nil` 表示系统默认麦克风）。
    public var microphoneDeviceID: String?
    /// 系统声音采集过滤条件（全部系统声音或指定应用）。
    public var captureFilter: CaptureFilter
    /// 是否启用串音去重。
    public var crosstalkEnabled: Bool
    /// 串音去重相似度阈值（0.5 ... 0.95）。
    public var crosstalkSimilarityThreshold: Double
    /// 是否启用扬声器外放防回声（VPIO，仅在未戴耳机时生效）。
    public var speakerEchoSuppression: Bool
    /// 是否保存录音文件（.m4a，默认 false）。
    public var saveAudioRecording: Bool
    /// 带权重的热词列表（按 weight 降序、同权重按字母序稳定排列，B-5）。
    public var hotwords: [WeightedHotword]

    public init(
        enginePreference: EnginePreference = .auto,
        whisperModelName: String? = nil,
        enableInterimResults: Bool = false,
        enableScriptNormalization: Bool = true,
        localeIdentifier: String = "zh-CN",
        microphoneDeviceID: String? = nil,
        captureFilter: CaptureFilter = .allSystemAudio,
        crosstalkEnabled: Bool = true,
        crosstalkSimilarityThreshold: Double = 0.8,
        speakerEchoSuppression: Bool = false,
        saveAudioRecording: Bool = false,
        hotwords: [WeightedHotword] = []
    ) {
        self.enginePreference = enginePreference
        self.whisperModelName = whisperModelName
        self.enableInterimResults = enableInterimResults
        self.enableScriptNormalization = enableScriptNormalization
        self.localeIdentifier = localeIdentifier
        self.microphoneDeviceID = microphoneDeviceID
        self.captureFilter = captureFilter
        self.crosstalkEnabled = crosstalkEnabled
        self.crosstalkSimilarityThreshold = crosstalkSimilarityThreshold
        self.speakerEchoSuppression = speakerEchoSuppression
        self.saveAudioRecording = saveAudioRecording
        self.hotwords = HotwordStore.sortWeightedHotwords(hotwords)
    }
}

/// AI 测试连接状态（在设置页原位展示）。
public enum AIConnectionTestState: Sendable, Equatable {
    case idle
    case testing
    case success(String)
    case failure(String)
}

/// 持久化到 `ScribeStorage.settings` 表的设置键。
///
/// 迁移策略：
/// - 所有键采用 `分类.名称` 命名空间，值以 Codable JSON 字符串存储；
/// - 新增键对旧库完全向后兼容（读取不到时自动回退默认值，无需修改数据库 schema）；
/// - API Key 绝不加入本枚举，仅存于系统 Keychain。
public enum SettingKey: String, CaseIterable, Sendable {
    // 转写
    case enginePreference = "asr.enginePreference"
    case whisperModelName = "asr.whisperModelName"
    case enableInterimResults = "asr.enableInterimResults"
    case enableScriptNormalization = "asr.enableScriptNormalization"
    case localeIdentifier = "asr.localeIdentifier"

    // 音频
    case microphoneDeviceID = "audio.microphoneDeviceID"
    case microphoneDeviceName = "audio.microphoneDeviceName"
    case captureScopeMode = "audio.captureScopeMode"
    case captureTargetBundleIDs = "audio.captureTargetBundleIDs"
    case isWearingHeadphones = "audio.isWearingHeadphones"
    case crosstalkEnabled = "audio.crosstalkEnabled"
    case crosstalkSimilarityThreshold = "audio.crosstalkSimilarityThreshold"
    case speakerEchoSuppression = "audio.speakerEchoSuppression"

    // 字幕
    case subtitleMeColor = "subtitle.meColor"
    case subtitleRemoteColor = "subtitle.remoteColor"
    case subtitleFontSize = "subtitle.fontSize"
    case subtitleOpacity = "subtitle.opacity"
    case subtitleMaxSegments = "subtitle.maxSegments"

    // AI（不含 API Key）
    case aiEnabled = "ai.enabled"
    case aiBaseURL = "ai.baseURL"
    case aiModel = "ai.model"
    case aiCleaningMode = "ai.cleaningMode"

    // 存储
    case retentionDays = "storage.retentionDays"
    case saveAudioRecording = "storage.saveAudioRecording"

    // 快捷键
    case globalShortcuts = "shortcuts.bindings"

    // 通用 / 更新
    // 通用
    case appLanguage = "general.appLanguage"
    case automaticallyChecksForUpdates = "general.automaticallyChecksForUpdates"
}
