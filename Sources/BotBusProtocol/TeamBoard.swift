import Foundation

/// 协议 3.13：一个项目的团队看板给手机看的摘要（`Project.board`）。团队的全部设置、规则、skill 与放权只在电脑上，这里没有。
///
/// 放在 `Project` 上：看板的身份就是 `(agentId, path)`，项目列表本来就整块密封、随快照整体替换，
/// Relay 与旧手机都不用认识新东西。代价是每次看板有变化都要发一次全量快照，所以大小由电脑守住（`fitted`）。
///
/// 里面的枚举都是开集：它挂在快照里，一个不认得的值不该让手机丢掉整份快照。
public struct TeamBoard: Codable, Hashable, Sendable {
    /// 团队名。
    public var name: String
    /// 人在电脑上看过团队、点了启用。没启用时什么都不跑，手机只能看。
    public var enabled: Bool
    /// 有它 = 整队暂停着：不再起新的一棒，正在跑的不动。
    public var pause: Pause?
    public var members: [Member]
    public var flows: [Flow]
    /// 按显示顺序：「待办」照电脑上的先后，其余按 `updatedAt` 降序。
    public var cards: [Card]
    /// 放不下、没发过来的卡片有几张（不算「完成」列：那一列只发最近的几张）。省略 = 都在。
    public var omittedCards: Int?
    /// 负责人最近一份简报。
    public var brief: Brief?

    public init(name: String, enabled: Bool, pause: Pause? = nil, members: [Member] = [], flows: [Flow] = [],
                cards: [Card] = [], omittedCards: Int? = nil, brief: Brief? = nil) {
        self.name = name
        self.enabled = enabled
        self.pause = pause
        self.members = members
        self.flows = flows
        self.cards = cards
        self.omittedCards = omittedCards
        self.brief = brief
    }

    public func member(_ id: String) -> Member? { members.first { $0.id == id } }
    public func flow(_ id: String) -> Flow? { flows.first { $0.id == id } }
    public func card(_ id: String) -> Card? { cards.first { $0.id == id } }

    public struct Member: Codable, Hashable, Sendable, Identifiable {
        public var id: String
        public var name: String
        /// 会对外操作（发布、发帖、发信）。只写 true。
        public var external: Bool?
        /// 负责人，不出现在流程里。只写 true。
        public var lead: Bool?

        public init(id: String, name: String, external: Bool? = nil, lead: Bool? = nil) {
            self.id = id
            self.name = name
            self.external = external
            self.lead = lead
        }
    }

    public struct Flow: Codable, Hashable, Sendable, Identifiable {
        public var id: String
        public var name: String
        /// 每一步的成员 id，按顺序。
        public var steps: [String]

        public init(id: String, name: String, steps: [String]) {
            self.id = id
            self.name = name
            self.steps = steps
        }
    }

    public struct Brief: Codable, Hashable, Sendable {
        /// 负责人的原话，原样显示。
        public var text: String
        public var createdAt: String

        public init(text: String, createdAt: String) {
            self.text = text
            self.createdAt = createdAt
        }
    }

    public struct Pause: Codable, Hashable, Sendable {
        /// 手机按自己的语言写原因；不认得的显示 `detail`，没有 `detail` 就只说「已暂停」。
        public enum Kind: RawRepresentable, Codable, Sendable, Hashable {
            /// 人按的。
            case manual
            case usageLimit
            case notSignedIn
            case signInExpired
            /// 启用之后团队文件被 BotBus 以外的途径改过，要在电脑上确认才会接着做。手机不能解除：
            /// `setPaused(false)` 会被拒，不要画「继续」。
            case teamChanged
            /// 这个版本还不认得的值。
            case unknown(String)

            public init(rawValue: String) {
                switch rawValue {
                case "manual": self = .manual
                case "usageLimit": self = .usageLimit
                case "notSignedIn": self = .notSignedIn
                case "signInExpired": self = .signInExpired
                case "teamChanged": self = .teamChanged
                default: self = .unknown(rawValue)
                }
            }

            public var rawValue: String {
                switch self {
                case .manual: "manual"
                case .usageLimit: "usageLimit"
                case .notSignedIn: "notSignedIn"
                case .signInExpired: "signInExpired"
                case .teamChanged: "teamChanged"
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
        /// agent 或系统的原话，原样显示。
        public var detail: String?

        public init(_ kind: Kind, detail: String? = nil) {
            self.kind = kind
            self.detail = detail
        }
    }

    /// 为什么停在「等你」。
    public struct Wait: Codable, Hashable, Sendable {
        /// 手机按自己的语言写原因；不认得的写「在等你处理」，`detail` 照样显示。
        public enum Kind: RawRepresentable, Codable, Sendable, Hashable {
            /// 这一步做完了，等你点头交给下一位（或通过最后一步）。
            case handoff
            /// 这一棒的对话在等审批：去那条对话里批，看板命令不管审批。
            case approval
            /// 这一棒的对话在等回答：同上。
            case question
            /// 成员自己说要你处理。
            case needsUser
            /// 停下来了，却没报结果。
            case noReport
            case failed
            case timedOut
            case reworkLimit
            case mergeFailed
            /// 会对外操作的一棒断在半路，分不清做没做。
            case externalUnclear
            /// 成员的 agent 或模型在电脑上用不了。
            case memberUnavailable
            /// 电脑重启后找不到这一棒的对话。
            case lost
            /// 人按了停止。
            case stopped
            /// 这个版本还不认得的值。
            case unknown(String)

            public init(rawValue: String) {
                switch rawValue {
                case "handoff": self = .handoff
                case "approval": self = .approval
                case "question": self = .question
                case "needsUser": self = .needsUser
                case "noReport": self = .noReport
                case "failed": self = .failed
                case "timedOut": self = .timedOut
                case "reworkLimit": self = .reworkLimit
                case "mergeFailed": self = .mergeFailed
                case "externalUnclear": self = .externalUnclear
                case "memberUnavailable": self = .memberUnavailable
                case "lost": self = .lost
                case "stopped": self = .stopped
                default: self = .unknown(rawValue)
                }
            }

            public var rawValue: String {
                switch self {
                case .handoff: "handoff"
                case .approval: "approval"
                case .question: "question"
                case .needsUser: "needsUser"
                case .noReport: "noReport"
                case .failed: "failed"
                case .timedOut: "timedOut"
                case .reworkLimit: "reworkLimit"
                case .mergeFailed: "mergeFailed"
                case .externalUnclear: "externalUnclear"
                case .memberUnavailable: "memberUnavailable"
                case .lost: "lost"
                case .stopped: "stopped"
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
        /// 成员或系统的原话，原样显示。
        public var detail: String?

        public init(_ kind: Kind, detail: String? = nil) {
            self.kind = kind
            self.detail = detail
        }
    }

    public struct Card: Codable, Hashable, Sendable, Identifiable {
        public enum State: RawRepresentable, Codable, Sendable, Hashable {
            case todo
            /// 该跑下一棒了，在排队。
            case queued
            case running
            case waiting
            case done
            /// 人选了「不做了」。
            case dropped
            /// 这个版本还不认得的值。
            case unknown(String)

            public init(rawValue: String) {
                switch rawValue {
                case "todo": self = .todo
                case "queued": self = .queued
                case "running": self = .running
                case "waiting": self = .waiting
                case "done": self = .done
                case "dropped": self = .dropped
                default: self = .unknown(rawValue)
                }
            }

            public var rawValue: String {
                switch self {
                case .todo: "todo"
                case .queued: "queued"
                case .running: "running"
                case .waiting: "waiting"
                case .done: "done"
                case .dropped: "dropped"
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

        /// 手机此刻能对这张卡片做什么，由电脑算好：手机不重做一遍状态判断。不认得的不画按钮。
        public enum Action: RawRepresentable, Codable, Sendable, Hashable {
            /// 点头：交给下一位；已经是最后一步则是通过并完成。
            case handOff
            /// 退回这一步返工，要写原因。
            case sendBack
            case start
            case stop
            /// 这个版本还不认得的值。
            case unknown(String)

            public init(rawValue: String) {
                switch rawValue {
                case "handOff": self = .handOff
                case "sendBack": self = .sendBack
                case "start": self = .start
                case "stop": self = .stop
                default: self = .unknown(rawValue)
                }
            }

            public var rawValue: String {
                switch self {
                case .handOff: "handOff"
                case .sendBack: "sendBack"
                case .start: "start"
                case .stop: "stop"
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

        /// 一棒报的结果。
        public struct Result: Codable, Hashable, Sendable {
            public enum Outcome: RawRepresentable, Codable, Sendable, Hashable {
                case done
                /// 上一棒不合格，退给上一位。
                case rework
                case needsUser
                /// 这个版本还不认得的值。
                case unknown(String)

                public init(rawValue: String) {
                    switch rawValue {
                    case "done": self = .done
                    case "rework": self = .rework
                    case "needsUser": self = .needsUser
                    default: self = .unknown(rawValue)
                    }
                }

                public var rawValue: String {
                    switch self {
                    case .done: "done"
                    case .rework: "rework"
                    case .needsUser: "needsUser"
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

            public var outcome: Outcome
            /// 成员的原话，原样显示。
            public var summary: String

            public init(outcome: Outcome, summary: String) {
                self.outcome = outcome
                self.summary = summary
            }
        }

        /// 一棒：某个成员做某一步的一次执行，对应一条普通对话。返工接着用同一条对话，所以 `taskId` 会重复。
        public struct Baton: Codable, Hashable, Sendable {
            /// 第几步，从 0 起，对应 `Card.steps`。
            public var step: Int
            public var member: String
            /// 这一步的第几次，从 1 起。
            public var attempt: Int
            /// 这一棒的对话。还没起来时省略；太旧、已经不在任务列表里时手机点不开，只显示名字。
            public var taskId: String?
            public var startedAt: String
            /// 省略 = 还没结束。
            public var endedAt: String?

            public init(step: Int, member: String, attempt: Int, taskId: String? = nil, startedAt: String,
                        endedAt: String? = nil) {
                self.step = step
                self.member = member
                self.attempt = attempt
                self.taskId = taskId
                self.startedAt = startedAt
                self.endedAt = endedAt
            }
        }

        public var id: String
        /// 这张卡片此刻样子的标记，手机不解释、原样带回命令（`Command.TeamAction.revision`），电脑据此拒绝已经变了的卡片。
        /// 凡是会改变「点这个按钮意味着什么」的变化都必须换一个：状态、步骤、当前一棒与它的结果、等待原因、标题、目标、流程。
        /// 1–64 个字符。
        public var revision: String
        public var title: String
        /// 目标的开头一段，全文只在电脑上。
        public var goal: String
        /// 流程 id。流程可能已经被删掉，这时手机不显示流程名。
        public var flow: String
        /// 每一步的成员 id。开始那一刻定下来，之后改流程不影响；还没开始时是空数组，手机按 `flow` 现在的步骤显示。
        public var steps: [String]
        /// 做到第几步，从 0 起。
        public var stepIndex: Int
        public var state: State
        /// 只在 `state = waiting` 时有。
        public var wait: Wait?
        public var actions: [Action]
        /// 当前或最近一棒报的结果；还没有哪一棒报过时省略。
        public var result: Result?
        /// 最近的几棒，按时间升序，最后一个是当前（或最近）一棒。
        public var batons: [Baton]
        public var updatedAt: String

        public init(id: String, revision: String, title: String, goal: String, flow: String, steps: [String] = [],
                    stepIndex: Int = 0, state: State = .todo, wait: Wait? = nil, actions: [Action] = [],
                    result: Result? = nil, batons: [Baton] = [], updatedAt: String) {
            self.id = id
            self.revision = revision
            self.title = title
            self.goal = goal
            self.flow = flow
            self.steps = steps
            self.stepIndex = stepIndex
            self.state = state
            self.wait = wait
            self.actions = actions
            self.result = result
            self.batons = batons
            self.updatedAt = updatedAt
        }

        /// 看板上的四列。不是线上字段。
        public enum Column: Hashable, Sendable, CaseIterable { case todo, running, waiting, done }

        /// 不认得的状态归到「进行中」：不冒充要人处理，也不冒充做完了。
        public var column: Column {
            switch state {
            case .todo: .todo
            case .queued, .running, .unknown: .running
            case .waiting: .waiting
            case .done, .dropped: .done
            }
        }

        /// 点头是「通过」而不是「交给下一位」。
        public var isLastStep: Bool { !steps.isEmpty && stepIndex >= steps.count - 1 }
        /// 点头之后接手的成员 id。
        public var nextMember: String? { steps.indices.contains(stepIndex + 1) ? steps[stepIndex + 1] : nil }
        /// 当前（或最近）一棒的对话。
        public var taskId: String? { batons.last?.taskId }
    }
}

// MARK: - 大小

extension TeamBoard {
    public static let titleLimit = 80
    public static let goalLimit = 200
    public static let waitDetailLimit = 300
    public static let resultSummaryLimit = 300
    public static let briefLimit = 1000
    public static let maxBatonsPerCard = 12
    public static let maxCards = 60
    /// 「完成」列只发最近的这么多张。
    public static let maxDoneCards = 10
    /// 一份看板编码后（密封前的 UTF-8 JSON）最多这么大。
    public static let maxBytes = 48 * 1024
    /// 一台电脑的全部看板加起来最多这么大：密封后约 128 KiB，占 Relay 推送帧上限（512 KiB）的四分之一、
    /// 存储上限（2 MiB）的十六分之一，见 `PROTOCOL.md`「团队看板」。
    public static let maxTotalBytes = 96 * 1024

    /// 一台电脑的全部看板：各自截短，合起来不超过 `maxTotalBytes`。从小到大分，小的用不完的让给大的，
    /// 与给的顺序无关；一样大的按给的顺序，同样的输入总是同样的输出。结果按原顺序返回。
    /// nil = 光是团队本身就放不下（成员或流程多得离谱），这个项目这次不带看板。
    public static func fitted(_ boards: [TeamBoard]) -> [TeamBoard?] {
        // 比大小用截短之后的：原文再长，发出去也只占截短后的地方。
        let wanted = boards.enumerated().compactMap { index, board in
            board.fitted().map { (index: index, board: $0, bytes: encodedSize($0)) }
        }.sorted { ($0.bytes, $0.index) < ($1.bytes, $1.index) }

        var result = [TeamBoard?](repeating: nil, count: boards.count)
        var remaining = maxTotalBytes
        for (position, item) in wanted.enumerated() {
            let share = remaining / (wanted.count - position)
            guard let board = item.bytes <= share ? item.board : boards[item.index].fitted(maxBytes: share) else { continue }
            remaining -= encodedSize(board)
            result[item.index] = board
        }
        return result
    }

    /// 文字截到上限、只留放得下的卡片。先保「等你」，再保「进行中」「待办」「完成」；同一列里丢后面的。
    public func fitted(maxBytes: Int = TeamBoard.maxBytes) -> TeamBoard? {
        var board = self
        board.name = Self.clipped(name, Self.titleLimit)
        board.pause?.detail = pause?.detail.map { Self.clipped($0, Self.waitDetailLimit) }
        if let brief { board.brief?.text = Self.clipped(brief.text, Self.briefLimit) }
        board.cards = []
        // 先当作要写「少了几张」来算，省得最后加上这个键才超。
        board.omittedCards = Int.max
        var size = Self.encodedSize(board)
        if size > maxBytes, board.brief != nil {
            board.brief = nil
            size = Self.encodedSize(board)
        }
        guard size <= maxBytes else { return nil }

        let byPriority = [Card.Column.waiting, .running, .todo, .done].flatMap { column in
            cards.indices.filter { cards[$0].column == column }
                .prefix(column == .done ? Self.maxDoneCards : Self.maxCards)
        }
        var kept: [Int: Card] = [:]
        for index in byPriority.prefix(Self.maxCards) {
            let card = cards[index].clipped
            let bytes = Self.encodedSize(card) + 1
            guard size + bytes <= maxBytes else { break }
            size += bytes
            kept[index] = card
        }
        board.cards = cards.indices.compactMap { kept[$0] }
        let omitted = cards.indices.filter { kept[$0] == nil && cards[$0].column != .done }.count + (omittedCards ?? 0)
        board.omittedCards = omitted > 0 ? omitted : nil
        return board
    }

    static func encodedSize<T: Encodable>(_ value: T) -> Int {
        (try? ProtocolJSON.encoder().encode(value).count) ?? .max
    }

    /// 最多 `limit` 个字，也不超过 `limit * 4` 字节：一个「字」可以带任意多个组合符号，只数字数挡不住。
    static func clipped(_ text: String, _ limit: Int) -> String {
        guard text.count > limit || text.utf8.count > limit * 4 else { return text }
        var result = ""
        var bytes = "…".utf8.count
        for character in text.prefix(limit - 1) {
            bytes += character.utf8.count
            if bytes > limit * 4 { break }
            result.append(character)
        }
        return result + "…"
    }
}

extension TeamBoard.Card {
    fileprivate var clipped: TeamBoard.Card {
        var card = self
        card.title = TeamBoard.clipped(title, TeamBoard.titleLimit)
        card.goal = TeamBoard.clipped(goal, TeamBoard.goalLimit)
        card.wait?.detail = wait?.detail.map { TeamBoard.clipped($0, TeamBoard.waitDetailLimit) }
        if let result { card.result?.summary = TeamBoard.clipped(result.summary, TeamBoard.resultSummaryLimit) }
        card.batons = Array(batons.suffix(TeamBoard.maxBatonsPerCard))
        return card
    }
}

/// 协议 3.13：推送里说的是哪张卡片（`Notify.teamCard`）。手机据此按自己的语言写文案、点开后直达那张卡片。
/// 没有 `revision`：点头必须先看到卡片，通知上不放按钮。
public struct TeamCardNotice: Codable, Hashable, Sendable {
    public var projectPath: String
    public var cardId: String
    public var title: String
    public var wait: TeamBoard.Wait

    public init(projectPath: String, cardId: String, title: String, wait: TeamBoard.Wait) {
        self.projectPath = projectPath
        self.cardId = cardId
        self.title = title
        self.wait = wait
    }

    /// 推送整条要塞进 APNs / FCM 的 4 KB，这一段编码后最多占这么多字节。
    public static let maxBytes = 1024

    /// 放得进推送的样子：标题截短，还放不下就不带 `detail`（`body` 里有同样的话）。nil = 路径太长，整段不带。
    public var fitted: TeamCardNotice? {
        var notice = self
        notice.title = TeamBoard.clipped(title, TeamBoard.titleLimit)
        if TeamBoard.encodedSize(notice) > Self.maxBytes { notice.wait.detail = nil }
        return TeamBoard.encodedSize(notice) <= Self.maxBytes ? notice : nil
    }
}

/// 协议 3.13：推送里说的是哪个团队自动暂停了（`Notify.teamPause`）。与卡片无关，点开进这个项目的看板。
public struct TeamPauseNotice: Codable, Hashable, Sendable {
    public var projectPath: String
    /// 团队名。
    public var name: String
    public var pause: TeamBoard.Pause

    public init(projectPath: String, name: String, pause: TeamBoard.Pause) {
        self.projectPath = projectPath
        self.name = name
        self.pause = pause
    }

    /// 放得进推送的样子，上限同 `TeamCardNotice.maxBytes`：团队名截短，还放不下就不带 `detail`。nil = 路径太长，整段不带。
    public var fitted: TeamPauseNotice? {
        var notice = self
        notice.name = TeamBoard.clipped(name, TeamBoard.titleLimit)
        if TeamBoard.encodedSize(notice) > TeamCardNotice.maxBytes { notice.pause.detail = nil }
        return TeamBoard.encodedSize(notice) <= TeamCardNotice.maxBytes ? notice : nil
    }
}
