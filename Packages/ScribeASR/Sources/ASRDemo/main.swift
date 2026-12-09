import AVFoundation
import Foundation
import ScribeASR
import ScribeCore

@main
struct ASRDemoMain {
    static func main() async {
        let args = CommandLine.arguments

        if args.contains("--self-check") {
            let exitCode = await runSelfCheckMode(args: args)
            if exitCode != 0 {
                Foundation.exit(exitCode)
            }
            return
        }

        await runInteractiveDemoMode(args: args)
    }

    // MARK: - 自检模式 (任务 S-2)

    /// 解析命令行参数并执行 `--self-check` 自检模式。
    ///
    /// 参数：`--self-check <wav> [--reference <txt>] [--engine apple|whisper|both] [--model <名>] [--hotwords a,b,c] --report <json>`
    /// 附加统一约定参数：`[--include-transcript] [--work-dir <目录>] [--whisper-folder <目录>]`
    private static func runSelfCheckMode(args: [String]) async -> Int32 {
        var wavPath: String? = nil
        var referencePath: String? = nil
        var engineSelection: ASRSelfCheckEngineSelection = .both
        var modelName: String? = WhisperEngine.defaultModelName
        var modelFolder: String? = nil
        var hotwords: [String] = []
        var reportPath: String? = nil
        var includeTranscript = false
        var workDir = "/tmp/scribe-selfcheck-\(ProcessInfo.processInfo.processIdentifier)"
        var feedMode: BenchmarkFeedMode = .accelerated

        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--self-check":
                if i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                    i += 1
                    wavPath = args[i]
                }
            case "--reference":
                guard i + 1 < args.count else {
                    fputs("Error: --reference requires a file path argument\n", stderr)
                    return 1
                }
                i += 1
                referencePath = args[i]
            case "--engine":
                guard i + 1 < args.count else {
                    fputs("Error: --engine requires one of: apple, whisper, both\n", stderr)
                    return 1
                }
                i += 1
                let rawEngine = args[i].lowercased()
                guard let parsed = ASRSelfCheckEngineSelection(rawValue: rawEngine) else {
                    fputs("Error: Unsupported --engine value '\(args[i])' (expected apple|whisper|both)\n", stderr)
                    return 1
                }
                engineSelection = parsed
            case "--model":
                guard i + 1 < args.count else {
                    fputs("Error: --model requires a model name\n", stderr)
                    return 1
                }
                i += 1
                modelName = args[i]
            case "--whisper-folder":
                guard i + 1 < args.count else {
                    fputs("Error: --whisper-folder requires a folder path\n", stderr)
                    return 1
                }
                i += 1
                modelFolder = args[i]
            case "--hotwords":
                guard i + 1 < args.count else {
                    fputs("Error: --hotwords requires comma-separated words (e.g. a,b,c)\n", stderr)
                    return 1
                }
                i += 1
                hotwords.append(args[i])
            case "--report":
                guard i + 1 < args.count else {
                    fputs("Error: --report requires an output JSON path\n", stderr)
                    return 1
                }
                i += 1
                reportPath = args[i]
            case "--include-transcript":
                includeTranscript = true
            case "--work-dir":
                guard i + 1 < args.count else {
                    fputs("Error: --work-dir requires a directory path\n", stderr)
                    return 1
                }
                i += 1
                workDir = args[i]
            case "--realtime":
                feedMode = .realtime
            default:
                if !arg.hasPrefix("--"), wavPath == nil {
                    wavPath = arg
                }
            }
            i += 1
        }

        guard let resolvedWav = wavPath, !resolvedWav.isEmpty else {
            fputs("Error: --self-check requires a target <wav> path\n", stderr)
            return 1
        }

        let resolvedReport = reportPath ?? "\(workDir)/asr-report.json"

        let config = ASRSelfCheckConfiguration(
            wavPath: resolvedWav,
            referencePath: referencePath,
            engineSelection: engineSelection,
            modelName: modelName,
            modelFolder: modelFolder,
            hotwords: hotwords,
            reportPath: resolvedReport,
            includeTranscript: includeTranscript,
            workDir: workDir,
            feedMode: feedMode
        )

        let runner = ASRSelfCheckRunner(configuration: config)
        do {
            let report = try await runner.run()
            let passCount = report.checks.filter { $0.status == .pass }.count
            let failCount = report.checks.filter { $0.status == .fail }.count
            let skipCount = report.checks.filter { $0.status == .skip }.count
            print(
                String(
                    format: "[ASRDemo --self-check] duration=%.2fs pass=%d fail=%d skip=%d report=%@",
                    report.durationSec,
                    passCount,
                    failCount,
                    skipCount,
                    resolvedReport
                )
            )
            for item in report.checks {
                print("  - [\(item.status.rawValue.uppercased())] \(item.id): \(item.detail)")
            }
            return report.hasFailure ? 1 : 0
        } catch {
            fputs("Error running ASRDemo --self-check: \(error)\n", stderr)
            return 1
        }
    }

    // MARK: - 原有交互式演示模式 (任务 0-3)

    private static func runInteractiveDemoMode(args: [String]) async {
        print("=== Scribe ASRDemo ===")

        var wavPath = "/tmp/chinese_test.wav"
        var runWhisper = true
        var runApple = true
        var whisperModel: String? = WhisperEngine.defaultModelName
        var whisperFolder: String? = nil

        var i = 1
        while i < args.count {
            let arg = args[i]
            if arg == "--whisper-only" {
                runApple = false
            } else if arg == "--apple-only" {
                runWhisper = false
            } else if arg == "--model", i + 1 < args.count {
                i += 1
                whisperModel = args[i]
            } else if arg == "--whisper-folder", i + 1 < args.count {
                i += 1
                whisperFolder = args[i]
            } else if !arg.starts(with: "--") {
                wavPath = arg
            }
            i += 1
        }

        // 如果测试音频不存在，使用系统合成一个标准 16kHz WAV
        if !FileManager.default.fileExists(atPath: wavPath) {
            print("Target WAV not found at '\(wavPath)', generating synthetic test audio using 'say'...")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            proc.arguments = ["-v", "Tingting", "欢迎使用语音转文字应用", "-o", wavPath, "--data-format=LEI16@16000"]
            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                print("Failed to generate test audio: \(error)")
                return
            }
        }

        let fileURL = URL(fileURLWithPath: wavPath)
        print("Target audio file: \(fileURL.path)")

        guard let pcmBuffer = loadWavBuffer(from: fileURL) else {
            print("Error: Failed to read PCM buffer from \(wavPath)")
            return
        }

        let sessionOrigin = mach_absolute_time()
        let timedBuffer = TimedBuffer(buffer: pcmBuffer, hostTime: sessionOrigin)

        // 1. 测试 AppleSpeechTranscriber (macOS 26+)
        if runApple {
            print("\n--- 1. Testing AppleSpeechTranscriber ---")
            if #available(macOS 26.0, *) {
                if AppleSpeechTranscriber.isAvailable {
                    let appleConfig = ASRConfig(
                        locale: Locale(identifier: "zh_CN"),
                        engine: .appleSpeech,
                        speaker: .remote
                    )
                    let appleTranscriber = AppleSpeechTranscriber(config: appleConfig)
                    do {
                        print("Starting AppleSpeechTranscriber...")
                        try await appleTranscriber.start(sessionOrigin: sessionOrigin)
                        let appleCollector = Task {
                            var count = 0
                            for try await seg in appleTranscriber.segments {
                                count += 1
                                print(String(format: "[AppleSpeech] [%.2fs - %.2fs] (final: %@) [id:%@] %@", seg.start, seg.end, seg.isFinal ? "Y" : "N", String(seg.id.uuidString.prefix(8)), seg.text))
                            }
                            return count
                        }
                        print("Feeding audio buffer...")
                        appleTranscriber.feed(timedBuffer)
                        print("Finishing AppleSpeechTranscriber...")
                        await appleTranscriber.finish()
                        let count = try await appleCollector.value
                        print("AppleSpeech finished, total segments: \(count)")
                    } catch {
                        print("AppleSpeechTranscriber note/error: \(error)")
                    }
                } else {
                    print("AppleSpeechTranscriber is not available on this machine.")
                }
            } else {
                print("AppleSpeechTranscriber requires macOS 26.0+, skipping on macOS 15.")
            }
        }

        // 2. 测试 WhisperEngine
        if runWhisper {
            print("\n--- 2. Testing WhisperEngine ---")
            let modelToUse = whisperFolder != nil ? (whisperFolder!) : (whisperModel ?? WhisperEngine.defaultModelName)
            print("Loading WhisperEngine model: \(modelToUse)...")
            let whisperConfig = ASRConfig(
                locale: Locale(identifier: "zh-CN"),
                engine: .whisper,
                speaker: .remote
            )
            // ASRDemo 为离线音频文件测试；开启 enableInterimResults 验证 volatile 与 final 两类输出
            let audioDuration = Double(pcmBuffer.frameLength) / pcmBuffer.format.sampleRate
            let whisperOptions = WhisperEngineOptions(
                backlogDropThreshold: max(15.0, audioDuration + 10.0),
                enableInterimResults: true,
                interimInterval: 0.8,
                minInterimAudioDuration: 0.5
            )
            let whisperEngine = WhisperEngine(
                config: whisperConfig,
                modelName: whisperFolder != nil ? nil : whisperModel,
                modelFolder: whisperFolder,
                options: whisperOptions
            )
            do {
                print("Starting WhisperEngine...")
                try await whisperEngine.start(sessionOrigin: sessionOrigin)
                let whisperCollector = Task {
                    var count = 0
                    for try await seg in whisperEngine.segments {
                        count += 1
                        print(String(format: "[Whisper] [%.2fs - %.2fs] (final: %@) [id:%@] %@", seg.start, seg.end, seg.isFinal ? "Y" : "N", String(seg.id.uuidString.prefix(8)), seg.text))
                    }
                    return count
                }
                print("Feeding audio stream in 0.5s chunks...")
                let timeConverter = TimeConverter()
                let chunkFrames = Int(pcmBuffer.format.sampleRate * 0.5)
                var offset = 0
                var chunkIdx = 0
                while offset < Int(pcmBuffer.frameLength) {
                    let len = min(chunkFrames, Int(pcmBuffer.frameLength) - offset)
                    if let chunkBuf = AVAudioPCMBuffer(pcmFormat: pcmBuffer.format, frameCapacity: AVAudioFrameCount(len)) {
                        chunkBuf.frameLength = AVAudioFrameCount(len)
                        if let src = pcmBuffer.floatChannelData, let dst = chunkBuf.floatChannelData {
                            for ch in 0..<Int(pcmBuffer.format.channelCount) {
                                dst[ch].update(from: src[ch].advanced(by: offset), count: len)
                            }
                        }
                        let chunkHostTime = sessionOrigin + timeConverter.secondsToTicks(Double(chunkIdx) * 0.5)
                        whisperEngine.feed(TimedBuffer(buffer: chunkBuf, hostTime: chunkHostTime))
                        try? await Task.sleep(nanoseconds: 60_000_000)
                    }
                    offset += len
                    chunkIdx += 1
                }
                print("Finishing WhisperEngine...")
                await whisperEngine.finish()
                let count = try await whisperCollector.value
                print("Whisper finished, total segments: \(count)")
            } catch {
                print("WhisperEngine error: \(error)")
            }
        }

        print("\n=== ASRDemo Completed ===")
    }

    private static func loadWavBuffer(from url: URL) -> AVAudioPCMBuffer? {
        do {
            let audioFile = try AVAudioFile(forReading: url)
            let format = audioFile.processingFormat
            let frameCount = AVAudioFrameCount(audioFile.length)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                return nil
            }
            try audioFile.read(into: buffer)
            return buffer
        } catch {
            print("Error loading WAV: \(error)")
            return nil
        }
    }
}
