import Foundation
import ScribeCore

/// 测试用 Mock 会话记录器。
public final class MockSessionRecorder: SessionRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var _activeSession: SessionRecord?
    private var _recordedSegments: [Segment] = []
    private var _deletedSegmentIDs: [UUID] = []
    private var _endedAt: Date?
    private var _lastEndedAudioPath: String?
    private var _beginCount: Int = 0
    private var _endCount: Int = 0
    private var _sessions: [(session: SessionRecord, segments: [Segment], ended: Bool)] = []
    /// 为 true 时 begin 抛出错误（用于测试落盘失败提示，KI-6）。
    public var failBegin: Bool = false

    public var activeSession: SessionRecord? {
        lock.withLock { _activeSession }
    }

    public var recordedSegments: [Segment] {
        lock.withLock { _recordedSegments }
    }

    public var deletedSegmentIDs: [UUID] {
        lock.withLock { _deletedSegmentIDs }
    }

    public var endedAt: Date? {
        lock.withLock { _endedAt }
    }

    public var lastEndedAudioPath: String? {
        lock.withLock { _lastEndedAudioPath }
    }

    public var beginCount: Int {
        lock.withLock { _beginCount }
    }

    public var endCount: Int {
        lock.withLock { _endCount }
    }

    /// 每个会话的记录：会话、该会话期间收到的 final 片段、是否已 end。
    public var sessions: [(session: SessionRecord, segments: [Segment], ended: Bool)] {
        lock.withLock { _sessions }
    }

    public init() {}

    struct BeginFailure: Error, LocalizedError {
        var errorDescription: String? { "mock begin failure" }
    }

    public func begin(session: SessionRecord) async throws {
        if failBegin { throw BeginFailure() }
        lock.withLock {
            _beginCount += 1
            _activeSession = session
            _sessions.append((session, [], false))
        }
    }

    public func record(_ segment: Segment) async {
        guard segment.isFinal else { return }
        lock.withLock {
            _recordedSegments.append(segment)
            if let last = _sessions.indices.last, !_sessions[last].ended {
                _sessions[last].segments.append(segment)
            }
        }
    }

    public func deleteSegment(id: UUID) async {
        lock.withLock {
            _deletedSegmentIDs.append(id)
            _recordedSegments.removeAll { $0.id == id }
            for idx in _sessions.indices {
                _sessions[idx].segments.removeAll { $0.id == id }
            }
        }
    }

    public func end(endedAt: Date = Date(), audioPath: String? = nil) async {
        lock.withLock {
            _endCount += 1
            _endedAt = endedAt
            _lastEndedAudioPath = audioPath
            if let audioPath {
                _activeSession?.audioPath = audioPath
            }
            if let last = _sessions.indices.last {
                _sessions[last].ended = true
                _sessions[last].session.endedAt = endedAt
                if let audioPath {
                    _sessions[last].session.audioPath = audioPath
                }
            }
        }
    }
}
