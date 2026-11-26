import SwiftUI

/// 设置页：音频分页（麦克风设备选择、耳机快捷开关、高级串音去重）。
public struct AudioSettingsTab: View {
    @Bindable public var store: SettingsStore
    public let isRecordingActive: Bool

    public init(store: SettingsStore, isRecordingActive: Bool) {
        self.store = store
        self.isRecordingActive = isRecordingActive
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

            Section(NSLocalizedString("收音环境", comment: "")) {
                Toggle(NSLocalizedString("我在戴耳机", comment: ""), isOn: $store.isWearingHeadphones)
                Text(NSLocalizedString("戴耳机时麦克风不会录到扬声器外放的对方声音，开启此项将自动关闭串音去重。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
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
