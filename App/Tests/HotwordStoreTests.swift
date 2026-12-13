import Foundation
@testable import Scribe
import ScribeASR
import ScribeCapture
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import ScribeStorage
import XCTest

/// 测试用 ASR 环境替身（用于控制 `ASRFactory.defaultEngine(for:)` 与 `makeSessionManager` 的引擎选择）。
private struct StubASREnvironment: ASREnvironment {
    let macOSMajorVersion: Int
    let isAppleSpeechAvailable: Bool
    let localeSupported: Bool

    init(
        macOSMajorVersion: Int = 15,
        isAppleSpeechAvailable: Bool = false,
        localeSupported: Bool = false
    ) {
        self.macOSMajorVersion = macOSMajorVersion
        self.isAppleSpeechAvailable = isAppleSpeechAvailable
        self.localeSupported = localeSupported
    }

    func isAppleSpeechLocaleSupported(_ locale: Locale) async -> Bool {
        localeSupported
    }
}

/// 线程安全容器，用于收集 `AppModel.makeSessionManager` 构建出的 `Transcriber` 实例。
private final class BuiltTranscriberCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [any Transcriber] = []

    func append(_ transcriber: any Transcriber) {
        lock.withLock { items.append(transcriber) }
    }

    var all: [any Transcriber] {
        lock.withLock { items }
    }
}

@MainActor
final class HotwordStoreTests: XCTestCase {

    // MARK: - 1. 增删改与持久化（内存数据库）

    func testHotwordCRUDAndInMemoryPersistence() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = HotwordStore(repository: db.repository, autoLoad: false)

        XCTAssertTrue(store.hotwords.isEmpty)

        // 添加
        let addRes1 = store.addHotwordInput("  WhisperKit  ", weight: 1.5)
        XCTAssertEqual(addRes1, HotwordBatchResult(addedCount: 1))
        let addRes2 = store.addHotwordInput("ScreenCaptureKit", weight: 1.0)
        XCTAssertEqual(addRes2, HotwordBatchResult(addedCount: 1))
        XCTAssertEqual(store.hotwords.map(\.word), ["WhisperKit", "ScreenCaptureKit"])

        await store.flushPendingWrites()

        // 修改权重（步长 0.5，0.5...3.0）
        store.updateWeight(forWord: "screencapturekit", weight: 2.5)
        await store.flushPendingWrites()
        XCTAssertEqual(store.hotwords.first?.word, "ScreenCaptureKit")
        XCTAssertEqual(store.hotwords.first?.weight ?? 0, 2.5, accuracy: 0.0001)

        // 新建实例从同一内存库加载，验证持久化生效
        let reloaded = HotwordStore(repository: db.repository, autoLoad: false)
        await reloaded.reload()
        XCTAssertEqual(reloaded.hotwords.count, 2)
        XCTAssertEqual(reloaded.hotwords.map(\.word), ["ScreenCaptureKit", "WhisperKit"])
        XCTAssertEqual(reloaded.hotwords.map(\.weight), [2.5, 1.5])

        // 删除
        reloaded.deleteHotword(word: "WHISPERKIT")
        await reloaded.flushPendingWrites()
        XCTAssertEqual(reloaded.hotwords.map(\.word), ["ScreenCaptureKit"])

        let dbRecords = try db.repository.fetchHotwords()
        XCTAssertEqual(dbRecords.map(\.word), ["ScreenCaptureKit"])
    }

    // MARK: - 2. 大小写不敏感去重与空白校验

    func testCaseInsensitiveDeduplicationAndWhitespaceRejection() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = HotwordStore(repository: db.repository, autoLoad: false)

        // 空串或纯空白被拒绝
        let emptyResult = store.addHotwordInput("   \n\t  ")
        XCTAssertEqual(emptyResult.addedCount, 0)
        XCTAssertTrue(hotwordStoreHasWarning(store))
        XCTAssertTrue(store.hotwords.isEmpty)

        // 正常添加
        let first = store.addHotwordInput("ScribeCore")
        XCTAssertEqual(first.addedCount, 1)
        XCTAssertNil(store.validationMessage)

        // 大小写不同视为重复：提示「已存在」且不写库
        let dup = store.addHotwordInput("  scribecore ")
        XCTAssertEqual(dup.addedCount, 0)
        XCTAssertEqual(dup.duplicateCount, 1)
        XCTAssertEqual(store.validationMessage, NSLocalizedString("已存在相同热词（不区分大小写）", comment: ""))
        XCTAssertEqual(store.hotwords.count, 1)

        await store.flushPendingWrites()
        let saved = try db.repository.fetchHotwords()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.word, "ScribeCore")
    }

    // MARK: - 3. 长度上限（32 字符）与总数上限（200 条）

    func testMaxWordLengthAndTotalCountLimits() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = HotwordStore(repository: db.repository, autoLoad: false)

        // 恰好 32 字符可通过
        let exact32 = String(repeating: "中", count: 32)
        let res32 = store.addHotwordInput(exact32)
        XCTAssertEqual(res32.addedCount, 1)

        // 33 字符被拒绝
        let over33 = String(repeating: "文", count: 33)
        let res33 = store.addHotwordInput(over33)
        XCTAssertEqual(res33.addedCount, 0)
        XCTAssertEqual(res33.tooLongCount, 1)
        XCTAssertTrue(store.validationMessage?.contains("32") ?? false)
        XCTAssertEqual(store.hotwords.count, 1)

        // 填满至 200 条上限
        let remaining = (2...HotwordStore.maxHotwordCount).map { "热词条目_\($0)" }.joined(separator: "\n")
        let batchFill = store.pasteBatch(remaining)
        XCTAssertEqual(batchFill.addedCount, HotwordStore.maxHotwordCount - 1)
        XCTAssertEqual(store.hotwords.count, HotwordStore.maxHotwordCount)

        // 第 201 条超出上限提示，不写库
        let overLimit = store.addHotwordInput("第201个热词")
        XCTAssertEqual(overLimit.addedCount, 0)
        XCTAssertEqual(overLimit.limitExceededCount, 1)
        XCTAssertTrue(store.validationMessage?.contains("200") ?? false)
        XCTAssertEqual(store.hotwords.count, HotwordStore.maxHotwordCount)

        await store.flushPendingWrites()
        let dbCount = try db.repository.fetchHotwords().count
        XCTAssertEqual(dbCount, HotwordStore.maxHotwordCount)
    }

    // MARK: - 4. 批量粘贴拆分（换行 / 逗号 / 顿号）

    func testBatchPasteSplittingAndDeduplication() async throws {
        let db = try ScribeDatabase.inMemory()
        let store = HotwordStore(repository: db.repository, autoLoad: false)

        let rawPaste = """
        腾讯会议, Zoom，Teams、飞书妙记
        zoom
        ScribeASR、  OpenCC  ,
        """
        let result = store.pasteBatch(rawPaste, weight: 2.0)
        XCTAssertEqual(result.addedCount, 6)
        XCTAssertEqual(result.duplicateCount, 1, "批次内的 'zoom' 应与 'Zoom' 大小写不敏感去重")
        XCTAssertEqual(store.hotwords.count, 6)
        XCTAssertTrue(store.hotwords.allSatisfy { abs($0.weight - 2.0) < 1e-9 })

        await store.flushPendingWrites()
        let persisted = try db.repository.fetchHotwords()
        XCTAssertEqual(persisted.count, 6)
    }

    // MARK: - 5. 快照排序稳定（按 weight 降序、同权重按字母序）

    func testSessionConfigurationSnapshotStableOrdering() async throws {
        let db = try ScribeDatabase.inMemory()
        let settingsStore = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )

        settingsStore.hotwordStore.addHotwordInput("Zeta", weight: 1.5)
        settingsStore.hotwordStore.addHotwordInput("Alpha", weight: 1.5)
        settingsStore.hotwordStore.addHotwordInput("Beta", weight: 2.5)
        settingsStore.hotwordStore.addHotwordInput("Gamma", weight: 1.0)
        settingsStore.hotwordStore.addHotwordInput("Delta", weight: 1.5)

        let snapshot = settingsStore.makeSessionConfiguration()
        XCTAssertEqual(
            snapshot.hotwords,
            [
                WeightedHotword(word: "Beta", weight: 2.5),
                WeightedHotword(word: "Alpha", weight: 1.5),
                WeightedHotword(word: "Delta", weight: 1.5),
                WeightedHotword(word: "Zeta", weight: 1.5),
                WeightedHotword(word: "Gamma", weight: 1.0)
            ]
        )
    }

    // MARK: - 6. makeSessionManager 生成的 WhisperEngine options.weightedHotwords 与快照一致，空热词时为 []

    func testMakeSessionManagerPopulatesWhisperHotwordsAndPreservesFactoryOptions() async throws {
        // (a) 非空热词快照
        let configuredHotwords: [WeightedHotword] = [
            WeightedHotword(word: "Scribe", weight: 2.5),
            WeightedHotword(word: "CoreML", weight: 1.5),
            WeightedHotword(word: "WhisperKit", weight: 1.5)
        ]
        let snapshotWithHotwords = SessionConfigurationSnapshot(
            enginePreference: .whisper,
            whisperModelName: "openai_whisper-base",
            enableInterimResults: true,
            enableScriptNormalization: false,
            localeIdentifier: "zh-CN",
            hotwords: configuredHotwords
        )

        let collector = BuiltTranscriberCollector()
        let (_, decision) = try await AppModel.makeSessionManager(
            using: snapshotWithHotwords,
            environment: StubASREnvironment(macOSMajorVersion: 15),
            onTranscriberBuilt: { transcriber in
                collector.append(transcriber)
            }
        )

        XCTAssertEqual(decision.selectedEngine, .whisper)
        XCTAssertEqual(decision.configuredHotwordsCount, 3)
        XCTAssertNil(decision.hotwordsEffectNote)

        let built = collector.all
        XCTAssertEqual(built.count, 2)
        for transcriber in built {
            let whisper = try XCTUnwrap(transcriber as? WhisperEngine)
            XCTAssertEqual(whisper.config.hotwords, ["Scribe", "CoreML", "WhisperKit"])
            XCTAssertEqual(whisper.options.weightedHotwords, configuredHotwords)
            XCTAssertEqual(whisper.options.maxPromptTokens, 64)
            XCTAssertTrue(whisper.options.enableInterimResults)
            XCTAssertEqual(whisper.options.enableScriptNormalization, false)
            XCTAssertEqual(whisper.modelName, "openai_whisper-base")
        }

        // (b) 空热词快照：ASRConfig.hotwords 为 [] 且 weightedHotwords 为空
        let emptyCollector = BuiltTranscriberCollector()
        let emptySnapshot = SessionConfigurationSnapshot(
            enginePreference: .whisper,
            hotwords: []
        )
        let (_, emptyDecision) = try await AppModel.makeSessionManager(
            using: emptySnapshot,
            environment: StubASREnvironment(macOSMajorVersion: 15),
            onTranscriberBuilt: { transcriber in
                emptyCollector.append(transcriber)
            }
        )
        XCTAssertEqual(emptyDecision.configuredHotwordsCount, 0)
        XCTAssertEqual(emptyCollector.all.count, 2)
        for transcriber in emptyCollector.all {
            let whisper = try XCTUnwrap(transcriber as? WhisperEngine)
            XCTAssertEqual(whisper.config.hotwords, [])
            XCTAssertEqual(whisper.options.weightedHotwords, [])
        }
    }

    // MARK: - 7. Apple 引擎时提示可见（按 ASRFactory.defaultEngine 判断 + lastASRDecision.hotwordsEffectNote）

    func testAppleSpeechEngineHotwordNoticeVisibilityAndDecisionNote() async throws {
        let db = try ScribeDatabase.inMemory()

        // 1. macOS 15 下 auto 默认使用 Whisper，不显示 Apple Speech 提示
        let store15 = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            macOSMajorVersion: 15,
            autoLoad: false,
            observeDeviceNotifications: false
        )
        XCTAssertEqual(store15.enginePreference, .auto)
        XCTAssertFalse(store15.isEffectiveEngineAppleSpeech)

        // 2. macOS 26 下 auto 按 ASRFactory.defaultEngine 选用 Apple Speech，提示可见
        let store26 = SettingsStore(
            repository: db.repository,
            keychain: InMemoryKeychainStore(),
            macOSMajorVersion: 26,
            autoLoad: false,
            observeDeviceNotifications: false
        )
        XCTAssertEqual(store26.enginePreference, .auto)
        XCTAssertTrue(store26.isEffectiveEngineAppleSpeech, "macOS 26 自动模式默认选用 Apple Speech，应显示热词仅对 Whisper 生效提示")

        // 显式切为 Whisper 时提示隐藏
        store26.enginePreference = .whisper
        XCTAssertFalse(store26.isEffectiveEngineAppleSpeech)

        // 显式切为 Apple Speech 时提示可见
        store26.enginePreference = .appleSpeech
        XCTAssertTrue(store26.isEffectiveEngineAppleSpeech)

        // 3. 验证选用 Apple Speech 且配置了热词时，ASRFactoryDecision.hotwordsEffectNote 非 nil
        let appleDecision = ASRFactoryDecision(
            requestedEngine: .appleSpeech,
            selectedEngine: .appleSpeech,
            isFallback: false,
            reason: .explicitSelection,
            configuredHotwordsCount: 3
        )
        XCTAssertNotNil(appleDecision.hotwordsEffectNote)
        XCTAssertTrue(appleDecision.hotwordsEffectNote?.contains("3") ?? false)
    }

    private func hotwordStoreHasWarning(_ store: HotwordStore) -> Bool {
        store.isValidationWarning && (store.validationMessage != nil)
    }
}
