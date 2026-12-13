import AppKit
import ScribeASR
import ScribeCore
import ScribeStorage
import SwiftUI

/// 设置页：转写分页（引擎、Whisper 参数、热词、语言与文字）。
public struct TranscriptionSettingsTab: View {
    @Bindable public var store: SettingsStore
    public let isRecordingActive: Bool
    public let lastASRDecision: ASRFactoryDecision?

    @State private var newHotwordText: String = ""
    @State private var newHotwordWeight: Double = HotwordStore.defaultWeight
    @State private var isShowingBatchPastePopover: Bool = false
    @State private var batchPasteText: String = ""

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
                        message: NSLocalizedString("当前正在录制，转写设置与热词将在下次开始录制时生效。", comment: "")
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
                        prompt: Text(Self.defaultWhisperModelPrompt)
                    )
                    Menu(NSLocalizedString("预设", comment: "")) {
                        Button(Self.defaultWhisperModelMenuTitle) {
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

            hotwordsSection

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

    // MARK: - 热词分组（B-5）

    @ViewBuilder
    private var hotwordsSection: some View {
        Section {
            Text(NSLocalizedString("热词作为 Whisper 解码提示,最多约 64 个 token 生效,按权重优先保留", comment: ""))
                .font(.caption)
                .foregroundColor(.secondary)

            if store.isEffectiveEngineAppleSpeech {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.caption)
                    Text(NSLocalizedString("当前引擎为 Apple Speech,热词仅对 Whisper 生效", comment: ""))
                        .font(.caption)
                        .foregroundColor(.orange)
                    Spacer()
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.orange.opacity(0.12))
                )
            }

            HStack(spacing: 8) {
                TextField(
                    NSLocalizedString("输入专有名词、人名或术语（支持逗号/顿号/换行批量分隔）", comment: ""),
                    text: $newHotwordText
                )
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    submitNewHotword()
                }
                .onChange(of: newHotwordText) { _, _ in
                    if store.hotwordStore.validationMessage != nil {
                        store.hotwordStore.clearValidationMessage()
                    }
                }

                Picker(NSLocalizedString("权重", comment: ""), selection: $newHotwordWeight) {
                    ForEach(HotwordStore.weightOptions, id: \.self) { w in
                        Text(String(format: "%.1f", w)).tag(w)
                    }
                }
                .labelsHidden()
                .frame(width: 68)
                .help(NSLocalizedString("初始权重（0.5–3.0，默认 1.0）", comment: ""))

                Button(NSLocalizedString("添加", comment: "")) {
                    submitNewHotword()
                }
                .disabled(newHotwordText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button(NSLocalizedString("批量粘贴", comment: "")) {
                    pasteFromClipboardOrOpenSheet()
                }
                .popover(isPresented: $isShowingBatchPastePopover, arrowEdge: .bottom) {
                    batchPastePopoverContent
                }
            }

            if let message = store.hotwordStore.validationMessage {
                HStack(spacing: 6) {
                    Image(systemName: store.hotwordStore.isValidationWarning ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundColor(store.hotwordStore.isValidationWarning ? .orange : .green)
                        .font(.caption)
                    Text(message)
                        .font(.caption)
                        .foregroundColor(store.hotwordStore.isValidationWarning ? .orange : .secondary)
                    Spacer()
                }
            }

            if store.hotwordStore.hotwords.isEmpty {
                Text(NSLocalizedString("暂无热词。可添加会议中常见的专有名词、产品名或英文缩写。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(store.hotwordStore.hotwords, id: \.word) { item in
                            hotwordRow(for: item)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 170)
            }
        } header: {
            HStack {
                Text(NSLocalizedString("热词", comment: ""))
                Spacer()
                Text("\(store.hotwordStore.hotwords.count) / \(HotwordStore.maxHotwordCount)")
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func hotwordRow(for item: HotwordRecord) -> some View {
        HStack(spacing: 10) {
            Text(item.word)
                .font(.body)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer()

            HStack(spacing: 4) {
                Text(NSLocalizedString("权重", comment: ""))
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Stepper(
                    value: weightBinding(for: item.word, currentWeight: item.weight),
                    in: HotwordStore.minWeight...HotwordStore.maxWeight,
                    step: HotwordStore.weightStep
                ) {
                    Text(String(format: "%.1f", item.weight))
                        .font(.caption.monospaced())
                        .frame(width: 28, alignment: .trailing)
                }
                .fixedSize()
            }

            Button(role: .destructive) {
                store.hotwordStore.deleteHotword(item)
            } label: {
                Image(systemName: "trash")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
            .help(NSLocalizedString("删除热词", comment: ""))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.07))
        )
    }

    @ViewBuilder
    private var batchPastePopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(NSLocalizedString("批量粘贴热词", comment: ""))
                .font(.headline)

            Text(NSLocalizedString("支持按换行、逗号（, / ，）或顿号（、）拆分多个热词：", comment: ""))
                .font(.caption)
                .foregroundColor(.secondary)

            TextEditor(text: $batchPasteText)
                .font(.body)
                .frame(width: 300, height: 120)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )

            HStack {
                Button(NSLocalizedString("从剪贴板读取", comment: "")) {
                    if let clip = NSPasteboard.general.string(forType: .string) {
                        batchPasteText = clip
                    }
                }
                Spacer()
                Button(NSLocalizedString("取消", comment: "")) {
                    isShowingBatchPastePopover = false
                }
                Button(NSLocalizedString("导入", comment: "")) {
                    let result = store.hotwordStore.pasteBatch(batchPasteText, weight: newHotwordWeight)
                    if result.addedCount > 0 {
                        batchPasteText = ""
                    }
                    isShowingBatchPastePopover = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(batchPasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
    }

    private func submitNewHotword() {
        let result = store.hotwordStore.addHotwordInput(newHotwordText, weight: newHotwordWeight)
        if result.addedCount > 0 {
            newHotwordText = ""
        }
    }

    private func pasteFromClipboardOrOpenSheet() {
        if let clip = NSPasteboard.general.string(forType: .string),
           !clip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            batchPasteText = clip
        }
        isShowingBatchPastePopover = true
    }

    private func weightBinding(for word: String, currentWeight: Double) -> Binding<Double> {
        Binding(
            get: { currentWeight },
            set: { newValue in
                store.hotwordStore.updateWeight(forWord: word, weight: newValue)
            }
        )
    }

    // MARK: - 引擎决策行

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

                    Text(decision.reason.localizedDescription)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if let effectNote = decision.localizedHotwordsEffectNote() {
                    HStack(alignment: .top, spacing: 4) {
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundColor(.orange)
                        Text(effectNote)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                    .padding(.top, 2)
                }
            } else {
                Text(NSLocalizedString("尚未开始录制；开始录制后将显示实际选用的引擎与回退原因。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    /// 默认模型输入框提示文案。
    static var defaultWhisperModelPrompt: String {
        String(
            format: NSLocalizedString("留空使用默认模型（%@）", comment: ""),
            WhisperEngine.defaultModelName
        )
    }

    /// 默认模型预设菜单项文案。
    static var defaultWhisperModelMenuTitle: String {
        String(
            format: NSLocalizedString("默认模型（%@）", comment: ""),
            WhisperEngine.defaultModelName
        )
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
