import AppKit
import ScribeStorage
import SwiftUI

/// 设置页：存储分页（保存录音开关、音频目录位置、本地数据库只读路径、历史保留策略）。
public struct StorageSettingsTab: View {
    @Bindable public var store: SettingsStore
    public let isRecordingActive: Bool
    private let databaseURL: URL
    private let audioDirectoryURL: URL

    public init(
        store: SettingsStore,
        isRecordingActive: Bool = false,
        databaseURL: URL = DatabaseManager.defaultDatabaseURL(),
        audioDirectoryURL: URL = StorageSettingsTab.defaultAudioRootDirectoryURL()
    ) {
        self.store = store
        self.isRecordingActive = isRecordingActive
        self.databaseURL = databaseURL
        self.audioDirectoryURL = audioDirectoryURL
    }

    /// 返回默认的音频归档根目录（`<Application Support>/Scribe/Audio`）。
    public static func defaultAudioRootDirectoryURL(baseDirectoryURL: URL? = nil) -> URL {
        let base = baseDirectoryURL ?? DatabaseManager.defaultAudioBaseDirectoryURL()
        return base
            .appendingPathComponent("Scribe", isDirectory: true)
            .appendingPathComponent("Audio", isDirectory: true)
    }

    public var body: some View {
        Form {
            if isRecordingActive {
                Section {
                    NextRecordingNoticeBanner(
                        message: NSLocalizedString("当前正在录制，存储设置将在下次开始录制时生效。", comment: "")
                    )
                }
            }

            Section(NSLocalizedString("录音存档", comment: "")) {
                Toggle(
                    NSLocalizedString("保存录音", comment: ""),
                    isOn: $store.saveAudioRecording
                )

                Text(NSLocalizedString("音频只保存在本机，不会上传到任何服务器。开启后每次录制会保存麦克风（me.m4a）与系统声音（remote.m4a）两个 AAC 音频文件（默认 32 kbps 单声道，两路合计每小时约 28.8 MB，单路约 14.4 MB/小时）；删除会话时一并删除对应音频。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 6) {
                    Text(NSLocalizedString("音频目录", comment: ""))
                        .font(.caption.bold())
                        .foregroundColor(.secondary)

                    Text(audioDirectoryURL.path)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundColor(.primary)
                }

                HStack {
                    Button(NSLocalizedString("在 Finder 中显示音频目录", comment: "")) {
                        revealAudioDirectoryInFinder()
                    }
                    Spacer()
                }
            }

            Section(NSLocalizedString("本地数据库", comment: "")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(NSLocalizedString("数据库位置", comment: ""))
                        .font(.caption.bold())
                        .foregroundColor(.secondary)

                    Text(databaseURL.path)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundColor(.primary)
                }

                HStack {
                    Button(NSLocalizedString("在 Finder 中显示", comment: "")) {
                        revealDatabaseInFinder()
                    }
                    Spacer()
                }
            }

            Section(NSLocalizedString("历史保留策略", comment: "")) {
                HStack {
                    Text(NSLocalizedString("自动清理旧记录", comment: ""))
                    Spacer()
                    Text(NSLocalizedString("即将支持", comment: ""))
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        .foregroundColor(.secondary)
                }

                Text(NSLocalizedString("当前所有转写记录均永久保存在本地 SQLite 数据库中。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func revealAudioDirectoryInFinder() {
        let fm = FileManager.default
        if fm.fileExists(atPath: audioDirectoryURL.path) {
            NSWorkspace.shared.open(audioDirectoryURL)
        } else {
            let parent = audioDirectoryURL.deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            NSWorkspace.shared.open(parent)
        }
    }

    private func revealDatabaseInFinder() {
        let fm = FileManager.default
        if fm.fileExists(atPath: databaseURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([databaseURL])
        } else {
            let folder = databaseURL.deletingLastPathComponent()
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        }
    }
}
