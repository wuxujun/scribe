import Foundation
import ScribeCore

/// TXT 纯文本导出器。
public struct TxtExporter: Exporter {
    public let format: ExportFormat = .txt

    public init() {}

    public func export(session: SessionRecord, segments: [Segment], options: ExportOptions) -> Data {
        let preparedSegments = ScribeExporter.prepareSegments(
            segments,
            mergeAdjacentSpeaker: options.mergeAdjacentSpeakerSegments
        )
        let duration = ScribeExporter.calculateDuration(session: session, segments: preparedSegments)
        let formattedDate = TimeFormatter.formatDate(
            session.startedAt,
            timeZone: options.timeZone,
            locale: options.locale,
            format: options.dateFormat
        )
        let formattedDuration = TimeFormatter.formatDuration(duration)

        var lines: [String] = []
        lines.append("标题：\(session.title)")
        lines.append("开始时间：\(formattedDate)")
        lines.append("时长：\(formattedDuration)")

        if !preparedSegments.isEmpty {
            lines.append("") // 空行分隔元数据与正文
            for segment in preparedSegments {
                var prefix = ""
                if options.showTimestamp {
                    prefix += "[\(TimeFormatter.formatTimestamp(segment.start))] "
                }
                if options.showSpeaker {
                    prefix += "\(options.label(for: segment.speaker)): "
                }
                lines.append("\(prefix)\(segment.text)")
            }
        }

        let content = lines.joined(separator: "\n")
        return Data(content.utf8)
    }
}
