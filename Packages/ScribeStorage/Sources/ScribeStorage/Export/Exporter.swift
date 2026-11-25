import Foundation
import ScribeCore

/// 会话数据导出器协议（AGENTS.md 任务 D-4）。
public protocol Exporter: Sendable {
    /// 导出的格式。
    var format: ExportFormat { get }
    /// 执行导出并生成 UTF-8 Data。
    func export(session: SessionRecord, segments: [Segment], options: ExportOptions) -> Data
}

/// 导出模块公共服务。
public enum ScribeExporter {
    /// 统一导出入口。
    /// - Parameters:
    ///   - session: 会话元数据记录。
    ///   - segments: 片段列表（内部会自动过滤 isFinal == true 并按 start 排序）。
    ///   - format: 导出格式。
    ///   - options: 导出配置项。
    /// - Returns: UTF-8 编码的导出的文件二进制数据。
    public static func export(
        session: SessionRecord,
        segments: [Segment],
        format: ExportFormat,
        options: ExportOptions = .init()
    ) -> Data {
        let exporter = makeExporter(for: format)
        return exporter.export(session: session, segments: segments, options: options)
    }

    /// 获取对应格式的导出器实例。
    public static func makeExporter(for format: ExportFormat) -> Exporter {
        switch format {
        case .txt: return TxtExporter()
        case .markdown: return MarkdownExporter()
        case .srt: return SrtExporter()
        case .vtt: return VttExporter()
        case .json: return JsonExporter()
        }
    }

    /// 通用预处理：
    /// 1. 只保留 isFinal == true 的片段；
    /// 2. 按 start 升序排序；
    /// 3. 若启用 mergeAdjacentSpeakerSegments，合并相邻同说话人片段。
    public static func prepareSegments(
        _ segments: [Segment],
        mergeAdjacentSpeaker: Bool
    ) -> [Segment] {
        let finalSegments = segments
            .filter { $0.isFinal }
            .sorted { $0.start < $1.start }

        guard mergeAdjacentSpeaker else {
            return finalSegments
        }

        return mergeAdjacentSpeakerSegments(finalSegments)
    }

    /// 合并相邻且说话人相同的片段。
    public static func mergeAdjacentSpeakerSegments(_ segments: [Segment]) -> [Segment] {
        guard let first = segments.first else { return [] }
        var merged: [Segment] = []
        var current = first

        for next in segments.dropFirst() {
            if next.speaker == current.speaker {
                // 合并文本：若相邻字符均为 ASCII 字母或数字（例如英文单词），则以空格分隔；否则直接拼接
                let combinedText: String
                if let lastChar = current.text.last, let firstChar = next.text.first,
                   lastChar.isASCII && (lastChar.isLetter || lastChar.isNumber),
                   firstChar.isASCII && (firstChar.isLetter || firstChar.isNumber) {
                    combinedText = current.text + " " + next.text
                } else {
                    combinedText = current.text + next.text
                }

                // 计算平均置信度
                let avgConfidence: Float?
                if let c1 = current.confidence, let c2 = next.confidence {
                    avgConfidence = (c1 + c2) / 2.0
                } else {
                    avgConfidence = current.confidence ?? next.confidence
                }

                current = Segment(
                    id: current.id,
                    speaker: current.speaker,
                    start: current.start,
                    end: max(current.end, next.end),
                    text: combinedText,
                    isFinal: true,
                    confidence: avgConfidence
                )
            } else {
                merged.append(current)
                current = next
            }
        }
        merged.append(current)
        return merged
    }

    /// 计算会话时长（秒）。
    public static func calculateDuration(session: SessionRecord, segments: [Segment]) -> TimeInterval {
        if let endedAt = session.endedAt {
            return max(0, endedAt.timeIntervalSince(session.startedAt))
        }
        return segments.last?.end ?? 0
    }
}

/// 顶级全局统一导出入口（与 prompt 约定一致：export(session:, segments:, format:, options:) -> Data）。
public func export(
    session: SessionRecord,
    segments: [Segment],
    format: ExportFormat,
    options: ExportOptions = .init()
) -> Data {
    ScribeExporter.export(session: session, segments: segments, format: format, options: options)
}
