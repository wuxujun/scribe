import AVFoundation
import Foundation
import ScribeCore
import ScribeCoreTesting
import WhisperKit
import XCTest
@testable import ScribeASR

final class ASRSelfCheckTests: XCTestCase {

    // MARK: - 1. engine.decision 检查项判定

    func testEvaluateEngineDecisionPassAndFallback() {
        let normalDecision = ASRFactoryDecision(
            requestedEngine: .whisper,
            selectedEngine: .whisper,
            isFallback: false,
            reason: .explicitSelection,
            configuredHotwordsCount: 2
        )
        let passItem = ASRSelfCheckEvaluator.evaluateEngineDecision(
            prefix: "whisper",
            decision: normalDecision
        )
        XCTAssertEqual(passItem.id, "whisper.engine.decision")
        XCTAssertEqual(passItem.status, .pass)
        XCTAssertEqual(passItem.value.objectValue?["selectedEngine"], .string("whisper"))
        XCTAssertEqual(passItem.value.objectValue?["isFallback"], .bool(false))
        XCTAssertEqual(passItem.value.objectValue?["hotwordsEffectNote"], .null)

        // AppleSpeech 配置热词时应记录 hotwordsEffectNote
        let appleWithHotwords = ASRFactoryDecision(
            requestedEngine: .appleSpeech,
            selectedEngine: .appleSpeech,
            isFallback: false,
            reason: .explicitSelection,
            configuredHotwordsCount: 3
        )
        let appleItem = ASRSelfCheckEvaluator.evaluateEngineDecision(
            prefix: "apple",
            decision: appleWithHotwords
        )
        XCTAssertEqual(appleItem.status, .pass)
        XCTAssertNotNil(appleItem.value.objectValue?["hotwordsEffectNote"]?.stringValue)

        // 非预期回退在 allowFallback == false 时判 fail
        let fallbackDecision = ASRFactoryDecision(
            requestedEngine: .appleSpeech,
            selectedEngine: .whisper,
            isFallback: true,
            reason: .fallbackDueToAppleSpeechUnavailable
        )
        let failItem = ASRSelfCheckEvaluator.evaluateEngineDecision(
            prefix: "apple",
            decision: fallbackDecision,
            allowFallback: false
        )
        XCTAssertEqual(failItem.status, .fail)
    }

    // MARK: - 2. output.finalCount 与 output.firstFinalLatencySec 检查项判定

    func testEvaluateOutputMetricsPassAndFail() {
        // 空输出判 fail
        let (emptyCountItem, emptyLatencyItem) = ASRSelfCheckEvaluator.evaluateOutputMetrics(
            prefix: "whisper",
            events: [],
            feedMode: .accelerated
        )
        XCTAssertEqual(emptyCountItem.id, "whisper.output.finalCount")
        XCTAssertEqual(emptyCountItem.status, .fail)
        XCTAssertEqual(emptyCountItem.value, .int(0))
        XCTAssertEqual(emptyLatencyItem.id, "whisper.output.firstFinalLatencySec")
        XCTAssertEqual(emptyLatencyItem.status, .fail)

        // 有 volatile + final 时准确记录首个 final 的喂入音频延迟与墙钟耗时
        let id1 = UUID()
        let events: [ObservedSegmentEvent] = [
            ObservedSegmentEvent(
                segment: Segment(id: id1, speaker: .remote, start: 0.0, end: 1.0, text: "草稿", isFinal: false),
                fedAudioDurationSec: 1.0,
                wallClockElapsedSec: 0.08
            ),
            ObservedSegmentEvent(
                segment: Segment(id: id1, speaker: .remote, start: 0.0, end: 2.5, text: "定稿第一句", isFinal: true),
                fedAudioDurationSec: 3.0,
                wallClockElapsedSec: 0.25
            ),
            ObservedSegmentEvent(
                segment: Segment(id: UUID(), speaker: .remote, start: 2.5, end: 5.0, text: "定稿第二句", isFinal: true),
                fedAudioDurationSec: 5.5,
                wallClockElapsedSec: 0.42
            ),
        ]
        let (countItem, latencyItem) = ASRSelfCheckEvaluator.evaluateOutputMetrics(
            prefix: "whisper",
            events: events,
            feedMode: .accelerated
        )
        XCTAssertEqual(countItem.status, .pass)
        XCTAssertEqual(countItem.value, .int(2))
        XCTAssertEqual(latencyItem.status, .pass)
        XCTAssertEqual(latencyItem.value.objectValue?["audioFedSec"], .double(3.0))
        XCTAssertEqual(latencyItem.value.objectValue?["wallClockSec"], .double(0.25))
        XCTAssertEqual(latencyItem.value.objectValue?["feedMode"], .string("accelerated"))
    }

    // MARK: - 3. timeline.monotonic 检查项判定

    func testEvaluateTimelineMonotonicPassAndFailCases() {
        // 正常单调递增
        let validSegments = [
            Segment(speaker: .remote, start: 0.0, end: 2.5, text: "第一句", isFinal: true),
            Segment(speaker: .remote, start: 2.5, end: 6.0, text: "第二句", isFinal: true),
            Segment(speaker: .remote, start: 6.2, end: 9.4, text: "第三句", isFinal: true),
        ]
        let passItem = ASRSelfCheckEvaluator.evaluateTimelineMonotonic(
            prefix: "whisper",
            segments: validSegments,
            audioDurationSec: 9.4
        )
        XCTAssertEqual(passItem.status, .pass)
        XCTAssertEqual(passItem.value.objectValue?["violationCount"], .int(0))

        // 异常 1: start 倒退 (非单调)
        let nonMonotonicSegments = [
            Segment(speaker: .remote, start: 3.0, end: 5.0, text: "第一句", isFinal: true),
            Segment(speaker: .remote, start: 2.0, end: 4.5, text: "倒退句", isFinal: true),
        ]
        let failNonMonotonic = ASRSelfCheckEvaluator.evaluateTimelineMonotonic(
            prefix: "whisper",
            segments: nonMonotonicSegments,
            audioDurationSec: 9.4
        )
        XCTAssertEqual(failNonMonotonic.status, .fail)

        // 异常 2: start >= end
        let zeroLengthSegments = [
            Segment(speaker: .remote, start: 2.0, end: 2.0, text: "零长句", isFinal: true),
        ]
        let failZeroLength = ASRSelfCheckEvaluator.evaluateTimelineMonotonic(
            prefix: "whisper",
            segments: zeroLengthSegments,
            audioDurationSec: 9.4
        )
        XCTAssertEqual(failZeroLength.status, .fail)

        // 异常 3: end 超出音频总时长
        let exceedDurationSegments = [
            Segment(speaker: .remote, start: 1.0, end: 12.0, text: "超时句", isFinal: true),
        ]
        let failExceed = ASRSelfCheckEvaluator.evaluateTimelineMonotonic(
            prefix: "whisper",
            segments: exceedDurationSegments,
            audioDurationSec: 9.4
        )
        XCTAssertEqual(failExceed.status, .fail)
    }

    // MARK: - 4. dedup.adjacentRepeat 检查项判定 (KI-1 回归)

    func testEvaluateAdjacentRepeatPassAndFail() {
        // 相邻无重复或仅有 < 4 字公共子串 -> pass
        let cleanSegments = [
            Segment(speaker: .remote, start: 0.0, end: 4.0, text: "欢迎大家参加今天的产品架构评审会议", isFinal: true),
            Segment(speaker: .remote, start: 4.0, end: 8.0, text: "接下来我们重点讨论语音转写模块的延迟", isFinal: true),
        ]
        let passItem = ASRSelfCheckEvaluator.evaluateAdjacentRepeat(
            prefix: "whisper",
            segments: cleanSegments
        )
        XCTAssertEqual(passItem.status, .pass)
        XCTAssertEqual(passItem.value.objectValue?["repeatPairCount"], .int(0))

        // KI-1 典型回归场景：「然后我们主相去」与「我们主相确认」含 4 字公共子串「我们主相」 -> fail
        let ki1Segments = [
            Segment(speaker: .remote, start: 0.0, end: 4.0, text: "今天先对齐目标，然后我们主相去", isFinal: true),
            Segment(speaker: .remote, start: 4.0, end: 8.0, text: "我们主相确认一下后续的发布计划", isFinal: true),
        ]
        let failItem = ASRSelfCheckEvaluator.evaluateAdjacentRepeat(
            prefix: "whisper",
            segments: ki1Segments
        )
        XCTAssertEqual(failItem.status, .fail)
        XCTAssertEqual(failItem.value.objectValue?["repeatPairCount"], .int(1))
        XCTAssertEqual(failItem.value.objectValue?["maxCommonSubstringLength"], .int(4))
    }

    // MARK: - 5. script.traditional 检查项判定 (B-4 回归)

    func testEvaluateTraditionalScriptPassAndFail() {
        // 全简体（含「乾隆」等规范保留词） -> pass
        let simplifiedSegments = [
            Segment(speaker: .remote, start: 0.0, end: 3.0, text: "乾隆皇帝下江南，今天天气干燥，头发洗完要吹干。", isFinal: true),
            Segment(speaker: .remote, start: 3.0, end: 6.0, text: "经过认真复习，我们掌握了数学公式。", isFinal: true),
        ]
        let passItem = ASRSelfCheckEvaluator.evaluateTraditionalScript(
            prefix: "whisper",
            segments: simplifiedSegments
        )
        XCTAssertEqual(passItem.status, .pass)
        XCTAssertEqual(passItem.value.objectValue?["traditionalCharCount"], .int(0))

        // 含未转换繁体字（「頭髮」「乾燥」「復習」） -> fail
        let traditionalSegments = [
            Segment(speaker: .remote, start: 0.0, end: 3.0, text: "今天頭髮很乾燥，需要認真復習。", isFinal: true),
        ]
        let failItem = ASRSelfCheckEvaluator.evaluateTraditionalScript(
            prefix: "whisper",
            segments: traditionalSegments
        )
        XCTAssertEqual(failItem.status, .fail)
        let tradCount = failItem.value.objectValue?["traditionalCharCount"]?.intValue ?? 0
        XCTAssertGreaterThan(tradCount, 0)
    }

    // MARK: - 6. volatile.idStable 检查项判定

    func testEvaluateVolatileIdStabilityPassAndFailCases() {
        let id1 = UUID()
        let id2 = UUID()
        let idRetracted = UUID()

        // 正常路径：id1 由 volatile 演进到同 id final；idRetracted 在窗口内被后续 final 时间轴覆盖撤回；id2 直接 final
        let validStream = [
            Segment(id: id1, speaker: .remote, start: 0.0, end: 1.5, text: "欢迎参加", isFinal: false),
            Segment(id: id1, speaker: .remote, start: 0.0, end: 2.8, text: "欢迎参加今天的会议", isFinal: false),
            Segment(id: id1, speaker: .remote, start: 0.0, end: 3.0, text: "欢迎参加今天的会议。", isFinal: true),
            Segment(id: idRetracted, speaker: .remote, start: 3.0, end: 4.2, text: "草稿被修正", isFinal: false),
            Segment(id: id2, speaker: .remote, start: 3.0, end: 6.0, text: "修正后的正式第二句。", isFinal: true),
        ]
        let passItem = ASRSelfCheckEvaluator.evaluateVolatileIdStability(
            prefix: "whisper",
            segments: validStream
        )
        XCTAssertEqual(passItem.status, .pass)
        XCTAssertEqual(passItem.value.objectValue?["replacedByFinalCount"], .int(1))
        XCTAssertEqual(passItem.value.objectValue?["retractedCount"], .int(1))
        XCTAssertEqual(passItem.value.objectValue?["orphanCount"], .int(0))

        // 异常路径 1：末尾遗留孤儿 volatile（未被同 id final 替换，且 start 超出所有 final 的 maxFinalEnd）
        let orphanId = UUID()
        let orphanStream = [
            Segment(id: id1, speaker: .remote, start: 0.0, end: 2.0, text: "第一句", isFinal: true),
            Segment(id: orphanId, speaker: .remote, start: 4.0, end: 5.5, text: "孤儿草稿未被处理", isFinal: false),
        ]
        let failOrphan = ASRSelfCheckEvaluator.evaluateVolatileIdStability(
            prefix: "whisper",
            segments: orphanStream
        )
        XCTAssertEqual(failOrphan.status, .fail)
        XCTAssertEqual(failOrphan.value.objectValue?["orphanCount"], .int(1))

        // 异常路径 2：某 ID 已经 final 后，又以同一 ID 输出 volatile
        let postFinalVolatileStream = [
            Segment(id: id1, speaker: .remote, start: 0.0, end: 2.0, text: "已定稿", isFinal: true),
            Segment(id: id1, speaker: .remote, start: 2.0, end: 3.0, text: "违规复用已定稿ID发草稿", isFinal: false),
        ]
        let failPostFinal = ASRSelfCheckEvaluator.evaluateVolatileIdStability(
            prefix: "whisper",
            segments: postFinalVolatileStream
        )
        XCTAssertEqual(failPostFinal.status, .fail)
        XCTAssertEqual(failPostFinal.value.objectValue?["postFinalVolatileViolations"], .int(1))
    }

    // MARK: - 7. accuracy.cer 检查项判定

    func testEvaluateAccuracyCERPassAndSkip() {
        let segments = [
            Segment(speaker: .remote, start: 0.0, end: 3.0, text: "欢迎使用语音转文字应用！", isFinal: true),
        ]

        // 未传 --reference 时应为 skip 且写明原因
        let skipItem = ASRSelfCheckEvaluator.evaluateAccuracyCER(
            prefix: "whisper",
            segments: segments,
            referenceText: nil
        )
        XCTAssertEqual(skipItem.status, .skip)
        XCTAssertTrue(skipItem.detail.contains("--reference"))

        // 提供 --reference 时计算归一化 CER，且即使 CER 较高也只记录不判 fail
        let cerZeroItem = ASRSelfCheckEvaluator.evaluateAccuracyCER(
            prefix: "whisper",
            segments: segments,
            referenceText: "欢迎使用 语音转文字应用。"
        )
        XCTAssertEqual(cerZeroItem.status, .pass)
        XCTAssertEqual(cerZeroItem.value.objectValue?["cer"], .double(0.0))

        let cerHighItem = ASRSelfCheckEvaluator.evaluateAccuracyCER(
            prefix: "whisper",
            segments: segments,
            referenceText: "完全不相同的另一段参考文本"
        )
        XCTAssertEqual(cerHighItem.status, .pass, "CER 只记录数值不判 fail")
        XCTAssertGreaterThan(cerHighItem.value.objectValue?["cer"]?.doubleValue ?? 0.0, 0.5)
    }

    // MARK: - 8. hotwords.hitRate 检查项判定

    func testEvaluateHotwordsHitRatePassAndSkip() {
        let segments = [
            Segment(speaker: .remote, start: 0.0, end: 3.0, text: "今天测试 Scribe 与 WhisperKit 的热词注入效果，Scribe 表现稳定。", isFinal: true),
        ]

        // 未传 --hotwords 时 skip
        let skipItem = ASRSelfCheckEvaluator.evaluateHotwordsHitRate(
            prefix: "whisper",
            segments: segments,
            hotwords: []
        )
        XCTAssertEqual(skipItem.status, .skip)

        // 传入 --hotwords Scribe,WhisperKit,CoreML 时统计各词出现次数
        let hitItem = ASRSelfCheckEvaluator.evaluateHotwordsHitRate(
            prefix: "whisper",
            segments: segments,
            hotwords: ["Scribe,WhisperKit,CoreML"]
        )
        XCTAssertEqual(hitItem.status, .pass)
        XCTAssertEqual(hitItem.value.objectValue?["hitWords"], .int(2))
        XCTAssertEqual(hitItem.value.objectValue?["totalHotwords"], .int(3))
        XCTAssertEqual(hitItem.value.objectValue?["totalOccurrences"], .int(3))
        let counts = hitItem.value.objectValue?["counts"]?.objectValue
        XCTAssertEqual(counts?["Scribe"], .int(2))
        XCTAssertEqual(counts?["WhisperKit"], .int(1))
        XCTAssertEqual(counts?["CoreML"], .int(0))
    }

    // MARK: - 9. ASRSelfCheckRunner 替身后端端到端自检与 JSON 报告验证

    func testRunnerEndToEndWithStubTranscriberAndReportSerialization() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-s2-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wavURL = tempDir.appendingPathComponent("sample.wav")
        let refURL = tempDir.appendingPathComponent("ref.txt")
        let reportURL = tempDir.appendingPathComponent("report.json")

        try writeSyntheticWav(to: wavURL, durationSec: 2.0, sampleRate: 16000)
        try "欢迎使用语音转文字应用，Scribe 测试通过。".write(to: refURL, atomically: true, encoding: .utf8)

        let id1 = UUID()
        let id2 = UUID()
        let stubSegments = [
            Segment(id: id1, speaker: .remote, start: 0.0, end: 0.6, text: "欢迎使用", isFinal: false),
            Segment(id: id1, speaker: .remote, start: 0.0, end: 1.0, text: "欢迎使用语音转文字应用，", isFinal: true),
            Segment(id: id2, speaker: .remote, start: 1.0, end: 1.9, text: "Scribe 测试通过。", isFinal: true),
        ]

        var factoryOptions = ASRFactoryOptions()
        factoryOptions.customWhisperBuilder = { _, _ in
            StubPlaybackTranscriber(segmentsToEmit: stubSegments)
        }
        factoryOptions.customAppleSpeechBuilder = { _, _ in
            StubPlaybackTranscriber(segmentsToEmit: stubSegments)
        }

        let mockEnv = StubSelfCheckEnvironment(
            macOSMajorVersion: 26,
            isAppleSpeechAvailable: true,
            localeSupported: true
        )

        let config = ASRSelfCheckConfiguration(
            wavPath: wavURL.path,
            referencePath: refURL.path,
            engineSelection: .both,
            modelName: "openai_whisper-tiny",
            hotwords: ["Scribe,语音"],
            reportPath: reportURL.path,
            includeTranscript: false,
            workDir: tempDir.appendingPathComponent("work").path,
            feedMode: .accelerated,
            chunkDurationSec: 0.5
        )

        let runner = ASRSelfCheckRunner(
            configuration: config,
            environment: mockEnv,
            factoryOptionsTemplate: factoryOptions
        )

        let report = try await runner.run()
        XCTAssertEqual(report.tool, "ASRDemo")
        XCTAssertEqual(report.version, 1)
        XCTAssertFalse(report.hasFailure)
        XCTAssertNil(report.transcript, "默认未开启 --include-transcript 时不应在报告中写入转写文本")
        XCTAssertEqual(report.checks.count, 18, "both 模式下每个引擎 9 项，共 18 项检查")

        for item in report.checks {
            XCTAssertEqual(item.status, .pass, "检查项 \(item.id) 应为 pass，实际为 \(item.status): \(item.detail)")
        }

        // 验证落盘 JSON 可被反序列化且结构一致
        let jsonData = try Data(contentsOf: reportURL)
        let decoded = try JSONDecoder().decode(ASRSelfCheckReport.self, from: jsonData)
        XCTAssertEqual(decoded, report)
    }

    func testRunnerSkipsAppleSpeechWhenUnavailable() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-s2-skip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wavURL = tempDir.appendingPathComponent("sample.wav")
        try writeSyntheticWav(to: wavURL, durationSec: 1.0, sampleRate: 16000)

        let mockEnv = StubSelfCheckEnvironment(
            macOSMajorVersion: 15,
            isAppleSpeechAvailable: false,
            localeSupported: false
        )

        let config = ASRSelfCheckConfiguration(
            wavPath: wavURL.path,
            engineSelection: .apple,
            workDir: tempDir.path
        )

        let runner = ASRSelfCheckRunner(
            configuration: config,
            environment: mockEnv
        )
        let report = try await runner.run()
        XCTAssertFalse(report.hasFailure)
        XCTAssertEqual(report.checks.count, 9)
        XCTAssertTrue(report.checks.allSatisfy { $0.status == .skip && !$0.detail.isEmpty })
    }

    // MARK: - 辅助工具与替身

    private func writeSyntheticWav(to url: URL, durationSec: Double, sampleRate: Double) throws {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
        let frameCount = AVAudioFrameCount(sampleRate * durationSec)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frameCount) {
                channel[i] = sin(Float(Double(i) * 2.0 * .pi * 440.0 / sampleRate)) * 0.3
            }
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
    }
}

private struct StubSelfCheckEnvironment: ASREnvironment {
    let macOSMajorVersion: Int
    let isAppleSpeechAvailable: Bool
    let localeSupported: Bool

    func isAppleSpeechLocaleSupported(_ locale: Locale) async -> Bool {
        localeSupported
    }
}

private final class StubPlaybackTranscriber: Transcriber, @unchecked Sendable {
    private let segmentsToEmit: [Segment]
    private let _stream: AsyncThrowingStream<Segment, Error>
    private let _continuation: AsyncThrowingStream<Segment, Error>.Continuation
    private let lock = NSLock()
    private var emittedCount = 0

    var segments: AsyncThrowingStream<Segment, Error> {
        _stream
    }

    init(segmentsToEmit: [Segment]) {
        self.segmentsToEmit = segmentsToEmit
        var cont: AsyncThrowingStream<Segment, Error>.Continuation!
        self._stream = AsyncThrowingStream<Segment, Error> { c in
            cont = c
        }
        self._continuation = cont
    }

    func start(sessionOrigin: UInt64) async throws {}

    func feed(_ input: TimedBuffer) {
        lock.lock()
        let nextIndex = emittedCount
        if nextIndex < segmentsToEmit.count {
            emittedCount += 1
            let seg = segmentsToEmit[nextIndex]
            lock.unlock()
            _continuation.yield(seg)
        } else {
            lock.unlock()
        }
    }

    private func drainRemaining() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let startIdx = emittedCount
        emittedCount = segmentsToEmit.count
        return startIdx
    }

    func finish() async {
        let startIdx = drainRemaining()
        if startIdx < segmentsToEmit.count {
            for idx in startIdx..<segmentsToEmit.count {
                _continuation.yield(segmentsToEmit[idx])
            }
        }
        _continuation.finish()
    }
}
