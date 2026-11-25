import Foundation

/// 导出时间格式化与解析工具类。
public enum TimeFormatter {
    /// 格式化为 SRT 时间格式：`HH:MM:SS,mmm`
    public static func formatSRTTime(_ time: TimeInterval) -> String {
        let totalMilliseconds = Int(round(max(0, time) * 1000.0))
        let ms = totalMilliseconds % 1000
        let totalSeconds = totalMilliseconds / 1000
        let s = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let m = totalMinutes % 60
        let h = totalMinutes / 60
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    /// 格式化为 VTT 时间格式：`HH:MM:SS.mmm`
    public static func formatVTTTime(_ time: TimeInterval) -> String {
        let totalMilliseconds = Int(round(max(0, time) * 1000.0))
        let ms = totalMilliseconds % 1000
        let totalSeconds = totalMilliseconds / 1000
        let s = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let m = totalMinutes % 60
        let h = totalMinutes / 60
        return String(format: "%02d:%02d:%02d.%03d", h, m, s, ms)
    }

    /// 格式化为文本时间戳格式：`HH:MM:SS`
    public static func formatTimestamp(_ time: TimeInterval) -> String {
        let totalSeconds = max(0, Int(time))
        let s = totalSeconds % 60
        let m = (totalSeconds / 60) % 60
        let h = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    /// 格式化时长为 `HH:MM:SS`
    public static func formatDuration(_ duration: TimeInterval) -> String {
        let totalSeconds = max(0, Int(round(duration)))
        let s = totalSeconds % 60
        let m = (totalSeconds / 60) % 60
        let h = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    /// 反向解析 SRT 时间字符串（`HH:MM:SS,mmm`）为秒数。
    public static func parseSRTTime(_ string: String) -> TimeInterval? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ",")
        guard parts.count == 2, parts[1].count == 3, let ms = Double(parts[1]) else { return nil }
        let timeParts = parts[0].split(separator: ":")
        guard timeParts.count == 3,
              let h = Double(timeParts[0]),
              let m = Double(timeParts[1]),
              let s = Double(timeParts[2]) else { return nil }
        return h * 3600.0 + m * 60.0 + s + (ms / 1000.0)
    }

    /// 反向解析 VTT 时间字符串（`HH:MM:SS.mmm` 或 `MM:SS.mmm`）为秒数。
    public static func parseVTTTime(_ string: String) -> TimeInterval? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".")
        guard parts.count == 2, parts[1].count == 3, let ms = Double(parts[1]) else { return nil }
        let timeParts = parts[0].split(separator: ":")
        if timeParts.count == 3,
           let h = Double(timeParts[0]),
           let m = Double(timeParts[1]),
           let s = Double(timeParts[2]) {
            return h * 3600.0 + m * 60.0 + s + (ms / 1000.0)
        } else if timeParts.count == 2,
                  let m = Double(timeParts[0]),
                  let s = Double(timeParts[1]) {
            return m * 60.0 + s + (ms / 1000.0)
        }
        return nil
    }

    /// 格式化开始时间日期。
    public static func formatDate(_ date: Date, timeZone: TimeZone, locale: Locale, format: String) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = timeZone
        formatter.locale = locale
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}
