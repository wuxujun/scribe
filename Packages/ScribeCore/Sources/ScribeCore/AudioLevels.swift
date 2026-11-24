/// 两路音频的瞬时电平，用于 UI 电平表（任务 F-1）。
///
/// - 取值为窗口内的 RMS，线性刻度 0...1（1 表示满幅）；UI 可自行换算 dBFS：`20 * log10(max(v, 1e-6))`。
/// - 采集端建议按 10–20 Hz 输出，计算必须轻量，不得阻塞音频回调线程。
///
/// 线程约束：值类型，`Sendable`。
public struct AudioLevels: Codable, Sendable, Equatable {
    /// 系统声音（对方）的 RMS，0...1。
    public var remote: Float
    /// 麦克风（我）的 RMS，0...1。
    public var mic: Float
    /// 该电平对应窗口末尾的主机时间（mach ticks）。
    public var hostTime: UInt64

    /// 创建电平快照。
    /// - Parameters:
    ///   - remote: 系统声音 RMS，0...1。
    ///   - mic: 麦克风 RMS，0...1。
    ///   - hostTime: 主机时间（mach ticks）。
    public init(remote: Float, mic: Float, hostTime: UInt64) {
        self.remote = remote
        self.mic = mic
        self.hostTime = hostTime
    }
}
