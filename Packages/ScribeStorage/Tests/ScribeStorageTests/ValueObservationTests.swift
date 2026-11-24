import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class ValueObservationTests: XCTestCase {
    var db: ScribeDatabase!

    override func setUpWithError() throws {
        db = try ScribeDatabase.inMemory()
    }

    func testObserveSessionsStream() async throws {
        let stream = db.repository.observeSessionsStream()
        var iterator = stream.makeAsyncIterator()

        // 初始值为空
        let initial = await iterator.next()
        XCTAssertEqual(initial, [])

        // 插入一个新会话
        let session = SessionRecord(title: "观察者会话", startedAt: Date(), engine: .whisper)
        try db.repository.insertSession(session)

        let updated = await iterator.next()
        XCTAssertEqual(updated?.count, 1)
        XCTAssertEqual(updated?.first?.id, session.id)

        // 插入第二个会话
        let session2 = SessionRecord(title: "第二个观察者会话", startedAt: Date().addingTimeInterval(10), engine: .appleSpeech)
        try db.repository.insertSession(session2)

        let updated2 = await iterator.next()
        XCTAssertEqual(updated2?.count, 2)
    }

    func testObserveSegmentsStream() async throws {
        let session = SessionRecord(title: "片段流观察测试", startedAt: Date(), engine: .whisper)
        try db.repository.insertSession(session)

        let stream = db.repository.observeSegmentsStream(forSession: session.id)
        var iterator = stream.makeAsyncIterator()

        // 初始为空
        let initial = await iterator.next()
        XCTAssertEqual(initial, [])

        // 保存一个片段
        let seg1 = Segment(speaker: .me, start: 1.0, end: 2.0, text: "你好", isFinal: true)
        try db.repository.saveSegment(seg1, forSession: session.id)

        let updated1 = await iterator.next()
        XCTAssertEqual(updated1?.count, 1)
        XCTAssertEqual(updated1?.first?.id, seg1.id)

        // 保存第二个片段
        let seg2 = Segment(speaker: .remote, start: 2.0, end: 3.0, text: "早上好", isFinal: true)
        try db.repository.saveSegment(seg2, forSession: session.id)

        let updated2 = await iterator.next()
        XCTAssertEqual(updated2?.count, 2)
        XCTAssertEqual(updated2?[0].id, seg1.id)
        XCTAssertEqual(updated2?[1].id, seg2.id)
    }
}
