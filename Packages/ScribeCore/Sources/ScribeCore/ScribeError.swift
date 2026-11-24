/// Scribe 各模块统一使用的错误类型。
///
/// 关联值只使用 `Sendable` 且 `Equatable` 的类型；底层错误以描述字符串保存，
/// 原始 `Error` 不跨模块传递（避免非 Sendable 类型穿越并发边界）。
/// 描述字符串中不得包含转写文本以外的用户敏感信息（见 AGENTS.md 第 1 节第 10 条）。
///
/// 线程约束：值类型，`Sendable`。
public enum ScribeError: Error, Sendable, Equatable {
    /// 缺少某项系统权限。
    case permissionDenied(PermissionKind)
    /// 音频设备不可用；关联值为设备描述（如设备名或 UID）。
    case deviceUnavailable(String)
    /// 指定的引擎在当前系统或配置下不可用。
    case engineUnavailable(ASREngineKind)
    /// 引擎不支持该语言；关联值为 `Locale.identifier`。
    case unsupportedLocale(String)
    /// 其他底层错误；关联值为错误描述。
    case underlying(String)
}
