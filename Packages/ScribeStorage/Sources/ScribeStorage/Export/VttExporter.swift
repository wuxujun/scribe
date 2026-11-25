import Foundation
import ScribeCore

/// WebVTT 字幕导出器。
public struct VttExporter: Exporter {
    public let format: ExportFormat = .vtt

    public init() {}

    public func export(session: SessionRecord, segments: [Segment], options: ExportOptions) -> Data {
        let preparedSegments = ScribeExporter.prepareSegments(
            segments,
            mergeAdjacentSpeaker: options.mergeAdjacentSpeakerSegments
        )

        let subtitleSegments = SubtitleSplitter.splitSegments(
            preparedSegments,
            maxCharactersPerLine: options.maxCharactersPerLine,
            maxSubtitleDuration: options.maxSubtitleDuration
        )

        // 空会话导出最小合法 VTT（只有 WEBVTT 头）
        if subtitleSegments.isEmpty {
            return Data("WEBVTT\n".utf8)
        }

        var blocks: [String] = []
        blocks.append("WEBVTT\n")

        for (index, segment) in subtitleSegments.enumerated() {
            let vttIndex = index + 1
            let startTime = TimeFormatter.formatVTTTime(segment.start)
            let endTime = TimeFormatter.formatVTTTime(segment.end)
            let timeLine = "\(startTime) --> \(endTime)"

            let text: String
            if options.showSpeaker {
                text = "\(options.label(for: segment.speaker)): \(segment.text)"
            } else {
                text = segment.text
            }

            let block = "\(vttIndex)\n\(timeLine)\n\(text)"
            blocks.append(block)
        }

        let content = blocks.joined(separator: "\n\n") + "\n"
        return Data(content.utf8)
    }
}
