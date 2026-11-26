import AppKit
import Foundation
import os

/// 应用启动与退出生命周期监听事件（任务 A-4）。
struct AppLifecycleEvent: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case launched
        case terminated
    }

    let kind: Kind
    let bundleIdentifier: String?
}

/// 应用生命周期监听协议（包内内部协议，用于解耦与测试）。
protocol AppLifecycleMonitoring: AnyObject, Sendable {
    /// 目标应用启动或退出事件流。
    var appChanges: AsyncStream<AppLifecycleEvent> { get }
    /// 开始监听。
    func startMonitoring()
    /// 停止监听并结束流。
    func stopMonitoring()
}

/// 基于 `NSWorkspace.shared.notificationCenter` 的应用启动/退出监听器。
final class WorkspaceAppLifecycleMonitor: AppLifecycleMonitoring, @unchecked Sendable {
    let appChanges: AsyncStream<AppLifecycleEvent>
    private let continuation: AsyncStream<AppLifecycleEvent>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: (isMonitoring: false, tokens: [NSObjectProtocol]()))

    init() {
        (appChanges, continuation) = AsyncStream.makeStream(
            of: AppLifecycleEvent.self,
            bufferingPolicy: .bufferingNewest(64)
        )
    }

    func startMonitoring() {
        state.withLock { s in
            guard !s.isMonitoring else { return }
            s.isMonitoring = true

            let center = NSWorkspace.shared.notificationCenter
            let continuation = self.continuation

            let launchToken = center.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: nil
            ) { notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                continuation.yield(AppLifecycleEvent(kind: .launched, bundleIdentifier: app?.bundleIdentifier))
            }

            let terminateToken = center.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: nil
            ) { notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                continuation.yield(AppLifecycleEvent(kind: .terminated, bundleIdentifier: app?.bundleIdentifier))
            }

            s.tokens = [launchToken, terminateToken]
        }
    }

    func stopMonitoring() {
        let tokensToRemove = state.withLock { s -> [NSObjectProtocol] in
            guard s.isMonitoring else { return [] }
            s.isMonitoring = false
            let tokens = s.tokens
            s.tokens = []
            return tokens
        }
        guard !tokensToRemove.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for token in tokensToRemove {
            center.removeObserver(token)
        }
        continuation.finish()
    }

    deinit {
        stopMonitoring()
    }
}
