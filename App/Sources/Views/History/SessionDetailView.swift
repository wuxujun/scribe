import ScribeAI
import ScribeCore
import SwiftUI

/// 历史主窗口右栏：会话元数据、摘要与待办面板、AI 进度与提示、以及高性能片段列表。
public struct SessionDetailView: View {
    @Bindable public var viewModel: HistoryViewModel
    public let onRequestExport: () -> Void
    public let onRequestTranslate: () -> Void

    @State private var isSummaryExpanded: Bool = true

    public init(
        viewModel: HistoryViewModel,
        onRequestExport: @escaping () -> Void,
        onRequestTranslate: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.onRequestExport = onRequestExport
        self.onRequestTranslate = onRequestTranslate
    }

    public var body: some View {
        Group {
            if let session = viewModel.selectedSession {
                VStack(spacing: 0) {
                    headerBar(for: session)
                    Divider()

                    if viewModel.shouldShowAudioPlayerSection {
                        audioPlayerBar
                        Divider()
                    }

                    statusBanners

                    comparisonModeBanner

                    detailScrollBody(for: session)
                }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .sheet(isPresented: $viewModel.isShowingFullSummarySheet) {
                    fullSummarySheet(for: session)
                }
            } else {
                emptySelectionView
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    }

    // MARK: - 顶部会话信息栏

    private func headerBar(for session: SessionRecord) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(session.title)
                        .font(.title3.bold())
                        .lineLimit(1)

                    if session.endedAt == nil {
                        Text(NSLocalizedString("未完成", comment: ""))
                            .font(.caption.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.2)))
                            .foregroundColor(.orange)
                    }
                }

                HStack(spacing: 12) {
                    Label {
                        Text(session.startedAt, format: .dateTime.year().month().day().hour().minute())
                    } icon: {
                        Image(systemName: "calendar")
                    }

                    if let durationText = HistoryTimeFormatter.formatDuration(
                        startedAt: session.startedAt,
                        endedAt: session.endedAt
                    ) {
                        Label(durationText, systemImage: "clock")
                    }

                    Label(
                        HistoryTimeFormatter.engineDisplayName(session.engine),
                        systemImage: "waveform"
                    )

                    Label(
                        String(
                            format: NSLocalizedString("%d 条片段", comment: ""),
                            viewModel.segments.count
                        ),
                        systemImage: "text.alignleft"
                    )
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }

            Spacer()

            if viewModel.isRecoverableUnfinishedSession(session) {
                HStack(spacing: 8) {
                    Button {
                        Task { await viewModel.recoverSession(id: session.id) }
                    } label: {
                        Label(NSLocalizedString("恢复", comment: ""), systemImage: "arrow.uturn.backward.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(role: .destructive) {
                        viewModel.requestDeleteSession(session)
                    } label: {
                        Label(NSLocalizedString("删除", comment: ""), systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - 录音播放控件栏 (D-6c)

    @ViewBuilder
    private var audioPlayerBar: some View {
        if viewModel.isSelectedSessionFinishingAudio {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(NSLocalizedString("正在保存录音…", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.08))
        } else if viewModel.isSelectedSessionRecoveringAudio {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(NSLocalizedString("正在修复录音…", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.08))
        } else {
            switch viewModel.audioAvailability {
            case .none:
                EmptyView()
            case let .unavailable(reason):
                HStack(spacing: 8) {
                    Image(systemName: "waveform.slash")
                        .foregroundColor(.orange)
                    Text(reason)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
            case let .playable(hasMeTrack, hasRemoteTrack, warningMessage):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Button {
                        viewModel.toggleAudioPlayPause()
                    } label: {
                        Image(systemName: viewModel.isAudioPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 22))
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help(viewModel.isAudioPlaying
                          ? NSLocalizedString("暂停播放", comment: "")
                          : NSLocalizedString("播放录音", comment: ""))

                    Text(HistoryTimeFormatter.formatTimestamp(viewModel.audioCurrentTime))
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.primary)
                        .frame(minWidth: 42, alignment: .trailing)

                    Slider(
                        value: Binding(
                            get: { min(viewModel.audioCurrentTime, max(0.01, viewModel.audioDuration)) },
                            set: { newTime in
                                viewModel.seekAudio(to: newTime, autoPlay: viewModel.isAudioPlaying)
                            }
                        ),
                        in: 0...max(0.01, viewModel.audioDuration)
                    )
                    .controlSize(.small)

                    Text(HistoryTimeFormatter.formatTimestamp(viewModel.audioDuration))
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(minWidth: 42, alignment: .leading)

                    Picker(NSLocalizedString("声道", comment: ""), selection: $viewModel.audioTrackMode) {
                        if hasMeTrack && hasRemoteTrack {
                            Text(AudioPlaybackTrackMode.both.displayName)
                                .tag(AudioPlaybackTrackMode.both)
                        }
                        if hasMeTrack {
                            Text(AudioPlaybackTrackMode.meOnly.displayName)
                                .tag(AudioPlaybackTrackMode.meOnly)
                        }
                        if hasRemoteTrack {
                            Text(AudioPlaybackTrackMode.remoteOnly.displayName)
                                .tag(AudioPlaybackTrackMode.remoteOnly)
                        }
                    }
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 175)
                }

                if let warningMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .foregroundColor(.orange)
                            .font(.caption2)
                        Text(warningMessage)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
            }
        }
    }

    // MARK: - 进度与提示横幅

    @ViewBuilder
    private var statusBanners: some View {
        if case let .running(actionTitle, currentStep, totalSteps, message) = viewModel.aiStatus {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(actionTitle)
                            .font(.caption.bold())
                        if totalSteps > 0 && currentStep > 0 {
                            Text(
                                String(
                                    format: NSLocalizedString("第 %d / %d 块", comment: ""),
                                    currentStep,
                                    totalSteps
                                )
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                        }
                    }
                    Text(message)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button(NSLocalizedString("取消", comment: "")) {
                    viewModel.cancelRunningAIAction()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.08))
            Divider()
        }

        if let aiErr = viewModel.aiErrorMessage {
            inlineBanner(icon: "exclamationmark.triangle.fill", color: .orange, message: aiErr)
            Divider()
        }

        if let exportErr = viewModel.exportErrorMessage {
            inlineBanner(icon: "exclamationmark.circle.fill", color: .red, message: exportErr)
            Divider()
        } else if let exportOK = viewModel.exportSuccessMessage {
            inlineBanner(icon: "checkmark.circle.fill", color: .green, message: exportOK)
            Divider()
        }

        if let detailErr = viewModel.detailErrorMessage {
            inlineBanner(icon: "exclamationmark.triangle.fill", color: .red, message: detailErr)
            Divider()
        }
    }

    private func inlineBanner(icon: String, color: Color, message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(color)
            Text(message)
                .font(.caption)
                .foregroundColor(.primary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(color.opacity(0.08))
    }

    // MARK: - 摘要与待办展示卡片

    private func summaryCard(markdown: String) -> some View {
        let summaryBody = SummaryStorageCodec.summaryBodyWithoutActionItems(from: markdown)
        let showsExpandButton = HistoryViewModel.shouldTruncateSummaryPreview(summaryBody)

        return DisclosureGroup(isExpanded: $isSummaryExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                Text(summaryBody)
                    .font(.callout)
                    .textSelection(.enabled)
                    .lineLimit(HistoryViewModel.summaryPreviewLineLimit)
                    .multilineTextAlignment(.leading)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                if showsExpandButton {
                    HStack {
                        Button(action: {
                            viewModel.presentFullSummarySheet()
                        }) {
                            Label(
                                NSLocalizedString("展开全文", comment: ""),
                                systemImage: "arrow.up.left.and.arrow.down.right"
                            )
                            .font(.caption)
                        }
                        .buttonStyle(.link)
                        Spacer()
                    }
                }

                if !viewModel.actionItems.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text(NSLocalizedString("待办事项", comment: ""))
                            .font(.caption.bold())
                            .foregroundColor(.secondary)

                        ForEach(viewModel.actionItems) { item in
                            HStack(alignment: .top, spacing: 8) {
                                Button(action: {
                                    viewModel.jumpToSegment(
                                        id: item.sourceSegmentId,
                                        timestamp: item.timestamp
                                    )
                                }) {
                                    Text(HistoryTimeFormatter.formatTimestamp(item.timestamp))
                                        .font(.caption2.monospacedDigit().bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            Capsule().fill(Color.accentColor.opacity(0.15))
                                        )
                                        .foregroundColor(.accentColor)
                                }
                                .buttonStyle(.plain)
                                .help(NSLocalizedString("跳转到来源片段", comment: ""))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.content)
                                        .font(.caption)
                                        .textSelection(.enabled)
                                        .multilineTextAlignment(.leading)
                                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                                        .fixedSize(horizontal: false, vertical: true)

                                    if item.assignee != nil || item.dueDate != nil {
                                        HStack(spacing: 8) {
                                            if let assignee = item.assignee, !assignee.isEmpty {
                                                Text("@\(assignee)")
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                            }
                                            if let dueDate = item.dueDate, !dueDate.isEmpty {
                                                Text(dueDate)
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, 6)
        } label: {
            Label(NSLocalizedString("会议摘要与待办", comment: ""), systemImage: "doc.text.magnifyingglass")
                .font(.subheadline.bold())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))
    }

    private func fullSummarySheet(for session: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(NSLocalizedString("会议摘要与待办", comment: ""))
                        .font(.headline)
                    Text(session.title)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button(NSLocalizedString("关闭", comment: "")) {
                    viewModel.dismissFullSummarySheet()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                Text(viewModel.selectedSummaryBody)
                    .font(.body)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(20)
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        }
        .frame(minWidth: 520, idealWidth: 640, minHeight: 400, idealHeight: 540)
    }

    // MARK: - 翻译 / 清理并排对照横幅

    @ViewBuilder
    private var comparisonModeBanner: some View {
        if let translation = viewModel.translationResult {
            HStack(spacing: 8) {
                Image(systemName: "character.book.closed")
                    .foregroundColor(.accentColor)
                Text(
                    String(
                        format: NSLocalizedString("正在并排显示翻译结果（目标语言：%@，仅展示不写库）", comment: ""),
                        translation.targetLanguage
                    )
                )
                .font(.caption)
                Spacer()
                Button(NSLocalizedString("关闭对照", comment: "")) {
                    viewModel.clearTranslation()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.08))
            Divider()
        } else if let cleaning = viewModel.cleaningResult {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars")
                    .foregroundColor(.accentColor)
                Text(
                    String(
                        format: NSLocalizedString("正在并排显示文本清理结果（已清理 %d 条，回退 %d 条，未修改原库）", comment: ""),
                        cleaning.cleanedCount,
                        cleaning.fallbackCount
                    )
                )
                .font(.caption)
                Spacer()
                Button(NSLocalizedString("关闭对照", comment: "")) {
                    viewModel.clearCleaning()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.08))
            Divider()
        }
    }

    // MARK: - 详情单滚动区（摘要卡片 + 片段列表共享唯一纵向 ScrollView）

    private func detailScrollBody(for session: SessionRecord) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let summary = session.summary, !summary.isEmpty {
                        summaryCard(markdown: summary)
                        Divider()
                    }

                    segmentsBody
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .onChange(of: viewModel.scrollRequestNonce) { _, _ in
                guard let targetID = viewModel.scrollTargetSegmentID else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(targetID, anchor: .center)
                }
            }
        }
    }

    // MARK: - 片段列表（LazyVStack 按需渲染，支持 1 万条流畅滚动）

    @ViewBuilder
    private var segmentsBody: some View {
        if viewModel.isLoadingSegments {
            VStack(spacing: 10) {
                ProgressView()
                Text(NSLocalizedString("正在加载转写片段…", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
            .padding(24)
        } else if viewModel.segments.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 32))
                    .foregroundColor(.secondary.opacity(0.6))
                Text(NSLocalizedString("该会话暂无转写片段", comment: ""))
                    .font(.headline)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
            .padding(24)
        } else {
            let meColor = viewModel.settingsStore.subtitleMeColor.swiftUIColor
            let remoteColor = viewModel.settingsStore.subtitleRemoteColor.swiftUIColor
            let isComparingTranslation = viewModel.translationResult != nil
            let isComparingCleaning = viewModel.cleaningResult != nil

            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(viewModel.segments) { segment in
                    HistorySegmentRowView(
                        segment: segment,
                        isHighlighted: viewModel.isSegmentHighlighted(segment),
                        isPlayingSegment: viewModel.isAudioPlaying && viewModel.playingSegmentID == segment.id,
                        isAudioPlayable: viewModel.isAudioPlayable,
                        meColor: meColor,
                        remoteColor: remoteColor,
                        translatedSegment: isComparingTranslation
                            ? viewModel.translatedBySegmentID[segment.id]
                            : nil,
                        cleanedSegment: isComparingCleaning
                            ? viewModel.cleanedBySegmentID[segment.id]
                            : nil,
                        onTapTimestamp: {
                            viewModel.selectSegmentTimestamp(segment)
                        }
                    )
                    .id(segment.id)
                }
            }
            .padding(14)
        }
    }

    private var emptySelectionView: some View {
        VStack(spacing: 12) {
            Image(systemName: "sidebar.left")
                .font(.system(size: 36))
                .foregroundColor(.secondary.opacity(0.6))
            Text(NSLocalizedString("选择一个会话查看详情", comment: ""))
                .font(.headline)
            Text(NSLocalizedString("在左侧列表中选择会话，或使用搜索框快速定位关键词。", comment: ""))
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 轻量级历史片段行视图（无重计算、无假播放按钮，保证 1 万条列表滚动流畅）。
private struct HistorySegmentRowView: View {
    let segment: Segment
    let isHighlighted: Bool
    let isPlayingSegment: Bool
    let isAudioPlayable: Bool
    let meColor: Color
    let remoteColor: Color
    let translatedSegment: TranslatedSegment?
    let cleanedSegment: CleanedSegment?
    let onTapTimestamp: () -> Void

    var body: some View {
        let speakerAccent = (segment.speaker == .me) ? meColor : remoteColor
        let speakerLabel = (segment.speaker == .me)
            ? NSLocalizedString("我", comment: "")
            : NSLocalizedString("对方", comment: "")

        HStack(alignment: .top, spacing: 10) {
            // 说话人色条（与字幕颜色设置保持一致）
            RoundedRectangle(cornerRadius: 2)
                .fill(speakerAccent)
                .overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.primary.opacity(0.15), lineWidth: 0.5)
                )
                .frame(width: 4)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(speakerAccent)
                            .overlay(
                                Circle().stroke(Color.primary.opacity(0.2), lineWidth: 0.5)
                            )
                            .frame(width: 8, height: 8)

                        Text(speakerLabel)
                            .font(.caption.bold())
                            .foregroundColor(.primary)
                    }

                    // 点击时间戳：有音频时跳转到对应位置播放，无音频时高亮该片段（无假按钮）
                    Button(action: onTapTimestamp) {
                        HStack(spacing: 3) {
                            if isPlayingSegment {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.caption2)
                            }
                            Text(HistoryTimeFormatter.formatTimestamp(segment.start))
                                .font(.caption.monospacedDigit())
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(isHighlighted
                                      ? Color.accentColor.opacity(0.2)
                                      : Color.secondary.opacity(0.12))
                        )
                        .foregroundColor(isHighlighted ? .accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help(isAudioPlayable
                          ? NSLocalizedString("点击跳转到此处播放录音", comment: "")
                          : NSLocalizedString("点击高亮此片段", comment: ""))

                    Spacer()
                }

                if let translated = translatedSegment {
                    translationComparisonContent(translated)
                } else if let cleaned = cleanedSegment {
                    cleaningComparisonContent(cleaned)
                } else {
                    Text(segment.text)
                        .font(.body)
                        .foregroundColor(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHighlighted
                      ? Color.accentColor.opacity(0.12)
                      : Color(nsColor: .controlBackgroundColor).opacity(0.45))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    isHighlighted ? Color.accentColor.opacity(0.6) : Color.clear,
                    lineWidth: 1.5
                )
        )
    }

    private func translationComparisonContent(_ translated: TranslatedSegment) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(NSLocalizedString("原文", comment: ""))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(translated.sourceText)
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(NSLocalizedString("译文", comment: ""))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    if translated.isFallback {
                        Text(NSLocalizedString("已回退原文", comment: ""))
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.2)))
                            .foregroundColor(.orange)
                    }
                }
                Text(translated.translatedText)
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func cleaningComparisonContent(_ cleaned: CleanedSegment) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(NSLocalizedString("原文", comment: ""))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(cleaned.originalText)
                    .font(.body)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(NSLocalizedString("清理结果", comment: ""))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    if cleaned.isFallback {
                        Text(HistoryTimeFormatter.fallbackReasonText(cleaned.fallbackReason))
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.2)))
                            .foregroundColor(.orange)
                    }
                }
                Text(cleaned.cleanedText)
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
