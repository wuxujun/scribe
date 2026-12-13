import Foundation

/// 启动时与设置变更时同步 `AppleLanguages` 偏好，使下次启动 Scribe 生效所选语言。
public enum AppLanguageBootstrap {
    private static let appleLanguagesKey = "AppleLanguages"

    /// 从指定的 `UserDefaults` 读取已保存的 `general.appLanguage` 并同步 `AppleLanguages`。
    /// 应在 `ScribeApp.init()` 首行调用，保证界面与 `Bundle.main` 字符串解析前生效。
    @discardableResult
    public static func syncAppleLanguages(
        in userDefaults: UserDefaults = RuntimeEnvironment.appUserDefaults
    ) -> AppLanguage {
        let raw = userDefaults.string(forKey: SettingKey.appLanguage.rawValue)
        let language = raw.flatMap(AppLanguage.init(rawValue:)) ?? .system
        apply(language, to: userDefaults)
        return language
    }

    /// 将指定语言写入 `UserDefaults` 并同步 `AppleLanguages`（`system` 时移除覆盖，恢复跟随系统）。
    public static func apply(
        _ language: AppLanguage,
        to userDefaults: UserDefaults = RuntimeEnvironment.appUserDefaults
    ) {
        userDefaults.set(language.rawValue, forKey: SettingKey.appLanguage.rawValue)
        switch language {
        case .system:
            userDefaults.removeObject(forKey: appleLanguagesKey)
        case .zhHans:
            userDefaults.set(["zh-Hans"], forKey: appleLanguagesKey)
        case .en:
            userDefaults.set(["en"], forKey: appleLanguagesKey)
        }
    }
}
