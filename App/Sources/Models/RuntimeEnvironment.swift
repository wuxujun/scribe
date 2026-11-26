import Foundation

/// 运行环境判断(KI-8)。
///
/// App 单元测试以 Scribe.app 为宿主进程运行:App 入口与各个 `default…()` 工厂都会执行。
/// 测试环境下必须避免触碰真实用户数据与系统资源:真实数据库、全局快捷键、Keychain、UserDefaults。
public enum RuntimeEnvironment {
    /// 当前进程是否由 XCTest 驱动(App 作为测试宿主)。
    public static let isRunningUnitTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }()

    /// 测试环境专用的 UserDefaults(每次进程启动时清空),避免写入真实偏好设置。
    public static let testUserDefaults: UserDefaults = {
        let suite = "com.scribe.app.unit-tests"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }()

    /// App 内界面状态(字幕窗位置、透明度等)使用的 UserDefaults:测试中为隔离的 suite。
    public static var appUserDefaults: UserDefaults {
        isRunningUnitTests ? testUserDefaults : .standard
    }
}
