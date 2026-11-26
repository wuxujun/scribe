import AppKit
import SwiftUI

/// 设置页：存储分页（数据库只读路径 + 在 Finder 中显示；保留天数仅说明即将支持，不做假按钮）。
public struct StorageSettingsTab: View {
    private let databaseURL: URL

    public init(databaseURL: URL = DatabaseManager.defaultDatabaseURL()) {
        self.databaseURL = databaseURL
    }

    public var body: some View {
        Form {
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
