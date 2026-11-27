import Foundation
import Observation
import os
import ScribeASR
import ScribeCapture
import ScribeCore
import ScribeSession
import ScribeStorage

/// 会话管理器工厂闭包类型，便于测试注入 Mock 驱动的 SessionManager。
public typealias SessionManagerFactory = @Sendable () async throws -> SessionManager

/// 基于设置快照的会话管理器工厂闭包类型（同时返回 ASRFactory 最近一次决策）。
public typealias ConfiguredSessionManagerFactory = @Sendable (SessionConfigurationSnapshot) async throws -> (manager: SessionManager, decision: ASRFactoryDecision?)

/// Scribe 菜单栏应用的核心视图模型（MVVM）。
///
/// 职责：
/// - 持有当前活动的 `SessionManager`；
/// - 每次点击「开始录制」时新建 `SessionManager` 实例，并在主 Actor 订阅其全部异步流；
/// - 会话结束（done）后安全释放实例，状态回到可重新开始；
/// - 维护录制秒数、两路电平、最近合并片段、权限警告与单路容灾提示；
/// - 驱动悬浮字幕窗更新（按 id 原位更新草稿，内存保留最近 N 条）；
/// - 会话落盘（SessionRecorder 批量写入，非主线程执行）；
/// - 遵守线程约束：标注 `@Observable` 与 `@MainActor`，所有 UI 状态均在主 Actor 变更。
@Observable
@MainActor
public final class AppModel {
    /// 当前会话状态。
    public private(set) var sessionState: SessionState = .idle

    /// 最近接收到的两路音频 RMS 电平。
    public private(set) var levels: AudioLevels = AudioLevels(remote: 0, mic: 0, hostTime: 0)

    /// 最近几条合并片段预览列表（按 id 原位更新草稿，final 确定后锁定）。
    public private(set) var recentSegments: [Segment] = []

    /// 当前有效录制时长（秒）。
    public private(set) var recordingDuration: TimeInterval = 0

    /// 当前出现的权限被拒类型（nil 表示权限正常）。
    public private(set) var permissionAlertKind: PermissionKind?

    /// 麦克风单路转写失败提示（若出错，另一路继续）。
    public private(set) var meTrackErrorMessage: String?

    /// 系统声音单路转写失败提示（若出错，另一路继续）。
    public private(set) var remoteTrackErrorMessage: String?

    /// 通用错误描述。
    public private(set) var errorMessage: String?
    /// 本次会话落盘失败时的提示（转写不受影响）；新会话开始时清空。
    public private(set) var persistenceWarning: String?
    /// 按应用过滤时等待目标应用启动的非错误提示（nil 表示无等待提示）。
    public private(set) var waitingForTargetAppsNotice: String?

    /// 当前活动会话的管理器实例。
    public private(set) var currentSessionManager: SessionManager?

    /// 当前正在落盘记录的会话记录。
    public private(set) var currentSessionRecord: SessionRecord?

    /// ASRFactory 最近一次构建转写器产生的决策与回退原因。
    public private(set) var lastASRDecision: ASRFactoryDecision?

    /// 全局设置存储（所有设置的唯一入口）。
    public let settingsStore: SettingsStore

    /// 权限检查器（支持注入 Mock）。
    public let permissionChecker: any CapturePermissionChecking

    /// 权限引导窗口管理器（支持注入 Mock）。
    public let windowManager: any PermissionsWindowManaging

    /// 悬浮字幕视图模型。
    public let subtitleViewModel: SubtitleViewModel

    /// 悬浮字幕窗口管理器。
    public let subtitleWindowManager: any SubtitleWindowManaging

    /// 会话落盘记录器（注入 SessionRecorder 或 Mock）。
    public var sessionRecorder: (any SessionRecording)?

    /// 历史记录与会话详情视图模型。
    public private(set) var historyViewModel: HistoryViewModel

    /// 全局快捷键管理器（支持注入 Mock 后端进行单元测试）。
    public let shortcutManager: GlobalShortcutManager

    /// Sparkle 应用更新控制器（支持注入配置或 Mock 后端进行单元测试）。
    public let updaterController: UpdaterController

    private let configuredSessionManagerFactory: ConfiguredSessionManagerFactory
    private let isGlobalShortcutsEnabled: Bool
    private var isUpdatingShortcutLocally: Bool = false
    private var streamTasks: [Task<Void, Never>] = []
    private var durationTimerTask: Task<Void, Never>?
    private var isSessionRecordingEnded: Bool = false
    private var persistenceTail: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.scribe.app", category: "AppModel")
    /// 当前会话的合并片段消费任务;会话结束时等待它消费完再 end 落盘(KI-6)。
    private var mergedSegmentsTask: Task<Void, Never>?
    /// 上一会话「等待合并流消费完再排入 end」的任务;新会话开始前先等它(KI-6)。
    private var pendingEndScheduling: Task<Void, Never>?

    /// 最多保留的最近片段展示条数。
    public let maxRecentSegmentsCount: Int = 8

    /// 使用指定的依赖初始化模型。
    /// - Parameters:
    ///   - sessionManagerFactory: 简化会话管理器工厂（兼容旧测试；若为 nil 则按 `configuredSessionManagerFactory` 与 `settingsStore` 构建）。
    ///   - configuredSessionManagerFactory: 接收 `SessionConfigurationSnapshot` 的会话管理器工厂，默认使用 `AppModel.makeSessionManager(using:)`。
    ///   - settingsStore: 全局设置存储，默认接入共享数据库与系统 Keychain。
    ///   - permissionChecker: 权限检查器，默认使用系统底层检查器。
    ///   - windowManager: 权限窗口管理器，默认使用独立窗口控制器。
    ///   - subtitleViewModel: 字幕视图模型，默认使用系统单例/全新实例。
    ///   - subtitleWindowManager: 字幕窗口管理器。
    ///   - sessionRecorder: 会话落盘记录器，默认从生产数据库初始化。
    ///   - hotKeyBackend: 全局热键底层实现，默认使用 `CarbonHotKeyBackend`。
    ///   - autoCheckPermissionsOnInit: 是否在初始化后异步自动检查权限并弹出引导（App 入口使用）。
    ///   - autoRegisterGlobalShortcuts: 是否自动向底层注册全局快捷键（App 入口与快捷键测试传入 `true`）。
    public init(
        sessionManagerFactory: SessionManagerFactory? = nil,
        configuredSessionManagerFactory: ConfiguredSessionManagerFactory? = nil,
        settingsStore: SettingsStore? = nil,
        permissionChecker: any CapturePermissionChecking = SystemCapturePermissionChecker(),
        windowManager: (any PermissionsWindowManaging)? = nil,
        subtitleViewModel: SubtitleViewModel? = nil,
        subtitleWindowManager: (any SubtitleWindowManaging)? = nil,
        sessionRecorder: (any SessionRecording)? = AppModel.defaultSessionRecorder(),
        hotKeyBackend: (any HotKeyRegistering)? = nil,
        updaterController: UpdaterController? = nil,
        autoCheckPermissionsOnInit: Bool = false,
        autoRegisterGlobalShortcuts: Bool = false
    ) {
        if let configuredSessionManagerFactory {
            self.configuredSessionManagerFactory = configuredSessionManagerFactory
        } else if let sessionManagerFactory {
            self.configuredSessionManagerFactory = { _ in
                (try await sessionManagerFactory(), nil)
            }
        } else {
            self.configuredSessionManagerFactory = { snapshot in
                try await AppModel.makeSessionManager(using: snapshot)
            }
        }

        self.settingsStore = settingsStore ?? AppModel.defaultSettingsStore()
        self.permissionChecker = permissionChecker
        self.windowManager = windowManager ?? PermissionsWindowController.shared
        self.subtitleViewModel = subtitleViewModel ?? SubtitleWindowController.shared.viewModel
        self.subtitleWindowManager = subtitleWindowManager ?? SubtitleWindowController.shared
        self.sessionRecorder = sessionRecorder
        self.historyViewModel = AppModel.defaultHistoryViewModel(settingsStore: self.settingsStore)
        // KI-8:测试宿主进程中不注册真实的全局快捷键
        let defaultBackend: any HotKeyRegistering = RuntimeEnvironment.isRunningUnitTests
            ? MockHotKeyBackend()
            : CarbonHotKeyBackend()
        self.shortcutManager = GlobalShortcutManager(backend: hotKeyBackend ?? defaultBackend)
        self.isGlobalShortcutsEnabled = autoRegisterGlobalShortcuts
        self.updaterController = updaterController ?? UpdaterController(
            initialAutomaticallyChecksForUpdates: self.settingsStore.automaticallyChecksForUpdates
        )

        // 字幕样式设置与悬浮字幕窗双向同步（立即生效）
        let subVM = self.subtitleViewModel
        let store = self.settingsStore
        subVM.applyStyle(store.subtitleStyleSnapshot)
        store.onSubtitleStyleChanged = { [weak subVM] style in
            subVM?.applyStyle(style)
        }
        subVM.onUserOpacityChanged = { [weak store] newOpacity in
            guard let store, abs(store.subtitleOpacity - newOpacity) > 0.0001 else { return }
            store.subtitleOpacity = newOpacity
        }

        // 全局快捷键回调：统一派发到 AppModel 公共动作方法，与菜单栏按钮走同一路径
        self.shortcutManager.onActionTriggered = { [weak self] action in
            Task { @MainActor [weak self] in
                await self?.performShortcutAction(action)
            }
        }
        store.onShortcutsChanged = { [weak self] bindings in
            guard let self, self.isGlobalShortcutsEnabled, !self.isUpdatingShortcutLocally else { return }
            self.shortcutManager.applyBindings(bindings)
        }
        if autoRegisterGlobalShortcuts {
            self.shortcutManager.applyBindings(store.shortcutBindings)
        }

        // 自动检查更新开关与 UpdaterController 同步
        let updater = self.updaterController
        updater.setAutomaticallyChecksForUpdates(store.automaticallyChecksForUpdates)
        store.onAutomaticallyChecksForUpdatesChanged = { [weak updater] enabled in
            updater?.setAutomaticallyChecksForUpdates(enabled)
        }

        // 使用默认引导窗口时，把自身注入为其会话控制（重新启动前正常停止会话，F-3）
        if windowManager == nil {
            PermissionsWindowController.shared.viewModel.sessionController = self
        }

        if autoCheckPermissionsOnInit {
            Task { @MainActor [weak self] in
                self?.checkInitialPermissions()
                await self?.performStartupCrashRecoveryCheck()
            }
        }
    }

    // MARK: - 状态计算属性

    /// 当前正在录制/准备/暂停/收尾中的活跃会话 ID（空闲且落盘收尾完成时为 nil）。
    public var activeSessionId: UUID? {
        (hasActiveSession || !isSessionRecordingEnded) ? currentSessionRecord?.id : nil
    }

    /// 是否处于录制中。
    public var isRecording: Bool {
        sessionState == .recording
    }

    /// 是否处于暂停状态。
    public var isPaused: Bool {
        sessionState == .paused
    }

    /// 是否可开始新录制。
    public var canStart: Bool {
        sessionState == .idle
    }

    /// 状态栏图标名称。
    public var statusIconName: String {
        switch sessionState {
        case .idle:
            return "waveform"
        case .preparing:
            return "waveform.circle"
        case .recording:
            return "record.circle.fill"
        case .paused:
            return "pause.circle.fill"
        case .finishing:
            return "arrow.triangle.2.circlepath.circle"
        case .done:
            return "checkmark.circle"
        }
    }

    /// 格式化后的录制时长文本（MM:SS 或 HH:MM:SS）。
    public var formattedDuration: String {
        let totalSeconds = Int(recordingDuration)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%02d:%02d", minutes, seconds)
        }
    }

    // MARK: - 用户操作

    /// 开始录制。
    public func start() async {
        guard canStart else {
            logger.warning("Attempted to start while in state \(String(describing: self.sessionState))")
            return
        }

        // KI-6:上一会话的 end 必须先排入落盘队列,新会话的 begin 才能排在它后面
        if let pending = pendingEndScheduling {
            await pending.value
            pendingEndScheduling = nil
        }

        // 清理上一次的错误与片段
        permissionAlertKind = nil
        meTrackErrorMessage = nil
        remoteTrackErrorMessage = nil
        errorMessage = nil
        waitingForTargetAppsNotice = nil
        recentSegments.removeAll()
        subtitleViewModel.clear()
        recordingDuration = 0
        levels = AudioLevels(remote: 0, mic: 0, hostTime: 0)

        // 预检必要系统权限（屏幕录制与麦克风）
        let status = permissionChecker.currentStatus()
        guard status.isFullyGranted else {
            logger.warning("Cannot start recording: permissions not granted")
            let missingKind: PermissionKind = (status.screenRecording != .granted) ? .screenRecording : .microphone
            self.permissionAlertKind = missingKind
            showPermissionsGuide()
            return
        }

        // 等待设置初始化加载完成后，读取最新配置快照
        await settingsStore.waitForInitialLoad()
        let configSnapshot = settingsStore.makeSessionConfiguration()

        // 新建会话管理器并订阅其流
        let manager: SessionManager
        let decision: ASRFactoryDecision?
        do {
            let result = try await configuredSessionManagerFactory(configSnapshot)
            manager = result.manager
            decision = result.decision
        } catch let scribeError as ScribeError {
            logger.error("Failed to create session manager: \(scribeError.localizedDescription)")
            handleScribeError(scribeError)
            await cleanupManager()
            return
        } catch {
            logger.error("Failed to create session manager with unknown error: \(error.localizedDescription)")
            self.errorMessage = error.localizedDescription
            await cleanupManager()
            return
        }
        if let decision {
            self.lastASRDecision = decision
        }
        self.currentSessionManager = manager

        await subscribeToManager(manager)

        // 初始化并启动数据库落盘（异步后台执行，不阻塞主线程）
        let session = SessionRecord(
            id: UUID(),
            title: "会话 \(DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium))",
            startedAt: Date(),
            endedAt: nil,
            engine: decision?.selectedEngine ?? ASRFactory.defaultEngine(),
            audioPath: nil,
            summary: nil
        )
        self.currentSessionRecord = session
        self.isSessionRecordingEnded = false
        syncHistoryActiveSessionId()

        self.persistenceWarning = nil
        if let recorder = self.sessionRecorder {
            let sessionID = session.id
            enqueuePersistence { [weak self] in
                do {
                    try await recorder.begin(session: session)
                } catch {
                    // 数据库启动失败不阻塞转写，但必须可见（KI-6）
                    let description = error.localizedDescription
                    await MainActor.run {
                        guard let self, self.currentSessionRecord?.id == sessionID else { return }
                        self.logger.error("SessionRecorder.begin failed: \(description, privacy: .public)")
                        self.persistenceWarning = NSLocalizedString("本次录制未能保存到历史", comment: "")
                    }
                }
            }
        }

        do {
            try await manager.start(filter: configSnapshot.captureFilter)
        } catch let scribeError as ScribeError {
            logger.error("Failed to start session: \(scribeError.localizedDescription)")
            handleScribeError(scribeError)
            await cleanupManager()
        } catch {
            let nsErr = error as NSError
            if nsErr.domain.contains("ScribeError") && nsErr.code == 0 {
                handleScribeError(.permissionDenied(.screenRecording))
            } else {
                logger.error("Failed to start session with unknown error: \(error.localizedDescription)")
                self.errorMessage = error.localizedDescription
            }
            await cleanupManager()
        }
    }

    /// 暂停录制。
    public func pause() async {
        guard sessionState == .recording else { return }
        do {
            try await currentSessionManager?.pause()
        } catch {
            logger.error("Failed to pause: \(error.localizedDescription)")
            self.errorMessage = error.localizedDescription
        }
    }

    /// 继续录制。
    public func resume() async {
        guard sessionState == .paused else { return }
        do {
            try await currentSessionManager?.resume()
        } catch let scribeError as ScribeError {
            logger.error("Failed to resume: \(scribeError.localizedDescription)")
            handleScribeError(scribeError)
        } catch {
            logger.error("Failed to resume: \(error.localizedDescription)")
            self.errorMessage = error.localizedDescription
        }
    }

    /// 停止录制并完成转写。
    public func stop() async {
        guard sessionState == .recording || sessionState == .paused else { return }
        // KI-6:不能在这里先 end。停止时 SessionManager 会冲刷尾部 final 片段(C-1 / C-2),
        // 这些片段要在 end 之前交给 recorder;end 改由 .done 时在合并流消费完之后执行。
        guard let manager = currentSessionManager else {
            // 没有 SessionManager(预览状态或启动未完成):不会收到 .done,直接收尾落盘
            endSessionRecording()
            return
        }
        do {
            try await manager.stop()
        } catch {
            logger.error("Failed to stop session: \(error.localizedDescription)")
            self.errorMessage = error.localizedDescription
            // 停止失败时同样不会进入 .done:直接收尾,避免会话永远不结束
            endSessionRecording()
        }
    }

    /// 切换录制状态（空闲时开始录制，录制中或暂停时停止录制）。
    public func toggleRecording() async {
        if canStart {
            await start()
        } else if isRecording || isPaused {
            await stop()
        }
    }

    /// 切换暂停 / 继续录制（仅在录制中或暂停时生效）。
    public func togglePauseResume() async {
        if isRecording {
            await pause()
        } else if isPaused {
            await resume()
        }
    }

    /// 切换悬浮字幕窗显示 / 隐藏（菜单栏按钮与全局快捷键共用路径）。
    public func toggleSubtitleVisibility() {
        subtitleViewModel.toggleVisibility()
    }

    /// 切换悬浮字幕窗鼠标点击穿透（菜单栏按钮与全局快捷键共用路径）。
    public func toggleSubtitleClickThrough() {
        subtitleViewModel.toggleClickThrough()
    }

    /// 执行全局快捷键对应的应用动作（与菜单栏按钮走同一条 AppModel 路径）。
    public func performShortcutAction(_ action: ShortcutAction) async {
        switch action {
        case .toggleRecording:
            await toggleRecording()
        case .togglePauseResume:
            await togglePauseResume()
        case .toggleSubtitleVisibility:
            toggleSubtitleVisibility()
        case .toggleSubtitleClickThrough:
            toggleSubtitleClickThrough()
        }
    }

    /// 更新单个动作的全局快捷键：校验冲突并向底层注册，成功后持久化到 `SettingsStore`。
    /// - Returns: 注册成功返回 `nil`；失败返回错误且保留原有绑定。
    @discardableResult
    public func updateShortcut(_ combination: KeyCombination, for action: ShortcutAction) -> ShortcutRegistrationError? {
        if let error = shortcutManager.tryRegister(
            combination,
            for: action,
            against: settingsStore.shortcutBindings
        ) {
            return error
        }

        isUpdatingShortcutLocally = true
        defer { isUpdatingShortcutLocally = false }
        settingsStore.setShortcut(combination, for: action)
        return nil
    }

    /// 清除单个动作的全局快捷键并持久化。
    public func clearShortcut(for action: ShortcutAction) {
        shortcutManager.clear(action: action)
        isUpdatingShortcutLocally = true
        defer { isUpdatingShortcutLocally = false }
        settingsStore.setShortcut(nil, for: action)
    }

    /// 将全部全局快捷键恢复为默认值、重新注册并持久化。
    public func resetShortcutsToDefault() {
        isUpdatingShortcutLocally = true
        settingsStore.resetShortcutsToDefault()
        isUpdatingShortcutLocally = false
        shortcutManager.applyBindings(settingsStore.shortcutBindings)
    }

    /// 打开系统偏好设置中对应的隐私设置面板。
    public func openSystemSettings() {
        let kind = permissionAlertKind ?? .screenRecording
        permissionChecker.openSystemSettings(for: kind)
    }

    /// 手动触发检查更新（转发至 `UpdaterController`）。
    public func checkForUpdates() {
        updaterController.checkForUpdates()
    }

    /// 显示权限引导窗口（将其激活并置于前台）。
    public func showPermissionsGuide() {
        windowManager.showPermissionsWindow()
    }

    /// 检查初始权限状态，若任一必要权限未授权则记录缺失类型并自动弹出引导窗口。
    public func checkInitialPermissions() {
        let status = permissionChecker.currentStatus()
        if !status.isFullyGranted {
            self.permissionAlertKind = (status.screenRecording != .granted) ? .screenRecording : .microphone
            showPermissionsGuide()
        }
    }

    /// 启动崩溃恢复检测（权限检查之后调用）：清理空会话并查询未正常结束的会话，排除当前活跃录制会话。
    public func performStartupCrashRecoveryCheck() async {
        syncHistoryActiveSessionId()
        await historyViewModel.checkUnfinishedSessions(excluding: activeSessionId)
    }

    private func syncHistoryActiveSessionId() {
        historyViewModel.activeSessionId = activeSessionId
    }

    // MARK: - 内部流订阅与调度

    private func subscribeToManager(_ manager: SessionManager) async {
        cancelExistingTasks()

        // 1. 状态变化监听
        let statesStream = await manager.states
        let stateTask = Task { [weak self] in
            for await newState in statesStream {
                guard let self else { break }
                self.handleStateChange(newState)
            }
        }
        streamTasks.append(stateTask)

        // 2. 音频电平监听
        let levelsStream = await manager.levels
        let levelsTask = Task { [weak self] in
            for await newLevels in levelsStream {
                guard let self else { break }
                self.levels = newLevels
            }
        }
        streamTasks.append(levelsTask)

        // 3. 双路合并片段监听
        let mergedStream = await manager.mergedSegments
        let segmentsTask = Task { [weak self] in
            for await mutation in mergedStream {
                guard let self else { break }
                self.handleSegmentMutation(mutation)
            }
        }
        streamTasks.append(segmentsTask)
        self.mergedSegmentsTask = segmentsTask

        // 4. 运行期错误监听
        let errorsStream = await manager.errors
        let errorsTask = Task { [weak self] in
            for await error in errorsStream {
                guard let self else { break }
                self.handleRuntimeError(error)
            }
        }
        streamTasks.append(errorsTask)

        // 5. 单路异常监听（麦克风）
        let meStream = await manager.meSegments
        let meTrackTask = Task { [weak self] in
            do {
                for try await _ in meStream {}
            } catch {
                guard let self else { return }
                self.meTrackErrorMessage = error.localizedDescription
                self.logger.warning("Me track stopped: \(error.localizedDescription)")
            }
        }
        streamTasks.append(meTrackTask)

        // 6. 单路异常监听（系统声音）
        let remoteStream = await manager.remoteSegments
        let remoteTrackTask = Task { [weak self] in
            do {
                for try await _ in remoteStream {}
            } catch {
                guard let self else { return }
                self.remoteTrackErrorMessage = error.localizedDescription
                self.logger.warning("Remote track stopped: \(error.localizedDescription)")
            }
        }
        streamTasks.append(remoteTrackTask)

        // 7. 采集事件监听（设备变化、按应用过滤等待目标应用启动等）
        let eventsStream = await manager.events
        let eventsTask = Task { [weak self] in
            for await event in eventsStream {
                guard let self else { break }
                self.handleCaptureEvent(event)
            }
        }
        streamTasks.append(eventsTask)
    }

    private func handleStateChange(_ newState: SessionState) {
        self.sessionState = newState

        switch newState {
        case .recording:
            startDurationTimer()
        case .paused:
            pauseDurationTimer()
        case .done:
            stopDurationTimer()
            levels = AudioLevels(remote: 0, mic: 0, hostTime: 0)
            waitingForTargetAppsNotice = nil
            subtitleViewModel.waitingForTargetAppsNotice = nil
            self.sessionState = .idle
            self.currentSessionManager = nil
            // KI-6:先让合并流把尾部 final 全部交给 recorder,再 end,最后才取消订阅
            // 只取消本会话的订阅任务:如果用户立刻开始新会话,新会话的任务不受影响
            let pendingMerged = self.mergedSegmentsTask
            let finishedTasks = self.streamTasks
            self.streamTasks.removeAll()
            self.mergedSegmentsTask = nil
            // 等合并流消费完(尾部 final 的 record 已全部排入落盘队列)后再排入 end;
            // 新会话的 begin 会先等待本任务,保证顺序:本会话 record… → end → 下一会话 begin
            self.pendingEndScheduling = Task { [weak self] in
                await pendingMerged?.value
                for task in finishedTasks { task.cancel() }
                self?.endSessionRecording()
            }
        case .idle, .preparing, .finishing:
            break
        }
    }

    /// 结束本会话落盘(排在本会话所有 record 之后)。
    private func endSessionRecording() {
        guard !isSessionRecordingEnded, let recorder = self.sessionRecorder else { return }
        isSessionRecordingEnded = true
        syncHistoryActiveSessionId()
        let endedAt = Date()
        enqueuePersistence {
            await recorder.end(endedAt: endedAt)
        }
    }

    /// 把落盘操作追加到串行队列（非主线程执行）：保证 begin → record → end 的顺序，
    /// 且可通过 `waitForPendingPersistence()` 等待全部完成。
    private func enqueuePersistence(_ operation: @escaping @Sendable () async -> Void) {
        let previous = persistenceTail
        persistenceTail = Task.detached(priority: .utility) {
            await previous?.value
            await operation()
        }
    }

    /// 等待当前已排队的全部落盘操作完成（重新启动 / 退出前调用）。
    public func waitForPendingPersistence() async {
        await pendingEndScheduling?.value
        await persistenceTail?.value
    }

    private func handleSegmentMutation(_ mutation: MergedSegmentMutation) {
        // 1. 更新菜单栏简要预览
        switch mutation {
        case let .upsert(segment):
            if let index = recentSegments.firstIndex(where: { $0.id == segment.id }) {
                // 原位更新已存在的 volatile 草稿或转为 final
                recentSegments[index] = segment
            } else {
                // 追加新片段并按 start 时间戳排序
                recentSegments.append(segment)
                recentSegments.sort { $0.start < $1.start }
                if recentSegments.count > maxRecentSegmentsCount {
                    recentSegments.removeFirst(recentSegments.count - maxRecentSegmentsCount)
                }
            }
        case let .remove(id):
            recentSegments.removeAll(where: { $0.id == id })
        }

        // 2. 更新悬浮字幕窗
        subtitleViewModel.handleMutation(mutation)

        // 3. 实时落盘：仅处理 isFinal == true 的片段，非主线程异步写入
        if mutation.isFinal, let segment = mutation.segment, let recorder = self.sessionRecorder {
            enqueuePersistence {
                await recorder.record(segment)
            }
        }
    }

    private func handleCaptureEvent(_ event: CaptureEvent) {
        switch event {
        case let .noTargetAppsRunning(bundleIDs):
            let notice = formatWaitingForTargetAppsNotice(bundleIDs: bundleIDs)
            self.waitingForTargetAppsNotice = notice
            self.subtitleViewModel.waitingForTargetAppsNotice = notice
        case .deviceChanged:
            self.waitingForTargetAppsNotice = nil
            self.subtitleViewModel.waitingForTargetAppsNotice = nil
        case .permissionLost, .error:
            break
        }
    }

    private func formatWaitingForTargetAppsNotice(bundleIDs: [String]) -> String {
        var displayNames: [String] = []
        var seen = Set<String>()

        for bundleID in bundleIDs {
            let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let resolvedName: String
            if let preset = AppFilterPreset.meetingPresets.first(where: { $0.bundleIDs.contains(trimmed) }) {
                resolvedName = preset.name
            } else if let runningApp = settingsStore.availableRunningApplications.first(where: { $0.bundleIdentifier == trimmed }) {
                resolvedName = runningApp.applicationName
            } else {
                resolvedName = trimmed
            }

            if seen.insert(resolvedName).inserted {
                displayNames.append(resolvedName)
            }
        }

        if displayNames.isEmpty {
            return NSLocalizedString("等待目标应用启动", comment: "")
        }
        return String(
            format: NSLocalizedString("等待目标应用启动:%@", comment: ""),
            displayNames.joined(separator: "、")
        )
    }

    private func handleRuntimeError(_ error: Error) {
        if let scribeError = error as? ScribeError {
            handleScribeError(scribeError)
        } else {
            self.errorMessage = error.localizedDescription
        }
    }

    private func handleScribeError(_ error: ScribeError) {
        switch error {
        case let .permissionDenied(kind):
            self.permissionAlertKind = kind
            showPermissionsGuide()
        case let .deviceUnavailable(msg):
            self.errorMessage = "设备不可用: \(msg)"
        case let .engineUnavailable(engine):
            self.errorMessage = "转写引擎不可用: \(engine.rawValue)"
        case let .unsupportedLocale(locale):
            self.errorMessage = "不支持的语言区域: \(locale)"
        case let .underlying(msg):
            self.errorMessage = msg
        }
    }

    private func startDurationTimer() {
        guard durationTimerTask == nil else { return }
        durationTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000) // 0.5s
                guard let self else { break }
                if self.sessionState == .recording {
                    self.recordingDuration += 0.5
                }
            }
        }
    }

    private func pauseDurationTimer() {
        durationTimerTask?.cancel()
        durationTimerTask = nil
    }

    private func stopDurationTimer() {
        durationTimerTask?.cancel()
        durationTimerTask = nil
    }

    private func cancelExistingTasks() {
        for task in streamTasks {
            task.cancel()
        }
        streamTasks.removeAll()
    }

    private func cleanupManager() async {
        cancelExistingTasks()
        stopDurationTimer()
        self.waitingForTargetAppsNotice = nil
        self.subtitleViewModel.waitingForTargetAppsNotice = nil
        self.sessionState = .idle
        self.currentSessionManager = nil
        syncHistoryActiveSessionId()
    }

    // MARK: - 生产默认工厂实现

    /// 生产环境下根据设置快照创建 SessionManager 与 ASRFactory 决策。
    @Sendable nonisolated public static func makeSessionManager(
        using snapshot: SessionConfigurationSnapshot,
        environment: (any ASREnvironment)? = nil
    ) async throws -> (manager: SessionManager, decision: ASRFactoryDecision) {
        let locale = Locale(identifier: snapshot.localeIdentifier)
        let requestedEngine: ASREngineKind
        switch snapshot.enginePreference {
        case .auto:
            requestedEngine = ASRFactory.defaultEngine(for: environment ?? DefaultASREnvironment.shared)
        case .whisper:
            requestedEngine = .whisper
        case .appleSpeech:
            requestedEngine = .appleSpeech
        }

        let enableInterim = snapshot.enableInterimResults
        let options = ASRFactoryOptions(
            modelName: snapshot.whisperModelName,
            allowFallback: true,
            useDefaultEngine: snapshot.enginePreference == .auto,
            customWhisperBuilder: { effectiveConfig, opts in
                var whisperOptions = WhisperEngineOptions()
                whisperOptions.enableInterimResults = enableInterim
                whisperOptions.enableScriptNormalization = opts.enableScriptNormalization
                return WhisperEngine(
                    config: effectiveConfig,
                    modelName: opts.modelName,
                    modelFolder: opts.modelFolder,
                    backend: opts.whisperBackend,
                    bufferLimit: opts.whisperBufferLimit,
                    options: whisperOptions,
                    scriptNormalizer: opts.scriptNormalizer
                )
            },
            enableScriptNormalization: snapshot.enableScriptNormalization
        )

        let meConfig = ASRConfig(locale: locale, hotwords: [], engine: requestedEngine, speaker: .me)
        let remoteConfig = ASRConfig(locale: locale, hotwords: [], engine: requestedEngine, speaker: .remote)

        let (meTranscriber, decision) = try await ASRFactory.makeWithDecision(
            config: meConfig,
            options: options,
            environment: environment
        )
        let (remoteTranscriber, _) = try await ASRFactory.makeWithDecision(
            config: remoteConfig,
            options: options,
            environment: environment
        )

        let captureConfig = ScreenCaptureKitCapture.Configuration(
            microphoneDeviceID: snapshot.microphoneDeviceID
        )
        let crosstalkConfig = CrosstalkFilterConfiguration(
            isEnabled: snapshot.crosstalkEnabled,
            similarityThreshold: snapshot.crosstalkSimilarityThreshold
        )

        let manager = SessionManager(
            captureServiceFactory: {
                ScreenCaptureKitCapture(configuration: captureConfig)
            },
            meTranscriberFactory: {
                meTranscriber
            },
            remoteTranscriberFactory: {
                remoteTranscriber
            },
            crosstalkConfiguration: crosstalkConfig
        )
        return (manager, decision)
    }

    /// 生产环境下默认的 SessionManager 创建工厂（使用默认配置快照）。
    @Sendable nonisolated public static func defaultSessionManagerFactory() async throws -> SessionManager {
        try await makeSessionManager(using: SessionConfigurationSnapshot()).manager
    }

    /// 生产环境下按 ASRFactory 决策创建默认转写器。
    nonisolated public static func makeDefaultTranscriber(speaker: Speaker) async throws -> any Transcriber {
        let config = ASRConfig.default(speaker: speaker)
        return try await ASRFactory.make(config: config)
    }

    /// 生产环境下默认的 SessionRecorder 实例。
    nonisolated public static func defaultSessionRecorder() -> (any SessionRecording)? {
        guard let db = DatabaseManager.shared.sharedDatabase() else { return nil }
        return SessionRecorder(database: db)
    }

    /// 生产环境下默认的 SettingsStore 实例（复用共享数据库与系统 Keychain）。
    public static func defaultSettingsStore() -> SettingsStore {
        let repo = DatabaseManager.shared.sharedDatabase()?.repository
        if RuntimeEnvironment.isRunningUnitTests {
            // KI-8:测试中不读写真实 Keychain 与 UserDefaults
            return SettingsStore(
                repository: repo,
                keychain: InMemoryKeychainStore(),
                userDefaults: RuntimeEnvironment.testUserDefaults
            )
        }
        return SettingsStore(repository: repo)
    }

    /// 生产环境下默认的 HistoryViewModel 实例（复用共享数据库）。
    public static func defaultHistoryViewModel(settingsStore: SettingsStore) -> HistoryViewModel {
        let db = DatabaseManager.shared.sharedDatabase()
        return HistoryViewModel(
            repository: db?.repository,
            searchService: db?.searchService,
            settingsStore: settingsStore
        )
    }

#if DEBUG
    /// 仅供 SwiftUI Preview 与单元测试构建指定状态的 AppModel。
    public convenience init(
        previewState: SessionState = .idle,
        levels: AudioLevels = AudioLevels(remote: 0, mic: 0, hostTime: 0),
        duration: TimeInterval = 0,
        recentSegments: [Segment] = [],
        permissionAlertKind: PermissionKind? = nil,
        permissionChecker: any CapturePermissionChecking = MockPermissionChecker(),
        windowManager: (any PermissionsWindowManaging)? = nil,
        subtitleViewModel: SubtitleViewModel? = nil,
        subtitleWindowManager: (any SubtitleWindowManaging)? = nil,
        sessionRecorder: (any SessionRecording)? = nil
    ) {
        let previewSubVM = subtitleViewModel ?? SubtitleViewModel()
        for seg in recentSegments {
            previewSubVM.handleMutation(.upsert(seg))
        }

        let previewSettings = SettingsStore(
            repository: nil,
            keychain: InMemoryKeychainStore(),
            autoLoad: false,
            observeDeviceNotifications: false
        )
        let previewHistoryVM = HistoryViewModel(
            repository: nil,
            searchService: nil,
            settingsStore: previewSettings,
            databaseErrorMessage: nil,
            autoStartObserving: false
        )

        self.init(
            sessionManagerFactory: {
                SessionManager(
                    captureServiceFactory: { PreviewCaptureService() },
                    meTranscriberFactory: { PreviewTranscriber() },
                    remoteTranscriberFactory: { PreviewTranscriber() }
                )
            },
            settingsStore: previewSettings,
            permissionChecker: permissionChecker,
            windowManager: windowManager,
            subtitleViewModel: previewSubVM,
            subtitleWindowManager: subtitleWindowManager ?? MockSubtitleWindowManager(),
            sessionRecorder: sessionRecorder,
            hotKeyBackend: MockHotKeyBackend(),
            autoRegisterGlobalShortcuts: false
        )
        self.historyViewModel.stopObserving()
        self.historyViewModel = previewHistoryVM
        self.sessionState = previewState
        self.levels = levels
        self.recordingDuration = duration
        self.recentSegments = recentSegments
        self.permissionAlertKind = permissionAlertKind
    }
#endif
}

// MARK: - RecordingSessionControlling（F-3 重新启动）

extension AppModel: RecordingSessionControlling {
    /// 是否有需要在重新启动前停止的会话。
    public var hasActiveSession: Bool {
        switch sessionState {
        case .recording, .paused, .preparing, .finishing:
            return true
        case .idle, .done:
            return false
        }
    }

    /// 走 `stop()` 正常停止路径，并等待落盘队列（D-2）完成。
    public func stopSessionForRestart() async {
        await stop()
        await waitForPendingPersistence()
    }
}
