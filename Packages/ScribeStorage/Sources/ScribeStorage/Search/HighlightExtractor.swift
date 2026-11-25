import Foundation

/// 转写文本命中关键词高亮提取工具。
public enum HighlightExtractor {
    /// 在原始文本中定位所有匹配关键词的区间，并合并重叠与紧邻的区间。
    /// - Parameters:
    ///   - text: 待搜索的原始转写文本。
    ///   - keywords: 需要高亮的词汇列表（大小写不敏感匹配）。
    /// - Returns: 有序且无重叠的 `Range<String.Index>` 列表。
    public static func extractHighlights(
        in text: String,
        keywords: [String]
    ) -> [Range<String.Index>] {
        guard !text.isEmpty, !keywords.isEmpty else { return [] }

        var rawRanges: [Range<String.Index>] = []

        for keyword in keywords {
            guard !keyword.isEmpty else { continue }
            var searchStartIndex = text.startIndex
            while searchStartIndex < text.endIndex,
                  let found = text.range(
                    of: keyword,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: searchStartIndex..<text.endIndex
                  ) {
                rawRanges.append(found)
                searchStartIndex = found.upperBound
            }
        }

        guard !rawRanges.isEmpty else { return [] }
        return mergeOverlappingRanges(rawRanges)
    }

    /// 合并重叠或紧邻的区间并保持按开始位置升序排列。
    public static func mergeOverlappingRanges(_ ranges: [Range<String.Index>]) -> [Range<String.Index>] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }

        var merged: [Range<String.Index>] = []
        for current in sorted {
            guard let last = merged.last else {
                merged.append(current)
                continue
            }

            if current.lowerBound <= last.upperBound {
                // 重叠或紧邻，合并区间
                let newUpper = max(last.upperBound, current.upperBound)
                merged[merged.count - 1] = last.lowerBound..<newUpper
            } else {
                merged.append(current)
            }
        }

        return merged
    }
}
