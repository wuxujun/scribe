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

    /// 当前活动会话的管理器实例。
    public private(set) var currentSessionManager: SessionManager?

    /// 当前正在落盘记录的会话记录。
    public private(set) var currentSessionRecord: SessionRecord?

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

    private let sessionManagerFactory: SessionManagerFactory
    private var streamTasks: [Task<Void, Never>] = []
    private var durationTimerTask: Task<Void, Never>?
    private var isSessionRecordingEnded: Bool = false
    private let logger = Logger(subsystem: "com.scribe.app", category: "AppModel")

    /// 最多保留的最近片段展示条数。
    public let maxRecentSegmentsCount: Int = 8

    /// 使用指定的依赖初始化模型。
    /// - Parameters:
    ///   - sessionManagerFactory: 会话管理器工厂，默认使用生产双引擎与采集服务。
    ///   - permissionChecker: 权限检查器，默认使用系统底层检查器。
    ///   - windowManager: 权限窗口管理器，默认使用独立窗口控制器。
    ///   - subtitleViewModel: 字幕视图模型，默认使用系统单例/全新实例。
    ///   - subtitleWindowManager: 字幕窗口管理器。
    ///   - sessionRecorder: 会话落盘记录器，默认从生产数据库初始化。
    ///   - autoCheckPermissionsOnInit: 是否在初始化后异步自动检查权限并弹出引导（App 入口使用）。
    public init(
        sessionManagerFactory: @escaping SessionManagerFactory = AppModel.defaultSessionManagerFactory,
        permissionChecker: any CapturePermissionChecking = SystemCapturePermissionChecker(),
        windowManager: (any PermissionsWindowManaging)? = nil,
        subtitleViewModel: SubtitleViewModel? = nil,
        subtitleWindowManager: (any SubtitleWindowManaging)? = nil,
        sessionRecorder: (any SessionRecording)? = AppModel.defaultSessionRecorder(),
        autoCheckPermissionsOnInit: Bool = false
    ) {
        self.sessionManagerFactory = sessionManagerFactory
        self.permissionChecker = permissionChecker
        self.windowManager = windowManager ?? PermissionsWindowController.shared
        self.subtitleViewModel = subtitleViewModel ?? SubtitleWindowController.shared.viewModel
        self.subtitleWindowManager = subtitleWindowManager ?? SubtitleWindowController.shared
        self.sessionRecorder = sessionRecorder

        if autoCheckPermissionsOnInit {
            Task { @MainActor [weak self] in
                self?.checkInitialPermissions()
            }
        }
    }

    // MARK: - 状态计算属性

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

        // 清理上一次的错误与片段
        permissionAlertKind = nil
        meTrackErrorMessage = nil
        remoteTrackErrorMessage = nil
        errorMessage = nil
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

        // 新建会话管理器并订阅其流
        let manager: SessionManager
        do {
            manager = try await sessionManagerFactory()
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
        self.currentSessionManager = manager

        await subscribeToManager(manager)

        // 初始化并启动数据库落盘（异步后台执行，不阻塞主线程）
        let session = SessionRecord(
            id: UUID(),
            title: "会话 \(DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium))",
            startedAt: Date(),
            endedAt: nil,
            engine: ASRFactory.defaultEngine(),
            audioPath: nil,
            summary: nil
        )
        self.currentSessionRecord = session
        self.isSessionRecordingEnded = false

        if let recorder = self.sessionRecorder {
            Task.detached(priority: .utility) {
                do {
                    try await recorder.begin(session: session)
                } catch {
                    // 数据库启动失败不阻塞转写正常运行
                }
            }
        }

        do {
            try await manager.start()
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
        endSessionRecording()
        do {
            try await currentSessionManager?.stop()
        } catch {
            logger.error("Failed to stop session: \(error.localizedDescription)")
            self.errorMessage = error.localizedDescription
        }
    }

    /// 打开系统偏好设置中对应的隐私设置面板。
    public func openSystemSettings() {
        let kind = permissionAlertKind ?? .screenRecording
        permissionChecker.openSystemSettings(for: kind)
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
            self.sessionState = .idle
            cancelExistingTasks()
            self.currentSessionManager = nil
            endSessionRecording()
        case .idle, .preparing, .finishing:
            break
        }
    }

    private func endSessionRecording() {
        guard !isSessionRecordingEnded, let recorder = self.sessionRecorder else { return }
        isSessionRecordingEnded = true
        let endedAt = Date()
        Task.detached(priority: .utility) {
            await recorder.end(endedAt: endedAt)
        }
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
            Task.detached(priority: .utility) {
                await recorder.record(segment)
            }
        }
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
        self.sessionState = .idle
        self.currentSessionManager = nil
    }

    // MARK: - 生产默认工厂实现

    /// 生产环境下默认的 SessionManager 创建工厂（使用 ASRFactory 决策创建转写器）。
    @Sendable nonisolated public static func defaultSessionManagerFactory() async throws -> SessionManager {
        let meConfig = ASRConfig.default(speaker: .me)
        let remoteConfig = ASRConfig.default(speaker: .remote)
        let meTranscriber = try await ASRFactory.make(config: meConfig)
        let remoteTranscriber = try await ASRFactory.make(config: remoteConfig)
        return SessionManager(
            captureServiceFactory: {
                ScreenCaptureKitCapture()
            },
            meTranscriberFactory: {
                meTranscriber
            },
            remoteTranscriberFactory: {
                remoteTranscriber
            }
        )
    }

    /// 生产环境下按 ASRFactory 决策创建默认转写器。
    nonisolated public static func makeDefaultTranscriber(speaker: Speaker) async throws -> any Transcriber {
        let config = ASRConfig.default(speaker: speaker)
        return try await ASRFactory.make(config: config)
    }

    /// 生产环境下默认的 SessionRecorder 实例。
    nonisolated public static func defaultSessionRecorder() -> (any SessionRecording)? {
        guard let db = DatabaseManager.shared.openDatabase() else { return nil }
        return SessionRecorder(database: db)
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

        self.init(
            sessionManagerFactory: {
                SessionManager(
                    captureServiceFactory: { PreviewCaptureService() },
                    meTranscriberFactory: { PreviewTranscriber() },
                    remoteTranscriberFactory: { PreviewTranscriber() }
                )
            },
            permissionChecker: permissionChecker,
            windowManager: windowManager,
            subtitleViewModel: previewSubVM,
            subtitleWindowManager: subtitleWindowManager ?? MockSubtitleWindowManager(),
            sessionRecorder: sessionRecorder
        )
        self.sessionState = previewState
        self.levels = levels
        self.recordingDuration = duration
        self.recentSegments = recentSegments
        self.permissionAlertKind = permissionAlertKind
    }
#endif
}
