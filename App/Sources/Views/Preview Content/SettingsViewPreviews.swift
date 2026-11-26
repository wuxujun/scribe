#if DEBUG
import ScribeASR
import SwiftUI

#Preview("设置页 - 空闲") {
    let store = SettingsStore(
        repository: nil,
        keychain: InMemoryKeychainStore(),
        autoLoad: false,
        observeDeviceNotifications: false
    )
    let model = AppModel(previewState: .idle)
    SettingsView(appModel: model, settingsStore: store)
}

#Preview("设置页 - 录制中") {
    let store = SettingsStore(
        repository: nil,
        keychain: InMemoryKeychainStore(),
        autoLoad: false,
        observeDeviceNotifications: false
    )
    let model = AppModel(previewState: .recording)
    SettingsView(appModel: model, settingsStore: store)
}
#endif
