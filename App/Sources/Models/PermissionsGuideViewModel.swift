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
/// - 用户请求过屏幕录制授权后回到前台仍未授权时，提示「需要重新启动 Scribe」（F-3）；
/// - 重新启动前若正在录制，先确认并走 `AppModel` 的正常停止路径（保证 D-2 落盘）；
/// - Debug 构建下检测到 ad-hoc 签名时给出开发提示（KI-3）。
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

    /// 用户是否点击过屏幕录制的「请求授权」或「打开系统设置」。
    public private(set) var hasRequestedScreenRecording: Bool = false

    /// 是否显示「在系统设置中开启后，需要重新启动 Scribe 才能生效」提示与重启按钮。
    ///
    /// 仅在「已请求过授权 + App 回到前台 + 屏幕录制仍未授权」时置为 true；检测到已授权后清除。
    public private(set) var showsRestartHint: Bool = false

    /// 是否正在执行重新启动流程（停止会话中）。
    public private(set) var isRestarting: Bool = false

    /// 当前进程是否为 ad-hoc 签名（读取失败为 nil）。
    public let isAdHocSigned: Bool?

    /// 关闭窗口回调。
    public var onClose: (() -> Void)?

    /// 录制会话控制（通常为 `AppModel`），弱引用避免循环持有。
    public weak var sessionController: (any RecordingSessionControlling)?

    private let relauncher: any AppRelaunching
    private let confirmStopRecording: @MainActor () async -> Bool

    private var refreshTimerTask: Task<Void, Never>?
    private var notificationObservers: [NSObjectProtocol] = []
    private let logger = Logger(subsystem: "com.scribe.app", category: "PermissionsGuideViewModel")

    /// - Parameters:
    ///   - checker: 权限检查器。
    ///   - relauncher: 重新启动实现，默认启动新实例后退出当前进程；测试注入替身。
    ///   - sessionController: 录制会话控制，重新启动前用于正常停止会话。
    ///   - confirmStopRecording: 录制中重新启动前的确认，返回 true 表示同意停止。
    ///   - adHocSigningInspector: 读取当前进程是否 ad-hoc 签名，失败返回 nil。
    ///   - onClose: 关闭窗口回调。
    public init(
        checker: any CapturePermissionChecking = SystemCapturePermissionChecker(),
        relauncher: (any AppRelaunching)? = nil,
        sessionController: (any RecordingSessionControlling)? = nil,
        confirmStopRecording: @escaping @MainActor () async -> Bool = { await confirmStopRecordingWithAlert() },
        adHocSigningInspector: () -> Bool? = { CodeSigningInspector.isCurrentProcessAdHocSigned() },
        onClose: (() -> Void)? = nil
    ) {
        self.checker = checker
        self.relauncher = relauncher ?? SystemAppRelauncher()
        self.sessionController = sessionController
        self.confirmStopRecording = confirmStopRecording
        self.isAdHocSigned = adHocSigningInspector()
        self.onClose = onClose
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

    /// 当前是否为 Debug 构建（`DEBUG` 编译条件）。
    public static let isDebugBuild: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()

    /// 是否显示 ad-hoc 签名开发提示：仅 Debug 构建且确认为 ad-hoc 签名时显示。
    public var showsAdHocSigningHint: Bool {
        Self.shouldShowAdHocSigningHint(isAdHocSigned: isAdHocSigned, isDebugBuild: Self.isDebugBuild)
    }

    /// ad-hoc 提示判定（纯函数，便于测试）。签名读取失败（nil）时不提示。
    public nonisolated static func shouldShowAdHocSigningHint(isAdHocSigned: Bool?, isDebugBuild: Bool) -> Bool {
        isDebugBuild && isAdHocSigned == true
    }

    // MARK: - 权限操作

    /// 刷新两项权限状态快照。屏幕录制已授权时清除重启提示。
    public func refresh() {
        let oldScreen = screenRecordingState
        let oldMic = microphoneState

        screenRecordingState = checker.screenRecordingState()
        microphoneState = checker.microphoneState()

        if isScreenRecordingGranted {
            showsRestartHint = false
        }

        if oldScreen != screenRecordingState || oldMic != microphoneState {
            logger.info("Permissions updated: screen=\(oldScreen.rawValue)->\(self.screenRecordingState.rawValue), mic=\(oldMic.rawValue)->\(self.microphoneState.rawValue)")
        }
    }

    /// App 重新回到前台：刷新状态；若请求过屏幕录制授权而仍未授权，显示重启提示。
    public func handleAppDidBecomeActive() {
        refresh()
        if hasRequestedScreenRecording && !isScreenRecordingGranted
            && screenRecordingState != .restricted {
            showsRestartHint = true
        }
    }

    /// 请求屏幕录制权限（会触发一次系统弹窗；若已弹过则由系统忽略，用户可配合打开系统设置）。
    public func requestScreenCapture() {
        hasRequestedScreenRecording = true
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
        if kind == .screenRecording {
            hasRequestedScreenRecording = true
        }
        checker.openSystemSettings(for: kind)
    }

    /// 重新启动 Scribe。
    ///
    /// 有活动会话时先确认；用户同意后走正常停止路径并等待落盘完成，再启动新实例并退出当前进程。
    /// 用户取消则什么都不做。
    public func restartApp() async {
        guard !isRestarting else { return }
        isRestarting = true
        defer { isRestarting = false }

        if let controller = sessionController, controller.hasActiveSession {
            guard await confirmStopRecording() else {
                logger.info("Restart cancelled by user while recording")
                return
            }
            await controller.stopSessionForRestart()
        }

        logger.info("Relaunching Scribe")
        relauncher.relaunch()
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

        // 2. 监听 App 重新回到前台事件（决定是否显示重启提示）
        let activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppDidBecomeActive()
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
