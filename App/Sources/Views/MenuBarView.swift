import ScribeCore
import SwiftUI

/// 菜单栏弹窗主视图（MenuBarExtra 窗口内容）。
public struct MenuBarView: View {
    @Bindable public var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 12) {
            headerSection
            Divider()

            if let permissionKind = model.permissionAlertKind {
                PermissionsBannerView(kind: permissionKind) {
                    model.showPermissionsGuide()
                }
            }

            if let recoveryTitle = model.historyViewModel.unfinishedSessionsBannerTitle {
                crashRecoveryBanner(title: recoveryTitle)
            }

            if let recoveryError = model.historyViewModel.recoveryErrorMessage {
                warningBanner(
                    title: NSLocalizedString("崩溃恢复失败", comment: ""),
                    detail: recoveryError
                )
            }

            if let meErr = model.meTrackErrorMessage {
                warningBanner(
                    title: NSLocalizedString("麦克风转写已停止，系统声音继续", comment: ""),
                    detail: meErr
                )
            }

            if let remoteErr = model.remoteTrackErrorMessage {
                warningBanner(
                    title: NSLocalizedString("系统声音转写已停止，麦克风继续", comment: ""),
                    detail: remoteErr
                )
            }

            if let generalErr = model.errorMessage {
                warningBanner(title: "提示", detail: generalErr)
            }

            if let persistErr = model.persistenceWarning {
                warningBanner(
                    title: persistErr,
                    detail: NSLocalizedString("转写不受影响；请查看日志或重新开始录制。", comment: "")
                )
            }

            if let waitingNotice = model.waitingForTargetAppsNotice {
                infoBanner(message: waitingNotice)
            }

            // 两路电平展示
            LevelMeterView(levels: model.levels)

            Divider()

            // 最近合并片段预览
            recentSegmentsSection

            Divider()

            // 悬浮字幕窗控制项
            subtitleControlsSection

            Divider()

            // 底部控制与退出按钮
            footerSection
        }
        .padding(14)
        .frame(width: 340)
    }

    // MARK: - 子视图构件

    private var headerSection: some View {
        HStack {
            HStack(spacing: 6) {
                StatusIconView(state: model.sessionState)
                    .imageScale(.medium)

                Text(stateDisplayText(model.sessionState))
                    .font(.subheadline.bold())

                if model.isSpeakerEchoSuppressionActive {
                    Text(NSLocalizedString("防回声", comment: ""))
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                        .foregroundColor(.accentColor)
                }
            }

            Spacer()

            if model.isRecording || model.isPaused {
                Text(model.formattedDuration)
                    .font(.system(.subheadline, design: .monospaced).bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(model.isPaused ? Color.orange.opacity(0.15) : Color.red.opacity(0.15))
                    )
                    .foregroundColor(model.isPaused ? .orange : .red)
            }
        }
    }

    private var recentSegmentsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(NSLocalizedString("实时转写预览", comment: ""))
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                Spacer()
                if !model.recentSegments.isEmpty {
                    Text("\(model.recentSegments.count) 条")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            if model.recentSegments.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "text.bubble")
                        .font(.title3)
                        .foregroundColor(.secondary.opacity(0.5))
                    Text(NSLocalizedString("暂无转写内容", comment: ""))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 70)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(model.recentSegments) { segment in
                            SegmentRowView(segment: segment)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 180)
            }
        }
    }

    private var subtitleControlsSection: some View {
        @Bindable var subtitleVM = model.subtitleViewModel

        return VStack(spacing: 8) {
            HStack {
                Label(NSLocalizedString("悬浮字幕窗", comment: ""), systemImage: "captions.bubble")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)

                Spacer()

                Button(action: {
                    model.toggleSubtitleVisibility()
                }) {
                    Text(model.subtitleViewModel.isVisible ? NSLocalizedString("隐藏", comment: "") : NSLocalizedString("显示", comment: ""))
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            // 点击穿透状态与恢复入口
            if model.subtitleViewModel.isClickThrough {
                Button(action: {
                    model.subtitleViewModel.isClickThrough = false
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.tap.fill")
                        Text(NSLocalizedString("恢复字幕窗交互 (当前点击穿透中)", comment: ""))
                    }
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .controlSize(.small)
            } else {
                HStack {
                    Toggle(isOn: $subtitleVM.isClickThrough) {
                        Text(NSLocalizedString("开启点击穿透（忽略鼠标）", comment: ""))
                            .font(.caption)
                    }
                    .toggleStyle(.checkbox)

                    Spacer()
                }
            }

            // 透明度调节滑动条
            HStack(spacing: 8) {
                Text(NSLocalizedString("透明度", comment: ""))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Slider(value: $subtitleVM.opacity, in: 0.2...1.0)
                    .controlSize(.mini)
                Text("\(Int(model.subtitleViewModel.opacity * 100))%")
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.35))
        )
    }

    private var footerSection: some View {
        HStack {
            // 控制按钮
            if model.canStart {
                Button(action: {
                    Task { await model.start() }
                }) {
                    Label(NSLocalizedString("开始录制", comment: ""), systemImage: "record.circle")
                        .font(.body.bold())
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else if model.isRecording {
                Button(action: {
                    Task { await model.pause() }
                }) {
                    Label(NSLocalizedString("暂停", comment: ""), systemImage: "pause.fill")
                }
                .buttonStyle(.bordered)

                Button(action: {
                    Task { await model.stop() }
                }) {
                    Label(NSLocalizedString("停止", comment: ""), systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.secondary)
            } else if model.isPaused {
                Button(action: {
                    Task { await model.resume() }
                }) {
                    Label(NSLocalizedString("继续", comment: ""), systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)

                Button(action: {
                    Task { await model.stop() }
                }) {
                    Label(NSLocalizedString("停止", comment: ""), systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
            } else {
                ProgressView()
                    .controlSize(.small)
            }

            Spacer()

            Button(action: {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: HistoryWindowID.main)
            }) {
                Text(NSLocalizedString("历史", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)

            Text("·")
                .font(.caption)
                .foregroundColor(.secondary.opacity(0.5))

            Button(action: {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            }) {
                Text(NSLocalizedString("设置…", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)

            Text("·")
                .font(.caption)
                .foregroundColor(.secondary.opacity(0.5))

            Button(action: {
                model.checkForUpdates()
            }) {
                Text(model.updaterController.menuDisplayTitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!model.updaterController.canCheckForUpdates)
            .help(model.updaterController.unconfiguredStatusReason ?? model.updaterController.menuTitle)

            Text("·")
                .font(.caption)
                .foregroundColor(.secondary.opacity(0.5))

            Button(action: {
                NSApplication.shared.terminate(nil)
            }) {
                Text(NSLocalizedString("退出 Scribe", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    private func crashRecoveryBanner(title: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .foregroundColor(.orange)
                Text(title)
                    .font(.caption.bold())
                    .foregroundColor(.primary)
            }

            HStack(spacing: 6) {
                Button(NSLocalizedString("恢复全部", comment: "")) {
                    Task { await model.historyViewModel.recoverAllUnfinishedSessions() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(NSLocalizedString("逐个查看", comment: "")) {
                    model.historyViewModel.inspectFirstUnfinishedSession()
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: HistoryWindowID.main)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(NSLocalizedString("删除", comment: ""), role: .destructive) {
                    Task { await model.historyViewModel.discardAllUnfinishedSessions() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.orange.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.orange.opacity(0.3), lineWidth: 1)
        )
    }

    private func infoBanner(message: String) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: "hourglass")
                .foregroundColor(.blue)
                .imageScale(.small)
            Text(message)
                .font(.caption)
                .foregroundColor(.primary)
                .lineLimit(2)
            Spacer()
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.blue.opacity(0.1))
        )
    }

    private func warningBanner(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundColor(.orange)
                .imageScale(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.bold())
                Text(detail)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Spacer()
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.orange.opacity(0.1))
        )
    }

    private func stateDisplayText(_ state: SessionState) -> String {
        switch state {
        case .idle:
            return NSLocalizedString("空闲", comment: "")
        case .preparing:
            return NSLocalizedString("准备中", comment: "")
        case .recording:
            return NSLocalizedString("录制中", comment: "")
        case .paused:
            return NSLocalizedString("已暂停", comment: "")
        case .finishing:
            return NSLocalizedString("结束中", comment: "")
        case .done:
            return NSLocalizedString("已完成", comment: "")
        }
    }
}
