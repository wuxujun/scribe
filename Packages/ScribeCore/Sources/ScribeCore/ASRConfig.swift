import Foundation

/// 转写引擎种类。
///
/// 线程约束：值类型，`Sendable`。
public enum ASREngineKind: String, Codable, Sendable, CaseIterable, Equatable {
    /// Apple 系统语音识别（Speech / SpeechAnalyzer；后者仅 macOS 26+，由 ScribeASR 做可用性判断）。
    case appleSpeech
    /// 本地 Whisper（WhisperKit）。
    case whisper
    /// 云端引擎（可选，默认不启用）。
    case cloud
}

/// 创建转写引擎所需的配置，通过构造器或 `ASRFactory`（任务 B-1）传入，不出现在协议方法中。
///
/// 线程约束：值类型，`Sendable`。
public struct ASRConfig: Codable, Sendable, Equatable {
    /// 识别语言，默认 `zh-CN`。
    public var locale: Locale
    /// 热词列表（任务 B-5）；引擎不支持时可忽略。
    public var hotwords: [String]
    /// 选用的引擎。
    public var engine: ASREngineKind
    /// 该引擎实例负责的说话方，写入其输出 `Segment.speaker`。
    public var speaker: Speaker

    /// 创建配置。
    /// - Parameters:
    ///   - locale: 识别语言，默认 `zh-CN`。
    ///   - hotwords: 热词，默认为空。
    ///   - engine: 引擎种类。
    ///   - speaker: 该实例负责的说话方。
    public init(
        locale: Locale = Locale(identifier: "zh-CN"),
        hotwords: [String] = [],
        engine: ASREngineKind,
        speaker: Speaker
    ) {
        self.locale = locale
        self.hotwords = hotwords
        self.engine = engine
        self.speaker = speaker
    }
}
