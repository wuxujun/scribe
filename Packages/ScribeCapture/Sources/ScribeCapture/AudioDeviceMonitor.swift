import CoreAudio
import Foundation
import os

/// 音频设备变更监听协议（任务 A-1）。
///
/// 监听 CoreAudio 硬件默认输入设备、默认输出设备以及设备列表的变化。
/// 线程约束：Sendable，可在任意线程启动与停止。
public protocol AudioDeviceMonitoring: AnyObject, Sendable {
    /// 设备变更通知流（未防抖的原始事件）。
    var deviceChanges: AsyncStream<Void> { get }
    /// 开始监听默认输入、输出及设备列表变化。
    func startMonitoring()
    /// 停止监听并结束流。
    func stopMonitoring()
}

/// 基于 CoreAudio `AudioObjectAddPropertyListenerBlock` 的系统设备变化监听器。
public final class CoreAudioDeviceMonitor: AudioDeviceMonitoring, @unchecked Sendable {
    public let deviceChanges: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let queue = DispatchQueue(label: "com.scribe.capture.devicemonitor", qos: .utility)
    private let isMonitoring = OSAllocatedUnfairLock(initialState: false)
    private let logger = Logger(subsystem: "com.scribe.capture", category: "CoreAudioDeviceMonitor")

    private let selectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDevices
    ]

    private var listenerBlock: AudioObjectPropertyListenerBlock?

    /// 创建系统音频设备监听器。
    public init() {
        (deviceChanges, continuation) = AsyncStream.makeStream(of: Void.self)
    }

    public func startMonitoring() {
        isMonitoring.withLock { monitoring in
            guard !monitoring else { return }
            monitoring = true

            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.continuation.yield(())
            }
            self.listenerBlock = block

            for selector in selectors {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                let status = AudioObjectAddPropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject),
                    &address,
                    queue,
                    block
                )
                if status != noErr {
                    logger.error("AudioObjectAddPropertyListenerBlock failed for \(selector): \(status)")
                }
            }
            logger.info("CoreAudio device monitoring started")
        }
    }

    public func stopMonitoring() {
        isMonitoring.withLock { monitoring in
            guard monitoring else { return }
            monitoring = false

            if let block = listenerBlock {
                for selector in selectors {
                    var address = AudioObjectPropertyAddress(
                        mSelector: selector,
                        mScope: kAudioObjectPropertyScopeGlobal,
                        mElement: kAudioObjectPropertyElementMain
                    )
                    let status = AudioObjectRemovePropertyListenerBlock(
                        AudioObjectID(kAudioObjectSystemObject),
                        &address,
                        queue,
                        block
                    )
                    if status != noErr {
                        logger.error("AudioObjectRemovePropertyListenerBlock failed for \(selector): \(status)")
                    }
                }
                listenerBlock = nil
            }
            continuation.finish()
            logger.info("CoreAudio device monitoring stopped")
        }
    }

    deinit {
        stopMonitoring()
    }
}
