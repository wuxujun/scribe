import Foundation
import ScribeAI
import ScribeASR
import ScribeCapture
import ScribeCore
import ScribeSession
import ScribeStorage

// MARK: - ASRFactoryDecision 本地化

public extension ASRFactoryDecision.Reason {
    /// 用于 UI 展示的本地化决策原因。
    ///
    /// - Note: `description` 保留给日志与自检输出，不应用于面向用户的界面文本。
    var localizedDescription: String {
        localizedDescription(in: .main)
    }

    /// 使用指定 Bundle 解析本地化决策原因（便于测试指定语言资源）。
    func localizedDescription(in bundle: Bundle) -> String {
        switch self {
        case .explicitSelection:
            return NSLocalizedString("显式指定并成功采用", bundle: bundle, comment: "")
        case .defaultSelection:
            return NSLocalizedString("采用系统版本默认引擎", bundle: bundle, comment: "")
        case let .fallbackDueToOSVersion(currentMajor, requiredMajor):
            return String(
                format: NSLocalizedString(
                    "系统版本 macOS %d 低于所需版本 macOS %d，回退至 Whisper",
                    bundle: bundle,
                    comment: ""
                ),
                currentMajor,
                requiredMajor
            )
        case .fallbackDueToAppleSpeechUnavailable:
            return NSLocalizedString("系统 SpeechTranscriber 当前不可用，回退至 Whisper", bundle: bundle, comment: "")
        case let .fallbackDueToUnsupportedLocale(locale):
            return String(
                format: NSLocalizedString(
                    "SpeechTranscriber 不支持语言区域 '%@'，回退至 Whisper",
                    bundle: bundle,
                    comment: ""
                ),
                locale
            )
        case .fallbackDueToCloudUnavailable:
            return NSLocalizedString("云端 ASR 引擎暂不可用，回退至 Whisper", bundle: bundle, comment: "")
        }
    }
}

public extension ASRFactoryDecision {
    /// 用于 UI 展示的本地化热词生效提示；热词生效或未配置热词时返回 `nil`。
    func localizedHotwordsEffectNote(in bundle: Bundle = .main) -> String? {
        guard configuredHotwordsCount > 0, !isHotwordsEffective else { return nil }
        let engineName: String
        switch selectedEngine {
        case .appleSpeech:
            engineName = "Apple Speech"
        case .whisper:
            engineName = "Whisper"
        case .cloud:
            engineName = "Cloud"
        }
        return String(
            format: NSLocalizedString(
                "已配置 %d 个热词，但 %@ 引擎不支持自定义词汇接口，热词对该引擎无效",
                bundle: bundle,
                comment: ""
            ),
            configuredHotwordsCount,
            engineName
        )
    }
}

// MARK: - ScribeAI 后处理进度本地化

/// `HistoryViewModel` 发起的 AI 后处理操作类型，用于结合 `PostProcessingProgress.Stage` 生成本地化进度文案。
public enum AIPostProcessingOperation: Sendable {
    case summarize
    case extractActionItems
    case translate
}

/// 将 `ScribeAI` 的进度事件映射为 App 本地化文案（不直接展示包内 `event.message`）。
public enum AIProgressLocalizer {
    public static func message(
        for event: PostProcessingProgress,
        operation: AIPostProcessingOperation,
        in bundle: Bundle = .main
    ) -> String {
        switch operation {
        case .summarize:
            switch event.stage {
            case .chunkSummarizing:
                if event.totalSteps <= 1 {
                    return NSLocalizedString("正在生成会议摘要", bundle: bundle, comment: "")
                }
                return String(
                    format: NSLocalizedString("正在生成第 %d/%d 块要点", bundle: bundle, comment: ""),
                    event.currentStep,
                    event.totalSteps
                )
            case .aggregating:
                return NSLocalizedString("正在汇总各分块要点生成最终纪要", bundle: bundle, comment: "")
            case .completed:
                return NSLocalizedString("会议摘要生成完毕", bundle: bundle, comment: "")
            case .extractingActionItems:
                return String(
                    format: NSLocalizedString("正在从第 %d/%d 块中提取待办事项", bundle: bundle, comment: ""),
                    event.currentStep,
                    event.totalSteps
                )
            case .translating:
                return String(
                    format: NSLocalizedString("正在翻译第 %d/%d 批片段", bundle: bundle, comment: ""),
                    event.currentStep,
                    event.totalSteps
                )
            }

        case .extractActionItems:
            switch event.stage {
            case .extractingActionItems:
                return String(
                    format: NSLocalizedString("正在从第 %d/%d 块中提取待办事项", bundle: bundle, comment: ""),
                    event.currentStep,
                    event.totalSteps
                )
            case .completed:
                return NSLocalizedString("待办事项提取完成", bundle: bundle, comment: "")
            case .chunkSummarizing, .aggregating, .translating:
                return String(
                    format: NSLocalizedString("正在处理（%d/%d）", bundle: bundle, comment: ""),
                    event.currentStep,
                    event.totalSteps
                )
            }

        case .translate:
            switch event.stage {
            case .translating:
                return String(
                    format: NSLocalizedString("正在翻译第 %d/%d 批片段", bundle: bundle, comment: ""),
                    event.currentStep,
                    event.totalSteps
                )
            case .completed:
                return NSLocalizedString("翻译完成", bundle: bundle, comment: "")
            case .chunkSummarizing, .aggregating, .extractingActionItems:
                return String(
                    format: NSLocalizedString("正在处理（%d/%d）", bundle: bundle, comment: ""),
                    event.currentStep,
                    event.totalSteps
                )
            }
        }
    }

    public static func message(
        for event: CleaningProgress,
        mode: CleaningMode,
        in bundle: Bundle = .main
    ) -> String {
        switch event.stage {
        case .preparing:
            return NSLocalizedString("准备清理文本…", bundle: bundle, comment: "")
        case .cleaning:
            switch mode {
            case .ruleBased:
                return String(
                    format: NSLocalizedString("正在进行本地规则清理 (%d/%d)", bundle: bundle, comment: ""),
                    event.currentStep,
                    event.totalSteps
                )
            case .llm:
                return String(
                    format: NSLocalizedString("正在调用大模型批量清理第 %d/%d 批", bundle: bundle, comment: ""),
                    event.currentStep,
                    event.totalSteps
                )
            }
        case .completed:
            return NSLocalizedString("文本清理完成", bundle: bundle, comment: "")
        }
    }
}

// MARK: - 取消判定与包内错误本地化映射

/// 判断错误是否表示任务或流被取消（覆盖 `CancellationError`、相关 `NSError` 以及兜底的底层描述文本）。
public func isCancellation(_ error: Error) -> Bool {
    AppErrorLocalization.isCancellation(error)
}

/// 将来自 `Packages/` 的错误按具体类型映射为本地化界面提示；无法无损映射的底层字符串透传原文。
public enum AppErrorLocalization {
    /// 判断错误是否表示取消操作（不作为错误提示展示给用户）。
    public static func isCancellation(_ error: Error) -> Bool {
        isCancellation(error, depth: 0)
    }

    private static func isCancellation(_ error: Error, depth: Int) -> Bool {
        guard depth < 4 else { return false }
        if error is CancellationError {
            return true
        }
        if let scribeError = error as? ScribeError {
            if case let .underlying(message) = scribeError {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("CancellationError")
                    || trimmed.hasPrefix("Session error: CancellationError")
                {
                    return true
                }
            }
            return false
        }
        if let sessionError = error as? SessionError {
            if case let .underlying(message) = sessionError {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("CancellationError") {
                    return true
                }
            }
            return false
        }
        if let llmError = error as? LLMError, case .cancelled = llmError {
            return true
        }
        if let cleaningError = error as? CleaningError, case .cancelled = cleaningError {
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
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXError.ECANCELED.rawValue) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error,
           isCancellation(underlying, depth: depth + 1)
        {
            return true
        }
        return false
    }

    /// 生成同一会话内错误去重键：相同根因的单路错误与运行期错误产出同一键值。
    public static func deduplicationKey(for error: Error) -> String {
        if let scribeError = error as? ScribeError {
            switch scribeError {
            case let .permissionDenied(kind):
                return "ScribeError.permissionDenied.\(kind.rawValue)"
            case let .deviceUnavailable(msg):
                return "ScribeError.deviceUnavailable.\(msg)"
            case let .engineUnavailable(engine):
                return "ScribeError.engineUnavailable.\(engine.rawValue)"
            case let .unsupportedLocale(locale):
                return "ScribeError.unsupportedLocale.\(locale)"
            case let .underlying(msg):
                return "ScribeError.underlying.\(msg)"
            }
        }
        if let sessionError = error as? SessionError {
            switch sessionError {
            case let .invalidStateTransition(from, to):
                return "SessionError.invalidStateTransition.\(from.rawValue)->\(to.rawValue)"
            case .sessionTerminated:
                return "SessionError.sessionTerminated"
            case let .underlying(msg):
                return "SessionError.underlying.\(msg)"
            }
        }
        let nsError = error as NSError
        return "\(nsError.domain)#\(nsError.code):\(nsError.localizedDescription)"
    }

    public static func message(for error: Error, in bundle: Bundle = .main) -> String {
        if let scribeError = error as? ScribeError {
            return message(for: scribeError, in: bundle)
        }
        if let sessionError = error as? SessionError {
            return message(for: sessionError, in: bundle)
        }
        if let llmError = error as? LLMError {
            return message(for: llmError, in: bundle)
        }
        if let cleaningError = error as? CleaningError {
            return message(for: cleaningError, in: bundle)
        }
        if let jsonError = error as? JSONParserError {
            return message(for: jsonError, in: bundle)
        }
        if let storageError = error as? StorageError {
            return message(for: storageError, in: bundle)
        }
        return error.localizedDescription
    }

    public static func message(for error: ScribeError, in bundle: Bundle = .main) -> String {
        switch error {
        case .permissionDenied(.screenRecording):
            return NSLocalizedString("缺少屏幕录制权限", bundle: bundle, comment: "")
        case .permissionDenied(.microphone):
            return NSLocalizedString("缺少麦克风权限", bundle: bundle, comment: "")
        case let .deviceUnavailable(msg):
            return String(
                format: NSLocalizedString("设备不可用: %@", bundle: bundle, comment: ""),
                msg
            )
        case let .engineUnavailable(engine):
            return String(
                format: NSLocalizedString("转写引擎不可用: %@", bundle: bundle, comment: ""),
                engine.rawValue
            )
        case let .unsupportedLocale(locale):
            return String(
                format: NSLocalizedString("不支持的语言区域: %@", bundle: bundle, comment: ""),
                locale
            )
        case let .underlying(msg):
            return msg
        }
    }

    public static func message(for error: SessionError, in bundle: Bundle = .main) -> String {
        switch error {
        case let .invalidStateTransition(from, to):
            return String(
                format: NSLocalizedString("会话状态转换无效（%@ → %@）", bundle: bundle, comment: ""),
                from.rawValue,
                to.rawValue
            )
        case .sessionTerminated:
            return NSLocalizedString("会话已结束", bundle: bundle, comment: "")
        case let .underlying(msg):
            return msg
        }
    }

    public static func message(for error: LLMError, in bundle: Bundle = .main) -> String {
        switch error {
        case .disabled:
            return NSLocalizedString("LLM 后处理未启用", bundle: bundle, comment: "")
        case let .invalidURL(reason):
            return String(
                format: NSLocalizedString("LLM 接口地址无效：%@", bundle: bundle, comment: ""),
                reason
            )
        case .unauthorized:
            return NSLocalizedString("LLM 鉴权失败（HTTP 401/403），请检查 API Key", bundle: bundle, comment: "")
        case let .rateLimited(retryAfter):
            if let retryAfter {
                return String(
                    format: NSLocalizedString("LLM 请求触发限流（HTTP 429），请 %.0f 秒后重试", bundle: bundle, comment: ""),
                    retryAfter
                )
            }
            return NSLocalizedString("LLM 请求触发限流（HTTP 429），请稍后重试", bundle: bundle, comment: "")
        case let .serverError(statusCode):
            return String(
                format: NSLocalizedString("LLM 服务异常（HTTP %d）", bundle: bundle, comment: ""),
                statusCode
            )
        case .timeout:
            return NSLocalizedString("LLM 请求超时", bundle: bundle, comment: "")
        case let .network(msg):
            return String(
                format: NSLocalizedString("LLM 网络错误：%@", bundle: bundle, comment: ""),
                msg
            )
        case let .invalidResponse(msg):
            return String(
                format: NSLocalizedString("LLM 响应解析失败：%@", bundle: bundle, comment: ""),
                msg
            )
        case .cancelled:
            return NSLocalizedString("LLM 请求已取消", bundle: bundle, comment: "")
        }
    }

    public static func message(for error: CleaningError, in bundle: Bundle = .main) -> String {
        switch error {
        case .disabled:
            return NSLocalizedString("文本清理未启用", bundle: bundle, comment: "")
        case .missingClient:
            return NSLocalizedString("大模型清理模式需要配置 LLM 客户端", bundle: bundle, comment: "")
        case .cancelled:
            return NSLocalizedString("文本清理任务已取消", bundle: bundle, comment: "")
        case let .invalidInput(reason):
            return String(
                format: NSLocalizedString("文本清理输入无效：%@", bundle: bundle, comment: ""),
                reason
            )
        }
    }

    public static func message(for error: JSONParserError, in bundle: Bundle = .main) -> String {
        switch error {
        case .noJSONFound:
            return NSLocalizedString("模型输出中未找到有效的 JSON 结构", bundle: bundle, comment: "")
        case let .decodingFailed(reason):
            return String(
                format: NSLocalizedString("JSON 解码失败：%@", bundle: bundle, comment: ""),
                reason
            )
        }
    }

    public static func message(for error: StorageError, in bundle: Bundle = .main) -> String {
        switch error {
        case let .nonFinalSegmentRejected(id):
            return String(
                format: NSLocalizedString("拒绝保存非最终片段（%@）", bundle: bundle, comment: ""),
                id.uuidString
            )
        case let .sessionNotFound(id):
            return String(
                format: NSLocalizedString("未找到指定会话（%@）", bundle: bundle, comment: ""),
                id.uuidString
            )
        case let .recordNotFound(msg):
            return String(
                format: NSLocalizedString("未找到指定记录：%@", bundle: bundle, comment: ""),
                msg
            )
        case let .invalidData(msg):
            return String(
                format: NSLocalizedString("数据格式无效：%@", bundle: bundle, comment: ""),
                msg
            )
        case let .migrationFailed(msg):
            return String(
                format: NSLocalizedString("数据库迁移失败：%@", bundle: bundle, comment: ""),
                msg
            )
        }
    }
}

// MARK: - AppFilterPreset 本地化

public extension AppFilterPreset {
    /// 用于 UI 与提示文案的本地化预设名称；按预设 `id` 映射。
    var localizedName: String {
        localizedName(in: .main)
    }

    /// 使用指定 Bundle 解析本地化预设名称（便于测试指定语言资源）。
    func localizedName(in bundle: Bundle) -> String {
        switch id {
        case "腾讯会议":
            return NSLocalizedString("腾讯会议", bundle: bundle, comment: "")
        case "Zoom":
            return "Zoom"
        case "Microsoft Teams":
            return "Microsoft Teams"
        case "飞书 / Lark":
            return NSLocalizedString("飞书 / Lark", bundle: bundle, comment: "")
        case "钉钉":
            return NSLocalizedString("钉钉", bundle: bundle, comment: "")
        case "Google Chrome":
            return "Google Chrome"
        case "Safari":
            return "Safari"
        default:
            return NSLocalizedString(name, bundle: bundle, comment: "")
        }
    }

    /// 是否需要在设置页显示「待确认」提示；按预设 `id` 映射，不依赖包内备注文本。
    var isVerificationPending: Bool {
        switch id {
        case "腾讯会议", "Zoom", "Microsoft Teams", "飞书 / Lark", "钉钉", "Google Chrome", "Safari":
            return false
        default:
            return true
        }
    }

    /// 用于 UI 展示的本地化查证备注；按预设 `id` 映射，不直接展示包内 `verificationNote` 原文。
    var localizedVerificationNote: String {
        localizedVerificationNote(in: .main)
    }

    /// 使用指定 Bundle 解析本地化查证备注（便于测试指定语言资源）。
    func localizedVerificationNote(in bundle: Bundle) -> String {
        switch id {
        case "腾讯会议":
            return NSLocalizedString(
                "本机 /Applications/TencentMeeting.app/Contents/Info.plist 实测确认",
                bundle: bundle,
                comment: ""
            )
        case "Zoom":
            return NSLocalizedString(
                "Zoom macOS 官方桌面端标准 Bundle ID",
                bundle: bundle,
                comment: ""
            )
        case "Microsoft Teams":
            return NSLocalizedString(
                "新版 Teams (teams2) 与经典版 Teams (teams)",
                bundle: bundle,
                comment: ""
            )
        case "飞书 / Lark":
            return NSLocalizedString(
                "官网通用版/Lark (com.electron.lark) 与 Mac App Store 版 (com.bytedance.macos.feishu)",
                bundle: bundle,
                comment: ""
            )
        case "钉钉":
            return NSLocalizedString(
                "本机 /Applications/DingTalk.app/Contents/Info.plist 实测确认",
                bundle: bundle,
                comment: ""
            )
        case "Google Chrome":
            return NSLocalizedString(
                "本机 /Applications/Google Chrome.app/Contents/Info.plist 实测确认",
                bundle: bundle,
                comment: ""
            )
        case "Safari":
            return NSLocalizedString(
                "本机 /Applications/Safari.app/Contents/Info.plist 实测确认",
                bundle: bundle,
                comment: ""
            )
        default:
            return NSLocalizedString("待确认 Bundle ID", bundle: bundle, comment: "")
        }
    }
}
