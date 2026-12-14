import AVFoundation
import Darwin
import Foundation
import os
import ScribeASR
import ScribeCapture
import ScribeCore
import ScribeSession
import ScribeStorage

// MARK: - 自检参数解析与配置（S-3）

/// Scribe.app 自检运行阶段模式。
public enum AppSelfCheckMode: String, Codable, Sendable, Equatable {
    /// 第一阶段：常规自检录制（或配合 `--crash-after` 模拟强杀）。
    case record
    /// 第二阶段：强杀后的未完成会话检测与恢复（`--self-check-recover`）。
    case recover
}

/// 自检参数解析错误。
public enum AppSelfCheckCLIError: Error, Sendable, Equatable, LocalizedError {
    case missingModeFlag
    case missingValue(flag: String)
    case invalidDuration(String)
    case invalidCrashAfter(String)
    case invalidEngine(String)
    case invalidMicSource(String)
    case unknownFlag(String)

    public var errorDescription: String? {
        switch self {
        case .missingModeFlag:
            return "未检测到 --self-check 或 --self-check-recover 启动参数"
        case let .missingValue(flag):
            return "参数 \(flag) 缺少取值"
        case let .invalidDuration(raw):
            return "--duration 取值无效 (\(raw))，必须为 > 0 的秒数"
        case let .invalidCrashAfter(raw):
            return "--crash-after 取值无效 (\(raw))，必须为 > 0 的秒数"
        case let .invalidEngine(raw):
            return "--engine 取值无效 (\(raw))，仅支持 auto|apple|whisper"
        case let .invalidMicSource(raw):
            return "--mic-source 取值无效 (\(raw))，仅支持 scstream|vpio"
        case let .unknownFlag(flag):
            return "未知的自检参数: \(flag)"
        }
    }
}

/// Scribe.app 无界面自检配置（任务 S-3）。
public struct AppSelfCheckConfiguration: Sendable, Equatable {
    /// 运行阶段（`.record` 或 `.recover`）。
    public var mode: AppSelfCheckMode
    /// 隔离工作目录（数据库、音频目录、字幕状态快照与 `app-report.json` 均位于该目录下）。
    public var workDirectoryURL: URL
    /// 录制秒数（默认 20 秒）。
    public var durationSeconds: TimeInterval
    /// 是否开启录音保存（`--save-audio`）。
    public var saveAudio: Bool
    /// 转写引擎偏好（`--engine auto|apple|whisper`，默认 `.auto`）。
    public var enginePreference: EnginePreference
    /// 麦克风采集源覆盖（`--mic-source scstream|vpio`，`nil` 表示遵循设置默认值）。
    public var micSource: MicSource?
    /// 按应用过滤的 Bundle ID 列表（`--apps <bundleID,...>`，为空表示采集全部系统声音）。
    public var targetBundleIDs: [String]
    /// 期望的参考文本（`--expected-text <txt>`，若为存在的文件路径则读取文件内容，否则直接作为参考文本，用于 remote 侧计算 CER）。
    public var expectedText: String?
    /// 是否在报告的顶层 `transcript` 字段中写入转写文本（`--include-transcript`，默认 `false`）。
    public var includeTranscript: Bool
    /// 模拟强杀的最小录制秒数（`--crash-after <秒>`，录制至少 N 秒且隔离库至少落盘 1 条 final 片段后调用 `kill(getpid(), SIGKILL)`；等待上限 N + 30 秒）。
    public var crashAfterSeconds: TimeInterval?

    public init(
        mode: AppSelfCheckMode = .record,
        workDirectoryURL: URL = URL(
            fileURLWithPath: "/tmp/scribe-selfcheck-\(ProcessInfo.processInfo.processIdentifier)",
            isDirectory: true
        ),
        durationSeconds: TimeInterval = 20.0,
        saveAudio: Bool = false,
        enginePreference: EnginePreference = .auto,
        micSource: MicSource? = nil,
        targetBundleIDs: [String] = [],
        expectedText: String? = nil,
        includeTranscript: Bool = false,
        crashAfterSeconds: TimeInterval? = nil
    ) {
        self.mode = mode
        self.workDirectoryURL = workDirectoryURL
        self.durationSeconds = durationSeconds
        self.saveAudio = saveAudio
        self.enginePreference = enginePreference
        self.micSource = micSource
        self.targetBundleIDs = SettingsStore.normalizeBundleIDs(targetBundleIDs)
        self.expectedText = expectedText
        self.includeTranscript = includeTranscript
        self.crashAfterSeconds = crashAfterSeconds
    }

    /// 报告输出文件路径（`<work-dir>/app-report.json`）。
    public var reportFileURL: URL {
        workDirectoryURL.appendingPathComponent("app-report.json", isDirectory: false)
    }

    /// 隔离 SQLite 数据库文件路径（`<work-dir>/scribe.sqlite`）。
    public var databaseFileURL: URL {
        DatabaseManager.selfCheckDatabaseURL(workDirectoryURL: workDirectoryURL)
    }

    /// 隔离音频归档根目录（`<work-dir>/Scribe/Audio`）。
    public var audioRootDirectoryURL: URL {
        StorageSettingsTab.defaultAudioRootDirectoryURL(baseDirectoryURL: workDirectoryURL)
    }

    /// 字幕状态记录文件路径（`<work-dir>/subtitle-state.json`）。
    public var subtitleStateFileURL: URL {
        workDirectoryURL.appendingPathComponent("subtitle-state.json", isDirectory: false)
    }

    /// 从命令行参数数组解析 `AppSelfCheckConfiguration`。
    /// - Parameters:
    ///   - arguments: 进程启动参数（`ProcessInfo.processInfo.arguments`，首元素通常为可执行文件路径）。
    ///   - pid: 当前进程 PID，用于生成默认 `--work-dir`。
    /// - Returns: 若未包含 `--self-check` 或 `--self-check-recover` 则返回 `nil`。
    public static func parse(
        arguments: [String],
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) throws -> AppSelfCheckConfiguration? {
        let hasRecord = arguments.contains("--self-check")
        let hasRecover = arguments.contains("--self-check-recover")
        guard hasRecord || hasRecover else {
            return nil
        }

        var mode: AppSelfCheckMode = hasRecover ? .recover : .record
        var workDirURL = URL(fileURLWithPath: "/tmp/scribe-selfcheck-\(pid)", isDirectory: true)
        var duration: TimeInterval = 20.0
        var saveAudio = false
        var engine: EnginePreference = .auto
        var micSource: MicSource? = nil
        var apps: [String] = []
        var expectedText: String? = nil
        var includeTranscript = false
        var crashAfter: TimeInterval? = nil

        // 忽略 macOS / Xcode 启动时可能附带的系统参数
        let ignoredPrefixes = ["-NS", "-Apple", "-psn_"]
        let ignoredValueFlags: Set<String> = [
            "-NSDocumentRevisionsDebugMode",
            "-ApplePersistenceIgnoreState"
        ]

        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--self-check":
                if !hasRecover {
                    mode = .record
                }
            case "--self-check-recover":
                mode = .recover
            case "--work-dir":
                guard i + 1 < arguments.count else {
                    throw AppSelfCheckCLIError.missingValue(flag: "--work-dir")
                }
                i += 1
                let rawPath = arguments[i].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawPath.isEmpty else {
                    throw AppSelfCheckCLIError.missingValue(flag: "--work-dir")
                }
                let expanded = (rawPath as NSString).expandingTildeInPath
                workDirURL = URL(fileURLWithPath: expanded, isDirectory: true)
            case "--duration":
                guard i + 1 < arguments.count else {
                    throw AppSelfCheckCLIError.missingValue(flag: "--duration")
                }
                i += 1
                let raw = arguments[i]
                guard let val = Double(raw), val > 0 else {
                    throw AppSelfCheckCLIError.invalidDuration(raw)
                }
                duration = val
            case "--save-audio":
                saveAudio = true
            case "--engine":
                guard i + 1 < arguments.count else {
                    throw AppSelfCheckCLIError.missingValue(flag: "--engine")
                }
                i += 1
                let raw = arguments[i].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                switch raw {
                case "auto":
                    engine = .auto
                case "apple", "applespeech":
                    engine = .appleSpeech
                case "whisper":
                    engine = .whisper
                default:
                    throw AppSelfCheckCLIError.invalidEngine(arguments[i])
                }
            case "--mic-source":
                guard i + 1 < arguments.count else {
                    throw AppSelfCheckCLIError.missingValue(flag: "--mic-source")
                }
                i += 1
                let raw = arguments[i].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard let parsed = MicSource(rawValue: raw) else {
                    throw AppSelfCheckCLIError.invalidMicSource(arguments[i])
                }
                micSource = parsed
            case "--apps":
                guard i + 1 < arguments.count else {
                    throw AppSelfCheckCLIError.missingValue(flag: "--apps")
                }
                i += 1
                let rawApps = arguments[i]
                let parsed = rawApps
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                apps.append(contentsOf: parsed)
            case "--expected-text":
                guard i + 1 < arguments.count else {
                    throw AppSelfCheckCLIError.missingValue(flag: "--expected-text")
                }
                i += 1
                expectedText = resolveExpectedText(arguments[i])
            case "--include-transcript":
                includeTranscript = true
            case "--crash-after":
                guard i + 1 < arguments.count else {
                    throw AppSelfCheckCLIError.missingValue(flag: "--crash-after")
                }
                i += 1
                let raw = arguments[i]
                guard let val = Double(raw), val > 0 else {
                    throw AppSelfCheckCLIError.invalidCrashAfter(raw)
                }
                crashAfter = val
            default:
                if ignoredValueFlags.contains(arg) {
                    if i + 1 < arguments.count {
                        i += 1
                    }
                } else if ignoredPrefixes.contains(where: { arg.hasPrefix($0) }) {
                    break
                } else if arg.hasPrefix("--") {
                    throw AppSelfCheckCLIError.unknownFlag(arg)
                }
            }
            i += 1
        }

        return AppSelfCheckConfiguration(
            mode: mode,
            workDirectoryURL: workDirURL,
            durationSeconds: duration,
            saveAudio: saveAudio,
            enginePreference: engine,
            micSource: micSource,
            targetBundleIDs: apps,
            expectedText: expectedText,
            includeTranscript: includeTranscript,
            crashAfterSeconds: crashAfter
        )
    }

    /// 解析 `--expected-text` 参数：若参数指向一个存在的文件路径，则读取其 UTF-8 文本内容；否则直接将参数字符串作为参考文本。
    public static func resolveExpectedText(_ rawArgument: String) -> String {
        let trimmed = rawArgument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: expanded),
           let content = try? String(contentsOfFile: expanded, encoding: .utf8) {
            return content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }
}

// MARK: - 报告数据模型（遵循第八批任务顶部统一约定）

/// Scribe.app 自检顶层 JSON 报告（`work-dir/app-report.json`）。
///
/// 顶层结构遵循统一约定：
/// `{"tool": "ScribeApp", "version": 1, "startedAt": "...", "durationSec": ..., "checks": [...]}`
/// 仅当 `--include-transcript` 开启时包含 `transcript` 字段。
public struct AppSelfCheckReport: Codable, Sendable, Equatable {
    public static let toolName = "ScribeApp"
    public static let schemaVersion = 1

    public var tool: String
    public var version: Int
    public var startedAt: String
    public var durationSec: Double
    public var checks: [SelfCheckItem]
    public var transcript: [String: String]?

    public init(
        tool: String = AppSelfCheckReport.toolName,
        version: Int = AppSelfCheckReport.schemaVersion,
        startedAt: String,
        durationSec: Double,
        checks: [SelfCheckItem],
        transcript: [String: String]? = nil
    ) {
        self.tool = tool
        self.version = version
        self.startedAt = startedAt
        self.durationSec = (durationSec * 1000.0).rounded() / 1000.0
        self.checks = checks
        self.transcript = transcript
    }

    /// 是否存在任一 `fail` 检查项（统一约定：任一 fail 时退出码为 1）。
    public var hasFailures: Bool {
        checks.contains { $0.status == .fail }
    }

    /// 对应的进程退出码（有 fail 为 1，否则为 0）。
    public var exitCode: Int32 {
        hasFailures ? 1 : 0
    }

    /// 编码为格式化 UTF-8 JSON 数据。
    public func encodePrettyJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// 将报告原子写入目标 URL。
    public func write(to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let data = try encodePrettyJSON()
        try data.write(to: url, options: .atomic)
    }
}

/// 自检期间在 `work-dir/subtitle-state.json` 记录的字幕状态快照（不弹窗，落盘记录状态）。
public struct SelfCheckSubtitleStateSnapshot: Codable, Sendable, Equatable {
    public var segmentCount: Int
    public var finalSegmentCount: Int
    public var isVisible: Bool
    public var isClickThrough: Bool
    public var opacity: Double
    public var fontSize: Double
}

// MARK: - 音频文件与能量对齐检测器（S-3 audio.files / audio.alignment）

/// 单个 `.m4a` 文件的检查指标。
public struct AudioFileInspectionResult: Sendable, Equatable {
    public var exists: Bool
    public var canOpen: Bool
    public var durationSec: Double
    public var sampleRate: Double
    public var frameCount: Int64
    public var errorDescription: String?

    public init(
        exists: Bool,
        canOpen: Bool,
        durationSec: Double = 0,
        sampleRate: Double = 0,
        frameCount: Int64 = 0,
        errorDescription: String? = nil
    ) {
        self.exists = exists
        self.canOpen = canOpen
        self.durationSec = durationSec
        self.sampleRate = sampleRate
        self.frameCount = frameCount
        self.errorDescription = errorDescription
    }
}

/// 音频文件校验与首个发声起点能量检测工具。
public enum AppSelfCheckAudioInspector {
    /// 默认录音文件时长与录制时长允许的最大绝对偏差（秒）。
    public static let defaultDurationToleranceSec: Double = 0.5
    /// 默认 `remote.m4a` 首个发声起点与首个 remote final 片段 `start` 允许的最大绝对偏差（秒）。
    public static let defaultAlignmentToleranceSec: Double = 0.3
    /// 能量检测默认帧长（20 ms）。
    public static let defaultFrameDurationSec: Double = 0.02
    /// 能量检测默认 RMS 阈值（高于底噪的发声起点）。
    public static let defaultEnergyRMSThreshold: Float = 0.01

    /// 使用 `AVAudioFile` 检查指定音频文件是否存在、可读并计算时长。
    public static func inspectAudioFile(at url: URL) -> AudioFileInspectionResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return AudioFileInspectionResult(
                exists: false,
                canOpen: false,
                errorDescription: "文件不存在: \(url.lastPathComponent)"
            )
        }
        do {
            let audioFile = try AVAudioFile(forReading: url)
            let sampleRate = audioFile.processingFormat.sampleRate
            let frames = audioFile.length
            let duration = sampleRate > 0 ? Double(frames) / sampleRate : 0
            return AudioFileInspectionResult(
                exists: true,
                canOpen: true,
                durationSec: duration,
                sampleRate: sampleRate,
                frameCount: frames,
                errorDescription: nil
            )
        } catch {
            return AudioFileInspectionResult(
                exists: true,
                canOpen: false,
                errorDescription: error.localizedDescription
            )
        }
    }

    /// 在音频文件中通过短时帧能量（RMS）检测发声区间 `(onsetSec, endSec)`。
    /// - Parameters:
    ///   - url: 音频文件（如 `remote.m4a`）URL。
    ///   - frameDurationSec: 扫描帧时长（默认 20 ms）。
    ///   - rmsThreshold: 判定为发声的 RMS 阈值（默认 0.01）。
    /// - Returns: 若检测到发声帧则返回 `(首个发声帧起始秒数, 最后一个发声帧结束秒数)`；若全静音或无法打开则返回 `nil`。
    public static func detectVoiceActivityBoundsSeconds(
        in url: URL,
        frameDurationSec: Double = defaultFrameDurationSec,
        rmsThreshold: Float = defaultEnergyRMSThreshold
    ) -> (onsetSec: Double, endSec: Double)? {
        guard let audioFile = try? AVAudioFile(forReading: url) else {
            return nil
        }
        let format = audioFile.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = AVAudioFrameCount(audioFile.length)
        guard sampleRate > 0, totalFrames > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames) else {
            return nil
        }
        guard (try? audioFile.read(into: pcmBuffer)) != nil,
              pcmBuffer.frameLength > 0,
              let channelData = pcmBuffer.floatChannelData else {
            return nil
        }

        let samples = Array(UnsafeBufferPointer(start: channelData[0], count: Int(pcmBuffer.frameLength)))
        return detectVoiceActivityBoundsSeconds(
            samples: samples,
            sampleRate: sampleRate,
            frameDurationSec: frameDurationSec,
            rmsThreshold: rmsThreshold
        )
    }

    /// 在单声道 Float32 采样数组中通过能量检测找到首个发声起点与最后一个发声结束点（秒，纯函数便于单元测试）。
    public static func detectVoiceActivityBoundsSeconds(
        samples: [Float],
        sampleRate: Double,
        frameDurationSec: Double = defaultFrameDurationSec,
        rmsThreshold: Float = defaultEnergyRMSThreshold
    ) -> (onsetSec: Double, endSec: Double)? {
        guard sampleRate > 0, !samples.isEmpty else { return nil }
        let frameSamples = max(1, Int((sampleRate * frameDurationSec).rounded()))
        var firstOnsetSec: Double? = nil
        var lastEndSec: Double = 0
        var index = 0
        while index < samples.count {
            let end = min(samples.count, index + frameSamples)
            let slice = Array(samples[index..<end])
            let rms = AudioVAD.calculateRMS(slice)
            if rms >= rmsThreshold {
                if firstOnsetSec == nil {
                    firstOnsetSec = Double(index) / sampleRate
                }
                lastEndSec = Double(end) / sampleRate
            }
            index += frameSamples
        }
        guard let onset = firstOnsetSec else { return nil }
        return (onset, lastEndSec)
    }

    /// 在音频文件中通过短时帧能量（RMS）检测首个发声起点（秒）。
    /// - Parameters:
    ///   - url: 音频文件（如 `remote.m4a`）URL。
    ///   - frameDurationSec: 扫描帧时长（默认 20 ms）。
    ///   - rmsThreshold: 判定为发声的 RMS 阈值（默认 0.01）。
    /// - Returns: 若检测到发声帧则返回该帧起始秒数；若全静音或无法打开则返回 `nil`。
    public static func detectFirstVoiceOnsetSeconds(
        in url: URL,
        frameDurationSec: Double = defaultFrameDurationSec,
        rmsThreshold: Float = defaultEnergyRMSThreshold
    ) -> Double? {
        detectVoiceActivityBoundsSeconds(
            in: url,
            frameDurationSec: frameDurationSec,
            rmsThreshold: rmsThreshold
        )?.onsetSec
    }

    /// 在单声道 Float32 采样数组中通过能量检测找到首个发声起点（秒，纯函数便于单元测试）。
    public static func detectFirstVoiceOnsetSeconds(
        samples: [Float],
        sampleRate: Double,
        frameDurationSec: Double = defaultFrameDurationSec,
        rmsThreshold: Float = defaultEnergyRMSThreshold
    ) -> Double? {
        detectVoiceActivityBoundsSeconds(
            samples: samples,
            sampleRate: sampleRate,
            frameDurationSec: frameDurationSec,
            rmsThreshold: rmsThreshold
        )?.onsetSec
    }
}

// MARK: - 检查项纯函数评估器（便于单元测试完整覆盖）

/// S-3 各检查项的纯逻辑评估器。
public enum AppSelfCheckEvaluator {
    /// 1. 评估权限检查项：`permission.screenRecording` 与 `permission.microphone`。
    /// 未授权直接判 `fail` 并写明人工授权指引。
    public static func evaluatePermissions(_ status: PermissionStatus) -> [SelfCheckItem] {
        let sr = status.screenRecording
        let mic = status.microphone

        let srItem = SelfCheckItem(
            id: "permission.screenRecording",
            status: sr == .granted ? .pass : .fail,
            value: .string(sr.rawValue),
            threshold: .string(PermissionState.granted.rawValue),
            detail: sr == .granted
                ? "屏幕录制权限已授权"
                : "屏幕录制权限未授权 (\(sr.rawValue))；请在「系统设置 > 隐私与安全性 > 录屏与系统录音」中为 Scribe.app 开启授权（唯一需要人工授权的环节）"
        )

        let micItem = SelfCheckItem(
            id: "permission.microphone",
            status: mic == .granted ? .pass : .fail,
            value: .string(mic.rawValue),
            threshold: .string(PermissionState.granted.rawValue),
            detail: mic == .granted
                ? "麦克风权限已授权"
                : "麦克风权限未授权 (\(mic.rawValue))；请在「系统设置 > 隐私与安全性 > 麦克风」中为 Scribe.app 开启授权（唯一需要人工授权的环节）"
        )

        return [srItem, micItem]
    }

    /// 当权限未授权或启动失败时，将其余第一阶段检查项标记为 `skip` 并注明原因（符合统一约定：不得把未执行写成 pass）。
    public static func makeSkippedRecordChecks(reason: String) -> [SelfCheckItem] {
        let ids = [
            "engine.decision",
            "segments.me.final",
            "segments.remote.final",
            "persist.session",
            "crosstalk.droppedCount",
            "audio.files",
            "audio.alignment",
            "delete.cascade"
        ]
        return ids.map { id in
            SelfCheckItem(
                id: id,
                status: .skip,
                value: .null,
                threshold: .null,
                detail: reason
            )
        }
    }

    /// 2. 评估 `engine.decision`（实际引擎与回退原因）。
    public static func evaluateEngineDecision(_ decision: ASRFactoryDecision?) -> SelfCheckItem {
        guard let decision else {
            return SelfCheckItem(
                id: "engine.decision",
                status: .fail,
                value: .null,
                threshold: .null,
                detail: "未获取到 ASRFactoryDecision（会话未能成功创建转写器）"
            )
        }
        let value: SelfCheckJSONValue = .object([
            "requestedEngine": decision.requestedEngine.map { .string($0.rawValue) } ?? .null,
            "selectedEngine": .string(decision.selectedEngine.rawValue),
            "isFallback": .bool(decision.isFallback),
            "reason": .string(decision.reason.description),
            "configuredHotwordsCount": .int(decision.configuredHotwordsCount),
            "hotwordsEffectNote": decision.hotwordsEffectNote.map { .string($0) } ?? .null
        ])
        return SelfCheckItem(
            id: "engine.decision",
            status: .pass,
            value: value,
            threshold: .null,
            detail: decision.description
        )
    }

    /// 3. 评估 `segments.me.final` 与 `segments.remote.final`（最终入库的 final 数；有 `--expected-text` 时 remote 侧计算 CER 并记录）。
    public static func evaluateSegments(
        storedSegments: [Segment],
        expectedText: String?
    ) -> (meItem: SelfCheckItem, remoteItem: SelfCheckItem) {
        let meFinals = storedSegments.filter { $0.isFinal && $0.speaker == .me }
        let remoteFinals = storedSegments.filter { $0.isFinal && $0.speaker == .remote }

        let meItem = SelfCheckItem(
            id: "segments.me.final",
            status: .pass,
            value: .object([
                "finalCount": .int(meFinals.count)
            ]),
            threshold: .null,
            detail: "麦克风(me)入库 final 片段数: \(meFinals.count)"
        )

        var remoteObj: [String: SelfCheckJSONValue] = [
            "finalCount": .int(remoteFinals.count)
        ]
        var remoteDetail = "系统声音(remote)入库 final 片段数: \(remoteFinals.count)"

        if let rawExpected = expectedText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawExpected.isEmpty {
            let hypothesis = remoteFinals.map(\.text).joined()
            let cerResult = CERCalculator.compute(
                reference: rawExpected,
                hypothesis: hypothesis,
                normalize: true
            )
            let roundedCER = (cerResult.cer * 10000.0).rounded() / 10000.0
            remoteObj["cer"] = .double(roundedCER)
            remoteObj["distance"] = .int(cerResult.distance)
            remoteObj["referenceLength"] = .int(cerResult.referenceLength)
            remoteObj["hypothesisLength"] = .int(cerResult.hypothesisLength)
            remoteDetail += String(
                format: "，CER=%.4f (编辑距离=%d, 参考字数=%d, 识别字数=%d; 仅记录)",
                roundedCER,
                cerResult.distance,
                cerResult.referenceLength,
                cerResult.hypothesisLength
            )
        }

        let remoteItem = SelfCheckItem(
            id: "segments.remote.final",
            status: .pass,
            value: .object(remoteObj),
            threshold: .null,
            detail: remoteDetail
        )

        return (meItem, remoteItem)
    }

    /// 4. 评估 `persist.session`：sessions 表中该会话存在、`ended_at` 非空、数据库中片段数与内存合并流 final 数一致。
    public static func evaluatePersistSession(
        storedSession: SessionRecord?,
        storedFinalCount: Int,
        inMemoryMergedFinalCount: Int,
        missingSegmentSummary: [String]? = nil
    ) -> SelfCheckItem {
        guard let storedSession else {
            return SelfCheckItem(
                id: "persist.session",
                status: .fail,
                value: .object([
                    "exists": .bool(false),
                    "endedAtNonNil": .bool(false),
                    "storedFinalCount": .int(storedFinalCount),
                    "inMemoryFinalCount": .int(inMemoryMergedFinalCount)
                ]),
                threshold: .object([
                    "exists": .bool(true),
                    "endedAtNonNil": .bool(true),
                    "countsMatch": .bool(true)
                ]),
                detail: "sessions 表中未找到该录制会话记录"
            )
        }

        let hasEndedAt = storedSession.endedAt != nil
        let countsMatch = (storedFinalCount == inMemoryMergedFinalCount)
        let isPass = hasEndedAt && countsMatch

        let iso = ISO8601DateFormatter()
        let endedAtStr = storedSession.endedAt.map { iso.string(from: $0) }

        var obj: [String: SelfCheckJSONValue] = [
            "sessionId": .string(storedSession.id.uuidString),
            "exists": .bool(true),
            "endedAtNonNil": .bool(hasEndedAt),
            "endedAt": endedAtStr.map { .string($0) } ?? .null,
            "storedFinalCount": .int(storedFinalCount),
            "inMemoryFinalCount": .int(inMemoryMergedFinalCount),
            "countsMatch": .bool(countsMatch)
        ]
        if let missingSegmentSummary, !missingSegmentSummary.isEmpty {
            obj["missingInDBSegments"] = .array(missingSegmentSummary.map { .string($0) })
        }

        return SelfCheckItem(
            id: "persist.session",
            status: isPass ? .pass : .fail,
            value: .object(obj),
            threshold: .object([
                "exists": .bool(true),
                "endedAtNonNil": .bool(true),
                "countsMatch": .bool(true)
            ]),
            detail: isPass
                ? "会话已持久化 (ended_at 非空, 入库 final 数 \(storedFinalCount) == 内存合并流 final 数 \(inMemoryMergedFinalCount))"
                : "会话落盘异常: endedAtNonNil=\(hasEndedAt), storedFinalCount(\(storedFinalCount)) vs inMemoryFinalCount(\(inMemoryMergedFinalCount))"
        )
    }

    /// 5. 评估 `crosstalk.droppedCount`（CrosstalkFilter 丢弃数，外放场景参考）。
    public static func evaluateCrosstalkDroppedCount(_ droppedCount: Int) -> SelfCheckItem {
        SelfCheckItem(
            id: "crosstalk.droppedCount",
            status: .pass,
            value: .int(droppedCount),
            threshold: .null,
            detail: "CrosstalkFilter 串音去重丢弃片段数: \(droppedCount)"
        )
    }

    /// 6. 评估 `audio.files`（`--save-audio` 时验证 `me.m4a` / `remote.m4a` 存在、可用 `AVAudioFile` 打开、时长与录制时长差 ≤ 0.5 s；未开启 `--save-audio` 时 `skip`）。
    public static func evaluateAudioFiles(
        saveAudioEnabled: Bool,
        targetDurationSec: Double,
        meResult: AudioFileInspectionResult?,
        remoteResult: AudioFileInspectionResult?,
        toleranceSec: Double = AppSelfCheckAudioInspector.defaultDurationToleranceSec,
        actualRecordingDurationSec: Double? = nil,
        micSource: MicSource? = nil,
        captureStartDurationSec: Double? = nil,
        captureStopDurationSec: Double? = nil,
        captureStartedAt: Date? = nil,
        captureStoppedAt: Date? = nil,
        baseTargetDurationSec: Double? = nil
    ) -> SelfCheckItem {
        guard saveAudioEnabled else {
            return SelfCheckItem(
                id: "audio.files",
                status: .skip,
                value: .null,
                threshold: .null,
                detail: "未启用 --save-audio，跳过录音文件检查"
            )
        }

        guard let meResult, let remoteResult else {
            return SelfCheckItem(
                id: "audio.files",
                status: .fail,
                value: .null,
                threshold: .object(["maxAbsDurationDiffSec": .double(toleranceSec)]),
                detail: "已启用 --save-audio，但未生成音频检查结果"
            )
        }

        let meDiff = abs(meResult.durationSec - targetDurationSec)
        let remoteDiff = abs(remoteResult.durationSec - targetDurationSec)
        let meOK = meResult.exists && meResult.canOpen && meDiff <= toleranceSec
        let remoteOK = remoteResult.exists && remoteResult.canOpen && remoteDiff <= toleranceSec
        let isPass = meOK && remoteOK

        let baseTarget = baseTargetDurationSec ?? targetDurationSec
        let vpioStartStopDurationSec: Double? = (micSource == .vpio)
            ? ((captureStartDurationSec ?? 0) + (captureStopDurationSec ?? 0))
            : nil
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let value: SelfCheckJSONValue = .object([
            "targetDurationSec": .double(roundMillis(baseTarget)),
            "effectiveTargetDurationSec": .double(roundMillis(targetDurationSec)),
            "actualRecordingDurationSec": actualRecordingDurationSec.map { .double(roundMillis($0)) } ?? .null,
            "captureStartDurationSec": captureStartDurationSec.map { .double(roundMillis($0)) } ?? .null,
            "captureStopDurationSec": captureStopDurationSec.map { .double(roundMillis($0)) } ?? .null,
            "captureStartedAt": captureStartedAt.map { .string(iso.string(from: $0)) } ?? .null,
            "captureStoppedAt": captureStoppedAt.map { .string(iso.string(from: $0)) } ?? .null,
            "micSource": micSource.map { .string($0.rawValue) } ?? .null,
            "vpioStartStopDurationSec": vpioStartStopDurationSec.map { .double(roundMillis($0)) } ?? .null,
            "me": .object([
                "exists": .bool(meResult.exists),
                "canOpen": .bool(meResult.canOpen),
                "durationSec": .double(roundMillis(meResult.durationSec)),
                "diffSec": .double(roundMillis(meDiff)),
                "error": meResult.errorDescription.map { .string($0) } ?? .null
            ]),
            "remote": .object([
                "exists": .bool(remoteResult.exists),
                "canOpen": .bool(remoteResult.canOpen),
                "durationSec": .double(roundMillis(remoteResult.durationSec)),
                "diffSec": .double(roundMillis(remoteDiff)),
                "error": remoteResult.errorDescription.map { .string($0) } ?? .null
            ])
        ])

        let timingSuffix: String
        if let actualRecordingDurationSec {
            let sourceLabel = micSource?.rawValue ?? "scstream"
            let startDur = captureStartDurationSec ?? 0
            let stopDur = captureStopDurationSec ?? 0
            let totalDur = startDur + stopDur
            let note = (micSource == .vpio) ? "" : ", 不计入目标"
            timingSuffix = String(
                format: " [实际录制=%.2fs, 启停耗时=%@ %.2fs (start=%.2fs, stop=%.2fs%@)]",
                actualRecordingDurationSec,
                sourceLabel,
                totalDur,
                startDur,
                stopDur,
                note
            )
        } else {
            timingSuffix = ""
        }

        return SelfCheckItem(
            id: "audio.files",
            status: isPass ? .pass : .fail,
            value: value,
            threshold: .object(["maxAbsDurationDiffSec": .double(toleranceSec)]),
            detail: (isPass
                ? String(
                    format: "me.m4a (%.2fs, Δ=%.2fs) 与 remote.m4a (%.2fs, Δ=%.2fs) 均存在可读且与目标时长 (%.2fs) 差 ≤ %.2fs",
                    meResult.durationSec,
                    meDiff,
                    remoteResult.durationSec,
                    remoteDiff,
                    targetDurationSec,
                    toleranceSec
                )
                : String(
                    format: "音频文件检查未通过: me(exists=%@, open=%@, dur=%.2fs, Δ=%.2fs), remote(exists=%@, open=%@, dur=%.2fs, Δ=%.2fs), 目标=%.2fs±%.2fs",
                    String(meResult.exists),
                    String(meResult.canOpen),
                    meResult.durationSec,
                    meDiff,
                    String(remoteResult.exists),
                    String(remoteResult.canOpen),
                    remoteResult.durationSec,
                    remoteDiff,
                    targetDurationSec,
                    toleranceSec
                )) + timingSuffix
        )
    }

    /// 7. 评估 `audio.alignment`（`--save-audio` 时在 `remote.m4a` 中用能量检测找到首个发声起点，与 remote final 片段时间轴对齐校验）。
    ///
    /// ### 对齐判定依据（区分 `Whisper` 逐句切分与 `Apple SpeechTranscriber` 连续流式窗口）
    /// - 当自检环境延迟播放测试音频（例如 `afplay` 延迟 2 秒启动，且 Scribe 进入 `.recording` 耗时约 0.1–0.2 秒）时，
    ///   `remote.m4a` 前约 1.9–2.0 秒为静音，能量检测到的首个真实发声起点 `onset` 位于 `~1.90s–2.00s`；
    /// - **Whisper 引擎**：内部 `AudioVAD` 裁掉前导静音并启用词级时间戳，输出的 `firstSeg.start` 直接贴合真实发声起点（`onset ≈ firstSeg.start`，差值 `<= 0.30s`）；
    /// - **Apple `SpeechTranscriber` 引擎（macOS 26）**：采用 `.timeIndexedProgressiveTranscription` 连续流式分析。
    ///   当音频流从首个 `AnalyzerInput(bufferStartTime: ~0.18s–0.21s)` 的静音帧开始连续喂入时，`SpeechTranscriber` 的渐进式分段窗口
    ///   会将首条语句的 `result.range.start` 锚定在该流的首包起始时刻（`firstBufferStart ≈ 0.18s–0.21s`，距 `sessionOrigin` 差 `<= 0.30s`），
    ///   而 `result.range.end` 则延伸至其检测到语音结束并完成尾部静音确认的时刻（`end >= voiceEnd - 0.30s`，如发声在 `5.84s` 结束，尾部静音确认后在 `8.28s` 定稿）。
    ///   换言之，在「先录静音再播放语音」的连续流下，`SpeechTranscriber` 报告的 `range` 是**包含前导静音与尾随静音确认的整个语音活动分析窗口**，而非词级发声起点。
    /// - **修正方案（绝不放宽 `0.30s` 阈值）**：
    ///   1. **模式 A：直接发声起点对齐（`segmentStart`）**：在 `remote` 的 final 片段中查找与 `onset` 最接近的 `seg.start`，
    ///      若 `|onset - seg.start| <= toleranceSec (0.30s)`，直接判定 `pass`；
    ///   2. **模式 B：连续流首包锚定 + 完整覆盖发声区间（`streamOriginAnchoredSpan`，针对 `AppleSpeech` 前导静音合并）**：
    ///      当引擎为 `.appleSpeech`（或未指定时首句呈现流首包锚定特征）时，必须同时满足以下 **3 项严格几何与 0.30s 阈值约束** 才判 `pass`：
    ///      - **起点与 `sessionOrigin`（0.0s）对齐**：`firstSeg.start <= toleranceSec (0.30s)`（证明 `AnalyzerTimeline` 首包 `bufferStartTime` 与 `AudioArchiveTimeline` 的 `sessionOrigin` 零点误差 `<= 0.30s`，例如实测 `0.179s` / `0.210s`）；
    ///      - **发声起点落在片段内**：`firstSeg.start <= onset` 且 `onset < matchingSeg.end`；
    ///      - **发声结束点被完整覆盖且无提前截断**：`matchingSeg.end + toleranceSec >= voiceEnd`（若 `|voiceEnd - matchingSeg.end| <= toleranceSec` 则记录为精确尾部对齐；若含尾部 VAD 确认静音则记录 `trailingSilenceMergedSec`）。
    ///      反之，若 `sessionOrigin` 真正发生偏移（例如片段 `start > 0.30s` 却仍与 `onset` 差 `> 0.30s`，或片段 `end` 早于音频发声结束点超过 `0.30s`），则一律严格判 `fail`。
    public static func evaluateAudioAlignment(
        saveAudioEnabled: Bool,
        detectedOnsetSec: Double?,
        firstRemoteFinalSegment: Segment?,
        allRemoteFinalSegments: [Segment] = [],
        detectedVoiceEndSec: Double? = nil,
        selectedEngine: ASREngineKind? = nil,
        toleranceSec: Double = AppSelfCheckAudioInspector.defaultAlignmentToleranceSec
    ) -> SelfCheckItem {
        guard saveAudioEnabled else {
            return SelfCheckItem(
                id: "audio.alignment",
                status: .skip,
                value: .null,
                threshold: .null,
                detail: "未启用 --save-audio，跳过音频与时间轴对齐检查"
            )
        }

        let candidates: [Segment] = {
            if !allRemoteFinalSegments.isEmpty {
                return allRemoteFinalSegments.sorted { $0.start < $1.start }
            }
            if let firstRemoteFinalSegment {
                return [firstRemoteFinalSegment]
            }
            return []
        }()

        guard let firstSeg = candidates.first else {
            return SelfCheckItem(
                id: "audio.alignment",
                status: .skip,
                value: .object([
                    "detectedOnsetSec": detectedOnsetSec.map { .double(roundMillis($0)) } ?? .null,
                    "firstRemoteFinalStartSec": .null
                ]),
                threshold: .object(["maxAbsDiffSec": .double(toleranceSec)]),
                detail: "remote 侧无 final 转写片段，跳过音频发声起点与片段时间轴对齐检查"
            )
        }

        guard let onset = detectedOnsetSec else {
            return SelfCheckItem(
                id: "audio.alignment",
                status: .skip,
                value: .object([
                    "detectedOnsetSec": .null,
                    "firstRemoteFinalStartSec": .double(roundMillis(firstSeg.start))
                ]),
                threshold: .object(["maxAbsDiffSec": .double(toleranceSec)]),
                detail: "remote.m4a 中未检测到高于阈值的发声能量起点，跳过对齐检查"
            )
        }

        // 1) 模式 A：直接发声起点对齐（|onset - seg.start| <= 0.30s）
        let firstStartDiff = abs(onset - firstSeg.start)
        let closestStartSeg = candidates.min(by: { abs(onset - $0.start) < abs(onset - $1.start) }) ?? firstSeg
        let closestStartDiff = abs(onset - closestStartSeg.start)

        if closestStartDiff <= toleranceSec {
            return SelfCheckItem(
                id: "audio.alignment",
                status: .pass,
                value: .object([
                    "alignmentMode": .string("segmentStart"),
                    "detectedOnsetSec": .double(roundMillis(onset)),
                    "firstRemoteFinalStartSec": .double(roundMillis(firstSeg.start)),
                    "matchedSegmentStartSec": .double(roundMillis(closestStartSeg.start)),
                    "absDiffSec": .double(roundMillis(closestStartDiff))
                ]),
                threshold: .object(["maxAbsDiffSec": .double(toleranceSec)]),
                detail: String(
                    format: "remote.m4a 首个发声起点 %.3fs vs remote final start %.3fs，差值 %.3fs (阈值 ≤ %.2fs)",
                    onset,
                    closestStartSeg.start,
                    closestStartDiff,
                    toleranceSec
                )
            )
        }

        // 2) 模式 B：Apple SpeechTranscriber 连续流首包锚定 + 前导静音合并校验（不放宽 0.30s 阈值）
        // 条件 1：首句 start 锚定在流起点 sessionOrigin 附近（0 <= firstSeg.start <= toleranceSec，即距 0.0s 差 <= 0.30s），
        //        或发声结束点与片段 end 直接在 0.30s 内精确对齐；
        // 条件 2：真实发声区间 [onset, voiceEnd] 完整落在该转写片段区间 [firstSeg.start, lastSeg.end + toleranceSec] 内（无提前截断）。
        let effectiveVoiceEnd = max(onset, detectedVoiceEndSec ?? onset)
        let coveringSeg = candidates.first(where: {
            $0.start <= onset && ($0.end + toleranceSec) >= effectiveVoiceEnd
        }) ?? candidates.min(by: { abs(effectiveVoiceEnd - $0.end) < abs(effectiveVoiceEnd - $1.end) }) ?? firstSeg

        let originAnchorDiff = abs(firstSeg.start - 0.0)
        let endDiff = abs(effectiveVoiceEnd - coveringSeg.end)
        let isStartAnchoredAtSessionOrigin = (firstSeg.start >= 0 && originAnchorDiff <= toleranceSec)
        let isEndDirectlyAligned = (detectedVoiceEndSec != nil && endDiff <= toleranceSec)
        let doesSpanCoverVoice = (firstSeg.start < onset)
            && (onset < coveringSeg.end)
            && ((coveringSeg.end + toleranceSec) >= effectiveVoiceEnd)
        let allowsStreamAnchoredSpan = (selectedEngine == nil || selectedEngine == .appleSpeech)

        if allowsStreamAnchoredSpan && doesSpanCoverVoice && (isEndDirectlyAligned || isStartAnchoredAtSessionOrigin) {
            let leadingSilencePremergedSec = onset - firstSeg.start
            let trailingSilenceMergedSec = max(0, coveringSeg.end - effectiveVoiceEnd)
            let effectiveAlignmentDiff = isEndDirectlyAligned ? endDiff : originAnchorDiff
            let modeName = isEndDirectlyAligned ? "leadingSilenceMergedIntoSegment" : "streamOriginAnchoredSpan"

            return SelfCheckItem(
                id: "audio.alignment",
                status: .pass,
                value: .object([
                    "alignmentMode": .string(modeName),
                    "detectedOnsetSec": .double(roundMillis(onset)),
                    "detectedVoiceEndSec": .double(roundMillis(effectiveVoiceEnd)),
                    "firstRemoteFinalStartSec": .double(roundMillis(firstSeg.start)),
                    "matchedRemoteFinalEndSec": .double(roundMillis(coveringSeg.end)),
                    "originAnchorDiffSec": .double(roundMillis(originAnchorDiff)),
                    "startDiffSec": .double(roundMillis(firstStartDiff)),
                    "endAbsDiffSec": .double(roundMillis(endDiff)),
                    "absDiffSec": .double(roundMillis(effectiveAlignmentDiff)),
                    "premergedLeadingSilenceSec": .double(roundMillis(leadingSilencePremergedSec)),
                    "trailingSilenceMergedSec": .double(roundMillis(trailingSilenceMergedSec))
                ]),
                threshold: .object(["maxAbsDiffSec": .double(toleranceSec)]),
                detail: String(
                    format: "remote.m4a 发声区间 [%.3fs, %.3fs] 被 remote final [%.3fs, %.3fs] 完整覆盖：AppleSpeech 将前导静音 (%.3fs) 并入首句，流起点锚定差值 %.3fs (阈值 ≤ %.2fs)",
                    onset,
                    effectiveVoiceEnd,
                    firstSeg.start,
                    coveringSeg.end,
                    leadingSilencePremergedSec,
                    effectiveAlignmentDiff,
                    toleranceSec
                )
            )
        }

        return SelfCheckItem(
            id: "audio.alignment",
            status: .fail,
            value: .object([
                "alignmentMode": .string("segmentStart"),
                "detectedOnsetSec": .double(roundMillis(onset)),
                "detectedVoiceEndSec": detectedVoiceEndSec.map { .double(roundMillis($0)) } ?? .null,
                "firstRemoteFinalStartSec": .double(roundMillis(firstSeg.start)),
                "firstRemoteFinalEndSec": .double(roundMillis(firstSeg.end)),
                "absDiffSec": .double(roundMillis(firstStartDiff))
            ]),
            threshold: .object(["maxAbsDiffSec": .double(toleranceSec)]),
            detail: String(
                format: "remote.m4a 首个发声起点 %.3fs vs 首个 remote final start %.3fs，差值 %.3fs (阈值 ≤ %.2fs)",
                onset,
                firstSeg.start,
                firstStartDiff,
                toleranceSec
            )
        )
    }

    /// 8. 评估 `delete.cascade`：自检末尾删除该会话，验证会话记录已从数据库移除且音频目录已被级联删除。
    public static func evaluateDeleteCascade(
        sessionDeletedFromDB: Bool,
        audioDirectoryExistedBeforeDelete: Bool,
        audioDirectoryExistsAfterDelete: Bool
    ) -> SelfCheckItem {
        let isPass = sessionDeletedFromDB && !audioDirectoryExistsAfterDelete
        return SelfCheckItem(
            id: "delete.cascade",
            status: isPass ? .pass : .fail,
            value: .object([
                "sessionDeletedFromDB": .bool(sessionDeletedFromDB),
                "audioDirectoryExistedBeforeDelete": .bool(audioDirectoryExistedBeforeDelete),
                "audioDirectoryRemoved": .bool(!audioDirectoryExistsAfterDelete)
            ]),
            threshold: .object([
                "sessionDeletedFromDB": .bool(true),
                "audioDirectoryRemoved": .bool(true)
            ]),
            detail: isPass
                ? "会话已删除且关联音频目录已级联清理"
                : "级联删除校验失败: sessionDeletedFromDB=\(sessionDeletedFromDB), audioDirectoryExistsAfterDelete=\(audioDirectoryExistsAfterDelete)"
        )
    }

    /// 9. 第二阶段（`--self-check-recover`）检查项评估：
    /// - `recover.unfinishedDetected`: 检测到 1 个未完成会话
    /// - `recover.segmentCount`: 片段数 ≥ 1
    /// - `recover.endedAt`: recover 后 `ended_at` 非空
    /// - `recover.audio.playable`: （有音频时）记录实际结果（KI-10，只记录不判 fail；无音频目录时 skip 并注明原因）
    /// - `delete.cascade`: 自检末尾删除该会话，验证音频目录被删除
    public static func evaluateRecoveryChecks(
        unfinishedCount: Int,
        segmentCount: Int,
        recoveredSession: SessionRecord?,
        hasAudioArtifactsOnDisk: Bool,
        audioAvailability: SessionAudioAvailability,
        audioDurationSec: TimeInterval? = nil,
        expectedAudioDurationSec: TimeInterval? = nil,
        durationToleranceSec: TimeInterval = AppSelfCheckAudioInspector.defaultDurationToleranceSec,
        cascadeSessionDeletedFromDB: Bool,
        cascadeAudioDirectoryExistsAfterDelete: Bool
    ) -> [SelfCheckItem] {
        var items: [SelfCheckItem] = []

        // 1) recover.unfinishedDetected
        let detectedPass = (unfinishedCount == 1)
        items.append(SelfCheckItem(
            id: "recover.unfinishedDetected",
            status: detectedPass ? .pass : .fail,
            value: .int(unfinishedCount),
            threshold: .int(1),
            detail: detectedPass
                ? "检测到 1 个未正常结束的会话"
                : "预期检测到 1 个未正常结束的会话，实际检测到 \(unfinishedCount) 个"
        ))

        // 2) recover.segmentCount
        let segPass = (segmentCount >= 1)
        items.append(SelfCheckItem(
            id: "recover.segmentCount",
            status: segPass ? .pass : .fail,
            value: .int(segmentCount),
            threshold: .string(">= 1"),
            detail: segPass
                ? "强杀前已实时落盘 \(segmentCount) 条 final 片段 (>= 1)"
                : "未完成会话的已落盘片段数为 \(segmentCount) (要求 >= 1)"
        ))

        // 3) recover.endedAt
        let endedAtNonNil = (recoveredSession?.endedAt != nil)
        let iso = ISO8601DateFormatter()
        let endedAtStr = recoveredSession?.endedAt.map { iso.string(from: $0) }
        items.append(SelfCheckItem(
            id: "recover.endedAt",
            status: endedAtNonNil ? .pass : .fail,
            value: .object([
                "endedAtNonNil": .bool(endedAtNonNil),
                "endedAt": endedAtStr.map { .string($0) } ?? .null,
                "title": recoveredSession.map { .string($0.title) } ?? .null
            ]),
            threshold: .object(["endedAtNonNil": .bool(true)]),
            detail: endedAtNonNil
                ? "recover 后会话 ended_at 已补全 (\(endedAtStr ?? ""))，标题更新为「\(recoveredSession?.title ?? "")」"
                : "recover 后会话 ended_at 仍为空或会话不存在"
        ))

        // 4) recover.audio.playable (D-7b: 有音频时正式判定可播放，且若已知强杀前时长则校验 ±0.5 s)
        if hasAudioArtifactsOnDisk {
            let playableValue: SelfCheckJSONValue
            let detailText: String
            let isPass: Bool
            switch audioAvailability {
            case let .playable(hasMe, hasRemote, warning):
                let durationDiff = (audioDurationSec != nil && expectedAudioDurationSec != nil)
                    ? abs(audioDurationSec! - expectedAudioDurationSec!)
                    : nil
                let durationOK = durationDiff.map { $0 <= durationToleranceSec } ?? true
                isPass = durationOK
                var obj: [String: SelfCheckJSONValue] = [
                    "isPlayable": .bool(true),
                    "hasMeTrack": .bool(hasMe),
                    "hasRemoteTrack": .bool(hasRemote),
                    "warning": warning.map { .string($0) } ?? .null
                ]
                if let audioDurationSec {
                    obj["durationSec"] = .double(roundMillis(audioDurationSec))
                }
                if let expectedAudioDurationSec {
                    obj["expectedDurationSec"] = .double(roundMillis(expectedAudioDurationSec))
                }
                if let durationDiff {
                    obj["diffSec"] = .double(roundMillis(durationDiff))
                }
                playableValue = .object(obj)
                if let audioDurationSec, let expectedAudioDurationSec, let durationDiff {
                    detailText = String(
                        format: "强杀恢复会话音频可播放 (hasMe=%@, hasRemote=%@, dur=%.2fs, expected=%.2fs, Δ=%.2fs <= %.2fs)",
                        String(hasMe),
                        String(hasRemote),
                        audioDurationSec,
                        expectedAudioDurationSec,
                        durationDiff,
                        durationToleranceSec
                    )
                } else {
                    detailText = "强杀恢复会话音频可播放 (hasMe=\(hasMe), hasRemote=\(hasRemote), warning=\(warning ?? "none"))"
                }
            case let .unavailable(reason):
                isPass = false
                playableValue = .object([
                    "isPlayable": .bool(false),
                    "reason": .string(reason)
                ])
                detailText = "强杀恢复会话音频不可播放: \(reason)"
            case .none:
                isPass = false
                playableValue = .object([
                    "isPlayable": .bool(false),
                    "reason": .string("none")
                ])
                detailText = "强杀恢复会话未加载到可用音轨"
            }
            items.append(SelfCheckItem(
                id: "recover.audio.playable",
                status: isPass ? .pass : .fail,
                value: playableValue,
                threshold: expectedAudioDurationSec != nil
                    ? .object(["isPlayable": .bool(true), "maxAbsDurationDiffSec": .double(durationToleranceSec)])
                    : .object(["isPlayable": .bool(true)]),
                detail: detailText
            ))
        } else {
            items.append(SelfCheckItem(
                id: "recover.audio.playable",
                status: .skip,
                value: .null,
                threshold: .null,
                detail: "强杀前未开启 --save-audio（磁盘无该会话音频目录），跳过 recover.audio.playable 记录"
            ))
        }

        // 5) delete.cascade
        items.append(evaluateDeleteCascade(
            sessionDeletedFromDB: cascadeSessionDeletedFromDB,
            audioDirectoryExistedBeforeDelete: hasAudioArtifactsOnDisk,
            audioDirectoryExistsAfterDelete: cascadeAudioDirectoryExistsAfterDelete
        ))

        return items
    }

    /// 10. 评估 `--crash-after` 强杀触发条件：录制至少 N 秒，且在 N + 30 秒上限内检测到至少 1 条已落盘 final 片段。
    public static func evaluateCrashTrigger(
        triggered: Bool,
        crashAtSec: Double,
        persistedSegmentCount: Int,
        minWaitSec: Double,
        maxWaitSec: Double
    ) -> SelfCheckItem {
        let roundedCrashAt = roundMillis(crashAtSec)
        let roundedMin = roundMillis(minWaitSec)
        let roundedMax = roundMillis(maxWaitSec)

        let value: SelfCheckJSONValue = .object([
            "triggered": .bool(triggered),
            "crashAtSec": .double(roundedCrashAt),
            "persistedSegmentCount": .int(persistedSegmentCount),
            "minWaitSec": .double(roundedMin),
            "maxWaitSec": .double(roundedMax)
        ])
        let threshold: SelfCheckJSONValue = .object([
            "minWaitSec": .double(roundedMin),
            "maxWaitSec": .double(roundedMax),
            "minPersistedSegments": .int(1)
        ])

        if triggered {
            return SelfCheckItem(
                id: "crash.trigger",
                status: .pass,
                value: value,
                threshold: threshold,
                detail: String(
                    format: "录制 %.3fs 后触发强杀（>= %.1fs 且已落盘 final 片段数=%d >= 1）",
                    roundedCrashAt,
                    roundedMin,
                    persistedSegmentCount
                )
            )
        } else {
            return SelfCheckItem(
                id: "crash.trigger",
                status: .fail,
                value: value,
                threshold: threshold,
                detail: String(
                    format: "强杀前无 final 片段,无法验证恢复 (等待 %.3fs / 上限 %.1fs 后已落盘片段数=%d)",
                    roundedCrashAt,
                    roundedMax,
                    persistedSegmentCount
                )
            )
        }
    }

    private static func roundMillis(_ v: Double) -> Double {
        (v * 1000.0).rounded() / 1000.0
    }

    private static func convertCaptureJSON(_ value: CaptureJSONValue) -> SelfCheckJSONValue {
        switch value {
        case .null: return .null
        case let .bool(v): return .bool(v)
        case let .int(v): return .int(v)
        case let .double(v): return .double(v)
        case let .string(v): return .string(v)
        case let .array(arr): return .array(arr.map(convertCaptureJSON))
        case let .object(dict): return .object(dict.mapValues(convertCaptureJSON))
        }
    }

    /// 评估 `mic_source_fallback`（F-14：记录 `requestedMicSource`、`activeMicSource`、`fallbackReason`、`vpioChannelPeaks`；未回退时 `pass` 且说明）。
    public static func evaluateMicSourceFallback(
        requestedMicSource: MicSource,
        activeMicSource: MicSource,
        fallbackReason: String?,
        vpioChannelPeaks: [Float]
    ) -> SelfCheckItem {
        let trimmedReason = fallbackReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveReason = (trimmedReason?.isEmpty == false) ? trimmedReason : nil
        let didFallback = (requestedMicSource != activeMicSource) || (effectiveReason != nil)
        let status: SelfCheckStatus = didFallback ? .fail : .pass
        let peaksValue: SelfCheckJSONValue = vpioChannelPeaks.isEmpty
            ? .null
            : .array(vpioChannelPeaks.map { .double(Double($0)) })
        let value: SelfCheckJSONValue = .object([
            "requestedMicSource": .string(requestedMicSource.rawValue),
            "activeMicSource": .string(activeMicSource.rawValue),
            "didFallback": .bool(didFallback),
            "fallbackReason": effectiveReason.map { .string($0) } ?? .null,
            "vpioChannelPeaks": peaksValue
        ])

        let detail: String
        if didFallback {
            detail = "请求麦克风源 \(requestedMicSource.rawValue) 回退至 \(activeMicSource.rawValue): \(effectiveReason ?? "VPIO 启动失败")"
        } else if activeMicSource == .vpio {
            let peaksText = vpioChannelPeaks.map { String(format: "%.4f", $0) }.joined(separator: ", ")
            detail = "VPIO 麦克风采集正常生效 (activeMicSource=\(activeMicSource.rawValue), peaks=[\(peaksText)])"
        } else {
            detail = "使用麦克风源 \(activeMicSource.rawValue)，未触发回退"
        }

        return SelfCheckItem(
            id: "mic_source_fallback",
            status: status,
            value: value,
            threshold: .null,
            detail: detail
        )
    }

    /// 评估 `--save-audio` 时的 `mic_remote_leakage`（使用 `CaptureLeakageAnalyzer` 库值计算 dBFS 并附带 `vpio_channel_peaks`）。
    public static func evaluateMicRemoteLeakage(
        meAudioURL: URL,
        remoteAudioURL: URL,
        micSource: MicSource,
        vpioChannelPeaks: [Float]
    ) -> SelfCheckItem {
        guard FileManager.default.fileExists(atPath: meAudioURL.path),
              FileManager.default.fileExists(atPath: remoteAudioURL.path) else {
            return SelfCheckItem(
                id: "mic_remote_leakage",
                status: .fail,
                value: .object([
                    "mic_source": .string(micSource.rawValue),
                    "vpio_channel_peaks": .array(vpioChannelPeaks.map { .double(Double($0)) }),
                ]),
                threshold: .null,
                detail: "me.m4a 或 remote.m4a 缺失，无法分析外放泄漏"
            )
        }
        let metrics = CaptureLeakageAnalyzer.analyze(
            meWavURL: meAudioURL,
            remoteWavURL: remoteAudioURL,
            micSource: micSource.rawValue
        )
        let baseItem = metrics.toCheckItem()
        var obj: [String: SelfCheckJSONValue]
        if case let .object(baseObj) = convertCaptureJSON(baseItem.value) {
            obj = baseObj
        } else {
            obj = [:]
        }
        obj["vpio_channel_peaks"] = .array(vpioChannelPeaks.map { .double(Double($0)) })
        return SelfCheckItem(
            id: baseItem.id,
            status: .pass,
            value: .object(obj),
            threshold: .null,
            detail: baseItem.detail
        )
    }
}

// MARK: - 独立隔离的 AppModel 运行环境容器与自检执行器

/// 线程安全保存最近一次 `TimingAudioCaptureService` 实例，供自检结束后读取启停耗时与 VPIO 通道峰值。
public final class TimingCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _latest: TimingAudioCaptureService?

    public init() {}

    public var latest: TimingAudioCaptureService? {
        get { lock.withLock { _latest } }
        set { lock.withLock { _latest = newValue } }
    }
}

/// 包装 `AudioCaptureService`，记录 `start` 与 `stop` 的实际耗时（F-14 修订 2），
/// 并透传底层 `ScreenCaptureKitCapture` 的实际麦克风源与 VPIO 通道峰值。
public final class TimingAudioCaptureService: AudioCaptureService, @unchecked Sendable {
    public let underlying: any AudioCaptureService
    private let lock = NSLock()
    private var _startDurationSec: TimeInterval = 0
    private var _stopDurationSec: TimeInterval = 0
    private var _startMonotonic: ContinuousClock.Instant?
    private var _startedAt: Date?
    private var _stoppedAt: Date?
    private var _actualRecordingDurationSec: TimeInterval?

    public var startDurationSec: TimeInterval { lock.withLock { _startDurationSec } }
    public var stopDurationSec: TimeInterval { lock.withLock { _stopDurationSec } }
    public var startedAt: Date? { lock.withLock { _startedAt } }
    public var stoppedAt: Date? { lock.withLock { _stoppedAt } }
    public var actualRecordingDurationSec: TimeInterval? { lock.withLock { _actualRecordingDurationSec } }
    public var totalStartStopOverheadSec: TimeInterval {
        lock.withLock { _startDurationSec + _stopDurationSec }
    }

    public var remoteAudio: AsyncStream<TimedBuffer> { underlying.remoteAudio }
    public var micAudio: AsyncStream<TimedBuffer> { underlying.micAudio }
    public var events: AsyncStream<CaptureEvent> { underlying.events }
    public var levels: AsyncStream<AudioLevels> { underlying.levels }

    public var activeMicSource: MicSource {
        (underlying as? ScreenCaptureKitCapture)?.activeMicSource ?? .scstream
    }

    public var vpioChannelPeaks: [Float] {
        (underlying as? ScreenCaptureKitCapture)?.vpioChannelPeaks ?? []
    }

    public init(underlying: any AudioCaptureService) {
        self.underlying = underlying
    }

    public func start(filter: CaptureFilter) async throws {
        let startAt = ContinuousClock.now
        do {
            try await underlying.start(filter: filter)
            let nowMonotonic = ContinuousClock.now
            let nowDate = Date()
            let elapsed = startAt.duration(to: nowMonotonic)
            let sec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            lock.withLock {
                _startDurationSec = sec
                _startMonotonic = nowMonotonic
                _startedAt = nowDate
            }
        } catch {
            let elapsed = startAt.duration(to: .now)
            let sec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            lock.withLock { _startDurationSec = sec }
            throw error
        }
    }

    public func pause() async {
        await underlying.pause()
    }

    public func resume() async throws {
        try await underlying.resume()
    }

    public func stop() async {
        let stopAt = ContinuousClock.now
        let recordingSec: TimeInterval? = lock.withLock {
            guard let startMonotonic = _startMonotonic else { return nil }
            let d = startMonotonic.duration(to: stopAt)
            return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        }
        await underlying.stop()
        let endMonotonic = ContinuousClock.now
        let stoppedDate = Date()
        let elapsed = stopAt.duration(to: endMonotonic)
        let sec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        lock.withLock {
            _stopDurationSec = sec
            _stoppedAt = stoppedDate
            if let recordingSec {
                _actualRecordingDurationSec = recordingSec
            }
        }
    }
}

/// S-3 自检隔离运行时容器：将数据库、音频目录、UserDefaults、Keychain、窗口管理与热键全部绑定到 `workDirectoryURL` 或内存替身。
@MainActor
public final class AppSelfCheckIsolatedContext {
    public let workDirectoryURL: URL
    public let database: ScribeDatabase
    public let userDefaults: UserDefaults
    public let keychain: InMemoryKeychainStore
    public let settingsStore: SettingsStore
    public let permissionWindowManager: MockPermissionsWindowManager
    public let subtitleViewModel: SubtitleViewModel
    public let subtitleWindowManager: MockSubtitleWindowManager
    public let sessionRecorder: SessionRecorder
    public let timingCaptureBox: TimingCaptureBox
    public let appModel: AppModel

    /// 创建绑定到指定 `workDirectoryURL` 的隔离 `AppModel` 上下文。
    ///
    /// - 绝不触碰 `~/Library/Application Support/Scribe`、真实 `UserDefaults.standard`、真实 `Keychain` 或真实 `CarbonHotKeyBackend`；
    /// - 若不注入自定义 `tapAwareSessionManagerFactory`，则默认走与正式录制完全相同的 `AppModel.makeSessionManager(using:audioTap:machTimeProvider:)`。
    public init(
        workDirectoryURL: URL,
        permissionChecker: any CapturePermissionChecking = SystemCapturePermissionChecker(),
        micSourceOverride: MicSource? = nil,
        tapAwareSessionManagerFactory: TapAwareSessionManagerFactory? = nil,
        audioArchiveWriterFactory: AudioArchiveWriterFactory? = nil
    ) throws {
        self.workDirectoryURL = workDirectoryURL
        try FileManager.default.createDirectory(at: workDirectoryURL, withIntermediateDirectories: true)

        let dbURL = DatabaseManager.selfCheckDatabaseURL(workDirectoryURL: workDirectoryURL)
        let pool = try ScribeDatabase.makePool(at: dbURL)
        let db = try ScribeDatabase(writer: pool, audioBaseDirectoryURL: workDirectoryURL)
        self.database = db

        let suiteName = "com.scribe.app.selfcheck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? RuntimeEnvironment.testUserDefaults
        defaults.removePersistentDomain(forName: suiteName)
        self.userDefaults = defaults

        let kc = InMemoryKeychainStore()
        self.keychain = kc

        let store = SettingsStore(
            repository: db.repository,
            keychain: kc,
            runningApplicationProvider: EmptyRunningApplicationProvider(),
            userDefaults: defaults,
            autoLoad: false,
            observeDeviceNotifications: false
        )
        self.settingsStore = store

        let permWin = MockPermissionsWindowManager()
        self.permissionWindowManager = permWin

        let subVM = SubtitleViewModel()
        self.subtitleViewModel = subVM

        let subWin = MockSubtitleWindowManager()
        self.subtitleWindowManager = subWin

        // 缩短 flushInterval 至 0.5s，确保 --crash-after 强杀前片段已实时落盘
        let recorderConfig = SessionRecorderConfiguration(batchSize: 5, flushInterval: 0.5, maxBacklogSize: 500)
        let recorder = SessionRecorder(database: db, configuration: recorderConfig)
        self.sessionRecorder = recorder

        let writerFactory: AudioArchiveWriterFactory = audioArchiveWriterFactory ?? { sessionId, sessionOrigin in
            AudioArchiveWriter(
                sessionId: sessionId,
                sessionOrigin: sessionOrigin,
                baseDirectoryURL: workDirectoryURL
            )
        }

        let timingBox = TimingCaptureBox()
        self.timingCaptureBox = timingBox

        let effectiveFactory: TapAwareSessionManagerFactory? = tapAwareSessionManagerFactory ?? { snapshot, audioTap, machTimeProvider in
            try await AppModel.makeSessionManager(
                using: snapshot,
                audioTap: audioTap,
                machTimeProvider: machTimeProvider,
                micSourceOverride: micSourceOverride,
                captureServiceDecorator: { capture in
                    let wrapped = TimingAudioCaptureService(underlying: capture)
                    timingBox.latest = wrapped
                    return wrapped
                }
            )
        }

        let model = AppModel(
            tapAwareSessionManagerFactory: effectiveFactory,
            audioArchiveWriterFactory: writerFactory,
            audioRepository: db.repository,
            settingsStore: store,
            permissionChecker: permissionChecker,
            windowManager: permWin,
            subtitleViewModel: subVM,
            subtitleWindowManager: subWin,
            sessionRecorder: recorder,
            hotKeyBackend: MockHotKeyBackend(),
            updaterController: UpdaterController(isRunningUnitTests: true),
            autoCheckPermissionsOnInit: false,
            autoRegisterGlobalShortcuts: false
        )

        // 将 HistoryViewModel 同样绑定到 workDir 下的隔离数据库与音频基目录
        model.historyViewModel.stopObserving()
        let playerController = SessionAudioPlayerController(
            baseDirectoryURLProvider: { workDirectoryURL }
        )
        let isolatedHistoryVM = HistoryViewModel(
            repository: db.repository,
            searchService: db.searchService,
            settingsStore: store,
            undoDeleteDuration: .zero,
            audioPlayerController: playerController,
            autoStartObserving: true
        )
        model.replaceHistoryViewModelForSelfCheck(isolatedHistoryVM)
        self.appModel = model
    }

    /// 停止后台数据库观察任务（测试清理删除临时目录前调用，避免 SQLite vnode unlinked 告警）。
    public func shutdown() {
        appModel.historyViewModel.stopObserving()
    }
}

/// Scribe.app 无界面自检运行器（S-3）。
@MainActor
public final class AppSelfCheckRunner {
    public typealias SleepFunction = @Sendable (TimeInterval) async -> Void
    public typealias CrashHandler = @Sendable () -> Void
    public typealias NowProvider = @Sendable () -> Date
    public typealias PersistedSegmentCountProvider = @Sendable (UUID) async -> Int

    /// `--crash-after N` 在 N 秒之后继续等待至少 1 条 final 落盘的额外超时上限（秒）。
    public static let crashAfterExtraWaitSeconds: TimeInterval = 30.0
    /// 等待 final 落盘期间的轮询间隔（秒）。
    public static let crashAfterPollIntervalSeconds: TimeInterval = 0.5

    public let configuration: AppSelfCheckConfiguration
    public let context: AppSelfCheckIsolatedContext
    private let sleeper: SleepFunction
    private let crashHandler: CrashHandler
    private let nowProvider: NowProvider
    private let persistedSegmentCountProvider: PersistedSegmentCountProvider?
    private let logger = Logger(subsystem: "com.scribe.app", category: "AppSelfCheckRunner")

    public init(
        configuration: AppSelfCheckConfiguration,
        context: AppSelfCheckIsolatedContext,
        sleeper: @escaping SleepFunction = { seconds in
            let ns = UInt64(max(0, seconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
        },
        crashHandler: @escaping CrashHandler = {
            kill(getpid(), SIGKILL)
        },
        nowProvider: @escaping NowProvider = { Date() },
        persistedSegmentCountProvider: PersistedSegmentCountProvider? = nil
    ) {
        self.configuration = configuration
        self.context = context
        self.sleeper = sleeper
        self.crashHandler = crashHandler
        self.nowProvider = nowProvider
        self.persistedSegmentCountProvider = persistedSegmentCountProvider
    }

    /// 执行自检（根据 `configuration.mode` 分派第一阶段录制或第二阶段崩溃恢复），并将报告写入 `<work-dir>/app-report.json`。
    public func run() async throws -> AppSelfCheckReport {
        let startedAtDate = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let startedAtString = iso.string(from: startedAtDate)

        try FileManager.default.createDirectory(
            at: configuration.workDirectoryURL,
            withIntermediateDirectories: true
        )

        let report: AppSelfCheckReport
        switch configuration.mode {
        case .record:
            report = await runRecordMode(startedAtDate: startedAtDate, startedAtString: startedAtString)
        case .recover:
            report = await runRecoverMode(startedAtDate: startedAtDate, startedAtString: startedAtString)
        }

        try report.write(to: configuration.reportFileURL)
        return report
    }

    // MARK: - 第一阶段：常规自检录制 / --crash-after

    private func runRecordMode(
        startedAtDate: Date,
        startedAtString: String
    ) async -> AppSelfCheckReport {
        let model = context.appModel
        let store = context.settingsStore
        let repo = context.database.repository

        // 1. 同步自检参数到 SettingsStore（与正式录制读取 SettingsStore 完全一致）
        store.saveAudioRecording = configuration.saveAudio
        store.enginePreference = configuration.enginePreference
        // Whisper 引擎开启中间推理与简繁统一，确保覆盖真实链路
        store.enableInterimResults = true
        store.enableScriptNormalization = true
        if !configuration.targetBundleIDs.isEmpty {
            store.captureScopeMode = .selectedApps
            store.captureTargetBundleIDs = configuration.targetBundleIDs
        } else {
            store.captureScopeMode = .allSystemAudio
            store.captureTargetBundleIDs = []
        }
        await store.flushPendingWrites()

        // 2. 权限检查：未授权直接 fail 并说明，不弹出引导窗口，其余检查项全部 skip
        let permStatus = model.permissionChecker.currentStatus()
        var checks = AppSelfCheckEvaluator.evaluatePermissions(permStatus)

        guard permStatus.isFullyGranted else {
            var missing: [String] = []
            if permStatus.screenRecording != .granted {
                missing.append("screenRecording=\(permStatus.screenRecording.rawValue)")
            }
            if permStatus.microphone != .granted {
                missing.append("microphone=\(permStatus.microphone.rawValue)")
            }
            let reason = "由于系统权限未完全授权 (\(missing.joined(separator: ", ")))，跳过后续录制自检"
            checks.append(contentsOf: AppSelfCheckEvaluator.makeSkippedRecordChecks(reason: reason))
            let elapsed = Date().timeIntervalSince(startedAtDate)
            return AppSelfCheckReport(
                startedAt: startedAtString,
                durationSec: elapsed,
                checks: checks,
                transcript: configuration.includeTranscript ? [:] : nil
            )
        }

        // 3. 启动正式 AppModel.start() 路径
        await model.start()

        // SessionManager 的状态流通过异步 Task 推送，等待 .recording 状态到达主 Actor
        let stateDeadline = Date().addingTimeInterval(2.0)
        while model.sessionState != .recording
            && model.errorMessage == nil
            && model.permissionAlertKind == nil
            && Date() < stateDeadline {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        guard model.sessionState == .recording,
              let sessionID = model.currentSessionRecord?.id else {
            let startErr = model.errorMessage ?? "AppModel 未能进入 recording 状态"
            checks.append(AppSelfCheckEvaluator.evaluateEngineDecision(model.lastASRDecision))
            let remainingSkip = AppSelfCheckEvaluator.makeSkippedRecordChecks(
                reason: "录制启动失败: \(startErr)"
            ).filter { $0.id != "engine.decision" }
            checks.append(contentsOf: remainingSkip)
            let elapsed = Date().timeIntervalSince(startedAtDate)
            return AppSelfCheckReport(
                startedAt: startedAtString,
                durationSec: elapsed,
                checks: checks,
                transcript: configuration.includeTranscript ? [:] : nil
            )
        }

        // 4. 若设置了 --crash-after N，录制至少 N 秒且等到至少 1 条 final 片段已落盘（上限 N + 30s）后再强杀
        if let crashAfter = configuration.crashAfterSeconds {
            let maxWaitSec = crashAfter + Self.crashAfterExtraWaitSeconds
            let waitStart = nowProvider()
            logger.info(
                "Self-check recording will wait at least \(crashAfter, privacy: .public)s (max \(maxWaitSec, privacy: .public)s) until >= 1 final segment is persisted before SIGKILL"
            )

            await sleeper(crashAfter)
            await model.waitForPendingPersistence()
            await context.sessionRecorder.flush()
            var persistedCount = await queryPersistedFinalCount(forSession: sessionID)

            while persistedCount < 1 {
                let elapsedSinceWaitStart = nowProvider().timeIntervalSince(waitStart)
                if elapsedSinceWaitStart >= maxWaitSec {
                    break
                }
                let remaining = maxWaitSec - elapsedSinceWaitStart
                let pollStep = min(Self.crashAfterPollIntervalSeconds, remaining)
                await sleeper(pollStep)
                await model.waitForPendingPersistence()
                await context.sessionRecorder.flush()
                persistedCount = await queryPersistedFinalCount(forSession: sessionID)
            }

            let crashAtSec = nowProvider().timeIntervalSince(waitStart)
            if persistedCount >= 1 {
                logger.info(
                    "Self-check triggering SIGKILL at \(crashAtSec, privacy: .public)s with persistedFinalSegments=\(persistedCount, privacy: .public)"
                )
                checks.append(AppSelfCheckEvaluator.evaluateCrashTrigger(
                    triggered: true,
                    crashAtSec: crashAtSec,
                    persistedSegmentCount: persistedCount,
                    minWaitSec: crashAfter,
                    maxWaitSec: maxWaitSec
                ))
                let report = AppSelfCheckReport(
                    startedAt: startedAtString,
                    durationSec: max(crashAtSec, Date().timeIntervalSince(startedAtDate)),
                    checks: checks,
                    transcript: nil
                )
                // SIGKILL 会立即终止进程，先将第一阶段报告落盘以便第二阶段 --self-check-recover 读取强杀时刻与片段数
                try? report.write(to: configuration.reportFileURL)
                crashHandler()
                // 若在单元测试中注入了非退出的替身 crashHandler，则直接返回当前快照报告
                return report
            } else {
                logger.error(
                    "Self-check --crash-after timed out after \(crashAtSec, privacy: .public)s (limit \(maxWaitSec, privacy: .public)s) with 0 persisted final segments; skipping SIGKILL"
                )
                checks.append(AppSelfCheckEvaluator.evaluateCrashTrigger(
                    triggered: false,
                    crashAtSec: crashAtSec,
                    persistedSegmentCount: persistedCount,
                    minWaitSec: crashAfter,
                    maxWaitSec: maxWaitSec
                ))
                await model.stop()
                await model.waitForPendingPersistence()
                return AppSelfCheckReport(
                    startedAt: startedAtString,
                    durationSec: max(crashAtSec, Date().timeIntervalSince(startedAtDate)),
                    checks: checks,
                    transcript: nil
                )
            }
        }

        // 5. 录制 duration 秒
        await sleeper(configuration.durationSeconds)

        // 6. 走正常 AppModel.stop() 流程并等待落盘完成
        await model.stop()
        await model.waitForPendingPersistence()

        // 在 work-dir 记录字幕视图模型状态快照
        let subSnapshot = SelfCheckSubtitleStateSnapshot(
            segmentCount: context.subtitleViewModel.segments.count,
            finalSegmentCount: context.subtitleViewModel.segments.filter(\.isFinal).count,
            isVisible: context.subtitleViewModel.isVisible,
            isClickThrough: context.subtitleViewModel.isClickThrough,
            opacity: context.subtitleViewModel.opacity,
            fontSize: context.subtitleViewModel.fontSize
        )
        if let snapData = try? JSONEncoder().encode(subSnapshot) {
            try? snapData.write(to: configuration.subtitleStateFileURL, options: .atomic)
        }

        // 7. 从隔离数据库读取已落盘的会话与 final 片段，与内存合并流 final 计数对比
        let storedSession = try? await repo.fetchSessionAsync(id: sessionID)
        let storedSegments = (try? await repo.fetchSegmentsAsync(forSession: sessionID)) ?? []
        let storedFinals = storedSegments.filter(\.isFinal)
        let inMemoryFinalsByID = model.mergedFinalSegmentsByID
        let inMemoryFinalCount = inMemoryFinalsByID.count
        let storedIDs = Set(storedFinals.map(\.id))
        let missingSegments = inMemoryFinalsByID.values
            .filter { !storedIDs.contains($0.id) }
            .sorted { $0.start < $1.start }
        let missingSummaries: [String] = missingSegments.map { seg in
            String(
                format: "id=%@, speaker=%@, start=%.3fs, end=%.3fs",
                seg.id.uuidString,
                seg.speaker.rawValue,
                seg.start,
                seg.end
            )
        }
        if !missingSummaries.isEmpty || storedSession?.endedAt == nil {
            let endedAtPresent = (storedSession?.endedAt != nil)
            let summaryJoined = missingSummaries.joined(separator: "; ")
            logger.error(
                "Self-check persist.session mismatch (sessionId=\(sessionID.uuidString, privacy: .public), endedAtPresent=\(endedAtPresent, privacy: .public), storedFinalCount=\(storedFinals.count, privacy: .public), inMemoryFinalCount=\(inMemoryFinalCount, privacy: .public), missingInDB=[\(summaryJoined, privacy: .public)])"
            )
        }

        // engine.decision
        checks.append(AppSelfCheckEvaluator.evaluateEngineDecision(model.lastASRDecision))

        // segments.me.final & segments.remote.final
        let (meSegItem, remoteSegItem) = AppSelfCheckEvaluator.evaluateSegments(
            storedSegments: storedFinals,
            expectedText: configuration.expectedText
        )
        checks.append(meSegItem)
        checks.append(remoteSegItem)

        // persist.session
        checks.append(AppSelfCheckEvaluator.evaluatePersistSession(
            storedSession: storedSession,
            storedFinalCount: storedFinals.count,
            inMemoryMergedFinalCount: inMemoryFinalCount,
            missingSegmentSummary: missingSummaries.isEmpty ? nil : missingSummaries
        ))

        // crosstalk.droppedCount
        checks.append(AppSelfCheckEvaluator.evaluateCrosstalkDroppedCount(model.lastCrosstalkDroppedCount))

        // mic_source_fallback
        let requestedMicSource = AppModel.resolveMicSource(
            snapshot: store.makeSessionConfiguration(),
            override: configuration.micSource
        )
        let timingCapture = context.timingCaptureBox.latest
        let activeMicSource = timingCapture?.activeMicSource
            ?? (model.isMicSourceFallbackActive ? .scstream : requestedMicSource)
        let vpioPeaks = timingCapture?.vpioChannelPeaks ?? []
        checks.append(AppSelfCheckEvaluator.evaluateMicSourceFallback(
            requestedMicSource: requestedMicSource,
            activeMicSource: activeMicSource,
            fallbackReason: model.micSourceFallbackReason,
            vpioChannelPeaks: vpioPeaks
        ))

        // audio.files & audio.alignment
        let sessionAudioDir = AudioArchiveWriter.sessionDirectoryURL(
            for: sessionID,
            baseDirectoryURL: configuration.workDirectoryURL
        )
        let meAudioURL = sessionAudioDir.appendingPathComponent("me.m4a", isDirectory: false)
        let remoteAudioURL = sessionAudioDir.appendingPathComponent("remote.m4a", isDirectory: false)

        if configuration.saveAudio {
            let meInspect = AppSelfCheckAudioInspector.inspectAudioFile(at: meAudioURL)
            let remoteInspect = AppSelfCheckAudioInspector.inspectAudioFile(at: remoteAudioURL)
            let startStopOverhead = (activeMicSource == .vpio)
                ? (timingCapture?.totalStartStopOverheadSec ?? 0)
                : 0
            let audioFilesTargetDuration = configuration.durationSeconds + startStopOverhead
            checks.append(AppSelfCheckEvaluator.evaluateAudioFiles(
                saveAudioEnabled: true,
                targetDurationSec: audioFilesTargetDuration,
                meResult: meInspect,
                remoteResult: remoteInspect,
                actualRecordingDurationSec: timingCapture?.actualRecordingDurationSec,
                micSource: activeMicSource,
                captureStartDurationSec: timingCapture?.startDurationSec,
                captureStopDurationSec: timingCapture?.stopDurationSec,
                captureStartedAt: timingCapture?.startedAt,
                captureStoppedAt: timingCapture?.stoppedAt,
                baseTargetDurationSec: configuration.durationSeconds
            ))

            checks.append(AppSelfCheckEvaluator.evaluateMicRemoteLeakage(
                meAudioURL: meAudioURL,
                remoteAudioURL: remoteAudioURL,
                micSource: activeMicSource,
                vpioChannelPeaks: vpioPeaks
            ))

            let voiceBounds = AppSelfCheckAudioInspector.detectVoiceActivityBoundsSeconds(in: remoteAudioURL)
            let remoteFinals = storedFinals
                .filter { $0.speaker == .remote }
                .sorted { $0.start < $1.start }
            checks.append(AppSelfCheckEvaluator.evaluateAudioAlignment(
                saveAudioEnabled: true,
                detectedOnsetSec: voiceBounds?.onsetSec,
                firstRemoteFinalSegment: remoteFinals.first,
                allRemoteFinalSegments: remoteFinals,
                detectedVoiceEndSec: voiceBounds?.endSec,
                selectedEngine: model.lastASRDecision?.selectedEngine
            ))
        } else {
            checks.append(AppSelfCheckEvaluator.evaluateAudioFiles(
                saveAudioEnabled: false,
                targetDurationSec: configuration.durationSeconds,
                meResult: nil,
                remoteResult: nil
            ))
            checks.append(AppSelfCheckEvaluator.evaluateAudioAlignment(
                saveAudioEnabled: false,
                detectedOnsetSec: nil,
                firstRemoteFinalSegment: nil
            ))
        }

        // 8. delete.cascade：自检末尾通过与正式历史页一致的删除流程删除该会话，验证音频目录被一并删除
        let audioDirExistedBeforeDelete = FileManager.default.fileExists(atPath: sessionAudioDir.path)
        if let sessionToDelete = storedSession {
            model.historyViewModel.requestDeleteSession(sessionToDelete)
            await model.historyViewModel.commitPendingDeletionImmediately()
        } else {
            try? await repo.deleteSessionAsync(id: sessionID)
        }
        let sessionAfterDelete = try? await repo.fetchSessionAsync(id: sessionID)
        let audioDirExistsAfterDelete = FileManager.default.fileExists(atPath: sessionAudioDir.path)
        checks.append(AppSelfCheckEvaluator.evaluateDeleteCascade(
            sessionDeletedFromDB: sessionAfterDelete == nil,
            audioDirectoryExistedBeforeDelete: audioDirExistedBeforeDelete,
            audioDirectoryExistsAfterDelete: audioDirExistsAfterDelete
        ))

        // 9. 可选写入转写文本（仅在 --include-transcript 开启时写）
        let transcriptPayload: [String: String]? = configuration.includeTranscript ? [
            "me": storedFinals.filter { $0.speaker == .me }.map(\.text).joined(),
            "remote": storedFinals.filter { $0.speaker == .remote }.map(\.text).joined()
        ] : nil

        let totalElapsed = Date().timeIntervalSince(startedAtDate)
        return AppSelfCheckReport(
            startedAt: startedAtString,
            durationSec: totalElapsed,
            checks: checks,
            transcript: transcriptPayload
        )
    }

    // MARK: - 第二阶段：--self-check-recover（强杀后的未完成会话检测与恢复）

    private func runRecoverMode(
        startedAtDate: Date,
        startedAtString: String
    ) async -> AppSelfCheckReport {
        let model = context.appModel
        let historyVM = model.historyViewModel
        let repo = context.database.repository

        // 1. 执行与正式启动完全相同的未完成会话检测（D-5）
        await model.performStartupCrashRecoveryCheck()

        let unfinished = historyVM.visibleUnfinishedSessions
        let unfinishedCount = unfinished.count
        let targetUnfinished = unfinished.first
        let segmentCount = targetUnfinished?.segmentCount ?? 0

        var recoveredSession: SessionRecord? = nil
        var hasAudioOnDisk = false
        var audioAvailability: SessionAudioAvailability = .none
        var audioDurationSec: TimeInterval? = nil
        var cascadeDeletedFromDB = false
        var cascadeAudioExistsAfter = false

        var transcriptPayload: [String: String]? = configuration.includeTranscript ? [:] : nil

        if let target = targetUnfinished {
            let sessionID = target.id
            let sessionAudioDir = AudioArchiveWriter.sessionDirectoryURL(
                for: sessionID,
                baseDirectoryURL: configuration.workDirectoryURL
            )
            hasAudioOnDisk = FileManager.default.fileExists(atPath: sessionAudioDir.path)

            if configuration.includeTranscript {
                let segs = (try? await repo.fetchSegmentsAsync(forSession: sessionID)) ?? []
                transcriptPayload = [
                    "me": segs.filter { $0.speaker == .me }.map(\.text).joined(),
                    "remote": segs.filter { $0.speaker == .remote }.map(\.text).joined()
                ]
            }

            // 2. 执行与正式界面点击「恢复」相同的 recoverSession(id:)
            await historyVM.recoverSession(id: sessionID)
            recoveredSession = try? await repo.fetchSessionAsync(id: sessionID)

            // 3. 检查音频可播放性（D-7b，使用 SessionAudioPlayerController 实测）
            let playerController = SessionAudioPlayerController(
                baseDirectoryURLProvider: { [workDir = configuration.workDirectoryURL] in workDir }
            )
            playerController.load(
                session: recoveredSession,
                expectedDuration: target.lastSegmentEnd,
                didRecoverAudio: historyVM.didRecoverAudio(for: sessionID)
            )
            audioAvailability = playerController.availability
            audioDurationSec = playerController.duration
            playerController.stopAndUnload()

            // 4. 自检末尾删除该会话，验证音频目录被级联删除
            if let rec = recoveredSession {
                historyVM.requestDeleteSession(rec)
                await historyVM.commitPendingDeletionImmediately()
            } else {
                try? await repo.deleteSessionAsync(id: sessionID)
            }
            let afterDeleteSession = try? await repo.fetchSessionAsync(id: sessionID)
            cascadeDeletedFromDB = (afterDeleteSession == nil)
            cascadeAudioExistsAfter = FileManager.default.fileExists(atPath: sessionAudioDir.path)
        }

        let phase1CrashItem = loadPhase1CrashTriggerItem()
        let expectedAudioDurationSec: TimeInterval? = {
            if let crashObj = phase1CrashItem?.value.objectValue,
               let crashAt = crashObj["crashAtSec"]?.doubleValue {
                return crashAt
            }
            return nil
        }()

        var checks = AppSelfCheckEvaluator.evaluateRecoveryChecks(
            unfinishedCount: unfinishedCount,
            segmentCount: segmentCount,
            recoveredSession: recoveredSession,
            hasAudioArtifactsOnDisk: hasAudioOnDisk,
            audioAvailability: audioAvailability,
            audioDurationSec: audioDurationSec,
            expectedAudioDurationSec: expectedAudioDurationSec,
            cascadeSessionDeletedFromDB: cascadeDeletedFromDB,
            cascadeAudioDirectoryExistsAfterDelete: cascadeAudioExistsAfter
        )
        if let phase1CrashItem {
            checks.insert(phase1CrashItem, at: 0)
        }

        let totalElapsed = Date().timeIntervalSince(startedAtDate)
        return AppSelfCheckReport(
            startedAt: startedAtString,
            durationSec: totalElapsed,
            checks: checks,
            transcript: transcriptPayload
        )
    }

    private func queryPersistedFinalCount(forSession sessionID: UUID) async -> Int {
        if let provider = persistedSegmentCountProvider {
            return await provider(sessionID)
        }
        let segments = (try? await context.database.repository.fetchSegmentsAsync(forSession: sessionID)) ?? []
        return segments.filter(\.isFinal).count
    }

    private func loadPhase1CrashTriggerItem() -> SelfCheckItem? {
        guard let data = try? Data(contentsOf: configuration.reportFileURL),
              let priorReport = try? JSONDecoder().decode(AppSelfCheckReport.self, from: data) else {
            return nil
        }
        return priorReport.checks.first { $0.id == "crash.trigger" }
    }
}

// MARK: - 命令行自检启动入口

/// Scribe.app 命令行自检启动器。
@MainActor
public enum AppSelfCheckLauncher {
    private static let logger = Logger(subsystem: "com.scribe.app", category: "AppSelfCheckLauncher")

    /// 解析命令行参数并执行自检，返回进程退出码（0 或 1）。
    public static func runFromCommandLine(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        appModel: AppModel? = nil
    ) async -> Int32 {
        let config: AppSelfCheckConfiguration
        do {
            guard let parsed = try AppSelfCheckConfiguration.parse(arguments: arguments) else {
                return 0
            }
            config = parsed
        } catch {
            let message = error.localizedDescription
            logger.error("Self-check argument parsing failed: \(message, privacy: .public)")
            fputs("Scribe --self-check argument error: \(message)\n", stderr)
            return 1
        }

        do {
            let context = try AppSelfCheckIsolatedContext(
                workDirectoryURL: config.workDirectoryURL,
                micSourceOverride: config.micSource
            )
            let runner = AppSelfCheckRunner(configuration: config, context: context)
            let report = try await runner.run()
            return report.exitCode
        } catch {
            let message = error.localizedDescription
            logger.error("Self-check execution failed: \(message, privacy: .public)")
            fputs("Scribe --self-check execution error: \(message)\n", stderr)
            return 1
        }
    }
}
