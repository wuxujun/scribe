import AppKit
import Foundation
import Observation
import os
import ScribeCapture
import ScribeCore

/// 权限引导窗口视图模型（MVVM）。
///
/// 职责：
/// - 管理屏幕录制与麦克风两项权限的状态获取、申请弹窗与跳转系统偏好设置；
/// - 提供 1 秒周期的自动刷新机制（窗口可见且 App 处于前台时轮询，并在授权后自动更新 UI）；
/// - 监听应用激活（didBecomeActive）与窗口聚焦通知，即时重取最新授权状态；
/// - 提供在需要时重新启动 Scribe 应用程序的功能。
@Observable
@MainActor
public final class PermissionsGuideViewModel {
    public let checker: any CapturePermissionChecking

    /// 屏幕录制权限状态。
    public private(set) var screenRecordingState: PermissionState = .notDetermined

    /// 麦克风权限状态。
    public private(set) var microphoneState: PermissionState = .notDetermined

    /// 是否正在请求麦克风权限中。
    public private(set) var isRequestingMicrophone: Bool = false

    /// 关闭窗口回调。
    public var onClose: (() -> Void)?

    /// 自定义重启回调（若为空则使用默认系统重新打开流程）。
    public var onRestartApp: (() -> Void)?

    private var refreshTimerTask: Task<Void, Never>?
    private var notificationObservers: [NSObjectProtocol] = []
    private let logger = Logger(subsystem: "com.scribe.app", category: "PermissionsGuideViewModel")

    public init(
        checker: any CapturePermissionChecking = SystemCapturePermissionChecker(),
        onClose: (() -> Void)? = nil,
        onRestartApp: (() -> Void)? = nil
    ) {
        self.checker = checker
        self.onClose = onClose
        self.onRestartApp = onRestartApp
        refresh()
    }

    // MARK: - 计算属性

    /// 屏幕录制是否已获授权。
    public var isScreenRecordingGranted: Bool {
        screenRecordingState == .granted
    }

    /// 麦克风是否已获授权。
    public var isMicrophoneGranted: Bool {
        microphoneState == .granted
    }

    /// 两项必要权限是否全部已获授权。
    public var isAllGranted: Bool {
        isScreenRecordingGranted && isMicrophoneGranted
    }

    // MARK: - 权限操作

    /// 刷新两项权限状态快照。
    public func refresh() {
        let oldScreen = screenRecordingState
        let oldMic = microphoneState

        screenRecordingState = checker.screenRecordingState()
        microphoneState = checker.microphoneState()

        if oldScreen != screenRecordingState || oldMic != microphoneState {
            logger.info("Permissions updated: screen=\(oldScreen.rawValue)->\(self.screenRecordingState.rawValue), mic=\(oldMic.rawValue)->\(self.microphoneState.rawValue)")
        }
    }

    /// 请求屏幕录制权限（会触发一次系统弹窗；若已弹过则由系统忽略，用户可配合打开系统设置）。
    public func requestScreenCapture() {
        checker.requestScreenCaptureAccess()
        refresh()
    }

    /// 请求麦克风权限（异步弹窗）。
    public func requestMicrophone() {
        guard !isRequestingMicrophone else { return }
        isRequestingMicrophone = true

        Task { [weak self] in
            guard let self else { return }
            _ = await self.checker.requestMicrophoneAccess()
            self.isRequestingMicrophone = false
            self.refresh()
        }
    }

    /// 打开系统偏好设置中对应的隐私设置面板。
    public func openSystemSettings(for kind: PermissionKind) {
        checker.openSystemSettings(for: kind)
    }

    /// 重新启动 Scribe 应用程序。
    public func restartApp() {
        if let onRestartApp {
            onRestartApp()
            return
        }

        Self.defaultRestartApp()
    }

    /// 默认重新启动 App 逻辑。
    public static func defaultRestartApp() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else {
            // 在非 .app 运行环境（如单元测试）安全跳过
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    // MARK: - 自动刷新机制

    /// 开启自动定时刷新（每秒一次）与前台聚焦监听。
    public func startAutoRefresh() {
        stopAutoRefresh()
        refresh()

        // 1. 每秒定时刷新
        refreshTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 秒
                guard let self else { break }
                // 仅在应用激活/前台时刷新，减少后台不必要开销
                if NSApplication.shared.isActive {
                    self.refresh()
                }
            }
        }

        // 2. 监听 App 重新回到前台事件
        let activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        notificationObservers.append(activeObserver)

        // 3. 监听窗口获得焦点事件
        let keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        notificationObservers.append(keyObserver)
    }

    /// 停止自动定时刷新与通知监听。
    public func stopAutoRefresh() {
        refreshTimerTask?.cancel()
        refreshTimerTask = nil
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
    }
}
