import ScribeCore
import SwiftUI

/// 权限警告横幅视图。
public struct PermissionsBannerView: View {
    public let kind: PermissionKind
    public let onOpenSettings: () -> Void

    public init(kind: PermissionKind, onOpenSettings: @escaping () -> Void) {
        self.kind = kind
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.yellow)
                Text(titleText)
                    .font(.caption.bold())
                    .foregroundColor(.primary)
            }

            Text(messageText)
                .font(.caption2)
                .foregroundColor(.secondary)

            Button(action: onOpenSettings) {
                Text(NSLocalizedString("打开系统设置", comment: ""))
                    .font(.caption2.bold())
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.yellow.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.yellow.opacity(0.3), lineWidth: 1)
        )
    }

    private var titleText: String {
        switch kind {
        case .screenRecording:
            return NSLocalizedString("需要屏幕录制权限", comment: "")
        case .microphone:
            return NSLocalizedString("需要麦克风权限", comment: "")
        }
    }

    private var messageText: String {
        switch kind {
        case .screenRecording:
            return "Scribe 需要屏幕录制与系统音频捕获权限，以便实时转写会议对方的声音。"
        case .microphone:
            return "Scribe 需要麦克风权限，以便实时转写您的发言声音。"
        }
    }
}
