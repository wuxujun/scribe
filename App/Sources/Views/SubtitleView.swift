import ScribeCore
import SwiftUI

/// 悬浮字幕窗内容视图。
///
/// 特性：
/// - 磨砂半透明背景（适应全屏深色与浅色背景）；
/// - 自动滚动到最新片段（通过 ScrollViewReader 保持底部对齐）；
/// - 我方与对方说话颜色区分；
/// - 原位更新草稿（volatile 灰色/斜体，final 确定态正常展示）；
/// - 悬停显示精简工具栏（拖动手柄、透明度调节、开启点击穿透、关闭按钮）。
public struct SubtitleView: View {
    @Bindable public var viewModel: SubtitleViewModel
    @State private var isHovering: Bool = false

    public init(viewModel: SubtitleViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ZStack(alignment: .top) {
            // 磨砂玻璃质感背景
            RoundedRectangle(cornerRadius: 14)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.white.opacity(0.15), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.3), radius: 8, x: 0, y: 4)

            VStack(spacing: 0) {
                // 顶部工具手柄（悬停或可交互时显示）
                topControlBar
                    .opacity(isHovering || !viewModel.isClickThrough ? 1 : 0)
                    .animation(.easeInOut(duration: 0.2), value: isHovering)

                if let waitingNotice = viewModel.waitingForTargetAppsNotice {
                    HStack(spacing: 6) {
                        Image(systemName: "hourglass")
                            .font(.caption2)
                            .foregroundColor(.cyan)
                        Text(waitingNotice)
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.9))
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.blue.opacity(0.28))
                    )
                    .padding(.bottom, 4)
                }

                // 字幕列表主体
                subtitleContent
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .onHover { hovering in
            isHovering = hovering
        }
        .frame(minWidth: 320, minHeight: 100)
    }

    // MARK: - 顶部工具栏

    private var topControlBar: some View {
        HStack(spacing: 8) {
            // 拖动把手指示器
            Capsule()
                .fill(Color.secondary.opacity(0.5))
                .frame(width: 32, height: 4)
                .padding(.vertical, 4)

            Spacer()

            if isHovering && !viewModel.isClickThrough {
                // 点击穿透按钮
                Button(action: {
                    viewModel.isClickThrough = true
                }) {
                    Label("点击穿透", systemImage: "arrow.triangle.2.circlepath.doc.on.clipboard")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help("开启点击穿透后，鼠标点击将直接穿透到底层窗口。可在菜单栏恢复交互。")

                // 透明度调节
                HStack(spacing: 4) {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text("\(Int(viewModel.opacity * 100))%")
                        .font(.caption2.monospaced())
                        .foregroundColor(.secondary)
                }

                // 隐藏窗口按钮
                Button(action: {
                    viewModel.isVisible = false
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.secondary.opacity(0.7))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(height: 18)
    }

    // MARK: - 字幕滚动内容

    private var subtitleContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if viewModel.segments.isEmpty {
                    VStack(spacing: 6) {
                        Spacer()
                        Image(systemName: "captions.bubble")
                            .font(.system(size: 24))
                            .foregroundColor(.secondary.opacity(0.4))
                        Text("等待语音转写输入...")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary.opacity(0.6))
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, minHeight: 70)
                } else {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(viewModel.segments) { segment in
                            segmentRow(segment)
                                .id(segment.id)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: viewModel.segments) { _, newSegments in
                if let lastSegment = newSegments.last {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(lastSegment.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    // MARK: - 单条字幕渲染

    private func segmentRow(_ segment: Segment) -> some View {
        let isMe = segment.speaker == .me
        let badgeColor = isMe ? viewModel.meColor : viewModel.remoteColor

        return HStack(alignment: .top, spacing: 8) {
            // 说话人指示条/标牌
            Text(isMe ? "我" : "对方")
                .font(.system(size: 11, weight: .bold))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(badgeColor.opacity(0.2))
                .foregroundColor(badgeColor)
                .clipShape(RoundedRectangle(cornerRadius: 4))

            // 字幕文本
            VStack(alignment: .leading, spacing: 2) {
                Text(segment.text)
                    .font(.system(size: viewModel.fontSize, weight: segment.isFinal ? .regular : .light))
                    .foregroundColor(segment.isFinal ? .white : .white.opacity(0.65))
                    .italic(!segment.isFinal)
                    .shadow(color: .black.opacity(0.6), radius: 1, x: 0, y: 1)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            if !segment.isFinal {
                Text("实时")
                    .font(.system(size: 10))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.25))
                    .foregroundColor(.orange)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
        }
    }
}
