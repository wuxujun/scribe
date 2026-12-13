import AppKit
import SwiftUI

/// Scribe 菜单栏应用入口。
@main
struct ScribeApp: App {
    // KI-8 / S-3:作为单元测试宿主或命令行自检运行时,不自动弹权限引导、不注册全局快捷键
    @State private var appModel: AppModel

    init() {
        AppLanguageBootstrap.syncAppleLanguages(in: RuntimeEnvironment.appUserDefaults)
        _appModel = State(initialValue: AppModel(
            autoCheckPermissionsOnInit: !RuntimeEnvironment.isIsolated,
            autoRegisterGlobalShortcuts: !RuntimeEnvironment.isIsolated
        ))
        if RuntimeEnvironment.isSelfCheck {
            Task { @MainActor in
                let code = await AppSelfCheckLauncher.runFromCommandLine(
                    arguments: ProcessInfo.processInfo.arguments,
                    appModel: nil
                )
                Darwin.exit(code)
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: appModel)
        } label: {
            StatusIconView(state: appModel.sessionState)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(appModel: appModel, settingsStore: appModel.settingsStore)
        }

        Window(NSLocalizedString("历史记录", comment: ""), id: HistoryWindowID.main) {
            HistoryWindowView(viewModel: appModel.historyViewModel)
        }
        .defaultSize(width: 1020, height: 680)
    }
}
