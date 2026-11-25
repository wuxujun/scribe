import Foundation
import ScribeCore

/// ASRFactory 决策结果，记录最终选用的引擎、是否发生降级回退及详细原因。
///
/// 线程约束：值类型，`Sendable`, `Equatable`, `CustomStringConvertible`。
public struct ASRFactoryDecision: Sendable, Equatable, CustomStringConvertible {
    /// 调用方初始请求或意图的引擎类型（若走系统默认引擎则为 nil）。
    public let requestedEngine: ASREngineKind?

    /// 最终决议并实例化的引擎类型。
    public let selectedEngine: ASREngineKind

    /// 是否发生了降级或回退。
    public let isFallback: Bool

    /// 决策详细原因。
    public let reason: Reason

    /// 决策原因枚举。
    public enum Reason: Sendable, Equatable, CustomStringConvertible {
        /// 显式指定且满足前置条件，直接采用。
        case explicitSelection
        /// 根据系统默认规则选用（macOS 15 为 Whisper，macOS 26 暂定 AppleSpeech）。
        case defaultSelection
        /// 因当前系统版本低于 macOS 26（AppleSpeech 所需最低版本），回退至 Whisper。
        case fallbackDueToOSVersion(currentMajor: Int, requiredMajor: Int)
        /// 因系统 SpeechTranscriber.isAvailable 为 false，回退至 Whisper。
        case fallbackDueToAppleSpeechUnavailable
        /// 因系统 SpeechTranscriber 不支持指定语言（Locale），回退至 Whisper。
        case fallbackDueToUnsupportedLocale(String)
        /// 因 Cloud 引擎目前暂不可用，回退至 Whisper。
        case fallbackDueToCloudUnavailable

        public var description: String {
            switch self {
            case .explicitSelection:
                return "显式指定并成功采用"
            case .defaultSelection:
                return "采用系统版本默认引擎"
            case let .fallbackDueToOSVersion(current, required):
                return "系统版本 macOS \(current) 低于所需版本 macOS \(required)，回退至 Whisper"
            case .fallbackDueToAppleSpeechUnavailable:
                return "系统 SpeechTranscriber 当前不可用，回退至 Whisper"
            case let .fallbackDueToUnsupportedLocale(loc):
                return "SpeechTranscriber 不支持语言区域 '\(loc)'，回退至 Whisper"
            case .fallbackDueToCloudUnavailable:
                return "云端 ASR 引擎暂不可用，回退至 Whisper"
            }
        }
    }

    /// 创建决策记录。
    public init(
        requestedEngine: ASREngineKind?,
        selectedEngine: ASREngineKind,
        isFallback: Bool,
        reason: Reason
    ) {
        self.requestedEngine = requestedEngine
        self.selectedEngine = selectedEngine
        self.isFallback = isFallback
        self.reason = reason
    }

    public var description: String {
        if isFallback {
            let requestedDesc = requestedEngine?.rawValue ?? "none"
            return "ASRFactory 决策: 选用 [\(selectedEngine.rawValue)] (回退自 [\(requestedDesc)]: \(reason))"
        } else {
            return "ASRFactory 决策: 选用 [\(selectedEngine.rawValue)] (\(reason))"
        }
    }
}
