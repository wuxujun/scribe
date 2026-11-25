import Foundation
import ScribeCore

/// Markdown 导出器。
public struct MarkdownExporter: Exporter {
    public let format: ExportFormat = .markdown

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

        var output = ""
        output += "# \(escapeMarkdown(session.title))\n\n"
        output += "- **开始时间**：\(formattedDate)\n"
        output += "- **时长**：\(formattedDuration)\n"

        if !preparedSegments.isEmpty {
            output += "\n"
            var itemStrings: [String] = []
            for segment in preparedSegments {
                let escapedText = escapeMarkdown(segment.text)
                var line = ""
                switch (options.showTimestamp, options.showSpeaker) {
                case (true, true):
                    line = "**[\(TimeFormatter.formatTimestamp(segment.start))] \(options.label(for: segment.speaker))**：\(escapedText)"
                case (true, false):
                    line = "**[\(TimeFormatter.formatTimestamp(segment.start))]** \(escapedText)"
                case (false, true):
                    line = "**\(options.label(for: segment.speaker))**：\(escapedText)"
                case (false, false):
                    line = escapedText
                }

                if options.markdownStyle == .list {
                    itemStrings.append("- \(line)")
                } else {
                    itemStrings.append(line)
                }
            }

            if options.markdownStyle == .list {
                output += itemStrings.joined(separator: "\n")
            } else {
                output += itemStrings.joined(separator: "\n\n")
            }
        }

        return Data(output.utf8)
    }

    /// 对 Markdown 特殊字符进行转义。
    public func escapeMarkdown(_ text: String) -> String {
        var escaped = ""
        for char in text {
            switch char {
            case "\\", "*", "_", "`", "[", "]", "<", ">":
                escaped.append("\\")
                escaped.append(char)
            default:
                escaped.append(char)
            }
        }
        return escaped
    }
}
