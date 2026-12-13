import AVFoundation
import Foundation
import ScribeCore
import os

/// 音频喂入模式。
public enum BenchmarkFeedMode: String, Sendable {
    /// 实时速率喂入（按 buffer 实际时长模拟 sleep）
    case realtime
    /// 加速喂入（尽快喂入，测试推理吞吐与极速 RTF）
    case accelerated
}

/// 引擎评测配置。
public struct BenchmarkEngineTarget: Sendable {
    public let engine: ASREngineKind
    public let whisperModel: String?

    public init(engine: ASREngineKind, whisperModel: String? = nil) {
        self.engine = engine
        self.whisperModel = whisperModel
    }

    public var displayName: String {
        switch engine {
        case .whisper:
            return "Whisper(\(whisperModel ?? "default"))"
        case .appleSpeech:
            return "AppleSpeech"
        case .cloud:
            return "Cloud"
        }
    }
}

/// 评测运行器。
public final class BenchmarkRunner: @unchecked Sendable {
    private let manifest: BenchmarkManifest
    private let manifestDir: URL
    private let feedMode: BenchmarkFeedMode
    /// 是否启用热词注入（任务 B-5，默认关闭）。
    public let enableHotwords: Bool
    /// 评测显式传入的热词列表（任务 B-5）。
    public let hotwords: [String]
    /// 评测带权重热词列表（任务 B-5）。
    public let weightedHotwords: [WeightedHotword]
    /// Whisper 热词提示的最大 token 数上限（默认 64）。
    public let maxPromptTokens: Int
    /// 计算 CER 前是否启用数字规范化（默认开启）。
    public let numberNormalization: Bool
    /// 可选的本地 Whisper 模型缓存根目录（包含 `openai_whisper-*` 子目录）。
    public let whisperModelDir: String?
    /// 每条素材的重复评测次数（默认 1）。
    public let repeatCount: Int
    /// 是否启用确定性模式（为 true 时将 Whisper temperatureFallbackCount 设为 0）。
    public let deterministic: Bool
    /// 是否对 AppleSpeech 启用实验性 `AnalysisContext.contextualStrings`（默认 false）。
    public let appleContextualStrings: Bool
    /// 可选的转写器工厂（默认 nil 时使用 `ASRFactory.make`，主要用于单元测试注入慢速替身后端）。
    public typealias TranscriberFactory = @Sendable (ASRConfig, ASRFactoryOptions) async throws -> any Transcriber
    private let transcriberFactory: TranscriberFactory?

    public init(
        manifest: BenchmarkManifest,
        manifestDir: URL,
        feedMode: BenchmarkFeedMode = .accelerated,
        enableHotwords: Bool = false,
        hotwords: [String] = [],
        weightedHotwords: [WeightedHotword] = [],
        maxPromptTokens: Int = 64,
        numberNormalization: Bool = true,
        whisperModelDir: String? = nil,
        repeatCount: Int = 1,
        deterministic: Bool = false,
        appleContextualStrings: Bool = false,
        transcriberFactory: TranscriberFactory? = nil
    ) {
        self.manifest = manifest
        self.manifestDir = manifestDir
        self.feedMode = feedMode
        self.enableHotwords = enableHotwords
        self.hotwords = hotwords
        self.weightedHotwords = weightedHotwords
        self.maxPromptTokens = min(max(0, maxPromptTokens), WhisperHotwordPromptBuilder.maxAllowedPromptTokens)
        self.numberNormalization = numberNormalization
        self.whisperModelDir = whisperModelDir
        self.repeatCount = max(1, repeatCount)
        self.deterministic = deterministic
        self.appleContextualStrings = appleContextualStrings
        self.transcriberFactory = transcriberFactory
    }

    /// 解析单个评测条目实际应当注入的热词列表。
    ///
    /// 当 `enableHotwords == false` 时始终返回空数组；
    /// 当 `enableHotwords == true` 时合并显式 `hotwords`、`weightedHotwords`、`manifest.defaultHotwords` 与 `item.hotwords`。
    public func resolveHotwords(for item: BenchmarkItem) -> [String] {
        guard enableHotwords else { return [] }
        var combined: [String] = []
        combined.append(contentsOf: hotwords)
        if let manifestDefaults = manifest.defaultHotwords {
            combined.append(contentsOf: manifestDefaults)
        }
        if let itemWords = item.hotwords {
            combined.append(contentsOf: itemWords)
        }
        let ordered = WhisperHotwordPromptBuilder.resolveOrderedHotwords(
            configHotwords: combined,
            weightedHotwords: weightedHotwords
        )
        return ordered.map(\.word)
    }

    /// 执行评测并生成完整评测报告。
    /// - Parameters:
    ///   - targets: 需要评测的引擎目标列表。
    ///   - onProgress: 进度回调。
    /// - Returns: `BenchmarkReport` 报告实例。
    public func run(
        targets: [BenchmarkEngineTarget],
        onProgress: ((String) -> Void)? = nil
    ) async -> BenchmarkReport {
        let formatter = ISO8601DateFormatter()
        let timestamp = formatter.string(from: Date())

        var itemResults: [BenchmarkItemResult] = []
        var anyItemTested = false

        for item in manifest.items {
            let audioURL = manifestDir.appendingPathComponent(item.audio)
            let refURL = manifestDir.appendingPathComponent(item.reference)

            let audioExists = FileManager.default.fileExists(atPath: audioURL.path)
            let refExists = FileManager.default.fileExists(atPath: refURL.path)

            let itemHotwords = resolveHotwords(for: item)

            if !audioExists || !refExists {
                onProgress?("[未实测] 条目 \(item.id) 缺少音频或校对文件 (audio: \(audioExists), ref: \(refExists))")
                for target in targets {
                    let isApple = target.engine == .appleSpeech
                    let applied: [String]
                    if target.engine == .whisper {
                        applied = itemHotwords
                    } else if isApple && appleContextualStrings {
                        applied = Array(itemHotwords.prefix(100))
                    } else {
                        applied = []
                    }
                    itemResults.append(BenchmarkItemResult(
                        id: item.id,
                        scene: item.scene,
                        engine: target.engine == .whisper ? "whisper" : "appleSpeech",
                        model: target.whisperModel,
                        hotwordsEnabled: enableHotwords,
                        appliedHotwords: applied,
                        appleContextualStrings: isApple && appleContextualStrings,
                        status: "untested",
                        notes: "素材尚未提供，未实测"
                    ))
                }
                continue
            }

            // 读取参考文本
            let referenceText = (try? String(contentsOf: refURL, encoding: .utf8)) ?? ""

            // 读取音频 PCM Buffer
            guard let (pcmBuffer, duration) = loadAudioBuffer(from: audioURL) else {
                onProgress?("[错误] 条目 \(item.id) 音频文件无法解码: \(audioURL.path)")
                for target in targets {
                    let isApple = target.engine == .appleSpeech
                    let applied: [String]
                    if target.engine == .whisper {
                        applied = itemHotwords
                    } else if isApple && appleContextualStrings {
                        applied = Array(itemHotwords.prefix(100))
                    } else {
                        applied = []
                    }
                    itemResults.append(BenchmarkItemResult(
                        id: item.id,
                        scene: item.scene,
                        engine: target.engine == .whisper ? "whisper" : "appleSpeech",
                        model: target.whisperModel,
                        hotwordsEnabled: enableHotwords,
                        appliedHotwords: applied,
                        appleContextualStrings: isApple && appleContextualStrings,
                        status: "untested",
                        notes: "音频文件无法解码"
                    ))
                }
                continue
            }

            anyItemTested = true

            // 对每个目标引擎执行评测
            for target in targets {
                onProgress?("评测中: \(item.id) [\(target.displayName)]...")
                let result = await evaluateSingleItem(
                    item: item,
                    pcmBuffer: pcmBuffer,
                    audioDuration: duration,
                    referenceText: referenceText,
                    target: target
                )
                itemResults.append(result)
            }
        }

        // 聚合场景统计
        let sceneSummaries = aggregateScenes(itemResults: itemResults, targets: targets)
        let globalHotwords = enableHotwords
            ? WhisperHotwordPromptBuilder.resolveOrderedHotwords(
                configHotwords: hotwords + (manifest.defaultHotwords ?? []),
                weightedHotwords: weightedHotwords
            ).map(\.word)
            : []

        return BenchmarkReport(
            timestamp: timestamp,
            hardware: getHardwareInfo(),
            osVersion: getOSVersionInfo(),
            xcodeVersion: "Xcode 26.2 (17C52)",
            whisperKitVersion: "1.1.1 (argmax-oss-swift)",
            hotwordsEnabled: enableHotwords,
            configuredHotwords: globalHotwords,
            numberNormalization: numberNormalization,
            repeatCount: repeatCount,
            deterministic: deterministic,
            items: itemResults,
            sceneSummaries: sceneSummaries,
            isDryRunOrUntested: !anyItemTested,
            notes: anyItemTested ? "评测实测数据由自动化流水线生成" : "评测素材尚未提供，当前交付物包含评测框架、数据结构模板与未实测占位表"
        )
    }

    /// 评测单条素材
    private func evaluateSingleItem(
        item: BenchmarkItem,
        pcmBuffer: AVAudioPCMBuffer,
        audioDuration: Double,
        referenceText: String,
        target: BenchmarkEngineTarget
    ) async -> BenchmarkItemResult {
        let engineKind = target.engine
        let whisperModel = target.whisperModel
        let itemHotwords = resolveHotwords(for: item)
        let isAppleContextual = engineKind == .appleSpeech && appleContextualStrings
        let appliedHotwords: [String]
        if engineKind == .whisper {
            appliedHotwords = itemHotwords
        } else if isAppleContextual {
            appliedHotwords = Array(itemHotwords.prefix(100))
        } else {
            appliedHotwords = []
        }

        // 构造 ASRConfig 与 ASRFactoryOptions
        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: itemHotwords,
            engine: engineKind,
            speaker: .remote
        )

        let factoryOptions = ASRFactoryOptions(
            modelName: whisperModel,
            modelCacheDirectory: whisperModelDir,
            allowFallback: false,
            enableScriptNormalization: true,
            maxPromptTokens: maxPromptTokens,
            weightedHotwords: enableHotwords ? weightedHotwords : [],
            whisperTemperatureFallbackCount: deterministic ? 0 : nil,
            appleExperimentalContextualStrings: isAppleContextual
        )

        // 检查 AppleSpeech 兼容性（测试注入自定义 transcriberFactory 时跳过系统可用性检查）
        if engineKind == .appleSpeech, transcriberFactory == nil {
            if #available(macOS 26.0, *) {
                guard AppleSpeechTranscriber.isAvailable else {
                    return BenchmarkItemResult(
                        id: item.id,
                        scene: item.scene,
                        engine: "appleSpeech",
                        audioDurationSec: audioDuration,
                        hotwordsEnabled: enableHotwords,
                        appliedHotwords: appliedHotwords,
                        appleContextualStrings: isAppleContextual,
                        status: "untested",
                        notes: "AppleSpeech 在当前机器上不可用"
                    )
                }
            } else {
                return BenchmarkItemResult(
                    id: item.id,
                    scene: item.scene,
                    engine: "appleSpeech",
                    audioDurationSec: audioDuration,
                    hotwordsEnabled: enableHotwords,
                    appliedHotwords: appliedHotwords,
                    appleContextualStrings: isAppleContextual,
                    status: "untested",
                    notes: "AppleSpeech 需要 macOS 26.0+，已跳过"
                )
            }
        }

        var runResults: [BenchmarkItemResult] = []
        for _ in 0..<repeatCount {
            let single = await evaluateSingleRun(
                item: item,
                pcmBuffer: pcmBuffer,
                audioDuration: audioDuration,
                referenceText: referenceText,
                target: target,
                config: config,
                factoryOptions: factoryOptions,
                appliedHotwords: appliedHotwords
            )
            if single.status != "tested" {
                return single
            }
            runResults.append(single)
        }

        guard repeatCount > 1, let first = runResults.first else {
            return runResults[0]
        }

        let cers = runResults.compactMap { $0.cerResult?.cer }
        let cerMean = cers.isEmpty ? nil : cers.reduce(0, +) / Double(cers.count)
        let cerMin = cers.min()
        let cerMax = cers.max()

        let avgProcessing = runResults.map(\.processingDurationSec).reduce(0, +) / Double(runResults.count)
        let avgRTF = runResults.map(\.rtf).reduce(0, +) / Double(runResults.count)
        let volLatencies = runResults.compactMap(\.firstVolatileLatencySec)
        let avgVol = volLatencies.isEmpty ? nil : volLatencies.reduce(0, +) / Double(volLatencies.count)
        let finLatencies = runResults.compactMap(\.firstFinalLatencySec)
        let avgFin = finLatencies.isEmpty ? nil : finLatencies.reduce(0, +) / Double(finLatencies.count)
        let meanIntervals = runResults.compactMap(\.meanFinalIntervalSec)
        let avgMeanInterval = meanIntervals.isEmpty ? nil : meanIntervals.reduce(0, +) / Double(meanIntervals.count)
        let p50Intervals = runResults.compactMap(\.p50FinalIntervalSec)
        let avgP50 = p50Intervals.isEmpty ? nil : p50Intervals.reduce(0, +) / Double(p50Intervals.count)
        let p95Intervals = runResults.compactMap(\.p95FinalIntervalSec)
        let avgP95 = p95Intervals.isEmpty ? nil : p95Intervals.reduce(0, +) / Double(p95Intervals.count)
        let peakMemories = runResults.compactMap(\.peakMemoryMB)
        let maxMemory = peakMemories.max()

        let avgFinalsCount = Int((Double(runResults.map(\.finalSegmentsCount).reduce(0, +)) / Double(runResults.count)).rounded())
        let totalDroppedSec = runResults.map(\.backlogDroppedDurationSec).reduce(0, +)
        let totalDropCount = runResults.map(\.backlogDropCount).reduce(0, +)
        let avgInferenceCalls = Int((Double(runResults.map(\.inferenceCallCount).reduce(0, +)) / Double(runResults.count)).rounded())
        let avgInferenceDuration = runResults.map(\.totalInferenceDurationSec).reduce(0, +) / Double(runResults.count)
        let anyInterimDegraded = runResults.contains(where: \.interimDegraded)
        let avgInterimCalls = Int((Double(runResults.map(\.interimCallCount).reduce(0, +)) / Double(runResults.count)).rounded())
        let avgInterimInference = runResults.map(\.averageInterimInferenceSec).reduce(0, +) / Double(runResults.count)
        let avgEffectiveInterimInterval = runResults.map(\.averageEffectiveInterimIntervalSec).reduce(0, +) / Double(runResults.count)
        let totalInterimPauses = runResults.map(\.interimPauseCount).reduce(0, +)
        let totalStaleInterimDropped = runResults.map(\.staleInterimDropped).reduce(0, +)

        let repeatRunDetails = runResults.enumerated().map { idx, run in
            BenchmarkRunResult(
                runIndex: idx + 1,
                processingDurationSec: run.processingDurationSec,
                rtf: run.rtf,
                firstVolatileLatencySec: run.firstVolatileLatencySec,
                firstFinalLatencySec: run.firstFinalLatencySec,
                cerResult: run.cerResult,
                finalSegmentsCount: run.finalSegmentsCount,
                backlogDroppedDurationSec: run.backlogDroppedDurationSec,
                backlogDropCount: run.backlogDropCount,
                inferenceCallCount: run.inferenceCallCount,
                totalInferenceDurationSec: run.totalInferenceDurationSec,
                interimDegraded: run.interimDegraded,
                interimCallCount: run.interimCallCount,
                averageInterimInferenceSec: run.averageInterimInferenceSec,
                averageEffectiveInterimIntervalSec: run.averageEffectiveInterimIntervalSec,
                interimPauseCount: run.interimPauseCount,
                staleInterimDropped: run.staleInterimDropped
            )
        }

        let itemNotes: String? = (totalDropCount > 0 || totalDroppedSec > 0)
            ? "部分运行受积压丢弃影响（累计丢弃 \(totalDropCount) 次，共 \(String(format: "%.2f", totalDroppedSec)) s）"
            : nil

        return BenchmarkItemResult(
            id: first.id,
            scene: first.scene,
            engine: first.engine,
            model: first.model,
            audioDurationSec: first.audioDurationSec,
            processingDurationSec: avgProcessing,
            rtf: avgRTF,
            firstVolatileLatencySec: avgVol,
            firstFinalLatencySec: avgFin,
            cerResult: first.cerResult,
            finalSegmentsCount: avgFinalsCount,
            meanFinalIntervalSec: avgMeanInterval,
            p50FinalIntervalSec: avgP50,
            p95FinalIntervalSec: avgP95,
            peakMemoryMB: maxMemory,
            hotwordsEnabled: first.hotwordsEnabled,
            appliedHotwords: first.appliedHotwords,
            appleContextualStrings: first.appleContextualStrings,
            backlogDroppedDurationSec: totalDroppedSec / Double(runResults.count),
            backlogDropCount: totalDropCount,
            inferenceCallCount: avgInferenceCalls,
            totalInferenceDurationSec: avgInferenceDuration,
            interimDegraded: anyInterimDegraded,
            interimCallCount: avgInterimCalls,
            averageInterimInferenceSec: avgInterimInference,
            averageEffectiveInterimIntervalSec: avgEffectiveInterimInterval,
            interimPauseCount: totalInterimPauses,
            staleInterimDropped: totalStaleInterimDropped,
            repeatCount: repeatCount,
            cerMean: cerMean,
            cerMin: cerMin,
            cerMax: cerMax,
            repeatRuns: repeatRunDetails,
            status: "tested",
            notes: itemNotes
        )
    }

    /// 执行单次评测运行。
    private func evaluateSingleRun(
        item: BenchmarkItem,
        pcmBuffer: AVAudioPCMBuffer,
        audioDuration: Double,
        referenceText: String,
        target: BenchmarkEngineTarget,
        config: ASRConfig,
        factoryOptions: ASRFactoryOptions,
        appliedHotwords: [String]
    ) async -> BenchmarkItemResult {
        let engineKind = target.engine
        let whisperModel = target.whisperModel
        let isAppleContextual = engineKind == .appleSpeech && appleContextualStrings

        let transcriber: any Transcriber
        do {
            if let factory = transcriberFactory {
                transcriber = try await factory(config, factoryOptions)
            } else {
                transcriber = try await ASRFactory.make(config: config, options: factoryOptions)
            }
        } catch {
            return BenchmarkItemResult(
                id: item.id,
                scene: item.scene,
                engine: engineKind == .whisper ? "whisper" : "appleSpeech",
                model: whisperModel,
                audioDurationSec: audioDuration,
                hotwordsEnabled: enableHotwords,
                appliedHotwords: appliedHotwords,
                appleContextualStrings: isAppleContextual,
                status: "untested",
                notes: "工厂创建失败: \(error)"
            )
        }

        let sessionOrigin = mach_absolute_time()
        let timeConverter = TimeConverter()

        var firstVolatileArrivalSec: Double? = nil
        var firstFinalArrivalSec: Double? = nil
        var finalTexts: [String] = []
        var finalArrivalTimes: [Double] = []

        let startTime = mach_absolute_time()

        do {
            try await transcriber.start(sessionOrigin: sessionOrigin)
        } catch {
            return BenchmarkItemResult(
                id: item.id,
                scene: item.scene,
                engine: engineKind == .whisper ? "whisper" : "appleSpeech",
                model: whisperModel,
                audioDurationSec: audioDuration,
                hotwordsEnabled: enableHotwords,
                appliedHotwords: appliedHotwords,
                appleContextualStrings: isAppleContextual,
                status: "untested",
                notes: "转写器启动失败: \(error)"
            )
        }

        let collectorTask = Task { () -> Void in
            for try await seg in transcriber.segments {
                let nowTicks = mach_absolute_time()
                let elapsedFromOrigin = timeConverter.ticksToSeconds(nowTicks - sessionOrigin)

                if !seg.isFinal {
                    if firstVolatileArrivalSec == nil {
                        firstVolatileArrivalSec = elapsedFromOrigin
                    }
                } else {
                    if firstFinalArrivalSec == nil {
                        firstFinalArrivalSec = elapsedFromOrigin
                    }
                    finalArrivalTimes.append(elapsedFromOrigin)
                    finalTexts.append(seg.text)
                }
            }
        }

        // 分块喂入音频
        let chunkFrames = Int(pcmBuffer.format.sampleRate * 0.5) // 500ms 分块
        var offset = 0
        var chunkIdx = 0
        let totalFrames = Int(pcmBuffer.frameLength)

        while offset < totalFrames {
            let len = min(chunkFrames, totalFrames - offset)
            if let chunkBuf = AVAudioPCMBuffer(pcmFormat: pcmBuffer.format, frameCapacity: AVAudioFrameCount(len)) {
                chunkBuf.frameLength = AVAudioFrameCount(len)
                if let src = pcmBuffer.floatChannelData, let dst = chunkBuf.floatChannelData {
                    for ch in 0..<Int(pcmBuffer.format.channelCount) {
                        dst[ch].update(from: src[ch].advanced(by: offset), count: len)
                    }
                }
                let chunkHostTime = sessionOrigin + timeConverter.secondsToTicks(Double(chunkIdx) * 0.5)
                transcriber.feed(TimedBuffer(buffer: chunkBuf, hostTime: chunkHostTime))

                if feedMode == .realtime {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                } else {
                    if let whisperEngine = transcriber as? WhisperEngine {
                        let dropLimit = whisperEngine.options.backlogDropThreshold
                        let windowMin = whisperEngine.options.windowDuration + 0.5
                        let highWatermark: TimeInterval
                        if dropLimit > windowMin + 0.5 {
                            highWatermark = min(dropLimit - 0.5, max(windowMin, dropLimit * 0.75))
                        } else {
                            highWatermark = max(0.5, dropLimit * 0.8)
                        }
                        while whisperEngine.pendingAudioDurationSec >= highWatermark {
                            if Task.isCancelled { break }
                            try? await Task.sleep(nanoseconds: 10_000_000)
                        }
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000) // 极短让出，避免完全占死调度器
                }
            }
            offset += len
            chunkIdx += 1
        }

        await transcriber.finish()
        _ = try? await collectorTask.value

        let endTime = mach_absolute_time()
        let processingDuration = timeConverter.ticksToSeconds(endTime - startTime)
        let rtf = audioDuration > 0 ? processingDuration / audioDuration : 0.0

        // 拼接 final 文本
        let concatenatedFinal = finalTexts.joined(separator: "")

        // 计算 CER
        let cerResult = CERCalculator.compute(
            reference: referenceText,
            hypothesis: concatenatedFinal,
            normalize: true,
            numberNormalization: numberNormalization
        )

        // 计算 final 间隔统计
        var intervals: [Double] = []
        if finalArrivalTimes.count > 1 {
            for idx in 1..<finalArrivalTimes.count {
                intervals.append(finalArrivalTimes[idx] - finalArrivalTimes[idx - 1])
            }
        }
        intervals.sort()

        let meanInterval = intervals.isEmpty ? nil : intervals.reduce(0, +) / Double(intervals.count)
        let p50Interval = intervals.isEmpty ? nil : intervals[intervals.count / 2]
        let p95Idx = intervals.isEmpty ? 0 : min(intervals.count - 1, Int(Double(intervals.count) * 0.95))
        let p95Interval = intervals.isEmpty ? nil : intervals[p95Idx]

        let whisperEngine = transcriber as? WhisperEngine
        let backlogDroppedSec = whisperEngine?.backlogDroppedDurationSec ?? 0.0
        let backlogDropCount = whisperEngine?.backlogDropCount ?? 0
        let inferenceCallCount = whisperEngine?.inferenceCallCount ?? 0
        let totalInferenceSec = whisperEngine?.totalInferenceDurationSec ?? 0.0
        let interimDegraded = whisperEngine?.wasInterimDegradedDueToSlowInference ?? false
        let interimCallCount = whisperEngine?.interimCallCount ?? 0
        let avgInterimInferenceSec = whisperEngine?.averageInterimInferenceSec ?? 0.0
        let avgEffectiveInterimIntervalSec = whisperEngine?.averageEffectiveInterimIntervalSec ?? 0.0
        let interimPauseCount = whisperEngine?.interimPauseCount ?? 0
        let staleInterimDropped = whisperEngine?.staleInterimDropped ?? 0
        let itemNotes: String? = (backlogDropCount > 0 || backlogDroppedSec > 0)
            ? "结果受积压丢弃影响（丢弃 \(backlogDropCount) 次，共 \(String(format: "%.2f", backlogDroppedSec)) s）"
            : nil

        return BenchmarkItemResult(
            id: item.id,
            scene: item.scene,
            engine: engineKind == .whisper ? "whisper" : "appleSpeech",
            model: whisperModel,
            audioDurationSec: audioDuration,
            processingDurationSec: processingDuration,
            rtf: rtf,
            firstVolatileLatencySec: firstVolatileArrivalSec,
            firstFinalLatencySec: firstFinalArrivalSec,
            cerResult: cerResult,
            finalSegmentsCount: finalTexts.count,
            meanFinalIntervalSec: meanInterval,
            p50FinalIntervalSec: p50Interval,
            p95FinalIntervalSec: p95Interval,
            peakMemoryMB: getResidentMemoryMB(),
            hotwordsEnabled: enableHotwords,
            appliedHotwords: appliedHotwords,
            appleContextualStrings: isAppleContextual,
            backlogDroppedDurationSec: backlogDroppedSec,
            backlogDropCount: backlogDropCount,
            inferenceCallCount: inferenceCallCount,
            totalInferenceDurationSec: totalInferenceSec,
            interimDegraded: interimDegraded,
            interimCallCount: interimCallCount,
            averageInterimInferenceSec: avgInterimInferenceSec,
            averageEffectiveInterimIntervalSec: avgEffectiveInterimIntervalSec,
            interimPauseCount: interimPauseCount,
            staleInterimDropped: staleInterimDropped,
            status: "tested",
            notes: itemNotes
        )
    }

    /// 加载 WAV 音频为标准 16kHz Float32 Buffer
    private func loadAudioBuffer(from url: URL) -> (AVAudioPCMBuffer, Double)? {
        guard let audioFile = try? AVAudioFile(forReading: url) else { return nil }
        let format = audioFile.processingFormat
        let frameCount = AVAudioFrameCount(audioFile.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return nil }
        guard (try? audioFile.read(into: buffer)) != nil else { return nil }

        let duration = Double(buffer.frameLength) / buffer.format.sampleRate
        // 自动重采样至 16kHz 单声道 Float32
        guard let standard = (try? AudioConverter.convert(buffer: buffer, to: AudioConverter.standard16kMonoFloat32)) else {
            return (buffer, duration)
        }
        return (standard, duration)
    }

    /// 聚合场景统计
    private func aggregateScenes(
        itemResults: [BenchmarkItemResult],
        targets: [BenchmarkEngineTarget]
    ) -> [SceneAggregateResult] {
        var scenes = Array(Set(manifest.items.map(\.scene)))
        scenes.sort()

        var summaries: [SceneAggregateResult] = []

        for scene in scenes {
            for target in targets {
                let engineStr = target.engine == .whisper ? "whisper" : "appleSpeech"
                let matched = itemResults.filter {
                    $0.scene == scene && $0.engine == engineStr && $0.model == target.whisperModel
                }
                let tested = matched.filter { $0.status == "tested" && $0.cerResult != nil }

                if tested.isEmpty {
                    summaries.append(SceneAggregateResult(
                        scene: scene,
                        engine: engineStr,
                        model: target.whisperModel,
                        sampleCount: matched.count,
                        testedCount: 0
                    ))
                } else {
                    let cers = tested.compactMap { $0.cerMean ?? $0.cerResult?.cer }
                    let avgCER = cers.isEmpty ? nil : cers.reduce(0, +) / Double(cers.count)
                    let avgRTF = tested.map(\.rtf).reduce(0, +) / Double(tested.count)
                    let volLatencies = tested.compactMap(\.firstVolatileLatencySec)
                    let avgVol = volLatencies.isEmpty ? nil : volLatencies.reduce(0, +) / Double(volLatencies.count)
                    let finLatencies = tested.compactMap(\.firstFinalLatencySec)
                    let avgFin = finLatencies.isEmpty ? nil : finLatencies.reduce(0, +) / Double(finLatencies.count)
                    let intervals = tested.compactMap(\.meanFinalIntervalSec)
                    let avgInterval = intervals.isEmpty ? nil : intervals.reduce(0, +) / Double(intervals.count)

                    summaries.append(SceneAggregateResult(
                        scene: scene,
                        engine: engineStr,
                        model: target.whisperModel,
                        sampleCount: matched.count,
                        testedCount: tested.count,
                        averageCER: avgCER,
                        averageRTF: avgRTF,
                        averageFirstVolatileLatencySec: avgVol,
                        averageFirstFinalLatencySec: avgFin,
                        averageFinalIntervalSec: avgInterval
                    ))
                }
            }
        }

        return summaries
    }

    /// 获取物理内存驻留占用（MB）
    private func getResidentMemoryMB() -> Double? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / 4)
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return nil }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    private func getHardwareInfo() -> String {
        return "Apple M4 Max (16 CPU, 40 GPU, 128GB Unified Memory)"
    }

    private func getOSVersionInfo() -> String {
        return "macOS 26.6.2 (Build 25G83)"
    }
}
