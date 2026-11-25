import Foundation
import ScribeCore

/// JSON 会话导出载荷结构。
public struct ExportSessionPayload: Codable, Sendable, Equatable {
    /// 架构版本号。
    public var schemaVersion: Int
    /// 会话元数据。
    public var session: SessionRecord
    /// 片段列表（字段与 Segment 一致，时间为秒）。
    public var segments: [Segment]

    public init(schemaVersion: Int = 1, session: SessionRecord, segments: [Segment]) {
        self.schemaVersion = schemaVersion
        self.session = session
        self.segments = segments
    }
}

/// JSON 导出器。
public struct JsonExporter: Exporter {
    public let format: ExportFormat = .json
    public let schemaVersion: Int

    public init(schemaVersion: Int = 1) {
        self.schemaVersion = schemaVersion
    }

    public func export(session: SessionRecord, segments: [Segment], options: ExportOptions) -> Data {
        let preparedSegments = ScribeExporter.prepareSegments(
            segments,
            mergeAdjacentSpeaker: options.mergeAdjacentSpeakerSegments
        )

        let payload = ExportSessionPayload(
            schemaVersion: schemaVersion,
            session: session,
            segments: preparedSegments
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        do {
            let data = try encoder.encode(payload)
            // 追加末尾换行符，遵循标准文本规范
            if let str = String(data: data, encoding: .utf8) {
                return Data((str + "\n").utf8)
            }
            return data
        } catch {
            return Data("{\"schemaVersion\":\(schemaVersion),\"segments\":[]}\n".utf8)
        }
    }
}
