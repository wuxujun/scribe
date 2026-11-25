import Foundation
import ScribeCore

/// 音频电平与 dBFS 换算展示工具。
public enum LevelDisplay {
    /// 最小计算电平对应阈值（低于此值视为静音）。
    public static let silenceThreshold: Float = 0.0001
    /// 最小有效 dBFS（-60 dBFS）。
    public static let minDBFS: Float = -60.0

    /// 将 RMS（0...1）转换为 dBFS（-60 dBFS ... 0 dBFS）。
    /// - Parameter rms: 线性 RMS 值（0...1）。
    /// - Returns: dBFS 值（-60.0 ... 0.0）。
    public static func rmsToDBFS(_ rms: Float) -> Float {
        guard rms > silenceThreshold else { return minDBFS }
        let db = 20.0 * log10(rms)
        return max(minDBFS, min(0.0, db))
    }

    /// 将 RMS 归一化为 0.0...1.0 的电平条进度（基于 -60 dBFS 到 0 dBFS 区间）。
    /// - Parameter rms: 线性 RMS 值（0...1）。
    /// - Returns: 0.0 到 1.0 的归一化浮点数。
    public static func normalizedProgress(_ rms: Float) -> Double {
        let db = rmsToDBFS(rms)
        return Double((db - minDBFS) / (0.0 - minDBFS))
    }

    /// 格式化为 dBFS 字符串，例如 "-18 dB" 或 "-∞ dB"。
    /// - Parameter rms: 线性 RMS 值。
    /// - Returns: 人类可读的文本表示。
    public static func formattedDBFS(_ rms: Float) -> String {
        let db = rmsToDBFS(rms)
        if db <= minDBFS + 0.5 {
            return "-∞ dB"
        }
        return String(format: "%.0f dB", db)
    }
}
