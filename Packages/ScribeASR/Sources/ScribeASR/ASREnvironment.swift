import Foundation
import ScribeCore

/// ASR 运行环境抽象协议，用于解耦系统版本、SpeechTranscriber 可用性与语言支持，支持单元测试注入 Mock。
///
/// 遵循 `Sendable` 约束，各方法可在任意线程被安全并发调用。
public protocol ASREnvironment: Sendable {
    /// 当前系统的 macOS 主版本号（例如 15、26 等）。
    var macOSMajorVersion: Int { get }

    /// Apple SpeechTranscriber 在当前硬件与系统状态下是否可用。
    var isAppleSpeechAvailable: Bool { get }

    /// Apple SpeechTranscriber 是否支持指定的语言区域（Locale）。
    /// - Parameter locale: 待检查的语言区域。
    /// - Returns: 若系统原生 SpeechTranscriber 支持该语言返回 true，否则返回 false。
    func isAppleSpeechLocaleSupported(_ locale: Locale) async -> Bool
}

/// 默认的 ASR 运行环境实现，依赖真实 macOS 运行时与 `AppleSpeechTranscriber` 的静态检查。
public struct DefaultASREnvironment: ASREnvironment {
    /// 全局单例。
    public static let shared = DefaultASREnvironment()

    /// 创建默认环境实例。
    public init() {}

    /// 系统 macOS 主版本号。
    public var macOSMajorVersion: Int {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    }

    /// Apple SpeechTranscriber 可用性检查（需 macOS 26+）。
    public var isAppleSpeechAvailable: Bool {
        if #available(macOS 26.0, *) {
            return AppleSpeechTranscriber.isAvailable
        } else {
            return false
        }
    }

    /// 检查指定语言区域是否受支持。
    public func isAppleSpeechLocaleSupported(_ locale: Locale) async -> Bool {
        if #available(macOS 26.0, *) {
            return await AppleSpeechTranscriber.isLocaleSupported(locale)
        } else {
            return false
        }
    }
}
