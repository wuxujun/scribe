import Foundation
import ScribeCore

/// SRT (SubRip) 字幕导出器。
public struct SrtExporter: Exporter {
    public let format: ExportFormat = .srt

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

        // 空会话导出最小合法 SRT（空文件）
        if subtitleSegments.isEmpty {
            return Data()
        }

        var blocks: [String] = []
        for (index, segment) in subtitleSegments.enumerated() {
            let srtIndex = index + 1
            let startTime = TimeFormatter.formatSRTTime(segment.start)
            let endTime = TimeFormatter.formatSRTTime(segment.end)
            let timeLine = "\(startTime) --> \(endTime)"

            let text: String
            if options.showSpeaker {
                text = "\(options.label(for: segment.speaker)): \(segment.text)"
            } else {
                text = segment.text
            }

            let block = "\(srtIndex)\n\(timeLine)\n\(text)"
            blocks.append(block)
        }

        let content = blocks.joined(separator: "\n\n") + "\n"
        return Data(content.utf8)
    }
}
