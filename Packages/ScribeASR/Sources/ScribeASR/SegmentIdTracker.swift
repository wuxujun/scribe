import Foundation
import ScribeCore

/// 管理并维护转写片段稳定唯一 ID 的追踪器。
///
/// ### 核心职责
/// 负责为 `WhisperEngine` 的中间推理（volatile 草稿）与窗口结束推理（final 确定片段）分配和延续稳定 ID，
/// 确保同一句话从第一个 volatile 到最终 final 始终共享同一个 `UUID`，即使经历窗口切换与重叠去重后依然保持稳定。
///
/// ### ID 分配与延续规则
/// 1. **前缀匹配与时序邻近优先（Prefix & Temporal Match）**：
///    当新推理出的候选片段到达时，优先比对当前活跃草稿池（`activeDrafts`）：
///    - 若候选片段的规范化文本与某个活跃草稿存在前缀包含关系（例如 `"你好"` → `"你好，今天"`），
///      且时间区间重叠或起始时间偏差在容忍阈值内（默认 <= 2.0 秒），判定为同一句话的演进，复用该活跃草稿的 `id`。
/// 2. **时序重叠修正兜底（Temporal Overlap Fallback）**：
///    若因模型上下文调整导致句首字词被微调（如 `"他"` → `"她"`），导致规范化文本未直接命中前缀，
///    但起始时间与某活跃草稿高度重合（偏差 <= 1.0 秒），仍判定为对应同一时间槽的同一句话，延续其 `id`。
/// 3. **新句分配（New Sentence Allocation）**：
///    若既未命中前缀亦无时序重叠，视为新出现的句子，分配全新生成的 `UUID` 并加入活跃草稿池。
/// 4. **Final 锁定与退休（Final Confirmation & Retirement）**：
///    - 当某个片段以 `isFinal == true` 输出时，继承对应活跃草稿的 `id`，将该 `id` 记录入 `finalizedIds`，
///      并从活跃草稿池中移除；
///    - `finalizedIds` 记录的 id 绝不会再次以 volatile 形式输出（严格遵守「句子被 final 确认后不再输出 volatile」）；
/// 5. **跨窗口延续（Cross-Window Continuity）**：
///    - 窗口步进并经过 `TextOverlapDeduplicator` 裁剪后，已 final 锁定的前窗文本被剥离。
///      若跨窗口未完成的句子继续延伸且未被 final 锁定（`end > lastFinalEnd`），其活跃草稿在窗口切换后予以保留，
///      允许后一个窗口的中间推理与 final 推理继续延续同一个 `id`。
///
/// ### 草稿生命周期与孤立清理约定（Option B 说明）
/// ScribeCore 的 `Segment` 为单向数据流模型，无 `remove` 变更语义。若某个 volatile 草稿因模型在后续更长上下文中自我修正/丢弃
/// （或在重叠去重中被完全消除）：
/// 1. 引擎端将该草稿从活跃池中注销，不再为该 `id` 发送任何 volatile 或虚假 final；
/// 2. 下游展示层（如 `SubtitleViewModel` / UI）与会话管理器（`SessionManager`）约定在超时、清屏或收到新会话推进时清理未决草稿；
/// 3. 存储层（`ScribeStorage`）天然只落盘 `isFinal == true` 的记录，孤立草稿绝不污染数据库。
public final class SegmentIdTracker: @unchecked Sendable {
    /// 活跃草稿记录。
    public struct ActiveDraft: Sendable {
        public let id: UUID
        public var text: String
        public var start: TimeInterval
        public var end: TimeInterval

        public init(id: UUID, text: String, start: TimeInterval, end: TimeInterval) {
            self.id = id
            self.text = text
            self.start = start
            self.end = end
        }
    }

    private var activeDrafts: [ActiveDraft] = []
    private var finalizedIds: Set<UUID> = []
    private let lock = NSLock()
    private let maxFinalizedIdsCount: Int

    /// 创建 ID 追踪器实例。
    /// - Parameter maxFinalizedIdsCount: 记录已 final 确认 ID 的上限（默认 1024）。
    public init(maxFinalizedIdsCount: Int = 1024) {
        self.maxFinalizedIdsCount = max(64, maxFinalizedIdsCount)
    }

    /// 重置追踪器状态（会话重启时调用）。
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        activeDrafts.removeAll()
        finalizedIds.removeAll()
    }

    /// 当前活跃草稿数量（用于测试观察）。
    public var activeDraftCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeDrafts.count
    }

    /// 已确定 final 的 ID 集合（用于测试观察）。
    public var finalizedIdSet: Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return finalizedIds
    }

    /// 为一批去重后的片段分配稳定 ID。
    /// - Parameters:
    ///   - segments: 已经过去重与时间戳校准的片段列表。
    ///   - isFinal: 是否为窗口最终确认片段。
    ///   - lastFinalEnd: 迄今已输出 final 片段的最大结束时间（用于跨窗清理）。
    /// - Returns: 带有稳定延续 ID 的片段列表。
    public func assignStableIds(
        to segments: [Segment],
        isFinal: Bool,
        lastFinalEnd: TimeInterval = 0.0
    ) -> [Segment] {
        lock.lock()
        defer { lock.unlock() }

        var result: [Segment] = []
        var remainingDrafts = activeDrafts
        var nextActiveDrafts: [ActiveDraft] = []

        for seg in segments {
            let segNorm = TextOverlapDeduplicator.normalizeToCharacters(seg.text)
            var matchedIndex: Int?

            // 1. 优先文本前缀/包含匹配 + 时间相近
            for (index, draft) in remainingDrafts.enumerated() {
                let draftNorm = TextOverlapDeduplicator.normalizeToCharacters(draft.text)
                let timeDiff = abs(seg.start - draft.start)
                let timeClose = timeDiff <= 2.0 || (seg.start <= draft.end + 0.5 && seg.end >= draft.start)

                if timeClose && isPrefixOrContinuation(cand: segNorm, draft: draftNorm) {
                    matchedIndex = index
                    break
                }
            }

            // 2. 兜底：若前缀未直接命中，但在极接近的时间槽（<= 1.0s），视为同一句修正
            if matchedIndex == nil {
                for (index, draft) in remainingDrafts.enumerated() {
                    let timeDiff = abs(seg.start - draft.start)
                    if timeDiff <= 1.0 {
                        matchedIndex = index
                        break
                    }
                }
            }

            var assignedId: UUID
            if let idx = matchedIndex {
                let matchedDraft = remainingDrafts.remove(at: idx)
                assignedId = matchedDraft.id
            } else {
                assignedId = UUID()
            }

            // 规则约束：句子被 final 确认后，不再以该 id 输出 volatile
            if !isFinal && finalizedIds.contains(assignedId) {
                assignedId = UUID()
            }

            let outputSeg = Segment(
                id: assignedId,
                speaker: seg.speaker,
                start: seg.start,
                end: seg.end,
                text: seg.text,
                isFinal: isFinal,
                confidence: seg.confidence
            )
            result.append(outputSeg)

            if isFinal {
                finalizedIds.insert(assignedId)
                if finalizedIds.count > maxFinalizedIdsCount {
                    finalizedIds.remove(finalizedIds.first!)
                }
            } else {
                nextActiveDrafts.append(ActiveDraft(
                    id: assignedId,
                    text: seg.text,
                    start: seg.start,
                    end: seg.end
                ))
            }
        }

        if isFinal {
            // 当 final 执行完毕后：
            // 对于未被本次 final 匹配到的草稿：
            // - 若其 end <= lastFinalEnd，说明处于已终结的时间区间内但未生成对应 final，注销清理；
            // - 若其 end > lastFinalEnd，保留给下一个窗口继续延续。
            var preservedDrafts: [ActiveDraft] = []
            for draft in remainingDrafts {
                if draft.end > lastFinalEnd + 1e-4 {
                    preservedDrafts.append(draft)
                }
            }
            activeDrafts = preservedDrafts
        } else {
            activeDrafts = nextActiveDrafts
        }

        return result
    }

    private func isPrefixOrContinuation(cand: [Character], draft: [Character]) -> Bool {
        guard !cand.isEmpty && !draft.isEmpty else { return false }
        if cand.starts(with: draft) || draft.starts(with: cand) {
            return true
        }
        let commonPrefixLength = zip(cand, draft).prefix(while: { $0 == $1 }).count
        return commonPrefixLength >= min(2, min(cand.count, draft.count))
    }
}
