import Foundation
import ScribeASR
import ScribeCore
import ScribeCoreTesting
import XCTest

/// 模拟的 ASR 测试运行环境。
private struct MockASREnvironment: ASREnvironment {
    var macOSMajorVersion: Int
    var isAppleSpeechAvailable: Bool
    var supportedLocales: [String]

    init(
        macOSMajorVersion: Int = 26,
        isAppleSpeechAvailable: Bool = true,
        supportedLocales: [String] = ["zh-CN", "zh_CN", "en-US"]
    ) {
        self.macOSMajorVersion = macOSMajorVersion
        self.isAppleSpeechAvailable = isAppleSpeechAvailable
        self.supportedLocales = supportedLocales
    }

    func isAppleSpeechLocaleSupported(_ locale: Locale) async -> Bool {
        let id = locale.identifier
        return supportedLocales.contains { candidate in
            candidate.replacingOccurrences(of: "_", with: "-").lowercased() ==
                id.replacingOccurrences(of: "_", with: "-").lowercased()
        }
    }
}

final class ASRFactoryTests: XCTestCase {
    // MARK: - 1. 默认引擎选择（macOS 15 与 macOS 26）

    func testDefaultEngineOnMacOS15_SelectsWhisper() async throws {
        let env15 = MockASREnvironment(macOSMajorVersion: 15, isAppleSpeechAvailable: false)
        XCTAssertEqual(ASRFactory.defaultEngine(for: env15), .whisper)

        let (transcriber, decision) = try await ASRFactory.makeWithDecision(
            speaker: .me,
            environment: env15
        )

        XCTAssertEqual(decision.selectedEngine, .whisper)
        XCTAssertFalse(decision.isFallback)
        XCTAssertEqual(decision.reason, .defaultSelection)
        XCTAssertTrue(transcriber is WhisperEngine)
    }

    func testDefaultEngineOnMacOS26_SelectsAppleSpeech() async throws {
        let env26 = MockASREnvironment(
            macOSMajorVersion: 26,
            isAppleSpeechAvailable: true,
            supportedLocales: ["zh-CN"]
        )
        XCTAssertEqual(ASRFactory.defaultEngine(for: env26), .appleSpeech)

        let (transcriber, decision) = try await ASRFactory.makeWithDecision(
            speaker: .remote,
            locale: Locale(identifier: "zh-CN"),
            environment: env26
        )

        XCTAssertEqual(decision.selectedEngine, .appleSpeech)
        XCTAssertFalse(decision.isFallback)
        XCTAssertEqual(decision.reason, .defaultSelection)

        if #available(macOS 26.0, *) {
            XCTAssertTrue(transcriber is AppleSpeechTranscriber)
        }
    }

    func testASRConfigDefaultHelper() {
        let env15 = MockASREnvironment(macOSMajorVersion: 15)
        let config15 = ASRConfig.default(speaker: .me, environment: env15)
        XCTAssertEqual(config15.engine, .whisper)
        XCTAssertEqual(config15.speaker, .me)

        let env26 = MockASREnvironment(macOSMajorVersion: 26)
        let config26 = ASRConfig.default(speaker: .remote, environment: env26)
        XCTAssertEqual(config26.engine, .appleSpeech)
        XCTAssertEqual(config26.speaker, .remote)
    }

    // MARK: - 2. 显式指定引擎

    func testExplicitSelectionWhisperOnMacOS26() async throws {
        let env26 = MockASREnvironment(macOSMajorVersion: 26, isAppleSpeechAvailable: true)
        let config = ASRConfig(engine: .whisper, speaker: .me)

        let (transcriber, decision) = try await ASRFactory.makeWithDecision(
            config: config,
            environment: env26
        )

        XCTAssertEqual(decision.selectedEngine, .whisper)
        XCTAssertEqual(decision.requestedEngine, .whisper)
        XCTAssertFalse(decision.isFallback)
        XCTAssertEqual(decision.reason, .explicitSelection)
        XCTAssertTrue(transcriber is WhisperEngine)
    }

    func testExplicitSelectionAppleSpeechOnMacOS26() async throws {
        let env26 = MockASREnvironment(
            macOSMajorVersion: 26,
            isAppleSpeechAvailable: true,
            supportedLocales: ["zh-CN"]
        )
        let config = ASRConfig(engine: .appleSpeech, speaker: .remote)

        let (transcriber, decision) = try await ASRFactory.makeWithDecision(
            config: config,
            environment: env26
        )

        XCTAssertEqual(decision.selectedEngine, .appleSpeech)
        XCTAssertEqual(decision.requestedEngine, .appleSpeech)
        XCTAssertFalse(decision.isFallback)
        XCTAssertEqual(decision.reason, .explicitSelection)

        if #available(macOS 26.0, *) {
            XCTAssertTrue(transcriber is AppleSpeechTranscriber)
        }
    }

    // MARK: - 3. AppleSpeech 在低于 macOS 26 时的回退与报错

    func testAppleSpeechOnMacOS15_FallbackToWhisper() async throws {
        let env15 = MockASREnvironment(macOSMajorVersion: 15, isAppleSpeechAvailable: false)
        let config = ASRConfig(engine: .appleSpeech, speaker: .me)
        let options = ASRFactoryOptions(allowFallback: true)

        let (transcriber, decision) = try await ASRFactory.makeWithDecision(
            config: config,
            options: options,
            environment: env15
        )

        XCTAssertEqual(decision.selectedEngine, .whisper)
        XCTAssertEqual(decision.requestedEngine, .appleSpeech)
        XCTAssertTrue(decision.isFallback)
        XCTAssertEqual(decision.reason, .fallbackDueToOSVersion(currentMajor: 15, requiredMajor: 26))
        XCTAssertTrue(transcriber is WhisperEngine)
    }

    func testAppleSpeechOnMacOS15_FallbackDisallowed_ThrowsError() async {
        let env15 = MockASREnvironment(macOSMajorVersion: 15, isAppleSpeechAvailable: false)
        let config = ASRConfig(engine: .appleSpeech, speaker: .me)
        let options = ASRFactoryOptions(allowFallback: false)

        do {
            _ = try await ASRFactory.make(config: config, options: options, environment: env15)
            XCTFail("Should have thrown ScribeError.engineUnavailable(.appleSpeech)")
        } catch let error as ScribeError {
            XCTAssertEqual(error, .engineUnavailable(.appleSpeech))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - 4. AppleSpeech 不可用时的回退与报错

    func testAppleSpeechUnavailableOnMacOS26_FallbackToWhisper() async throws {
        let env26 = MockASREnvironment(macOSMajorVersion: 26, isAppleSpeechAvailable: false)
        let config = ASRConfig(engine: .appleSpeech, speaker: .me)
        let options = ASRFactoryOptions(allowFallback: true)

        let (transcriber, decision) = try await ASRFactory.makeWithDecision(
            config: config,
            options: options,
            environment: env26
        )

        XCTAssertEqual(decision.selectedEngine, .whisper)
        XCTAssertEqual(decision.requestedEngine, .appleSpeech)
        XCTAssertTrue(decision.isFallback)
        XCTAssertEqual(decision.reason, .fallbackDueToAppleSpeechUnavailable)
        XCTAssertTrue(transcriber is WhisperEngine)
    }

    func testAppleSpeechUnavailableOnMacOS26_FallbackDisallowed_ThrowsError() async {
        let env26 = MockASREnvironment(macOSMajorVersion: 26, isAppleSpeechAvailable: false)
        let config = ASRConfig(engine: .appleSpeech, speaker: .me)
        let options = ASRFactoryOptions(allowFallback: false)

        do {
            _ = try await ASRFactory.make(config: config, options: options, environment: env26)
            XCTFail("Should have thrown ScribeError.engineUnavailable(.appleSpeech)")
        } catch let error as ScribeError {
            XCTAssertEqual(error, .engineUnavailable(.appleSpeech))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - 5. AppleSpeech 语言不支持时的回退与报错

    func testAppleSpeechUnsupportedLocaleOnMacOS26_FallbackToWhisper() async throws {
        let env26 = MockASREnvironment(
            macOSMajorVersion: 26,
            isAppleSpeechAvailable: true,
            supportedLocales: ["zh-CN"]
        )
        let config = ASRConfig(
            locale: Locale(identifier: "fr-FR"),
            engine: .appleSpeech,
            speaker: .remote
        )
        let options = ASRFactoryOptions(allowFallback: true)

        let (transcriber, decision) = try await ASRFactory.makeWithDecision(
            config: config,
            options: options,
            environment: env26
        )

        XCTAssertEqual(decision.selectedEngine, .whisper)
        XCTAssertEqual(decision.requestedEngine, .appleSpeech)
        XCTAssertTrue(decision.isFallback)
        XCTAssertEqual(decision.reason, .fallbackDueToUnsupportedLocale("fr-FR"))
        XCTAssertTrue(transcriber is WhisperEngine)
    }

    func testAppleSpeechUnsupportedLocaleOnMacOS26_FallbackDisallowed_ThrowsError() async {
        let env26 = MockASREnvironment(
            macOSMajorVersion: 26,
            isAppleSpeechAvailable: true,
            supportedLocales: ["zh-CN"]
        )
        let config = ASRConfig(
            locale: Locale(identifier: "fr-FR"),
            engine: .appleSpeech,
            speaker: .remote
        )
        let options = ASRFactoryOptions(allowFallback: false)

        do {
            _ = try await ASRFactory.make(config: config, options: options, environment: env26)
            XCTFail("Should have thrown ScribeError.unsupportedLocale")
        } catch let error as ScribeError {
            XCTAssertEqual(error, .unsupportedLocale("fr-FR"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - 6. Cloud 引擎行为

    func testCloudEngine_FallbackToWhisper() async throws {
        let config = ASRConfig(engine: .cloud, speaker: .me)
        let options = ASRFactoryOptions(allowFallback: true)

        let (transcriber, decision) = try await ASRFactory.makeWithDecision(
            config: config,
            options: options
        )

        XCTAssertEqual(decision.selectedEngine, .whisper)
        XCTAssertEqual(decision.requestedEngine, .cloud)
        XCTAssertTrue(decision.isFallback)
        XCTAssertEqual(decision.reason, .fallbackDueToCloudUnavailable)
        XCTAssertTrue(transcriber is WhisperEngine)
    }

    func testCloudEngine_FallbackDisallowed_ThrowsError() async {
        let config = ASRConfig(engine: .cloud, speaker: .me)
        let options = ASRFactoryOptions(allowFallback: false)

        do {
            _ = try await ASRFactory.make(config: config, options: options)
            XCTFail("Should have thrown ScribeError.engineUnavailable(.cloud)")
        } catch let error as ScribeError {
            XCTAssertEqual(error, .engineUnavailable(.cloud))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - 7. 两路独立实例与无共享可变状态

    func testTwoChannelsIndependentInstancesAndNoSharedState() async throws {
        let env = MockASREnvironment(macOSMajorVersion: 15)

        // 并发创建两路实例
        async let meTask = ASRFactory.make(
            config: ASRConfig(engine: .whisper, speaker: .me),
            environment: env
        )
        async let remoteTask = ASRFactory.make(
            config: ASRConfig(engine: .whisper, speaker: .remote),
            environment: env
        )

        let (meTranscriber, remoteTranscriber) = try await (meTask, remoteTask)

        // 验证两个实例互不相同且均为新实例
        XCTAssertFalse(meTranscriber === remoteTranscriber)

        guard let meWhisper = meTranscriber as? WhisperEngine,
              let remoteWhisper = remoteTranscriber as? WhisperEngine else {
            XCTFail("Transcribers should be WhisperEngine")
            return
        }

        XCTAssertEqual(meWhisper.config.speaker, .me)
        XCTAssertEqual(remoteWhisper.config.speaker, .remote)
    }

    // MARK: - 8. 自定义构建器与 Options 参数传递

    private final class CallFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = false
        var isCalled: Bool {
            get {
                lock.lock()
                defer { lock.unlock() }
                return _value
            }
            set {
                lock.lock()
                defer { lock.unlock() }
                _value = newValue
            }
        }
    }

    func testCustomBuildersInjection() async throws {
        let customWhisperCalled = CallFlag()
        let customAppleSpeechCalled = CallFlag()

        let options = ASRFactoryOptions(
            customWhisperBuilder: { config, _ in
                customWhisperCalled.isCalled = true
                return MockTranscriber(config: config)
            },
            customAppleSpeechBuilder: { config, _ in
                customAppleSpeechCalled.isCalled = true
                return MockTranscriber(config: config)
            }
        )

        let env26 = MockASREnvironment(macOSMajorVersion: 26, isAppleSpeechAvailable: true)

        let whisperConfig = ASRConfig(engine: .whisper, speaker: .me)
        let transcriber1 = try await ASRFactory.make(config: whisperConfig, options: options, environment: env26)
        XCTAssertTrue(customWhisperCalled.isCalled)
        XCTAssertTrue(transcriber1 is MockTranscriber)

        let appleConfig = ASRConfig(engine: .appleSpeech, speaker: .remote)
        let transcriber2 = try await ASRFactory.make(config: appleConfig, options: options, environment: env26)
        XCTAssertTrue(customAppleSpeechCalled.isCalled)
        XCTAssertTrue(transcriber2 is MockTranscriber)
    }

    // MARK: - 9. B-5 热词在不同引擎下的决策状态与透传测试

    func testHotwordsEffectivenessOnAppleSpeechVsWhisper() async throws {
        let env26 = MockASREnvironment(
            macOSMajorVersion: 26,
            isAppleSpeechAvailable: true,
            supportedLocales: ["zh-CN"]
        )

        // 1. AppleSpeech 选中且含热词：isHotwordsEffective == false，且 decision.description 注明热词无效
        let appleConfig = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: ["Scribe", "WhisperKit"],
            engine: .appleSpeech,
            speaker: .remote
        )
        let (_, appleDecision) = try await ASRFactory.makeWithDecision(
            config: appleConfig,
            environment: env26
        )
        XCTAssertEqual(appleDecision.selectedEngine, .appleSpeech)
        XCTAssertEqual(appleDecision.configuredHotwordsCount, 2)
        XCTAssertFalse(appleDecision.isHotwordsEffective)
        XCTAssertNotNil(appleDecision.hotwordsEffectNote)
        XCTAssertTrue(appleDecision.description.contains("不支持自定义词汇接口"))

        if #available(macOS 26.0, *) {
            XCTAssertFalse(AppleSpeechTranscriber.supportsHotwords)
        }

        // 2. Whisper 选中且含热词：isHotwordsEffective == true，hotwordsEffectNote 为 nil，选项透传至 WhisperEngine
        let whisperConfig = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: ["Scribe"],
            engine: .whisper,
            speaker: .me
        )
        let factoryOptions = ASRFactoryOptions(
            maxPromptTokens: 48,
            weightedHotwords: [WeightedHotword(word: "SpeechAnalyzer", weight: 2.0)]
        )
        let (whisperTranscriber, whisperDecision) = try await ASRFactory.makeWithDecision(
            config: whisperConfig,
            options: factoryOptions,
            environment: env26
        )
        XCTAssertEqual(whisperDecision.selectedEngine, .whisper)
        XCTAssertEqual(whisperDecision.configuredHotwordsCount, 2)
        XCTAssertTrue(whisperDecision.isHotwordsEffective)
        XCTAssertNil(whisperDecision.hotwordsEffectNote)

        guard let whisperEngine = whisperTranscriber as? WhisperEngine else {
            XCTFail("Expected WhisperEngine")
            return
        }
        XCTAssertEqual(whisperEngine.options.maxPromptTokens, 48)
        XCTAssertEqual(whisperEngine.options.weightedHotwords, [WeightedHotword(word: "SpeechAnalyzer", weight: 2.0)])
    }

    func testWhisperModelCacheDirectoryPassedThroughFactoryOptions() async throws {
        let env15 = MockASREnvironment(macOSMajorVersion: 15, isAppleSpeechAvailable: false)
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let factoryOptions = ASRFactoryOptions(
            modelName: "openai_whisper-base",
            modelCacheDirectory: "/tmp/custom-whisper-cache"
        )

        let transcriber = try await ASRFactory.make(config: config, options: factoryOptions, environment: env15)
        let whisperEngine = try XCTUnwrap(transcriber as? WhisperEngine)
        XCTAssertEqual(whisperEngine.options.modelCacheDirectory, "/tmp/custom-whisper-cache")
    }

    func testASRFactoryOptionsMaxPromptTokensClampingAndDefault() {
        XCTAssertEqual(ASRFactoryOptions().maxPromptTokens, 64)
        XCTAssertEqual(ASRFactoryOptions(maxPromptTokens: -5).maxPromptTokens, 0)
        XCTAssertEqual(ASRFactoryOptions(maxPromptTokens: 0).maxPromptTokens, 0)
        XCTAssertEqual(ASRFactoryOptions(maxPromptTokens: 111).maxPromptTokens, 111)
        XCTAssertEqual(
            ASRFactoryOptions(maxPromptTokens: 999).maxPromptTokens,
            WhisperHotwordPromptBuilder.maxAllowedPromptTokens
        )
    }

    func testASRFactoryOptionsWhisperEnableInterimResultsPassedThrough() async throws {
        XCTAssertFalse(ASRFactoryOptions().whisperEnableInterimResults)

        let env15 = MockASREnvironment(macOSMajorVersion: 15, isAppleSpeechAvailable: false)
        let config = ASRConfig(locale: Locale(identifier: "zh-CN"), engine: .whisper, speaker: .me)
        let factoryOptions = ASRFactoryOptions(whisperEnableInterimResults: true)

        let transcriber = try await ASRFactory.make(config: config, options: factoryOptions, environment: env15)
        let whisperEngine = try XCTUnwrap(transcriber as? WhisperEngine)
        XCTAssertTrue(whisperEngine.options.enableInterimResults)
    }
}
