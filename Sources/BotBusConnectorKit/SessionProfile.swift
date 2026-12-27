import Foundation

/// 一条会话附带的角色设定：额外的说明、几个 skill、自己的审批方式。
///
/// 连接器每次起进程（或重新加载线程）都要重新带上：Claude Code 的 `--plugin-dir` 只管那一个进程，
/// Codex 的 `developerInstructions` 随 `thread/resume` 重发。新建时由 `CommandDispatcher.handleLocal` 直接给，
/// 续聊时由 `SessionProfileProviding` 按任务 id 查——从手机上续聊同一条也一样。
public struct SessionProfile: Sendable, Hashable {
    /// 接在 BotBus 自己那段说明后面，原样交给 agent。
    public var instructions: String
    public var skills: [SessionSkill]
    /// 只对这条会话生效，优先于项目的审批方式；nil = 跟随项目。
    public var approvalMode: ApprovalMode?
    /// 并进 `AgentToolsInjection.environment` 的变量（工具 CLI / MCP server 读）。
    public var environment: [String: String]
    /// Claude 的 `--plugin-dir`：里面的 `skills/` 与 `skills` 是同一批。nil = 没有 skill。
    public var claudePluginDirectory: String?
    /// 注入的 MCP 工具里，这条会话调用时不必问用户的几个（工具名）。只放对这台电脑没有副作用的：
    /// 能跑命令、能把文件发出去的不放。只有 Codex 逐个工具来问，别的 agent 用不上。
    public var unaskedTools: [String]

    public init(instructions: String = "", skills: [SessionSkill] = [], approvalMode: ApprovalMode? = nil,
                environment: [String: String] = [:], claudePluginDirectory: String? = nil,
                unaskedTools: [String] = []) {
        self.instructions = instructions
        self.skills = skills
        self.approvalMode = approvalMode
        self.environment = environment
        self.claudePluginDirectory = claudePluginDirectory
        self.unaskedTools = unaskedTools
    }
}

/// 交给会话的一个 skill：名字、说明、`SKILL.md` 的绝对路径。正文由 agent 要用时自己读。
public struct SessionSkill: Sendable, Hashable {
    public var name: String
    public var summary: String
    public var path: String

    public init(name: String, summary: String, path: String) {
        self.name = name
        self.summary = summary
        self.path = path
    }
}

/// 续聊时按任务 id 要回它的设定。nil = 普通会话。
public protocol SessionProfileProviding: Sendable {
    func sessionProfile(for taskId: String) async -> SessionProfile?

    /// `sessionProfile` 说不认得时再问：会不会其实是我的，只是记着它的数据此刻读不出来。true 时这条会话收紧到
    /// 每次询问，读得出来之后自动恢复。`directory` 是它的工作目录，不知道时为 nil。
    func mayOwnSession(_ taskId: String, directory: String?) async -> Bool
}

public extension SessionProfileProviding {
    func mayOwnSession(_ taskId: String, directory: String?) async -> Bool { false }
}
