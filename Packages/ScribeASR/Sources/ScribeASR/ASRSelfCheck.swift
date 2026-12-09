import AVFoundation
import Foundation
import os
import ScribeCore

// MARK: - 自检报告与配置数据模型（任务 S-2）

/// 自检单项判定状态（符合第八批任务统一约定）。
public enum SelfCheckStatus: String, Codable, Sendable, Equatable {
    case pass
    case fail
    case skip
}

/// 自检 JSON 通用动态值（用于承载各检查项不同类型的 `value` 与 `threshold`）。
public enum SelfCheckJSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([SelfCheckJSONValue])
    case object([String: SelfCheckJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([SelfCheckJSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: SelfCheckJSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported SelfCheckJSONValue"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(b):
            try container.encode(b)
        case let .int(i):
            try container.encode(i)
        case let .double(d):
            try container.encode(d)
        case let .string(s):
            try container.encode(s)
        case let .array(arr):
            try container.encode(arr)
        case let .object(obj):
            try container.encode(obj)
        }
    }

    public static func == (lhs: SelfCheckJSONValue, rhs: SelfCheckJSONValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case let (.bool(a), .bool(b)):
            return a == b
        case let (.int(a), .int(b)):
            return a == b
        case let (.double(a), .double(b)):
            return a == b
        case let (.int(a), .double(b)):
            return Double(a) == b
        case let (.double(a), .int(b)):
            return a == Double(b)
        case let (.string(a), .string(b)):
            return a == b
        case let (.array(a), .array(b)):
            return a == b
        case let (.object(a), .object(b)):
            return a == b
        default:
            return false
        }
    }

    public var intValue: Int? {
        if case let .int(v) = self { return v }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case let .double(v): return v
        case let .int(v): return Double(v)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }

    public var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    public var objectValue: [String: SelfCheckJSONValue]? {
        if case let .object(v) = self { return v }
        return nil
    }
}

/// 单个自检项结果（符合统一约定：`{"id": "...", "status": "pass|fail|skip", "value": ..., "threshold": ..., "detail": "..."}`）。
public struct SelfCheckItem: Codable, Sendable, Equatable {
    public let id: String
    public let status: SelfCheckStatus
    public let value: SelfCheckJSONValue
    public let threshold: SelfCheckJSONValue
    public let detail: String

    public init(
        id: String,
        status: SelfCheckStatus,
        value: SelfCheckJSONValue,
        threshold: SelfCheckJSONValue = .null,
        detail: String
    ) {
        self.id = id
        self.status = status
        self.value = value
        self.threshold = threshold
        self.detail = detail
    }
}

/// 顶层自检报告（符合统一约定：`{"tool": "...", "version": 1, "startedAt": "...", "durationSec": ..., "checks": [...]}`）。
///
/// 隐私约定：报告与日志默认不包含转写全文；转写文本仅在 `--include-transcript` 开启时写入 `transcript` 字段。
public struct ASRSelfCheckReport: Codable, Sendable, Equatable {
    public let tool: String
    public let version: Int
    public let startedAt: String
    public let durationSec: Double
    public let checks: [SelfCheckItem]
    public let transcript: [String: String]?

    public init(
        tool: String = "ASRDemo",
        version: Int = 1,
        startedAt: String,
        durationSec: Double,
        checks: [SelfCheckItem],
        transcript: [String: String]? = nil
    ) {
        self.tool = tool
        self.version = version
        self.startedAt = startedAt
        self.durationSec = durationSec
        self.checks = checks
        self.transcript = transcript
    }

    /// 是否存在任一状态为 `fail` 的检查项（统一约定：任一 fail 时退出码为 1）。
    public var hasFailure: Bool {
        checks.contains { $0.status == .fail }
    }
}

/// 自检目标引擎选择。
public enum ASRSelfCheckEngineSelection: String, Codable, Sendable, Equatable {
    case apple
    case whisper
    case both

    public var engines: [ASREngineKind] {
        switch self {
        case .apple:
            return [.appleSpeech]
        case .whisper:
            return [.whisper]
        case .both:
            return [.appleSpeech, .whisper]
        }
    }
}

/// ASRDemo 自检模式配置参数。
public struct ASRSelfCheckConfiguration: Sendable {
    /// 待转写 WAV 音频路径。
    public var wavPath: String
    /// 可选参考文本文件路径（用于计算 CER）。
    public var referencePath: String?
    /// 直接注入的参考文本（优先于 referencePath，便于单元测试）。
    public var referenceTextOverride: String?
    /// 目标引擎（`apple` | `whisper` | `both`，默认 `both`）。
    public var engineSelection: ASRSelfCheckEngineSelection
    /// Whisper 模型名（默认 `WhisperEngine.defaultModelName`）。
    public var modelName: String?
    /// 本地已有 CoreML Whisper 模型目录（可选）。
    public var modelFolder: String?
    /// 热词列表（由 `--hotwords a,b,c` 解析）。
    public var hotwords: [String]
    /// 报告输出 JSON 路径（可选；CLI 必填，单元测试可为 nil）。
    public var reportPath: String?
    /// 是否在报告的 `transcript` 字段中写入转写文本（默认 `false`，仅 `--include-transcript` 时开启）。
    public var includeTranscript: Bool
    /// 隔离工作目录（默认 `/tmp/scribe-selfcheck-<pid>`）。
    public var workDir: String
    /// 音频喂入模式（默认 `.accelerated`）。
    public var feedMode: BenchmarkFeedMode
    /// 分块喂入大小（秒，默认 0.5s）。
    public var chunkDurationSec: TimeInterval

    public init(
        wavPath: String,
        referencePath: String? = nil,
        referenceTextOverride: String? = nil,
        engineSelection: ASRSelfCheckEngineSelection = .both,
        modelName: String? = WhisperEngine.defaultModelName,
        modelFolder: String? = nil,
        hotwords: [String] = [],
        reportPath: String? = nil,
        includeTranscript: Bool = false,
        workDir: String = "/tmp/scribe-selfcheck-\(ProcessInfo.processInfo.processIdentifier)",
        feedMode: BenchmarkFeedMode = .accelerated,
        chunkDurationSec: TimeInterval = 0.5
    ) {
        self.wavPath = wavPath
        self.referencePath = referencePath
        self.referenceTextOverride = referenceTextOverride
        self.engineSelection = engineSelection
        self.modelName = modelName
        self.modelFolder = modelFolder
        self.hotwords = hotwords
        self.reportPath = reportPath
        self.includeTranscript = includeTranscript
        self.workDir = workDir
        self.feedMode = feedMode
        self.chunkDurationSec = max(0.05, chunkDurationSec)
    }
}

// MARK: - 纯算法检查与评估器（可独立单元测试）

/// 单个片段到达时的观测记录（包含喂入音频进度与墙钟耗时）。
public struct ObservedSegmentEvent: Sendable, Equatable {
    public let segment: Segment
    /// 该片段产出时已喂入的音频时长（秒）。
    public let fedAudioDurationSec: Double
    /// 该片段产出时距离引擎启动的墙钟耗时（秒）。
    public let wallClockElapsedSec: Double

    public init(
        segment: Segment,
        fedAudioDurationSec: Double,
        wallClockElapsedSec: Double
    ) {
        self.segment = segment
        self.fedAudioDurationSec = fedAudioDurationSec
        self.wallClockElapsedSec = wallClockElapsedSec
    }
}

/// 自检各检查项的纯逻辑判定器。
public enum ASRSelfCheckEvaluator: Sendable {
    /// 获取引擎在检查项 ID 中的前缀名称（`"apple"` 或 `"whisper"`）。
    public static func checkPrefix(for engine: ASREngineKind) -> String {
        switch engine {
        case .appleSpeech:
            return "apple"
        case .whisper:
            return "whisper"
        case .cloud:
            return "cloud"
        }
    }

    // MARK: 1. engine.decision

    /// 生成 `engine.decision` 检查项。
    public static func evaluateEngineDecision(
        prefix: String,
        decision: ASRFactoryDecision,
        allowFallback: Bool = false
    ) -> SelfCheckItem {
        let id = "\(prefix).engine.decision"
        let status: SelfCheckStatus = (!allowFallback && decision.isFallback) ? .fail : .pass
        let obj: [String: SelfCheckJSONValue] = [
            "requestedEngine": decision.requestedEngine.map { .string($0.rawValue) } ?? .null,
            "selectedEngine": .string(decision.selectedEngine.rawValue),
            "isFallback": .bool(decision.isFallback),
            "reason": .string(decision.reason.description),
            "configuredHotwordsCount": .int(decision.configuredHotwordsCount),
            "isHotwordsEffective": .bool(decision.isHotwordsEffective),
            "hotwordsEffectNote": decision.hotwordsEffectNote.map { .string($0) } ?? .null,
        ]
        return SelfCheckItem(
            id: id,
            status: status,
            value: .object(obj),
            threshold: .object(["isFallback": .bool(false)]),
            detail: decision.description
        )
    }

    // MARK: 2. output.finalCount & output.firstFinalLatencySec

    /// 生成 `output.finalCount` 与 `output.firstFinalLatencySec` 检查项。
    public static func evaluateOutputMetrics(
        prefix: String,
        events: [ObservedSegmentEvent],
        feedMode: BenchmarkFeedMode
    ) -> (finalCountItem: SelfCheckItem, latencyItem: SelfCheckItem) {
        let finals = events.filter { $0.segment.isFinal }
        let finalCount = finals.count
        let countStatus: SelfCheckStatus = finalCount > 0 ? .pass : .fail
        let countItem = SelfCheckItem(
            id: "\(prefix).output.finalCount",
            status: countStatus,
            value: .int(finalCount),
            threshold: .string(">= 1"),
            detail: finalCount > 0
                ? "共输出 \(finalCount) 条 final 片段"
                : "未输出任何 final 片段 (finalCount == 0)"
        )

        let latencyId = "\(prefix).output.firstFinalLatencySec"
        guard let firstFinal = finals.first else {
            let latencyItem = SelfCheckItem(
                id: latencyId,
                status: .fail,
                value: .null,
                threshold: .string("> 0"),
                detail: "无 final 片段，无法计算首个 final 延迟"
            )
            return (countItem, latencyItem)
        }

        let fedSec = roundToMillis(firstFinal.fedAudioDurationSec)
        let wallSec = roundToMillis(firstFinal.wallClockElapsedSec)
        let valueObj: [String: SelfCheckJSONValue] = [
            "audioFedSec": .double(fedSec),
            "wallClockSec": .double(wallSec),
            "feedMode": .string(feedMode.rawValue),
        ]
        let detail = String(
            format: "首个 final 按喂入音频计 %.3fs，墙钟耗时 %.3fs (mode=%@)",
            fedSec,
            wallSec,
            feedMode.rawValue
        )
        let latencyItem = SelfCheckItem(
            id: latencyId,
            status: .pass,
            value: .object(valueObj),
            threshold: .null,
            detail: detail
        )
        return (countItem, latencyItem)
    }

    // MARK: 3. timeline.monotonic

    /// 检查 final 片段时间轴单调性：`start` 非递减、`start < end`、不超出音频时长（允许 0.05s 浮点/帧容差）。
    public static func evaluateTimelineMonotonic(
        prefix: String,
        segments: [Segment],
        audioDurationSec: Double,
        durationToleranceSec: Double = 0.05
    ) -> SelfCheckItem {
        let id = "\(prefix).timeline.monotonic"
        let finals = segments.filter(\.isFinal)

        guard !finals.isEmpty else {
            return SelfCheckItem(
                id: id,
                status: .fail,
                value: .object([
                    "finalCount": .int(0),
                    "violations": .int(1),
                ]),
                threshold: .int(0),
                detail: "无 final 片段可校验时间轴"
            )
        }

        var violations: [String] = []
        var prevStart: TimeInterval = -1e-6

        for (idx, seg) in finals.enumerated() {
            if seg.start < -1e-4 {
                violations.append("segment[\(idx)] start(\(String(format: "%.3f", seg.start))s) < 0")
            }
            if seg.start + 1e-4 < prevStart {
                violations.append(
                    "segment[\(idx)] start(\(String(format: "%.3f", seg.start))s) < prevStart(\(String(format: "%.3f", prevStart))s)"
                )
            }
            if seg.start >= seg.end - 1e-6 {
                violations.append(
                    "segment[\(idx)] start(\(String(format: "%.3f", seg.start))s) >= end(\(String(format: "%.3f", seg.end))s)"
                )
            }
            if seg.end > audioDurationSec + durationToleranceSec {
                violations.append(
                    "segment[\(idx)] end(\(String(format: "%.3f", seg.end))s) > audioDuration(\(String(format: "%.3f", audioDurationSec))s)"
                )
            }
            prevStart = seg.start
        }

        let isPass = violations.isEmpty
        let firstStart = roundToMillis(finals.first?.start ?? 0)
        let lastEnd = roundToMillis(finals.last?.end ?? 0)

        return SelfCheckItem(
            id: id,
            status: isPass ? .pass : .fail,
            value: .object([
                "isMonotonic": .bool(isPass),
                "violationCount": .int(violations.count),
                "firstStartSec": .double(firstStart),
                "lastEndSec": .double(lastEnd),
                "audioDurationSec": .double(roundToMillis(audioDurationSec)),
            ]),
            threshold: .int(0),
            detail: isPass
                ? String(
                    format: "%d 条 final 时间轴单调合法 (范围 %.3fs–%.3fs, 音频时长 %.3fs)",
                    finals.count,
                    firstStart,
                    lastEnd,
                    audioDurationSec
                )
                : "时间轴违规 (\(violations.count) 处): \(violations.joined(separator: "; "))"
        )
    }

    // MARK: 4. dedup.adjacentRepeat

    /// 相邻 final 的最长公共子串（按去标点/空白并归一化后的字符计）≥ 4 字视为重复（KI-1 回归检查），> 0 判 fail。
    public static func evaluateAdjacentRepeat(
        prefix: String,
        segments: [Segment],
        minRepeatLength: Int = 4
    ) -> SelfCheckItem {
        let id = "\(prefix).dedup.adjacentRepeat"
        let finals = segments.filter(\.isFinal)

        guard finals.count >= 2 else {
            return SelfCheckItem(
                id: id,
                status: .pass,
                value: .object([
                    "repeatPairCount": .int(0),
                    "maxCommonSubstringLength": .int(0),
                ]),
                threshold: .int(0),
                detail: "final 片段数 (\(finals.count)) < 2，无相邻重复"
            )
        }

        var repeatPairCount = 0
        var maxLCSLength = 0
        var pairSummaries: [String] = []

        for idx in 1..<finals.count {
            let prevChars = TextOverlapDeduplicator.normalizeToCharacters(finals[idx - 1].text)
            let currChars = TextOverlapDeduplicator.normalizeToCharacters(finals[idx].text)
            let lcsLen = longestCommonSubstringLength(prevChars, currChars)
            if lcsLen > maxLCSLength {
                maxLCSLength = lcsLen
            }
            if lcsLen >= minRepeatLength {
                repeatPairCount += 1
                pairSummaries.append("pair(\(idx - 1),\(idx)):lcs=\(lcsLen)")
            }
        }

        let isPass = repeatPairCount == 0
        return SelfCheckItem(
            id: id,
            status: isPass ? .pass : .fail,
            value: .object([
                "repeatPairCount": .int(repeatPairCount),
                "maxCommonSubstringLength": .int(maxLCSLength),
                "minRepeatThreshold": .int(minRepeatLength),
            ]),
            threshold: .int(0),
            detail: isPass
                ? "相邻 final 无 >= \(minRepeatLength) 字公共子串 (最大公共子串长度 \(maxLCSLength))"
                : "检测到 \(repeatPairCount) 对相邻 final 存在 >= \(minRepeatLength) 字重复 (\(pairSummaries.joined(separator: ", ")))"
        )
    }

    /// 计算两个字符序列的最长公共子串（Longest Common Substring）长度。
    public static func longestCommonSubstringLength(
        _ a: [Character],
        _ b: [Character]
    ) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var prev = Array(repeating: 0, count: b.count + 1)
        var curr = Array(repeating: 0, count: b.count + 1)
        var maxLen = 0

        for i in 1...a.count {
            for j in 1...b.count {
                if a[i - 1] == b[j - 1] {
                    let v = prev[j - 1] + 1
                    curr[j] = v
                    if v > maxLen {
                        maxLen = v
                    }
                } else {
                    curr[j] = 0
                }
            }
            swap(&prev, &curr)
            for k in 0...b.count {
                curr[k] = 0
            }
        }
        return maxLen
    }

    // MARK: 5. script.traditional

    /// 检查输出中残留的繁体字数（经 OpenCC 反查：逐字走 `ChineseScriptNormalizer`，若转换前后不同则计为繁体字），`> 0` 判 fail（B-4 回归）。
    public static func evaluateTraditionalScript(
        prefix: String,
        segments: [Segment],
        normalizer: any ChineseScriptNormalizing = ChineseScriptNormalizer.shared
    ) -> SelfCheckItem {
        let id = "\(prefix).script.traditional"
        var traditionalCharCount = 0
        var volatileTraditionalCount = 0
        var finalTraditionalCount = 0

        for seg in segments {
            let count = countTraditionalCharacters(in: seg.text, normalizer: normalizer)
            traditionalCharCount += count
            if seg.isFinal {
                finalTraditionalCount += count
            } else {
                volatileTraditionalCount += count
            }
        }

        let isPass = traditionalCharCount == 0
        return SelfCheckItem(
            id: id,
            status: isPass ? .pass : .fail,
            value: .object([
                "traditionalCharCount": .int(traditionalCharCount),
                "finalTraditionalCount": .int(finalTraditionalCount),
                "volatileTraditionalCount": .int(volatileTraditionalCount),
            ]),
            threshold: .int(0),
            detail: isPass
                ? "输出中繁体字数为 0（简繁统一正常）"
                : "检测到 \(traditionalCharCount) 个未转换繁体字 (final=\(finalTraditionalCount), volatile=\(volatileTraditionalCount))"
        )
    }

    /// 统计单个字符串中的繁体字数（经 OpenCC 转换对比：将原句整句通过 OpenCC 规范化为简体后逐位比对差异字符数，
    /// 遵循 OpenCC 词组级最长匹配规则，避免将「乾隆」「乾坤」等在简体中合法保留的词误判为繁体）。
    public static func countTraditionalCharacters(
        in text: String,
        normalizer: any ChineseScriptNormalizing = ChineseScriptNormalizer.shared
    ) -> Int {
        guard !text.isEmpty else { return 0 }
        let normalized = normalizer.normalize(text)
        guard normalized != text else { return 0 }

        let origChars = Array(text)
        let normChars = Array(normalized)
        let minLen = min(origChars.count, normChars.count)
        var diffCount = abs(origChars.count - normChars.count)
        for i in 0..<minLen where origChars[i] != normChars[i] {
            diffCount += 1
        }
        return max(1, diffCount)
    }

    // MARK: 6. volatile.idStable

    /// 检查 `volatile.idStable`：
    /// 1. 同一 `id` 的 volatile 最终被对应 `id` 的 final 替换，或因后续 final 时间轴推进覆盖（`lastFinalEnd >= draft.start`）而合理撤回，无孤儿；
    /// 2. 任何 `id` 一旦以 `isFinal == true` 定稿后，后续不得再次以同一个 `id` 输出 volatile 或重复输出 final。
    public static func evaluateVolatileIdStability(
        prefix: String,
        segments: [Segment]
    ) -> SelfCheckItem {
        let id = "\(prefix).volatile.idStable"

        struct DraftRecord {
            let id: UUID
            var firstStart: TimeInterval
            var lastEnd: TimeInterval
        }

        var draftById: [UUID: DraftRecord] = [:]
        var draftOrder: [UUID] = []
        var finalizedIds: Set<UUID> = []
        var postFinalViolations: Int = 0
        var duplicateFinalViolations: Int = 0
        var maxFinalEnd: TimeInterval = 0.0

        for seg in segments {
            if seg.isFinal {
                if finalizedIds.contains(seg.id) {
                    duplicateFinalViolations += 1
                }
                finalizedIds.insert(seg.id)
                if seg.end > maxFinalEnd {
                    maxFinalEnd = seg.end
                }
            } else {
                if finalizedIds.contains(seg.id) {
                    postFinalViolations += 1
                }
                if var existing = draftById[seg.id] {
                    existing.firstStart = min(existing.firstStart, seg.start)
                    existing.lastEnd = max(existing.lastEnd, seg.end)
                    draftById[seg.id] = existing
                } else {
                    draftById[seg.id] = DraftRecord(
                        id: seg.id,
                        firstStart: seg.start,
                        lastEnd: seg.end
                    )
                    draftOrder.append(seg.id)
                }
            }
        }

        var replacedByFinalCount = 0
        var retractedCount = 0
        var orphanCount = 0

        for draftId in draftOrder {
            guard let record = draftById[draftId] else { continue }
            if finalizedIds.contains(draftId) {
                replacedByFinalCount += 1
            } else if !finalizedIds.isEmpty && maxFinalEnd + 1e-4 >= record.firstStart {
                // 该草稿所在时间区间已被后续定稿的 final 时间轴推进覆盖（窗口重叠裁剪/自我修正撤回）
                retractedCount += 1
            } else {
                orphanCount += 1
            }
        }

        let isPass = (orphanCount == 0 && postFinalViolations == 0 && duplicateFinalViolations == 0)
        let totalVolatileIds = draftOrder.count

        return SelfCheckItem(
            id: id,
            status: isPass ? .pass : .fail,
            value: .object([
                "volatileUniqueIds": .int(totalVolatileIds),
                "replacedByFinalCount": .int(replacedByFinalCount),
                "retractedCount": .int(retractedCount),
                "orphanCount": .int(orphanCount),
                "postFinalVolatileViolations": .int(postFinalViolations),
                "duplicateFinalIdViolations": .int(duplicateFinalViolations),
            ]),
            threshold: .object([
                "orphanCount": .int(0),
                "postFinalVolatileViolations": .int(0),
                "duplicateFinalIdViolations": .int(0),
            ]),
            detail: isPass
                ? "volatile ID 稳定 (共 \(totalVolatileIds) 个草稿 ID: \(replacedByFinalCount) 个被同 ID final 替换, \(retractedCount) 个被窗口推进撤回, 0 孤儿)"
                : "volatile ID 异常: orphan=\(orphanCount), postFinalVolatile=\(postFinalViolations), duplicateFinal=\(duplicateFinalViolations)"
        )
    }

    // MARK: 7. accuracy.cer

    /// 计算 `accuracy.cer`：有 `--reference` 时用 `CERCalculator` 归一化计算，只记录数值不判 fail（阈值待 0-4）；无 `--reference` 时 skip 并写明原因。
    public static func evaluateAccuracyCER(
        prefix: String,
        segments: [Segment],
        referenceText: String?
    ) -> SelfCheckItem {
        let id = "\(prefix).accuracy.cer"
        guard let rawRef = referenceText else {
            return SelfCheckItem(
                id: id,
                status: .skip,
                value: .null,
                threshold: .null,
                detail: "未提供 --reference 参考文本文件，跳过 CER 计算"
            )
        }

        let trimmedRef = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRef.isEmpty else {
            return SelfCheckItem(
                id: id,
                status: .skip,
                value: .null,
                threshold: .null,
                detail: "--reference 参考文本为空，跳过 CER 计算"
            )
        }

        let hypothesis = segments.filter(\.isFinal).map(\.text).joined()
        let cerResult = CERCalculator.compute(
            reference: trimmedRef,
            hypothesis: hypothesis,
            normalize: true
        )
        let roundedCER = (cerResult.cer * 10000.0).rounded() / 10000.0

        return SelfCheckItem(
            id: id,
            status: .pass,
            value: .object([
                "cer": .double(roundedCER),
                "distance": .int(cerResult.distance),
                "referenceLength": .int(cerResult.referenceLength),
                "hypothesisLength": .int(cerResult.hypothesisLength),
                "substitutions": .int(cerResult.substitutions),
                "deletions": .int(cerResult.deletions),
                "insertions": .int(cerResult.insertions),
            ]),
            threshold: .null,
            detail: String(
                format: "CER=%.4f (编辑距离=%d, S=%d, D=%d, I=%d, 参考字数=%d, 识别字数=%d; 仅记录不判 fail)",
                roundedCER,
                cerResult.distance,
                cerResult.substitutions,
                cerResult.deletions,
                cerResult.insertions,
                cerResult.referenceLength,
                cerResult.hypothesisLength
            )
        )
    }

    // MARK: 8. hotwords.hitRate

    /// 计算 `hotwords.hitRate`：有 `--hotwords` 时统计各热词在 final 输出中出现次数及命中率，只记录不判 fail；未传 `--hotwords` 时 skip 并写明原因。
    public static func evaluateHotwordsHitRate(
        prefix: String,
        segments: [Segment],
        hotwords: [String]
    ) -> SelfCheckItem {
        let id = "\(prefix).hotwords.hitRate"
        let cleanedWords = resolveCleanedHotwords(hotwords)

        guard !cleanedWords.isEmpty else {
            return SelfCheckItem(
                id: id,
                status: .skip,
                value: .null,
                threshold: .null,
                detail: "未提供 --hotwords 参数，跳过热词命中统计"
            )
        }

        let finalTranscript = segments.filter(\.isFinal).map(\.text).joined()
        let normalizedTranscript = String(TextOverlapDeduplicator.normalizeToCharacters(finalTranscript)).lowercased()

        var countsMap: [String: SelfCheckJSONValue] = [:]
        var hitWordCount = 0
        var totalOccurrences = 0
        var summaryParts: [String] = []

        for word in cleanedWords {
            let normWord = String(TextOverlapDeduplicator.normalizeToCharacters(word)).lowercased()
            let count = countNonOverlappingOccurrences(of: normWord, in: normalizedTranscript)
            countsMap[word] = .int(count)
            if count > 0 {
                hitWordCount += 1
            }
            totalOccurrences += count
            summaryParts.append("\(word):\(count)")
        }

        let hitRate = Double(hitWordCount) / Double(cleanedWords.count)
        let roundedHitRate = (hitRate * 10000.0).rounded() / 10000.0

        return SelfCheckItem(
            id: id,
            status: .pass,
            value: .object([
                "hitRate": .double(roundedHitRate),
                "hitWords": .int(hitWordCount),
                "totalHotwords": .int(cleanedWords.count),
                "totalOccurrences": .int(totalOccurrences),
                "counts": .object(countsMap),
            ]),
            threshold: .null,
            detail: String(
                format: "热词命中 %d/%d (hitRate=%.2f%%, 总出现=%d 次: %@; 仅记录)",
                hitWordCount,
                cleanedWords.count,
                roundedHitRate * 100.0,
                totalOccurrences,
                summaryParts.joined(separator: ", ")
            )
        )
    }

    /// 解析并去重非空热词。
    public static func resolveCleanedHotwords(_ rawHotwords: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for raw in rawHotwords {
            for part in raw.split(separator: ",") {
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let key = trimmed.lowercased()
                if !seen.contains(key) {
                    seen.insert(key)
                    result.append(trimmed)
                }
            }
        }
        return result
    }

    /// 统计子串在目标字符串中的非重叠出现次数。
    public static func countNonOverlappingOccurrences(of target: String, in text: String) -> Int {
        guard !target.isEmpty, !text.isEmpty else { return 0 }
        var count = 0
        var searchRange = text.startIndex..<text.endIndex
        while let foundRange = text.range(of: target, options: [], range: searchRange) {
            count += 1
            searchRange = foundRange.upperBound..<text.endIndex
        }
        return count
    }

    /// 生成某个引擎被整体 skip（如系统不支持或素材缺失）时的全套检查项。
    public static func makeSkippedEngineChecks(
        prefix: String,
        reason: String
    ) -> [SelfCheckItem] {
        let suffixes = [
            "engine.decision",
            "output.finalCount",
            "output.firstFinalLatencySec",
            "timeline.monotonic",
            "dedup.adjacentRepeat",
            "script.traditional",
            "volatile.idStable",
            "accuracy.cer",
            "hotwords.hitRate",
        ]
        return suffixes.map { suffix in
            SelfCheckItem(
                id: "\(prefix).\(suffix)",
                status: .skip,
                value: .null,
                threshold: .null,
                detail: reason
            )
        }
    }

    /// 生成某个引擎在初始化或运行期失败时的全套检查项。
    public static func makeFailedEngineChecks(
        prefix: String,
        decision: ASRFactoryDecision?,
        errorDescription: String,
        hasReference: Bool,
        hasHotwords: Bool
    ) -> [SelfCheckItem] {
        var items: [SelfCheckItem] = []
        if let decision = decision {
            items.append(evaluateEngineDecision(prefix: prefix, decision: decision))
        } else {
            items.append(SelfCheckItem(
                id: "\(prefix).engine.decision",
                status: .fail,
                value: .null,
                threshold: .null,
                detail: "引擎创建失败: \(errorDescription)"
            ))
        }

        let failedSuffixes = [
            "output.finalCount",
            "output.firstFinalLatencySec",
            "timeline.monotonic",
            "dedup.adjacentRepeat",
            "script.traditional",
            "volatile.idStable",
        ]
        for suffix in failedSuffixes {
            items.append(SelfCheckItem(
                id: "\(prefix).\(suffix)",
                status: .fail,
                value: .null,
                threshold: .null,
                detail: "引擎运行失败: \(errorDescription)"
            ))
        }

        items.append(SelfCheckItem(
            id: "\(prefix).accuracy.cer",
            status: .skip,
            value: .null,
            threshold: .null,
            detail: hasReference ? "引擎运行失败，无法计算 CER: \(errorDescription)" : "未提供 --reference 参考文本文件，跳过 CER 计算"
        ))
        items.append(SelfCheckItem(
            id: "\(prefix).hotwords.hitRate",
            status: .skip,
            value: .null,
            threshold: .null,
            detail: hasHotwords ? "引擎运行失败，无法统计热词: \(errorDescription)" : "未提供 --hotwords 参数，跳过热词命中统计"
        ))
        return items
    }

    private static func roundToMillis(_ value: Double) -> Double {
        (value * 1000.0).rounded() / 1000.0
    }
}

// MARK: - 自检运行器（支持真实引擎与测试替身注入）

/// ASRDemo 自检执行器。
public final class ASRSelfCheckRunner: @unchecked Sendable {
    public let configuration: ASRSelfCheckConfiguration
    public let environment: any ASREnvironment
    public let factoryOptionsTemplate: ASRFactoryOptions
    public let timeConverter: TimeConverter

    /// 初始化自检执行器。
    /// - Parameters:
    ///   - configuration: 自检参数配置。
    ///   - environment: 系统环境（支持测试注入替身）。
    ///   - factoryOptionsTemplate: 工厂选项模板（支持注入 `whisperBackend`、`customWhisperBuilder`、`customAppleSpeechBuilder` 等替身）。
    ///   - timeConverter: 时间换算器。
    public init(
        configuration: ASRSelfCheckConfiguration,
        environment: any ASREnvironment = DefaultASREnvironment.shared,
        factoryOptionsTemplate: ASRFactoryOptions = .init(),
        timeConverter: TimeConverter = TimeConverter()
    ) {
        self.configuration = configuration
        self.environment = environment
        self.factoryOptionsTemplate = factoryOptionsTemplate
        self.timeConverter = timeConverter
    }

    /// 执行完整自检流程，若配置了 `reportPath` 则将 JSON 报告写入磁盘。
    public func run() async throws -> ASRSelfCheckReport {
        let isoFormatter = ISO8601DateFormatter()
        let startedAt = isoFormatter.string(from: Date())
        let runStartTicks = mach_absolute_time()

        // 确保隔离 workDir 存在（不触碰真实用户目录）
        try? FileManager.default.createDirectory(
            atPath: configuration.workDir,
            withIntermediateDirectories: true
        )

        let cleanedHotwords = ASRSelfCheckEvaluator.resolveCleanedHotwords(configuration.hotwords)
        let referenceText = try loadReferenceText()

        // 加载音频文件
        let wavURL = URL(fileURLWithPath: configuration.wavPath)
        guard FileManager.default.fileExists(atPath: wavURL.path),
              let (pcmBuffer, audioDurationSec) = Self.loadAudioBuffer(from: wavURL)
        else {
            // 若素材不存在或无法解码，所有请求引擎的检查项不能写成 pass，对输出项判 fail 以确保非零退出码
            var allChecks: [SelfCheckItem] = []
            for engine in configuration.engineSelection.engines {
                let prefix = ASRSelfCheckEvaluator.checkPrefix(for: engine)
                allChecks.append(contentsOf: ASRSelfCheckEvaluator.makeFailedEngineChecks(
                    prefix: prefix,
                    decision: nil,
                    errorDescription: "音频文件不存在或无法解码: \(configuration.wavPath)",
                    hasReference: referenceText != nil,
                    hasHotwords: !cleanedHotwords.isEmpty
                ))
            }
            let totalDuration = timeConverter.ticksToSeconds(mach_absolute_time() - runStartTicks)
            let report = ASRSelfCheckReport(
                startedAt: startedAt,
                durationSec: (totalDuration * 1000.0).rounded() / 1000.0,
                checks: allChecks,
                transcript: configuration.includeTranscript ? [:] : nil
            )
            if let reportPath = configuration.reportPath {
                try Self.writeReport(report, to: URL(fileURLWithPath: reportPath))
            }
            return report
        }

        var allChecks: [SelfCheckItem] = []
        var transcripts: [String: String] = [:]

        for engine in configuration.engineSelection.engines {
            let (engineChecks, engineTranscript) = await runSingleEngineCheck(
                engine: engine,
                pcmBuffer: pcmBuffer,
                audioDurationSec: audioDurationSec,
                cleanedHotwords: cleanedHotwords,
                referenceText: referenceText
            )
            allChecks.append(contentsOf: engineChecks)
            if let text = engineTranscript {
                let prefix = ASRSelfCheckEvaluator.checkPrefix(for: engine)
                transcripts[prefix] = text
            }
        }

        let totalDuration = timeConverter.ticksToSeconds(mach_absolute_time() - runStartTicks)
        let report = ASRSelfCheckReport(
            startedAt: startedAt,
            durationSec: (totalDuration * 1000.0).rounded() / 1000.0,
            checks: allChecks,
            transcript: configuration.includeTranscript ? transcripts : nil
        )

        if let reportPath = configuration.reportPath {
            try Self.writeReport(report, to: URL(fileURLWithPath: reportPath))
        }

        return report
    }

    // MARK: - 单引擎自检执行

    private func runSingleEngineCheck(
        engine: ASREngineKind,
        pcmBuffer: AVAudioPCMBuffer,
        audioDurationSec: Double,
        cleanedHotwords: [String],
        referenceText: String?
    ) async -> (checks: [SelfCheckItem], transcript: String?) {
        let prefix = ASRSelfCheckEvaluator.checkPrefix(for: engine)

        // 检查 AppleSpeech 在当前环境是否应 skip
        if engine == .appleSpeech {
            if environment.macOSMajorVersion < 26 {
                return (
                    ASRSelfCheckEvaluator.makeSkippedEngineChecks(
                        prefix: prefix,
                        reason: "当前系统版本 macOS \(environment.macOSMajorVersion) 低于 AppleSpeech 所需 macOS 26，跳过检查"
                    ),
                    nil
                )
            }
            if !environment.isAppleSpeechAvailable {
                return (
                    ASRSelfCheckEvaluator.makeSkippedEngineChecks(
                        prefix: prefix,
                        reason: "当前机器 SpeechTranscriber.isAvailable 为 false，跳过 AppleSpeech 检查"
                    ),
                    nil
                )
            }
            let localeSupported = await environment.isAppleSpeechLocaleSupported(Locale(identifier: "zh-CN"))
            if !localeSupported {
                return (
                    ASRSelfCheckEvaluator.makeSkippedEngineChecks(
                        prefix: prefix,
                        reason: "当前系统 SpeechTranscriber 不支持 zh-CN 语言区域，跳过 AppleSpeech 检查"
                    ),
                    nil
                )
            }
        }

        let config = ASRConfig(
            locale: Locale(identifier: "zh-CN"),
            hotwords: cleanedHotwords,
            engine: engine,
            speaker: .remote
        )

        var factoryOptions = factoryOptionsTemplate
        factoryOptions.modelName = configuration.modelName ?? factoryOptionsTemplate.modelName ?? WhisperEngine.defaultModelName
        factoryOptions.modelFolder = configuration.modelFolder ?? factoryOptionsTemplate.modelFolder
        factoryOptions.allowFallback = false
        factoryOptions.useDefaultEngine = false

        // 为 Whisper 自检默认开启中间推理（enableInterimResults = true），以便验证 volatile.idStable，
        // 同时将 backlogDropThreshold 放宽至音频时长 + 15 秒，确保 accelerated 极速喂入时不丢弃待测音频。
        if engine == .whisper && factoryOptions.customWhisperBuilder == nil {
            let whisperBackend = factoryOptions.whisperBackend
            let scriptNormalizer = factoryOptions.scriptNormalizer
            let enableNorm = factoryOptions.enableScriptNormalization
            let maxPromptTokens = factoryOptions.maxPromptTokens
            let weightedHotwords = factoryOptions.weightedHotwords
            let repThreshold = factoryOptions.promptRepetitionSimilarityThreshold
            let bufferLimit = factoryOptions.whisperBufferLimit

            factoryOptions.customWhisperBuilder = { effectiveConfig, opts in
                let whisperOpts = WhisperEngineOptions(
                    backlogDropThreshold: max(20.0, audioDurationSec + 15.0),
                    enableInterimResults: true,
                    interimInterval: 0.8,
                    minInterimAudioDuration: 0.5,
                    enableScriptNormalization: enableNorm,
                    maxPromptTokens: maxPromptTokens,
                    weightedHotwords: weightedHotwords,
                    promptRepetitionSimilarityThreshold: repThreshold
                )
                return WhisperEngine(
                    config: effectiveConfig,
                    modelName: opts.modelName,
                    modelFolder: opts.modelFolder,
                    backend: whisperBackend,
                    bufferLimit: bufferLimit,
                    options: whisperOpts,
                    scriptNormalizer: scriptNormalizer
                )
            }
        }

        let transcriber: any Transcriber
        let decision: ASRFactoryDecision
        do {
            (transcriber, decision) = try await ASRFactory.makeWithDecision(
                config: config,
                options: factoryOptions,
                environment: environment
            )
        } catch {
            return (
                ASRSelfCheckEvaluator.makeFailedEngineChecks(
                    prefix: prefix,
                    decision: nil,
                    errorDescription: String(describing: error),
                    hasReference: referenceText != nil,
                    hasHotwords: !cleanedHotwords.isEmpty
                ),
                nil
            )
        }

        let sessionOrigin = mach_absolute_time()
        let currentFedAudioSec = OSAllocatedUnfairLock(initialState: 0.0)

        do {
            try await transcriber.start(sessionOrigin: sessionOrigin)
        } catch {
            return (
                ASRSelfCheckEvaluator.makeFailedEngineChecks(
                    prefix: prefix,
                    decision: decision,
                    errorDescription: "start 失败: \(error)",
                    hasReference: referenceText != nil,
                    hasHotwords: !cleanedHotwords.isEmpty
                ),
                nil
            )
        }

        let engineStartTicks = mach_absolute_time()
        let timeConv = self.timeConverter

        let collectorTask = Task { () -> [ObservedSegmentEvent] in
            var observed: [ObservedSegmentEvent] = []
            for try await seg in transcriber.segments {
                let nowTicks = mach_absolute_time()
                let wallElapsed = timeConv.ticksToSeconds(
                    nowTicks >= engineStartTicks ? nowTicks - engineStartTicks : 0
                )
                let fedSnapshot = currentFedAudioSec.withLock { $0 }

                observed.append(ObservedSegmentEvent(
                    segment: seg,
                    fedAudioDurationSec: fedSnapshot,
                    wallClockElapsedSec: wallElapsed
                ))
            }
            return observed
        }

        // 按 chunkDurationSec 分块喂入音频
        let sampleRate = pcmBuffer.format.sampleRate
        let chunkFrames = max(1, Int(sampleRate * configuration.chunkDurationSec))
        let totalFrames = Int(pcmBuffer.frameLength)
        var offset = 0
        var chunkIdx = 0

        while offset < totalFrames {
            let len = min(chunkFrames, totalFrames - offset)
            if let chunkBuf = AVAudioPCMBuffer(
                pcmFormat: pcmBuffer.format,
                frameCapacity: AVAudioFrameCount(len)
            ) {
                chunkBuf.frameLength = AVAudioFrameCount(len)
                if let src = pcmBuffer.floatChannelData, let dst = chunkBuf.floatChannelData {
                    for ch in 0..<Int(pcmBuffer.format.channelCount) {
                        dst[ch].update(from: src[ch].advanced(by: offset), count: len)
                    }
                }
                let chunkStartSec = Double(offset) / sampleRate
                let chunkDurSec = Double(len) / sampleRate
                let chunkHostTime = sessionOrigin + timeConverter.secondsToTicks(chunkStartSec)

                currentFedAudioSec.withLock { $0 = chunkStartSec + chunkDurSec }

                transcriber.feed(TimedBuffer(buffer: chunkBuf, hostTime: chunkHostTime))

                if configuration.feedMode == .realtime {
                    let sleepNs = UInt64(chunkDurSec * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: sleepNs)
                } else {
                    // 给予后台推理任务调度时间片，以便中间推理（volatile）与流式回调有序推进
                    let yieldNs: UInt64 = (engine == .whisper) ? 35_000_000 : 15_000_000
                    try? await Task.sleep(nanoseconds: yieldNs)
                }
            }
            offset += len
            chunkIdx += 1
        }

        await transcriber.finish()

        let observedEvents: [ObservedSegmentEvent]
        do {
            observedEvents = try await collectorTask.value
        } catch {
            return (
                ASRSelfCheckEvaluator.makeFailedEngineChecks(
                    prefix: prefix,
                    decision: decision,
                    errorDescription: "segments 流异常结束: \(error)",
                    hasReference: referenceText != nil,
                    hasHotwords: !cleanedHotwords.isEmpty
                ),
                nil
            )
        }

        let allSegments = observedEvents.map(\.segment)
        let checks = Self.buildEngineChecks(
            prefix: prefix,
            decision: decision,
            events: observedEvents,
            audioDurationSec: audioDurationSec,
            feedMode: configuration.feedMode,
            referenceText: referenceText,
            hotwords: cleanedHotwords
        )
        let finalTranscript = allSegments.filter(\.isFinal).map(\.text).joined()
        return (checks, finalTranscript)
    }

    /// 组装单引擎完整 9 项自检结果。
    public static func buildEngineChecks(
        prefix: String,
        decision: ASRFactoryDecision,
        events: [ObservedSegmentEvent],
        audioDurationSec: Double,
        feedMode: BenchmarkFeedMode,
        referenceText: String?,
        hotwords: [String],
        scriptNormalizer: any ChineseScriptNormalizing = ChineseScriptNormalizer.shared
    ) -> [SelfCheckItem] {
        let segments = events.map(\.segment)
        let decisionItem = ASRSelfCheckEvaluator.evaluateEngineDecision(
            prefix: prefix,
            decision: decision
        )
        let (finalCountItem, latencyItem) = ASRSelfCheckEvaluator.evaluateOutputMetrics(
            prefix: prefix,
            events: events,
            feedMode: feedMode
        )
        let timelineItem = ASRSelfCheckEvaluator.evaluateTimelineMonotonic(
            prefix: prefix,
            segments: segments,
            audioDurationSec: audioDurationSec
        )
        let dedupItem = ASRSelfCheckEvaluator.evaluateAdjacentRepeat(
            prefix: prefix,
            segments: segments
        )
        let scriptItem = ASRSelfCheckEvaluator.evaluateTraditionalScript(
            prefix: prefix,
            segments: segments,
            normalizer: scriptNormalizer
        )
        let volatileItem = ASRSelfCheckEvaluator.evaluateVolatileIdStability(
            prefix: prefix,
            segments: segments
        )
        let cerItem = ASRSelfCheckEvaluator.evaluateAccuracyCER(
            prefix: prefix,
            segments: segments,
            referenceText: referenceText
        )
        let hotwordsItem = ASRSelfCheckEvaluator.evaluateHotwordsHitRate(
            prefix: prefix,
            segments: segments,
            hotwords: hotwords
        )

        return [
            decisionItem,
            finalCountItem,
            latencyItem,
            timelineItem,
            dedupItem,
            scriptItem,
            volatileItem,
            cerItem,
            hotwordsItem,
        ]
    }

    // MARK: - 辅助 I/O 方法

    private func loadReferenceText() throws -> String? {
        if let overrideText = configuration.referenceTextOverride {
            return overrideText
        }
        guard let refPath = configuration.referencePath, !refPath.isEmpty else {
            return nil
        }
        return try String(contentsOfFile: refPath, encoding: .utf8)
    }

    /// 加载 WAV 音频并转换为 16kHz 单声道 Float32 Buffer。
    public static func loadAudioBuffer(from url: URL) -> (AVAudioPCMBuffer, Double)? {
        guard let audioFile = try? AVAudioFile(forReading: url) else { return nil }
        let format = audioFile.processingFormat
        let frameCount = AVAudioFrameCount(audioFile.length)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
        else {
            return nil
        }
        guard (try? audioFile.read(into: buffer)) != nil else { return nil }

        let duration = Double(buffer.frameLength) / buffer.format.sampleRate
        if let standard = try? AudioConverter.convert(
            buffer: buffer,
            to: AudioConverter.standard16kMonoFloat32
        ) {
            return (standard, duration)
        }
        return (buffer, duration)
    }

    /// 将自检报告编码为格式化 UTF-8 JSON 并写入指定路径。
    public static func writeReport(_ report: ASRSelfCheckReport, to url: URL) throws {
        let parentDir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        try data.write(to: url, options: .atomic)
    }
}
