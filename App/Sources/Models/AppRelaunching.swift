import AppKit
import Foundation
import os
import Security

// MARK: - 重新启动

/// 重新启动 Scribe 进程的抽象（F-3）。
///
/// 屏幕录制授权在系统设置中开启后，运行中的进程通常仍被 TCC 判定为未授权，需要重启进程。
/// 测试中注入替身，避免真正启动新实例或退出测试进程。
@MainActor
public protocol AppRelaunching: AnyObject {
    /// 启动当前 App 的新实例，成功后退出当前进程。
    func relaunch()
}

/// 录制会话控制抽象，供重新启动前正常停止会话（保证 D-2 落盘）。`AppModel` 遵从该协议。
@MainActor
public protocol RecordingSessionControlling: AnyObject {
    /// 当前是否有需要先停止的会话（录制中、暂停、准备中或收尾中）。
    var hasActiveSession: Bool { get }

    /// 走正常停止路径结束会话，并等待落盘任务完成后返回。
    func stopSessionForRestart() async
}

/// 生产环境的重新启动实现：`NSWorkspace.openApplication(at:configuration:)` 配合
/// `createsNewApplicationInstance = true` 启动自身新实例，成功回调后 `terminate`。
@MainActor
public final class SystemAppRelauncher: AppRelaunching {
    private let logger = Logger(subsystem: "com.scribe.app", category: "AppRelauncher")

    public init() {}

    public func relaunch() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else {
            // 非 .app 运行环境（如单元测试宿主之外）安全跳过
            logger.warning("Relaunch skipped: not running from an .app bundle")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { [logger] _, error in
            if let error {
                // 启动新实例失败时不退出当前进程，避免用户“点了重启 App 却消失了”
                logger.error("Relaunch failed: \(error.localizedDescription, privacy: .public)")
                return
            }
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

/// 重新启动前确认停止录制的默认实现（NSAlert）。返回 true 表示用户同意停止并重启。
@MainActor
public func confirmStopRecordingWithAlert() async -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = NSLocalizedString("正在录制，是否停止并重新启动 Scribe？", comment: "")
    alert.informativeText = NSLocalizedString("当前会话会先正常停止并保存，然后重新启动 Scribe。", comment: "")
    alert.addButton(withTitle: NSLocalizedString("停止并重新启动", comment: ""))
    alert.addButton(withTitle: NSLocalizedString("取消", comment: ""))
    NSApp.activate(ignoringOtherApps: true)
    return alert.runModal() == .alertFirstButtonReturn
}

// MARK: - 签名检测

/// 读取当前进程代码签名信息（KI-3 开发提示用）。
public enum CodeSigningInspector {
    /// 当前进程是否为 ad-hoc 签名。读取失败（含未签名）时返回 nil，调用方应忽略。
    public static func isCurrentProcessAdHocSigned() -> Bool? {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else { return nil }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode
        else { return nil }

        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let rawFlags = dict[kSecCodeInfoFlags as String] as? NSNumber
        else { return nil }

        let signatureFlags = SecCodeSignatureFlags(rawValue: rawFlags.uint32Value)
        return signatureFlags.contains(.adhoc)
    }
}
