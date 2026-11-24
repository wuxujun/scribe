/// 片段的说话方。
///
/// 线程约束：值类型，`Sendable`，可在任意线程使用。
public enum Speaker: String, Codable, Sendable {
    /// 本机麦克风采集到的用户本人。
    case me
    /// 系统声音（会议对方、视频等）。
    case remote
}
