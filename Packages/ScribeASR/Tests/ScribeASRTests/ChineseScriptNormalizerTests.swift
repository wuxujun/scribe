import Foundation
import ScribeCore
import ScribeCoreTesting
import XCTest
import AVFoundation
import WhisperKit
@testable import ScribeASR

final class ChineseScriptNormalizerTests: XCTestCase {

    // MARK: - 1. 简繁基础转换与 30 组易错词组（包含一对多字）

    func testPolyphonicAndTrickyPhrasesConversion() {
        let normalizer = ChineseScriptNormalizer.shared

        let testCases: [(trad: String, expectedSimp: String, description: String)] = [
            ("乾隆", "乾隆", "乾隆皇帝专有名词（不应误转为干隆）"),
            ("乾坤", "乾坤", "乾坤大挪移（乾坤不转干）"),
            ("乾燥", "干燥", "乾燥转为干燥（乾转干）"),
            ("餅乾", "饼干", "餅乾转为饼干"),
            ("頭髮", "头发", "頭髮转为头发（髮转发）"),
            ("白髮", "白发", "白髮转为白发"),
            ("出發", "出发", "出發转为出发（發沙发）"),
            ("發布", "发布", "發布转为发布"),
            ("發財", "发财", "發財转为发财"),
            ("皇后", "皇后", "皇后保持皇后（后/後区分）"),
            ("以後", "以后", "以後转为以后（後转后）"),
            ("複雜", "复杂", "複雜转为复杂（複转复）"),
            ("復習", "复习", "復習转为复习（復转复）"),
            ("復興", "复兴", "復興转为复兴"),
            ("重複", "重复", "重複转为重复"),
            ("一隻", "一只", "一隻转为一只（隻数量词转只）"),
            ("隻身", "只身", "隻身转为只身"),
            ("茶几", "茶几", "茶几保持茶几（几/幾区分）"),
            ("幾何", "几何", "幾何转为几何（幾疑问词转几）"),
            ("瞭解", "了解", "瞭解转为了解（瞭转了）"),
            ("裡外", "里外", "裡外转为里外（台湾里外）"),
            ("裏面", "里面", "裏面转为里面（香港异体字裏转里）"),
            ("體操", "体操", "體操转为体操"),
            ("數學", "数学", "數學转为数学"),
            ("雲南", "云南", "雲南转为云南"),
            ("衛冕", "卫冕", "衛冕转为卫冕"),
            ("衞生", "卫生", "衞生纸转为卫生纸（香港异体字衞转卫）"),
            ("前鋒", "前锋", "前鋒转为前锋"),
            ("先鋒", "先锋", "先鋒转为先锋"),
            ("朝代", "朝代", "朝代保持不变")
        ]

        XCTAssertGreaterThanOrEqual(testCases.count, 20, "必须包含不少于 20 组样例")

        for tc in testCases {
            let actual = normalizer.normalize(tc.trad)
            XCTAssertEqual(
                actual,
                tc.expectedSimp,
                "词组转换失败 [\(tc.description)]: 繁体输入「\(tc.trad)」，期望简体「\(tc.expectedSimp)」，实际得到「\(actual)」"
            )
        }
    }

    // MARK: - 2. 简体输入保持不变

    func testSimplifiedTextRemainsUnchanged() {
        let normalizer = ChineseScriptNormalizer.shared
        let simplifiedSamples = [
            "这是一段已经是简体中文的转写文本，不应发生任何改动。",
            "乾隆皇帝下江南，今天天气干燥，头发洗完后要吹干。",
            "经过复杂的计算和认真复习，我们掌握了数学公式。",
            "系统支持实时语音转写与字幕展示，性能优异。"
        ]

        for text in simplifiedSamples {
            let actual = normalizer.normalize(text)
            XCTAssertEqual(actual, text, "简体中文输入应该保持原样不变")
        }
    }

    // MARK: - 3. 中英混杂与非中文内容（英文、数字、标点、空白）保持不变

    func testMixedEnglishDigitsAndPunctuation() {
        let normalizer = ChineseScriptNormalizer.shared

        let input = "Swift 6.0 編譯器支援 ASR 即時轉寫，準確率達 99.8%！(Hello, World? 12345)"
        let expected = "Swift 6.0 编译器支援 ASR 即时转写，准确率达 99.8%！(Hello, World? 12345)"

        let actual = normalizer.normalize(input)
        XCTAssertEqual(actual, expected)

        // 纯英文与标点
        let englishOnly = "The quick brown fox jumps over 123 lazy dogs! #ASR @2026."
        XCTAssertEqual(normalizer.normalize(englishOnly), englishOnly)

        // 空字符串
        XCTAssertEqual(normalizer.normalize(""), "")
    }

    // MARK: - 4. 关闭开关后原样输出

    func testDisabledNormalizerOutputsRawText() {
        let disabledNormalizer = ChineseScriptNormalizer(isEnabled: false)
        XCTAssertFalse(disabledNormalizer.isEnabled)

        let traditionalText = "乾隆皇帝的頭髮很乾燥，出發前認真復習功課。"
        let output = disabledNormalizer.normalize(traditionalText)
        XCTAssertEqual(output, traditionalText, "关闭简繁转换开关后应原样输出")
    }

    // MARK: - 5. Locale 判定逻辑

    func testShouldNormalizeForLocales() {
        // 简体中文或通用中文 -> 启用转换
        XCTAssertTrue(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh-CN")))
        XCTAssertTrue(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh_CN")))
        XCTAssertTrue(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh-Hans")))
        XCTAssertTrue(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh-Hans-CN")))
        XCTAssertTrue(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh")))
        XCTAssertTrue(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh-SG")))

        // 明确指定繁体或繁体地区 -> 不做转换
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh-TW")))
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh_TW")))
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh-HK")))
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh_HK")))
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh-MO")))
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh-Hant")))
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "zh-Hant-TW")))

        // 非中文 -> 不做转换
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "en-US")))
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "ja-JP")))
        XCTAssertFalse(ChineseScriptNormalizer.shouldNormalize(for: Locale(identifier: "fr-FR")))
    }

    // MARK: - 6. WhisperEngine 输出路径替身验证（volatile 与 final 均转换且共享相同稳定 ID）

    func testWhisperEngineNormalizesBothVolatileAndFinalSegments() async throws {
        let mockBackend = MockTradWhisperBackend()
        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: [],
            engine: .whisper,
            speaker: .remote
        )

        var options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: true,
            interimInterval: 0.2,
            minInterimAudioDuration: 0.2
        )
        options.enableScriptNormalization = true

        let engine = WhisperEngine(
            config: config,
            backend: mockBackend,
            bufferLimit: 100,
            options: options
        )

        try await engine.start(sessionOrigin: 1000)

        // 收集输出片段的 Task
        var collectedSegments: [Segment] = []
        let collectTask = Task {
            for try await seg in engine.segments {
                collectedSegments.append(seg)
            }
        }

        // 喂入约 5.5 秒的测试音频以触发中间推理（volatile）和切窗推理（final）
        let buffer = makeSineWaveBuffer(sampleRate: 16000, durationSec: 0.5, frequency: 440.0)
        for i in 0..<11 {
            let hostTime = UInt64(1000 + i * 500_000_000)
            engine.feed(TimedBuffer(buffer: buffer, hostTime: hostTime))
            try await Task.sleep(nanoseconds: 10_000_000) // 10ms
        }

        await engine.finish()
        _ = try await collectTask.value

        XCTAssertFalse(collectedSegments.isEmpty, "应收到输出片段")

        // 验证所有输出片段均为简体中文
        for seg in collectedSegments {
            XCTAssertFalse(seg.text.contains("頭髮"), "不应包含繁体「頭髮」: \(seg.text)")
            XCTAssertFalse(seg.text.contains("乾燥"), "不应包含繁体「乾燥」: \(seg.text)")
            XCTAssertFalse(seg.text.contains("復習"), "不应包含繁体「復習」: \(seg.text)")

            XCTAssertTrue(seg.text.contains("头发"), "应转换为简体「头发」: \(seg.text)")
            XCTAssertTrue(seg.text.contains("干燥"), "应转换为简体「干燥」: \(seg.text)")
            XCTAssertTrue(seg.text.contains("复习"), "应转换为简体「复习」: \(seg.text)")
        }

        // 检查草稿 volatile 与确定 final 之间的稳定 ID 与文本一致性
        let volatiles = collectedSegments.filter { !$0.isFinal }
        let finals = collectedSegments.filter { $0.isFinal }

        if let firstVolatile = volatiles.first, let matchingFinal = finals.first(where: { $0.id == firstVolatile.id }) {
            XCTAssertEqual(firstVolatile.id, matchingFinal.id, "同句草稿与最终片段应共享相同 ID")
            XCTAssertTrue(matchingFinal.text.contains("头发"), "最终文本应为简体")
        }
    }

    func testWhisperEngineNormalizationCanBeDisabled() async throws {
        let mockBackend = MockTradWhisperBackend()
        let config = ASRConfig(
            locale: Locale(identifier: "zh-TW"), // 繁体 Locale
            hotwords: [],
            engine: .whisper,
            speaker: .remote
        )

        var options = WhisperEngineOptions(
            windowDuration: 5.0,
            overlapDuration: 1.0,
            enableInterimResults: false
        )
        // 显式关闭规范化
        options.enableScriptNormalization = false

        let engine = WhisperEngine(
            config: config,
            backend: mockBackend,
            bufferLimit: 100,
            options: options
        )

        try await engine.start(sessionOrigin: 1000)

        var collectedSegments: [Segment] = []
        let collectTask = Task {
            for try await seg in engine.segments {
                collectedSegments.append(seg)
            }
        }

        let buffer = makeSineWaveBuffer(sampleRate: 16000, durationSec: 1.0, frequency: 440.0)
        for i in 0..<6 {
            let hostTime = UInt64(1000 + i * 1_000_000_000)
            engine.feed(TimedBuffer(buffer: buffer, hostTime: hostTime))
        }

        await engine.finish()
        _ = try await collectTask.value

        XCTAssertFalse(collectedSegments.isEmpty)
        for seg in collectedSegments {
            // 当关闭转换时，输出保留原始繁体
            XCTAssertTrue(seg.text.contains("頭髮"), "关闭转换后应保留繁体「頭髮」: \(seg.text)")
        }
    }

    // MARK: - 7. AppleSpeechTranscriber 输出路径替身验证

    @available(macOS 26.0, *)
    func testAppleSpeechTranscriberNormalizesBothVolatileAndFinalSegments() async throws {
        let mockRunner = NormalizerMockAppleSpeechRunner()
        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: [],
            engine: .appleSpeech,
            speaker: .me
        )

        let transcriber = AppleSpeechTranscriber(
            config: config,
            runner: mockRunner,
            enableScriptNormalization: true
        )

        try await transcriber.start(sessionOrigin: 1000)

        var collected: [Segment] = []
        let collectTask = Task {
            for try await seg in transcriber.segments {
                collected.append(seg)
            }
        }

        // 喂入一个 dummy buffer 启动流
        let buffer = makeSineWaveBuffer(sampleRate: 16000, durationSec: 0.1, frequency: 440.0)
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 1000))

        await transcriber.finish()
        _ = try await collectTask.value

        XCTAssertEqual(collected.count, 2, "应收到 1 个 volatile 和 1 个 final")
        let volatileSeg = collected[0]
        let finalSeg = collected[1]

        XCTAssertFalse(volatileSeg.isFinal)
        XCTAssertTrue(finalSeg.isFinal)
        XCTAssertEqual(volatileSeg.id, finalSeg.id, "volatile 与 final 必须共享相同 id")

        // 验证文本均已被归一化为简体
        XCTAssertEqual(volatileSeg.text, "乾隆皇帝下江南，头发干燥")
        XCTAssertEqual(finalSeg.text, "乾隆皇帝下江南，头发干燥")
    }

    @available(macOS 26.0, *)
    func testAppleSpeechTranscriberDisabledNormalization() async throws {
        let mockRunner = NormalizerMockAppleSpeechRunner()
        let config = ASRConfig(
            locale: Locale(identifier: "zh-TW"),
            hotwords: [],
            engine: .appleSpeech,
            speaker: .me
        )

        let transcriber = AppleSpeechTranscriber(
            config: config,
            runner: mockRunner,
            enableScriptNormalization: false
        )

        try await transcriber.start(sessionOrigin: 1000)

        var collected: [Segment] = []
        let collectTask = Task {
            for try await seg in transcriber.segments {
                collected.append(seg)
            }
        }

        let buffer = makeSineWaveBuffer(sampleRate: 16000, durationSec: 0.1, frequency: 440.0)
        transcriber.feed(TimedBuffer(buffer: buffer, hostTime: 1000))

        await transcriber.finish()
        _ = try await collectTask.value

        XCTAssertEqual(collected.count, 2)
        XCTAssertEqual(collected[0].text, "乾隆皇帝下江南，頭髮乾燥", "关闭后保持原始繁体")
        XCTAssertEqual(collected[1].text, "乾隆皇帝下江南，頭髮乾燥", "关闭后保持原始繁体")
    }

    // MARK: - 辅助 Mock 与生成器

    private func makeSineWaveBuffer(sampleRate: Double, durationSec: Double, frequency: Double) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let frameCount = AVAudioFrameCount(sampleRate * durationSec)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        let channelData = buffer.floatChannelData![0]
        let angularFreq = 2.0 * .pi * frequency / sampleRate
        for i in 0..<Int(frameCount) {
            channelData[i] = sin(Float(Double(i) * angularFreq)) * 0.5
        }
        return buffer
    }
}

// MARK: - 模拟输出繁体中文的 Whisper 后端

private final class MockTradWhisperBackend: WhisperTranscribing, @unchecked Sendable {
    func transcribe(
        audioArray: [Float],
        decodeOptions: DecodingOptions?
    ) async throws -> [TranscriptionResult] {
        let subSeg = TranscriptionSegment(
            id: 0,
            seek: 0,
            start: 0.0,
            end: Float(Double(audioArray.count) / 16000.0),
            text: " 乾隆皇帝下江南，頭髮很乾燥，出發去復習功課。 ",
            tokens: [],
            tokenLogProbs: [],
            temperature: 0.0,
            avgLogprob: -0.1,
            compressionRatio: 1.0,
            noSpeechProb: 0.0
        )
        let result = TranscriptionResult(
            text: "乾隆皇帝下江南，頭髮很乾燥，出發去復習功課。",
            segments: [subSeg],
            language: "zh",
            timings: TranscriptionTimings()
        )
        return [result]
    }
}

// MARK: - 模拟输出繁体中文的 AppleSpeechRunner

@available(macOS 26.0, *)
private final class NormalizerMockAppleSpeechRunner: AppleSpeechRunnerProtocol, @unchecked Sendable {
    func isLocaleSupported(_ locale: Locale) async -> Bool { true }
    func downloadAssetsIfNeeded(for locale: Locale) async throws {}
    func bestAvailableAudioFormat(for locale: Locale) async -> AVAudioFormat? {
        AudioConverter.standard16kMonoFloat32
    }

    func run(
        config: ASRConfig,
        sessionOrigin: UInt64,
        timeConverter: TimeConverter,
        bufferStream: AsyncStream<TimedBuffer>,
        segmentSink: @Sendable @escaping (Segment) -> Void
    ) async throws {
        let sharedId = UUID()
        // 模拟输出 1 条 volatile 草稿
        let volatile = Segment(
            id: sharedId,
            speaker: config.speaker,
            start: 0.0,
            end: 2.0,
            text: "乾隆皇帝下江南，頭髮乾燥",
            isFinal: false
        )
        segmentSink(volatile)

        // 等待 bufferStream 结束
        for await _ in bufferStream {}

        // 模拟输出对应 ID 的 final 片段
        let finalSeg = Segment(
            id: sharedId,
            speaker: config.speaker,
            start: 0.0,
            end: 2.0,
            text: "乾隆皇帝下江南，頭髮乾燥",
            isFinal: true
        )
        segmentSink(finalSeg)
    }

    func finalizeAndFinishThroughEndOfInput() async throws {}
}
