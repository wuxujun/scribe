import Foundation
import ScribeASR
import ScribeCore

@main
struct ASRBenchmarkMain {
    static func main() async {
        print("==================================================")
        print("        Scribe ASRBenchmark 评测工具 (0-4)         ")
        print("==================================================")

        let args = CommandLine.arguments

        var manifestPath = "Benchmarks/manifest.json"
        var outputDir = "Benchmarks/results"
        var selectedEngine = "all" // "whisper", "apple", "all"
        var whisperModels = ["openai_whisper-tiny", "openai_whisper-base"]
        var whisperModelDir: String? = nil
        var feedMode: BenchmarkFeedMode = .accelerated
        var enableHotwords = false
        var cliHotwords: [String] = []
        var hotwordsFilePath: String? = nil
        var maxPromptTokens = 64
        var numberNormalization = true
        var repeatCount = 1
        var deterministic = false
        var appleContextualStrings = false
        var verbose = false

        var i = 1
        while i < args.count {
            let arg = args[i]
            if arg == "--manifest", i + 1 < args.count {
                i += 1
                manifestPath = args[i]
            } else if arg == "--output", i + 1 < args.count {
                i += 1
                outputDir = args[i]
            } else if arg == "--engine", i + 1 < args.count {
                i += 1
                selectedEngine = args[i].lowercased()
            } else if arg == "--models", i + 1 < args.count {
                i += 1
                whisperModels = args[i].split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            } else if arg == "--whisper-model-dir", i + 1 < args.count {
                i += 1
                whisperModelDir = args[i]
            } else if arg == "--mode", i + 1 < args.count {
                i += 1
                if args[i].lowercased() == "realtime" {
                    feedMode = .realtime
                } else {
                    feedMode = .accelerated
                }
            } else if arg == "--enable-hotwords" {
                enableHotwords = true
            } else if arg == "--no-hotwords" {
                enableHotwords = false
            } else if arg == "--hotwords", i + 1 < args.count {
                i += 1
                enableHotwords = true
                let parsed = args[i]
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                cliHotwords.append(contentsOf: parsed)
            } else if arg == "--hotwords-file", i + 1 < args.count {
                i += 1
                enableHotwords = true
                hotwordsFilePath = args[i]
            } else if arg == "--max-prompt-tokens", i + 1 < args.count {
                i += 1
                if let val = Int(args[i]), val >= 0 {
                    if val > WhisperHotwordPromptBuilder.maxAllowedPromptTokens {
                        print("⚠️ --max-prompt-tokens=\(val) 超过上限 \(WhisperHotwordPromptBuilder.maxAllowedPromptTokens)，将按上限 \(WhisperHotwordPromptBuilder.maxAllowedPromptTokens) 执行")
                        maxPromptTokens = WhisperHotwordPromptBuilder.maxAllowedPromptTokens
                    } else {
                        maxPromptTokens = val
                    }
                }
            } else if arg == "--number-normalization" {
                numberNormalization = true
            } else if arg == "--no-number-normalization" {
                numberNormalization = false
            } else if arg == "--repeat", i + 1 < args.count {
                i += 1
                if let val = Int(args[i]), val >= 1 {
                    repeatCount = val
                }
            } else if arg == "--deterministic" {
                deterministic = true
            } else if arg == "--apple-contextual-strings" {
                appleContextualStrings = true
            } else if arg == "--verbose" {
                verbose = true
            } else if arg == "--help" || arg == "-h" {
                printUsage()
                return
            }
            i += 1
        }

        if let filePath = hotwordsFilePath {
            if let content = try? String(contentsOfFile: filePath, encoding: .utf8) {
                let lines = content
                    .components(separatedBy: .newlines)
                    .flatMap { $0.split(separator: ",") }
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                cliHotwords.append(contentsOf: lines)
            } else {
                print("[警告] 无法读取热词文件: \(filePath)")
            }
        }

        // 自动探测 manifestPath
        var resolvedManifestURL = URL(fileURLWithPath: manifestPath)
        if !FileManager.default.fileExists(atPath: resolvedManifestURL.path) {
            let fallbackURL = URL(fileURLWithPath: "../../Benchmarks/manifest.json")
            if FileManager.default.fileExists(atPath: fallbackURL.path) {
                resolvedManifestURL = fallbackURL
            }
        }

        guard FileManager.default.fileExists(atPath: resolvedManifestURL.path) else {
            print("[错误] 未找到 manifest 文件: \(resolvedManifestURL.path)")
            print("请确认 Benchmarks/manifest.json 是否存在，或使用 --manifest <path> 指定。")
            return
        }

        print("Manifest 路径: \(resolvedManifestURL.path)")
        let manifest: BenchmarkManifest
        do {
            manifest = try BenchmarkManifest.load(from: resolvedManifestURL)
            print("成功加载清单，包含 \(manifest.items.count) 个评测素材条目。")
        } catch {
            print("[错误] 加载 manifest 失败: \(error)")
            return
        }

        // 确定待评测的引擎目标
        var targets: [BenchmarkEngineTarget] = []
        if selectedEngine == "all" || selectedEngine == "whisper" {
            for m in whisperModels {
                targets.append(BenchmarkEngineTarget(engine: .whisper, whisperModel: m))
            }
        }
        if selectedEngine == "all" || selectedEngine == "apple" || selectedEngine == "applespeech" {
            targets.append(BenchmarkEngineTarget(engine: .appleSpeech))
        }

        print("评测目标引擎:")
        for t in targets {
            print(" - \(t.displayName)")
        }
        print("喂入模式: \(feedMode == .realtime ? "实时速率 (1.0x)" : "加速模式 (accelerated)")")
        print("热词开关: \(enableHotwords ? "开启 (maxPromptTokens=\(maxPromptTokens), CLI热词数=\(cliHotwords.count))" : "关闭")")
        print("数字规范化: \(numberNormalization ? "开启" : "关闭")")
        print("重复次数: \(repeatCount)")
        print("确定性模式 (--deterministic): \(deterministic ? "开启 (temperatureFallbackCount=0)" : "关闭 (默认温度回退)")")
        print("AppleSpeech 上下文热词 (--apple-contextual-strings): \(appleContextualStrings ? "开启 (实验性 AnalysisContext.contextualStrings)" : "关闭 (默认)")")
        if let dir = whisperModelDir {
            print("Whisper 模型缓存根目录: \(dir)")
        }

        let manifestDir = resolvedManifestURL.deletingLastPathComponent()
        let runner = BenchmarkRunner(
            manifest: manifest,
            manifestDir: manifestDir,
            feedMode: feedMode,
            enableHotwords: enableHotwords,
            hotwords: cliHotwords,
            maxPromptTokens: maxPromptTokens,
            numberNormalization: numberNormalization,
            whisperModelDir: whisperModelDir,
            repeatCount: repeatCount,
            deterministic: deterministic,
            appleContextualStrings: appleContextualStrings
        )

        let report = await runner.run(targets: targets) { msg in
            if verbose || msg.contains("[未实测]") || msg.contains("评测中") {
                print(msg)
            }
        }

        // 输出结果至 JSON
        var resolvedOutputDir = URL(fileURLWithPath: outputDir)
        if !FileManager.default.fileExists(atPath: resolvedOutputDir.path) {
            let fallbackOut = URL(fileURLWithPath: "../../Benchmarks/results")
            if FileManager.default.fileExists(atPath: fallbackOut.deletingLastPathComponent().path) {
                resolvedOutputDir = fallbackOut
            }
        }
        try? FileManager.default.createDirectory(at: resolvedOutputDir, withIntermediateDirectories: true)

        let resultFilename = "benchmark_report_\(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")).json"
        let outputJSONURL = resolvedOutputDir.appendingPathComponent(resultFilename)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let jsonData = try encoder.encode(report)
            try jsonData.write(to: outputJSONURL)
            print("\n[完成] 评测数据已保存至: \(outputJSONURL.path)")
        } catch {
            print("[警告] 无法保存评测 JSON: \(error)")
        }

        print("\n=== 评测报告概览 ===")
        if report.isDryRunOrUntested {
            print("⚠️ 注意: Benchmarks/audio/ 暂无音频素材，所有评测条目状态为「未实测」。")
            print("评测框架与素材清单模板均已就绪。素材准备完毕后重新运行本工具即可输出完整实测数据。")
        } else {
            print("✅ 实测已完成，详细指标见 JSON 结果文件与 Docs/asr-benchmark.md。")
            for item in report.items where item.status == "tested" {
                let targetName = item.model ?? item.engine
                if let runs = item.repeatRuns, !runs.isEmpty {
                    let meanStr = item.cerMean.map { String(format: "%.2f%%", $0 * 100.0) } ?? "N/A"
                    let minStr = item.cerMin.map { String(format: "%.2f%%", $0 * 100.0) } ?? "N/A"
                    let maxStr = item.cerMax.map { String(format: "%.2f%%", $0 * 100.0) } ?? "N/A"
                    let runStrs = runs.map { r in
                        r.cerResult.map { String(format: "%.2f%%", $0.cer * 100.0) } ?? "N/A"
                    }.joined(separator: ", ")
                    print(" - \(item.id) [\(targetName)] mean=\(meanStr) min=\(minStr) max=\(maxStr) runs=[\(runStrs)]")
                } else if let cer = item.cerResult {
                    print(String(format: " - %@ [%@] CER=%.2f%% (S=%d D=%d I=%d / N=%d)", item.id, targetName, cer.cer * 100.0, cer.substitutions, cer.deletions, cer.insertions, cer.referenceLength))
                }
                if feedMode == .realtime && item.engine == "whisper" {
                    print(String(
                        format: "   [realtime interim] calls=%d avgInference=%.3fs avgEffectiveInterval=%.3fs pauses=%d staleDropped=%d",
                        item.interimCallCount,
                        item.averageInterimInferenceSec,
                        item.averageEffectiveInterimIntervalSec,
                        item.interimPauseCount,
                        item.staleInterimDropped
                    ))
                }
            }
        }
        print("==================================================")
    }

    private static func printUsage() {
        print("""
        用法: swift run ASRBenchmark [选项]

        选项:
          --manifest <path>          指定 manifest.json 路径 (默认 Benchmarks/manifest.json)
          --output <dir>             结果 JSON 输出目录 (默认 Benchmarks/results/)
          --engine <kind>            指定评测引擎 (whisper, apple, all，默认 all)
          --models <list>            指定 Whisper 模型 (逗号分隔，如 openai_whisper-tiny,openai_whisper-base)
          --whisper-model-dir <dir>  指定 Whisper 模型缓存根目录 (包含 openai_whisper-* 子目录，与 --models 组合使用)
          --mode <mode>              音频喂入速率 (accelerated 或 realtime，默认 accelerated)
          --enable-hotwords          开启热词注入 (使用 manifest 中的热词或 --hotwords 指定的热词)
          --no-hotwords              关闭热词注入 (默认)
          --hotwords <w1,w2,...>     指定评测热词列表 (逗号分隔，自动开启热词开关)
          --hotwords-file <path>     从文件加载评测热词列表 (按行或逗号分隔，自动开启热词开关)
          --max-prompt-tokens <n>    Whisper 热词提示的最大 token 数上限 (默认 64，范围 0...\(WhisperHotwordPromptBuilder.maxAllowedPromptTokens))
          --number-normalization     开启数字规范化 (默认开启)
          --no-number-normalization  关闭数字规范化，保持历史去标点口径
          --repeat <n>               每条素材同一引擎重复评测次数 (默认 1，输出均值/最小/最大)
          --deterministic            关闭 Whisper 温度回退采样 (temperatureFallbackCount=0)
          --apple-contextual-strings 对 AppleSpeech 开启实验性 AnalysisContext.contextualStrings 热词注入 (默认关闭)
          --verbose                  输出详细执行日志
          --help, -h                 显示此帮助信息
        """)
    }
}
