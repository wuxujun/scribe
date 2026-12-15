import ScribeCore
import ScribeStorage
import SwiftUI

/// 历史主窗口左栏：搜索框、按会话分组的搜索结果、会话列表以及 5 秒撤销删除提示条。
public struct HistorySidebarView: View {
    @Bindable public var viewModel: HistoryViewModel
    public let onRequestRename: (SessionRecord) -> Void

    public init(
        viewModel: HistoryViewModel,
        onRequestRename: @escaping (SessionRecord) -> Void
    ) {
        self.viewModel = viewModel
        self.onRequestRename = onRequestRename
    }

    public var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()

            ZStack(alignment: .bottom) {
                contentBody

                if let pending = viewModel.pendingDeletion {
                    undoDeleteToast(for: pending)
                        .padding(10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: viewModel.pendingDeletion?.session.id)
        }
        .frame(minHeight: 0, maxHeight: .infinity)
    }

    // MARK: - 搜索栏

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField(
                NSLocalizedString("搜索转写内容…", comment: ""),
                text: $viewModel.searchQuery
            )
            .textFieldStyle(.plain)

            if viewModel.isSearching {
                ProgressView()
                    .controlSize(.small)
            } else if viewModel.isSearchActive {
                Button(action: {
                    viewModel.clearSearch()
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("清除搜索", comment: ""))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    // MARK: - 内容区（搜索结果或会话列表）

    @ViewBuilder
    private var contentBody: some View {
        if viewModel.isSearchActive {
            searchResultsBody
        } else {
            sessionListBody
        }
    }

    @ViewBuilder
    private var searchResultsBody: some View {
        if let err = viewModel.searchErrorMessage {
            emptyStateView(
                icon: "exclamationmark.triangle",
                title: NSLocalizedString("搜索出错", comment: ""),
                subtitle: err
            )
        } else if !viewModel.isSearching && viewModel.searchGroups.isEmpty {
            emptyStateView(
                icon: "magnifyingglass",
                title: NSLocalizedString("未找到匹配的转写内容", comment: ""),
                subtitle: String(
                    format: NSLocalizedString("没有包含「%@」的转写片段", comment: ""),
                    viewModel.searchQuery
                )
            )
        } else {
            List {
                ForEach(viewModel.searchGroups) { group in
                    Section {
                        ForEach(group.hits) { hit in
                            searchHitRow(hit)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    viewModel.selectSearchResult(hit)
                                }
                        }
                    } header: {
                        HStack {
                            Text(group.sessionTitle)
                                .font(.caption.bold())
                                .lineLimit(1)
                            Spacer()
                            Text(
                                String(
                                    format: NSLocalizedString("%d 条命中", comment: ""),
                                    group.hits.count
                                )
                            )
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func searchHitRow(_ hit: SearchResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(hit.speaker == .me
                     ? NSLocalizedString("我", comment: "")
                     : NSLocalizedString("对方", comment: ""))
                    .font(.caption2.bold())
                    .foregroundColor(.secondary)

                Text(HistoryTimeFormatter.formatTimestamp(hit.start))
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)

                Spacer()
            }

            Text(SearchHighlightBuilder.attributedString(for: hit))
                .font(.caption)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var sessionListBody: some View {
        if viewModel.visibleSessions.isEmpty {
            emptyStateView(
                icon: "clock.arrow.circlepath",
                title: NSLocalizedString("暂无历史会话", comment: ""),
                subtitle: NSLocalizedString("从菜单栏开始录制后，转写记录将自动保存在这里。", comment: "")
            )
        } else {
            List(selection: $viewModel.selectedSessionID) {
                ForEach(viewModel.visibleSessions) { session in
                    sessionRow(session)
                        .tag(session.id)
                        .contextMenu {
                            Button(NSLocalizedString("重命名…", comment: "")) {
                                onRequestRename(session)
                            }
                            Divider()
                            Button(NSLocalizedString("删除", comment: ""), role: .destructive) {
                                viewModel.requestDeleteSession(session)
                            }
                        }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func sessionRow(_ session: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(session.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if session.endedAt == nil {
                    Text(NSLocalizedString("未完成", comment: ""))
                        .font(.caption2.bold())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(Color.orange.opacity(0.2))
                        )
                        .foregroundColor(.orange)
                }
            }

            HStack(spacing: 8) {
                Text(session.startedAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption2)
                    .foregroundColor(.secondary)

                if let durationText = HistoryTimeFormatter.formatDuration(
                    startedAt: session.startedAt,
                    endedAt: session.endedAt
                ) {
                    Text(durationText)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.secondary)
                }

                Spacer()

                Text(HistoryTimeFormatter.engineDisplayName(session.engine))
                    .font(.caption2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.14))
                    )
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - 5 秒撤销删除提示条

    private func undoDeleteToast(for pending: PendingSessionDeletion) -> some View {
        HStack(spacing: 10) {
            Text(
                String(
                    format: NSLocalizedString("已删除「%@」", comment: ""),
                    pending.session.title
                )
            )
            .font(.caption)
            .lineLimit(1)

            Spacer()

            Button(NSLocalizedString("撤销", comment: "")) {
                viewModel.undoDelete()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
        )
    }

    private func emptyStateView(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundColor(.secondary.opacity(0.6))
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 220)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
