import AppKit
import ScribeStorage
import SwiftUI
import UniformTypeIdentifiers

/// 导出格式与选项配置弹窗（D-4 `ExportOptions` + `NSSavePanel`）。
public struct ExportOptionsSheet: View {
    @Bindable public var viewModel: HistoryViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var format: ExportFormat = .markdown
    @State private var options: ExportOptions = ExportOptions()

    public init(viewModel: HistoryViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(NSLocalizedString("导出会话", comment: ""))
                .font(.headline)

            Form {
                Picker(NSLocalizedString("导出格式", comment: ""), selection: $format) {
                    ForEach(ExportFormat.allCases, id: \.self) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }

                Toggle(NSLocalizedString("显示说话人", comment: ""), isOn: $options.showSpeaker)

                if options.showSpeaker {
                    TextField(NSLocalizedString("我方标签", comment: ""), text: $options.meSpeakerLabel)
                    TextField(NSLocalizedString("对方标签", comment: ""), text: $options.remoteSpeakerLabel)
                }

                if format == .txt || format == .markdown {
                    Toggle(NSLocalizedString("显示时间戳", comment: ""), isOn: $options.showTimestamp)
                }

                Toggle(
                    NSLocalizedString("合并相邻同说话人片段", comment: ""),
                    isOn: $options.mergeAdjacentSpeakerSegments
                )

                if format == .markdown {
                    Picker(NSLocalizedString("Markdown 排版样式", comment: ""), selection: $options.markdownStyle) {
                        Text(NSLocalizedString("段落", comment: "")).tag(MarkdownStyle.paragraph)
                        Text(NSLocalizedString("无序列表", comment: "")).tag(MarkdownStyle.list)
                    }
                }

                if format == .srt || format == .vtt {
                    Stepper(
                        String(
                            format: NSLocalizedString("单行最大字数：%d", comment: ""),
                            options.maxCharactersPerLine
                        ),
                        value: $options.maxCharactersPerLine,
                        in: 10...60,
                        step: 2
                    )

                    Stepper(
                        String(
                            format: NSLocalizedString("单条字幕最长时长：%.1f 秒", comment: ""),
                            options.maxSubtitleDuration
                        ),
                        value: $options.maxSubtitleDuration,
                        in: 2.0...15.0,
                        step: 0.5
                    )
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(NSLocalizedString("取消", comment: "")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(NSLocalizedString("选择保存位置…", comment: "")) {
                    presentSavePanel()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440, height: 420)
    }

    private func presentSavePanel() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = viewModel.suggestedExportFileName(for: format)
        if let utType = UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [utType]
        }

        let response = panel.runModal()
        guard response == .OK, let destinationURL = panel.url else {
            return
        }

        let selectedFormat = format
        let selectedOptions = options
        dismiss()

        Task {
            await viewModel.exportCurrentSession(
                format: selectedFormat,
                options: selectedOptions,
                to: destinationURL
            )
        }
    }
}
