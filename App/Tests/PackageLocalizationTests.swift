import Foundation
import ScribeAI
import ScribeASR
import ScribeCapture
import ScribeCore
import ScribeSession
import ScribeStorage
import XCTest
@testable import Scribe

final class PackageLocalizationTests: XCTestCase {
    private func englishBundle() throws -> Bundle {
        let lprojPath = try XCTUnwrap(
            Bundle.main.path(forResource: "en", ofType: "lproj"),
            "en.lproj should exist in main app bundle"
        )
        return try XCTUnwrap(Bundle(path: lprojPath))
    }

    private func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
    }

    func testASRFactoryDecisionReasonEnglishHasNoCJK() throws {
        let enBundle = try englishBundle()
        let allReasons: [ASRFactoryDecision.Reason] = [
            .explicitSelection,
            .defaultSelection,
            .fallbackDueToOSVersion(currentMajor: 15, requiredMajor: 26),
            .fallbackDueToAppleSpeechUnavailable,
            .fallbackDueToUnsupportedLocale("zh-Hans"),
            .fallbackDueToCloudUnavailable,
        ]

        for reason in allReasons {
            let localized = reason.localizedDescription(in: enBundle)
            XCTAssertFalse(localized.isEmpty, "Empty localization for \(reason)")
            XCTAssertFalse(containsCJK(localized), "CJK found in English localization for \(reason): \(localized)")
        }
    }

    func testHotwordsEffectNoteEnglishHasNoCJK() throws {
        let enBundle = try englishBundle()

        let appleDecision = ASRFactoryDecision(
            requestedEngine: .appleSpeech,
            selectedEngine: .appleSpeech,
            isFallback: false,
            reason: .explicitSelection,
            configuredHotwordsCount: 3
        )
        let appleNote = try XCTUnwrap(appleDecision.localizedHotwordsEffectNote(in: enBundle))
        XCTAssertTrue(appleNote.contains("3"))
        XCTAssertTrue(appleNote.contains("Apple Speech"))
        XCTAssertFalse(containsCJK(appleNote), "CJK found in English hotwords note: \(appleNote)")

        let whisperDecision = ASRFactoryDecision(
            requestedEngine: .whisper,
            selectedEngine: .whisper,
            isFallback: false,
            reason: .explicitSelection,
            configuredHotwordsCount: 3
        )
        XCTAssertNil(whisperDecision.localizedHotwordsEffectNote(in: enBundle))
    }

    func testAIProgressLocalizerEnglishHasNoCJK() throws {
        let enBundle = try englishBundle()

        let postEvents: [(AIPostProcessingOperation, PostProcessingProgress)] = [
            (.summarize, PostProcessingProgress(currentStep: 1, totalSteps: 1, stage: .chunkSummarizing, message: "中文")),
            (.summarize, PostProcessingProgress(currentStep: 2, totalSteps: 4, stage: .chunkSummarizing, message: "中文")),
            (.summarize, PostProcessingProgress(currentStep: 4, totalSteps: 4, stage: .aggregating, message: "中文")),
            (.summarize, PostProcessingProgress(currentStep: 4, totalSteps: 4, stage: .completed, message: "中文")),
            (.extractActionItems, PostProcessingProgress(currentStep: 1, totalSteps: 2, stage: .extractingActionItems, message: "中文")),
            (.extractActionItems, PostProcessingProgress(currentStep: 2, totalSteps: 2, stage: .completed, message: "中文")),
            (.translate, PostProcessingProgress(currentStep: 1, totalSteps: 3, stage: .translating, message: "中文")),
            (.translate, PostProcessingProgress(currentStep: 3, totalSteps: 3, stage: .completed, message: "中文")),
        ]

        for (op, event) in postEvents {
            let localized = AIProgressLocalizer.message(for: event, operation: op, in: enBundle)
            XCTAssertFalse(localized.isEmpty)
            XCTAssertFalse(containsCJK(localized), "CJK found in English progress for \(op)/\(event.stage): \(localized)")
        }

        let cleaningEvents: [(CleaningMode, CleaningProgress)] = [
            (.ruleBased, CleaningProgress(currentStep: 0, totalSteps: 1, stage: .preparing, message: "中文")),
            (.ruleBased, CleaningProgress(currentStep: 2, totalSteps: 5, stage: .cleaning, message: "中文")),
            (.llm, CleaningProgress(currentStep: 1, totalSteps: 2, stage: .cleaning, message: "中文")),
            (.llm, CleaningProgress(currentStep: 2, totalSteps: 2, stage: .completed, message: "中文")),
        ]

        for (mode, event) in cleaningEvents {
            let localized = AIProgressLocalizer.message(for: event, mode: mode, in: enBundle)
            XCTAssertFalse(localized.isEmpty)
            XCTAssertFalse(containsCJK(localized), "CJK found in English cleaning progress for \(mode)/\(event.stage): \(localized)")
        }
    }

    func testAppErrorLocalizationEnglishHasNoCJK() throws {
        let enBundle = try englishBundle()
        let sampleID = UUID()
        let errors: [Error] = [
            ScribeError.permissionDenied(.screenRecording),
            ScribeError.permissionDenied(.microphone),
            ScribeError.deviceUnavailable("Built-in Mic"),
            ScribeError.engineUnavailable(.appleSpeech),
            ScribeError.unsupportedLocale("xx-XX"),
            SessionError.invalidStateTransition(from: .idle, to: .paused),
            SessionError.sessionTerminated,
            LLMError.disabled,
            LLMError.invalidURL("http://example.com"),
            LLMError.unauthorized,
            LLMError.rateLimited(retryAfter: 5),
            LLMError.rateLimited(retryAfter: nil),
            LLMError.serverError(statusCode: 502),
            LLMError.timeout,
            LLMError.network("connection reset"),
            LLMError.invalidResponse("empty body"),
            LLMError.cancelled,
            CleaningError.disabled,
            CleaningError.missingClient,
            CleaningError.cancelled,
            CleaningError.invalidInput("empty"),
            JSONParserError.noJSONFound,
            JSONParserError.decodingFailed("typeMismatch"),
            StorageError.nonFinalSegmentRejected(sampleID),
            StorageError.sessionNotFound(sampleID),
            StorageError.recordNotFound("hotword"),
            StorageError.invalidData("corrupt"),
            StorageError.migrationFailed("v2"),
        ]

        for error in errors {
            let localized = AppErrorLocalization.message(for: error, in: enBundle)
            XCTAssertFalse(localized.isEmpty)
            XCTAssertFalse(containsCJK(localized), "CJK found in English error localization for \(error): \(localized)")
        }
    }

    func testSupportedLanguageEnglishHasNoCJK() throws {
        let enBundle = try englishBundle()
        let languages = SupportedLanguage.allSupported(in: enBundle)
        XCTAssertFalse(languages.isEmpty)

        for language in languages {
            XCTAssertFalse(language.displayName.isEmpty)
            XCTAssertFalse(
                containsCJK(language.displayName),
                "CJK found in English SupportedLanguage displayName for \(language.id): \(language.displayName)"
            )
        }

        let zhCN = try XCTUnwrap(languages.first(where: { $0.id == "zh-CN" }))
        XCTAssertEqual(zhCN.displayName, "Chinese, Simplified (zh-CN)")
    }

    func testMeetingPresetsEnglishHasNoCJK() throws {
        let enBundle = try englishBundle()
        XCTAssertFalse(AppFilterPreset.meetingPresets.isEmpty)

        for preset in AppFilterPreset.meetingPresets {
            let localizedName = preset.localizedName(in: enBundle)
            XCTAssertFalse(localizedName.isEmpty, "Empty localizedName for \(preset.id)")
            XCTAssertFalse(
                containsCJK(localizedName),
                "CJK found in English localizedName for \(preset.id): \(localizedName)"
            )

            let localizedNote = preset.localizedVerificationNote(in: enBundle)
            XCTAssertFalse(localizedNote.isEmpty, "Empty localizedVerificationNote for \(preset.id)")
            XCTAssertFalse(
                containsCJK(localizedNote),
                "CJK found in English localizedVerificationNote for \(preset.id): \(localizedNote)"
            )

            XCTAssertFalse(preset.isVerificationPending, "Known preset \(preset.id) should not be pending verification")
        }

        let byID = Dictionary(uniqueKeysWithValues: AppFilterPreset.meetingPresets.map { ($0.id, $0) })
        XCTAssertEqual(byID["腾讯会议"]?.localizedName(in: enBundle), "Tencent Meeting")
        XCTAssertEqual(byID["飞书 / Lark"]?.localizedName(in: enBundle), "Feishu / Lark")
        XCTAssertEqual(byID["钉钉"]?.localizedName(in: enBundle), "DingTalk")

        let unknownPreset = AppFilterPreset(
            name: "Custom App",
            bundleIDs: ["com.example.custom"],
            verificationNote: "待确认的原始中文备注"
        )
        XCTAssertTrue(unknownPreset.isVerificationPending)
        let unknownNote = unknownPreset.localizedVerificationNote(in: enBundle)
        XCTAssertFalse(unknownNote.isEmpty)
        XCTAssertFalse(containsCJK(unknownNote))
    }

    func testIsCancellationCoversCancellationErrorNSErrorAndUnderlyingPrefixes() {
        XCTAssertTrue(isCancellation(CancellationError()))
        XCTAssertTrue(AppErrorLocalization.isCancellation(CancellationError()))

        XCTAssertTrue(isCancellation(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)))
        XCTAssertTrue(isCancellation(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        XCTAssertTrue(isCancellation(NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.ECANCELED.rawValue))))
        XCTAssertTrue(
            isCancellation(
                NSError(
                    domain: "com.scribe.test",
                    code: 1,
                    userInfo: [NSUnderlyingErrorKey: CancellationError()]
                )
            )
        )

        XCTAssertTrue(isCancellation(ScribeError.underlying("CancellationError()")))
        XCTAssertTrue(isCancellation(ScribeError.underlying("  CancellationError: stream stopped")))
        XCTAssertTrue(isCancellation(ScribeError.underlying("Session error: CancellationError()")))
        XCTAssertTrue(isCancellation(SessionError.underlying("CancellationError()")))
        XCTAssertTrue(isCancellation(LLMError.cancelled))
        XCTAssertTrue(isCancellation(CleaningError.cancelled))

        XCTAssertFalse(isCancellation(ScribeError.engineUnavailable(.whisper)))
        XCTAssertFalse(isCancellation(ScribeError.underlying("model load failed")))
        XCTAssertFalse(isCancellation(SessionError.sessionTerminated))
        XCTAssertFalse(isCancellation(SessionError.underlying("unexpected end")))
        XCTAssertFalse(isCancellation(NSError(domain: "com.scribe.test", code: 42)))
    }

    func testDeduplicationKeyMatchesSameRootCauseAndDistinguishesDifferentOnes() {
        XCTAssertEqual(
            AppErrorLocalization.deduplicationKey(for: ScribeError.engineUnavailable(.whisper)),
            AppErrorLocalization.deduplicationKey(for: ScribeError.engineUnavailable(.whisper))
        )
        XCTAssertNotEqual(
            AppErrorLocalization.deduplicationKey(for: ScribeError.engineUnavailable(.whisper)),
            AppErrorLocalization.deduplicationKey(for: ScribeError.engineUnavailable(.appleSpeech))
        )
        XCTAssertEqual(
            AppErrorLocalization.deduplicationKey(for: ScribeError.underlying("boom")),
            AppErrorLocalization.deduplicationKey(for: ScribeError.underlying("boom"))
        )
        XCTAssertNotEqual(
            AppErrorLocalization.deduplicationKey(for: ScribeError.underlying("boom")),
            AppErrorLocalization.deduplicationKey(for: SessionError.underlying("boom"))
        )
    }

    func testAppLanguageBootstrapSyncsAndRemovesAppleLanguages() {
        let suiteName = "com.scribe.tests.appLanguage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 默认未设置时应为 system，且移除 AppleLanguages
        defaults.set(["fr"], forKey: "AppleLanguages")
        let initial = AppLanguageBootstrap.syncAppleLanguages(in: defaults)
        XCTAssertEqual(initial, .system)
        XCTAssertNil(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"])

        // 设置为 en
        AppLanguageBootstrap.apply(.en, to: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingKey.appLanguage.rawValue), "en")
        XCTAssertEqual(defaults.stringArray(forKey: "AppleLanguages"), ["en"])
        XCTAssertEqual(AppLanguageBootstrap.syncAppleLanguages(in: defaults), .en)

        // 设置为 zh-Hans
        AppLanguageBootstrap.apply(.zhHans, to: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingKey.appLanguage.rawValue), "zh-Hans")
        XCTAssertEqual(defaults.stringArray(forKey: "AppleLanguages"), ["zh-Hans"])
        XCTAssertEqual(AppLanguageBootstrap.syncAppleLanguages(in: defaults), .zhHans)

        // 切回 system 时移除 AppleLanguages
        AppLanguageBootstrap.apply(.system, to: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingKey.appLanguage.rawValue), "system")
        XCTAssertNil(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"])
    }

    func testLocalizableXcstringsContainsBothZhHansAndEnForEveryKey() throws {
        let xcstringsURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Localizable.xcstrings")
        let data = try Data(contentsOf: xcstringsURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(root["strings"] as? [String: Any])
        XCTAssertFalse(strings.isEmpty)

        var missing: [String] = []
        for (key, rawEntry) in strings {
            guard let entry = rawEntry as? [String: Any],
                  let localizations = entry["localizations"] as? [String: Any] else {
                missing.append("\(key) (missing localizations)")
                continue
            }
            for lang in ["zh-Hans", "en"] {
                guard let langDict = localizations[lang] as? [String: Any],
                      let unit = langDict["stringUnit"] as? [String: Any],
                      unit["value"] is String else {
                    missing.append("\(key) [\(lang)]")
                    continue
                }
            }
        }
        XCTAssertTrue(missing.isEmpty, "Localizable.xcstrings missing translations: \(missing.prefix(10))")
    }
}
