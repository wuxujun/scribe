import XCTest
@testable import ScribeCore

final class ModelTests: XCTestCase {
    func testSegmentCodableRoundTrip() throws {
        let s = Segment(speaker: .me, start: 1, end: 2, text: "会议纪要", confidence: 0.5)
        let d = try JSONDecoder().decode(Segment.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(d, s)
    }

    func testASRConfigDefaults() {
        let c = ASRConfig(engine: .whisper, speaker: .me)
        XCTAssertEqual(c.locale.identifier, "zh-CN")
        XCTAssertTrue(c.hotwords.isEmpty)
    }

    func testSessionRecordCodable() throws {
        let r = SessionRecord(title: "周会", startedAt: Date(timeIntervalSince1970: 1_000), engine: .whisper)
        XCTAssertFalse(r.isFinished)
        let d = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(d, r)
    }

    func testPermissionStatus() {
        XCTAssertTrue(PermissionStatus(screenRecording: .granted, microphone: .granted).isFullyGranted)
        XCTAssertFalse(PermissionStatus(screenRecording: .denied, microphone: .granted).isFullyGranted)
    }
}
