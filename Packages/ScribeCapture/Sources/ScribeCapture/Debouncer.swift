import Foundation
import os

/// 异步任务防抖器（任务 A-1）。
///
/// 在指定时间窗口内被多次触发时，前序等待任务会被取消，只有最后一次触发在静默 `interval` 后被执行。
final class Debouncer: @unchecked Sendable {
    private let interval: Duration
    private let lock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    /// - Parameter interval: 防抖静默时长，默认 500 毫秒。
    init(interval: Duration = .milliseconds(500)) {
        self.interval = interval
    }

    /// 触发防抖动作。
    /// - Parameter action: 防抖静默期满后执行的异步闭包。
    func debounce(action: @escaping @Sendable () async -> Void) {
        lock.withLock { currentTask in
            currentTask?.cancel()
            currentTask = Task.detached(priority: .userInitiated) { [interval] in
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await action()
            }
        }
    }

    /// 取消正在等待中的防抖动作。
    func cancel() {
        lock.withLock { currentTask in
            currentTask?.cancel()
            currentTask = nil
        }
    }
}
