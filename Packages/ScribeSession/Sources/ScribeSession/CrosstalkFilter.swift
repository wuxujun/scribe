import Foundation
import os
import ScribeCore

/// 文本归一化与相似度计算工具。
public enum TextNormalizer {
    private static let ignoredCharacters: CharacterSet = {
        var set = CharacterSet.whitespacesAndNewlines
        set.formUnion(.punctuationCharacters)
        set.formUnion(.symbols)
        // 显式补充中文与全角常见标点符号
        set.insert(charactersIn: "，。！？；：（）「」『』、“”‘’《》【】……—～·、…—")
        return set
    }()

    /// 文本归一化处理。
    /// - 规则：
    ///   1. 全角字符转半角（通过 ICU transform `.fullwidthToHalfwidth`）；
    ///   2. 英文转小写（`lowercased()`）；
    ///   3. 去除所有中英文标点符号、空格与空白换行符。
    /// - Parameter text: 原始文本。
    /// - Returns: 归一化后的纯字符文本。
    public static func normalize(_ text: String) -> String {
        let halfWidth = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        let lower = halfWidth.lowercased()
        return String(lower.unicodeScalars.filter { !ignoredCharacters.contains($0) })
    }

    /// 计算两组字符序列之间的 Levenshtein 编辑距离。
    /// - Parameters:
    ///   - s1: 字符数组 1。
    ///   - s2: 字符数组 2。
    /// - Returns: 最小编辑距离（插入、删除、替换操作数）。
    public static func levenshteinDistance(_ s1: [Character], _ s2: [Character]) -> Int {
        let m = s1.count
        let n = s2.count
        if m == 0 { return n }
        if n == 0 { return m }

        var v0 = Array(0...n)
        var v1 = Array(repeating: 0, count: n + 1)

        for i in 0..<m {
            v1[0] = i + 1
            for j in 0..<n {
                let cost = (s1[i] == s2[j]) ? 0 : 1
                v1[j + 1] = min(v1[j] + 1, v0[j + 1] + 1, v0[j] + cost)
            }
            v0 = v1
        }
        return v0[n]
    }

    /// 计算两段原始文本归一化后的相似度（0.0 ~ 1.0）。
    ///
    /// ### 相似度计算公式
    /// 设归一化后的字符序列为 $s_1$ 与 $s_2$，长度分别为 $|s_1|$ 与 $|s_2|$：
    /// - 若 $|s_1| == 0$ 且 $|s_2| == 0$，定义相似度为 `1.0`；
    /// - 若其中之一为空，定义相似度为 `0.0`；
    /// - 否则：
    ///   $$\text{similarity}(s_1, s_2) = 1.0 - \frac{\text{Levenshtein}(s_1, s_2)}{\max(|s_1|, |s_2|)}$$
    /// - Parameters:
    ///   - text1: 文本 1。
    ///   - text2: 文本 2。
    /// - Returns: 相似度比例，取值区间 [0.0, 1.0]。
    public static func similarity(_ text1: String, _ text2: String) -> Double {
        let s1 = Array(normalize(text1))
        let s2 = Array(normalize(text2))
        return similarity(s1, s2)
    }

    /// 对已归一化字符数组计算整段相似度。
    static func similarity(_ s1: [Character], _ s2: [Character]) -> Double {
        if s1.isEmpty && s2.isEmpty { return 1.0 }
        if s1.isEmpty || s2.isEmpty { return 0.0 }
        let distance = levenshteinDistance(s1, s2)
        let maxLen = max(s1.count, s2.count)
        return 1.0 - (Double(distance) / Double(maxLen))
    }

    /// 使用半全局编辑距离（semi-global edit distance）计算较短查询文本在目标长文本任意连续子串中的最高相似度（0.0 ~ 1.0）。
    ///
    /// - Note: 允许目标文本前缀和后缀免费跳过（`dp[0][j] = 0`，最终取 `min_j dp[m][j]`），
    ///   适合捕获远端长句中的某一段漏入麦克风的串音片段。
    /// - Parameters:
    ///   - query: 较短的查询文本（如 me 片段）。
    ///   - target: 较长的目标文本（如 remote 片段）。
    /// - Returns: 半全局相似度比例，取值区间 [0.0, 1.0]。
    public static func partialSimilarity(_ query: String, in target: String) -> Double {
        let s1 = Array(normalize(query))
        let s2 = Array(normalize(target))
        return partialSimilarity(s1, in: s2)
    }

    /// 对已归一化字符数组计算半全局相似度。
    static func partialSimilarity(_ s1: [Character], in s2: [Character]) -> Double {
        if s1.isEmpty && s2.isEmpty { return 1.0 }
        if s1.isEmpty || s2.isEmpty { return 0.0 }
        let m = s1.count
        let n = s2.count

        // dp[j] 表示 s1[0..<i] 与 s2[startCol[j]..<j] 的最小编辑距离
        var prev = Array(repeating: 0, count: n + 1)
        var curr = Array(repeating: 0, count: n + 1)
        var prevStart = Array(0...n)
        var currStart = Array(repeating: 0, count: n + 1)

        for i in 1...m {
            curr[0] = i
            currStart[0] = 0
            for j in 1...n {
                let cost = (s1[i - 1] == s2[j - 1]) ? 0 : 1
                let diag = prev[j - 1] + cost
                let up = prev[j] + 1
                let left = curr[j - 1] + 1

                if diag <= up && diag <= left {
                    curr[j] = diag
                    currStart[j] = prevStart[j - 1]
                } else if up <= left {
                    curr[j] = up
                    currStart[j] = prevStart[j]
                } else {
                    curr[j] = left
                    currStart[j] = currStart[j - 1]
                }
            }
            swap(&prev, &curr)
            swap(&prevStart, &currStart)
        }

        var bestSim = 0.0
        for j in 0...n {
            let dist = prev[j]
            let span = j - prevStart[j]
            let denom = max(m, span)
            let sim = denom > 0 ? max(0.0, 1.0 - (Double(dist) / Double(denom))) : 0.0
            if sim > bestSim {
                bestSim = sim
            }
        }
        return bestSim
    }

    /// 判断短查询字符序列是否在目标窗口内按序紧凑出现（子序列跨度 ≤ `2 * query.count`）。
    /// - Parameters:
    ///   - query: 查询字符数组（非空）。
    ///   - window: 目标字符切片窗口。
    /// - Returns: 若存在按序匹配且总跨度（`lastIdx - firstIdx + 1`）不超过 `2 * query.count`，返回 true。
    public static func isCompactSubsequence(_ query: [Character], in window: ArraySlice<Character>) -> Bool {
        guard !query.isEmpty, window.count >= query.count else { return false }
        let maxSpan = 2 * query.count

        for startIdx in window.indices where window[startIdx] == query[0] {
            if query.count == 1 {
                return true
            }
            var qIdx = 1
            var cursor = window.index(after: startIdx)
            while cursor < window.endIndex && qIdx < query.count {
                if window[cursor] == query[qIdx] {
                    qIdx += 1
                    if qIdx == query.count {
                        let span = window.distance(from: startIdx, to: cursor) + 1
                        if span <= maxSpan {
                            return true
                        }
                        break
                    }
                }
                cursor = window.index(after: cursor)
            }
        }
        return false
    }

    /// 判断两个时间区间在允许的时间偏移（tolerance）下是否发生重叠。
    /// - Parameters:
    ///   - start1: 区间 1 起始时间（秒）。
    ///   - end1: 区间 1 结束时间（秒）。
    ///   - start2: 区间 2 起始时间（秒）。
    ///   - end2: 区间 2 结束时间（秒）。
    ///   - offset: 允许的时间偏差（秒），默认 0.3 秒。
    /// - Returns: 若两区间相交或间隔在 offset 之内，返回 true。
    public static func intervalsOverlap(
        start1: TimeInterval,
        end1: TimeInterval,
        start2: TimeInterval,
        end2: TimeInterval,
        offset: TimeInterval
    ) -> Bool {
        (start1 - offset <= end2) && (start2 - offset <= end1)
    }
}

/// 串音去重过滤器配置。
public struct CrosstalkFilterConfiguration: Sendable, Equatable {
    /// 是否启用串音去重过滤器。
    /// - 戴耳机时可关闭（直通模式，不持有也不丢弃任何片段）。默认开启（true）。
    public var isEnabled: Bool

    /// 判定时间重叠时允许的时间偏差（秒），默认 0.3 秒（待实测）。
    /// - 允许 me.start - offset <= remote.end && remote.start - offset <= me.end。
    public var timeOffset: TimeInterval

    /// 判定为串音的文本相似度阈值（0.0 ~ 1.0），默认 0.8（待实测）。
    /// - 相似度 >= similarityThreshold 判定为串音。
    public var similarityThreshold: Double

    /// me 短于 remote 时使用的半全局包含相似度阈值（0.0 ~ 1.0），默认 0.55。
    /// - 当整段相似度未命中且 `me.count < remote.count` 时，使用 `TextNormalizer.partialSimilarity(_:in:)` 判定。
    public var partialSimilarityThreshold: Double

    /// 短句防误杀阈值：归一化后字符数小于该值使用短片段紧凑子序列策略，默认 4 个字符。
    /// - 长度 ≤ 1 的片段直接放行；2–3 字片段仅在满足严格时空与紧凑子序列条件时判为串音。
    public var minimumLength: Int

    /// 待判定 me final 片段的最大滞留等待时间（秒），默认 5.0 秒（按注入 Clock 计时）。
    /// - 超过该时长后强制放行，避免因远端沉默导致无限等待。
    public var maxHoldDuration: TimeInterval

    /// 远端历史 final 片段保留窗口大小（秒），默认 10.0 秒。
    /// - 超过该时间跨度的 remote final 从历史缓存中修剪，防止内存无限增长。
    public var remoteHistoryWindow: TimeInterval

    /// 超时放行前与活跃 remote volatile 预判使用的半全局相似度阈值（0.0 ~ 1.0），默认 0.6。
    public var volatilePartialSimilarityThreshold: Double

    /// 超时或溢出放行的 me final 事后撤回窗口大小（秒），默认 40.0 秒。
    public var retractionWindow: TimeInterval

    /// 创建串音去重配置。
    /// - Parameters:
    ///   - isEnabled: 是否启用，默认 true。
    ///   - timeOffset: 允许的时间重叠偏移（秒），默认 0.3。
    ///   - similarityThreshold: 文本相似度阈值，默认 0.8。
    ///   - partialSimilarityThreshold: 半全局包含相似度阈值，默认 0.55。
    ///   - minimumLength: 短句防误杀字符长度阈值，默认 4。
    ///   - maxHoldDuration: 待判定 me final 最大滞留时间（秒），默认 5.0。
    ///   - remoteHistoryWindow: 远端历史保留窗口大小（秒），默认 10.0。
    ///   - volatilePartialSimilarityThreshold: 超时前与 remote volatile 预判相似度阈值，默认 0.6。
    ///   - retractionWindow: 事后撤回窗口大小（秒），默认 40.0。
    public init(
        isEnabled: Bool = true,
        timeOffset: TimeInterval = 0.3,
        similarityThreshold: Double = 0.8,
        partialSimilarityThreshold: Double = 0.55,
        minimumLength: Int = 4,
        maxHoldDuration: TimeInterval = 5.0,
        remoteHistoryWindow: TimeInterval = 10.0,
        volatilePartialSimilarityThreshold: Double = 0.6,
        retractionWindow: TimeInterval = 40.0
    ) {
        self.isEnabled = isEnabled
        self.timeOffset = timeOffset
        self.similarityThreshold = similarityThreshold
        self.partialSimilarityThreshold = partialSimilarityThreshold
        self.minimumLength = minimumLength
        self.maxHoldDuration = maxHoldDuration
        self.remoteHistoryWindow = remoteHistoryWindow
        self.volatilePartialSimilarityThreshold = volatilePartialSimilarityThreshold
        self.retractionWindow = retractionWindow
    }
}

/// 扬声器外放麦克风回声串音去重过滤器（Actor）。
///
/// ### 设计背景与原理
/// 外放时扬声器播放的对方声音（remote）会被麦克风录入，导致我方通道（me）出现与对方内容高度相同的重复片段。
/// 本过滤器挂接在 `SegmentMerger` 输出流扩展点上：
/// 1. **相似度判定**：中文按字符比较，先归一化（去标点、空格、全角转半角、英文小写），
///    使用 Levenshtein 编辑距离计算相似度；相似度 >= 阈值（默认 0.8，待实测）且时间重叠（±0.3s）时判定为串音并丢弃。
/// 2. **短句防误杀**：归一化字符数小于 `minimumLength`（默认 4 个字符，如「好的」「嗯」）不进行判定，直接放行。
/// 3. **到达时序容差与短暂持有**：由于转写延迟差异，对方 remote 片段可能比麦克风录到的 me 片段晚到。
///    过滤器对尚未确定是否为串音的 me final 进行短暂持有，直到：
///    - remote 进度推进越过 `me.end + timeOffset`；
///    - 或持有时间达到 `maxHoldDuration`（默认 2.0 秒，按 Clock 计时）；
///    - 或 remote 轨道结束。
/// 4. **volatile 草稿透传与撤销**：me 的 volatile 草稿直接透传以保证 UI 实时响应；
///    若后续对应的 me final 被判为串音丢弃，输出 `.remove(id)` 通知 UI 撤回草稿展示。
/// 5. **开关与可观测**：支持配置 `isEnabled`（戴耳机时直通）；提供 `droppedCount` 供指标监控与调优。
public actor CrosstalkFilter: MergedSegmentFilter {
    private struct PendingItem: Identifiable {
        var segment: Segment
        var arrivalTime: Duration
        var hadPriorVolatile: Bool
        var id: UUID { segment.id }
    }

    private struct ReleasedItem {
        var segment: Segment
        var releasedAt: Duration
    }

    private struct MatchResult {
        let reason: String
        let score: Double
    }

    private let logger = Logger(subsystem: "com.scribe.session", category: "CrosstalkFilter")

    /// 过滤器当前配置。
    public private(set) var configuration: CrosstalkFilterConfiguration

    /// 已丢弃的串音片段计数（可观测，用于调参）。
    public private(set) var droppedCount: Int = 0

    private let clockWrapper: any ClockWrapper

    /// 远端（对方）已知最大音频结束时间（秒），仅由 remote final 推进。
    private var remoteProgress: TimeInterval = 0.0

    /// 远端轨道是否已结束。
    private var remoteTrackEnded: Bool = false

    /// 待判定放行/丢弃的 me final 队列。
    private var pendingMeFinals: [PendingItem] = []

    /// 近期已输出的 remote final 历史缓存（用于与 me final 比较）。
    private var remoteFinalsHistory: [Segment] = []

    /// 近期活跃的 remote volatile 缓存（用于短片段比对）。
    private var remoteVolatiles: [UUID: Segment] = [:]

    /// 已透传输出过 volatile 草稿的片段 ID 集合。
    private var knownVolatiles: Set<UUID> = []

    /// 因超时或溢出放行的 me final 缓存（用于远端晚到时事后撤回）。
    private var releasedMeFinals: [ReleasedItem] = []

    /// 已撤回过的片段 ID 集合，防止重复发出 `.remove`。
    private var retractedIDs: Set<UUID> = []

    /// 创建串音去重过滤器。
    /// - Parameters:
    ///   - configuration: 过滤器配置，默认开启。
    ///   - clock: 注入的时间时钟，默认 `ContinuousClock()`；测试中使用 `TestClock`。
    public init(
        configuration: CrosstalkFilterConfiguration = .init(),
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.configuration = configuration
        self.clockWrapper = eraseClockToWrapper(clock)
    }

    /// 更新过滤器配置。
    /// - Parameter newConfig: 新配置。若关闭则立即放行所有待定片段。
    public func updateConfiguration(_ newConfig: CrosstalkFilterConfiguration) -> [MergedSegmentMutation] {
        let wasEnabled = configuration.isEnabled
        self.configuration = newConfig
        if wasEnabled && !newConfig.isEnabled {
            return flushAllPending()
        }
        return []
    }

    /// 启用或关闭过滤器开关。
    public func setEnabled(_ enabled: Bool) -> [MergedSegmentMutation] {
        var newConfig = configuration
        newConfig.isEnabled = enabled
        return updateConfiguration(newConfig)
    }

    /// 重置丢弃计数。
    public func resetDroppedCount() {
        droppedCount = 0
    }

    // MARK: - MergedSegmentFilter Conformance

    public func filter(_ mutation: MergedSegmentMutation) async -> MergedSegmentMutation? {
        let results = await process(mutation)
        return results.first
    }

    public func process(_ mutation: MergedSegmentMutation) async -> [MergedSegmentMutation] {
        guard configuration.isEnabled else {
            return [mutation]
        }

        switch mutation {
        case let .remove(id):
            knownVolatiles.remove(id)
            remoteVolatiles.removeValue(forKey: id)
            pendingMeFinals.removeAll(where: { $0.id == id })
            releasedMeFinals.removeAll(where: { $0.segment.id == id })
            return [mutation]

        case let .upsert(segment):
            if segment.speaker == .remote {
                return handleRemoteSegment(segment)
            } else {
                return handleMeSegment(segment)
            }
        }
    }

    public func trackDidFinish(speaker: Speaker) async -> [MergedSegmentMutation] {
        guard configuration.isEnabled else { return [] }
        if speaker == .remote {
            remoteTrackEnded = true
            return flushAllPending()
        }
        return []
    }

    public func tick() async -> [MergedSegmentMutation] {
        guard configuration.isEnabled else { return [] }
        return drainExpiredPending()
    }

    public func finish() async -> [MergedSegmentMutation] {
        guard configuration.isEnabled else { return [] }
        remoteTrackEnded = true
        return flushAllPending()
    }

    // MARK: - Private Logic

    private func handleRemoteSegment(_ remoteSegment: Segment) -> [MergedSegmentMutation] {
        var emitted: [MergedSegmentMutation] = []

        if remoteSegment.isFinal {
            // 仅由 remote final 推进远端进度
            remoteProgress = max(remoteProgress, remoteSegment.end)
            remoteVolatiles.removeValue(forKey: remoteSegment.id)

            // 加入历史记录
            remoteFinalsHistory.append(remoteSegment)
            pruneRemoteHistory()

            // 检查当前待定的 me final 是否有与此 remote final 构成串音的
            var stillPending: [PendingItem] = []
            for item in pendingMeFinals {
                if let match = evaluateCrosstalk(me: item.segment, remote: remoteSegment) {
                    // 命中串音：丢弃该 me 片段并发出 .remove
                    droppedCount += 1
                    logDropped(me: item.segment, remote: remoteSegment, reason: match.reason, score: match.score)
                    emitted.append(.remove(item.id))
                } else {
                    stillPending.append(item)
                }
            }
            pendingMeFinals = stillPending

            // 检查已超时/溢出放行的 me final 是否需要事后撤回
            let now = clockWrapper.now()
            pruneReleasedMeFinals(now: now)
            var remainingReleased: [ReleasedItem] = []
            for releasedItem in releasedMeFinals {
                let seg = releasedItem.segment
                if !retractedIDs.contains(seg.id),
                   let match = evaluateCrosstalk(me: seg, remote: remoteSegment)
                {
                    retractedIDs.insert(seg.id)
                    droppedCount += 1
                    logRetracted(me: seg, remote: remoteSegment, score: match.score)
                    emitted.append(.remove(seg.id))
                } else {
                    remainingReleased.append(releasedItem)
                }
            }
            releasedMeFinals = remainingReleased
        } else {
            remoteVolatiles[remoteSegment.id] = remoteSegment
            pruneRemoteHistory()

            // 短片段（2–3 字）也与 remote volatile 比对
            var stillPending: [PendingItem] = []
            for item in pendingMeFinals {
                let meNorm = Array(TextNormalizer.normalize(item.segment.text))
                if meNorm.count >= 2 && meNorm.count < configuration.minimumLength,
                   let match = evaluateShortCrosstalk(me: item.segment, meNorm: meNorm, remote: remoteSegment)
                {
                    droppedCount += 1
                    logDropped(me: item.segment, remote: remoteSegment, reason: match.reason, score: match.score)
                    emitted.append(.remove(item.id))
                } else {
                    stillPending.append(item)
                }
            }
            pendingMeFinals = stillPending
        }

        // 检查是否有待定 me 片段因 remote 进度跨过其 end + timeOffset 而解除嫌疑
        var remainingPending: [PendingItem] = []
        for item in pendingMeFinals {
            if remoteProgress >= (item.segment.end + configuration.timeOffset) {
                // 安全放行
                emitted.append(.upsert(item.segment))
            } else {
                remainingPending.append(item)
            }
        }
        pendingMeFinals = remainingPending

        // 远端片段自身始终正常输出
        emitted.append(.upsert(remoteSegment))
        return emitted
    }

    private func handleMeSegment(_ meSegment: Segment) -> [MergedSegmentMutation] {
        let now = clockWrapper.now()

        if !meSegment.isFinal {
            // volatile：直接透传输出，记录其已发射草稿
            knownVolatiles.insert(meSegment.id)
            return [.upsert(meSegment)]
        }

        // final 片段：
        let hadVolatile = knownVolatiles.contains(meSegment.id)
        knownVolatiles.remove(meSegment.id)

        // 1. 长度 <= 1 的极短片段直接放行
        let meNorm = Array(TextNormalizer.normalize(meSegment.text))
        if meNorm.count <= 1 {
            return [.upsert(meSegment)]
        }

        // 2. 检查现有 remote final 历史中是否已存在匹配的串音片段
        for remote in remoteFinalsHistory {
            if let match = evaluateCrosstalk(me: meSegment, meNorm: meNorm, remote: remote) {
                droppedCount += 1
                logDropped(me: meSegment, remote: remote, reason: match.reason, score: match.score)
                return [.remove(meSegment.id)]
            }
        }

        // 若为 2–3 字短片段，同时比对 remoteVolatiles
        if meNorm.count < configuration.minimumLength {
            for remote in remoteVolatiles.values {
                if let match = evaluateShortCrosstalk(me: meSegment, meNorm: meNorm, remote: remote) {
                    droppedCount += 1
                    logDropped(me: meSegment, remote: remote, reason: match.reason, score: match.score)
                    return [.remove(meSegment.id)]
                }
            }
        }

        // 3. 远端进度是否已跨越当前片段，且历史中没有匹配项：
        // 若远端流已结束，或远端进度已经越过 me.end + offset，则可确定不会再有对应的 remote 片段，直接放行
        if remoteTrackEnded || remoteProgress >= (meSegment.end + configuration.timeOffset) {
            return [.upsert(meSegment)]
        }

        // 4. 远端尚未推进到该时间：短暂持有等待 remote
        // 若队列中已有相同 id 的待定片段，替换更新
        if let idx = pendingMeFinals.firstIndex(where: { $0.id == meSegment.id }) {
            pendingMeFinals[idx].segment = meSegment
            pendingMeFinals[idx].arrivalTime = now
            pendingMeFinals[idx].hadPriorVolatile = hadVolatile
        } else {
            pendingMeFinals.append(PendingItem(segment: meSegment, arrivalTime: now, hadPriorVolatile: hadVolatile))
        }

        // 缓冲防溢出：若待定队列过大，强制释放最旧的
        if pendingMeFinals.count > 128 {
            let oldest = pendingMeFinals.removeFirst()
            logger.info(
                "CrosstalkFilter released me segment reason=\("buffer_overflow", privacy: .public) id=\(oldest.id.uuidString, privacy: .public) start=\(oldest.segment.start, privacy: .public) end=\(oldest.segment.end, privacy: .public) text=\(oldest.segment.text, privacy: .private)"
            )
            if configuration.retractionWindow > 0 {
                releasedMeFinals.append(ReleasedItem(segment: oldest.segment, releasedAt: now))
            }
            return [.upsert(oldest.segment)]
        }

        return []
    }

    private func drainExpiredPending() -> [MergedSegmentMutation] {
        let now = clockWrapper.now()
        let maxHoldDuration = Duration.milliseconds(Int(configuration.maxHoldDuration * 1000))

        var stillPending: [PendingItem] = []
        var released: [MergedSegmentMutation] = []

        for item in pendingMeFinals {
            let holdDuration = now - item.arrivalTime
            let isExpired = holdDuration >= maxHoldDuration
            let isBeyondProgress = remoteProgress >= (item.segment.end + configuration.timeOffset)

            if isExpired || isBeyondProgress || remoteTrackEnded {
                if isExpired && !isBeyondProgress && !remoteTrackEnded {
                    if let volMatch = evaluateVolatilePrecheck(me: item.segment) {
                        droppedCount += 1
                        logDropped(me: item.segment, remote: volMatch.remote, reason: "volatile_partial", score: volMatch.score)
                        released.append(.remove(item.id))
                        continue
                    }
                    logger.info(
                        "CrosstalkFilter released me segment reason=\("timeout", privacy: .public) id=\(item.id.uuidString, privacy: .public) start=\(item.segment.start, privacy: .public) end=\(item.segment.end, privacy: .public) text=\(item.segment.text, privacy: .private)"
                    )
                    if configuration.retractionWindow > 0 {
                        releasedMeFinals.append(ReleasedItem(segment: item.segment, releasedAt: now))
                    }
                }
                released.append(.upsert(item.segment))
            } else {
                stillPending.append(item)
            }
        }

        pendingMeFinals = stillPending
        return released
    }

    private func flushAllPending() -> [MergedSegmentMutation] {
        let items = pendingMeFinals
        pendingMeFinals.removeAll()
        releasedMeFinals.removeAll()
        return items.map { .upsert($0.segment) }
    }

    private func evaluateCrosstalk(me: Segment, remote: Segment) -> MatchResult? {
        let meNorm = Array(TextNormalizer.normalize(me.text))
        return evaluateCrosstalk(me: me, meNorm: meNorm, remote: remote)
    }

    private func evaluateCrosstalk(me: Segment, meNorm: [Character], remote: Segment) -> MatchResult? {
        if meNorm.count <= 1 {
            return nil
        }
        if meNorm.count < configuration.minimumLength {
            return evaluateShortCrosstalk(me: me, meNorm: meNorm, remote: remote)
        }

        // 常规片段（归一化 >= minimumLength）：先检查时间重叠
        guard TextNormalizer.intervalsOverlap(
            start1: me.start,
            end1: me.end,
            start2: remote.start,
            end2: remote.end,
            offset: configuration.timeOffset
        ) else {
            return nil
        }

        let remoteNorm = Array(TextNormalizer.normalize(remote.text))
        let sim = TextNormalizer.similarity(meNorm, remoteNorm)
        if sim >= configuration.similarityThreshold {
            return MatchResult(reason: "similarity", score: sim)
        }

        if meNorm.count < remoteNorm.count {
            let partial = TextNormalizer.partialSimilarity(meNorm, in: remoteNorm)
            if partial >= configuration.partialSimilarityThreshold {
                return MatchResult(reason: "partial", score: partial)
            }
        }

        return nil
    }

    private func evaluateShortCrosstalk(me: Segment, meNorm: [Character], remote: Segment) -> MatchResult? {
        let remoteNorm = Array(TextNormalizer.normalize(remote.text))
        guard remoteNorm.count >= configuration.minimumLength else {
            return nil
        }

        // me 时间必须完全落入 remote 区间（含 timeOffset）
        guard me.start >= (remote.start - configuration.timeOffset),
              me.end <= (remote.end + configuration.timeOffset) else {
            return nil
        }

        // 按时间比例在 remote 中定位窗口（±25%，至少 ±4 字）
        let n = remoteNorm.count
        let duration = remote.end - remote.start
        let window: ArraySlice<Character>
        if duration > 0 {
            let startRatio = min(1.0, max(0.0, (me.start - remote.start) / duration))
            let endRatio = min(1.0, max(0.0, (me.end - remote.start) / duration))
            let rawStart = Int(floor(startRatio * Double(n)))
            let rawEnd = Int(ceil(endRatio * Double(n)))
            let margin = max(4, Int(ceil(Double(n) * 0.25)))
            let lower = max(0, rawStart - margin)
            let upper = min(n, rawEnd + margin)
            guard lower < upper else { return nil }
            window = remoteNorm[lower..<upper]
        } else {
            window = remoteNorm[0..<n]
        }

        guard TextNormalizer.isCompactSubsequence(meNorm, in: window) else {
            return nil
        }
        return MatchResult(reason: "short_subseq", score: 1.0)
    }

    private func evaluateVolatilePrecheck(me: Segment) -> (remote: Segment, score: Double)? {
        let meNorm = Array(TextNormalizer.normalize(me.text))
        guard meNorm.count >= configuration.minimumLength else {
            return nil
        }

        for remote in remoteVolatiles.values {
            guard TextNormalizer.intervalsOverlap(
                start1: me.start,
                end1: me.end,
                start2: remote.start,
                end2: remote.end,
                offset: configuration.timeOffset
            ) else {
                continue
            }

            let remoteNorm = Array(TextNormalizer.normalize(remote.text))
            let sim = TextNormalizer.similarity(meNorm, remoteNorm)
            if sim >= configuration.similarityThreshold {
                return (remote, sim)
            }

            if meNorm.count < remoteNorm.count {
                let partial = TextNormalizer.partialSimilarity(meNorm, in: remoteNorm)
                if partial >= configuration.volatilePartialSimilarityThreshold {
                    return (remote, partial)
                }
            }
        }
        return nil
    }

    private func pruneReleasedMeFinals(now: Duration) {
        guard configuration.retractionWindow > 0 else {
            releasedMeFinals.removeAll()
            return
        }
        let windowDuration = Duration.milliseconds(Int(configuration.retractionWindow * 1000))
        let timelineCutoff = remoteProgress - configuration.retractionWindow
        releasedMeFinals.removeAll { item in
            (now - item.releasedAt) >= windowDuration || item.segment.end < timelineCutoff
        }
    }

    private func logDropped(me: Segment, remote: Segment, reason: String, score: Double) {
        logger.notice(
            "CrosstalkFilter dropped me segment reason=\(reason, privacy: .public) score=\(score, privacy: .public) me=[\(me.start, privacy: .public),\(me.end, privacy: .public)] remote=[\(remote.start, privacy: .public),\(remote.end, privacy: .public)] meText=\(me.text, privacy: .private) remoteText=\(remote.text, privacy: .private)"
        )
    }

    private func logRetracted(me: Segment, remote: Segment, score: Double) {
        logger.notice(
            "CrosstalkFilter retracted me segment reason=\("retracted", privacy: .public) score=\(score, privacy: .public) id=\(me.id.uuidString, privacy: .public) me=[\(me.start, privacy: .public),\(me.end, privacy: .public)] remote=[\(remote.start, privacy: .public),\(remote.end, privacy: .public)] meText=\(me.text, privacy: .private) remoteText=\(remote.text, privacy: .private)"
        )
    }

    private func pruneRemoteHistory() {
        let cutoff = remoteProgress - configuration.remoteHistoryWindow
        remoteFinalsHistory.removeAll(where: { $0.end < cutoff })
        remoteVolatiles = remoteVolatiles.filter { $0.value.end >= cutoff }
    }
}
