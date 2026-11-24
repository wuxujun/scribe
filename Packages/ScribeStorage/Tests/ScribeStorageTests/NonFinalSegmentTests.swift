import XCTest
import GRDB
import ScribeCore
@testable import ScribeStorage

final class NonFinalSegmentTests: XCTestCase {
    var db: ScribeDatabase!
    var session: SessionRecord!

    override func setUpWithError() throws {
        db = try ScribeDatabase.inMemory()
        session = SessionRecord(title: "测试非 final 拒绝", startedAt: Date(), engine: .whisper)
        try db.repository.insertSession(session)
    }

    func testSaveSingleNonFinalSegmentIsRejected() throws {
        let nonFinal = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.0,
            end: 1.0,
            text: "正在说话...",
            isFinal: false
        )

        XCTAssertThrowsError(try db.repository.saveSegment(nonFinal, forSession: session.id)) { error in
            guard let storageError = error as? StorageError else {
                XCTFail("Expected StorageError, got \(error)")
                return
            }
            XCTAssertEqual(storageError, .nonFinalSegmentRejected(nonFinal.id))
        }

        // 验证数据库中未写入该记录
        let fetched = try db.repository.fetchSegment(id: nonFinal.id)
        XCTAssertNil(fetched)
    }

    func testSaveBatchContainingNonFinalSegmentIsRejectedAndRolledBack() throws {
        let seg1 = Segment(speaker: .me, start: 0.0, end: 1.0, text: "已确定第一句", isFinal: true)
        let nonFinal = Segment(speaker: .remote, start: 1.0, end: 2.0, text: "草稿进行中", isFinal: false)
        let seg3 = Segment(speaker: .me, start: 2.0, end: 3.0, text: "已确定第三句", isFinal: true)

        XCTAssertThrowsError(try db.repository.saveSegments([seg1, nonFinal, seg3], forSession: session.id)) { error in
            guard let storageError = error as? StorageError else {
                XCTFail("Expected StorageError, got \(error)")
                return
            }
            XCTAssertEqual(storageError, .nonFinalSegmentRejected(nonFinal.id))
        }

        // 验证整个批次都被回滚，没有任何记录被写入
        let allSegments = try db.repository.fetchSegments(forSession: session.id)
        XCTAssertTrue(allSegments.isEmpty)
    }
}
