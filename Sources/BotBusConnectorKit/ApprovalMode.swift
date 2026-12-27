import BotBusProtocol
import Foundation

/// 一个项目里要不要逐条问人。协议里是两个只写 true 的键：`.all` 是 `autoApprove`（3.3），`.edits` 是 `autoEdit`（3.12），
/// `.ask` 两个都没有。
public enum ApprovalMode: String, Sendable, CaseIterable {
    /// 逐条确认。
    case ask
    /// 改项目里的文件不问，其余照问（Claude Code 的 acceptEdits）。
    case edits
    /// 都不问（自动批准）。
    case all

    /// 手机命令里的那两个键（`autoEdit` 只跟 `autoApprove: false` 一起来，协议 3.12）。
    init(autoApprove: Bool, autoEdit: Bool?) {
        self = autoApprove ? .all : autoEdit == true ? .edits : .ask
    }
}

/// 挂着的一条审批能不能「以后都允许」、允许到什么范围。连接器挂审批时交给 `TaskStore.setApprovalGrant`，
/// 电脑上的对话页直接用；给手机的是 `PendingRequest.alwaysAllow`（协议 3.12，见 `wire`），由 `TaskStore` 附加。
public enum ApprovalGrant: Hashable, Sendable {
    /// 这个项目里，合这些规则的以后都不问（Claude Code 的权限规则，如 `Bash(npm test:*)`）。
    case rules([String])
    /// 这个项目改成 `ApprovalMode.edits`。
    case edits
    /// 这次对话里同样的操作都不问（Codex 的 acceptForSession）。
    case conversation
    /// 以这几个词开头的命令以后都不问，**这台电脑上所有项目都算**（Codex 的 execpolicy 规则，记在它自己的规则文件里）。
    case commandPrefix([String])

    /// 报给手机的写法。规则太多太长、手机上写不全时是 nil：范围不能只给人看一半，手机就只有批准与拒绝。
    public var wire: AlwaysAllow? {
        switch self {
        case .edits: return AlwaysAllow(kind: .edits)
        case .conversation: return AlwaysAllow(kind: .conversation)
        case .rules(let items): return Self.wire(.rules, items)
        case .commandPrefix(let items): return Self.wire(.commandPrefix, items)
        }
    }

    private static func wire(_ kind: AlwaysAllow.Kind, _ items: [String]) -> AlwaysAllow? {
        guard (1...AlwaysAllow.maxItems).contains(items.count),
              items.reduce(0, { $0 + $1.count }) <= AlwaysAllow.maxItemsLength else { return nil }
        return AlwaysAllow(kind: kind, items: items)
    }

    /// 「以后都允许」借 `Command.Approve.answers` 带给连接器：批准，并带上这个键。
    public static let answerKey = "botbus.always"
    public static let answers = [answerKey: ["always"]]

    /// 手机的 `approve.always`（协议 3.12）换成连接器认的那个键。
    public static func answers(for approve: Command.Approve) -> [String: [String]]? {
        approve.always == true && approve.decision == .allow ? answers : approve.answers
    }

    public static func isRequested(_ answers: [String: [String]]?) -> Bool { answers?[answerKey]?.isEmpty == false }
}
