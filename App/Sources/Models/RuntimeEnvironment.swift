import Foundation

/// 运行环境判断(KI-8 / S-3)。
///
/// App 单元测试以 Scribe.app 为宿主进程运行,自检模式(`--self-check` / `--self-check-recover`)以真实进程运行:
/// 入口与各个 `default…()` 工厂都会执行。
/// 测试或自检环境下必须避免触碰真实用户数据与系统资源:真实数据库、全局快捷键、Keychain、UserDefaults、真实音频目录。
public enum RuntimeEnvironment {
    /// 当前进程是否由 XCTest 驱动(App 作为测试宿主)。
    public static let isRunningUnitTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }()

    /// 当前进程是否以 `--self-check` 或 `--self-check-recover` 启动(S-3)。
    public static let isSelfCheck: Bool = isSelfCheck(arguments: ProcessInfo.processInfo.arguments)

    /// 当前进程是否需要与真实用户数据隔离(`isRunningUnitTests || isSelfCheck`)。
    public static var isIsolated: Bool {
        isRunningUnitTests || isSelfCheck
    }

    /// 自检模式解析出的隔离工作目录(`--work-dir`,默认 `/tmp/scribe-selfcheck-<pid>`)。
    public static let selfCheckWorkDirectoryURL: URL = resolveSelfCheckWorkDirectoryURL(
        arguments: ProcessInfo.processInfo.arguments,
        pid: ProcessInfo.processInfo.processIdentifier
    )

    /// 判断命令行参数是否启用了自检模式(供单元测试验证)。
    public static func isSelfCheck(arguments: [String]) -> Bool {
        arguments.contains("--self-check") || arguments.contains("--self-check-recover")
    }

    /// 从命令行参数解析 `--work-dir` 目录(未指定时返回 `/tmp/scribe-selfcheck-<pid>`)。
    public static func resolveSelfCheckWorkDirectoryURL(
        arguments: [String],
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> URL {
        var idx = 1
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--work-dir", idx + 1 < arguments.count {
                let path = arguments[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty {
                    let expanded = (path as NSString).expandingTildeInPath
                    return URL(fileURLWithPath: expanded, isDirectory: true)
                }
            } else if arg.hasPrefix("--work-dir=") {
                let path = String(arg.dropFirst("--work-dir=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty {
                    let expanded = (path as NSString).expandingTildeInPath
                    return URL(fileURLWithPath: expanded, isDirectory: true)
                }
            }
            idx += 1
        }
        return URL(fileURLWithPath: "/tmp/scribe-selfcheck-\(pid)", isDirectory: true)
    }

    /// 测试环境专用的 UserDefaults(每次进程启动时清空),避免写入真实偏好设置。
    public static let testUserDefaults: UserDefaults = {
        let suite = "com.scribe.app.unit-tests"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }()

    /// 自检环境专用的隔离 UserDefaults(每次启动时清空),避免写入真实偏好设置。
    public static let selfCheckUserDefaults: UserDefaults = {
        let suite = "com.scribe.app.selfcheck.\(ProcessInfo.processInfo.processIdentifier)"
        let defaults = UserDefaults(suiteName: suite) ?? testUserDefaults
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }()

    /// App 内界面状态(字幕窗位置、透明度等)使用的 UserDefaults:测试与自检中均为隔离的 suite。
    public static var appUserDefaults: UserDefaults {
        if isRunningUnitTests {
            return testUserDefaults
        }
        if isSelfCheck {
            return selfCheckUserDefaults
        }
        return .standard
    }
}
