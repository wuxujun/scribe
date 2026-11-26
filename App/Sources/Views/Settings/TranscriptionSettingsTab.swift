import ScribeASR
import ScribeCore
import SwiftUI

/// 设置页：转写分页（引擎、Whisper 模型、中间推理、简繁统一、语言）。
public struct TranscriptionSettingsTab: View {
    @Bindable public var store: SettingsStore
    public let isRecordingActive: Bool
    public let lastASRDecision: ASRFactoryDecision?

    public init(
        store: SettingsStore,
        isRecordingActive: Bool,
        lastASRDecision: ASRFactoryDecision?
    ) {
        self.store = store
        self.isRecordingActive = isRecordingActive
        self.lastASRDecision = lastASRDecision
    }

    public var body: some View {
        Form {
            if isRecordingActive {
                Section {
                    NextRecordingNoticeBanner(
                        message: NSLocalizedString("当前正在录制，转写设置将在下次开始录制时生效。", comment: "")
                    )
                }
            }

            Section(NSLocalizedString("转写引擎", comment: "")) {
                Picker(NSLocalizedString("引擎选择", comment: ""), selection: $store.enginePreference) {
                    Text(EnginePreference.auto.displayName)
                        .tag(EnginePreference.auto)
                    Text(EnginePreference.whisper.displayName)
                        .tag(EnginePreference.whisper)
                    Text(appleSpeechLabel)
                        .tag(EnginePreference.appleSpeech)
                        .disabled(!store.isAppleSpeechSelectable)
                }

                if !store.isAppleSpeechSelectable {
                    Text(NSLocalizedString("Apple Speech 仅在 macOS 26 及以上版本可用，当前系统默认使用 Whisper。", comment: ""))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                decisionRow
            }

            Section(NSLocalizedString("Whisper 参数", comment: "")) {
                HStack {
                    TextField(
                        NSLocalizedString("Whisper 模型名", comment: ""),
                        text: $store.whisperModelName,
                        prompt: Text(NSLocalizedString("留空使用默认轻量模型", comment: ""))
                    )
                    Menu(NSLocalizedString("预设", comment: "")) {
                        Button(NSLocalizedString("默认轻量模型", comment: "")) {
                            store.whisperModelName = ""
                        }
                        Divider()
                        ForEach(SettingsStore.whisperModelPresets, id: \.self) { preset in
                            Button(preset) {
                                store.whisperModelName = preset
                            }
                        }
                    }
                    .fixedSize()
                }

                Toggle(NSLocalizedString("启用中间推理（实时草稿）", comment: ""), isOn: $store.enableInterimResults)
                Text(NSLocalizedString("开启后会在说话过程中实时刷新草稿字幕，但会增加 CPU/GPU 负载。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section(NSLocalizedString("语言与文字", comment: "")) {
                Picker(NSLocalizedString("识别语言", comment: ""), selection: $store.localeIdentifier) {
                    ForEach(SupportedLanguage.allSupported) { lang in
                        Text(lang.displayName).tag(lang.id)
                    }
                }

                Toggle(NSLocalizedString("简繁统一（转为简体中文）", comment: ""), isOn: $store.enableScriptNormalization)
            }
        }
        .formStyle(.grouped)
    }

    private var appleSpeechLabel: String {
        if store.isAppleSpeechSelectable {
            return EnginePreference.appleSpeech.displayName
        } else {
            return NSLocalizedString("Apple Speech（需要 macOS 26+）", comment: "")
        }
    }

    @ViewBuilder
    private var decisionRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(NSLocalizedString("最近一次引擎决策", comment: ""))
                .font(.caption.bold())
                .foregroundColor(.secondary)

            if let decision = lastASRDecision {
                HStack(spacing: 6) {
                    Text(engineDisplayName(decision.selectedEngine))
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(decision.isFallback ? Color.orange.opacity(0.18) : Color.green.opacity(0.18))
                        )
                        .foregroundColor(decision.isFallback ? .orange : .green)

                    if decision.isFallback {
                        Text(NSLocalizedString("已回退", comment: ""))
                            .font(.caption2.bold())
                            .foregroundColor(.orange)
                    }

                    Text(decision.reason.description)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else {
                Text(NSLocalizedString("尚未开始录制；开始录制后将显示实际选用的引擎与回退原因。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func engineDisplayName(_ engine: ASREngineKind) -> String {
        switch engine {
        case .appleSpeech:
            return "Apple Speech"
        case .whisper:
            return "Whisper"
        case .cloud:
            return "Cloud"
        }
    }
}
