import Foundation

/// 输入框里打 `/` 能选的一项：Claude Code 的斜杠命令、Codex 的技能。只在本机流动，不进协议。
public struct AgentCommand: Codable, Hashable, Sendable, Identifiable {
    public var id: String { name }
    /// 不带前缀的名字（`code-review`）。
    public var name: String
    /// agent 自己写的一句说明，原样显示。
    public var summary: String
    /// 后面可以跟什么（`<目标>`），agent 自己写的；nil = 没说。
    public var argumentHint: String?
    /// 写进输入框、发给 agent 的那一段：Claude 是 `/code-review`，Codex 是 `$code-review`。
    public var insertion: String

    public init(name: String, summary: String, argumentHint: String? = nil, insertion: String) {
        self.name = name
        self.summary = summary
        self.argumentHint = argumentHint
        self.insertion = insertion
    }
}
