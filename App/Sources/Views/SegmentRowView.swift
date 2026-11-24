import ScribeCore
import SwiftUI

/// 单条转写片段展示视图（支持 volatile 草稿与 final 确定态样式区分）。
public struct SegmentRowView: View {
    public let segment: Segment

    public init(segment: Segment) {
        self.segment = segment
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                speakerBadge
                timeText
                Spacer()
                if !segment.isFinal {
                    draftBadge
                }
            }

            Text(segment.text)
                .font(.system(size: 13))
                .foregroundColor(segment.isFinal ? .primary : .secondary)
                .italic(!segment.isFinal)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    @ViewBuilder
    private var speakerBadge: some View {
        let isMe = segment.speaker == .me
        Text(isMe ? "我" : "对方")
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(isMe ? Color.blue.opacity(0.2) : Color.purple.opacity(0.2))
            )
            .foregroundColor(isMe ? .blue : .purple)
    }

    private var timeText: some View {
        Text(formatTimestamp(segment.start))
            .font(.caption2.monospaced())
            .foregroundColor(.secondary)
    }

    private var draftBadge: some View {
        Text(NSLocalizedString("实时", comment: ""))
            .font(.caption2)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.orange.opacity(0.2))
            .foregroundColor(.orange)
            .cornerRadius(3)
    }

    private func formatTimestamp(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }
}
