import XCTest
import AVFoundation
import CoreMedia
import ScreenCaptureKit
import os
import ScribeCore
@testable import ScribeCapture

final class MockShareableApplicationProvider: ShareableApplicationProviding, @unchecked Sendable {
    private let appsLock = OSAllocatedUnfairLock(initialState: [ShareableApplication]())

    init(applications: [ShareableApplication] = []) {
        appsLock.withLock { $0 = applications }
    }

    func setApplications(_ applications: [ShareableApplication]) {
        appsLock.withLock { $0 = applications }
    }

    func runningApplications(includeIcons: Bool) async throws -> [ShareableApplication] {
        appsLock.withLock { $0 }
    }
}

final class MockAppLifecycleMonitor: AppLifecycleMonitoring, @unchecked Sendable {
    let appChanges: AsyncStream<AppLifecycleEvent>
    private let continuation: AsyncStream<AppLifecycleEvent>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: (isMonitoring: false, startCount: 0, stopCount: 0))

    init() {
        (appChanges, continuation) = AsyncStream.makeStream(
            of: AppLifecycleEvent.self,
            bufferingPolicy: .bufferingNewest(64)
        )
    }

    var isMonitoring: Bool { state.withLock { $0.isMonitoring } }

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

    func trigger(_ kind: AppLifecycleEvent.Kind, bundleIdentifier: String?) {
        continuation.yield(AppLifecycleEvent(kind: kind, bundleIdentifier: bundleIdentifier))
    }
}

final class AppFilterTests: XCTestCase {
    private struct GrantedPermissions: CapturePermissionChecking {
        func screenRecordingState() -> PermissionState { .granted }
        func microphoneState() -> PermissionState { .granted }
        func requestMicrophoneAccess() async -> Bool { true }
    }

    func testMeetingPresetsContainExpectedApps() {
        let presets = ScreenCaptureKitCapture.meetingAppPresets
        let names = Set(presets.map(\.name))
        XCTAssertTrue(names.contains("腾讯会议"))
        XCTAssertTrue(names.contains("Zoom"))
        XCTAssertTrue(names.contains("Microsoft Teams"))
        XCTAssertTrue(names.contains("飞书 / Lark"))
        XCTAssertTrue(names.contains("钉钉"))
        XCTAssertTrue(names.contains("Google Chrome"))
        XCTAssertTrue(names.contains("Safari"))
        for preset in presets {
            XCTAssertFalse(preset.bundleIDs.isEmpty, "preset \(preset.name) should have bundle IDs")
        }
    }

    func testStartWithAppsFilterPassesFilterAndMatchesRunningApps() async throws {
        let appProvider = MockShareableApplicationProvider(applications: [
            ShareableApplication(bundleIdentifier: "com.google.Chrome", applicationName: "Google Chrome", processID: 101),
            ShareableApplication(bundleIdentifier: "com.apple.Music", applicationName: "Music", processID: 102),
        ])
        let appMonitor = MockAppLifecycleMonitor()
        let capturedFilters = OSAllocatedUnfairLock(initialState: [CaptureFilter]())

        let capture = ScreenCaptureKitCapture(
            permissions: GrantedPermissions(),
            deviceMonitor: MockDeviceMonitor(),
            applicationProvider: appProvider,
            appLifecycleMonitor: appMonitor,
            streamFactory: { filter, _ in
                capturedFilters.withLock { $0.append(filter) }
                return MockSCStream()
            }
        )

        let targetFilter = CaptureFilter.apps(bundleIDs: ["com.google.Chrome", "us.zoom.xos"])
        try await capture.start(filter: targetFilter)

        XCTAssertEqual(capturedFilters.withLock { $0 }, [targetFilter])
        XCTAssertEqual(capture.matchedBundleIDsForTesting, ["com.google.Chrome"])
        XCTAssertTrue(appMonitor.isMonitoring)

        await capture.stop()
        XCTAssertFalse(appMonitor.isMonitoring)
    }

    func testStartWithNoTargetAppsRunningDoesNotThrowAndEmitsStatusEvent() async throws {
        let appProvider = MockShareableApplicationProvider(applications: [
            ShareableApplication(bundleIdentifier: "com.apple.Music", applicationName: "Music", processID: 102),
        ])
        let appMonitor = MockAppLifecycleMonitor()
        let createdStreams = OSAllocatedUnfairLock(initialState: [MockSCStream]())

        let capture = ScreenCaptureKitCapture(
            permissions: GrantedPermissions(),
            deviceMonitor: MockDeviceMonitor(),
            applicationProvider: appProvider,
            appLifecycleMonitor: appMonitor,
            streamFactory: { _, _ in
                let stream = MockSCStream()
                createdStreams.withLock { $0.append(stream) }
                return stream
            }
        )

        let targetBundleIDs = ["com.google.Chrome"]
        try await capture.start(filter: .apps(bundleIDs: targetBundleIDs))

        XCTAssertEqual(capture.matchedBundleIDsForTesting, [])
        XCTAssertEqual(createdStreams.withLock { $0.count }, 1)
        XCTAssertTrue(createdStreams.withLock { $0[0].isStarted })

        await capture.stop()

        var receivedEvents: [CaptureEvent] = []
        for await event in capture.events {
            receivedEvents.append(event)
        }
        XCTAssertTrue(
            receivedEvents.contains(.error(ScreenCaptureKitCapture.noTargetAppsRunningError(bundleIDs: targetBundleIDs))),
            "未检测到目标应用时应发出可识别状态事件"
        )
    }

    func testTargetAppLaunchAndTerminateTriggerDebouncedRebuild() async throws {
        let appProvider = MockShareableApplicationProvider(applications: [])
        let appMonitor = MockAppLifecycleMonitor()
        let config = ScreenCaptureKitCapture.Configuration(deviceChangeDebounceInterval: .milliseconds(40))
        let createdStreams = OSAllocatedUnfairLock(initialState: [MockSCStream]())

        let capture = ScreenCaptureKitCapture(
            configuration: config,
            permissions: GrantedPermissions(),
            deviceMonitor: MockDeviceMonitor(),
            applicationProvider: appProvider,
            appLifecycleMonitor: appMonitor,
            streamFactory: { _, _ in
                let stream = MockSCStream()
                createdStreams.withLock { $0.append(stream) }
                return stream
            }
        )

        let targetBundleIDs = ["com.google.Chrome"]
        try await capture.start(filter: .apps(bundleIDs: targetBundleIDs))
        XCTAssertEqual(capture.matchedBundleIDsForTesting, [])
        XCTAssertEqual(createdStreams.withLock { $0.count }, 1)

        // 1. 无关应用启动不应触发重建
        appMonitor.trigger(.launched, bundleIdentifier: "com.apple.calculator")
        try? await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(createdStreams.withLock { $0.count }, 1, "无关应用启动不应重建流")

        // 2. 目标应用启动应触发重建并更新匹配列表
        appProvider.setApplications([
            ShareableApplication(bundleIdentifier: "com.google.Chrome", applicationName: "Google Chrome", processID: 201),
        ])
        appMonitor.trigger(.launched, bundleIdentifier: "com.google.Chrome")
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(createdStreams.withLock { $0.count }, 2, "目标应用启动应触发流重建")
        XCTAssertEqual(capture.matchedBundleIDsForTesting, ["com.google.Chrome"])

        // 3. 目标应用退出应触发重建并回到静音状态（不抛错）
        appProvider.setApplications([])
        appMonitor.trigger(.terminated, bundleIdentifier: "com.google.Chrome")
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(createdStreams.withLock { $0.count }, 3, "目标应用退出应触发流重建")
        XCTAssertEqual(capture.matchedBundleIDsForTesting, [])

        await capture.stop()

        var receivedEvents: [CaptureEvent] = []
        for await event in capture.events {
            receivedEvents.append(event)
        }
        let deviceChangedCount = receivedEvents.filter { $0 == .deviceChanged }.count
        XCTAssertEqual(deviceChangedCount, 2, "启动和退出各应发出一次 deviceChanged")
        XCTAssertTrue(
            receivedEvents.contains(.error(ScreenCaptureKitCapture.noTargetAppsRunningError(bundleIDs: targetBundleIDs)))
        )
    }
}
