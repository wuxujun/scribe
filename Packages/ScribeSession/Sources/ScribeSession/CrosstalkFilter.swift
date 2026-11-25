import Foundation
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
        if s1.isEmpty && s2.isEmpty { return 1.0 }
        if s1.isEmpty || s2.isEmpty { return 0.0 }
        let distance = levenshteinDistance(s1, s2)
        let maxLen = max(s1.count, s2.count)
        return 1.0 - (Double(distance) / Double(maxLen))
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

    /// 短句防误杀阈值：归一化后字符数小于该值不做判定直接放行，默认 4 个字符。
    /// - 如「好的」「嗯」「收到」等短句在两路中均常见，不作去重。
    public var minimumLength: Int

    /// 待判定 me final 片段的最大滞留等待时间（秒），默认 2.0 秒（按注入 Clock 计时）。
    /// - 超过该时长后强制放行，避免因远端沉默导致无限等待。
    public var maxHoldDuration: TimeInterval

    /// 远端历史 final 片段保留窗口大小（秒），默认 10.0 秒。
    /// - 超过该时间跨度的 remote final 从历史缓存中修剪，防止内存无限增长。
    public var remoteHistoryWindow: TimeInterval

    /// 创建串音去重配置。
    /// - Parameters:
    ///   - isEnabled: 是否启用，默认 true。
    ///   - timeOffset: 允许的时间重叠偏移（秒），默认 0.3。
    ///   - similarityThreshold: 文本相似度阈值，默认 0.8。
    ///   - minimumLength: 短句防误杀字符长度阈值，默认 4。
    ///   - maxHoldDuration: 待判定 me final 最大滞留时间（秒），默认 2.0。
    ///   - remoteHistoryWindow: 远端历史保留窗口大小（秒），默认 10.0。
    public init(
        isEnabled: Bool = true,
        timeOffset: TimeInterval = 0.3,
        similarityThreshold: Double = 0.8,
        minimumLength: Int = 4,
        maxHoldDuration: TimeInterval = 2.0,
        remoteHistoryWindow: TimeInterval = 10.0
    ) {
        self.isEnabled = isEnabled
        self.timeOffset = timeOffset
        self.similarityThreshold = similarityThreshold
        self.minimumLength = minimumLength
        self.maxHoldDuration = maxHoldDuration
        self.remoteHistoryWindow = remoteHistoryWindow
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

    /// 过滤器当前配置。
    public private(set) var configuration: CrosstalkFilterConfiguration

    /// 已丢弃的串音片段计数（可观测，用于调参）。
    public private(set) var droppedCount: Int = 0

    private let clockWrapper: any ClockWrapper

    /// 远端（对方）已知最大音频结束时间（秒）。
    private var remoteProgress: TimeInterval = 0.0

    /// 远端轨道是否已结束。
    private var remoteTrackEnded: Bool = false

    /// 待判定放行/丢弃的 me final 队列。
    private var pendingMeFinals: [PendingItem] = []

    /// 近期已输出的 remote final 历史缓存（用于与 me final 比较）。
    private var remoteFinalsHistory: [Segment] = []

    /// 已透传输出过 volatile 草稿的片段 ID 集合。
    private var knownVolatiles: Set<UUID> = []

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
            pendingMeFinals.removeAll(where: { $0.id == id })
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
        // 更新远端进度
        remoteProgress = max(remoteProgress, remoteSegment.end)

        var emitted: [MergedSegmentMutation] = []

        if remoteSegment.isFinal {
            // 加入历史记录
            remoteFinalsHistory.append(remoteSegment)
            pruneRemoteHistory()

            // 检查当前待定的 me final 是否有与此 remote final 构成串音的
            var stillPending: [PendingItem] = []
            for item in pendingMeFinals {
                if isCrosstalk(me: item.segment, remote: remoteSegment) {
                    // 命中串音：丢弃该 me 片段并发出 .remove
                    droppedCount += 1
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

        // 1. 短句防误杀：归一化字符数小于 minimumLength 不做去重判定，直接放行
        let normalized = TextNormalizer.normalize(meSegment.text)
        if normalized.count < configuration.minimumLength {
            return [.upsert(meSegment)]
        }

        // 2. 检查现有 remote 历史中是否已存在匹配的串音片段
        if let matchedRemote = remoteFinalsHistory.first(where: { isCrosstalk(me: meSegment, remote: $0) }) {
            _ = matchedRemote
            droppedCount += 1
            // 丢弃该 me final：输出 .remove 通知 UI 移除草稿（若有）
            return [.remove(meSegment.id)]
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
        return items.map { .upsert($0.segment) }
    }

    private func isCrosstalk(me: Segment, remote: Segment) -> Bool {
        // 时间重叠检查
        guard TextNormalizer.intervalsOverlap(
            start1: me.start,
            end1: me.end,
            start2: remote.start,
            end2: remote.end,
            offset: configuration.timeOffset
        ) else {
            return false
        }

        // 文本相似度检查
        let sim = TextNormalizer.similarity(me.text, remote.text)
        return sim >= configuration.similarityThreshold
    }

    private func pruneRemoteHistory() {
        let cutoff = remoteProgress - configuration.remoteHistoryWindow
        remoteFinalsHistory.removeAll(where: { $0.end < cutoff })
    }
}
