import Accelerate
import AVFoundation
import CoreMedia
import ScreenCaptureKit
import os
import ScribeCore

/// 麦克风采集源。
public enum MicSource: String, Sendable, Equatable, CaseIterable {
    /// 通过 `SCStream` 自带的 `.microphone` 通道采集（默认）。
    case scstream
    /// 通过 `AVAudioEngine` + `VoiceProcessingIO`（VPIO）采集，提供系统级 AEC。
    case vpio
}

/// 原始 `CMSampleBuffer`（或 VPIO 原始 tap）重采样前的峰值电平（0...1）。
public struct RawPeakLevels: Sendable, Equatable {
    /// 系统声音原始回调峰值。
    public var remote: Float
    /// 麦克风原始回调峰值。
    public var mic: Float

    public init(remote: Float = 0, mic: Float = 0) {
        self.remote = remote
        self.mic = mic
    }
}

/// `SCStream` 实例控制协议（包内内部协议，用于解耦与测试）。
protocol SCStreamControlling: AnyObject, Sendable {
    func addStreamOutput(_ output: SCStreamOutput, type: SCStreamOutputType, sampleHandlerQueue: DispatchQueue?) throws
    func startCapture() async throws
    func stopCapture() async throws
}

extension SCStream: SCStreamControlling, @unchecked @retroactive Sendable {}

/// 基于 ScreenCaptureKit 的双路采集：单个 `SCStream` 同时输出系统声音（`.audio` → `remoteAudio`）
/// 与麦克风（`.microphone` → `micAudio`，macOS 15+）。
///
/// - 输出格式：两路都统一为 16 kHz 单声道 Float32 非交错（`AVAudioFormat(standardFormatWithSampleRate:channels:)`）。
///   系统声音由 `SCStreamConfiguration.sampleRate/channelCount` 直接产出；麦克风按设备原生格式输出，
///   在处理 Task 中用 `AVAudioConverter` 重采样并混为单声道。
/// - 时间戳：两路 `hostTime` 均由 sample buffer 的 PTS（主机时钟）换算为 mach ticks。
/// - 画面：SCStream 必须有显示器内容，画面配置为 2×2、1 fps 并丢弃。
/// - 电平：处理 Task 中累加能量，独立的电平 Task 按 `levelInterval`（默认 ~15 Hz）输出窗口 RMS。
/// - 设备热插拔（任务 A-1）：监听默认输入/输出与设备列表变化，500 ms 防抖，自动重建 SCStream 并发 `deviceChanged`。
///
/// 线程约束：
/// - SCStream 回调队列只把 `CMSampleBuffer` 包装后 `yield` 到内部流，不做拷贝、重采样或 RMS。
/// - 每路一个处理 Task 负责拷贝、格式统一、电平累加并 `yield` 到公开流。
/// - 控制方法（start/pause/resume/stop）按协议约定不得并发调用。
public final class ScreenCaptureKitCapture: NSObject, AudioCaptureService, @unchecked Sendable {

    /// 采集配置。
    public struct Configuration: Sendable, Equatable {
        /// 输出采样率，默认 16000。
        public var sampleRate: Double
        /// 输出声道数，默认 1。
        public var channelCount: Int
        /// 麦克风设备的 `AVCaptureDevice.uniqueID`；`nil` 表示系统默认麦克风。
        public var microphoneDeviceID: String?
        /// 电平输出间隔，默认 1/15 秒（约 15 Hz）。
        public var levelInterval: Duration
        /// 设备热插拔防抖时长，默认 500 毫秒（A-1）。
        public var deviceChangeDebounceInterval: Duration
        /// 运行中权限丢失检测周期，默认 2 秒（任务 A-3）。
        public var permissionCheckInterval: Duration
        /// 系统声音流（remoteAudio）缓冲区上限，默认 1500 个 buffer（每个约 20 ms，对应约 30 秒音频）。
        /// 采用 `.bufferingNewest` 策略，下游消费不及时发生溢出时丢弃最旧数据以保证内存有界。
        public var remoteAudioBufferLimit: Int
        /// 麦克风流（micAudio）缓冲区上限，默认 3000 个 buffer（重采样后每个约 10.7 ms，对应约 30 秒音频）。
        /// 采用 `.bufferingNewest` 策略，下游消费不及时发生溢出时丢弃最旧数据以保证内存有界。
        public var micAudioBufferLimit: Int
        /// 事件流（events）缓冲区上限，默认 64 个事件。
        /// 采用 `.bufferingNewest` 策略，下游消费不及时时丢弃最旧事件。
        public var eventsBufferLimit: Int
        /// 是否排除当前进程自身的音频，默认 `true`（`CaptureDemo` 可设为 `false`）。
        public var excludesCurrentProcessAudio: Bool
        /// 是否采集麦克风，默认 `true`。
        public var captureMicrophone: Bool
        /// 麦克风采集源（`.scstream` 默认 / `.vpio`）。
        public var micSource: MicSource
        /// 当 `micSource == .vpio` 时的 VPIO ducking 与 AudioUnit 参数配置。
        public var vpioDucking: VPIODuckingConfiguration

        /// 创建采集配置。
        public init(sampleRate: Double = 16_000,
                    channelCount: Int = 1,
                    microphoneDeviceID: String? = nil,
                    levelInterval: Duration = .milliseconds(66),
                    deviceChangeDebounceInterval: Duration = .milliseconds(500),
                    permissionCheckInterval: Duration = .seconds(2),
                    remoteAudioBufferLimit: Int = 1500,
                    micAudioBufferLimit: Int = 3000,
                    eventsBufferLimit: Int = 64,
                    excludesCurrentProcessAudio: Bool = true,
                    captureMicrophone: Bool = true,
                    micSource: MicSource = .scstream,
                    vpioDucking: VPIODuckingConfiguration = VPIODuckingConfiguration()) {
            self.sampleRate = sampleRate
            self.channelCount = channelCount
            self.microphoneDeviceID = microphoneDeviceID
            self.levelInterval = levelInterval
            self.deviceChangeDebounceInterval = deviceChangeDebounceInterval
            self.permissionCheckInterval = permissionCheckInterval
            self.remoteAudioBufferLimit = remoteAudioBufferLimit
            self.micAudioBufferLimit = micAudioBufferLimit
            self.eventsBufferLimit = eventsBufferLimit
            self.excludesCurrentProcessAudio = excludesCurrentProcessAudio
            self.captureMicrophone = captureMicrophone
            self.micSource = micSource
            self.vpioDucking = vpioDucking
        }
    }

    // MARK: 公开流

    /// 系统声音流（对方）。
    ///
    /// - 缓冲上限：由 `Configuration.remoteAudioBufferLimit` 配置，默认 1500。
    /// - 时长换算：SCStream 每个 buffer 约 20 ms，1500 个 buffer 对应约 30 秒音频。
    /// - 溢出策略：采用 `.bufferingNewest`，下游消费不及时溢出时丢弃最旧数据（drop oldest），保证内存有界。
    public let remoteAudio: AsyncStream<TimedBuffer>

    /// 麦克风音频流（我）。
    ///
    /// - 缓冲上限：由 `Configuration.micAudioBufferLimit` 配置，默认 3000。
    /// - 时长换算：重采样后每个 buffer 约 10.7 ms，3000 个 buffer 对应约 30 秒音频。
    /// - 溢出策略：采用 `.bufferingNewest`，下游消费不及时溢出时丢弃最旧数据（drop oldest），保证内存有界。
    public let micAudio: AsyncStream<TimedBuffer>

    /// 事件流（设备热插拔、权限丢失、运行时错误）。
    ///
    /// - 缓冲上限：由 `Configuration.eventsBufferLimit` 配置，默认 64。
    /// - 溢出策略：采用 `.bufferingNewest`，下游消费不及时溢出时丢弃最旧事件（drop oldest）。
    public let events: AsyncStream<CaptureEvent>

    /// 两路音频电平流（RMS，10–20 Hz）。
    public let levels: AsyncStream<AudioLevels>

    private let remoteContinuation: AsyncStream<TimedBuffer>.Continuation
    private let micContinuation: AsyncStream<TimedBuffer>.Continuation
    private let eventsContinuation: AsyncStream<CaptureEvent>.Continuation
    private let levelsContinuation: AsyncStream<AudioLevels>.Continuation

    // MARK: 内部原始流（回调队列 → 处理 Task）

    /// 包装 SCStream 回调给出的 sample buffer。CMSampleBuffer 本身不可变，回调后不再访问，所有权转移给处理 Task。
    struct RawSample: @unchecked Sendable { let sampleBuffer: CMSampleBuffer }

    /// 原始流上限：约 10 秒以上的音频。处理 Task 跟不上时丢最旧的，避免占满 SCK 的 buffer 池。
    static let rawBufferLimit = 1024

    private let rawRemote: AsyncStream<RawSample>
    private let rawRemoteContinuation: AsyncStream<RawSample>.Continuation
    private let rawMic: AsyncStream<RawSample>
    private let rawMicContinuation: AsyncStream<RawSample>.Continuation

    // MARK: 状态

    private enum Phase { case idle, running, stopped }

    private struct State {
        var phase: Phase = .idle
        var stream: SCStreamControlling?
        var vpio: VPIOMicCapturing?
        var activeMicSource: MicSource = .scstream
        var cachedVPIOChannelPeaks: [Float] = []
        var currentFilter: CaptureFilter?
        var matchedBundleIDs: [String] = []
        var pumpTasks: [Task<Void, Never>] = []
        var levelTask: Task<Void, Never>?
        var monitorTask: Task<Void, Never>?
        var appMonitorTask: Task<Void, Never>?
        var permissionTask: Task<Void, Never>?
        var isRebuilding: Bool = false
        var pendingRebuild: Bool = false
    }

    /// 最近一次观察到的两路原生格式（转换前），用于诊断与实测记录。
    public struct NativeFormats: Sendable, Equatable {
        /// 系统声音原生格式描述。
        public var remote: String?
        /// 麦克风原生格式描述。
        public var mic: String?
    }

    /// 只读诊断：原始 `CMSampleBuffer`（重采样与时间戳合成前）时间戳与回调墙钟时刻回调。
    ///
    /// - Parameters:
    ///   - isMic: `true` 表示麦克风原始回调（`.microphone`），`false` 表示系统声音原始回调（`.audio`）。
    ///   - sample: 转换前原始 `CMSampleBuffer` 的呈现时间（PTS，mach ticks）、回调被调用的墙钟时刻（`callbackWallClock`，mach ticks）、原始帧数与原始采样率。
    /// - Note: 仅在自检（`CaptureDemo --self-check`）时启用；在 `SCStreamOutput.stream(_:didOutputSampleBuffer:of:)` 回调函数体内
    ///   （早于 `feedRawSample` 转发到 `AsyncStream` 之前）调用 `mach_absolute_time()` 记录 `callbackWallClock` 并上报。
    ///   诊断回调为 `nil` 时仅多一次 `mach_absolute_time()` 调用，不改变 `feedRawSample` 转发路径与生产性能。
    public typealias RawSampleTimingHandler = @Sendable (_ isMic: Bool, _ sample: BufferTimingSample) -> Void

    typealias StreamFactory = @Sendable (CaptureFilter, ScreenCaptureKitCapture) async throws -> SCStreamControlling
    typealias VPIOMicFactory = @Sendable (VPIODuckingConfiguration) -> VPIOMicCapturing

    private let configuration: Configuration
    private let permissions: CapturePermissionChecking
    private let deviceMonitor: AudioDeviceMonitoring
    private let applicationProvider: ShareableApplicationProviding
    private let appLifecycleMonitor: AppLifecycleMonitoring
    private let debouncer: Debouncer
    private let streamFactory: StreamFactory
    private let vpioFactory: VPIOMicFactory
    private let state: OSAllocatedUnfairLock<State>
    private let paused = OSAllocatedUnfairLock(initialState: false)
    private let nativeFormatsLock = OSAllocatedUnfairLock(initialState: NativeFormats())
    private let rawPeakLevelsLock = OSAllocatedUnfairLock(initialState: RawPeakLevels())
    private struct RawSampleTimingHandlerBox: Sendable {
        var handler: RawSampleTimingHandler?
    }

    private let rawSampleTimingHandlerLock = OSAllocatedUnfairLock(initialState: RawSampleTimingHandlerBox())
    private let normalizerResetFlags = OSAllocatedUnfairLock(initialState: (remote: false, mic: false))
    private let droppedEventsCount = OSAllocatedUnfairLock(initialState: 0)
    private let meter = LevelMeter()
    private let logger = Logger(subsystem: "com.scribe.capture", category: "ScreenCaptureKitCapture")

    let audioQueue = DispatchQueue(label: "com.scribe.capture.audio", qos: .userInteractive)
    let micQueue = DispatchQueue(label: "com.scribe.capture.mic", qos: .userInteractive)
    let screenQueue = DispatchQueue(label: "com.scribe.capture.screen", qos: .utility)

    /// 仅供测试注入流可用性验证逻辑。
    typealias DeviceValidator = @Sendable () async throws -> Void
    var deviceValidatorForTesting: DeviceValidator?

    /// 仅供测试读取最近一次解析出的目标应用 Bundle ID。
    var matchedBundleIDsForTesting: [String] { state.withLock { $0.matchedBundleIDs } }

    /// 当前系统屏幕录制与麦克风权限快照（任务 A-3）。
    public var permissionStatus: PermissionStatus { permissions.currentStatus() }

    /// 最近一次观察到的两路原生格式（转换前）。
    public var nativeFormats: NativeFormats { nativeFormatsLock.withLock { $0 } }

    /// 实际生效的麦克风采集源（若 `.vpio` 启动失败回退则为 `.scstream`）。
    public var activeMicSource: MicSource { state.withLock { $0.activeMicSource } }

    /// VPIO 各声道原始峰值（`stop()` 与 pump 结束时缓存最终峰值，`stop()` 后仍可读）。
    public var vpioChannelPeaks: [Float] {
        state.withLock { s in
            if let vpio = s.vpio {
                let live = vpio.channelPeaks
                return live.isEmpty ? s.cachedVPIOChannelPeaks : live
            }
            return s.cachedVPIOChannelPeaks
        }
    }

    /// 处理 Task 中记录的两路原始回调峰值（重采样前）。
    public var rawPeakLevels: RawPeakLevels { rawPeakLevelsLock.withLock { $0 } }

    /// 设置仅在自检时启用的原始 `CMSampleBuffer` 时间戳与回调墙钟时刻只读诊断回调。
    ///
    /// - Parameter handler: 诊断回调；传 `nil` 关闭诊断。
    /// - Note: `callbackWallClock` 在 `SCStreamOutput.stream(_:didOutputSampleBuffer:of:)` 回调线程内（早于 `feedRawSample` 转发到 `AsyncStream` 之前）
    ///   通过 `mach_absolute_time()` 记录；诊断回调为 `nil` 时仅多一次 `mach_absolute_time()` 调用，开销可忽略。
    public func setRawSampleTimingHandler(_ handler: RawSampleTimingHandler?) {
        // 先在锁内交换出旧 handler，出锁后再释放，避免在持有 unfair lock 期间触发外部捕获对象的析构。
        let previous = rawSampleTimingHandlerLock.withLock { box in
            let old = box.handler
            box.handler = handler
            return old
        }
        _ = previous
        if let vpio = state.withLock({ $0.vpio }) {
            if let handler {
                vpio.setRawTimingHandler { sample in
                    handler(true, sample)
                }
            } else {
                vpio.setRawTimingHandler(nil)
            }
        }
    }

    /// 内置常见会议软件预设（任务 A-4）。
    public static var meetingAppPresets: [AppFilterPreset] { AppFilterPreset.meetingPresets }

    /// 列出当前可共享的运行中应用（任务 A-4）。
    /// - Parameter includeIcons: 是否读取应用图标数据，默认 `false`。
    /// - Returns: 按名称排序的可共享应用列表（已过滤自身与空 Bundle ID）。
    public static func availableApplications(includeIcons: Bool = false) async throws -> [ShareableApplication] {
        try await SystemShareableApplicationProvider().runningApplications(includeIcons: includeIcons)
    }

    /// 构造「未检测到任何目标应用在运行」的错误描述（任务 A-4）。
    /// - Note: 采集不再以错误发出该状态,而是发出 `CaptureEvent.noTargetAppsRunning(bundleIDs:)`。
    ///   本方法仅为兼容保留。
    @available(*, deprecated, message: "使用 CaptureEvent.noTargetAppsRunning(bundleIDs:)")
    public static func noTargetAppsRunningError(bundleIDs: [String]) -> ScribeError {
        let joined = bundleIDs.joined(separator: ", ")
        return .deviceUnavailable("no target apps running (\(joined))")
    }

    /// 创建采集服务。
    /// - Parameters:
    ///   - configuration: 采集配置。
    ///   - permissions: 权限检查器，默认使用系统 API；测试可注入。
    ///   - deviceMonitor: 设备热插拔监听器，默认使用系统 CoreAudio API；测试可注入。
    public convenience init(configuration: Configuration = Configuration(),
                            permissions: CapturePermissionChecking = SystemCapturePermissionChecker(),
                            deviceMonitor: AudioDeviceMonitoring = CoreAudioDeviceMonitor()) {
        self.init(configuration: configuration,
                  permissions: permissions,
                  deviceMonitor: deviceMonitor,
                  applicationProvider: SystemShareableApplicationProvider(),
                  appLifecycleMonitor: WorkspaceAppLifecycleMonitor(),
                  streamFactory: Self.makeDefaultStreamFactory(configuration: configuration))
    }

    /// 仅供测试注入流工厂与应用列表替身的初始化器。
    init(configuration: Configuration = Configuration(),
         permissions: CapturePermissionChecking = SystemCapturePermissionChecker(),
         deviceMonitor: AudioDeviceMonitoring = CoreAudioDeviceMonitor(),
         applicationProvider: ShareableApplicationProviding = SystemShareableApplicationProvider(),
         appLifecycleMonitor: AppLifecycleMonitoring = WorkspaceAppLifecycleMonitor(),
         streamFactory: @escaping StreamFactory,
         vpioFactory: @escaping VPIOMicFactory = { VPIOMicCapture(duckingConfiguration: $0) }) {
        self.configuration = configuration
        self.permissions = permissions
        self.deviceMonitor = deviceMonitor
        self.applicationProvider = applicationProvider
        self.appLifecycleMonitor = appLifecycleMonitor
        self.debouncer = Debouncer(interval: configuration.deviceChangeDebounceInterval)
        self.streamFactory = streamFactory
        self.vpioFactory = vpioFactory
        var initialState = State()
        initialState.activeMicSource = configuration.micSource
        self.state = OSAllocatedUnfairLock(initialState: initialState)
        (remoteAudio, remoteContinuation) = AsyncStream.makeStream(
            of: TimedBuffer.self,
            bufferingPolicy: .bufferingNewest(configuration.remoteAudioBufferLimit))
        (micAudio, micContinuation) = AsyncStream.makeStream(
            of: TimedBuffer.self,
            bufferingPolicy: .bufferingNewest(configuration.micAudioBufferLimit))
        (events, eventsContinuation) = AsyncStream.makeStream(
            of: CaptureEvent.self,
            bufferingPolicy: .bufferingNewest(configuration.eventsBufferLimit))
        (levels, levelsContinuation) = AsyncStream.makeStream(
            of: AudioLevels.self,
            bufferingPolicy: .bufferingNewest(32))
        (rawRemote, rawRemoteContinuation) = AsyncStream.makeStream(
            of: RawSample.self,
            bufferingPolicy: .bufferingNewest(Self.rawBufferLimit))
        (rawMic, rawMicContinuation) = AsyncStream.makeStream(
            of: RawSample.self,
            bufferingPolicy: .bufferingNewest(Self.rawBufferLimit))
        super.init()
    }

    // MARK: AudioCaptureService

    public func start(filter: CaptureFilter) async throws {
        switch state.withLock({ $0.phase }) {
        case .idle: break
        case .running: throw ScribeError.underlying("capture already started")
        case .stopped: throw ScribeError.underlying("capture instance was stopped and cannot be restarted")
        }

        // 1. 权限预检：不在库内弹出屏幕录制授权框，由引导页（F-3）处理。
        guard permissions.screenRecordingState() == .granted else {
            throw ScribeError.permissionDenied(.screenRecording)
        }
        switch permissions.microphoneState() {
        case .granted: break
        case .notDetermined:
            guard await permissions.requestMicrophoneAccess() else {
                throw ScribeError.permissionDenied(.microphone)
            }
        case .denied, .restricted:
            throw ScribeError.permissionDenied(.microphone)
        }

        // 2. 解析目标应用过滤（任务 A-4）并启动 VPIO（若配置）与流
        let matchedBundleIDs = try await resolveMatchedBundleIDs(for: filter)

        var effectiveMicSource: MicSource = configuration.captureMicrophone ? configuration.micSource : .scstream
        var startedVPIO: VPIOMicCapturing?
        if configuration.captureMicrophone && configuration.micSource == .vpio {
            let vpio = vpioFactory(configuration.vpioDucking)
            if let rawHandler = rawSampleTimingHandlerLock.withLock({ $0.handler }) {
                vpio.setRawTimingHandler { sample in
                    rawHandler(true, sample)
                }
            }
            do {
                try vpio.start()
                startedVPIO = vpio
                if let vpioFormat = vpio.nativeFormat {
                    nativeFormatsLock.withLock { $0.mic = vpioFormat }
                }
            } catch {
                logger.error("VPIO mic capture failed, falling back to scstream: \(error.localizedDescription, privacy: .public)")
                effectiveMicSource = .scstream
                emitEvent(.error(.deviceUnavailable("VPIO mic capture failed, falling back to scstream: \(error.localizedDescription)")))
            }
        }

        let resolvedMicSource = effectiveMicSource
        let resolvedVPIO = startedVPIO
        state.withLock {
            $0.activeMicSource = resolvedMicSource
            $0.vpio = resolvedVPIO
        }

        let stream: SCStreamControlling
        do {
            stream = try await streamFactory(filter, self)
            try await stream.startCapture()
        } catch {
            if let startedVPIO {
                await startedVPIO.stop()
                let finalPeaks = startedVPIO.channelPeaks
                state.withLock {
                    $0.cachedVPIOChannelPeaks = finalPeaks
                    $0.vpio = nil
                }
            }
            throw error
        }

        // 3. 处理与电平 Task（启动前到达的 sample 已缓冲在原始流中）
        let remotePump = makePump(raw: rawRemote, output: remoteContinuation, source: .remote)
        let micPump: Task<Void, Never>
        if let startedVPIO {
            micPump = makeVPIOPump(vpio: startedVPIO, output: micContinuation)
        } else {
            micPump = makePump(raw: rawMic, output: micContinuation, source: .mic)
        }
        let levelTask = makeLevelTask()

        // 4. 监听设备热插拔（任务 A-1）
        deviceMonitor.startMonitoring()
        let monitorTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for await _ in self.deviceMonitor.deviceChanges {
                self.debouncer.debounce { [weak self] in
                    await self?.rebuildStreamForDeviceChange()
                }
            }
        }

        // 4b. 监听目标应用启动/退出（任务 A-4）
        let appMonitorTask: Task<Void, Never>?
        if case .apps(let bundleIDs) = filter {
            let targetSet = Set(bundleIDs)
            appLifecycleMonitor.startMonitoring()
            appMonitorTask = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                for await event in self.appLifecycleMonitor.appChanges {
                    if let changedID = event.bundleIdentifier, !targetSet.contains(changedID) {
                        continue
                    }
                    self.debouncer.debounce { [weak self] in
                        await self?.rebuildStreamForDeviceChange()
                    }
                }
            }
        } else {
            appMonitorTask = nil
        }

        // 5. 监听运行中权限状态（任务 A-3）
        let permInterval = configuration.permissionCheckInterval
        let permChecker = permissions
        let permissionTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: permInterval)
                guard !Task.isCancelled else { break }
                guard let self, self.state.withLock({ $0.phase == .running }) else { break }

                let status = permChecker.currentStatus()
                if !status.isFullyGranted {
                    self.logger.warning("permission lost during capture: \(String(describing: status), privacy: .public)")
                    self.emitEvent(.permissionLost(status))
                    await self.stop()
                    break
                }
            }
        }

        state.withLock {
            $0.phase = .running
            $0.stream = stream
            $0.currentFilter = filter
            $0.matchedBundleIDs = matchedBundleIDs
            $0.pumpTasks = [remotePump, micPump]
            $0.levelTask = levelTask
            $0.monitorTask = monitorTask
            $0.appMonitorTask = appMonitorTask
            $0.permissionTask = permissionTask
        }
        logger.info("capture started (\(Int(self.configuration.sampleRate)) Hz, \(self.configuration.channelCount) ch)")
    }

    // MARK: 暂停与恢复 (任务 A-2)

    public func pause() async {
        paused.withLock { isPaused in
            isPaused = true
            _ = meter.drain()
        }
        logger.info("capture paused")
    }

    public func resume() async throws {
        let currentPhase = state.withLock { $0.phase }
        switch currentPhase {
        case .idle:
            throw ScribeError.underlying("capture is not running")
        case .stopped:
            throw ScribeError.underlying("capture instance was stopped and cannot be restarted")
        case .running:
            break
        }

        // 如果未处于暂停状态，幂等返回
        guard paused.withLock({ $0 }) else { return }

        // 1. 权限预检（暂停期间可能被用户在系统设置中撤销）
        guard permissions.screenRecordingState() == .granted else {
            let status = permissions.currentStatus()
            emitEvent(.permissionLost(status))
            throw ScribeError.permissionDenied(.screenRecording)
        }
        guard permissions.microphoneState() == .granted else {
            let status = permissions.currentStatus()
            emitEvent(.permissionLost(status))
            throw ScribeError.permissionDenied(.microphone)
        }

        // 2. 设备可用性检查（设备可能在暂停期间断开）
        try await checkDevicesAvailable()

        // 3. 恢复推流
        paused.withLock { isPaused in
            _ = meter.drain()
            isPaused = false
        }
        logger.info("capture resumed")
    }

    private func checkDevicesAvailable() async throws {
        if let validator = deviceValidatorForTesting {
            try await validator()
            return
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw Self.mapStreamError(error)
        }
        guard content.displays.first != nil else {
            throw ScribeError.deviceUnavailable("no display available for SCStream")
        }
    }

    public func stop() async {
        debouncer.cancel()
        deviceMonitor.stopMonitoring()
        appLifecycleMonitor.stopMonitoring()
        let (stream, vpio, pumps, levelTask, monitorTask, appMonitorTask, permissionTask, wasStopped) = state.withLock { s in
            let result = (s.stream, s.vpio, s.pumpTasks, s.levelTask, s.monitorTask, s.appMonitorTask, s.permissionTask, s.phase == .stopped)
            s.phase = .stopped
            s.stream = nil
            s.matchedBundleIDs = []
            s.pumpTasks = []
            s.levelTask = nil
            s.monitorTask = nil
            s.appMonitorTask = nil
            s.permissionTask = nil
            s.isRebuilding = false
            s.pendingRebuild = false
            return result
        }
        guard !wasStopped else { return }

        monitorTask?.cancel()
        appMonitorTask?.cancel()
        permissionTask?.cancel()

        if let vpio {
            await vpio.stop()
        }

        if let stream {
            do { try await stream.stopCapture() } catch {
                logger.info("stopCapture error: \(error.localizedDescription, privacy: .public)")
            }
        }
        // 结束原始流 → 处理 Task 冲刷剩余 buffer 后自行结束对应公开流。
        rawRemoteContinuation.finish()
        rawMicContinuation.finish()
        for pump in pumps { await pump.value }

        if let vpio {
            let finalPeaks = vpio.channelPeaks
            let finalRawPeak = vpio.rawPeak
            state.withLock {
                $0.cachedVPIOChannelPeaks = finalPeaks
                $0.vpio = nil
            }
            rawPeakLevelsLock.withLock { $0.mic = max($0.mic, finalRawPeak) }
        }
        // 从未启动时没有处理 Task，需要在这里结束公开流（finish 可重复调用）。
        remoteContinuation.finish()
        micContinuation.finish()

        levelTask?.cancel()
        await levelTask?.value
        levelsContinuation.finish()
        eventsContinuation.finish()
        normalizerResetFlags.withLock {
            $0.remote = false
            $0.mic = false
        }
        logger.info("capture stopped")
    }

    // MARK: 设备热插拔重建 (任务 A-1)

    private func rebuildStreamForDeviceChange() async {
        let shouldStart = state.withLock { s -> Bool in
            guard s.phase == .running else { return false }
            if s.isRebuilding {
                s.pendingRebuild = true
                return false
            }
            s.isRebuilding = true
            return true
        }
        guard shouldStart else { return }

        while true {
            await performRebuildOnce()

            let hasPending = state.withLock { s -> Bool in
                if !s.pendingRebuild || s.phase != .running {
                    s.isRebuilding = false
                    s.pendingRebuild = false
                    return false
                }
                s.pendingRebuild = false
                return true
            }
            if !hasPending {
                break
            }
        }
    }

    private func performRebuildOnce() async {
        let (filter, oldStream) = state.withLock { s in
            (s.currentFilter, s.stream)
        }
        guard let filter else { return }

        logger.info("rebuilding SCStream after audio device change...")

        // 1. 停止旧 stream
        if let oldStream {
            do {
                try await oldStream.stopCapture()
            } catch {
                logger.info("oldStream stopCapture error during rebuild: \(error.localizedDescription, privacy: .public)")
            }
        }

        // 2. 检查是否在停止旧流期间被外部 stop()
        let isRunning = state.withLock { $0.phase == .running }
        guard isRunning else { return }

        // 3. 重新解析应用过滤并构建启动新 stream
        do {
            let matchedBundleIDs = try await resolveMatchedBundleIDs(for: filter)
            let newStream = try await streamFactory(filter, self)
            try await newStream.startCapture()

            let accepted = state.withLock { s -> Bool in
                guard s.phase == .running else { return false }
                s.stream = newStream
                s.matchedBundleIDs = matchedBundleIDs
                return true
            }

            if accepted {
                logger.info("SCStream rebuilt successfully after device/app change")
                normalizerResetFlags.withLock {
                    $0.remote = true
                    $0.mic = true
                }
                emitEvent(.deviceChanged)
            } else {
                try? await newStream.stopCapture()
            }
        } catch {
            logger.error("failed to rebuild SCStream: \(String(describing: error), privacy: .public)")
            emitEvent(.error(Self.mapStreamError(error)))
        }
    }

    /// 解析 `.apps(bundleIDs:)` 对应的运行中应用；若无目标应用在运行，发出可识别状态事件但不抛错。
    private func resolveMatchedBundleIDs(for filter: CaptureFilter) async throws -> [String] {
        guard case .apps(let bundleIDs) = filter else {
            return []
        }
        let runningApps = try await applicationProvider.runningApplications(includeIcons: false)
        let targetSet = Set(bundleIDs)
        let matched = runningApps
            .map(\.bundleIdentifier)
            .filter { targetSet.contains($0) }

        if matched.isEmpty {
            logger.info("no target apps currently running for filter; remote audio will stay silent")
            emitEvent(.noTargetAppsRunning(bundleIDs: bundleIDs))
        }
        return matched
    }

    private static func makeDefaultStreamFactory(configuration: Configuration) -> StreamFactory {
        return { filter, capture in
            let content: SCShareableContent
            do {
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            } catch {
                throw Self.mapStreamError(error)
            }
            guard let display = content.displays.first else {
                throw ScribeError.deviceUnavailable("no display available for SCStream")
            }
            let contentFilter: SCContentFilter
            let capturesAudio: Bool
            switch filter {
            case .allSystemAudio:
                contentFilter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
                capturesAudio = true
            case .apps(let bundleIDs):
                let targetSet = Set(bundleIDs)
                let apps = content.applications.filter { targetSet.contains($0.bundleIdentifier) }
                if apps.isEmpty {
                    // 无目标应用在运行时保持流开启（仅静音系统声音），麦克风不受影响。
                    contentFilter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
                    capturesAudio = false
                } else {
                    contentFilter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
                    capturesAudio = true
                }
            }

            let shouldCaptureMicInSCStream = configuration.captureMicrophone && capture.activeMicSource == .scstream
            let config = SCStreamConfiguration()
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1) // 1 fps
            config.queueDepth = 3
            config.showsCursor = false
            config.capturesAudio = capturesAudio
            config.sampleRate = Int(configuration.sampleRate)
            config.channelCount = configuration.channelCount
            config.excludesCurrentProcessAudio = configuration.excludesCurrentProcessAudio
            config.captureMicrophone = shouldCaptureMicInSCStream
            if shouldCaptureMicInSCStream, let deviceID = configuration.microphoneDeviceID {
                config.microphoneCaptureDeviceID = deviceID
            }

            let stream = SCStream(filter: contentFilter, configuration: config, delegate: capture)
            try stream.addStreamOutput(capture, type: .screen, sampleHandlerQueue: capture.screenQueue)
            if capturesAudio {
                try stream.addStreamOutput(capture, type: .audio, sampleHandlerQueue: capture.audioQueue)
            }
            if shouldCaptureMicInSCStream {
                try stream.addStreamOutput(capture, type: .microphone, sampleHandlerQueue: capture.micQueue)
            }
            return stream
        }
    }

    // MARK: 处理 Task

    private func makePump(raw: AsyncStream<RawSample>,
                          output: AsyncStream<TimedBuffer>.Continuation,
                          source: LevelMeter.Source) -> Task<Void, Never> {
        let meter = meter
        let paused = paused
        let logger = logger
        let nativeFormatsLock = nativeFormatsLock
        let rawPeakLevelsLock = rawPeakLevelsLock
        let normalizerResetFlags = normalizerResetFlags
        let sampleRate = configuration.sampleRate
        let channels = AVAudioChannelCount(configuration.channelCount)
        let sourceName = source == .remote ? "remoteAudio" : "micAudio"
        return Task.detached(priority: .userInitiated) {
            let normalizer = AudioFormatNormalizer(sampleRate: sampleRate, channels: channels)
            var lastFormat: AVAudioFormat?
            var errorCount = 0
            var droppedCount = 0
            var wasPaused = false

            func logIfDropped(_ result: AsyncStream<TimedBuffer>.Continuation.YieldResult?) {
                if case .some(.dropped) = result {
                    droppedCount += 1
                    if droppedCount == 1 || droppedCount % 100 == 0 {
                        logger.warning("\(sourceName, privacy: .public) buffer dropped by consumer (count: \(droppedCount, privacy: .public))")
                    }
                }
            }

            for await sample in raw {
                let isPausedNow = paused.withLock({ $0 })
                if isPausedNow {
                    wasPaused = true
                    continue
                }
                let needsResetFromRebuild = normalizerResetFlags.withLock { flags -> Bool in
                    switch source {
                    case .remote:
                        let r = flags.remote
                        flags.remote = false
                        return r
                    case .mic:
                        let m = flags.mic
                        flags.mic = false
                        return m
                    }
                }
                if wasPaused || needsResetFromRebuild {
                    wasPaused = false
                    normalizer.reset()
                }
                do {
                    let hostTime = SampleBufferConversion.hostTime(of: sample.sampleBuffer)
                    let pcm = try SampleBufferConversion.pcmBuffer(from: sample.sampleBuffer)
                    let rawPeak = Self.peakAmplitude(of: pcm)
                    rawPeakLevelsLock.withLock { levels in
                        switch source {
                        case .remote: levels.remote = max(levels.remote, rawPeak)
                        case .mic: levels.mic = max(levels.mic, rawPeak)
                        }
                    }
                    if lastFormat.map({ !AudioFormatNormalizer.isSameLayout($0, pcm.format) }) ?? true {
                        lastFormat = pcm.format
                        let text = Self.describe(pcm.format)
                        nativeFormatsLock.withLock {
                            switch source {
                            case .remote: $0.remote = text
                            case .mic: $0.mic = text
                            }
                        }
                        logger.info("\(source == .remote ? "remote" : "mic", privacy: .public) native format: \(text, privacy: .public)")
                    }
                    guard let normalized = try normalizer.normalize(pcm, hostTime: hostTime) else { continue }
                    let emitResult = paused.withLock { isPaused -> AsyncStream<TimedBuffer>.Continuation.YieldResult? in
                        guard !isPaused else { return nil }
                        meter.add(normalized.buffer, source: source)
                        return output.yield(normalized)
                    }
                    if emitResult == nil {
                        wasPaused = true
                    } else {
                        logIfDropped(emitResult)
                    }
                } catch {
                    errorCount += 1
                    if errorCount <= 5 || errorCount % 100 == 0 {
                        logger.error("dropping audio buffer (\(errorCount)): \(String(describing: error), privacy: .public)")
                    }
                }
            }
            // 冲刷重采样器滞留的尾部音频（约数十毫秒），保证停止时尾句不丢。
            if let tail = try? normalizer.flush() {
                let tailResult = paused.withLock { isPaused -> AsyncStream<TimedBuffer>.Continuation.YieldResult? in
                    guard !isPaused else { return nil }
                    meter.add(tail.buffer, source: source)
                    return output.yield(tail)
                }
                logIfDropped(tailResult)
            }
            output.finish()
        }
    }

    private func makeVPIOPump(vpio: VPIOMicCapturing,
                              output: AsyncStream<TimedBuffer>.Continuation) -> Task<Void, Never> {
        let meter = meter
        let paused = paused
        let logger = logger
        let state = state
        let nativeFormatsLock = nativeFormatsLock
        let rawPeakLevelsLock = rawPeakLevelsLock
        return Task.detached(priority: .userInitiated) {
            var droppedCount = 0

            for await timedBuffer in vpio.micAudio {
                let emitResult = paused.withLock { isPaused -> AsyncStream<TimedBuffer>.Continuation.YieldResult? in
                    guard !isPaused else { return nil }
                    meter.add(timedBuffer.buffer, source: .mic)
                    rawPeakLevelsLock.withLock { $0.mic = max($0.mic, vpio.rawPeak) }
                    return output.yield(timedBuffer)
                }
                if case .some(.dropped) = emitResult {
                    droppedCount += 1
                    if droppedCount == 1 || droppedCount % 100 == 0 {
                        logger.warning("micAudio(vpio) buffer dropped by consumer (count: \(droppedCount, privacy: .public))")
                    }
                }
            }

            let finalPeaks = vpio.channelPeaks
            let finalRawPeak = vpio.rawPeak
            state.withLock { $0.cachedVPIOChannelPeaks = finalPeaks }
            rawPeakLevelsLock.withLock { $0.mic = max($0.mic, finalRawPeak) }
            if let vpioFormat = vpio.nativeFormat {
                nativeFormatsLock.withLock { $0.mic = vpioFormat }
            }
            output.finish()
        }
    }

    private static func peakAmplitude(of buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return 0 }

        var maxPeak: Float = 0
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            if !buffer.format.isInterleaved, let channelData = buffer.floatChannelData {
                for ch in 0..<channels {
                    var p: Float = 0
                    vDSP_maxmgv(channelData[ch], 1, &p, vDSP_Length(frames))
                    maxPeak = max(maxPeak, p)
                }
            } else {
                let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
                if let ptr = abl.first?.mData {
                    let floatPtr = ptr.assumingMemoryBound(to: Float.self)
                    vDSP_maxmgv(floatPtr, 1, &maxPeak, vDSP_Length(frames * channels))
                }
            }
        case .pcmFormatInt16:
            let scale = 1.0 / Float(Int16.max)
            if !buffer.format.isInterleaved, let channelData = buffer.int16ChannelData {
                for ch in 0..<channels {
                    for i in 0..<frames {
                        let v = abs(Float(channelData[ch][i])) * scale
                        if v > maxPeak { maxPeak = v }
                    }
                }
            } else {
                let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
                if let ptr = abl.first?.mData {
                    let intPtr = ptr.assumingMemoryBound(to: Int16.self)
                    for i in 0..<(frames * channels) {
                        let v = abs(Float(intPtr[i])) * scale
                        if v > maxPeak { maxPeak = v }
                    }
                }
            }
        case .pcmFormatInt32:
            let scale = 1.0 / Float(Int32.max)
            if !buffer.format.isInterleaved, let channelData = buffer.int32ChannelData {
                for ch in 0..<channels {
                    for i in 0..<frames {
                        let v = abs(Float(channelData[ch][i])) * scale
                        if v > maxPeak { maxPeak = v }
                    }
                }
            } else {
                let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
                if let ptr = abl.first?.mData {
                    let intPtr = ptr.assumingMemoryBound(to: Int32.self)
                    for i in 0..<(frames * channels) {
                        let v = abs(Float(intPtr[i])) * scale
                        if v > maxPeak { maxPeak = v }
                    }
                }
            }
        default:
            break
        }
        return min(max(maxPeak, 0), 1)
    }

    private func makeLevelTask() -> Task<Void, Never> {
        let meter = meter
        let paused = paused
        let continuation = levelsContinuation
        let interval = configuration.levelInterval
        return Task.detached(priority: .utility) {
            // 按绝对截止时间调度，避免「sleep + 处理耗时」累积漂移（实测相对 sleep 只有 ~13.5 Hz）。
            let clock = ContinuousClock()
            var deadline = clock.now
            while !Task.isCancelled {
                deadline += interval
                if deadline < clock.now { deadline = clock.now }
                try? await Task.sleep(until: deadline, clock: clock)
                if Task.isCancelled { break }
                paused.withLock { isPaused in
                    guard !isPaused else { return }
                    let (remote, mic) = meter.drain()
                    continuation.yield(AudioLevels(remote: remote, mic: mic, hostTime: mach_absolute_time()))
                }
            }
        }
    }

    // MARK: 工具

    /// 发送事件并检查丢弃（限频日志）。
    func emitEvent(_ event: CaptureEvent) {
        if case .dropped = eventsContinuation.yield(event) {
            let count = droppedEventsCount.withLock { count -> Int in
                count += 1
                return count
            }
            if count == 1 || count % 100 == 0 {
                logger.warning("events dropped by consumer (count: \(count, privacy: .public))")
            }
        }
    }

    static func describe(_ format: AVAudioFormat) -> String {
        let type: String
        switch format.commonFormat {
        case .pcmFormatFloat32: type = "Float32"
        case .pcmFormatFloat64: type = "Float64"
        case .pcmFormatInt16: type = "Int16"
        case .pcmFormatInt32: type = "Int32"
        default: type = "other"
        }
        return "\(Int(format.sampleRate)) Hz, \(format.channelCount) ch, \(type), \(format.isInterleaved ? "interleaved" : "non-interleaved")"
    }

    /// 把 ScreenCaptureKit 错误映射为 `ScribeError`。
    static func mapStreamError(_ error: Error) -> ScribeError {
        if let scribe = error as? ScribeError { return scribe }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain {
            switch SCStreamError.Code(rawValue: nsError.code) {
            case .userDeclined?:
                return .permissionDenied(.screenRecording)
            case .noCaptureSource?, .noDisplayList?, .noWindowList?:
                return .deviceUnavailable(nsError.localizedDescription)
            default:
                break
            }
        }
        return .underlying("\(nsError.domain) \(nsError.code): \(nsError.localizedDescription)")
    }
}

// MARK: - SCStreamOutput

extension ScreenCaptureKitCapture: SCStreamOutput {
    /// 回调队列：在早于 `feedRawSample` 转发到 `AsyncStream` 之前调用 `mach_absolute_time()` 记录回调被唤醒的墙钟时刻；
    /// 仅当 `--self-check` 设置了只读诊断回调时上报 `(PTS, callbackWallClock)`，随后只做包装与 `yield`。
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let callbackWallClock = mach_absolute_time()
        if let rawHandler = rawSampleTimingHandlerLock.withLock({ $0.handler }) {
            Self.emitRawTimingSample(
                sampleBuffer,
                of: type,
                callbackWallClock: callbackWallClock,
                handler: rawHandler
            )
        }
        feedRawSample(sampleBuffer, of: type, reportTiming: false)
    }

    /// 内部原始流输入分发（供回调队列及单元测试注入使用）。
    func feedRawSample(
        _ sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType,
        callbackWallClock: UInt64 = mach_absolute_time(),
        reportTiming: Bool = true
    ) {
        if reportTiming, let rawHandler = rawSampleTimingHandlerLock.withLock({ $0.handler }) {
            Self.emitRawTimingSample(
                sampleBuffer,
                of: type,
                callbackWallClock: callbackWallClock,
                handler: rawHandler
            )
        }
        switch type {
        case .audio:
            rawRemoteContinuation.yield(RawSample(sampleBuffer: sampleBuffer))
        case .microphone:
            rawMicContinuation.yield(RawSample(sampleBuffer: sampleBuffer))
        case .screen:
            break
        @unknown default:
            break
        }
    }

    private static func emitRawTimingSample(
        _ sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType,
        callbackWallClock: UInt64,
        handler: RawSampleTimingHandler
    ) {
        let isMic: Bool
        switch type {
        case .audio:
            isMic = false
        case .microphone:
            isMic = true
        case .screen:
            return
        @unknown default:
            return
        }
        guard let timingSample = SampleBufferConversion.rawTimingSample(
            from: sampleBuffer,
            callbackWallClock: callbackWallClock
        ) else {
            return
        }
        handler(isMic, timingSample)
    }
}

// MARK: - SCStreamDelegate

extension ScreenCaptureKitCapture: SCStreamDelegate {
    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        // 如果不是当前活跃的 stream（例如已被旧流停止或替换），则忽略
        let isCurrentStream = state.withLock { ($0.stream as? SCStream) === stream }
        guard isCurrentStream else {
            logger.info("ignoring error from non-active stream: \(error.localizedDescription, privacy: .public)")
            return
        }

        let mapped = Self.mapStreamError(error)
        logger.error("stream stopped with error: \(String(describing: mapped), privacy: .public)")
        if case .permissionDenied = mapped {
            emitEvent(.permissionLost(permissions.currentStatus()))
        } else {
            emitEvent(.error(mapped))
        }
    }
}
