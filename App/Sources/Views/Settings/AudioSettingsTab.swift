import AppKit
import ScribeCapture
import SwiftUI

/// 设置页：音频分页（麦克风设备选择、采集范围、耳机快捷开关、高级串音去重）。
public struct AudioSettingsTab: View {
    @Bindable public var store: SettingsStore
    public let isRecordingActive: Bool
    public let isMicSourceFallbackActive: Bool
    @State private var appSearchText: String = ""

    public init(
        store: SettingsStore,
        isRecordingActive: Bool,
        isMicSourceFallbackActive: Bool = false
    ) {
        self.store = store
        self.isRecordingActive = isRecordingActive
        self.isMicSourceFallbackActive = isMicSourceFallbackActive
    }

    public var body: some View {
        Form {
            if isRecordingActive {
                Section {
                    NextRecordingNoticeBanner(
                        message: NSLocalizedString("当前正在录制，音频设置将在下次开始录制时生效。", comment: "")
                    )
                }
            }

            Section(NSLocalizedString("麦克风输入", comment: "")) {
                HStack {
                    Picker(NSLocalizedString("麦克风设备", comment: ""), selection: microphoneSelectionBinding) {
                        Text(NSLocalizedString("系统默认", comment: ""))
                            .tag(Optional<String>.none)
                        ForEach(store.availableMicrophones) { device in
                            Text(device.name)
                                .tag(Optional<String>.some(device.id))
                        }
                    }

                    Button(action: {
                        store.refreshMicrophones()
                    }) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help(NSLocalizedString("刷新麦克风列表", comment: ""))
                }

                if let notice = store.disconnectedMicrophoneNotice {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(notice)
                                .font(.caption)
                                .foregroundColor(.primary)
                            Button(NSLocalizedString("确认并切换为系统默认", comment: "")) {
                                store.resetMicrophoneToSystemDefault()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                        Spacer()
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.orange.opacity(0.12))
                    )
                }
            }

            Section(NSLocalizedString("采集范围", comment: "")) {
                Picker(NSLocalizedString("系统声音采集", comment: ""), selection: $store.captureScopeMode) {
                    ForEach(CaptureScopeMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .onChange(of: store.captureScopeMode) { _, newValue in
                    if newValue == .selectedApps && store.availableRunningApplications.isEmpty {
                        Task { await store.refreshRunningApplications() }
                    }
                }

                if store.captureScopeMode == .selectedApps {
                    Text(NSLocalizedString("仅录制所选应用的系统声音，麦克风采集不受影响；修改将在下次开始录制时生效。", comment: ""))
                        .font(.caption)
                        .foregroundColor(.secondary)

                    if store.isSelectedAppsScopeEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text(NSLocalizedString("未选择任何应用；开始录制时将仅录制麦克风，不采集系统声音。", comment: ""))
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(NSLocalizedString("常用会议软件预设", comment: ""))
                                .font(.caption.bold())
                                .foregroundColor(.secondary)
                            Spacer()
                            if !store.captureTargetBundleIDs.isEmpty {
                                Text(String(format: NSLocalizedString("已选 %d 项", comment: ""), store.captureTargetBundleIDs.count))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }

                        ForEach(AppFilterPreset.meetingPresets) { preset in
                            VStack(alignment: .leading, spacing: 2) {
                                Toggle(isOn: presetSelectionBinding(preset)) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(preset.localizedName)
                                        Text(preset.bundleIDs.joined(separator: ", "))
                                            .font(.caption2.monospaced())
                                            .foregroundColor(.secondary)
                                    }
                                }
                                .toggleStyle(.checkbox)

                                if preset.isVerificationPending {
                                    Text(preset.localizedVerificationNote)
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                        .padding(.leading, 20)
                                }
                            }
                        }
                    }
                    .padding(.top, 4)

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(NSLocalizedString("运行中应用", comment: ""))
                                .font(.caption.bold())
                                .foregroundColor(.secondary)
                            Spacer()
                            if store.isLoadingRunningApplications {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Button(action: {
                                Task { await store.refreshRunningApplications() }
                            }) {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                            .disabled(store.isLoadingRunningApplications)
                            .help(NSLocalizedString("刷新运行中应用列表", comment: ""))
                        }

                        TextField(NSLocalizedString("搜索应用名称或 Bundle ID", comment: ""), text: $appSearchText)
                            .textFieldStyle(.roundedBorder)

                        if let errorMsg = store.runningApplicationsErrorMessage {
                            Text(errorMsg)
                                .font(.caption2)
                                .foregroundColor(.orange)
                        }

                        if filteredRunningApplications.isEmpty {
                            Text(appSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                 ? NSLocalizedString("暂无可共享的运行中应用，可点击右上角刷新。", comment: "")
                                 : NSLocalizedString("未找到匹配的运行中应用", comment: ""))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 6) {
                                    ForEach(filteredRunningApplications) { app in
                                        Toggle(isOn: bundleIDSelectionBinding(app.bundleIdentifier)) {
                                            HStack(spacing: 8) {
                                                appIconView(iconData: app.iconData)
                                                VStack(alignment: .leading, spacing: 1) {
                                                    Text(app.applicationName)
                                                        .lineLimit(1)
                                                    Text(app.bundleIdentifier)
                                                        .font(.caption2.monospaced())
                                                        .foregroundColor(.secondary)
                                                        .lineLimit(1)
                                                }
                                            }
                                        }
                                        .toggleStyle(.checkbox)
                                    }
                                }
                            }
                            .frame(maxHeight: 160)
                        }
                    }
                    .padding(.top, 4)
                }
            }

            Section(NSLocalizedString("收音环境", comment: "")) {
                Toggle(NSLocalizedString("我在戴耳机", comment: ""), isOn: $store.isWearingHeadphones)
                Text(NSLocalizedString("戴耳机时麦克风不会录到扬声器外放的对方声音，开启此项将自动关闭串音去重。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)

                Divider()

                Toggle(NSLocalizedString("启用外放防回声（VPIO）", comment: ""), isOn: $store.speakerEchoSuppression)
                    .disabled(store.isWearingHeadphones)

                Text(NSLocalizedString("使用系统级 VoiceProcessingIO 抑制扬声器外放回声（实测约可降低 8–10 dB 泄漏），可能略微影响麦克风音质。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)

                if store.speakerEchoSuppression && !store.isWearingHeadphones {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .foregroundColor(.orange)
                        Text(
                            store.captureScopeMode == .allSystemAudio
                                ? NSLocalizedString("当前为「全部系统声音」模式，开启防回声后仍建议保持适当音量或配合串音去重使用。", comment: "")
                                : NSLocalizedString("当前为「只采集指定应用」模式，系统会针对扬声器播放进行回声消除。", comment: "")
                        )
                        .font(.caption)
                        .foregroundColor(.orange)
                    }
                }

                if isMicSourceFallbackActive {
                    Text(NSLocalizedString("VPIO 初始化失败，本次录制已自动回退为标准麦克风采集。", comment: ""))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section {
                Toggle(NSLocalizedString("启用串音去重", comment: ""), isOn: $store.crosstalkEnabled)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(NSLocalizedString("相似度阈值", comment: ""))
                        Spacer()
                        Text("\(Int((store.crosstalkSimilarityThreshold * 100).rounded()))%")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $store.crosstalkSimilarityThreshold, in: 0.50...0.95, step: 0.05)
                        .disabled(!store.crosstalkEnabled)
                    Text(NSLocalizedString("当麦克风与系统声音时间重叠且文本相似度达到此阈值时，自动丢弃我方回声片段（默认 80%）。", comment: ""))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } header: {
                HStack(spacing: 6) {
                    Text(NSLocalizedString("串音去重", comment: ""))
                    Text(NSLocalizedString("高级", comment: ""))
                        .font(.caption2.bold())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.18)))
                        .foregroundColor(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            store.refreshMicrophones()
            if store.captureScopeMode == .selectedApps && store.availableRunningApplications.isEmpty {
                Task { await store.refreshRunningApplications() }
            }
        }
    }

    private var filteredRunningApplications: [ShareableApplication] {
        let query = appSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.availableRunningApplications }
        return store.availableRunningApplications.filter { app in
            app.applicationName.localizedCaseInsensitiveContains(query)
                || app.bundleIdentifier.localizedCaseInsensitiveContains(query)
        }
    }

    private func presetSelectionBinding(_ preset: AppFilterPreset) -> Binding<Bool> {
        Binding(
            get: { store.isPresetSelected(preset) },
            set: { store.setPreset(preset, selected: $0) }
        )
    }

    private func bundleIDSelectionBinding(_ bundleID: String) -> Binding<Bool> {
        Binding(
            get: { store.isBundleIDSelected(bundleID) },
            set: { store.setBundleID(bundleID, selected: $0) }
        )
    }

    @ViewBuilder
    private func appIconView(iconData: Data?) -> some View {
        if let iconData, let nsImage = NSImage(data: iconData) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 18, height: 18)
        } else {
            Image(systemName: "app.dashed")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 18, height: 18)
                .foregroundColor(.secondary)
        }
    }

    private var microphoneSelectionBinding: Binding<String?> {
        Binding(
            get: { store.effectiveMicrophoneDeviceID },
            set: { newValue in
                store.microphoneDeviceID = newValue
            }
        )
    }
}
