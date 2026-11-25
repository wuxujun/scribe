import Foundation

/// 测试专用时钟（手动推进，无真实 sleep）。
public final class TestClock: Clock, @unchecked Sendable {
    public typealias Duration = Swift.Duration

    public struct Instant: InstantProtocol, Sendable, Comparable, Hashable {
        public var offset: Duration

        public init(offset: Duration = .zero) {
            self.offset = offset
        }

        public func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        public func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        public static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    private struct Waiter {
        let id: UUID
        let deadline: Instant
        let continuation: UnsafeContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var _now: Instant
    private var waiters: [Waiter] = []

    public init(start: Instant = Instant()) {
        self._now = start
    }

    public var now: Instant {
        lock.withLock { _now }
    }

    public var minimumResolution: Duration {
        .zero
    }

    public func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
        try Task.checkCancellation()

        let shouldWakeImmediately = lock.withLock { () -> Bool in
            if _now >= deadline {
                return true
            }
            return false
        }
        if shouldWakeImmediately {
            return
        }

        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<Void, Error>) in
                lock.withLock {
                    if _now >= deadline {
                        continuation.resume()
                    } else {
                        waiters.append(Waiter(id: waiterId, deadline: deadline, continuation: continuation))
                    }
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if let index = self.waiters.firstIndex(where: { $0.id == waiterId }) {
                let waiter = self.waiters.remove(at: index)
                self.lock.unlock()
                waiter.continuation.resume(throwing: CancellationError())
            } else {
                self.lock.unlock()
            }
        }
    }

    /// 手动向前推进测试时钟。
    /// - Parameter duration: 推进的时间跨度。
    public func advance(by duration: Duration) {
        lock.lock()
        _now = _now.advanced(by: duration)
        let currentNow = _now
        var readyWaiters: [UnsafeContinuation<Void, Error>] = []
        var remainingWaiters: [Waiter] = []

        for waiter in waiters {
            if waiter.deadline <= currentNow {
                readyWaiters.append(waiter.continuation)
            } else {
                remainingWaiters.append(waiter)
            }
        }
        waiters = remainingWaiters
        lock.unlock()

        for continuation in readyWaiters {
            continuation.resume()
        }
    }
}
