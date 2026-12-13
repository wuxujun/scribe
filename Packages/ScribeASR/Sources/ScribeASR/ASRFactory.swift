import Foundation
import os
import ScribeCore

/// ASR 引擎工厂，负责根据系统版本、运行时能力、语言支持和配置策略实例化 `Transcriber`。
///
/// ### 线程约束与设计原则
/// - 工厂方法均为无状态静态函数（Stateless Static Methods），本身无共享可变状态。
/// - 对两路音频（me / remote），调用方应各调用一次工厂获取独立实例。
/// - 初始化与重试机制：真实模型的加载与资源准备发生在 `Transcriber.start(sessionOrigin:)` 时，
///   工厂仅负责完成前置检测与对象构建，不进行启动期重试。若 `start` 失败，调用方（如 `SessionManager`，任务 C-1）
///   负责捕获错误并触发回滚至 `idle` 状态。
public enum ASRFactory {
    private static let logger = Logger(subsystem: "com.scribe.asr", category: "ASRFactory")

    /// 获取当前系统环境推荐的默认 ASR 引擎。
    ///
    /// 默认规则：
    /// - macOS 15: 默认选用 `.whisper`（本地 WhisperKit 引擎）；
    /// - macOS 26+: 暂定选用 `.appleSpeech`（SpeechAnalyzer 引擎），待 0-4 benchmark 确认性能与准确率对比。
    ///
    /// - Parameter environment: 系统环境抽象，默认为 `DefaultASREnvironment.shared`。
    /// - Returns: 推荐的 `ASREngineKind`。
    public static func defaultEngine(
        for environment: any ASREnvironment = DefaultASREnvironment.shared
    ) -> ASREngineKind {
        if environment.macOSMajorVersion >= 26 {
            return .appleSpeech
        } else {
            return .whisper
        }
    }

    /// 根据配置创建 Transcriber 实例（AGENTS.md 第 5 节登记的标准工厂方法）。
    ///
    /// - Parameters:
    ///   - config: ASR 配置（包含语言、热词、选定引擎种类、说话方）。
    ///   - options: 工厂参数（模型名/目录、是否允许回退、缓冲上限等）。
    ///   - environment: 可选的环境注入（主要用于单元测试）。
    /// - Returns: 符合 `Transcriber` 协议的实例。
    /// - Throws: 当指定的引擎不可用且未启用回退（`allowFallback == false`）时抛出 `ScribeError`。
    public static func make(
        config: ASRConfig,
        options: ASRFactoryOptions = .init(),
        environment: (any ASREnvironment)? = nil
    ) async throws -> any Transcriber {
        let (transcriber, _) = try await makeWithDecision(config: config, options: options, environment: environment)
        return transcriber
    }

    /// 根据说话方创建符合系统默认策略的 Transcriber 实例。
    ///
    /// - Parameters:
    ///   - speaker: 说话方（.me / .remote）。
    ///   - locale: 识别语言，默认 `zh-CN`。
    ///   - hotwords: 热词列表，默认为空。
    ///   - options: 工厂参数。
    ///   - environment: 可选的环境注入。
    /// - Returns: 转写器实例。
    public static func make(
        speaker: Speaker,
        locale: Locale = Locale(identifier: "zh-CN"),
        hotwords: [String] = [],
        options: ASRFactoryOptions = .init(),
        environment: (any ASREnvironment)? = nil
    ) async throws -> any Transcriber {
        let (transcriber, _) = try await makeWithDecision(
            speaker: speaker,
            locale: locale,
            hotwords: hotwords,
            options: options,
            environment: environment
        )
        return transcriber
    }

    /// 根据配置创建 Transcriber，并同时返回详细的决策记录（用于可观测性与日志审计）。
    ///
    /// - Parameters:
    ///   - config: ASR 配置。
    ///   - options: 工厂配置选项。
    ///   - environment: 可选的环境注入（主要用于单元测试）。
    /// - Returns: 元组 `(transcriber, decision)`。
    /// - Throws: 当指定的引擎不可用且未启用回退（`allowFallback == false`）时抛出 `ScribeError`。
    public static func makeWithDecision(
        config: ASRConfig,
        options: ASRFactoryOptions = .init(),
        environment: (any ASREnvironment)? = nil
    ) async throws -> (transcriber: any Transcriber, decision: ASRFactoryDecision) {
        let env = environment ?? DefaultASREnvironment.shared
        let rawDecision = try await resolveDecision(for: config, options: options, environment: env)
        let hotwordsCount = WhisperHotwordPromptBuilder.resolveOrderedHotwords(
            configHotwords: config.hotwords,
            weightedHotwords: options.weightedHotwords
        ).count
        let decision = ASRFactoryDecision(
            requestedEngine: rawDecision.requestedEngine,
            selectedEngine: rawDecision.selectedEngine,
            isFallback: rawDecision.isFallback,
            reason: rawDecision.reason,
            configuredHotwordsCount: hotwordsCount
        )

        if decision.isFallback {
            logger.warning("\(decision.description, privacy: .public)")
        } else {
            logger.info("\(decision.description, privacy: .public)")
        }

        var effectiveConfig = config
        effectiveConfig.engine = decision.selectedEngine

        let transcriber: any Transcriber
        switch decision.selectedEngine {
        case .whisper:
            if let customBuilder = options.customWhisperBuilder {
                transcriber = customBuilder(effectiveConfig, options)
            } else {
                var whisperOptions = WhisperEngineOptions()
                whisperOptions.enableScriptNormalization = options.enableScriptNormalization
                whisperOptions.maxPromptTokens = options.maxPromptTokens
                whisperOptions.weightedHotwords = options.weightedHotwords
                whisperOptions.promptRepetitionSimilarityThreshold = options.promptRepetitionSimilarityThreshold
                whisperOptions.modelCacheDirectory = options.modelCacheDirectory
                whisperOptions.temperatureFallbackCount = options.whisperTemperatureFallbackCount
                whisperOptions.enableInterimResults = options.whisperEnableInterimResults
                transcriber = WhisperEngine(
                    config: effectiveConfig,
                    modelName: options.modelName,
                    modelFolder: options.modelFolder,
                    backend: options.whisperBackend,
                    bufferLimit: options.whisperBufferLimit,
                    options: whisperOptions,
                    scriptNormalizer: options.scriptNormalizer
                )
            }
        case .appleSpeech:
            if let customBuilder = options.customAppleSpeechBuilder {
                transcriber = customBuilder(effectiveConfig, options)
            } else {
                if #available(macOS 26.0, *) {
                    transcriber = AppleSpeechTranscriber(
                        config: effectiveConfig,
                        bufferLimit: options.appleSpeechBufferLimit,
                        enableScriptNormalization: options.enableScriptNormalization,
                        scriptNormalizer: options.scriptNormalizer,
                        weightedHotwords: options.weightedHotwords,
                        experimentalContextualStrings: options.appleExperimentalContextualStrings
                    )
                } else {
                    if options.allowFallback {
                        effectiveConfig.engine = .whisper
                        var whisperOptions = WhisperEngineOptions()
                        whisperOptions.enableScriptNormalization = options.enableScriptNormalization
                        whisperOptions.maxPromptTokens = options.maxPromptTokens
                        whisperOptions.weightedHotwords = options.weightedHotwords
                        whisperOptions.promptRepetitionSimilarityThreshold = options.promptRepetitionSimilarityThreshold
                        whisperOptions.modelCacheDirectory = options.modelCacheDirectory
                        whisperOptions.temperatureFallbackCount = options.whisperTemperatureFallbackCount
                whisperOptions.enableInterimResults = options.whisperEnableInterimResults
                        transcriber = WhisperEngine(
                            config: effectiveConfig,
                            modelName: options.modelName,
                            modelFolder: options.modelFolder,
                            backend: options.whisperBackend,
                            bufferLimit: options.whisperBufferLimit,
                            options: whisperOptions,
                            scriptNormalizer: options.scriptNormalizer
                        )
                    } else {
                        throw ScribeError.engineUnavailable(.appleSpeech)
                    }
                }
            }
        case .cloud:
            // 理论上 resolveDecision 中已完成回退或抛错，若走到此处直接抛出不可用
            throw ScribeError.engineUnavailable(.cloud)
        }

        return (transcriber, decision)
    }

    /// 根据说话方和默认策略创建 Transcriber，并返回决策详情。
    ///
    /// - Parameters:
    ///   - speaker: 说话方（.me / .remote）。
    ///   - locale: 识别语言，默认 `zh-CN`。
    ///   - hotwords: 热词列表，默认为空。
    ///   - options: 工厂参数。
    ///   - environment: 可选的环境注入。
    /// - Returns: 元组 `(transcriber, decision)`。
    public static func makeWithDecision(
        speaker: Speaker,
        locale: Locale = Locale(identifier: "zh-CN"),
        hotwords: [String] = [],
        options: ASRFactoryOptions = .init(),
        environment: (any ASREnvironment)? = nil
    ) async throws -> (transcriber: any Transcriber, decision: ASRFactoryDecision) {
        let env = environment ?? DefaultASREnvironment.shared
        var opts = options
        opts.useDefaultEngine = true
        let config = ASRConfig(
            locale: locale,
            hotwords: hotwords,
            engine: defaultEngine(for: env),
            speaker: speaker
        )
        return try await makeWithDecision(config: config, options: opts, environment: env)
    }

    // MARK: - 内部决策决议逻辑

    private static func resolveDecision(
        for config: ASRConfig,
        options: ASRFactoryOptions,
        environment: any ASREnvironment
    ) async throws -> ASRFactoryDecision {
        // 1. 若 options.useDefaultEngine 为 true，走系统版本默认策略
        if options.useDefaultEngine {
            return try await resolveDefaultDecision(locale: config.locale, options: options, environment: environment)
        }

        // 2. 显式指定 config.engine 优先
        switch config.engine {
        case .whisper:
            // 本地 Whisper 始终可用，直接采用
            return ASRFactoryDecision(
                requestedEngine: .whisper,
                selectedEngine: .whisper,
                isFallback: false,
                reason: .explicitSelection
            )

        case .appleSpeech:
            return try await resolveAppleSpeechDecision(
                requestedEngine: .appleSpeech,
                locale: config.locale,
                options: options,
                environment: environment,
                fallbackToWhisperReasonOnSuccess: .explicitSelection
            )

        case .cloud:
            // 云端引擎目前暂不可用（M3 计划），按规范回退或抛出
            if options.allowFallback {
                return ASRFactoryDecision(
                    requestedEngine: .cloud,
                    selectedEngine: .whisper,
                    isFallback: true,
                    reason: .fallbackDueToCloudUnavailable
                )
            } else {
                throw ScribeError.engineUnavailable(.cloud)
            }
        }
    }

    private static func resolveDefaultDecision(
        locale: Locale,
        options: ASRFactoryOptions,
        environment: any ASREnvironment
    ) async throws -> ASRFactoryDecision {
        let defaultEng = defaultEngine(for: environment)
        switch defaultEng {
        case .whisper:
            return ASRFactoryDecision(
                requestedEngine: nil,
                selectedEngine: .whisper,
                isFallback: false,
                reason: .defaultSelection
            )
        case .appleSpeech:
            return try await resolveAppleSpeechDecision(
                requestedEngine: nil,
                locale: locale,
                options: options,
                environment: environment,
                fallbackToWhisperReasonOnSuccess: .defaultSelection
            )
        case .cloud:
            return ASRFactoryDecision(
                requestedEngine: nil,
                selectedEngine: .whisper,
                isFallback: false,
                reason: .defaultSelection
            )
        }
    }

    private static func resolveAppleSpeechDecision(
        requestedEngine: ASREngineKind?,
        locale: Locale,
        options: ASRFactoryOptions,
        environment: any ASREnvironment,
        fallbackToWhisperReasonOnSuccess: ASRFactoryDecision.Reason
    ) async throws -> ASRFactoryDecision {
        // 条件 1：macOS 主版本需 >= 26
        guard environment.macOSMajorVersion >= 26 else {
            if options.allowFallback {
                return ASRFactoryDecision(
                    requestedEngine: requestedEngine,
                    selectedEngine: .whisper,
                    isFallback: true,
                    reason: .fallbackDueToOSVersion(currentMajor: environment.macOSMajorVersion, requiredMajor: 26)
                )
            } else {
                throw ScribeError.engineUnavailable(.appleSpeech)
            }
        }

        // 条件 2：SpeechTranscriber 在当前硬件/系统状态下可用
        guard environment.isAppleSpeechAvailable else {
            if options.allowFallback {
                return ASRFactoryDecision(
                    requestedEngine: requestedEngine,
                    selectedEngine: .whisper,
                    isFallback: true,
                    reason: .fallbackDueToAppleSpeechUnavailable
                )
            } else {
                throw ScribeError.engineUnavailable(.appleSpeech)
            }
        }

        // 条件 3：指定 Locale 受支持
        let localeSupported = await environment.isAppleSpeechLocaleSupported(locale)
        guard localeSupported else {
            if options.allowFallback {
                return ASRFactoryDecision(
                    requestedEngine: requestedEngine,
                    selectedEngine: .whisper,
                    isFallback: true,
                    reason: .fallbackDueToUnsupportedLocale(locale.identifier)
                )
            } else {
                throw ScribeError.unsupportedLocale(locale.identifier)
            }
        }

        // 全部满足
        return ASRFactoryDecision(
            requestedEngine: requestedEngine,
            selectedEngine: .appleSpeech,
            isFallback: false,
            reason: fallbackToWhisperReasonOnSuccess
        )
    }
}

// MARK: - ASRConfig 扩展便利方法

extension ASRConfig {
    /// 根据当前系统环境创建默认配置。
    ///
    /// 默认引擎选择：
    /// - macOS 15: Whisper
    /// - macOS 26: AppleSpeech（待 0-4 benchmark 确认）
    ///
    /// - Parameters:
    ///   - speaker: 说话方（.me 或 .remote）。
    ///   - locale: 识别语言，默认 `zh-CN`。
    ///   - hotwords: 热词列表，默认为空。
    ///   - environment: 系统环境，默认为 `DefaultASREnvironment.shared`。
    public static func `default`(
        speaker: Speaker,
        locale: Locale = Locale(identifier: "zh-CN"),
        hotwords: [String] = [],
        environment: any ASREnvironment = DefaultASREnvironment.shared
    ) -> ASRConfig {
        ASRConfig(
            locale: locale,
            hotwords: hotwords,
            engine: ASRFactory.defaultEngine(for: environment),
            speaker: speaker
        )
    }
}
