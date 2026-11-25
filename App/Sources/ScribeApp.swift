import SwiftUI

/// Scribe 菜单栏应用入口。
@main
struct ScribeApp: App {
    @State private var appModel = AppModel(autoCheckPermissionsOnInit: true)

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: appModel)
        } label: {
            StatusIconView(state: appModel.sessionState)
        }
        .menuBarExtraStyle(.window)
    }
}
