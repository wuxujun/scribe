import ScribeCore
import SwiftUI

/// 菜单栏弹窗主视图（MenuBarExtra 窗口内容）。
public struct MenuBarView: View {
    @Bindable public var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 12) {
            headerSection
            Divider()

            if let permissionKind = model.permissionAlertKind {
                PermissionsBannerView(kind: permissionKind) {
                    model.openSystemSettings()
                }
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

            // 两路电平展示
            LevelMeterView(levels: model.levels)

            Divider()

            // 最近合并片段预览
            recentSegmentsSection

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
                NSApplication.shared.terminate(nil)
            }) {
                Text(NSLocalizedString("退出 Scribe", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
        }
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
