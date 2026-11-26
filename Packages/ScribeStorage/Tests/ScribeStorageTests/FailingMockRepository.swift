import Foundation
import ScribeCore
@testable import ScribeStorage

/// 包装真实仓储的可注入故障测试 Mock 仓储。
public final class FailingMockRepository: ScribeRepository, @unchecked Sendable {
    public let underlying: ScribeRepository
    private let lock = NSLock()
    private var _shouldFailSegmentWrites: Bool = false

    public var shouldFailSegmentWrites: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _shouldFailSegmentWrites
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _shouldFailSegmentWrites = newValue
        }
    }

    public init(underlying: ScribeRepository) {
        self.underlying = underlying
    }

    public func insertSession(_ session: SessionRecord) throws {
        try underlying.insertSession(session)
    }

    public func updateSession(_ session: SessionRecord) throws {
        try underlying.updateSession(session)
    }

    public func saveSession(_ session: SessionRecord) throws {
        try underlying.saveSession(session)
    }

    public func deleteSession(id: UUID) throws {
        try underlying.deleteSession(id: id)
    }

    public func fetchSession(id: UUID) throws -> SessionRecord? {
        try underlying.fetchSession(id: id)
    }

    public func fetchAllSessions() throws -> [SessionRecord] {
        try underlying.fetchAllSessions()
    }

    public func saveSegment(_ segment: Segment, forSession sessionId: UUID) throws {
        if shouldFailSegmentWrites {
            throw StorageError.invalidData("Simulated disk write failure")
        }
        try underlying.saveSegment(segment, forSession: sessionId)
    }

    public func saveSegments(_ segments: [Segment], forSession sessionId: UUID) throws {
        if shouldFailSegmentWrites {
            throw StorageError.invalidData("Simulated disk write failure")
        }
        try underlying.saveSegments(segments, forSession: sessionId)
    }

    public func deleteSegment(id: UUID) throws {
        try underlying.deleteSegment(id: id)
    }

    public func deleteSegments(forSession sessionId: UUID) throws {
        try underlying.deleteSegments(forSession: sessionId)
    }

    public func fetchSegment(id: UUID) throws -> Segment? {
        try underlying.fetchSegment(id: id)
    }

    public func fetchStoredSegment(id: UUID) throws -> StoredSegment? {
        try underlying.fetchStoredSegment(id: id)
    }

    public func fetchSegments(forSession sessionId: UUID) throws -> [Segment] {
        try underlying.fetchSegments(forSession: sessionId)
    }

    public func fetchStoredSegments(forSession sessionId: UUID) throws -> [StoredSegment] {
        try underlying.fetchStoredSegments(forSession: sessionId)
    }

    public func fetchHotwords() throws -> [HotwordRecord] {
        try underlying.fetchHotwords()
    }

    public func saveHotword(_ hotword: HotwordRecord) throws -> HotwordRecord {
        try underlying.saveHotword(hotword)
    }

    public func deleteHotword(id: Int64) throws {
        try underlying.deleteHotword(id: id)
    }

    public func deleteHotword(word: String) throws {
        try underlying.deleteHotword(word: word)
    }

    public func settingValue(forKey key: String) throws -> String? {
        try underlying.settingValue(forKey: key)
    }

    public func setSettingValue(_ value: String?, forKey key: String) throws {
        try underlying.setSettingValue(value, forKey: key)
    }

    public func observeSessionsStream() -> AsyncStream<[SessionRecord]> {
        underlying.observeSessionsStream()
    }

    public func observeSegmentsStream(forSession sessionId: UUID) -> AsyncStream<[Segment]> {
        underlying.observeSegmentsStream(forSession: sessionId)
    }

    public func insertSessionAsync(_ session: SessionRecord) async throws {
        try await underlying.insertSessionAsync(session)
    }

    public func updateSessionAsync(_ session: SessionRecord) async throws {
        try await underlying.updateSessionAsync(session)
    }

    public func saveSessionAsync(_ session: SessionRecord) async throws {
        try await underlying.saveSessionAsync(session)
    }

    public func deleteSessionAsync(id: UUID) async throws {
        try await underlying.deleteSessionAsync(id: id)
    }

    public func fetchSessionAsync(id: UUID) async throws -> SessionRecord? {
        try await underlying.fetchSessionAsync(id: id)
    }

    public func fetchAllSessionsAsync() async throws -> [SessionRecord] {
        try await underlying.fetchAllSessionsAsync()
    }

    public func saveSegmentAsync(_ segment: Segment, forSession sessionId: UUID) async throws {
        if shouldFailSegmentWrites {
            throw StorageError.invalidData("Simulated disk write failure")
        }
        try await underlying.saveSegmentAsync(segment, forSession: sessionId)
    }

    public func saveSegmentsAsync(_ segments: [Segment], forSession sessionId: UUID) async throws {
        if shouldFailSegmentWrites {
            throw StorageError.invalidData("Simulated disk write failure")
        }
        try await underlying.saveSegmentsAsync(segments, forSession: sessionId)
    }

    public func deleteSegmentAsync(id: UUID) async throws {
        try await underlying.deleteSegmentAsync(id: id)
    }

    public func fetchSegmentsAsync(forSession sessionId: UUID) async throws -> [Segment] {
        try await underlying.fetchSegmentsAsync(forSession: sessionId)
    }

    public func fetchUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> [UnfinishedSession] {
        try await underlying.fetchUnfinishedSessions(excluding: activeSessionId)
    }

    @discardableResult
    public func recover(sessionId: UUID) async throws -> SessionRecord {
        try await underlying.recover(sessionId: sessionId)
    }

    public func discard(sessionId: UUID) async throws {
        try await underlying.discard(sessionId: sessionId)
    }

    @discardableResult
    public func cleanupEmptyUnfinishedSessions(excluding activeSessionId: UUID?) async throws -> Int {
        try await underlying.cleanupEmptyUnfinishedSessions(excluding: activeSessionId)
    }
}
