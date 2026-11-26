import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 设置页：全局快捷键分页（F-6）。
///
/// 功能：
/// - 展示全部 4 个全局动作的当前快捷键；
/// - 点击组合键区域进入按键录制模式（Esc 取消、Delete 清除），录制期间自动暂停全局热键；
/// - 支持单项清除与一键恢复默认；
/// - 发生应用内冲突、系统快捷键占用或注册失败时在对应行原位提示，不静默失败。
public struct ShortcutsSettingsTab: View {
    @Bindable public var appModel: AppModel
    @Bindable public var store: SettingsStore

    @State private var recordingAction: ShortcutAction?
    @State private var localKeyMonitor: Any?

    public init(appModel: AppModel, store: SettingsStore) {
        self.appModel = appModel
        self.store = store
    }

    public var body: some View {
        Form {
            Section(NSLocalizedString("全局快捷键", comment: "")) {
                ForEach(ShortcutAction.allCases) { action in
                    shortcutRow(for: action)
                }
            }

            Section {
                HStack {
                    Button(NSLocalizedString("恢复默认快捷键", comment: "")) {
                        stopRecording()
                        appModel.resetShortcutsToDefault()
                    }
                    .disabled(isAllDefault && appModel.shortcutManager.errors.isEmpty)

                    Spacer()
                }

                Text(NSLocalizedString("基于 macOS 系统全局热键注册，无需「辅助功能」权限，Scribe 在后台仅驻留菜单栏时同样生效。点击按键框后按下目标组合键即可修改，按 Esc 取消，按 Delete 清除。", comment: ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            stopRecording()
        }
    }

    // MARK: - 单行视图

    @ViewBuilder
    private func shortcutRow(for action: ShortcutAction) -> some View {
        let isRecording = (recordingAction == action)
        let currentCombo = store.shortcut(for: action)
        let errorMsg = appModel.shortcutManager.errorMessage(for: action)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(action.displayName)
                        .font(.body)
                    Text(action.subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                ShortcutRecorderButton(
                    combination: currentCombo,
                    isRecording: isRecording,
                    onToggleRecording: {
                        if isRecording {
                            stopRecording()
                        } else {
                            startRecording(for: action)
                        }
                    }
                )

                Button {
                    if isRecording {
                        stopRecording()
                    }
                    appModel.clearShortcut(for: action)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("清除此快捷键", comment: ""))
                .disabled(currentCombo == nil && !isRecording)
                .opacity((currentCombo == nil && !isRecording) ? 0.3 : 1.0)
            }

            if let errorMsg {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .imageScale(.small)
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var isAllDefault: Bool {
        store.shortcutBindings == SettingsStore.defaultShortcuts
    }

    // MARK: - 按键录制控制

    private func startRecording(for action: ShortcutAction) {
        stopRecording()
        recordingAction = action
        appModel.shortcutManager.setSuspended(true)

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handleRecordedEvent(event, for: action)
            return nil
        }
    }

    private func stopRecording() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        if recordingAction != nil {
            recordingAction = nil
            appModel.shortcutManager.setSuspended(false)
        }
    }

    private func handleRecordedEvent(_ event: NSEvent, for action: ShortcutAction) {
        let code = UInt32(event.keyCode)
        let mods = KeyModifiers(eventFlags: event.modifierFlags)

        // 无修饰键按 Esc：取消录制
        if code == UInt32(kVK_Escape) && mods.isEmpty {
            stopRecording()
            return
        }

        // 无修饰键按 Delete / ForwardDelete：清除该快捷键
        if (code == UInt32(kVK_Delete) || code == UInt32(kVK_ForwardDelete)) && mods.isEmpty {
            stopRecording()
            appModel.clearShortcut(for: action)
            return
        }

        // 忽略纯修饰键按下事件
        guard let combination = KeyCombination(event: event) else {
            return
        }

        // 结束录制并恢复热键管理器，立即执行真实注册与冲突检测
        stopRecording()
        appModel.updateShortcut(combination, for: action)
    }
}

/// 快捷键录制按钮控件（展示当前组合键或「按下快捷键…」录制态）。
private struct ShortcutRecorderButton: View {
    let combination: KeyCombination?
    let isRecording: Bool
    let onToggleRecording: () -> Void

    var body: some View {
        Button(action: onToggleRecording) {
            Text(labelText)
                .font(.system(.callout, design: .monospaced))
                .foregroundColor(labelColor)
                .frame(minWidth: 112)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isRecording ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isRecording ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: isRecording ? 1.5 : 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(labelText)
    }

    private var labelText: String {
        if isRecording {
            return NSLocalizedString("按下快捷键…", comment: "")
        }
        return combination?.displayString ?? NSLocalizedString("未设置", comment: "")
    }

    private var labelColor: Color {
        if isRecording {
            return .accentColor
        }
        return combination == nil ? .secondary : .primary
    }
}
