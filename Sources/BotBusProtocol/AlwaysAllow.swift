import Foundation

/// 协议 3.12：挂着的审批可以「以后都允许」时，允许到什么范围（`PendingRequest.alwaysAllow`）。
///
/// 手机在「批准」「拒绝」之外多给一个「以后都允许」，点之前把范围写清楚；点了发 `approve {decision: allow, always: true}`，
/// 由电脑照这个范围放开。范围只由电脑定，手机不能自己写一个回来。
///
/// `kind` 是开集：手机不认得的种类、或种类要的参数缺了（`isComplete` 为 false），就说不清放开了什么，不画这个按钮。
/// `items` 是原文，不翻译；放不下时电脑整个省略 `alwaysAllow`，不截断——范围不能只给人看一半。
public struct AlwaysAllow: Codable, Hashable, Sendable {
    public enum Kind: RawRepresentable, Codable, Sendable, Hashable {
        /// 这个项目里合这些规则的以后都不问（Claude Code 的权限规则，如 `Bash(npm test:*)`）；`items` 是规则。
        case rules
        /// 这个项目改成「自动修改文件」（`Project.autoEdit`）。
        case edits
        /// 这条会话里同样的操作都不问。
        case conversation
        /// 以这几个词开头的命令以后都不问，**这台电脑上所有项目都算**；`items` 是这几个词。
        case commandPrefix
        /// 这个版本还不认得的种类。
        case unknown(String)

        public init(rawValue: String) {
            switch rawValue {
            case "rules": self = .rules
            case "edits": self = .edits
            case "conversation": self = .conversation
            case "commandPrefix": self = .commandPrefix
            default: self = .unknown(rawValue)
            }
        }

        public var rawValue: String {
            switch self {
            case .rules: "rules"
            case .edits: "edits"
            case .conversation: "conversation"
            case .commandPrefix: "commandPrefix"
            case .unknown(let value): value
            }
        }

        public init(from decoder: Decoder) throws {
            self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    public var kind: Kind
    /// 1–`maxItems` 个；`edits`、`conversation` 省略。
    public var items: [String]?

    public static let maxItems = 20
    /// `items` 加起来最多多少字。
    public static let maxItemsLength = 1000

    public init(kind: Kind, items: [String]? = nil) {
        self.kind = kind
        self.items = items
    }

    /// 说得清放开了什么。
    public var isComplete: Bool {
        switch kind {
        case .rules, .commandPrefix: items?.isEmpty == false
        case .edits, .conversation: true
        case .unknown: false
        }
    }
}
