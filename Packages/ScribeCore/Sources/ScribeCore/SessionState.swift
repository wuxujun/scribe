/// 录制会话的状态（任务 C-1 的状态机）。
///
/// 合法转换：idle → preparing → recording ⇄ paused → finishing → done。
/// 非法转换的判定与报错由 `SessionManager` 实现，Core 只定义状态本身。
///
/// 线程约束：值类型，`Sendable`。
public enum SessionState: String, Codable, Sendable, Equatable {
    /// 空闲，尚未开始。
    case idle
    /// 正在申请权限、加载模型、启动采集。
    case preparing
    /// 正在录制与转写。
    case recording
    /// 已暂停：采集不输出数据，权限与引擎保持。
    case paused
    /// 已停止采集，正在等待转写引擎输出最后的结果。
    case finishing
    /// 会话结束，所有 final 片段都已输出。
    case done
}
