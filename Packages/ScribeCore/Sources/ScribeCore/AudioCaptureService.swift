import AVFoundation

/// 采集服务发出的事件。
///
/// 线程约束：值类型，`Sendable`。
public enum CaptureEvent: Sendable, Equatable {
    /// 默认输入或输出设备发生变化，采集已重建（任务 A-1）。
    case deviceChanged
    /// 运行中失去权限；关联值为当前权限快照。
    case permissionLost(PermissionStatus)
    /// 非致命错误，采集可能已中断。
    case error(ScribeError)
    /// 按应用过滤(`CaptureFilter.apps`)时,当前没有任何目标应用在运行(任务 A-4)。
    ///
    /// 采集保持运行:系统声音一路静音,麦克风照常输出。目标应用启动后采集自动重建并发出 `.deviceChanged`。
    /// 这是正常状态而非错误,消费方应展示为提示(例如「等待腾讯会议启动」),不得结束会话。
    /// - Parameter bundleIDs: 过滤条件中的目标应用 Bundle ID。
    case noTargetAppsRunning(bundleIDs: [String])
}

/// 采集哪些系统声音。
///
/// 线程约束：值类型，`Sendable`。
public enum CaptureFilter: Sendable, Equatable {
    /// 采集全部系统声音（不含本应用）。
    case allSystemAudio
    /// 只采集指定应用的声音（任务 A-4）。
    case apps(bundleIDs: [String])
}

/// 采集服务协议：同时提供系统声音（remote）与麦克风（me）两路音频。
///
/// 生命周期：`start(filter:)` → (`pause()` ⇄ `resume()`)* → `stop()`。
/// `stop()` 后所有流都会结束，实例不可再次启动。
///
/// 线程约束：
/// - 实现内部的音频回调线程只做 `continuation.yield`，不得做重计算或阻塞。
/// - 每个流各自只允许一个消费者。
/// - 控制方法可从任意 Task 调用，但不得并发调用。
public protocol AudioCaptureService: AnyObject, Sendable {
    /// 系统声音（对方）。
    var remoteAudio: AsyncStream<TimedBuffer> { get }
    /// 麦克风（我）。
    var micAudio: AsyncStream<TimedBuffer> { get }
    /// 设备变化、权限丢失与错误事件。
    var events: AsyncStream<CaptureEvent> { get }
    /// 两路音频电平，建议 10–20 Hz；暂停期间不输出，`stop()` 后结束。
    var levels: AsyncStream<AudioLevels> { get }

    /// 开始采集。
    /// - Parameter filter: 系统声音的过滤方式。
    /// - Throws: `ScribeError`，例如 `.permissionDenied`、`.deviceUnavailable`。
    func start(filter: CaptureFilter) async throws

    /// 暂停：流保持打开但不输出 buffer，不释放权限（任务 A-2）。
    func pause() async

    /// 从暂停恢复。
    /// - Throws: `ScribeError`，例如设备在暂停期间消失。
    func resume() async throws

    /// 停止采集，结束所有流。
    func stop() async
}
