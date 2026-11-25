import Foundation
import GRDB
import ScribeCore

/// 全文检索排序策略。
public enum SearchSortOrder: String, Sendable, CaseIterable {
    /// 按 FTS5 bm25 相关度排序（默认，得分越低/越匹配排在越前）
    case relevance
    /// 按片段开始时间升序（从早到晚）
    case timeAsc
    /// 按片段开始时间降序（从晚到早）
    case timeDesc
}

/// 转写全文检索服务协议。
public protocol SearchService: Sendable {
    /// 异步搜索转写片段。
    /// - Parameters:
    ///   - query: 用户输入的检索词（中英混搜、大小写不敏感、繁简通用、特殊符号容错）。
    ///   - sessionId: 可选的会话 ID 过滤；为 nil 时跨所有会话检索。
    ///   - sort: 排序方式，默认为相关度 `.relevance`，可选 `.timeAsc` 或 `.timeDesc`。
    ///   - limit: 返回结果数量上限（分页大小，默认 50 条；单字查询时受最大 200 条硬上限约束）。
    ///   - offset: 分页偏移量，默认 0。
    /// - Returns: 检索匹配结果数组，包含高亮命中范围。
    func search(
        query: String,
        sessionId: UUID?,
        sort: SearchSortOrder,
        limit: Int,
        offset: Int
    ) async throws -> [SearchResult]
}

extension SearchService {
    public func search(
        query: String,
        sessionId: UUID? = nil,
        sort: SearchSortOrder = .relevance,
        limit: Int = 50,
        offset: Int = 0
    ) async throws -> [SearchResult] {
        try await search(query: query, sessionId: sessionId, sort: sort, limit: limit, offset: offset)
    }
}

/// 基于 GRDB 实现的全文检索服务。
public final class GRDBSearchService: SearchService {
    public let database: any DatabaseReader

    /// 单字检索硬上限。
    /// 性能说明：在大型转写库中，单个常用汉字（如「的」、「会」、「在」）可能命中数万条记录。
    /// 为避免全量扫描与大量对象的内存分配导致 UI 卡顿，单字查询施加硬上限（默认 200 条）。
    public static let maxSingleCharLimit: Int = 200

    public init(database: any DatabaseReader) {
        self.database = database
    }

    public func search(
        query: String,
        sessionId: UUID? = nil,
        sort: SearchSortOrder = .relevance,
        limit: Int = 50,
        offset: Int = 0
    ) async throws -> [SearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        guard let prepared = QueryBuilder.buildFTSQuery(from: trimmed) else {
            return []
        }

        let effectiveLimit: Int
        if prepared.isSingleCharacter {
            effectiveLimit = min(max(1, limit), Self.maxSingleCharLimit)
        } else {
            effectiveLimit = max(1, limit)
        }
        let effectiveOffset = max(0, offset)

        var sql = """
            SELECT segments.id, segments.session_id, segments.speaker, segments.start, segments.end, segments.text, segments.is_final, segments.confidence
            FROM segments
            JOIN segments_fts ON segments.rowid = segments_fts.rowid
            WHERE segments_fts MATCH ?
        """
        var arguments: [any DatabaseValueConvertible] = [prepared.ftsMatchExpression]

        if let sessionId {
            sql += " AND segments.session_id = ?"
            arguments.append(sessionId.uuidString)
        }

        switch sort {
        case .relevance:
            sql += " ORDER BY segments_fts.rank ASC"
        case .timeAsc:
            sql += " ORDER BY segments.start ASC"
        case .timeDesc:
            sql += " ORDER BY segments.start DESC"
        }

        sql += " LIMIT ? OFFSET ?;"
        arguments.append(effectiveLimit)
        arguments.append(effectiveOffset)

        let finalSQL = sql
        let statementArgs = StatementArguments(arguments) ?? StatementArguments()
        return try await database.read { db in
            let rows = try Row.fetchAll(db, sql: finalSQL, arguments: statementArgs)
            return rows.compactMap { row -> SearchResult? in
                guard let idString: String = row["id"],
                      let id = UUID(uuidString: idString),
                      let sessionString: String = row["session_id"],
                      let sId = UUID(uuidString: sessionString),
                      let speakerRaw: String = row["speaker"],
                      let speaker = Speaker(rawValue: speakerRaw) else {
                    return nil
                }
                let start: Double = row["start"]
                let end: Double = row["end"]
                let text: String = row["text"]
                let confidence: Float? = row["confidence"]

                let highlights = HighlightExtractor.extractHighlights(
                    in: text,
                    keywords: prepared.highlightTerms
                )

                return SearchResult(
                    id: id,
                    sessionId: sId,
                    speaker: speaker,
                    start: start,
                    end: end,
                    text: text,
                    confidence: confidence,
                    highlightRanges: highlights
                )
            }
        }
    }
}
