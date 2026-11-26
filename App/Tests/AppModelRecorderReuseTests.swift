import Foundation
@testable import Scribe
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import XCTest

/// KI-6：同一个 AppModel 连续多次录制，每次都完整落盘；begin 失败时有提示。
private final class RoundCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

@MainActor
final class AppModelRecorderReuseTests: XCTestCase {
    private func waitFor(_ timeout: TimeInterval = 6.0, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out after \(timeout)s")
    }

    private func makeModel(recorder: MockSessionRecorder, round: Int) -> AppModel {
        AppModel(
            sessionManagerFactory: {
                let seg = Segment(speaker: .remote, start: 0, end: 1, text: "第\(round)次", isFinal: true)
                let capture = MockCaptureService(script: [.remote(.silence(frames: 1600, hostTime: 100))])
                let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
                let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote), script: [seg])
                return SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            subtitleViewModel: SubtitleViewModel(maxSegmentsCount: 20),
            sessionRecorder: recorder
        )
    }

    func testThreeConsecutiveRecordingsEachPersisted() async throws {
        let recorder = MockSessionRecorder()
        // 同一个 AppModel 与同一个 recorder；每轮通过工厂取得新的 SessionManager
        let counter = RoundCounter()
        let model = AppModel(
            sessionManagerFactory: {
                let round = counter.next()
                let seg = Segment(speaker: .remote, start: 0, end: 1, text: "第\(round)次", isFinal: true)
                let capture = MockCaptureService(script: [.remote(.silence(frames: 1600, hostTime: 100))])
                let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
                let remote = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .remote), script: [seg])
                return SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
            },
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            subtitleViewModel: SubtitleViewModel(maxSegmentsCount: 20),
            sessionRecorder: recorder
        )

        for i in 1...3 {
            await model.start()
            try await waitFor { model.sessionState == .recording }
            try await waitFor { recorder.sessions.count == i && recorder.sessions[i - 1].segments.count == 1 }
            await model.stop()
            try await waitFor { model.sessionState == .idle }
            await model.waitForPendingPersistence()
            XCTAssertTrue(recorder.sessions[i - 1].ended, "第 \(i) 次会话应已 end")
            XCTAssertNil(model.persistenceWarning)
        }

        let s = recorder.sessions
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(Set(s.map { $0.session.id }).count, 3, "每次录制应是新的会话")
        XCTAssertEqual(s.map { $0.segments.first?.text }, ["第1次", "第2次", "第3次"])
    }

    func testBeginFailureShowsWarningButTranscriptionContinues() async throws {
        let recorder = MockSessionRecorder()
        recorder.failBegin = true
        let model = makeModel(recorder: recorder, round: 1)

        await model.start()
        try await waitFor { model.sessionState == .recording }
        try await waitFor { model.persistenceWarning != nil }
        try await waitFor { !model.recentSegments.isEmpty }
        await model.stop()
    }
}
