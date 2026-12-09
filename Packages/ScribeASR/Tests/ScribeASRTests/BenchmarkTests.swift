import AVFoundation
import Foundation
import ScribeCore
import WhisperKit
import XCTest
@testable import ScribeASR

final class BenchmarkTests: XCTestCase {

    // MARK: - 1. 文本归一化测试 (BenchmarkNormalizer)

    func testBenchmarkNormalizerPunctuationAndWhitespaceRemoval() {
        let input = "今天，开会 讨论【Scribe】新架构；准确率：99.8%！\n\t（请准时出席）。"
        XCTAssertEqual(
            BenchmarkNormalizer.normalize(input),
            "今天开会讨论scribe新架构准确率99.8%请准时出席"
        )
        XCTAssertEqual(
            BenchmarkNormalizer.normalize(input, numberNormalization: false),
            "今天开会讨论scribe新架构准确率998请准时出席"
        )
    }

    func testBenchmarkNormalizerFullWidthToHalfWidth() {
        let input = "ＡＰＩ ２.０ 测评，模型：ＯｐｅｎＡＩ_Ｗｈｉｓｐｅｒ！"
        XCTAssertEqual(
            BenchmarkNormalizer.normalize(input),
            "api2.0测评模型openaiwhisper"
        )
        XCTAssertEqual(
            BenchmarkNormalizer.normalize(input, numberNormalization: false),
            "api20测评模型openaiwhisper"
        )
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

    // MARK: - 5. 数字规范化与回归测试 (BenchmarkNumberNormalizer)

    func testNumberNormalizationEquivalences() {
        // 1. 中文量级单位 + 货币
        XCTAssertEqual(
            BenchmarkNormalizer.normalize("328万元"),
            BenchmarkNormalizer.normalize("3280000")
        )
        XCTAssertEqual(BenchmarkNormalizer.normalize("328万元"), "3280000")
        XCTAssertEqual(BenchmarkNormalizer.normalize("95万"), "950000")
        XCTAssertEqual(BenchmarkNormalizer.normalize("1.5亿"), "150000000")
        XCTAssertEqual(BenchmarkNormalizer.normalize("一点五亿"), "150000000")
        XCTAssertEqual(BenchmarkNormalizer.normalize("3千"), "3000")
        XCTAssertEqual(BenchmarkNormalizer.normalize("一百零五"), "105")

        // 2. 千分位
        XCTAssertEqual(
            BenchmarkNormalizer.normalize("3,280,000"),
            BenchmarkNormalizer.normalize("3280000")
        )
        XCTAssertEqual(
            BenchmarkNormalizer.normalize("3280,000"),
            BenchmarkNormalizer.normalize("3280000")
        )

        // 3. 年份逐位与日期
        XCTAssertEqual(
            BenchmarkNormalizer.normalize("二零二六年"),
            BenchmarkNormalizer.normalize("2026年")
        )
        XCTAssertEqual(
            BenchmarkNormalizer.normalize("十一月三十日"),
            BenchmarkNormalizer.normalize("11月30日")
        )

        // 4. 小数与百分号保留语义
        XCTAssertNotEqual(
            BenchmarkNormalizer.normalize("15.6%"),
            BenchmarkNormalizer.normalize("156")
        )
        XCTAssertEqual(
            BenchmarkNormalizer.normalize("百分之十五点六"),
            BenchmarkNormalizer.normalize("15.6%")
        )
        XCTAssertEqual(BenchmarkNormalizer.normalize("百分之十五点六"), "15.6%")

        // 5. 序数与货币组合
        XCTAssertEqual(
            BenchmarkNormalizer.normalize("第二笔35万元"),
            BenchmarkNormalizer.normalize("第二笔350000")
        )
        XCTAssertEqual(BenchmarkNormalizer.normalize("¥35万"), "350000")
        XCTAssertEqual(BenchmarkNormalizer.normalize("35万元"), "350000")
        XCTAssertEqual(BenchmarkNormalizer.normalize("350000元"), "350000")
    }

    func testNumberNormalizationPreservesNonNumericTextAndEmptyString() {
        XCTAssertEqual(BenchmarkNumberNormalizer.normalize(""), "")
        XCTAssertEqual(BenchmarkNormalizer.normalize(""), "")

        let nonNumericSamples = [
            "今天下午开会讨论新架构",
            "千万不要忘记带门禁卡",
            "元旦快乐祝大家身体健康",
            "一切正常没有异常情况",
            "请大家快一点完成汇报",
            "十分感谢各位的配合",
            "两个人一起负责这个模块"
        ]
        for sample in nonNumericSamples {
            XCTAssertEqual(BenchmarkNumberNormalizer.normalize(sample), sample)
            XCTAssertEqual(BenchmarkNormalizer.normalize(sample), sample)
        }
    }

    func testNumberNormalizationToggleInCERCalculatorAndReportJSON() async throws {
        let cerOn = CERCalculator.compute(reference: "328万元", hypothesis: "3280000")
        XCTAssertEqual(cerOn.cer, 0.0, accuracy: 1e-6)

        let cerOff = CERCalculator.compute(
            reference: "328万元",
            hypothesis: "3280000",
            numberNormalization: false
        )
        XCTAssertGreaterThan(cerOff.cer, 0.0)

        // BenchmarkRunner 与 BenchmarkReport 记录 numberNormalization 字段
        let json = """
        {
          "version": 1,
          "description": "数字开关测试",
          "items": []
        }
        """
        let manifest = try BenchmarkManifest.load(from: Data(json.utf8))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        let runnerDefault = BenchmarkRunner(manifest: manifest, manifestDir: tempDir)
        XCTAssertTrue(runnerDefault.numberNormalization)
        let reportDefault = await runnerDefault.run(targets: [])
        XCTAssertTrue(reportDefault.numberNormalization)

        let encoded = try JSONEncoder().encode(reportDefault)
        let decoded = try JSONDecoder().decode(BenchmarkReport.self, from: encoded)
        XCTAssertTrue(decoded.numberNormalization)

        // 历史报告 JSON 无 numberNormalization 字段时解码为 false
        let legacyJSON = """
        {
          "timestamp": "2026-12-08T05:19:47Z",
          "hardware": "Test",
          "osVersion": "macOS",
          "xcodeVersion": "Xcode",
          "whisperKitVersion": "1.1.1",
          "items": [],
          "sceneSummaries": [],
          "isDryRunOrUntested": true
        }
        """
        let legacyDecoded = try JSONDecoder().decode(BenchmarkReport.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(legacyDecoded.numberNormalization)
    }

    func testMeeting03RegressionWithEmbeddedBenchmarkReportTexts() {
        // 来自 Benchmarks/results/benchmark_report_2026-12-08T05-19-47Z.json 的 meeting-03 真实三组文本
        let reference = "今天是2026年11月30日本季度销售额达到328万元同比增长156预计下个月12月15日完成第二批交付总金额约95万元分三次付款第一笔30万元第二笔35万元第三笔30万元"
        let appleSpeechHyp = "今天是2026年十一月30号本季度销售额达到3280000同比增长156预计下个月12月15号完成第二批交付总金额950000分三次付款第一笔30000第二笔350000第三笔300000"
        let whisperBaseHyp = "今天是2026年11三十号本季度消受达到328万元同比增长156预计下个月12月15号完成第二批交付总经而95万元分3次数款第一比30第二比35万元第三比三十万元"
        let whisperTinyHyp = "今天是2020年11本技朵消息和达到328万元通比增长1556预计下个月3月15日完成第二批交付你生比生的玩笑"

        let appleOld = CERCalculator.compute(reference: reference, hypothesis: appleSpeechHyp, numberNormalization: false)
        let appleNew = CERCalculator.compute(reference: reference, hypothesis: appleSpeechHyp, numberNormalization: true)

        let baseOld = CERCalculator.compute(reference: reference, hypothesis: whisperBaseHyp, numberNormalization: false)
        let baseNew = CERCalculator.compute(reference: reference, hypothesis: whisperBaseHyp, numberNormalization: true)

        let tinyOld = CERCalculator.compute(reference: reference, hypothesis: whisperTinyHyp, numberNormalization: false)
        let tinyNew = CERCalculator.compute(reference: reference, hypothesis: whisperTinyHyp, numberNormalization: true)

        print("[meeting-03] AppleSpeech CER: old=\(appleOld.cer) new=\(appleNew.cer) (dist \(appleOld.distance)->\(appleNew.distance))")
        print("[meeting-03] WhisperBase CER: old=\(baseOld.cer) new=\(baseNew.cer) (dist \(baseOld.distance)->\(baseNew.distance))")
        print("[meeting-03] WhisperTiny CER: old=\(tinyOld.cer) new=\(tinyNew.cer) (dist \(tinyOld.distance)->\(tinyNew.distance), dels \(tinyNew.deletions))")

        // AppleSpeech CER 应由 ~27.9% 明显下降至 < 8%
        XCTAssertEqual(appleOld.cer, 24.0 / 86.0, accuracy: 1e-4)
        XCTAssertLessThan(appleNew.cer, 0.08)
        XCTAssertLessThan(appleNew.cer, appleOld.cer * 0.3)

        // Whisper base 也有改善
        XCTAssertLessThan(baseNew.cer, baseOld.cer)

        // Whisper tiny 丢失的后半段仍被计为大量删除
        XCTAssertGreaterThanOrEqual(tinyNew.deletions, 25)
    }

    // MARK: - 6. 评测背压喂入与诊断字段测试

    func testAcceleratedBackpressurePreventsBacklogDropWithSlowBackendAndRecordsDiagnostics() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("bench-backpressure-\(UUID().uuidString)")
        let audioDir = tempDir.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 生成 6.0 秒非静音 16kHz Float32 WAV（0.5s * 12 块，足以超过 3.0s 积压阈值）
        let wavURL = audioDir.appendingPathComponent("sample.wav")
        let refURL = audioDir.appendingPathComponent("sample.txt")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: true)!
        let totalFrames = AVAudioFrameCount(16000 * 6)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames)!
        buffer.frameLength = totalFrames
        if let data = buffer.floatChannelData?[0] {
            for idx in 0..<Int(totalFrames) {
                data[idx] = 0.2 * sinf(Float(idx) * 0.05)
            }
        }
        do {
            let audioFile = try AVAudioFile(forWriting: wavURL, settings: format.settings)
            try audioFile.write(from: buffer)
        }
        try "测试背压喂入不丢弃音频".write(to: refURL, atomically: true, encoding: .utf8)

        let manifestJSON = """
        {
          "version": 1,
          "description": "背压测试清单",
          "items": [
            {
              "id": "bp-01",
              "audio": "audio/sample.wav",
              "reference": "audio/sample.txt",
              "scene": "meeting"
            }
          ]
        }
        """
        let manifest = try BenchmarkManifest.load(from: Data(manifestJSON.utf8))

        // 慢速替身后端：每次推理耗时 120ms
        final class SlowMockBackend: WhisperTranscribing, @unchecked Sendable {
            func transcribe(audioArray: [Float], decodeOptions: DecodingOptions?) async throws -> [TranscriptionResult] {
                try await Task.sleep(nanoseconds: 120_000_000)
                let seg = TranscriptionSegment(id: 0, seek: 0, start: 0.0, end: 1.0, text: "测试背压")
                return [TranscriptionResult(text: "测试背压", segments: [seg], language: "zh", timings: TranscriptionTimings())]
            }
        }

        let runner = BenchmarkRunner(
            manifest: manifest,
            manifestDir: tempDir,
            feedMode: .accelerated,
            transcriberFactory: { config, _ in
                let opts = WhisperEngineOptions(
                    windowDuration: 1.5,
                    overlapDuration: 0.5,
                    backlogDropThreshold: 3.0,
                    enableInterimResults: false
                )
                return WhisperEngine(config: config, backend: SlowMockBackend(), options: opts)
            }
        )

        let report = await runner.run(targets: [BenchmarkEngineTarget(engine: .whisper, whisperModel: "mock-slow")])
        XCTAssertEqual(report.items.count, 1)
        let item = report.items[0]
        XCTAssertEqual(item.status, "tested")
        XCTAssertEqual(item.backlogDropCount, 0)
        XCTAssertEqual(item.backlogDroppedDurationSec, 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(item.inferenceCallCount, 0)
        XCTAssertGreaterThan(item.totalInferenceDurationSec, 0.1)
        XCTAssertFalse(item.interimDegraded)
        XCTAssertNil(item.notes)

        // 编码后再解码，验证诊断字段完整保留
        let encoded = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(BenchmarkReport.self, from: encoded)
        XCTAssertEqual(decoded.items[0].backlogDropCount, 0)
        XCTAssertEqual(decoded.items[0].backlogDroppedDurationSec, 0.0, accuracy: 1e-6)
        XCTAssertEqual(decoded.items[0].inferenceCallCount, item.inferenceCallCount)
        XCTAssertEqual(decoded.items[0].totalInferenceDurationSec, item.totalInferenceDurationSec, accuracy: 1e-6)
        XCTAssertFalse(decoded.items[0].interimDegraded)
    }

    func testLegacyBenchmarkItemResultDecodesDiagnosticFieldsWithDefaults() throws {
        let legacyItemJSON = """
        {
          "id": "meeting-03",
          "scene": "meeting",
          "engine": "whisper",
          "model": "openai_whisper-base",
          "audioDurationSec": 25.5,
          "processingDurationSec": 1.2,
          "rtf": 0.047,
          "finalSegmentsCount": 7,
          "hotwordsEnabled": false,
          "appliedHotwords": [],
          "status": "tested"
        }
        """
        let decoded = try JSONDecoder().decode(BenchmarkItemResult.self, from: Data(legacyItemJSON.utf8))
        XCTAssertEqual(decoded.id, "meeting-03")
        XCTAssertEqual(decoded.backlogDroppedDurationSec, 0.0)
        XCTAssertEqual(decoded.backlogDropCount, 0)
        XCTAssertEqual(decoded.inferenceCallCount, 0)
        XCTAssertEqual(decoded.totalInferenceDurationSec, 0.0)
        XCTAssertFalse(decoded.interimDegraded)
        XCTAssertEqual(decoded.repeatCount, 1)
    }

    func testBenchmarkRunnerRepeatCountComputesMeanMinMaxAndSceneMean() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-bench-repeat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = tempDir.appendingPathComponent("sample.wav")
        let refURL = tempDir.appendingPathComponent("sample.txt")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let totalFrames = AVAudioFrameCount(16000)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames)!
        buffer.frameLength = totalFrames
        do {
            let audioFile = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            try audioFile.write(from: buffer)
        }
        try "今天天气".write(to: refURL, atomically: true, encoding: .utf8)

        let manifestJSON = """
        {
          "version": 1,
          "description": "repeat test",
          "items": [
            {
              "id": "item-1",
              "audio": "sample.wav",
              "reference": "sample.txt",
              "scene": "meeting"
            }
          ]
        }
        """
        let manifest = try BenchmarkManifest.load(from: Data(manifestJSON.utf8))

        final class RunCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return count
            }
        }
        let counter = RunCounter()
        // 4 个参考字「今天天气」：
        // 第 1 次：0 错 (CER = 0.00)
        // 第 2 次：2 错 (CER = 0.50)
        // 第 3 次：4 错 (CER = 1.00)
        // 均值 = 0.50, 最小 = 0.00, 最大 = 1.00
        let runner = BenchmarkRunner(
            manifest: manifest,
            manifestDir: tempDir,
            feedMode: .accelerated,
            repeatCount: 3
        ) { config, _ in
            let idx = counter.next()
            let text: String
            switch idx {
            case 1: text = "今天天气"
            case 2: text = "今天"
            default: text = ""
            }
            return MockRunnerTranscriber(speaker: config.speaker, outputText: text)
        }

        let report = await runner.run(targets: [BenchmarkEngineTarget(engine: .whisper, whisperModel: "openai_whisper-base")])
        XCTAssertEqual(report.repeatCount, 3)
        XCTAssertFalse(report.deterministic)
        XCTAssertEqual(report.items.count, 1)

        let item = try XCTUnwrap(report.items.first)
        XCTAssertEqual(item.repeatCount, 3)
        XCTAssertEqual(item.repeatRuns?.count, 3)
        XCTAssertEqual(item.cerMean ?? -1, 0.5, accuracy: 1e-6)
        XCTAssertEqual(item.cerMin ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(item.cerMax ?? -1, 1.0, accuracy: 1e-6)
        XCTAssertEqual(item.repeatRuns?.compactMap { $0.cerResult?.cer }, [0.0, 0.5, 1.0])

        let summary = try XCTUnwrap(report.sceneSummaries.first)
        XCTAssertEqual(summary.averageCER ?? -1, 0.5, accuracy: 1e-6)
    }

    func testBenchmarkRunnerDeterministicPassesZeroTemperatureFallbackCount() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-bench-det-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = tempDir.appendingPathComponent("sample.wav")
        let refURL = tempDir.appendingPathComponent("sample.txt")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let totalFrames = AVAudioFrameCount(16000)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames)!
        buffer.frameLength = totalFrames
        do {
            let audioFile = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            try audioFile.write(from: buffer)
        }
        try "测试".write(to: refURL, atomically: true, encoding: .utf8)

        let manifestJSON = """
        {
          "version": 1,
          "description": "repeat test",
          "items": [
            {
              "id": "item-1",
              "audio": "sample.wav",
              "reference": "sample.txt",
              "scene": "meeting"
            }
          ]
        }
        """
        let manifest = try BenchmarkManifest.load(from: Data(manifestJSON.utf8))

        final class CapturedFallback: @unchecked Sendable {
            var values: [Int?] = []
        }
        let captured = CapturedFallback()

        let defaultRunner = BenchmarkRunner(
            manifest: manifest,
            manifestDir: tempDir,
            deterministic: false
        ) { config, options in
            captured.values.append(options.whisperTemperatureFallbackCount)
            return MockRunnerTranscriber(speaker: config.speaker, outputText: "测试")
        }
        let defaultReport = await defaultRunner.run(targets: [BenchmarkEngineTarget(engine: .whisper, whisperModel: "openai_whisper-base")])
        XCTAssertFalse(defaultReport.deterministic)

        let detRunner = BenchmarkRunner(
            manifest: manifest,
            manifestDir: tempDir,
            deterministic: true
        ) { config, options in
            captured.values.append(options.whisperTemperatureFallbackCount)
            return MockRunnerTranscriber(speaker: config.speaker, outputText: "测试")
        }
        let detReport = await detRunner.run(targets: [BenchmarkEngineTarget(engine: .whisper, whisperModel: "openai_whisper-base")])
        XCTAssertTrue(detReport.deterministic)

        guard captured.values.count == 2 else {
            XCTFail("Expected 2 calls, got \(captured.values.count), notes=\(defaultReport.items.first?.notes ?? "nil") / \(detReport.items.first?.notes ?? "nil")")
            return
        }
        XCTAssertNil(captured.values[0])
        XCTAssertEqual(captured.values[1], 0)
    }

    func testBenchmarkItemResultAppleContextualStringsDecodingDefaultFalse() throws {
        let legacyJSON = """
        {
          "id": "bgm-01",
          "scene": "bgm",
          "engine": "appleSpeech",
          "status": "tested"
        }
        """.data(using: .utf8)!

        let decodedLegacy = try JSONDecoder().decode(BenchmarkItemResult.self, from: legacyJSON)
        XCTAssertFalse(decodedLegacy.appleContextualStrings)

        let enabledItem = BenchmarkItemResult(
            id: "bgm-01",
            scene: "bgm",
            engine: "appleSpeech",
            hotwordsEnabled: true,
            appliedHotwords: ["提示词", "Suno"],
            appleContextualStrings: true,
            status: "tested"
        )
        let encoded = try JSONEncoder().encode(enabledItem)
        let decodedEnabled = try JSONDecoder().decode(BenchmarkItemResult.self, from: encoded)
        XCTAssertTrue(decodedEnabled.appleContextualStrings)
        XCTAssertEqual(decodedEnabled.appliedHotwords, ["提示词", "Suno"])
    }

    func testBenchmarkRunnerPassesAppleContextualStringsOption() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-bench-apple-ctx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = tempDir.appendingPathComponent("sample.wav")
        let refURL = tempDir.appendingPathComponent("sample.txt")
        try "测试文本".write(to: refURL, atomically: true, encoding: .utf8)

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        pcm.frameLength = 16_000
        do {
            let audioFile = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            try audioFile.write(from: pcm)
        }

        let manifest = BenchmarkManifest(
            version: 1,
            items: [
                BenchmarkItem(id: "bgm-01", audio: "sample.wav", reference: "sample.txt", scene: "bgm", durationSec: 0.1)
            ]
        )

        final class CapturedFlags: @unchecked Sendable {
            var values: [(ASREngineKind, Bool)] = []
        }
        let captured = CapturedFlags()

        let runner = BenchmarkRunner(
            manifest: manifest,
            manifestDir: tempDir,
            enableHotwords: true,
            hotwords: ["提示词", "Suno"],
            appleContextualStrings: true
        ) { config, options in
            captured.values.append((config.engine, options.appleExperimentalContextualStrings))
            return MockRunnerTranscriber(speaker: config.speaker, outputText: "测试文本")
        }

        let report = await runner.run(targets: [
            BenchmarkEngineTarget(engine: .appleSpeech),
            BenchmarkEngineTarget(engine: .whisper, whisperModel: "openai_whisper-base")
        ])

        XCTAssertEqual(report.items.count, 2)
        XCTAssertTrue(report.items[0].appleContextualStrings)
        XCTAssertEqual(report.items[0].appliedHotwords, ["提示词", "Suno"])
        XCTAssertFalse(report.items[1].appleContextualStrings)

        XCTAssertEqual(captured.values.count, 2)
        guard captured.values.count == 2 else {
            XCTFail("Expected 2 calls, got \(captured.values.count)")
            return
        }
        XCTAssertEqual(captured.values[0].0, .appleSpeech)
        XCTAssertTrue(captured.values[0].1)
        XCTAssertEqual(captured.values[1].0, .whisper)
        XCTAssertFalse(captured.values[1].1)
    }
}

private final class MockRunnerTranscriber: Transcriber, @unchecked Sendable {
    let segments: AsyncThrowingStream<Segment, Error>
    private let continuation: AsyncThrowingStream<Segment, Error>.Continuation
    private let speaker: Speaker
    private let outputText: String

    init(speaker: Speaker, outputText: String) {
        self.speaker = speaker
        self.outputText = outputText
        var cont: AsyncThrowingStream<Segment, Error>.Continuation!
        self.segments = AsyncThrowingStream { cont = $0 }
        self.continuation = cont
    }

    func start(sessionOrigin: UInt64) async throws {}
    func feed(_ input: TimedBuffer) {}
    func finish() async {
        if !outputText.isEmpty {
            continuation.yield(Segment(speaker: speaker, start: 0.0, end: 1.0, text: outputText, isFinal: true))
        }
        continuation.finish()
    }
}
