import XCTest
import ScreenCaptureKit
import os
import ScribeCore
@testable import ScribeCapture

/// 测试用 Mock 设备监听器。
final class MockDeviceMonitor: AudioDeviceMonitoring, @unchecked Sendable {
    public let deviceChanges: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: (isMonitoring: false, startCount: 0, stopCount: 0))

    init() {
        (deviceChanges, continuation) = AsyncStream.makeStream(of: Void.self)
    }

    var isMonitoring: Bool { state.withLock { $0.isMonitoring } }
    var startCount: Int { state.withLock { $0.startCount } }
    var stopCount: Int { state.withLock { $0.stopCount } }

    func startMonitoring() {
        state.withLock {
            $0.isMonitoring = true
            $0.startCount += 1
        }
    }

    func stopMonitoring() {
        state.withLock {
            $0.isMonitoring = false
            $0.stopCount += 1
        }
        continuation.finish()
    }

    func triggerChange() {
        continuation.yield(())
    }
}

/// 测试用 Mock SCStream 控制器。
final class MockSCStream: SCStreamControlling, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (isStarted: false, startCount: 0, stopCount: 0))

    var isStarted: Bool { state.withLock { $0.isStarted } }
    var startCount: Int { state.withLock { $0.startCount } }
    var stopCount: Int { state.withLock { $0.stopCount } }

    func addStreamOutput(_ output: SCStreamOutput, type: SCStreamOutputType, sampleHandlerQueue: DispatchQueue?) throws {}

    func startCapture() async throws {
        state.withLock {
            $0.isStarted = true
            $0.startCount += 1
        }
    }

    func stopCapture() async throws {
        state.withLock {
            $0.isStarted = false
            $0.stopCount += 1
        }
    }
}

final class DeviceMonitoringTests: XCTestCase {

    // MARK: CoreAudio 硬件监听器测试

    func testCoreAudioDeviceMonitorLifecycle() {
        let monitor = CoreAudioDeviceMonitor()
        monitor.startMonitoring()
        // 重复调用 start 幂等
        monitor.startMonitoring()
        monitor.stopMonitoring()
        // 重复调用 stop 幂等
        monitor.stopMonitoring()
    }

    // MARK: 防抖器测试

    func testDebouncerExecutesOnlyLastAction() async {
        let debouncer = Debouncer(interval: .milliseconds(50))
        let executedIndices = OSAllocatedUnfairLock(initialState: [Int]())

        // 在同一同步块内连续触发 5 次（不 sleep），前 4 次应在防抖窗口内被立即取消
        for i in 1...5 {
            debouncer.debounce {
                executedIndices.withLock { $0.append(i) }
            }
        }

        // 等待最后一次动作执行（轮询至多 2 秒），再稍等确认没有多余动作
        let didRun = await waitUntil(timeout: .seconds(2)) {
            !executedIndices.withLock { $0 }.isEmpty
        }
        XCTAssertTrue(didRun, "防抖动作应在超时前执行")
        try? await Task.sleep(for: .milliseconds(50))

        let results = executedIndices.withLock { $0 }
        XCTAssertEqual(results, [5], "连续触发应只执行最后一次触发的动作")
    }

    func testDebouncerExecutesEachActionWhenIntervalExceedsWindow() async {
        let debouncer = Debouncer(interval: .milliseconds(20))
        let executedIndices = OSAllocatedUnfairLock(initialState: [Int]())

        // 每次触发后等待动作执行完成（即间隔必然大于防抖窗口），再触发下一次
        for i in 1...3 {
            debouncer.debounce {
                executedIndices.withLock { $0.append(i) }
            }
            let didRun = await waitUntil(timeout: .seconds(2)) {
                executedIndices.withLock { $0 }.count == i
            }
            XCTAssertTrue(didRun, "第 \(i) 次防抖动作应在超时前执行")
        }

        let results = executedIndices.withLock { $0 }
        XCTAssertEqual(results, [1, 2, 3], "触发间隔大于防抖窗口时，每次动作都应执行")
    }

    func testDebouncerCancelPreventsExecution() async {
        let debouncer = Debouncer(interval: .milliseconds(50))
        let didExecute = OSAllocatedUnfairLock(initialState: false)

        debouncer.debounce {
            didExecute.withLock { $0 = true }
        }
        // 同步取消，避免受调度延迟影响
        debouncer.cancel()

        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(didExecute.withLock { $0 }, "cancel 应阻止动作执行")
    }

    // MARK: 热插拔自动重建集成测试

    struct GrantedPermissions: CapturePermissionChecking {
        func screenRecordingState() -> PermissionState { .granted }
        func microphoneState() -> PermissionState { .granted }
        func requestMicrophoneAccess() async -> Bool { true }
    }

    func testDeviceChangeTriggersDebouncedRebuildAndEmitsEvent() async throws {
        let mockMonitor = MockDeviceMonitor()
        let config = ScreenCaptureKitCapture.Configuration(
            deviceChangeDebounceInterval: .milliseconds(50)
        )

        let createdStreams = OSAllocatedUnfairLock(initialState: [MockSCStream]())

        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: GrantedPermissions(),
            deviceMonitor: mockMonitor,
            streamFactory: { filter, capture in
                let stream = MockSCStream()
                createdStreams.withLock { $0.append(stream) }
                return stream
            }
        )

        try await capture.start(filter: .allSystemAudio)
        XCTAssertTrue(mockMonitor.isMonitoring)
        XCTAssertEqual(createdStreams.withLock { $0.count }, 1, "初次 start 会创建一次 stream")
        let firstStream = createdStreams.withLock { $0[0] }
        XCTAssertTrue(firstStream.isStarted)

        // 监听 events 流中的 deviceChanged
        let eventTask = Task.detached { () -> [CaptureEvent] in
            var received: [CaptureEvent] = []
            for await event in capture.events {
                received.append(event)
                if event == .deviceChanged {
                    break
                }
            }
            return received
        }

        // 连续触发 3 次设备变更（不 sleep），确保在防抖窗口内合并
        for _ in 1...3 {
            mockMonitor.triggerChange()
        }

        // 等待收到 deviceChanged 事件（即重建已完成）
        let events = await eventTask.value
        XCTAssertTrue(events.contains(.deviceChanged))

        let streams = createdStreams.withLock { $0 }
        XCTAssertEqual(streams.count, 2, "连续 3 次变更应防抖合并为 1 次重建")

        // 验证旧 stream 已被停止，新 stream 已启动
        XCTAssertFalse(streams[0].isStarted, "旧 stream 应被停止")
        XCTAssertEqual(streams[0].stopCount, 1)
        XCTAssertTrue(streams[1].isStarted, "新 stream 应已启动")
        XCTAssertEqual(streams[1].startCount, 1)

        // 停止捕获
        await capture.stop()
        XCTAssertFalse(mockMonitor.isMonitoring)
        XCTAssertFalse(streams[1].isStarted, "最新 stream 应在 stop 时停止")
    }

    func testDeviceChangeIgnoredWhenNotRunning() async throws {
        let mockMonitor = MockDeviceMonitor()
        let config = ScreenCaptureKitCapture.Configuration(
            deviceChangeDebounceInterval: .milliseconds(50)
        )
        let rebuildCount = OSAllocatedUnfairLock(initialState: 0)

        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: GrantedPermissions(),
            deviceMonitor: mockMonitor,
            streamFactory: { filter, capture in
                rebuildCount.withLock { $0 += 1 }
                return MockSCStream()
            }
        )

        // 未调用 start 前触发变更
        mockMonitor.triggerChange()
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(rebuildCount.withLock { $0 }, 0, "未启动时不应执行重建")

        // 启动后 stop，再触发变更
        try await capture.start(filter: .allSystemAudio)
        XCTAssertEqual(rebuildCount.withLock { $0 }, 1)
        await capture.stop()

        mockMonitor.triggerChange()
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(rebuildCount.withLock { $0 }, 1, "停止后不应执行重建")
    }
}
