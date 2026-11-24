import ScribeCore
import SwiftUI

/// 两路音频电平可视化条视图。
public struct LevelMeterView: View {
    public let levels: AudioLevels

    public init(levels: AudioLevels) {
        self.levels = levels
    }

    public var body: some View {
        VStack(spacing: 8) {
            meterRow(
                title: NSLocalizedString("麦克风 (我)", comment: ""),
                rms: levels.mic,
                icon: "mic.fill",
                accentColor: .blue
            )
            meterRow(
                title: NSLocalizedString("系统声音 (对方)", comment: ""),
                rms: levels.remote,
                icon: "speaker.wave.2.fill",
                accentColor: .purple
            )
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func meterRow(title: String, rms: Float, icon: String, accentColor: Color) -> some View {
        let progress = LevelDisplay.normalizedProgress(rms)
        let dbText = LevelDisplay.formattedDBFS(rms)

        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Text(dbText)
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(nsColor: .separatorColor))
                        .frame(height: 6)

                    RoundedRectangle(cornerRadius: 3)
                        .fill(gradientForLevel(progress))
                        .frame(width: max(0, min(geometry.size.width, geometry.size.width * CGFloat(progress))), height: 6)
                        .animation(.linear(duration: 0.08), value: progress)
                }
            }
            .frame(height: 6)
        }
    }

    private func gradientForLevel(_ progress: Double) -> LinearGradient {
        if progress > 0.85 {
            return LinearGradient(
                colors: [.green, .yellow, .red],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else if progress > 0.6 {
            return LinearGradient(
                colors: [.green, .yellow],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            return LinearGradient(
                colors: [.green, .green.opacity(0.8)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }
}
