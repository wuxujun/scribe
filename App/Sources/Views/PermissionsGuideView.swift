import ScribeCapture
import ScribeCore
import SwiftUI

/// Scribe 权限引导主窗口视图（普通独立窗口）。
public struct PermissionsGuideView: View {
    @Bindable public var viewModel: PermissionsGuideViewModel

    public init(viewModel: PermissionsGuideViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 16) {
            headerSection

            Divider()

            // 权限列表卡片
            VStack(spacing: 12) {
                screenRecordingRow
                Divider()
                microphoneRow
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            )

            // 全部授权成功状态横幅
            if viewModel.isAllGranted {
                allGrantedBanner
            } else if viewModel.showsRestartHint {
                restartHintBanner
            }

            Divider()

            footerSection
        }
        .padding(20)
        .frame(width: 540)
        .onAppear {
            viewModel.startAutoRefresh()
        }
        .onDisappear {
            viewModel.stopAutoRefresh()
        }
    }

    // MARK: - 头部介绍

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "waveform.circle.fill")
                .resizable()
                .frame(width: 44, height: 44)
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 4) {
                Text(NSLocalizedString("欢迎使用 Scribe", comment: ""))
                    .font(.title2.bold())

                Text(NSLocalizedString("Scribe 是一款纯离线的 Mac 实时语音转文字应用。为了在本地捕获系统声音与麦克风音频，需要以下两项系统权限。所有数据仅在您的 Mac 本地处理，绝不上传到任何服务器。", comment: ""))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 屏幕录制权限行

    private var screenRecordingRow: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "display")
                .font(.title2)
                .foregroundColor(.accentColor)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(NSLocalizedString("屏幕与系统音频录制", comment: ""))
                        .font(.headline)
                    Spacer()
                    statusBadge(for: viewModel.screenRecordingState)
                }

                Text(NSLocalizedString("用于捕获系统声音（对方发言）。Scribe 仅在本地分析音频流以生成文字，不会记录或保存您的屏幕画面，亦不会上传任何数据。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if viewModel.screenRecordingState == .restricted {
                    restrictedNotice
                } else if !viewModel.isScreenRecordingGranted {
                    HStack(spacing: 8) {
                        Button(action: {
                            viewModel.requestScreenCapture()
                        }) {
                            Text(NSLocalizedString("请求授权", comment: ""))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button(action: {
                            viewModel.openSystemSettings(for: .screenRecording)
                        }) {
                            Text(NSLocalizedString("打开系统设置", comment: ""))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    // MARK: - 麦克风权限行

    private var microphoneRow: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "mic.fill")
                .font(.title2)
                .foregroundColor(.accentColor)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(NSLocalizedString("麦克风", comment: ""))
                        .font(.headline)
                    Spacer()
                    statusBadge(for: viewModel.microphoneState)
                }

                Text(NSLocalizedString("用于捕获您的说话声音以生成文字。所有音频仅在本地进行语音识别，严格保护您的隐私，绝不上传。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if viewModel.microphoneState == .restricted {
                    restrictedNotice
                } else if !viewModel.isMicrophoneGranted {
                    HStack(spacing: 8) {
                        if viewModel.microphoneState == .notDetermined {
                            Button(action: {
                                viewModel.requestMicrophone()
                            }) {
                                if viewModel.isRequestingMicrophone {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text(NSLocalizedString("请求授权", comment: ""))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(viewModel.isRequestingMicrophone)
                        }

                        if viewModel.microphoneState == .denied {
                            Button(action: {
                                viewModel.openSystemSettings(for: .microphone)
                            }) {
                                Text(NSLocalizedString("打开系统设置", comment: ""))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        } else {
                            Button(action: {
                                viewModel.openSystemSettings(for: .microphone)
                            }) {
                                Text(NSLocalizedString("打开系统设置", comment: ""))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    // MARK: - 状态标签组件

    @ViewBuilder
    private func statusBadge(for state: PermissionState) -> some View {
        switch state {
        case .granted:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Text(NSLocalizedString("已授权", comment: ""))
                    .font(.caption.bold())
                    .foregroundColor(.green)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.green.opacity(0.12), in: Capsule())

        case .notDetermined:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text(NSLocalizedString("未授权", comment: ""))
                    .font(.caption.bold())
                    .foregroundColor(.orange)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.orange.opacity(0.12), in: Capsule())

        case .denied:
            HStack(spacing: 4) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.red)
                Text(NSLocalizedString("已拒绝", comment: ""))
                    .font(.caption.bold())
                    .foregroundColor(.red)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.red.opacity(0.12), in: Capsule())

        case .restricted:
            HStack(spacing: 4) {
                Image(systemName: "lock.fill")
                    .foregroundColor(.secondary)
                Text(NSLocalizedString("受系统限制", comment: ""))
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.secondary.opacity(0.12), in: Capsule())
        }
    }

    private var restrictedNotice: some View {
        Text(NSLocalizedString("受系统策略限制，需管理员解除限制", comment: ""))
            .font(.caption2)
            .foregroundColor(.secondary)
            .padding(.top, 2)
    }

    private var allGrantedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
                .font(.title3)

            Text(NSLocalizedString("所有必要权限均已授权！您可以开始使用 Scribe 进行实时转写。", comment: ""))
                .font(.caption.bold())
                .foregroundColor(.primary)

            Spacer()
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.green.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.green.opacity(0.3), lineWidth: 1)
        )
    }

    // MARK: - 底部操作栏

    private var footerSection: some View {
        VStack(spacing: 10) {
            HStack {
                Button(action: {
                    viewModel.refresh()
                }) {
                    Label(NSLocalizedString("刷新状态", comment: ""), systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if viewModel.isAllGranted {
                    Button(action: {
                        if let onClose = viewModel.onClose {
                            onClose()
                        } else {
                            NSApplication.shared.keyWindow?.close()
                        }
                    }) {
                        Text(NSLocalizedString("开始使用", comment: ""))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                } else {
                    Button(action: {
                        if let onClose = viewModel.onClose {
                            onClose()
                        } else {
                            NSApplication.shared.keyWindow?.close()
                        }
                    }) {
                        Text(NSLocalizedString("关闭", comment: ""))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                }
            }

            if viewModel.showsAdHocSigningHint {
                adHocSigningHint
            }
        }
    }

    // MARK: - 重启提示（F-3）

    private var restartHintBanner: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundColor(.orange)
                .font(.title3)

            Text(NSLocalizedString("在系统设置中开启后，需要重新启动 Scribe 才能生效", comment: ""))
                .font(.caption.bold())
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer()

            Button(action: {
                Task { await viewModel.restartApp() }
            }) {
                Text(NSLocalizedString("重新启动 Scribe", comment: ""))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(viewModel.isRestarting)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.3), lineWidth: 1)
        )
    }

    // MARK: - ad-hoc 签名开发提示（仅 Debug，KI-3）

    private var adHocSigningHint: some View {
        HStack(spacing: 4) {
            Image(systemName: "hammer")
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(NSLocalizedString("当前为 ad-hoc 签名，每次重新构建都需要重新授权，见 App/README.md", comment: ""))
                .font(.caption2)
                .foregroundColor(.secondary)
            Spacer()
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("权限引导 - 首次打开(全未授权)") {
    let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .notDetermined)
    PermissionsGuideView(viewModel: PermissionsGuideViewModel(checker: mock))
}

#Preview("权限引导 - 麦克风已拒绝") {
    let mock = MockPermissionChecker(screenRecording: .granted, microphone: .denied)
    PermissionsGuideView(viewModel: PermissionsGuideViewModel(checker: mock))
}

#Preview("权限引导 - 受管理员限制") {
    let mock = MockPermissionChecker(screenRecording: .restricted, microphone: .restricted)
    PermissionsGuideView(viewModel: PermissionsGuideViewModel(checker: mock))
}

#Preview("权限引导 - 全部已授权") {
    let mock = MockPermissionChecker(screenRecording: .granted, microphone: .granted)
    PermissionsGuideView(viewModel: PermissionsGuideViewModel(checker: mock))
}

#Preview("权限引导 - 授权后需重启") {
    let mock = MockPermissionChecker(screenRecording: .notDetermined, microphone: .granted)
    let viewModel = PermissionsGuideViewModel(checker: mock, adHocSigningInspector: { true })
    viewModel.openSystemSettings(for: .screenRecording)
    viewModel.handleAppDidBecomeActive()
    return PermissionsGuideView(viewModel: viewModel)
}
#endif
