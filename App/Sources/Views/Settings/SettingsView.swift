import ScribeASR
import SwiftUI

/// Scribe 设置窗口主视图（SwiftUI `Settings` 场景内容）。
public struct SettingsView: View {
    @Bindable public var appModel: AppModel
    @Bindable public var settingsStore: SettingsStore

    public init(appModel: AppModel, settingsStore: SettingsStore) {
        self.appModel = appModel
        self.settingsStore = settingsStore
    }

    public var body: some View {
        TabView {
            GeneralSettingsTab(
                store: settingsStore,
                updaterController: appModel.updaterController,
                onRelaunch: {
                    Task {
                        await appModel.restartApp()
                    }
                }
            )
            .tabItem {
                Label(NSLocalizedString("通用", comment: ""), systemImage: "gearshape")
            }

            TranscriptionSettingsTab(
                store: settingsStore,
                isRecordingActive: appModel.hasActiveSession,
                lastASRDecision: appModel.lastASRDecision
            )
            .tabItem {
                Label(NSLocalizedString("转写", comment: ""), systemImage: "waveform")
            }

            AudioSettingsTab(
                store: settingsStore,
                isRecordingActive: appModel.hasActiveSession,
                isMicSourceFallbackActive: appModel.isMicSourceFallbackActive
            )
            .tabItem {
                Label(NSLocalizedString("音频", comment: ""), systemImage: "mic")
            }

            SubtitleSettingsTab(store: settingsStore)
                .tabItem {
                    Label(NSLocalizedString("字幕", comment: ""), systemImage: "captions.bubble")
                }

            AISettingsTab(store: settingsStore)
                .tabItem {
                    Label("AI", systemImage: "sparkles")
                }

            StorageSettingsTab(
                store: settingsStore,
                isRecordingActive: appModel.hasActiveSession
            )
                .tabItem {
                    Label(NSLocalizedString("存储", comment: ""), systemImage: "externaldrive")
                }

            ShortcutsSettingsTab(appModel: appModel, store: settingsStore)
                .tabItem {
                    Label(NSLocalizedString("快捷键", comment: ""), systemImage: "command")
                }
        }
        .frame(width: 540, height: 440)
    }
}

/// 录制中修改配置时的统一提示横幅（生效时机：下次开始录制时生效）。
struct NextRecordingNoticeBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundColor(.blue)
            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.blue.opacity(0.08))
        )
    }
}
