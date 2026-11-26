import AppKit
import Foundation
import ScreenCaptureKit

/// 当前可共享的应用信息（任务 A-4）。
///
/// 供设置页展示与选择需要采集系统声音的目标应用。
public struct ShareableApplication: Sendable, Equatable, Identifiable {
    /// 与 `bundleIdentifier` 相同。
    public var id: String { bundleIdentifier }
    /// 应用 Bundle Identifier，例如 `com.google.Chrome`。
    public let bundleIdentifier: String
    /// 本地化应用名称，例如 `Google Chrome`。
    public let applicationName: String
    /// 进程 PID。
    public let processID: pid_t
    /// 可选的应用图标数据（TIFF/PNG 编码），未请求或无图标时为 `nil`。
    public let iconData: Data?

    public init(bundleIdentifier: String,
                applicationName: String,
                processID: pid_t = 0,
                iconData: Data? = nil) {
        self.bundleIdentifier = bundleIdentifier
        self.applicationName = applicationName
        self.processID = processID
        self.iconData = iconData
    }
}

/// 常见会议软件与网页会议浏览器的 Bundle ID 预设（任务 A-4）。
public struct AppFilterPreset: Sendable, Equatable, Identifiable {
    public var id: String { name }
    /// 预设显示名称。
    public let name: String
    /// 关联的 Bundle ID 列表（部分应用按渠道或新旧版本对应多个 ID）。
    public let bundleIDs: [String]
    /// 查证状态备注。
    public let verificationNote: String

    public init(name: String, bundleIDs: [String], verificationNote: String = "") {
        self.name = name
        self.bundleIDs = bundleIDs
        self.verificationNote = verificationNote
    }

    /// 内置常见会议软件预设。
    public static let meetingPresets: [AppFilterPreset] = [
        AppFilterPreset(
            name: "腾讯会议",
            bundleIDs: ["com.tencent.meeting"],
            verificationNote: "本机 /Applications/TencentMeeting.app/Contents/Info.plist 实测确认"
        ),
        AppFilterPreset(
            name: "Zoom",
            bundleIDs: ["us.zoom.xos"],
            verificationNote: "Zoom macOS 官方桌面端标准 Bundle ID"
        ),
        AppFilterPreset(
            name: "Microsoft Teams",
            bundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"],
            verificationNote: "新版 Teams (teams2) 与经典版 Teams (teams)"
        ),
        AppFilterPreset(
            name: "飞书 / Lark",
            bundleIDs: ["com.electron.lark", "com.bytedance.macos.feishu"],
            verificationNote: "官网通用版/Lark (com.electron.lark) 与 Mac App Store 版 (com.bytedance.macos.feishu)"
        ),
        AppFilterPreset(
            name: "钉钉",
            bundleIDs: ["com.alibaba.DingTalkMac"],
            verificationNote: "本机 /Applications/DingTalk.app/Contents/Info.plist 实测确认"
        ),
        AppFilterPreset(
            name: "Google Chrome",
            bundleIDs: ["com.google.Chrome"],
            verificationNote: "本机 /Applications/Google Chrome.app/Contents/Info.plist 实测确认"
        ),
        AppFilterPreset(
            name: "Safari",
            bundleIDs: ["com.apple.Safari"],
            verificationNote: "本机 /Applications/Safari.app/Contents/Info.plist 实测确认"
        ),
    ]
}

/// 可共享应用列表提供协议（内部协议，用于注入测试替身）。
protocol ShareableApplicationProviding: Sendable {
    func runningApplications(includeIcons: Bool) async throws -> [ShareableApplication]
}

/// 基于 `SCShareableContent` 的系统可共享应用列表实现。
struct SystemShareableApplicationProvider: ShareableApplicationProviding {
    func runningApplications(includeIcons: Bool) async throws -> [ShareableApplication] {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw ScreenCaptureKitCapture.mapStreamError(error)
        }

        var seenBundleIDs = Set<String>()
        var result: [ShareableApplication] = []
        let currentBundleID = Bundle.main.bundleIdentifier

        for app in content.applications {
            let bundleID = app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundleID.isEmpty else { continue }
            if let currentBundleID, bundleID == currentBundleID { continue }
            guard seenBundleIDs.insert(bundleID).inserted else { continue }

            let name = app.applicationName.isEmpty ? bundleID : app.applicationName
            let iconData: Data? = includeIcons
                ? NSRunningApplication(processIdentifier: app.processID)?.icon?.tiffRepresentation
                : nil

            result.append(ShareableApplication(
                bundleIdentifier: bundleID,
                applicationName: name,
                processID: app.processID,
                iconData: iconData
            ))
        }

        return result.sorted {
            $0.applicationName.localizedCaseInsensitiveCompare($1.applicationName) == .orderedAscending
        }
    }
}
