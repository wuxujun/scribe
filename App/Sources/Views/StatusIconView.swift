import ScribeCore
import SwiftUI

/// 菜单栏状态图标视图。
public struct StatusIconView: View {
    public let state: SessionState

    public init(state: SessionState) {
        self.state = state
    }

    public var body: some View {
        switch state {
        case .idle:
            Image(systemName: "waveform")
        case .preparing:
            Image(systemName: "waveform.circle")
        case .recording:
            Image(systemName: "record.circle.fill")
                .foregroundColor(.red)
        case .paused:
            Image(systemName: "pause.circle.fill")
                .foregroundColor(.orange)
        case .finishing:
            Image(systemName: "arrow.triangle.2.circlepath.circle")
        case .done:
            Image(systemName: "checkmark.circle")
        }
    }
}
