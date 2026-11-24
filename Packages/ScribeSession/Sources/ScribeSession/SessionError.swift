import Foundation
import ScribeCore

/// `ScribeSession` 会话相关的错误类型。
public enum SessionError: Error, Sendable, Equatable, CustomStringConvertible {
    /// 非法的状态转换。
    case invalidStateTransition(from: SessionState, to: SessionState)
    /// 会话已被终结。
    case sessionTerminated
    /// 底层错误。
    case underlying(String)

    public var description: String {
        switch self {
        case let .invalidStateTransition(from, to):
            return "Invalid session state transition from '\(from)' to '\(to)'"
        case .sessionTerminated:
            return "Session has already terminated"
        case let .underlying(msg):
            return "Session error: \(msg)"
        }
    }

    /// 转换为统一的 `ScribeError`。
    public var asScribeError: ScribeError {
        .underlying(description)
    }
}
