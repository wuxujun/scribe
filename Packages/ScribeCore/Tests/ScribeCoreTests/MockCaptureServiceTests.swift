import XCTest
import ScribeCore
import ScribeCoreTesting

final class MockCaptureServiceTests: XCTestCase {
    private func collect<T>(_ s: AsyncStream<T>) async -> [T] {
        var out: [T] = []
        for await x in s { out.append(x) }
        return out
    }

    func testPushesScriptInOrder() async throws {
        let mock = MockCaptureService(script: [
            .remote(.silence(frames: 160, hostTime: 1)),
            .mic(.silence(frames: 160, hostTime: 2)),
            .remote(.silence(frames: 160, hostTime: 3)),
            .event(.deviceChanged),
        ])
        try await mock.start(filter: .apps(bundleIDs: ["us.zoom.xos"]))
        XCTAssertEqual(mock.lastFilter, .apps(bundleIDs: ["us.zoom.xos"]))
        await mock.stop()

        let remote = await collect(mock.remoteAudio).map(\.hostTime)
        let mic = await collect(mock.micAudio).map(\.hostTime)
        let events = await collect(mock.events)
        XCTAssertEqual(remote, [1, 3])
        XCTAssertEqual(mic, [2])
        XCTAssertEqual(events, [.deviceChanged])
        XCTAssertEqual(mock.state, .stopped)
    }

    func testPauseDropsBuffersButKeepsEvents() async throws {
        let mock = MockCaptureService()
        try await mock.start(filter: .allSystemAudio)
        await mock.pause()
        XCTAssertFalse(mock.push(.remote(.silence(frames: 10, hostTime: 10))))
        XCTAssertTrue(mock.push(.event(.error(.deviceUnavailable("x")))))
        try await mock.resume()
        XCTAssertTrue(mock.push(.remote(.silence(frames: 10, hostTime: 11))))
        await mock.stop()
        XCTAssertFalse(mock.push(.mic(.silence(frames: 10, hostTime: 12))))

        let remote = await collect(mock.remoteAudio).map(\.hostTime)
        XCTAssertEqual(remote, [11])
        let events = await collect(mock.events)
        XCTAssertEqual(events, [.error(.deviceUnavailable("x"))])
    }

    func testLevelsOnlyWhileRunning() async throws {
        let mock = MockCaptureService(script: [.levels(AudioLevels(remote: 0.5, mic: 0.1, hostTime: 1))])
        try await mock.start(filter: .allSystemAudio)
        await mock.pause()
        XCTAssertFalse(mock.push(.levels(AudioLevels(remote: 0.2, mic: 0.2, hostTime: 2))))
        try await mock.resume()
        XCTAssertTrue(mock.push(.levels(AudioLevels(remote: 0.3, mic: 0.0, hostTime: 3))))
        await mock.stop()
        let got = await collect(mock.levels).map(\.hostTime)
        XCTAssertEqual(got, [1, 3])
    }

    func testStartErrorIsThrown() async {
        let mock = MockCaptureService(startError: .permissionDenied(.screenRecording))
        do {
            try await mock.start(filter: .allSystemAudio)
            XCTFail("expected error")
        } catch let e as ScribeError {
            XCTAssertEqual(e, .permissionDenied(.screenRecording))
        } catch { XCTFail("unexpected \(error)") }
        XCTAssertEqual(mock.state, .idle)
    }

    func testResumeAfterStopThrows() async throws {
        let mock = MockCaptureService()
        try await mock.start(filter: .allSystemAudio)
        await mock.stop()
        do { try await mock.resume(); XCTFail("expected error") } catch {}
    }
}
