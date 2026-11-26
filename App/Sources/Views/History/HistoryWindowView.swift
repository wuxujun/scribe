import AppKit
import ScribeCore
import ScribeStorage
import SwiftUI

/// 历史记录主窗口视图（`NavigationSplitView`：左栏会话列表与搜索，右栏会话详情与工具栏）。
public struct HistoryWindowView: View {
    @Bindable public var viewModel: HistoryViewModel

    @State private var renamingSession: SessionRecord?
    @State private var renameDraftTitle: String = ""
    @State private var isShowingExportSheet: Bool = false
    @State private var isShowingTranslateSheet: Bool = false
    @State private var selectedTargetLanguage: String = TranslationLanguageOption.presets[0].id
    @State private var customTargetLanguage: String = ""

    public init(viewModel: HistoryViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        Group {
            if let dbError = viewModel.databaseErrorMessage {
                databaseErrorView(message: dbError)
            } else {
                mainSplitView
            }
        }
        .frame(minWidth: 820, minHeight: 520)
        .sheet(item: $renamingSession) { session in
            renameSheet(for: session)
        }
        .sheet(isPresented: $isShowingExportSheet) {
            ExportOptionsSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $isShowingTranslateSheet) {
            translateLanguageSheet
        }
        .sheet(item: $viewModel.pendingAIConfirmation) { confirmation in
            aiSendConfirmationSheet(confirmation)
        }
    }

    private var mainSplitView: some View {
        VStack(spacing: 0) {
            if let recoveryTitle = viewModel.unfinishedSessionsBannerTitle {
                crashRecoveryBanner(title: recoveryTitle)
                Divider()
            }

            if let recoveryError = viewModel.recoveryErrorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(recoveryError)
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                Divider()
            }

            NavigationSplitView {
                HistorySidebarView(
                    viewModel: viewModel,
                    onRequestRename: { session in
                        renameDraftTitle = session.title
                        renamingSession = session
                    }
                )
                .navigationSplitViewColumnWidth(min: 250, ideal: 300, max: 420)
            } detail: {
                SessionDetailView(
                    viewModel: viewModel,
                    onRequestExport: {
                        isShowingExportSheet = true
                    },
                    onRequestTranslate: {
                        isShowingTranslateSheet = true
                    }
                )
            }
            .toolbar {
                detailToolbarItems
            }
        }
    }

    private func crashRecoveryBanner(title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundColor(.orange)
                .font(.title3)

            Text(title)
                .font(.subheadline.bold())

            Spacer()

            Button(NSLocalizedString("恢复全部", comment: "")) {
                Task { await viewModel.recoverAllUnfinishedSessions() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button(NSLocalizedString("逐个查看", comment: "")) {
                viewModel.inspectFirstUnfinishedSession()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(NSLocalizedString("删除", comment: ""), role: .destructive) {
                Task { await viewModel.discardAllUnfinishedSessions() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.1))
    }

    // MARK: - 工具栏

    @ToolbarContentBuilder
    private var detailToolbarItems: some ToolbarContent {
        if viewModel.selectedSession != nil {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: {
                    isShowingExportSheet = true
                }) {
                    Label(NSLocalizedString("导出", comment: ""), systemImage: "square.and.arrow.up")
                }
                .disabled(viewModel.isExporting)

                if viewModel.isAIEnabled {
                    Menu {
                        Button(action: {
                            viewModel.requestSummarize()
                        }) {
                            Label(NSLocalizedString("生成摘要", comment: ""), systemImage: "text.badge.star")
                        }
                        .disabled(viewModel.aiStatus.isRunning)

                        Button(action: {
                            isShowingTranslateSheet = true
                        }) {
                            Label(NSLocalizedString("翻译…", comment: ""), systemImage: "character.book.closed")
                        }
                        .disabled(viewModel.aiStatus.isRunning)

                        Button(action: {
                            viewModel.requestCleanTranscript()
                        }) {
                            Label(NSLocalizedString("清理文本", comment: ""), systemImage: "wand.and.stars")
                        }
                        .disabled(viewModel.aiStatus.isRunning)
                    } label: {
                        Label(NSLocalizedString("AI 后处理", comment: ""), systemImage: "sparkles")
                    }
                    .disabled(viewModel.aiStatus.isRunning)
                }
            }
        }

#if DEBUG
        ToolbarItem(placement: .automatic) {
            Menu {
                Button(action: {
                    Task { await viewModel.insertBenchmarkSession(segmentCount: 10_000) }
                }) {
                    Label("生成 10,000 条测试会话", systemImage: "hammer")
                }
            } label: {
                Label("Debug", systemImage: "ladybug")
            }
        }
#endif
    }

    // MARK: - 数据库错误状态

    private func databaseErrorView(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 40))
                .foregroundColor(.orange)

            Text(NSLocalizedString("无法打开历史数据库", comment: ""))
                .font(.title3.bold())

            Text(message)
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 重命名弹窗

    private func renameSheet(for session: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(NSLocalizedString("重命名会话", comment: ""))
                .font(.headline)

            TextField(
                NSLocalizedString("会话标题", comment: ""),
                text: $renameDraftTitle
            )
            .textFieldStyle(.roundedBorder)
            .onSubmit {
                commitRename(session: session)
            }

            HStack {
                Spacer()
                Button(NSLocalizedString("取消", comment: "")) {
                    renamingSession = nil
                }
                .keyboardShortcut(.cancelAction)

                Button(NSLocalizedString("保存", comment: "")) {
                    commitRename(session: session)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(renameDraftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func commitRename(session: SessionRecord) {
        let newTitle = renameDraftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty else { return }
        renamingSession = nil
        Task {
            await viewModel.renameSession(id: session.id, newTitle: newTitle)
        }
    }

    // MARK: - 翻译目标语言选择弹窗

    private var translateLanguageSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(NSLocalizedString("选择翻译目标语言", comment: ""))
                .font(.headline)

            Picker(NSLocalizedString("目标语言", comment: ""), selection: $selectedTargetLanguage) {
                ForEach(TranslationLanguageOption.presets) { option in
                    Text(option.displayName).tag(option.id)
                }
            }
            .pickerStyle(.menu)

            TextField(
                NSLocalizedString("或输入自定义语言（可选）", comment: ""),
                text: $customTargetLanguage
            )
            .textFieldStyle(.roundedBorder)

            Text(NSLocalizedString("翻译结果将按片段与原文并排展示，不会修改数据库中的原始记录。", comment: ""))
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Spacer()
                Button(NSLocalizedString("取消", comment: "")) {
                    isShowingTranslateSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button(NSLocalizedString("下一步", comment: "")) {
                    let custom = customTargetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
                    let target = custom.isEmpty ? selectedTargetLanguage : custom
                    isShowingTranslateSheet = false
                    customTargetLanguage = ""
                    viewModel.requestTranslate(targetLanguage: target)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    // MARK: - AI 发送前确认对话框

    private func aiSendConfirmationSheet(_ confirmation: AISendConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill")
                    .font(.title2)
                    .foregroundColor(.orange)
                Text(NSLocalizedString("发送前确认", comment: ""))
                    .font(.headline)
            }

            Text(
                String(
                    format: NSLocalizedString("即将执行「%@」，以下转写文本将发送至外部或本地配置的服务（音频不会上传）：", comment: ""),
                    confirmation.action.displayTitle
                )
            )
            .font(.subheadline)
            .foregroundColor(.primary)

            VStack(alignment: .leading, spacing: 6) {
                LabeledContent(NSLocalizedString("发送范围", comment: "")) {
                    Text(
                        String(
                            format: NSLocalizedString("共 %d 条片段，约 %d 字", comment: ""),
                            confirmation.segmentCount,
                            confirmation.characterCount
                        )
                    )
                    .font(.subheadline.monospacedDigit())
                }
                LabeledContent(NSLocalizedString("目标服务", comment: "")) {
                    Text(confirmation.targetHost)
                        .font(.subheadline.monospaced())
                }
                LabeledContent(NSLocalizedString("模型", comment: "")) {
                    Text(confirmation.modelName)
                        .font(.subheadline.monospaced())
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )

            HStack {
                Spacer()
                Button(NSLocalizedString("取消", comment: "")) {
                    viewModel.cancelPendingAIAction()
                }
                .keyboardShortcut(.cancelAction)

                Button(NSLocalizedString("确认发送", comment: "")) {
                    viewModel.confirmPendingAIAction()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
