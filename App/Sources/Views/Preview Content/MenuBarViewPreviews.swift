import ScribeCore
import SwiftUI

#if DEBUG
#Preview("MenuBarView - 空闲") {
    MenuBarView(model: AppModel(previewState: .idle))
}

#Preview("MenuBarView - 权限警告") {
    MenuBarView(model: AppModel(
        previewState: .idle,
        permissionAlertKind: .screenRecording
    ))
}

#Preview("MenuBarView - 录制中") {
    MenuBarView(model: AppModel(
        previewState: .recording,
        levels: AudioLevels(remote: 0.45, mic: 0.65, hostTime: 100),
        duration: 42,
        recentSegments: [
            Segment(speaker: .me, start: 1.0, end: 3.5, text: "大家好，现在开始测试转写效果。", isFinal: true),
            Segment(speaker: .remote, start: 4.0, end: 5.5, text: "收到了，声音非常清楚。", isFinal: false)
        ]
    ))
}

#Preview("SubtitleView - 浮窗展示") {
    let vm = SubtitleViewModel(
        maxSegmentsCount: 50,
        opacity: 0.85,
        isClickThrough: false,
        isVisible: true
    )
    vm.handleMutation(.upsert(Segment(speaker: .remote, start: 1.0, end: 3.0, text: "现在正在进行屏幕分享与视频播放。", isFinal: true)))
    vm.handleMutation(.upsert(Segment(speaker: .me, start: 3.5, end: 5.2, text: "这是我说的草稿文字...", isFinal: false)))
    return SubtitleView(viewModel: vm)
        .frame(width: 500, height: 160)
        .padding()
}
#endif
