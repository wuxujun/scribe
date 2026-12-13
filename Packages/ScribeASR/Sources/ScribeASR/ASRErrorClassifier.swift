import Foundation
import ScribeCore

/// ASR 错误分类与包装工具。
///
/// 在将底层错误包装为 `ScribeError.underlying` 之前统一识别取消类错误，
/// 避免正常的停止、暂停或任务组级联取消被当作异常错误上报给会话层和用户界面。
public enum ASRErrorClassifier {
    /// 判断给定错误是否属于正常取消信号。
    ///
    /// 识别范围包括：
    /// - `Swift.CancellationError`
    /// - `URLError.cancelled`（`NSURLErrorDomain` / `NSURLErrorCancelled`）
    /// - `CocoaError.userCancelled`（`NSCocoaErrorDomain` / `NSUserCancelledError`）
    /// - `NSError` 且 domain 为 `"Swift.CancellationError"`
    /// - `NSPOSIXErrorDomain` 且 code 为 `ECANCELED`
    /// - `NSUnderlyingErrorKey` 嵌套的上述取消错误（最多追踪 4 层）
    public static func isCancellation(_ error: Error) -> Bool {
        isCancellation(error, depth: 0)
    }

    private static func isCancellation(_ error: Error, depth: Int) -> Bool {
        if error is ScribeError {
            return false
        }
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        if let cocoaError = error as? CocoaError, cocoaError.code == .userCancelled {
            return true
        }

        let nsError = error as NSError
        if nsError.domain == "Swift.CancellationError" {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
            return true
        }
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ECANCELED) {
            return true
        }

        if depth < 4, let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isCancellation(underlying, depth: depth + 1)
        }
        return false
    }

    /// 将非取消错误包装为 `ScribeError`。
    ///
    /// 调用方应在调用前先通过 `isCancellation(_:)` 过滤取消错误；
    /// 若已是 `ScribeError` 则原样返回，否则包装为 `.underlying("类型: 描述")`。
    public static func wrapAsScribeError(_ error: Error) -> ScribeError {
        if let scribeErr = error as? ScribeError {
            return scribeErr
        }
        let errorType = String(describing: type(of: error))
        let desc = safeErrorDescription(error)
        return .underlying("\(errorType): \(desc)")
    }

    /// 生成不含转写敏感信息的安全错误描述。
    public static func safeErrorDescription(_ error: Error) -> String {
        if let scribeErr = error as? ScribeError {
            return String(describing: scribeErr)
        }
        let nsErr = error as NSError
        if !nsErr.domain.isEmpty {
            return "[\(nsErr.domain) code=\(nsErr.code)] \(nsErr.localizedDescription)"
        }
        return error.localizedDescription
    }
}
