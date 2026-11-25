import Darwin
import Foundation

/// 将 mach absolute time ticks（与 AVAudioTime.hostTime 同一时基）换算为秒。
public struct TimeConverter: Sendable {
    public let timebase: mach_timebase_info_data_t

    /// 使用当前主机的 mach_timebase_info 初始化。
    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebase = info
    }

    /// 使用指定的时基分子和分母初始化（便于单元测试）。
    public init(numer: UInt32, denom: UInt32) {
        self.timebase = mach_timebase_info_data_t(numer: numer, denom: denom)
    }

    /// 将 ticks 转换为秒。
    public func ticksToSeconds(_ ticks: UInt64) -> TimeInterval {
        guard timebase.denom > 0 else { return 0 }
        let nanos = Double(ticks) * Double(timebase.numer) / Double(timebase.denom)
        return nanos / 1_000_000_000.0
    }

    /// 计算目标主机时间相对会话起点（sessionOrigin）的秒数差。
    /// - Parameters:
    ///   - origin: 会话起点的主机时间（mach ticks）。
    ///   - target: 目标时间的主机时间（mach ticks）。
    /// - Returns: 相对秒数（若 target >= origin 为非负，反之为负）。
    public func secondsBetween(origin: UInt64, target: UInt64) -> TimeInterval {
        if target >= origin {
            return ticksToSeconds(target - origin)
        } else {
            return -ticksToSeconds(origin - target)
        }
    }

    /// 将秒转换为 ticks。
    public func secondsToTicks(_ seconds: TimeInterval) -> UInt64 {
        guard timebase.numer > 0 else { return 0 }
        guard seconds > 0 else { return 0 }
        let nanos = seconds * 1_000_000_000.0
        let ticks = nanos * Double(timebase.denom) / Double(timebase.numer)
        return UInt64(ticks.rounded())
    }
}
