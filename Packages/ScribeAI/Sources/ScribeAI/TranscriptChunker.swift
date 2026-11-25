import Foundation
import ScribeCore

/// 长会议转写分块切片参数配置。
public struct ChunkingConfiguration: Sendable, Equatable {
    /// 单个分块允许的最大 Token 预算。
    ///
    /// 默认 3000 Token。
    /// 该值适合常见的 4k-8k 上下文限制，预留足够的模型 Prompt 与输出空间。
    public var maxTokenBudget: Int

    /// 相邻块之间的重叠 Token 预算。
    ///
    /// 默认 200 Token。
    /// 用于保留上下文语义连续性，防止在话题关键句处被硬性切断。
    public var overlapTokenBudget: Int

    /// 初始化分块配置。
    /// - Parameters:
    ///   - maxTokenBudget: 单块 Token 预算，默认 3000（最小有效值为 200）。
    ///   - overlapTokenBudget: 重叠 Token 预算，默认 200（不得大于单块预算的一半）。
    public init(
        maxTokenBudget: Int = 3000,
        overlapTokenBudget: Int = 200
    ) {
        self.maxTokenBudget = max(200, maxTokenBudget)
        self.overlapTokenBudget = max(0, min(overlapTokenBudget, self.maxTokenBudget / 2))
    }
}

/// 转写文本切片块。
public struct TranscriptChunk: Sendable, Identifiable, Equatable {
    /// 切片索引（0, 1, 2, ...）。
    public let id: Int
    /// 该切片包含的原始片段集合。
    public let segments: [Segment]
    /// 格式化后的转写文本。
    public let formattedText: String
    /// 估算的 Token 数量。
    public let estimatedTokens: Int
    /// 切片起始时间（相对会话起点，秒）。
    public let startTime: TimeInterval
    /// 切片结束时间（相对会话起点，秒）。
    public let endTime: TimeInterval

    public init(
        id: Int,
        segments: [Segment],
        formattedText: String,
        estimatedTokens: Int,
        startTime: TimeInterval,
        endTime: TimeInterval
    ) {
        self.id = id
        self.segments = segments
        self.formattedText = formattedText
        self.estimatedTokens = estimatedTokens
        self.startTime = startTime
        self.endTime = endTime
    }
}

/// 长会议文本分块器。
public enum TranscriptChunker {
    /// 对转写片段列表进行分块切片。
    ///
    /// 切片原则：
    /// 1. 仅使用 `isFinal == true` 的片段；
    /// 2. 块边界严格对齐 Segment 边界，决不在中间截断句子；
    /// 3. 相邻块保留适量重叠（由 `overlapTokenBudget` 控制）；
    /// 4. 保证算法严格单向递增，即使单个超长 Segment 超过单块预算也不会造成死循环。
    /// - Parameters:
    ///   - segments: 原始片段列表。
    ///   - configuration: 分块配置。
    /// - Returns: 切片块列表。若无有效 final 片段则返回空数组。
    public static func chunk(
        segments: [Segment],
        configuration: ChunkingConfiguration = ChunkingConfiguration()
    ) -> [TranscriptChunk] {
        let finals = segments
            .filter { $0.isFinal }
            .sorted { $0.start < $1.start }

        guard !finals.isEmpty else { return [] }

        var chunks: [TranscriptChunk] = []
        var startIndex = 0
        var chunkId = 0

        while startIndex < finals.count {
            var currentSegments: [Segment] = []
            var currentTokens = 0
            var currentIndex = startIndex

            while currentIndex < finals.count {
                let seg = finals[currentIndex]
                let segFormatted = TranscriptFormatter.formatSegment(seg)
                let segTokens = TranscriptFormatter.estimateTokens(in: segFormatted)

                // 如果当前块已有片段，且加上当前片段后超过预算，则结束当前块收集
                if !currentSegments.isEmpty && (currentTokens + segTokens > configuration.maxTokenBudget) {
                    break
                }

                currentSegments.append(seg)
                currentTokens += segTokens
                currentIndex += 1
            }

            let formattedText = currentSegments
                .map { TranscriptFormatter.formatSegment($0) }
                .joined(separator: "\n")

            let chunk = TranscriptChunk(
                id: chunkId,
                segments: currentSegments,
                formattedText: formattedText,
                estimatedTokens: currentTokens,
                startTime: currentSegments.first?.start ?? 0,
                endTime: currentSegments.last?.end ?? 0
            )
            chunks.append(chunk)
            chunkId += 1

            // 如果已经扫描到末尾，全部切片完成
            if currentIndex >= finals.count {
                break
            }

            // 计算下一块的起始索引（考虑重叠 overlapTokenBudget）
            var nextStartIndex = currentIndex
            if configuration.overlapTokenBudget > 0 {
                var overlapTokens = 0
                var lookbackIndex = currentIndex - 1
                while lookbackIndex > startIndex {
                    let seg = finals[lookbackIndex]
                    let segTokens = TranscriptFormatter.estimateTokens(in: TranscriptFormatter.formatSegment(seg))
                    if overlapTokens + segTokens > configuration.overlapTokenBudget {
                        break
                    }
                    overlapTokens += segTokens
                    lookbackIndex -= 1
                }
                nextStartIndex = max(startIndex + 1, lookbackIndex + 1)
            } else {
                nextStartIndex = max(startIndex + 1, currentIndex)
            }

            // 确保严格向前推进，避免死循环
            if nextStartIndex <= startIndex {
                nextStartIndex = startIndex + 1
            }
            startIndex = nextStartIndex
        }

        return chunks
    }
}
