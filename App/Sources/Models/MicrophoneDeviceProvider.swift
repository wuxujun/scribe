import AVFoundation
import Foundation

/// 可选麦克风设备信息。
public struct MicrophoneDevice: Identifiable, Sendable, Equatable, Hashable {
    /// 对应 `AVCaptureDevice.uniqueID`。
    public let id: String
    /// 本地化显示名称。
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// 麦克风设备枚举协议（支持在单元测试中注入假设备列表）。
public protocol MicrophoneDeviceProviding: Sendable {
    /// 返回当前系统可用的麦克风设备列表。
    func availableMicrophones() -> [MicrophoneDevice]
}

/// 基于 AVFoundation 的系统麦克风枚举实现。
public struct SystemMicrophoneDeviceProvider: MicrophoneDeviceProviding {
    public init() {}

    public func availableMicrophones() -> [MicrophoneDevice] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )
        return session.devices.map { device in
            MicrophoneDevice(id: device.uniqueID, name: device.localizedName)
        }
    }
}
