import Foundation

/// 轮询等待直到条件成立或超时（默认 2 秒），避免测试依赖固定时长的 `Task.sleep`。
/// - Returns: 条件在超时前成立返回 `true`，超时返回 `false`。
@discardableResult
func waitUntil(
    timeout: Duration = .seconds(2),
    pollInterval: Duration = .milliseconds(5),
    condition: @Sendable () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition() {
        if clock.now >= deadline {
            return false
        }
        try? await Task.sleep(for: pollInterval)
    }
    return true
}
