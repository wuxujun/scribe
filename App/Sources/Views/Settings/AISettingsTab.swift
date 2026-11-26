import SwiftUI

/// 设置页：AI 分页（默认关闭、隐私说明、Base URL、Model、Keychain API Key、文本清理模式、测试连接）。
public struct AISettingsTab: View {
    @Bindable public var store: SettingsStore

    public init(store: SettingsStore) {
        self.store = store
    }

    public var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundColor(.orange)
                    Text(NSLocalizedString("开启后文字会发送到你配置的服务，音频不会上传。", comment: ""))
                        .font(.caption)
                        .foregroundColor(.primary)
                    Spacer()
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.orange.opacity(0.1))
                )

                Toggle(NSLocalizedString("启用 AI 后处理", comment: ""), isOn: $store.aiEnabled)
            }

            Section(NSLocalizedString("OpenAI 兼容服务配置", comment: "")) {
                TextField(
                    "Base URL",
                    text: $store.aiBaseURL,
                    prompt: Text("https://api.openai.com/v1")
                )

                TextField(
                    NSLocalizedString("模型名称", comment: ""),
                    text: $store.aiModel,
                    prompt: Text("gpt-4o-mini")
                )

                SecureField(
                    "API Key",
                    text: $store.aiAPIKey,
                    prompt: Text(NSLocalizedString("仅保存在系统钥匙串中", comment: ""))
                )

                Text(NSLocalizedString("API Key 仅存储于 macOS 系统钥匙串（Keychain），不写入本地数据库，也不会输出到日志。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack(spacing: 10) {
                    Button(action: {
                        Task { await store.testAIConnection() }
                    }) {
                        Text(NSLocalizedString("测试连接", comment: ""))
                    }
                    .disabled(store.aiConnectionTestState == .testing)

                    connectionStatusView
                    Spacer()
                }
            }

            Section(NSLocalizedString("文本清理（标点补全与口癖清理）", comment: "")) {
                Picker(NSLocalizedString("文本清理模式", comment: ""), selection: $store.aiCleaningMode) {
                    ForEach(AICleaningPreference.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                if store.aiCleaningMode == .llm && !store.aiEnabled {
                    Text(NSLocalizedString("选择「LLM」清理模式需要开启上方的「启用 AI 后处理」。", comment: ""))
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var connectionStatusView: some View {
        switch store.aiConnectionTestState {
        case .idle:
            EmptyView()
        case .testing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(NSLocalizedString("正在测试连接…", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        case let .success(message):
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Text(message)
                    .font(.caption)
                    .foregroundColor(.green)
                    .lineLimit(2)
            }
        case let .failure(message):
            HStack(spacing: 4) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.red)
                Text(message)
                    .font(.caption)
                    .foregroundColor(.red)
                    .lineLimit(2)
            }
        }
    }
}
