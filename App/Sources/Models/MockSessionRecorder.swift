import Foundation
import ScribeCore

/// 测试用 Mock 会话记录器。
public final class MockSessionRecorder: SessionRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var _activeSession: SessionRecord?
    private var _recordedSegments: [Segment] = []
    private var _endedAt: Date?
    private var _beginCount: Int = 0
    private var _endCount: Int = 0

    public var activeSession: SessionRecord? {
        lock.withLock { _activeSession }
    }

    public var recordedSegments: [Segment] {
        lock.withLock { _recordedSegments }
    }

    public var endedAt: Date? {
        lock.withLock { _endedAt }
    }

    public var beginCount: Int {
        lock.withLock { _beginCount }
    }

    public var endCount: Int {
        lock.withLock { _endCount }
    }

    public init() {}

    public func begin(session: SessionRecord) async throws {
        lock.withLock {
            _beginCount += 1
            _activeSession = session
        }
    }

    public func record(_ segment: Segment) async {
        guard segment.isFinal else { return }
        lock.withLock {
            _recordedSegments.append(segment)
        }
    }

    public func end(endedAt: Date = Date()) async {
        lock.withLock {
            _endCount += 1
            _endedAt = endedAt
        }
    }
}
