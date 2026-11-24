import ScribeCore
import SwiftUI

#if DEBUG
#if canImport(ScribeCoreTesting)
import ScribeCoreTesting

/// MenuBarView 预览辅助（仅在 DEBUG 且存在 ScribeCoreTesting 时构建）。
#Preview("MenuBarView - 空闲") {
    MenuBarView(model: AppModel())
}

#Preview("MenuBarView - 录制中") {
    let model = AppModel(sessionManagerFactory: {
        let capture = MockCaptureService(script: [
            .levels(AudioLevels(remote: 0.45, mic: 0.65, hostTime: 100))
        ])
        let me = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .me),
            script: [
                Segment(speaker: .me, start: 1.0, end: 3.5, text: "大家好，现在开始测试转写效果。", isFinal: true)
            ]
        )
        let remote = MockTranscriber(
            config: ASRConfig(engine: .whisper, speaker: .remote),
            script: [
                Segment(speaker: .remote, start: 4.0, end: 5.5, text: "收到了，声音非常清楚。", isFinal: false)
            ]
        )
        return SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote)
    })
    return MenuBarView(model: model)
}
#else
#Preview("MenuBarView - 空闲") {
    MenuBarView(model: AppModel())
}
#endif
#endif
