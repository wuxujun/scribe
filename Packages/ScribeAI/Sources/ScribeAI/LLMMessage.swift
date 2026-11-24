import Foundation

/// 传输给大语言模型的单条对话消息。
///
/// 仅包含文字内容，不包含音频或二进制数据（符合离线与隐私规范）。
public struct LLMMessage: Codable, Sendable, Equatable {
    /// 消息发送者角色。
    public enum Role: String, Codable, Sendable {
        /// 系统指令提示词。
        case system
        /// 用户输入。
        case user
        /// 助手回答。
        case assistant
    }

    /// 角色。
    public var role: Role
    /// 消息纯文本内容。
    public var content: String

    /// 初始化对话消息。
    /// - Parameters:
    ///   - role: 角色。
    ///   - content: 纯文本内容。
    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}
