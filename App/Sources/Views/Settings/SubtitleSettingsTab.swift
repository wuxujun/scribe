import SwiftUI

/// 设置页：字幕分页（我/对方颜色、字号、透明度、保留条数；全部立即生效）。
public struct SubtitleSettingsTab: View {
    @Bindable public var store: SettingsStore

    public init(store: SettingsStore) {
        self.store = store
    }

    public var body: some View {
        Form {
            Section(NSLocalizedString("配色与字号", comment: "")) {
                ColorPicker(
                    NSLocalizedString("我方说话颜色", comment: ""),
                    selection: meColorBinding,
                    supportsOpacity: false
                )

                ColorPicker(
                    NSLocalizedString("对方说话颜色", comment: ""),
                    selection: remoteColorBinding,
                    supportsOpacity: false
                )

                HStack {
                    Spacer()
                    Button(NSLocalizedString("恢复默认配色", comment: "")) {
                        store.subtitleMeColor = SettingsStore.defaultSubtitleMeColor
                        store.subtitleRemoteColor = SettingsStore.defaultSubtitleRemoteColor
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }

                HStack {
                    Text(NSLocalizedString("字幕字号", comment: ""))
                    Slider(value: $store.subtitleFontSize, in: 11...28, step: 1)
                    Text("\(Int(store.subtitleFontSize)) pt")
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }

            Section(NSLocalizedString("窗口外观与缓存", comment: "")) {
                HStack {
                    Text(NSLocalizedString("窗口透明度", comment: ""))
                    Slider(value: $store.subtitleOpacity, in: 0.2...1.0, step: 0.05)
                    Text("\(Int((store.subtitleOpacity * 100).rounded()))%")
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }

                Stepper(value: $store.subtitleMaxSegments, in: 10...200, step: 10) {
                    HStack {
                        Text(NSLocalizedString("保留字幕条数", comment: ""))
                        Spacer()
                        Text("\(store.subtitleMaxSegments) 条")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                    }
                }

                Text(NSLocalizedString("字幕样式修改后会立即应用到悬浮字幕窗。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section(NSLocalizedString("样式预览", comment: "")) {
                VStack(alignment: .leading, spacing: 6) {
                    previewRow(speaker: "对方", color: store.subtitleRemoteColor.swiftUIColor, text: "我们下午三点同步一下进度。")
                    previewRow(speaker: "我", color: store.subtitleMeColor.swiftUIColor, text: "好的，我已经准备好演示文档。")
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.black.opacity(0.75 * store.subtitleOpacity))
                )
            }
        }
        .formStyle(.grouped)
    }

    private func previewRow(speaker: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(speaker)
                .font(.system(size: 11, weight: .bold))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(color.opacity(0.2))
                .foregroundColor(color)
                .clipShape(RoundedRectangle(cornerRadius: 4))

            Text(text)
                .font(.system(size: store.subtitleFontSize))
                .foregroundColor(.white)
        }
    }

    private var meColorBinding: Binding<Color> {
        Binding(
            get: { store.subtitleMeColor.swiftUIColor },
            set: { store.subtitleMeColor = CodableColor(color: $0) }
        )
    }

    private var remoteColorBinding: Binding<Color> {
        Binding(
            get: { store.subtitleRemoteColor.swiftUIColor },
            set: { store.subtitleRemoteColor = CodableColor(color: $0) }
        )
    }
}
