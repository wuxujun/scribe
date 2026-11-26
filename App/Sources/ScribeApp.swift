import SwiftUI

/// Scribe 菜单栏应用入口。
@main
struct ScribeApp: App {
    @State private var appModel = AppModel(
        autoCheckPermissionsOnInit: true,
        autoRegisterGlobalShortcuts: true
    )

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
