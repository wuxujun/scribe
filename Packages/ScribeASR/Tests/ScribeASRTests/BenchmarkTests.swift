import Foundation
import ScribeCore
import XCTest
@testable import ScribeASR

final class BenchmarkTests: XCTestCase {

    // MARK: - 1. 文本归一化测试 (BenchmarkNormalizer)

    func testBenchmarkNormalizerPunctuationAndWhitespaceRemoval() {
        let input = "今天，开会 讨论【Scribe】新架构；准确率：99.8%！\n\t（请准时出席）。"
        let expected = "今天开会讨论scribe新架构准确率998请准时出席"
        let actual = BenchmarkNormalizer.normalize(input)
        XCTAssertEqual(actual, expected)
    }

    func testBenchmarkNormalizerFullWidthToHalfWidth() {
        let input = "ＡＰＩ ２.０ 测评，模型：ＯｐｅｎＡＩ_Ｗｈｉｓｐｅｒ！"
        let expected = "api20测评模型openaiwhisper"
        let actual = BenchmarkNormalizer.normalize(input)
        XCTAssertEqual(actual, expected)
    }

    func testBenchmarkNormalizerTraditionalToSimplified() {
        let input = "編譯器支援實時轉寫，頭髮乾燥，出發去復習！"
        // 繁简转换 -> 简体后去标点空白
        let normalized = BenchmarkNormalizer.normalize(input)
        XCTAssertTrue(normalized.contains("编译器"))
        XCTAssertTrue(normalized.contains("头发"))
        XCTAssertTrue(normalized.contains("干燥"))
        XCTAssertTrue(normalized.contains("出发"))
        XCTAssertFalse(normalized.contains("，"))
        XCTAssertFalse(normalized.contains("！"))
    }

    func testBenchmarkNormalizerEnglishLowercased() {
        let input = "Hello World, Swift Concurrency & CoreML!"
        let expected = "helloworldswiftconcurrencycoreml"
        let actual = BenchmarkNormalizer.normalize(input)
        XCTAssertEqual(actual, expected)
    }

    func testBenchmarkNormalizerEmptyAndWhitespaceOnly() {
        XCTAssertEqual(BenchmarkNormalizer.normalize(""), "")
        XCTAssertEqual(BenchmarkNormalizer.normalize("   \t\n  \u{3000} \u{200B}"), "")
    }

    // MARK: - 2. CER 字错率计算测试 (CERCalculator)

    func testCERExactMatch() {
        let ref = "今天下午两点开会讨论新架构"
        let hyp = "今天下午两点开会讨论新架构"
        let result = CERCalculator.compute(reference: ref, hypothesis: hyp)

        XCTAssertEqual(result.cer, 0.0, accuracy: 1e-6)
        XCTAssertEqual(result.distance, 0)
        XCTAssertEqual(result.substitutions, 0)
        XCTAssertEqual(result.deletions, 0)
        XCTAssertEqual(result.insertions, 0)
        XCTAssertEqual(result.referenceLength, 13)
        XCTAssertEqual(result.hypothesisLength, 13)
    }

    func testCERWithSubstitutionsDeletionsAndInsertions() {
        // 参考文本: "北京大学" (4字)
        // 识别文本: "北京科技大学" -> 插入 2 字 "科技"，distance = 2, CER = 2 / 4 = 0.5
        let resultIns = CERCalculator.compute(reference: "北京大学", hypothesis: "北京科技大学")
        XCTAssertEqual(resultIns.insertions, 2)
        XCTAssertEqual(resultIns.distance, 2)
        XCTAssertEqual(resultIns.cer, 0.5, accuracy: 1e-6)

        // 漏识（删除）
        // 参考文本: "人工智能" (4字)
        // 识别文本: "人工" -> 漏识 2 字，distance = 2, CER = 2 / 4 = 0.5
        let resultDel = CERCalculator.compute(reference: "人工智能", hypothesis: "人工")
        XCTAssertEqual(resultDel.deletions, 2)
        XCTAssertEqual(resultDel.cer, 0.5, accuracy: 1e-6)

        // 替换
        // 参考文本: "南京市长江大桥" (7字)
        // 识别文本: "南京市长假大桥" (江 -> 假 替换 1 字), distance = 1, CER = 1 / 7
        let resultSub = CERCalculator.compute(reference: "南京市长江大桥", hypothesis: "南京市长假大桥")
        XCTAssertEqual(resultSub.substitutions, 1)
        XCTAssertEqual(resultSub.distance, 1)
        XCTAssertEqual(resultSub.cer, 1.0 / 7.0, accuracy: 1e-6)
    }

    func testCEREdgeCasesEmptyInputs() {
        // 两个都为空
        let bothEmpty = CERCalculator.compute(reference: "", hypothesis: "")
        XCTAssertEqual(bothEmpty.cer, 0.0)
        XCTAssertEqual(bothEmpty.distance, 0)

        // 参考非空，识别为空（全部漏识，CER = 1.0）
        let hypEmpty = CERCalculator.compute(reference: "测试文本", hypothesis: "")
        XCTAssertEqual(hypEmpty.cer, 1.0)
        XCTAssertEqual(hypEmpty.deletions, 4)
        XCTAssertEqual(hypEmpty.distance, 4)

        // 参考为空，识别非空
        let refEmpty = CERCalculator.compute(reference: "", hypothesis: "测试")
        XCTAssertEqual(refEmpty.cer, 1.0)
        XCTAssertEqual(refEmpty.insertions, 2)
    }

    func testCERWithNormalizationPipeline() {
        // 参考文本含标点与全角英文字符，识别文本为繁体中文
        let ref = "今天开会讨论 ＡＰＩ 架构设计！"
        let hyp = "今天開會討論 API 架構設計。"
        let result = CERCalculator.compute(reference: ref, hypothesis: hyp, normalize: true)

        // 归一化后两者字符完全对齐（繁简统一、全半角统一、去除标点空格）
        XCTAssertEqual(result.cer, 0.0, accuracy: 1e-6)
        XCTAssertEqual(result.distance, 0)
    }

    // MARK: - 3. Manifest 解析测试 (BenchmarkManifest)

    func testManifestJSONParsing() throws {
        let json = """
        {
          "version": 1,
          "description": "评测素材清单",
          "items": [
            {
              "id": "meeting-01",
              "audio": "audio/meeting-01.wav",
              "reference": "audio/meeting-01.txt",
              "scene": "meeting",
              "notes": "2-3人讨论",
              "duration_sec": 120.5,
              "speakers": 3
            },
            {
              "id": "video-01",
              "audio": "audio/video-01.wav",
              "reference": "audio/video-01.txt",
              "scene": "video"
            }
          ]
        }
        """
        let data = json.data(using: .utf8)!
        let manifest = try BenchmarkManifest.load(from: data)

        XCTAssertEqual(manifest.version, 1)
        XCTAssertEqual(manifest.description, "评测素材清单")
        XCTAssertEqual(manifest.items.count, 2)

        let item1 = manifest.items[0]
        XCTAssertEqual(item1.id, "meeting-01")
        XCTAssertEqual(item1.audio, "audio/meeting-01.wav")
        XCTAssertEqual(item1.reference, "audio/meeting-01.txt")
        XCTAssertEqual(item1.scene, "meeting")
        XCTAssertEqual(item1.notes, "2-3人讨论")
        XCTAssertEqual(item1.durationSec, 120.5)
        XCTAssertEqual(item1.speakers, 3)

        let item2 = manifest.items[1]
        XCTAssertEqual(item2.id, "video-01")
        XCTAssertNil(item2.notes)
        XCTAssertNil(item2.durationSec)
        XCTAssertNil(item2.speakers)
    }

    func testLoadRootManifestFileIfPresent() {
        // 尝试从项目目录加载真实 manifest.json
        let candidates = [
            URL(fileURLWithPath: "Benchmarks/manifest.json"),
            URL(fileURLWithPath: "../../Benchmarks/manifest.json")
        ]
        for url in candidates {
            if FileManager.default.fileExists(atPath: url.path) {
                XCTAssertNoThrow(try {
                    let manifest = try BenchmarkManifest.load(from: url)
                    XCTAssertGreaterThanOrEqual(manifest.items.count, 10, "Benchmarks/manifest.json 至少应包含 10 条素材条目")
                    let scenes = Set(manifest.items.map(\.scene))
                    XCTAssertTrue(scenes.contains("meeting"), "必须包含 meeting 场景")
                    XCTAssertTrue(scenes.contains("video"), "必须包含 video 场景")
                    XCTAssertTrue(scenes.contains("mixed"), "必须包含 mixed 场景")
                }())
                break
            }
        }
    }

    // MARK: - 4. B-5 评测热词开关单元测试

    func testBenchmarkHotwordsSwitchOffByDefaultAndOnWhenEnabled() async throws {
        let json = """
        {
          "version": 1,
          "description": "热词开关测试清单",
          "default_hotwords": ["Scribe", "WhisperKit"],
          "items": [
            {
              "id": "names-01",
              "audio": "audio/missing-names-01.wav",
              "reference": "audio/missing-names-01.txt",
              "scene": "names",
              "hotwords": ["张伟", "CoreML"]
            }
          ]
        }
        """
        let manifest = try BenchmarkManifest.load(from: Data(json.utf8))
        XCTAssertEqual(manifest.defaultHotwords, ["Scribe", "WhisperKit"])
        XCTAssertEqual(manifest.items.first?.hotwords, ["张伟", "CoreML"])

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let targets = [
            BenchmarkEngineTarget(engine: .whisper, whisperModel: "openai_whisper-tiny"),
            BenchmarkEngineTarget(engine: .appleSpeech)
        ]

        // 1. 默认关闭热词开关：resolveHotwords 为空，report.hotwordsEnabled == false
        let runnerOff = BenchmarkRunner(
            manifest: manifest,
            manifestDir: tempDir,
            feedMode: .accelerated
        )
        XCTAssertFalse(runnerOff.enableHotwords)
        XCTAssertEqual(runnerOff.resolveHotwords(for: manifest.items[0]), [])

        let reportOff = await runnerOff.run(targets: targets)
        XCTAssertTrue(reportOff.isDryRunOrUntested)
        XCTAssertFalse(reportOff.hotwordsEnabled)
        XCTAssertEqual(reportOff.configuredHotwords, [])
        for itemResult in reportOff.items {
            XCTAssertFalse(itemResult.hotwordsEnabled)
            XCTAssertEqual(itemResult.appliedHotwords, [])
            XCTAssertEqual(itemResult.status, "untested")
        }

        // 2. 开启热词开关并附加 CLI 热词 + 权重：Whisper 目标应用合并排序后的热词，AppleSpeech 目标 appliedHotwords 为空
        let runnerOn = BenchmarkRunner(
            manifest: manifest,
            manifestDir: tempDir,
            feedMode: .accelerated,
            enableHotwords: true,
            hotwords: ["ScreenCaptureKit"],
            weightedHotwords: [WeightedHotword(word: "CoreML", weight: 5.0)],
            maxPromptTokens: 48
        )
        XCTAssertTrue(runnerOn.enableHotwords)
        let resolvedForItem = runnerOn.resolveHotwords(for: manifest.items[0])
        // CoreML (weight 5.0) 排在首位，其余按出现顺序去重保留
        XCTAssertEqual(resolvedForItem, ["CoreML", "ScreenCaptureKit", "Scribe", "WhisperKit", "张伟"])

        let reportOn = await runnerOn.run(targets: targets)
        XCTAssertTrue(reportOn.isDryRunOrUntested)
        XCTAssertTrue(reportOn.hotwordsEnabled)
        XCTAssertEqual(reportOn.configuredHotwords, ["CoreML", "ScreenCaptureKit", "Scribe", "WhisperKit"])

        let whisperItem = reportOn.items.first { $0.engine == "whisper" }
        let appleItem = reportOn.items.first { $0.engine == "appleSpeech" }
        XCTAssertEqual(whisperItem?.hotwordsEnabled, true)
        XCTAssertEqual(whisperItem?.appliedHotwords, ["CoreML", "ScreenCaptureKit", "Scribe", "WhisperKit", "张伟"])
        XCTAssertEqual(appleItem?.hotwordsEnabled, true)
        XCTAssertEqual(appleItem?.appliedHotwords, [], "AppleSpeech 不支持热词，appliedHotwords 应为空")
    }
}
