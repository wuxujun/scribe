import SwiftUI

/// 设置页：通用分页（应用更新、自动检查更新开关与手动检查更新入口）。
public struct GeneralSettingsTab: View {
    @Bindable public var store: SettingsStore
    public var updaterController: UpdaterController
    public var onRelaunch: (() -> Void)?

    public init(
        store: SettingsStore,
        updaterController: UpdaterController,
        onRelaunch: (() -> Void)? = nil
    ) {
        self.store = store
        self.updaterController = updaterController
        self.onRelaunch = onRelaunch
    }

    public var body: some View {
        Form {
            Section(NSLocalizedString("语言", comment: "")) {
                Picker(NSLocalizedString("应用语言", comment: ""), selection: $store.appLanguage) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }

                HStack(spacing: 10) {
                    Text(NSLocalizedString("重启 Scribe 后生效", comment: ""))
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Spacer()

                    Button(NSLocalizedString("立即重启", comment: "")) {
                        if let onRelaunch {
                            onRelaunch()
                        } else {
                            SystemAppRelauncher().relaunch()
                        }
                    }
                }
            }

            Section(NSLocalizedString("软件更新", comment: "")) {
                Toggle(
                    NSLocalizedString("自动检查更新", comment: ""),
                    isOn: $store.automaticallyChecksForUpdates
                )

                HStack(spacing: 10) {
                    Button(NSLocalizedString("检查更新…", comment: "")) {
                        updaterController.checkForUpdates()
                    }
                    .disabled(!updaterController.canCheckForUpdates)

                    if let reason = updaterController.unconfiguredStatusReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer()
                }

                Text(versionSummaryText)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var versionSummaryText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let shortVersion = (info["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let buildVersion = (info["CFBundleVersion"] as? String) ?? "1"
        return String(
            format: NSLocalizedString("当前版本：%@ (%@)", comment: ""),
            shortVersion,
            buildVersion
        )
    }
}
