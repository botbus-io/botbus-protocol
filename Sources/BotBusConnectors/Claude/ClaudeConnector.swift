import Foundation
#if canImport(os)
import os
#endif
import BotBusProtocol
import BotBusConnectorKit

/// Claude Code 连接器：hooks 负责"看见"，`claude -p` 负责"动手"。
///
/// 和 Codex 那边的形状完全不同，因为 Claude Code 没有 app-server：
/// - **看见**：用户装上 hooks 之后，Claude Code 在会话开始、提问、请求权限、空闲、停止、报错结束、会话退出时
///   各打一次本机回环 HTTP（`LocalHookServer`），本连接器把它们映射成 Task 状态。电脑上按停止没有 hook，
///   靠盯 transcript 末尾的中断标记补上（`checkTurnEndings`）。
/// - **动手**：`startTask` / `followUp` 各起一个 `claude -p` 子进程，从 stream-json 里认领 session id。
///   prompt 与审批都走 stdin / stdout 的 stream-json（`--permission-prompt-tool stdio`，见 `ClaudeControlRequest`）：
///   手机那一轮要人点头时不靠 PermissionRequest hook（2.1.268 之前的 `-p` 不发），hooks 没装也照样能审批。
/// - **补历史**：hooks 只看得见启动之后有动静的会话，所以每次启动时 `restoreRecentSessions()`
///   从 transcript 补回 7 天内的会话（`ClaudeSessionHistory`），只做一次，不轮询。
/// - **跟标题**：桌面 app 与 Claude Code 会给会话起名并写进 transcript，hook 负载里却没有。
///   hook 进来时顺手去 transcript 末尾看一眼（`refreshAppTitle`），标题跟 app 侧栏保持一致。
/// - **跟删除**：电脑上删会话没有 hook，所以每 `presenceSweepInterval` 秒核对一遍（`sweepPresence`）：
///   transcript 没了、桌面 App 里归档或删掉了的会话从列表里摘掉，手机上随之消失。
///
/// **所有权一拿就不放**：Claude 这一侧没有只读观察者（不像 Codex 有 `CodexObserver`），
/// 本连接器就是唯一权威，所以每个会话建出来就 `claimLive`，不再交还——
/// 交还了反而会被"该来源报告了空列表"的对账当成消失。
///
/// **手机任务带上 agent 工具**（spec 3.2）：`start` / `followUp` 都来自手机，app 给了可用的
/// `AgentToolsConfiguration` 时，子进程多三个环境变量与 `--append-system-prompt` / `--mcp-config` /
/// `--allowedTools`，session id 一到手就把 token 绑到任务上（`--resume` 分支出的新 id 也绑）。
public actor ClaudeConnector: TaskConnector {
    public nonisolated var kind: ConnectorKind { .claude }

    /// 内存里最多留多少个会话。超了丢最旧的——分片上限本来就是 200 条，留更多也传不出去。
    static let maxSessions = 200
    /// 等 `claude -p` 吐出 `system/init`（里面才有 session id）的上限。
    /// 命令回执只表示"后端已接受"，不该为了它等一整轮。
    /// 放宽到 60 秒的由来：Windows 上只装了 Claude 桌面版的电脑用它自带的 claude.exe，桌面版同时开着一堆会话时，
    /// 从起进程到 init 实测要 15–20 秒（4 核虚拟机，含 SessionStart hook），20 秒的上限会让手机上的新任务白白失败。
    /// 别的平台也一样：插件的启动 hook 可能就要几十秒，而到点会把进程结束掉，宁可多等。
    static let sessionIDTimeout: TimeInterval = 60
    /// 这一轮还没起好就被人停了。
    static let stoppedBeforeStart = ConnectorError("这一轮已经停止")
    /// `claude` 一行 init 都没吐就退出了（参数不认、没登录……）。新建时认它来决定要不要去掉 `--name` 重起。
    static let exitedWithoutSessionID = ConnectorError("claude 退出了，没有拿到 session id")
    /// `claude` 退出后最多再等 stdout 的 EOF 这么久。它起的后台进程（Bash 工具、MCP server）会继承 stdout，
    /// 它们不退，EOF 就不来；平常进程一退 EOF 就到，不靠这个上限。
    static let drainTimeout: TimeInterval = 2
    /// 标题上限，对齐协议里 Claude 取首条 prompt 截断 80 字。
    static let titleLimit = 80
    /// 只发图、不写字新建任务时的标题，与 `CodexConnector.imageOnlyTitle` 一致。仍记为占位，之后第一条带字的 prompt 会换掉它。
    static let imageOnlyTitle = "图片"
    static let lastMessageLimit = 500
    static let detailLimit = 2000
    /// 等 Claude 起名落盘的节奏（秒，每次尝试前先等这么久）。起名在第一条 prompt 之后异步进行，
    /// 这一轮里可能再没有别的 hook，所以追着看几次，累计约 100 秒。
    static let titleRetryDelays: [TimeInterval] = [0, 3, 10, 30, 60]
    /// 电脑上的会话还在跑时，隔多久看一眼 transcript 末尾有没有收尾标记（见 `checkTurnEndings`）。
    static let turnEndCheckInterval: TimeInterval = 30
    /// 收尾标记的时间比这一轮开始（Agent 收到 hook 的时刻）早多少以内仍算这一轮的。
    /// 更早的是上一轮留下的，不算。
    static let turnEndSlack: TimeInterval = 2
    /// 隔多久核对一次电脑上删掉、归档的会话（见 `sweepPresence`）。连着两轮不在才摘，手机上最多晚半分钟消失。
    static let presenceSweepInterval: TimeInterval = 15

    private static let log = PlatformLogger(subsystem: "io.botbus.agent", category: "claude")

    /// 标题从哪来。排后面的顶掉排前面的；Claude 起的名字同级也会被新值顶掉（桌面 app 里改了名）。
    enum TitleSource: Int, Comparable, Sendable {
        /// 项目名或「图片」占位——第一条带字的 prompt 来了要换掉。
        case placeholder
        /// 第一条 prompt 截断。
        case prompt
        /// Claude Code 自己生成的 `ai-title`（命令行、`claude -p` 会话）。
        case generated
        /// 桌面 app 侧栏上的标题（`custom-title`，app 起的或用户改的）。
        case named

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        /// 带着这个来源的新标题该不该顶掉 `current` 来源的旧标题。
        /// prompt 同级不换：标题是"这个会话在干什么"，不是"最后一句话"。
        func replaces(_ current: TitleSource) -> Bool {
            self > current || (self == current && self >= .generated)
        }
    }

    /// 一个 Claude 会话在本连接器眼里的全部状态。Task 由它算出来，而不是反过来。
    struct Session: Sendable {
        var sessionID: String
        var projectPath: String
        var title: String
        var titleSource: TitleSource
        var status: TaskStatus {
            // 失败原因只属于这一次 failed：新一轮开始、正常收尾、中断都撤掉。
            didSet { if status != .failed { failureDiagnosis = nil } }
        }
        var origin: TaskOrigin
        var lastMessage: String?
        var pendingRequest: PendingRequest?
        var startedAt: String
        var updatedAt: String
        /// hook 报过的 transcript 路径；看收尾标记要用。
        var transcriptPath: String?
        /// 这一轮从什么时候算起：进入 running / waitingApproval 的时刻。
        var turnStartedAt: Date?
        /// transcript 里最近一次用的模型，换成模型列表里的 id（`displayModel`），只用来显示。
        var model: String?
        /// 上面那个模型在 transcript 里的完整名字（`claude-opus-5-5`）：模型列表换了（问到 claude 自己报的那份、
        /// 换了一份 claude）时按它重新对一遍 `model`。
        var transcriptModel: String?
        /// 协议 3.2：手机选过的模型与思考强度。之后每次 `--resume` 都带上——`claude -p` 不记得上一轮的 `--model`。
        var chosenModel: String?
        var chosenEffort: String?
        /// 协议 3.7：这一次 failed 的原因，在失败处由错误原文得出（StopFailure 的类别与详情、报错的 `result` 行、
        /// 起不了进程的错误），不由 `lastMessage` 推——那可能是 agent 自己说的最后一段话。
        var failureDiagnosis: FailureDiagnosis?

        /// 一轮正跑着：没有 hook 能保证把它收尾（中断不发 Stop），得盯着。
        var isMidTurn: Bool { status == .running || status == .waitingApproval }
    }

    private let store: TaskStore
    private let paths: ClaudePaths
    private let binary: @Sendable () -> String?
    private let directoryProbe: DirectoryProbe
    /// 本机 `claude --help` 认的强度；nil = CLI 不可用，不报 models。
    private var supportedEfforts: [String]?
    /// 问 `claude` 它有哪些模型（`ClaudeModels.list`）。nil = 不问，只报写死的别名（测试、没传的调用方）。
    private let modelLister: ModelLister?
    private let accountEnvironment: @Sendable () throws -> [String: String]
    private let commandLister: CommandLister?
    /// 目录 → 问到的斜杠命令。
    private var commandLists: [String: (commands: [AgentCommand], at: Date)] = [:]
    /// `claude` 自己报的模型列表；nil = 没问或没问到，退回写死的别名（`ClaudeModels.options`）。
    private var listedModels: [ClaudeListedModel]?
    /// 上一次问列表（问没问到都算）的时间，与当时那份 claude（软链接解析到底的路径）。
    private var modelsListedAt: Date?
    private var modelsListedBinary: String?
    /// 正在问的那一次；同时只问一次，后来的等它。
    private var modelListing: Task<Void, Never>?
    /// `supportedEfforts` 是哪一份 claude 报的（软链接解析到底的路径）。挑中的那份换了（升级、桌面 app
    /// 更新了自带的那份）就重读一次，见 `refreshSupportedEfforts`。
    private var effortsBinary: String?
    private let now: @Sendable () -> Date
    private let tools: @Sendable () -> AgentToolsConfiguration?
    private let registry: TaskContextRegistry
    /// 逐字输出送到这里给桌面对话页看；nil = 没人看。
    private let progress: TurnProgressHub?
    /// 有没有人能在别处替终端里的会话批审批（配对了手机）。见 `holdForApproval`。
    private let hasRemoteApprover: @Sendable () async -> Bool
    /// 本机的 claude 认不认 `--include-partial-messages`，和 `supportedEfforts` 一起从 `--help` 里读。
    private var supportsPartialMessages: Bool
    /// 认不认 `--session-id` / `--settings`，同上。
    private var supportsSessionID: Bool
    private var supportsSettings: Bool

    private var sessions: [String: Session] = [:]
    /// 挂起的审批：requestId → 从哪条路回答（电脑上会话的 hook 响应，或自己子进程的 stdin）。
    private var holds: [String: PendingHold] = [:]
    /// 自己起的 `claude -p` 的 stdin，按 session id。控制协议的回答写这里，这一轮 `result` 后关掉。
    private var controls: [String: ClaudeControlChannel] = [:]
    /// 手机那一轮里等审批的上限；到点按拒绝回（绝不能变成允许），这一轮接着跑。
    private let approvalTimeout: TimeInterval

    /// 一条挂着等手机回答的审批。`token` 分辨同一个 requestId 先后挂的两次，超时只收自己那一次。
    struct PendingHold: Sendable {
        enum Channel: Sendable {
            /// 电脑上的会话：挂住的 PermissionRequest hook 响应。
            case hook(LocalHookServer.Hold)
            /// 本连接器自己的 `claude -p`：控制协议，回答写进它的 stdin。`input` 是原入参，允许时带回。
            case control(ClaudeControlChannel, requestID: String, input: Data)
        }
        let channel: Channel
        /// 能「以后都允许」时，范围与选了它要带回去的那份。
        var always: (grant: ApprovalGrant, updates: Data)?
        let token = UUID()

        var isControl: Bool {
            if case .control = channel { return true }
            return false
        }

        func isOn(_ stdin: ClaudeControlChannel) -> Bool {
            if case .control(let channel, _, _) = channel { return channel === stdin }
            return false
        }

        /// 送出回答；送不到（hook 已超时、这一轮已结束）返回 false。
        func answer(_ decision: ClaudePermissionDecision, always: Bool = false) -> Bool {
            switch channel {
            case .hook(let hold):
                return hold.answer(.json(ClaudeHookOutput.permission(decision)))
            case .control(let stdin, let requestID, let input):
                return stdin.send(ClaudeControlOutput.response(requestID: requestID, decision: decision,
                                                               originalInput: input,
                                                               updatedPermissions: always ? self.always?.updates : nil))
            }
        }

        /// 没人会回答了（停机、会话收尾、超时）：hook 回空，由 Claude Code 自己处理；
        /// 控制协议没有"交还给电脑"这一说，只能拒绝——绝不能变成允许。
        func release(_ message: String) {
            switch channel {
            case .hook(let hold): _ = hold.answer(.noContent)
            case .control: _ = answer(.deny(message: message))
            }
        }
    }
    /// 其中是 `AskUserQuestion` 的那些：requestId → 哪个会话、问了什么（回答时要原样带回入参）。
    private var questionHolds: [String: QuestionHold] = [:]

    struct QuestionHold: Sendable {
        var sessionID: String
        var asked: ClaudeAskedQuestions
    }
    /// 手机那一轮里超时收掉的卡片，按 requestId。手机上的旧卡片晚一步点到时改发续聊（`answerLate`），
    /// 最多留 `lateRequestLimit` 条。电脑上的会话超时后卡片本来就留着，不记在这里。
    private var lateRequests: [String: ClaudeLateRequest] = [:]
    static let lateRequestLimit = 64
    /// 我们自己起的子进程，`interrupt` 要靠它发 SIGINT。桌面上用户自己开的会话不在这里。
    private var ownProcesses: [String: Process] = [:]
    /// 自己那一轮还在跑时到达的续聊，按 session 排队；上一轮结束（`finish`）后依次 `--resume`。
    private var queued: [String: [QueuedTurn]] = [:]
    /// 正在起 `--resume`、还没拿到 session id 的会话。这几秒里 `ownProcesses` 还没登记，
    /// 期间到达的续聊同样要排队（actor 在等 id 时会重入）。
    private var launching: Set<String> = []
    /// 起好了、还没拿到 session id 的进程，键是续聊的会话；新建的还没有 id，用 `new:` 开头的临时键。
    private var startingProcesses: [String: Process] = [:]
    /// 人要停、进程还没退出的会话：状态照旧是运行中，审批一律拒绝，退出之后（`finish`）才记 interrupted。
    private var stopping: Set<String> = []
    private var stopTiming = PlatformProcess.StopTiming()
    private var sessionIDLimit = ClaudeConnector.sessionIDTimeout
    /// 结束上次崩溃留下的 claude（`ProcessLedger`）。每次运行只等第一回，见 `reclaimLeftovers`。
    private var leftoverCleanup: Task<Void, Never>?
    /// 最近一次 `publish` 的那一趟：后来的等它推完再推，见 `publish(notify:)`。
    private var lastPublish: Task<Void, Never>?
    /// `--resume` 分支出新 session 后，旧 session id 就放在这里。
    /// 之后从桌面来的 hook 事件照样带着旧 id，如果放行就会把旧会话重新拉进列表，
    /// 用户在手机上又看到两条——所以这里拦截，让旧会话安静地留在电脑上。
    private var superseded: Set<String> = []

    /// 一条排队的续聊。图在收到时就读好（读不到当场报错），轮到它时直接写进 stdin。
    struct QueuedTurn: Sendable {
        var prompt: String
        var input: Data
        var hasImages: Bool
        /// 这一轮的 `--model` / `--effort`，收到时就定下来（排队期间再换，只影响之后收到的续聊）。
        var model: String? = nil
        var effort: String? = nil
    }
    /// 正在追 transcript 标题的会话。同一会话同时只跑一个。
    private var titleRefreshes: [String: Task<Void, Never>] = [:]
    /// 不认 `--name` 的 claude（软链接解析到底的路径）：之后新建时直接不带名字，免得每次多起一个失败的进程。
    /// 升级后路径变了，自然再试一次。
    private var binaryWithoutName: String?
    private let titleRetryDelays: [TimeInterval]
    /// 盯收尾标记的循环；没有要盯的会话时自己退出。
    private var turnEndCheck: Task<Void, Never>?
    private let turnEndCheckInterval: TimeInterval
    /// 核对电脑上删掉、归档的会话的循环：`restoreRecentSessions` 起，`stop()` 停。
    private var presenceSweep: Task<Void, Never>?
    private let presenceSweepInterval: TimeInterval
    /// 见过 transcript 的会话。之后 transcript 不在了才算删了——刚开的会话可能还没写盘。
    private var transcriptSeen: Set<String> = []
    /// 上一轮核对时 transcript 已经不在的会话。连着两轮不在才摘：正在写的会话删了文件会被重新建出来。
    private var transcriptMissing: Set<String> = []
    /// 在桌面 App 里有过记录的会话 → 记录所在的账号目录。记录没了（账号目录还在）就是在桌面 App 里删了。
    private var desktopRecorded: [String: String] = [:]
    /// 上一轮核对时桌面记录已经没了的会话。删除是永久隐藏，同样连着两轮才算。
    private var desktopMissing: Set<String> = []
    /// 桌面 App 里归档了的会话：同 Codex 的归档，不进列表，hook 也不收；取消归档之后有动静或重启时回来。
    private var desktopArchived: Set<String> = []
    private var desktopRecordCache: [String: ClaudeDesktopSessionIndex.Record] = [:]
    /// 各别名见过的最新版本，撑起手机上「Opus 5.5」里的版本号（见 `ClaudeModels`）。
    /// 初始为空——启动时补历史会话就会从 transcript 里填上常用模型的版本。
    private var modelVersions: [String: [Int]] = [:]
    /// 模型列表改过、还没随快照发出去（任务事件不带连接器信息）。
    private var modelsChanged = false
    private var registrationGate: (@Sendable () async -> Void)?

    /// - Parameters:
    ///   - tools: 每次起子进程时现取；nil 或不可用 = 不注入 agent 工具。
    ///   - registry: 签发与绑定 task token；app 里与本机工具服务器共用同一个实例。
    ///   - titleRetryDelays: nil = `ClaudeConnector.titleRetryDelays`；测试传短的。
    ///   - turnEndCheckInterval: nil = `ClaudeConnector.turnEndCheckInterval`；测试传短的。
    ///   - presenceSweepInterval: nil = `ClaudeConnector.presenceSweepInterval`；测试直接调 `sweepPresence()`。
    ///   - approvalTimeout: nil = `LocalHookServer.defaultHoldTimeout`（与 hook 挂起同一个上限）；测试传短的。
    ///   - progress: 逐字输出的去处；nil = 不要逐字输出，也不加 `--include-partial-messages`。
    ///   - hasRemoteApprover: 此刻有没有配对的手机；没有时不挂住终端里会话的审批。
    ///   - accountEnvironment: 每次起 `claude` 前现取、叠进子进程环境的变量（宿主用它换登录的账户）；
    ///     抛错时这一轮不起，不能悄悄用成别的账户。
    ///   - modelLister: 问 `claude` 有哪些模型；宿主传 `liveModelLister`，nil = 只报写死的别名。
    ///   - commandLister: 问一个目录里有哪些斜杠命令；宿主传 `liveCommandLister`，nil = 不列。
    public init(store: TaskStore,
                paths: ClaudePaths = ClaudePaths(),
                binary: @escaping @Sendable () -> String? = { ClaudePaths.detectClaudeBinary() },
                now: @escaping @Sendable () -> Date = { Date() },
                tools: @escaping @Sendable () -> AgentToolsConfiguration? = { nil },
                registry: TaskContextRegistry = TaskContextRegistry(),
                directoryProbe: DirectoryProbe = .live(),
                titleRetryDelays: [TimeInterval]? = nil,
                turnEndCheckInterval: TimeInterval? = nil,
                presenceSweepInterval: TimeInterval? = nil,
                approvalTimeout: TimeInterval? = nil,
                accountEnvironment: @escaping @Sendable () throws -> [String: String] = { [:] },
                modelLister: ModelLister? = nil,
                commandLister: CommandLister? = nil,
                progress: TurnProgressHub? = nil,
                hasRemoteApprover: @escaping @Sendable () async -> Bool = { true }) {
        self.store = store
        self.modelLister = modelLister
        self.accountEnvironment = accountEnvironment
        self.commandLister = commandLister
        self.paths = paths
        self.binary = binary
        self.directoryProbe = directoryProbe
        let executable = binary()
        let help = ClaudeModels.help(forBinary: executable)
        self.supportedEfforts = help.flatMap(ClaudeModels.efforts(inHelp:))
        self.supportsPartialMessages = help?.contains(Self.partialMessagesFlag) == true
        self.supportsSessionID = help?.contains("--session-id <") == true
        self.supportsSettings = help?.contains("--settings <") == true
        self.progress = progress
        self.hasRemoteApprover = hasRemoteApprover
        self.effortsBinary = executable.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        self.now = now
        self.tools = tools
        self.registry = registry
        self.titleRetryDelays = titleRetryDelays ?? Self.titleRetryDelays
        self.turnEndCheckInterval = turnEndCheckInterval ?? Self.turnEndCheckInterval
        self.presenceSweepInterval = presenceSweepInterval ?? Self.presenceSweepInterval
        self.approvalTimeout = approvalTimeout ?? LocalHookServer.defaultHoldTimeout
        store.connectors.setModels(supportedEfforts.map { ClaudeModels.options(versions: [:], efforts: $0) },
                                   for: .claude)
    }

    /// 报给手机的模型列表：`claude` 自己报的那份；没问到时是写死的别名（版本号来自见过的 transcript，强度来自本机 CLI）。
    private var modelOptions: [ModelOption]? {
        if let listedModels { return listedModels.map(\.option) }
        return supportedEfforts.map { ClaudeModels.options(versions: modelVersions, efforts: $0) }
    }

    /// transcript 里的完整模型名换成模型列表里的 id；列表里没有的是 nil（手机显示「默认」）。
    private func displayModel(_ name: String) -> String? {
        if let listedModels { return ClaudeModels.optionId(forTranscriptModel: name, in: listedModels) }
        return ClaudeModels.optionId(forTranscriptModel: name)
    }

    /// 停连接器：放掉所有挂起的审批（让 Claude Code 回落到自己的弹窗，而不是干等；自己的子进程里按拒绝回），
    /// 并终止我们自己起的子进程，等它们真的退出（最多几秒）才返回。
    public func stop() async {
        for hold in holds.values { hold.release("BotBus 已停止，这次没有执行") }
        holds.removeAll()
        for stdin in controls.values { stdin.close() }
        controls.removeAll()
        questionHolds.removeAll()
        queued.removeAll()
        let processes = Array(ownProcesses.values) + Array(startingProcesses.values)
        ownProcesses.removeAll()
        startingProcesses.removeAll()
        stopping.removeAll()
        superseded.removeAll()
        for refresh in titleRefreshes.values { refresh.cancel() }
        titleRefreshes.removeAll()
        turnEndCheck?.cancel()
        turnEndCheck = nil
        presenceSweep?.cancel()
        presenceSweep = nil
        transcriptMissing.removeAll()
        desktopMissing.removeAll()
        let timing = stopTiming
        await withTaskGroup(of: Void.self) { group in
            for process in processes {
                group.addTask { await PlatformProcess.stop(process, interrupting: false, timing: timing) }
            }
        }
    }

    /// 解除配对之后连接器还在跑（桌面对话）：放掉挂着等手机的外部审批，Claude Code 立刻回落到自己的弹窗。
    /// 自己起的那些轮次不动，桌面上还能回答。
    public func releaseExternalApprovals() async {
        let external = holds.filter { !$0.value.isControl }
        guard !external.isEmpty else { return }
        for (requestID, hold) in external {
            holds.removeValue(forKey: requestID)
            questionHolds.removeValue(forKey: requestID)
            hold.release("")
            _ = settle(requestID)
        }
        await publish()
    }

    /// 手机发起新一轮之前看一眼挑中的 claude 换没换：换了就重读它认的强度，之前问到的模型列表是另一份 claude 的、
    /// 丢掉（先退回别名，`refreshModels(for:)` 接着重问）；变了下一次 `publish` 补发快照。
    /// 没换时只是找一遍可执行文件（版本号有缓存），不起进程。
    private func refreshSupportedEfforts() {
        let executable = binary()
        let resolved = executable.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        guard resolved != effortsBinary else { return }
        effortsBinary = resolved
        let help = ClaudeModels.help(forBinary: executable)
        supportsPartialMessages = help?.contains(Self.partialMessagesFlag) == true
        supportsSessionID = help?.contains("--session-id <") == true
        supportsSettings = help?.contains("--settings <") == true
        let efforts = help.flatMap(ClaudeModels.efforts(inHelp:))
        guard efforts != supportedEfforts || listedModels != nil else { return }
        supportedEfforts = efforts
        listedModels = nil
        remapSessionModels()
        if store.connectors.setModels(modelOptions, for: .claude) { modelsChanged = true }
    }

    // MARK: - 模型列表

    /// 问 `claude` 有哪些模型，签名见 `ClaudeModels.list(binary:)`；问不到返回 nil。
    public typealias ModelLister = @Sendable (_ binary: String, _ environment: [String: String]) async -> [ClaudeListedModel]?

    /// 真的去问本机的 `claude`（起一次不带 prompt 的 `claude -p`，不花 token、不留会话）。
    public static let liveModelLister: ModelLister = { await ClaudeModels.list(binary: $0, environment: $1) }

    /// 问 `claude` 在一个目录里有哪些斜杠命令，见 `ClaudeCommands`；问不到返回 nil。
    public typealias CommandLister = @Sendable (_ binary: String, _ environment: [String: String],
                                                _ directory: String) async -> [AgentCommand]?
    public static let liveCommandLister: CommandLister = {
        await ClaudeCommands.list(binary: $0, environment: $1, directory: $2)
    }

    /// 问到的命令用多久：打一个 `/` 要等一秒多，不能每次都问；自己新写的命令也不能一直不出现。
    static let commandListTTL: TimeInterval = 5 * 60

    public func commands(workingDirectory: String) async -> [AgentCommand] {
        guard let commandLister, let executable = binary(), let account = try? accountEnvironment() else { return [] }
        if let cached = commandLists[workingDirectory], now().timeIntervalSince(cached.at) < Self.commandListTTL {
            return cached.commands
        }
        guard let commands = await commandLister(executable, account, workingDirectory) else {
            return commandLists[workingDirectory]?.commands ?? []
        }
        commandLists[workingDirectory] = (commands, now())
        return commands
    }

    /// 问到的列表用多久：别名会随 Claude Code 升级指到新模型，换账号后能用的模型也会变。
    static let modelListTTL: TimeInterval = 30 * 60
    /// 这一轮选的模型不在列表里时会现问一次；刚问过（这么久以内）就不再问，免得每次都等一个注定一样的答案。
    static let modelListRetryInterval: TimeInterval = 60

    /// 问一次 `claude` 的模型列表并换上。宿主在连接器起来后调一次；之后手机（或宿主）每次发起新一轮时，
    /// 过期了、换了 claude、选了列表里没有的模型都会自己重问（`refreshModels(for:)`）。没传 `modelLister` 时什么都不做。
    public func refreshModels() async {
        if let modelListing {
            await modelListing.value
            return
        }
        refreshSupportedEfforts()
        guard let modelLister, let executable = binary(), let account = try? accountEnvironment() else { return }
        let resolved = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        let listing = Task { [weak self] in
            let listed = await modelLister(executable, account)
            await self?.applyListedModels(listed, binary: resolved)
        }
        modelListing = listing
        await listing.value
    }

    /// 换了登录的账户：之前问到的模型列表是上一个账户的，丢掉重问。正在跑的轮次不受影响，下一轮起用新账户。
    public func accountChanged() async {
        await modelListing?.value
        listedModels = nil
        modelsListedAt = nil
        commandLists = [:]
        remapSessionModels()
        if store.connectors.setModels(modelOptions, for: .claude) { modelsChanged = true }
        await refreshModels()
        await publish(notify: false)
    }

    /// 这次问到的换上；没问到（nil）时同一份 claude 之前问到的留着——多半是一时的（超时、刚好没网）。
    private func applyListedModels(_ listed: [ClaudeListedModel]?, binary: String) async {
        modelListing = nil
        modelsListedAt = now()
        modelsListedBinary = binary
        // 问的时候挑中的 claude 已经换了：这份答案是旧的那份的，不用（`refreshModels(for:)` 见路径对不上会重问）。
        guard binary == effortsBinary else { return }
        guard let listed, !listed.isEmpty, listed != listedModels else { return }
        listedModels = listed
        remapSessionModels()
        if store.connectors.setModels(modelOptions, for: .claude) { modelsChanged = true }
        // 没有任务事件在路上：自己推一次，把换了 id 的会话与新的模型列表发出去。
        await publish(notify: false)
    }

    /// 模型列表换了：会话上显示用的模型按 transcript 里的完整名字重新对一遍。
    private func remapSessionModels() {
        for (id, session) in sessions {
            guard let name = session.transcriptModel else { continue }
            sessions[id]?.model = displayModel(name)
        }
    }

    /// 手机（或宿主）发起新一轮之前：看一眼 claude 换没换，模型列表该不该重问。
    /// 这一轮选的模型不在手头的列表里（还没问到、刚换了 claude、Claude Code 新上了模型）就现问一次再判；
    /// 只是过期了的在后台重问，不让这一轮等。
    private func refreshModels(for selection: ModelSelection) async {
        refreshSupportedEfforts()
        guard modelLister != nil else { return }
        let age = modelsListedAt.map { now().timeIntervalSince($0) }
        let stale = modelsListedBinary != effortsBinary || age.map { $0 > Self.modelListTTL } ?? true
        if let model = selection.model, ClaudeModels.option(model, in: modelOptions ?? []) == nil,
           stale || (age ?? .infinity) > Self.modelListRetryInterval {
            await refreshModels()
        } else if stale, modelListing == nil {
            Task { await self.refreshModels() }
        }
    }

    /// 见到一个完整模型名：版本比记着的新就更新手机上的模型列表，下一次 `publish` 补发快照。
    private func noteModel(_ name: String) {
        guard ClaudeModels.note(transcriptModel: name, in: &modelVersions), let modelOptions,
              store.connectors.setModels(modelOptions, for: .claude) else { return }
        modelsChanged = true
    }

    // MARK: - Hook 入口

    /// `LocalHookServer` 把 `/hooks/claude` 的请求交到这里。
    ///
    /// 除 `PermissionRequest` 之外一律立刻回空——hook 脚本挂在 Claude Code 的主流程上，
    /// 多等一毫秒都是在拖慢用户敲下回车之后的反应。
    public func handleHook(_ request: LocalHookServer.Request) async -> LocalHookServer.Reply {
        guard let event = ClaudeHookEvent(json: request.body) else { return .now(.noContent) }
        guard !event.sessionID.isEmpty else { return .now(.noContent) }
        // 被分支取代的旧会话：桌面 hook 继续来，但 BotBus 不再管它。
        // 放行的话会重建已移除的会话，手机上又变成两条。
        guard !superseded.contains(event.sessionID) else { return .now(.noContent) }
        // 桌面 App 里归档了的会话不进列表；放行的话这里建出来、下一轮核对又摘掉，手机上一闪一闪。
        guard !desktopArchived.contains(event.sessionID) else { return .now(.noContent) }

        switch event.kind {
        case .sessionStart:
            // 打开、恢复（桌面 app 里点开一个旧会话就算）、`/clear`、压缩上下文都发 SessionStart，
            // 它不代表开始干活——干活从 UserPromptSubmit 算，否则点开过的会话会一直挂着"运行中"。
            // 所以状态不动、也不顶 updatedAt；没见过的会话不建（和补历史一样，不收没有 prompt 的空会话）。
            guard var session = sessions[event.sessionID] else { return .now(.noContent) }
            if let path = event.transcriptPath, !path.isEmpty { session.transcriptPath = path }
            sessions[event.sessionID] = session
            guard !event.cwd.isEmpty, event.cwd != session.projectPath else { return .now(.noContent) }
            apply(event) { session, event in session.projectPath = event.cwd }
        case .userPromptSubmit:
            apply(event) { session, event in
                session.status = .running
                session.pendingRequest = nil
                session.turnStartedAt = self.now()
                // 桌面 app 会在人敲的话前面拼几段 `<system-reminder>`，hook 拿到的是拼好的整串。
                if session.titleSource == .placeholder,
                   let prompt = event.prompt.map({ ClaudeMessageReader.stripInjectedBlocks($0).trimmed }),
                   !prompt.isEmpty {
                    session.title = String(prompt.prefix(Self.titleLimit))
                    session.titleSource = .prompt
                }
            }
        case .notification:
            switch event.notificationType {
            case "idle_prompt", "agent_needs_input":
                apply(event) { session, _ in session.status = .waitingInput }
            default:
                // `permission_prompt` 与 PermissionRequest 说的是同一件事，那边已经建过
                // pendingRequest 了；在这儿再动一次只会多推一条通知。其余类型与任务状态无关。
                return .now(.noContent)
            }
        case .stop:
            let name = event.transcriptPath.flatMap { ClaudeModels.lastModel(inTranscriptAt: $0) }
            if let name { noteModel(name) }
            let model = name.flatMap { displayModel($0) }
            apply(event) { session, event in
                session.status = .completed
                session.pendingRequest = nil
                if let text = self.finalMessage(for: event) { session.lastMessage = text }
                // 读到了名字就照它记，哪怕列表里没有这个模型（记成 nil，手机显示「默认」，不留着上一轮的）。
                if let name {
                    session.transcriptModel = name
                    session.model = model
                }
            }
        case .stopFailure:
            apply(event) { session, event in
                // failed 再 failed 时 `status` 的 didSet 不撤原因；先记下是不是已经 failed，下面才分得清「留着」与「本来就没有」。
                let wasFailed = session.status == .failed
                session.status = .failed
                session.pendingRequest = nil
                if let text = (event.lastAssistantMessage ?? event.errorDetails ?? event.error)?.trimmed, !text.isEmpty {
                    session.lastMessage = String(text.prefix(Self.lastMessageLimit))
                }
                // 迟到的 StopFailure 类别认不出（`unknown`、`server_error`）时，不能抹掉 `finish` 已从报错原文认出的原因。
                session.failureDiagnosis = ClaudeFailure.diagnosis(category: event.error, details: event.errorDetails)
                    ?? (wasFailed ? session.failureDiagnosis : nil)
            }
        case .sessionEnd:
            return await endSession(event)
        case .permissionRequest:
            return await holdForApproval(event)
        }
        await publish()
        return .now(.noContent)
    }

    /// `SessionEnd`：会话进程退出了。一轮跑到一半（含挂着审批、提问）被关掉记 interrupted；
    /// 空闲等输入的记 completed——没人在等了。已经收尾的不动。
    /// 本连接器自己起的 `claude -p` 退出时也会发，那边由 `finish` 按进程结果收尾，这里不插手。
    private func endSession(_ event: ClaudeHookEvent) async -> LocalHookServer.Reply {
        guard let session = sessions[event.sessionID], !isOwnTurn(event.sessionID) else { return .now(.noContent) }
        let cutOff = session.isMidTurn || (session.status == .waitingInput && session.pendingRequest != nil)
        guard cutOff || session.status == .waitingInput else { return .now(.noContent) }
        releaseHold(for: session)
        apply(event) { session, _ in
            session.status = cutOff ? .interrupted : .completed
            session.pendingRequest = nil
        }
        // 关掉一个空闲会话不是"任务完成"，不推通知；interrupted 本来就不推。
        await publish(notify: false)
        return .now(.noContent)
    }

    /// 本连接器自己起的那一轮还没收尾（含起进程到拿到 session id 的几秒）。看登记而不是 `isRunning`：
    /// 进程退出到 `finish` 摘掉登记之间到达的 SessionEnd 若抢先记了 interrupted，`finish` 就改不回 completed 了。
    func isOwnTurn(_ sessionID: String) -> Bool {
        launching.contains(sessionID) || ownProcesses[sessionID] != nil
    }

    /// 会话已经收尾了，还挂着的审批 / 提问没人会再收：hook 回空把脚本放掉，自己的子进程里按拒绝回。
    private func releaseHold(for session: Session) {
        guard let requestID = session.pendingRequest?.id else { return }
        questionHolds.removeValue(forKey: requestID)
        holds.removeValue(forKey: requestID)?.release("这一轮已经结束")
    }

    /// `PermissionRequest`：建 pendingRequest，然后把 HTTP 响应挂住，等手机上点允许或拒绝。
    ///
    /// 超时回落成"没有意见"（空响应），Claude Code 于是弹它自己的权限框。
    /// 这正是 hook 脚本 `--max-time` 想要的行为，两边必须说同一件事。
    ///
    /// `AskUserQuestion` 不是"批不批"而是"选哪个"：建成带 `questions` 的 `.input` 请求，任务记 `waitingInput`，
    /// 手机选好了经 `approve` 带 `answers` 回来，或者直接打字经 `followUp` 回来（见 `answerQuestion`）。
    ///
    /// 本连接器替手机跑的那一轮（`isOwnTurn`）不走这里：审批经控制协议到 `handleControl`，
    /// 那边管自动批准（协议 3.3）。hook 与控制协议并行、先答者生效，所以这里立刻回空，免得同一次审批两张卡。
    private func holdForApproval(_ event: ClaudeHookEvent) async -> LocalHookServer.Reply {
        if isOwnTurn(event.sessionID) { return .now(.noContent) }
        // 没配对也会跑（桌面对话）：这时没有手机来回答，挂住只会让终端里的人白等到超时。
        guard await hasRemoteApprover() else { return .now(.noContent) }
        let requestID = event.toolUseID ?? UUID().uuidString
        let hold = LocalHookServer.Hold(timeout: LocalHookServer.defaultHoldTimeout)
        let pending = PendingHold(channel: .hook(hold))
        // 先登记再发布：发布要 await，手机若在这之间就回答了，得找得到这条 hold。
        holds[requestID] = pending
        pend(event, requestID: requestID, toolName: event.toolName, detail: event.toolInput, asked: event.askedQuestions)
        await publish()

        // hold 超时后只收掉 holds 里的条目（让 PermissionRequest 路径直接报错），
        // 但保留 questionHolds 和 pendingRequest：卡片不消失，
        // 用户迟到的回答能走 followUp 送进去。
        Task {
            try? await Task.sleep(for: .seconds(LocalHookServer.defaultHoldTimeout + 1))
            if self.holds[requestID]?.token == pending.token { self.holds.removeValue(forKey: requestID) }
        }

        return .hold(hold)
    }

    /// 给会话挂上一条待处理的审批或提问（hook 与控制协议共用）。
    private func pend(_ event: ClaudeHookEvent, requestID: String, toolName: String?, detail: String?,
                      asked: ClaudeAskedQuestions?) {
        if let asked { questionHolds[requestID] = QuestionHold(sessionID: event.sessionID, asked: asked) }
        apply(event) { session, _ in
            if let asked {
                session.status = .waitingInput
                session.pendingRequest = PendingRequest(id: requestID, kind: .input, summary: asked.summary,
                                                        question: asked.plainText, questions: asked.questions,
                                                        summaryPhrase: asked.summaryPhrase)
            } else {
                session.status = .waitingApproval
                // 摘要是工具名（`Bash`、`Edit`）；hook 没给工具名时才是电脑写的「请求权限」（协议 3.11 带短语）。
                let summaryPhrase = toolName == nil ? RequestPhrase.requestPermission() : nil
                session.pendingRequest = PendingRequest(
                    id: requestID,
                    kind: .permission,
                    summary: toolName ?? summaryPhrase?.chineseText ?? "",
                    detail: detail.map { String($0.prefix(Self.detailLimit)) },
                    summaryPhrase: summaryPhrase)
            }
        }
    }

    // MARK: - 控制协议（手机那一轮的审批）

    /// 自己起的 `claude -p` 在 stdout 发来的控制请求（见 `ClaudeControlRequest`）。
    ///
    /// `can_use_tool`：项目开着自动批准（协议 3.3）且不是 `AskUserQuestion` 时立刻放行，不建 pendingRequest、不推通知；
    /// 否则与 hook 一样建审批 / 提问，回答写回这个进程的 stdin。手机一直不回，`approvalTimeout` 到点按拒绝回——
    /// 不能变成允许，也不能一直挂着让这一轮卡死。
    private func handleControl(_ line: Data, sessionID: String?, stdin: ClaudeControlChannel,
                               workingDirectory: String) async {
        guard let request = ClaudeControlRequest(line: line) else { return }
        switch request {
        case .unsupported(let requestID, let subtype):
            Self.log.info("claude 发来不认识的控制请求 \(subtype, privacy: .public)")
            stdin.send(ClaudeControlOutput.error(requestID: requestID, message: "BotBus 不处理 \(subtype)"))
        case .cancel(let requestID):
            // claude 不等了（这一轮被打断之类）：卡片收掉。
            guard let key = holds.first(where: { entry in
                if case .control(let channel, let id, _) = entry.value.channel { return channel === stdin && id == requestID }
                return false
            })?.key else { return }
            holds.removeValue(forKey: key)
            questionHolds.removeValue(forKey: key)
            if settle(key) { await publish() }
        case .canUseTool(let requestID, let toolName, let input, let toolUseID, let suggestions):
            guard let sessionID else {
                // init 之前不会有工具调用；真遇到了也归不到任务上，只能拒绝。
                stdin.send(ClaudeControlOutput.response(requestID: requestID,
                                                        decision: .deny(message: "BotBus 还没认出这个会话"),
                                                        originalInput: input))
                return
            }
            // 管道已经关了（起会话超时、正在结束它）：回答送不到，也不该再冒出一张卡片。
            guard stdin.isOpen else { return }
            let object = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any]
            let asked = ClaudeAskedQuestions(toolName: toolName, input: object)
            let cwd = sessions[sessionID]?.projectPath ?? workingDirectory
            let approved = asked == nil
                ? await store.autoApproves(taskId: taskId(for: sessionID), workingDirectory: cwd) : false
            // 人已经要停了：进程退出之前它想做什么都不放行，自动批准也不行。
            guard !stopping.contains(sessionID) else {
                stdin.send(ClaudeControlOutput.response(requestID: requestID, decision: .deny(message: "用户停止了这一轮"),
                                                        originalInput: input))
                return
            }
            if approved {
                Self.log.info("已开自动批准，放行 \(toolName, privacy: .public)")
                stdin.send(ClaudeControlOutput.response(requestID: requestID, decision: .allow(updatedInput: nil),
                                                        originalInput: input))
                return
            }
            let key = toolUseID ?? requestID
            var always = asked == nil
                ? suggestions?.grant(toolName: toolName, input: object, workingDirectory: cwd) : nil
            // 改文件的「以后都允许」记在项目上。「不在项目中」没有项目可记；会话有自己的审批方式时，记到项目上
            // 等于把它的放权漏给同项目的所有对话。这两种只能一条条来。
            if always?.grant == .edits, await !editsBelongToProject(sessionID, cwd: cwd) { always = nil }
            await store.setApprovalGrant(always?.grant, requestId: key)
            guard !stopping.contains(sessionID) else {
                stdin.send(ClaudeControlOutput.response(requestID: requestID, decision: .deny(message: "用户停止了这一轮"),
                                                        originalInput: input))
                return
            }
            let pending = PendingHold(channel: .control(stdin, requestID: requestID, input: input), always: always)
            holds[key] = pending
            var event = ClaudeHookEvent.synthetic(kind: .permissionRequest, sessionID: sessionID, cwd: cwd)
            event.toolName = toolName
            pend(event, requestID: key, toolName: toolName, detail: ClaudeHookEvent.summarize(object), asked: asked)
            await publish()
            let timeout = approvalTimeout
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                await self.expire(key, token: pending.token)
            }
        }
    }

    private func editsBelongToProject(_ sessionID: String, cwd: String) async -> Bool {
        guard await store.sessionApproval(taskId: taskId(for: sessionID)) == nil else { return false }
        return await store.autoApproveProject(forWorkingDirectory: cwd) != nil
    }

    /// 控制协议里等太久的审批：按拒绝回，卡片收掉，这一轮接着跑（Claude 会说没拿到许可）。
    /// 卡片记进 `lateRequests`：手机上的旧卡片晚一步点到时改发续聊。
    private func expire(_ requestID: String, token: UUID) async {
        guard let hold = holds[requestID], hold.token == token else { return }
        holds.removeValue(forKey: requestID)
        questionHolds.removeValue(forKey: requestID)
        hold.release("用户一直没有回应，这次没有执行")
        if let session = sessions.values.first(where: { $0.pendingRequest?.id == requestID }),
           let request = session.pendingRequest {
            rememberLate(ClaudeLateRequest(sessionID: session.sessionID, request: request, transcriptPath: nil,
                                           since: now()), for: requestID)
        }
        if settle(requestID) { await publish() }
    }

    private func rememberLate(_ late: ClaudeLateRequest, for requestID: String) {
        lateRequests[requestID] = late
        while lateRequests.count > Self.lateRequestLimit,
              let oldest = lateRequests.min(by: { $0.value.since < $1.value.since })?.key {
            lateRequests.removeValue(forKey: oldest)
        }
    }

    /// 挂着 `requestID` 的会话收掉卡片、回到运行中。没有这样的会话返回 false。
    private func settle(_ requestID: String) -> Bool {
        guard let session = sessions.values.first(where: { $0.pendingRequest?.id == requestID }) else { return false }
        apply(ClaudeHookEvent.synthetic(kind: .userPromptSubmit, sessionID: session.sessionID,
                                        cwd: session.projectPath)) { session, _ in
            session.pendingRequest = nil
            session.status = .running
        }
        return true
    }

    /// 取 Stop 时的最后一条 assistant 文本。2.1.273 起负载里直接带（`last_assistant_message`），
    /// 没有时才去读 transcript——读不到就留空，绝不因此让这条 hook 失败。
    private func finalMessage(for event: ClaudeHookEvent) -> String? {
        if let text = event.lastAssistantMessage?.trimmed, !text.isEmpty {
            return String(text.prefix(Self.lastMessageLimit))
        }
        guard let path = event.transcriptPath else { return nil }
        return Self.lastAssistantText(inTranscriptAt: path).map { String($0.prefix(Self.lastMessageLimit)) }
    }

    /// 从 JSONL transcript 末尾往回找最后一条 assistant 文本。整段容错：
    /// 文件不在、某一行不是 JSON、结构变了，都只是返回 nil。
    static func lastAssistantText(inTranscriptAt path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
        for line in lines.reversed() {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            if let text = assistantText(object) { return text }
        }
        return nil
    }

    /// Claude Code 自己往 transcript 里补的填充行，不是对话：resume 一个上一轮没跑完的会话时，
    /// 它先插一条 `isMeta` 的 "Continue from where you left off."，再配一条 `model: "<synthetic>"` 的
    /// "No response requested."。API 报错（"Not logged in"、安全拦截）同样是 `<synthetic>`，
    /// 但带 `isApiErrorMessage`，那是用户该看到的，不算填充。
    /// 中断时它还会以 user 身份写一行 "[Request interrupted by user]"（没有任何标记），不能画成用户说的话；
    /// 中断本身看任务状态。
    static func isFiller(_ object: [String: Any]) -> Bool {
        if object["isMeta"] as? Bool == true { return true }
        if isInterruptionMarker(object) { return true }
        let message = object["message"] as? [String: Any]
        return message?["model"] as? String == "<synthetic>" && object["isApiErrorMessage"] as? Bool != true
    }

    /// 中断时以 user 身份写的那一行。
    static func isInterruptionMarker(_ object: [String: Any]) -> Bool {
        guard (object["type"] as? String) == "user",
              let text = plainText((object["message"] as? [String: Any])?["content"]) else { return false }
        return interruptionMarkers.contains(text.trimmed)
    }

    static let interruptionMarkers: Set<String> = [
        "[Request interrupted by user]",
        "[Request interrupted by user for tool use]",
    ]

    /// 只由文字块组成的内容拼成一段；含图片、工具结果等其他块时是 nil。
    private static func plainText(_ content: Any?) -> String? {
        if let text = content as? String { return text }
        guard let blocks = content as? [[String: Any]], !blocks.isEmpty,
              blocks.allSatisfy({ $0["type"] as? String == "text" }) else { return nil }
        return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    /// transcript 一行里的 assistant 文本（含过程说明）；不是 assistant 或没有文字就是 nil。
    /// 两种常见形状：{type:"assistant", message:{content:[{type:"text",text:…}]}} 与扁平的 {role:…,content:…}
    static func assistantText(_ object: [String: Any]) -> String? {
        let role = (object["type"] as? String) ?? (object["role"] as? String)
        guard role == "assistant", !isFiller(object) else { return nil }
        let content = (object["message"] as? [String: Any])?["content"] ?? object["content"]
        if let text = content as? String, !text.trimmed.isEmpty { return text.trimmed }
        guard let blocks = content as? [[String: Any]] else { return nil }
        // 过程说明（narration 思考块）桌面上当正文显示，与对话记录一致也算。
        let text = blocks.compactMap { $0["text"] as? String ?? ClaudeMessageReader.narrationText($0) }
            .joined(separator: "\n").trimmed
        return text.isEmpty ? nil : text
    }

    // MARK: - 启动补历史

    /// 把 `~/.claude/projects` 里 7 天内的会话补进来（见 `ClaudeSessionHistory`）。
    ///
    /// 连接器每次启动调一次。扫描放在后台线程，期间 hook 照常进来；合并时 hook 已经建过的会话
    /// 以 hook 为准，只补它还不知道的标题与最后一条消息。补进来的是基线，不推通知。
    public func restoreRecentSessions() async {
        startReclaiming()
        let directory = paths.projectsDirectory
        let roots = paths.desktopSessionsDirectories
        let current = now()
        let limit = Self.maxSessions
        let previousCache = desktopRecordCache
        let (entries, index, readCache) = await Task.detached(priority: .utility) {
            var cache = previousCache
            let entries = ClaudeSessionHistory.recentSessions(in: directory, now: current, limit: limit)
            let index = ClaudeDesktopSessionIndex.read(roots: roots, cache: &cache)
            return (entries, index, cache)
        }.value
        if let index {
            desktopRecordCache = readCache
            desktopArchived = index.archived
        }
        defer { startPresenceSweep() }
        // 桌面 App 里归档了的不补：同 Codex，归档的不进列表。
        let adopted = entries.filter { !desktopArchived.contains($0.sessionID) }
        guard !adopted.isEmpty else { return }
        for entry in adopted {
            adopt(entry, now: current)
            transcriptSeen.insert(entry.sessionID)
            if let account = index?.recorded[entry.sessionID] { desktopRecorded[entry.sessionID] = account }
        }
        pruneIfNeeded()
        await publish(notify: false)
    }

    private func adopt(_ entry: ClaudeSessionHistory.Entry, now current: Date) {
        let startedAt = ProtocolJSON.timestamp(entry.startedAt)
        if let name = entry.model { noteModel(name) }
        let model = entry.model.flatMap { displayModel($0) }
        if var session = sessions[entry.sessionID] {
            if let title = entry.title, entry.titleSource.replaces(session.titleSource) {
                session.title = title
                session.titleSource = entry.titleSource
            }
            if session.lastMessage == nil { session.lastMessage = entry.lastMessage }
            if session.transcriptModel == nil {
                session.transcriptModel = entry.model
                session.model = model
            }
            if startedAt < session.startedAt { session.startedAt = startedAt }
            sessions[entry.sessionID] = session
            return
        }
        var session = makeSession(id: entry.sessionID, projectPath: entry.projectPath, origin: .desktop)
        if let title = entry.title {
            session.title = title
            session.titleSource = entry.titleSource
        }
        // transcript 里看不出最后一轮是否正常结束；按 Stop 的映射记成已完成，超过 24 小时没动静按协议记 idle。
        session.status = current.timeIntervalSince(entry.updatedAt) > SessionFormatting.idleAfter ? .idle : .completed
        session.lastMessage = entry.lastMessage
        session.model = model
        session.transcriptModel = entry.model
        session.startedAt = startedAt
        session.updatedAt = ProtocolJSON.timestamp(entry.updatedAt)
        sessions[entry.sessionID] = session
    }

    // MARK: - 跟电脑上的删除

    private func startPresenceSweep() {
        guard presenceSweep == nil else { return }
        let interval = presenceSweepInterval
        presenceSweep = Task { [weak self] in
            while true {
                // 被 `stop()` 取消：那边已经清掉了句柄。
                guard (try? await Task.sleep(for: .seconds(interval))) != nil, let self else { return }
                await self.sweepPresence()
            }
        }
    }

    /// 测试用：核对循环在不在。
    var isSweepingPresence: Bool { presenceSweep != nil }

    /// 核对一遍电脑上删掉、归档的会话（读盘在后台线程）。本连接器自己正跑着的那一轮不动。
    /// - transcript 见过、连着两轮不在了 → 从列表摘掉（`remove`：transcript 又出现、hook 又来时照常回来）。
    /// - 桌面 App 里归档了 → 同上摘掉，之后的 hook 也不收，直到取消归档。
    /// - 桌面 App 里有过记录、连着两轮没了而账号目录还在（transcript 被别的进程写过时桌面 App 会留着它）→
    ///   当作删除，和手机上删一样永久隐藏（`hide`），否则重启后补历史又会把它补回来。
    /// 读不了（目录不在、记录正在写）这一轮就不摘。
    func sweepPresence() async {
        let projects = paths.projectsDirectory
        let roots = paths.desktopSessionsDirectories
        let knownPaths = sessions.values.compactMap { session in session.transcriptPath.map { (session.sessionID, $0) } }
        let withPath = Set(knownPaths.map(\.0))
        let previousCache = desktopRecordCache
        let (listed, onDisk, index, readCache) = await Task.detached(priority: .utility) {
            var cache = previousCache
            let listed = ClaudeSessionPresence.transcriptIDs(in: projects)
            let onDisk = Set(knownPaths.filter { FileManager.default.fileExists(atPath: $0.1) }.map(\.0))
            let index = ClaudeDesktopSessionIndex.read(roots: roots, cache: &cache)
            return (listed, onDisk, index, cache)
        }.value
        if let index {
            desktopRecordCache = readCache
            desktopArchived = index.archived
        }

        var gone: [String] = []
        var deleted: [String] = []
        var stillMissing: Set<String> = []
        var stillUnrecorded: Set<String> = []
        // 读盘时 actor 可能已经处理了新的 hook：按此刻的会话判断，刚建的会话没读过盘就当还在。
        for session in sessions.values {
            let id = session.sessionID
            if let account = index?.recorded[id] { desktopRecorded[id] = account }
            let present = listed?.contains(id) == true || onDisk.contains(id)
            if present { transcriptSeen.insert(id) }
            guard !isOwnTurn(id) else { continue }
            if desktopArchived.contains(id) {
                gone.append(id)
                continue
            }
            let known = listed != nil || withPath.contains(id)
            if known, !present, transcriptSeen.contains(id) {
                if transcriptMissing.contains(id) { gone.append(id) } else { stillMissing.insert(id) }
                continue
            }
            if let index, let account = desktopRecorded[id], index.recorded[id] == nil, index.accounts.contains(account) {
                if desktopMissing.contains(id) { deleted.append(id) } else { stillUnrecorded.insert(id) }
            }
        }
        if listed != nil || !withPath.isEmpty { transcriptMissing = stillMissing }
        if index != nil { desktopMissing = stillUnrecorded }

        for id in gone {
            forget(id)
            await store.remove(id: taskId(for: id))
        }
        for id in deleted {
            await discard(taskId: taskId(for: id))
            await store.hide(id: taskId(for: id))
        }
        let ids = Set(sessions.keys)
        transcriptSeen.formIntersection(ids)
        desktopRecorded = desktopRecorded.filter { ids.contains($0.key) }
        // 项目列表随之更新（`discard` 已经推过一次）。
        if !gone.isEmpty { await publish() }
    }

    /// 从内存里拿掉一个会话：挂着的审批放掉，排着的续聊作废。不拦之后的 hook（不同于 `discard`）。
    private func forget(_ sessionID: String) {
        queued.removeValue(forKey: sessionID)
        if let session = sessions.removeValue(forKey: sessionID) { releaseHold(for: session) }
        transcriptSeen.remove(sessionID)
        desktopRecorded.removeValue(forKey: sessionID)
    }

    // MARK: - 会话状态

    /// 取出（或新建）一个会话，改完它，记下时间。Task 的产出统一在 `publish()`。
    private func apply(_ event: ClaudeHookEvent, _ mutate: (inout Session, ClaudeHookEvent) -> Void) {
        // 被分支取代的旧会话：桌面 hook 继续来，但手机上只该看到分支那一条。
        guard !superseded.contains(event.sessionID) else { return }
        let existing = sessions[event.sessionID]
        var session = existing ?? makeSession(id: event.sessionID, projectPath: event.cwd, origin: .desktop)
        if let path = event.transcriptPath, !path.isEmpty { session.transcriptPath = path }
        mutate(&session, event)
        let current = now()
        if session.isMidTurn, existing?.isMidTurn != true { session.turnStartedAt = current }
        session.updatedAt = ProtocolJSON.timestamp(current)
        sessions[event.sessionID] = session
        pruneIfNeeded()
        refreshAppTitle(after: event)
        scheduleTurnEndCheck()
    }

    // MARK: - 盯收尾标记

    /// 电脑上按停止（或在权限框里拒绝）只往 transcript 写一行 "[Request interrupted by user…]"，
    /// 不发 Stop，也没有别的 hook。所以电脑上的会话在跑时，每 `turnEndCheckInterval` 秒看一眼 transcript 末尾
    /// （只读 64 KB），见到这一轮的收尾标记就补上状态。没有要盯的会话时循环自己退出。另一条轮询是核对电脑上的删除（`sweepPresence`）。
    private func scheduleTurnEndCheck() {
        guard turnEndCheck == nil, !turnEndCandidates().isEmpty else { return }
        let interval = turnEndCheckInterval
        turnEndCheck = Task {
            while true {
                // 被 `stop()` 取消：那边已经清掉了句柄，这里别再动它。
                guard (try? await Task.sleep(for: .seconds(interval))) != nil else { return }
                guard await checkTurnEndings() else { break }
            }
            turnEndCheck = nil
        }
    }

    /// 要盯的会话：电脑上开的（我们自己的子进程由 `finish` 收尾）、正跑着、知道 transcript 在哪。
    private func turnEndCandidates() -> [(sessionID: String, path: String, since: Date?)] {
        sessions.values.compactMap { session in
            guard session.isMidTurn, let path = session.transcriptPath,
                  !isOwnTurn(session.sessionID) else { return nil }
            return (session.sessionID, path, session.turnStartedAt)
        }
    }

    /// 看一遍所有要盯的会话。返回 false = 没有要盯的了，循环退出。
    private func checkTurnEndings() async -> Bool {
        let candidates = turnEndCandidates()
        guard !candidates.isEmpty else { return false }
        let endings = await Task.detached(priority: .utility) {
            candidates.map { ClaudeSessionHistory.turnEnding(inTranscriptAt: $0.path) }
        }.value
        var changed = false
        for (candidate, ending) in zip(candidates, endings) {
            // 读文件时 actor 可能已经处理了新的 hook：会话还得是同一轮、仍在跑。
            guard let ending, let session = sessions[candidate.sessionID], session.isMidTurn,
                  session.turnStartedAt == candidate.since, !isOwnTurn(candidate.sessionID) else { continue }
            let endedAt: Date
            let status: TaskStatus
            switch ending {
            case .interrupted(let at): (endedAt, status) = (at, .interrupted)
            case .completed(let at): (endedAt, status) = (at, .completed)
            }
            if let since = candidate.since, endedAt < since.addingTimeInterval(-Self.turnEndSlack) { continue }
            releaseHold(for: session)
            var updated = session
            updated.status = status
            updated.pendingRequest = nil
            updated.updatedAt = ProtocolJSON.timestamp(now())
            sessions[candidate.sessionID] = updated
            changed = true
        }
        if changed { await publish() }
        return true
    }

    /// 测试用：立刻看一遍收尾标记，不等定时器。
    func checkTurnEndingsNow() async {
        _ = await checkTurnEndings()
    }

    /// 测试用：盯收尾标记的循环还在不在。
    var isCheckingTurnEndings: Bool { turnEndCheck != nil }

    /// 测试用：连接器自己记的失败原因。`TaskStore` 另存了一份（failed 不带原因时不动它），从 store 看不出这里有没有被抹掉。
    func failureDiagnosis(for sessionID: String) -> FailureDiagnosis? { sessions[sessionID]?.failureDiagnosis }

    // MARK: - 跟 app 起的标题

    /// 去 transcript 末尾取 Claude 起的标题。hook 路径上不碰文件：读取挪到后台，读到了再回 actor 改。
    /// 还没取到时按 `titleRetryDelays` 追几次；取到之后只在 Stop 时再看一眼，接住桌面 app 里的改名。
    private func refreshAppTitle(after event: ClaudeHookEvent) {
        guard let path = event.transcriptPath, !path.isEmpty,
              let session = sessions[event.sessionID], titleRefreshes[event.sessionID] == nil else { return }
        let delays: [TimeInterval]
        if session.titleSource < .generated {
            delays = titleRetryDelays
        } else if event.kind == .stop {
            delays = [0]
        } else {
            return
        }
        let sessionID = event.sessionID
        titleRefreshes[sessionID] = Task {
            for delay in delays {
                if delay > 0 { guard (try? await Task.sleep(for: .seconds(delay))) != nil else { break } }
                let found = await Task.detached(priority: .utility) {
                    ClaudeSessionHistory.appTitle(inTranscriptAt: path)
                }.value
                if let found {
                    await applyAppTitle(found.title, source: found.source, to: sessionID)
                    break
                }
            }
            titleRefreshes[sessionID] = nil
        }
    }

    private func applyAppTitle(_ title: String, source: TitleSource, to sessionID: String) async {
        guard var session = sessions[sessionID], source.replaces(session.titleSource),
              session.title != title || session.titleSource != source else { return }
        session.title = title
        session.titleSource = source
        sessions[sessionID] = session
        await publish()
    }

    /// 测试用：拿到 session id 之后、调用方登记会话之前停在这里。读 stdout 与等 id 的是两个任务，
    /// 审批本来就可能在这段空当里到，只是平时太短、碰不上。
    func setRegistrationGate(_ gate: (@Sendable () async -> Void)?) { registrationGate = gate }

    /// 测试用：等进行中的标题刷新都跑完。
    func waitForTitleRefreshes() async {
        while let refresh = titleRefreshes.values.first { await refresh.value }
    }

    private func makeSession(id: String, projectPath: String, origin: TaskOrigin) -> Session {
        let timestamp = ProtocolJSON.timestamp(now())
        let name = Self.projectName(projectPath)
        return Session(sessionID: id,
                       projectPath: projectPath,
                       // 还没有 prompt，先用项目名占位（spec 6.3）。
                       title: name.isEmpty ? "Claude 会话" : name,
                       titleSource: .placeholder,
                       status: .running,
                       origin: origin,
                       startedAt: timestamp,
                       updatedAt: timestamp)
    }

    /// 手机新建会话时给 `claude --name` 的名字：和列表里的标题同一个来源（首条 prompt 截断），
    /// 控制字符与连续空白压成一个空格。名字写进 transcript 的 `custom-title`，终端的 `/resume` 列表、
    /// Claude 桌面 App 导入这条会话时都显示它；之后这里读回来是 `.named`，只有空白和标题不同。
    /// 只发图、没写字时不起名（标题是会被换掉的「图片」占位）。
    static func sessionName(for prompt: String) -> String? {
        // 控制字符（换行、制表、ESC……）一律当空白：名字之后会进终端标题，不能夹带转义序列。
        let visible = String(prompt.trimmed.prefix(titleLimit)).unicodeScalars
            .map { $0.properties.generalCategory == .control ? " " : String($0) }
            .joined()
        let name = visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return name.isEmpty ? nil : name
    }

    /// 手机新建（或分支出）的会话用 prompt 起标题。prompt 去掉空白后是空的：只发图时记「图片」，
    /// 否则留着 `makeSession` 的项目名占位——列表里这一行不能没有名字。
    static func applyPromptTitle(_ session: inout Session, prompt: String, hasImages: Bool) {
        let title = String(prompt.trimmed.prefix(titleLimit))
        if !title.isEmpty {
            session.title = title
            session.titleSource = .prompt
        } else if hasImages {
            session.title = imageOnlyTitle
            session.titleSource = .placeholder
        }
    }

    private func pruneIfNeeded() {
        guard sessions.count > Self.maxSessions else { return }
        // 自己正跑着（或正要起）的不挤：刚放回来续聊的旧会话时间最老，第一个轮到的就是它。
        let doomed = sessions.values
            .filter { !isOwnTurn($0.sessionID) }
            .sorted { $0.updatedAt < $1.updatedAt }
            .prefix(sessions.count - Self.maxSessions)
        for session in doomed {
            sessions.removeValue(forKey: session.sessionID)
            Task { [store, id = taskId(for: session.sessionID)] in await store.remove(id: id) }
        }
    }

    /// 把当前会话集合推进 TaskStore。
    ///
    /// 任务走 `claimLive` + `upsert`（本连接器是唯一权威），项目列表走 `reconcile` ——
    /// 协议里没有项目事件，只能靠它触发一份全量快照。`reconcile` 传空任务列表是安全的：
    /// 它只会删掉 observer 拥有的 id，而我们的都是 live。
    ///
    /// 一趟接一趟地推，不并发：一趟里每个会话之间都要 await store，actor 在这些点上可重入。两趟交错时，
    /// 先开始的那趟拿着旧的会话副本，可能在后一趟之后才写进 store——比如 `start` 推「运行中」时这一轮
    /// 已经退出、`finish` 推了 failed，store 最后停在「运行中」，之后再也没人推。排队之后，每趟都在前一趟
    /// 写完之后才读会话，最后写进 store 的总是最后一次改动之后读到的状态。
    ///
    /// - Parameter notify: false = 静默写入，给启动补历史用——那是基线，不是变化。
    private func publish(notify: Bool = true) async {
        let previous = lastPublish
        let pass = Task {
            await previous?.value
            await publishNow(notify: notify)
        }
        lastPublish = pass
        await pass.value
    }

    private func publishNow(notify: Bool) async {
        for session in sessions.values {
            await store.claimLive(taskId(for: session.sessionID))
            await store.upsert(record(session), notify: notify)
        }
        await store.reconcile(source: .claude, tasks: [], projects: projects())
        if modelsChanged {
            modelsChanged = false
            _ = await store.broadcastSnapshot()
        }
    }

    private func record(_ session: Session) -> TaskRecord {
        TaskRecord(id: taskId(for: session.sessionID),
                   agentId: "",
                   source: .claude,
                   title: session.title,
                   projectPath: session.projectPath,
                   projectName: Self.projectName(session.projectPath),
                   status: session.status,
                   lastMessage: session.lastMessage,
                   pendingRequest: session.pendingRequest,
                   origin: session.origin,
                   // Claude 的会话随时可以 `--resume` 接上，所以一律可控。
                   // 桌面上正在交互的会话会被分支而不是接管，这是已知取舍，在回执里说明。
                   controllable: true,
                   startedAt: session.startedAt,
                   updatedAt: session.updatedAt,
                   model: session.chosenModel ?? session.model,
                   effort: session.chosenEffort,
                   diagnosis: session.status == .failed ? session.failureDiagnosis : nil)
    }

    /// 见过的项目，按最近使用降序。`~/.claude/projects` 的目录名是把路径里的 `/` 换成 `-` 得到的，
    /// 反解不回来（路径里本来就可能有 `-`），所以只认会话自己报的 `cwd`。
    private func projects() -> [Project] {
        var latest: [String: String] = [:]
        for session in sessions.values where !session.projectPath.isEmpty {
            if let existing = latest[session.projectPath], existing >= session.updatedAt { continue }
            latest[session.projectPath] = session.updatedAt
        }
        return latest
            .sorted { $0.value > $1.value }
            .map { Project(agentId: "", path: $0.key, name: Self.projectName($0.key), lastUsedAt: $0.value, pinned: false) }
    }

    static func projectName(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return (trimmed as NSString).lastPathComponent
    }

    // MARK: - TaskConnector

    public func start(projectPath: String, prompt: String, images: [URL]) async throws -> ConnectorOutcome {
        try await start(projectPath: projectPath, prompt: prompt, images: images, selection: ModelSelection())
    }

    public func start(projectPath: String, prompt: String, images: [URL],
                      selection: ModelSelection) async throws -> ConnectorOutcome {
        try await start(projectPath: projectPath, prompt: prompt, images: images, selection: selection, profile: nil)
    }

    public nonisolated var supportsSessionProfile: Bool { true }

    /// 协议 3.2：第一次 `claude -p` 就带上手机选的 `--model` / `--effort`，并记到会话上，之后每次 `--resume` 沿用。
    /// `profile` 同样每次都要重新带：`--plugin-dir` 只管这一个进程，见 `resume`。
    public func start(projectPath: String, prompt: String, images: [URL], selection: ModelSelection,
                      profile: SessionProfile?) async throws -> ConnectorOutcome {
        await reclaimLeftovers()
        // 先查模型、再读图：不对就别起进程，也别签 token。
        await refreshModels(for: selection)
        let chosen = try Self.resolve(selection, current: nil, options: modelOptions ?? [])
        let input = try Self.stdinMessage(prompt: prompt, images: images)
        let injection = await AgentToolsInjection.make(tools(), registry: registry, profile: profile)
        let executable = binary().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let name = executable != nil && executable == binaryWithoutName ? nil : Self.sessionName(for: prompt)
        let projectMode = await store.approvalMode(forWorkingDirectory: projectPath)
        let acceptsEdits = (profile?.approvalMode ?? projectMode) == .edits
        let identify: @Sendable (String) async -> Void = { [store] id in
            await store.beginSession(Self.protocolId(id), profile: profile)
        }
        let launch = { (name: String?) in
            // 自己定了审批方式的会话先定 id、先记后跑：起好与记下之间崩掉，重启后它仍是自己那一档，不跟着项目走。
            var id: String?
            if profile?.approvalMode != nil, self.supportsSessionID {
                id = UUID().uuidString.lowercased()
                await identify(id!)
            }
            return try await self.run(arguments: Self.arguments(resuming: nil, newID: id, injection: injection, profile: profile,
                                                         acceptsEdits: acceptsEdits, own: profile?.approvalMode,
                                                         guardsSettings: self.supportsSettings,
                                                         model: chosen.model, effort: chosen.effort, name: name,
                                                         partialMessages: self.wantsPartialMessages),
                               workingDirectory: projectPath,
                               environment: injection?.environment ?? profile?.environment ?? [:],
                               stdin: input, newID: id, identify: identify)
        }
        let launched: Launch
        do {
            launched = try await launch(name)
        } catch let error as ConnectorError where name != nil && error == Self.exitedWithoutSessionID {
            // 老版本 claude 不认 `--name`，一行 init 都没吐就退了（这时什么都还没做）：不带名字再起一次。
            // 别的原因（没登录……）早退的，第二次照样报同一个错。
            Self.log.info("claude 没吐 init 就退出了，去掉 --name 再起一次")
            launched = try await launch(nil)
            binaryWithoutName = executable
        }
        let sessionID = launched.sessionID
        // 先记下会话再 await：这一轮的审批随时可能从 stdout 到（见 `handleControl`），得找得到它。
        var session = makeSession(id: sessionID, projectPath: projectPath, origin: .watch)
        session.chosenModel = chosen.model
        session.chosenEffort = chosen.effort
        Self.applyPromptTitle(&session, prompt: prompt, hasImages: !images.isEmpty)
        if let existing = sessions[sessionID], existing.pendingRequest != nil {
            session.status = existing.status
            session.pendingRequest = existing.pendingRequest
        }
        sessions[sessionID] = session
        await identify(sessionID)
        launched.registered()
        if let injection { await registry.bind(injection.token, taskId: taskId(for: sessionID)) }
        await publish()
        await syncAcceptsEdits(sessionID)
        return ConnectorOutcome(taskId: sessionID, retainsLiveOwnership: true)
    }

    public func followUp(taskId: String, prompt: String, images: [URL]) async throws -> ConnectorOutcome {
        try await followUp(taskId: taskId, prompt: prompt, images: images, selection: ModelSelection())
    }

    /// 协议 3.2：先把手机选的模型与强度记到会话上，再照常续聊；之后的续聊都带着它们。
    /// 只收 `ClaudeModels` 里的别名与该模型支持的强度——值会变成 `claude` 的参数。
    /// 回答挂着的提问不另起一轮，换的模型从下一轮算起。
    public func followUp(taskId: String, prompt: String, images: [URL],
                         selection: ModelSelection) async throws -> ConnectorOutcome {
        let sessionID = try nativeID(taskId)
        await reclaimLeftovers()
        guard !store.processes.hasLeftover(running: Self.protocolId(sessionID)) else {
            throw ConnectorError("上次留下的 claude 还在跑这个会话，没能结束它", mayStillBeRunning: true,
                                 runningTaskId: Self.protocolId(sessionID))
        }
        await refreshModels(for: selection)
        var chosen = (model: sessions[sessionID]?.chosenModel, effort: sessions[sessionID]?.chosenEffort)
        if !selection.isEmpty {
            chosen = try Self.resolve(selection, current: sessions[sessionID], options: modelOptions ?? [])
            sessions[sessionID]?.chosenModel = chosen.model
            sessions[sessionID]?.chosenEffort = chosen.effort
        }
        // 会话正挂着 AskUserQuestion：这句话就是回答（和 Codex 的 requestUserInput 一样），不另起一轮。
        if let requestID = questionHolds.first(where: { $0.value.sessionID == sessionID })?.key {
            // 回答只收文字：带图就把图悄悄丢了，另起一轮又没人回提问。让用户先回答。
            guard images.isEmpty else { throw ConnectorError("Claude 正在等你回答问题，先回答再发图") }
            let text = prompt.trimmed
            if !text.isEmpty, let asked = questionHolds[requestID]?.asked,
               await answerQuestion(requestID, sessionID: sessionID,
                                        with: .allow(updatedInput: asked.answeredInput(asked.claudeAnswers(text: text)))) {
                // 电脑上会话的提问经 hook 回给终端里的进程：这一轮不是 BotBus 起的（协议 3.7，失败不探测目录）。
                return ConnectorOutcome(taskId: sessionID, retainsLiveOwnership: true,
                                        runsUnderBotBus: isOwnTurn(sessionID))
            }
        }
        let input = try Self.stdinMessage(prompt: prompt, images: images)
        let turn = QueuedTurn(prompt: prompt, input: input, hasImages: !images.isEmpty,
                              model: chosen.model, effort: chosen.effort)
        // 我们自己起的那一轮还没收尾：排队，等它结束再 `--resume`。同时起两个 `claude -p --resume`
        // 会把 transcript 分叉成两支，后一条看不到前一条的回答（手机在运行中也能发送）。
        // 看登记而不是 `isRunning`：进程退出后 `finish` 还要等读完输出，这时另起一轮，`finish` 会把新进程的登记与 stdin 一起收掉。
        if isOwnTurn(sessionID) {
            queued[sessionID, default: []].append(turn)
            return ConnectorOutcome(taskId: sessionID, retainsLiveOwnership: true)
        }
        let newID: String
        do {
            newID = try await resume(sessionID, with: turn)
        } catch {
            // 没起来就不会有 `finish` 来取排着的：它们已经回过「收到」了，不能悄悄一直压着。
            if queued.removeValue(forKey: sessionID) != nil, error as? ConnectorError != Self.stoppedBeforeStart {
                markFailed(sessionID, error)
                await publish()
            }
            throw error
        }
        await publish()
        return ConnectorOutcome(taskId: newID, retainsLiveOwnership: true)
    }

    /// 在已有会话上跑一轮 `claude -p --resume`，返回实际的 session id。
    private func resume(_ sessionID: String, with turn: QueuedTurn) async throws -> String {
        let existing = sessions[sessionID]
        // `claude --resume` 只认会话原来的目录；不知道就明说，不拿 BotBus 自己的当前目录顶上——
        // 那样要么找不到会话，要么在不相干的地方改文件。
        guard let workingDirectory = existing?.projectPath, !workingDirectory.isEmpty else {
            throw ConnectorError("找不到这个会话原来的项目目录")
        }
        // `--resume` 对桌面上正在交互的会话会**分支**出一个新 session，而不是接进原会话。
        // 分支出来后旧 session 从列表里移除（`superseded`），手机上只看到分支那一条。
        // 续聊沿用这条任务之前的 token（agent 若把它记在了别处也照样有效）；分支出新 session 时改绑到新 id。
        launching.insert(sessionID)
        defer { launching.remove(sessionID) }
        do {
            return try await launchResume(sessionID, with: turn, workingDirectory: workingDirectory, existing: existing)
        } catch {
            // 起到一半被人停了：进程已经退出，按停止收尾，不说成起不来。
            guard stopping.remove(sessionID) != nil else { throw error }
            apply(ClaudeHookEvent.synthetic(kind: .stop, sessionID: sessionID, cwd: workingDirectory)) { session, _ in
                session.status = .interrupted
                session.pendingRequest = nil
            }
            await publish()
            throw Self.stoppedBeforeStart
        }
    }

    private func launchResume(_ sessionID: String, with turn: QueuedTurn, workingDirectory: String,
                              existing: Session?) async throws -> String {
        progress?.beginTurn(self.taskId(for: sessionID))
        // 会话的设定每次都重新要、重新带：少了 `--plugin-dir`，这一轮就认不得它的 skill（Unknown skill）。
        let profile = await store.sessionProfile(for: self.taskId(for: sessionID))
        let injection = await AgentToolsInjection.make(tools(), registry: registry, reusing: self.taskId(for: sessionID),
                                                       profile: profile)
        let own = await store.sessionApproval(taskId: self.taskId(for: sessionID))
        let acceptsEdits = await store.approvalMode(taskId: self.taskId(for: sessionID),
                                                    workingDirectory: workingDirectory) == .edits
        let identify: @Sendable (String) async -> Void = { [store] id in
            await store.continueSession(Self.protocolId(id), from: Self.protocolId(sessionID))
        }
        let launched = try await run(arguments: Self.arguments(resuming: sessionID, injection: injection, profile: profile,
                                                               acceptsEdits: acceptsEdits, own: own,
                                                               guardsSettings: supportsSettings,
                                                               model: turn.model, effort: turn.effort,
                                                               partialMessages: wantsPartialMessages),
                                     workingDirectory: workingDirectory,
                                     environment: injection?.environment ?? profile?.environment ?? [:],
                                     stdin: turn.input, resuming: sessionID, identify: identify)
        let newID = launched.sessionID
        // 会话先改好再 await（绑 token）：这一轮的审批随时可能从 stdout 到（见 `handleControl`）。
        if newID != sessionID {
            var branched = makeSession(id: newID, projectPath: workingDirectory, origin: .watch)
            if let early = sessions[newID], early.pendingRequest != nil {
                branched.status = early.status
                branched.pendingRequest = early.pendingRequest
            }
            Self.applyPromptTitle(&branched, prompt: turn.prompt, hasImages: turn.hasImages)
            // 分支是同一段对话的延续：手机选的模型跟过去。
            branched.model = existing?.model
            branched.transcriptModel = existing?.transcriptModel
            branched.chosenModel = existing?.chosenModel
            branched.chosenEffort = existing?.chosenEffort
            sessions[newID] = branched
            // 旧会话被分支取代：从列表中移除，之后的桌面 hook 事件也不再接收。
            // 手机上只看到分支那一条，不会出现"一个会话变成两个"。
            if let old = sessions.removeValue(forKey: sessionID) { releaseHold(for: old) }
            superseded.insert(sessionID)
        } else {
            // 这一轮的审批若已经早到（挂在新进程的 stdin 上），别被"开始跑了"盖掉。
            let earlyCard = sessions[sessionID]?.pendingRequest.flatMap { holds[$0.id] }
                .map { hold in controls[sessionID].map(hold.isOn) ?? false } ?? false
            apply(ClaudeHookEvent.synthetic(kind: .userPromptSubmit, sessionID: sessionID, cwd: workingDirectory)) {
                session, _ in if !earlyCard { session.status = .running }
            }
        }
        await identify(newID)
        launched.registered()
        // 先把「开始跑了」推给 store，再 await 绑 token：进程若立刻失败，`finish` 会趁这个空当发布 failed，
        // store 就没见过 running——`turnEndCount` 不涨，「BotBus 起的这一轮」的标记漏给下一轮。
        await publish()
        if let injection { await registry.bind(injection.token, taskId: self.taskId(for: newID)) }
        await syncAcceptsEdits(newID)
        return newID
    }

    public func approve(taskId: String, requestId: String,
                        decision: Command.Approve.Decision) async throws -> ConnectorOutcome {
        try await approve(taskId: taskId, requestId: requestId, decision: decision, answers: nil)
    }

    public func approve(taskId: String, requestId: String, decision: Command.Approve.Decision,
                        answers: [String: [String]]?) async throws -> ConnectorOutcome {
        let sessionID = try nativeID(taskId)
        if let asked = questionHolds[requestId]?.asked {
            let reply: ClaudePermissionDecision
            if decision == .deny {
                // 不回答不等于中断：Claude 收到这句话会接着往下做，任务仍在跑。
                reply = .deny(message: "用户跳过了这个问题")
            } else {
                let mapped = asked.claudeAnswers(answers ?? [:])
                guard !mapped.isEmpty else { throw ConnectorError("没有收到选项，请先选好再提交") }
                reply = .allow(updatedInput: asked.answeredInput(mapped))
            }
            guard await answerQuestion(requestId, sessionID: sessionID, with: reply) else {
                // hook 已超时，Claude Code 回落到了电脑上的提问框。
                return try await answerLate(taskId: taskId, requestId: requestId, decision: decision, answers: answers)
            }
            return ConnectorOutcome(taskId: sessionID, retainsLiveOwnership: true)
        }
        let allow = decision == .allow
        // hold 已经不在（hook 到了时限、手机那一轮超时已按拒绝回），或者还在字典里但送不出去了
        // （Claude Code 掐掉了 hook、清理任务还差零点几秒、进程已退出）。
        var always = allow && ApprovalGrant.isRequested(answers)
        // 卡片挂出来之后会话才有了自己的审批方式：只批这一次，不去改项目。
        if always, holds[requestId]?.always?.grant == .edits,
           await !editsBelongToProject(sessionID, cwd: sessions[sessionID]?.projectPath ?? "") { always = false }
        guard let hold = holds.removeValue(forKey: requestId),
              hold.answer(allow ? .allow(updatedInput: nil) : .deny(message: "用户拒绝了"), always: always) else {
            return try await answerLate(taskId: taskId, requestId: requestId, decision: decision, answers: answers)
        }
        if always, hold.always?.grant == .edits, let cwd = sessions[sessionID]?.projectPath,
           let project = await store.autoApproveProject(forWorkingDirectory: cwd) {
            if case .control(let stdin, _, _) = hold.channel { stdin.setAcceptsEdits(true, notify: false) }
            await store.setApprovalMode(.edits, project: project)
            await approvalModeChanged()
        }
        apply(ClaudeHookEvent.synthetic(kind: .userPromptSubmit, sessionID: sessionID,
                                        cwd: sessions[sessionID]?.projectPath ?? "")) { session, _ in
            session.pendingRequest = nil
            // 电脑上的权限框里拒绝会中断这一轮；`-p` 里拒绝只是这个工具没执行，Claude 接着往下做。
            session.status = allow || hold.isControl ? .running : .interrupted
        }
        await publish()
        return ConnectorOutcome(taskId: sessionID, retainsLiveOwnership: true)
    }

    /// 项目或会话的审批方式改了：正在跑的那几轮马上跟着变，不等下一条消息。自动批准（`.all`）在 `handleControl` 里现查，不用通知。
    public func approvalModeChanged() async {
        for sessionID in controls.keys { await syncAcceptsEdits(sessionID) }
    }

    /// 起进程那几秒里改的也要补上，所以每轮起好之后再对一次。设完再查一遍：两次改动挨着来时，
    /// 先查到旧值的那次可能后写进去，留着就成了误放行。
    private func syncAcceptsEdits(_ sessionID: String) async {
        guard let stdin = controls[sessionID], let cwd = sessions[sessionID]?.projectPath else { return }
        let taskId = taskId(for: sessionID)
        let current = { [store] in
            (edits: await store.approvalMode(taskId: taskId, workingDirectory: cwd) == .edits,
             asks: await store.sessionApproval(taskId: taskId) == .ask)
        }
        var wanted = await current()
        while true {
            stdin.setAcceptsEdits(wanted.edits, asks: wanted.asks)
            let latest = await current()
            guard latest != wanted else { return }
            wanted = latest
        }
    }

    private static func protocolId(_ sessionID: String) -> String { "\(ConnectorKind.claude.rawValue):\(sessionID)" }

    /// 回答已经送不到了的审批 / 提问：手机上不报错，批准与选好的答案改成一条续聊发过去——Claude 从历史里
    /// 看得到要做什么、问了什么；拒绝 / 跳过只收掉卡片（手机那一轮超时已按拒绝回过，电脑上的权限框还开着）。
    /// 认得出的只有两种：会话上还挂着这张卡片（电脑上的会话超时后卡片留着），或手机那一轮超时时记下的。
    /// 电脑上的会话先看 transcript：已经在电脑上批过或拒过的不再发。
    private func answerLate(taskId: String, requestId: String, decision: Command.Approve.Decision,
                            answers: [String: [String]]?) async throws -> ConnectorOutcome {
        let sessionID = try nativeID(taskId)
        var late = lateRequests[requestId]
        if let session = sessions[sessionID], let request = session.pendingRequest, request.id == requestId {
            late = ClaudeLateRequest(sessionID: sessionID, request: request,
                                     transcriptPath: isOwnTurn(sessionID) ? nil : session.transcriptPath, since: now())
        }
        guard let late else { throw ConnectorError("这条审批已经处理过了") }
        // 先算好再动状态：提问一个都没选时报错，卡片留着让人重选。
        let prompt = try late.followUp(decision: decision, answers: answers)
        // 读文件之前就收掉，免得等的时候同一张卡片又被点一次、发两遍。
        lateRequests.removeValue(forKey: requestId)
        questionHolds.removeValue(forKey: requestId)
        if var session = sessions[late.sessionID], session.pendingRequest?.id == requestId {
            session.pendingRequest = nil
            sessions[late.sessionID] = session
        }
        await publish()
        if let path = late.transcriptPath,
           await Task.detached(priority: .userInitiated, operation: {
               ClaudeSessionHistory.hasToolResult(for: requestId, inTranscriptAt: path)
           }).value {
            throw ConnectorError("这条请求已经在电脑上处理过了")
        }
        guard let prompt else { return ConnectorOutcome(taskId: late.sessionID, retainsLiveOwnership: true) }
        return try await followUp(taskId: taskId, prompt: prompt, images: [])
    }

    /// 把回答交给挂着的 AskUserQuestion。已经超时（Claude Code 回落到电脑上的提问框）返回 false。
    private func answerQuestion(_ requestID: String, sessionID: String,
                                with reply: ClaudePermissionDecision) async -> Bool {
        questionHolds.removeValue(forKey: requestID)
        guard let hold = holds.removeValue(forKey: requestID), hold.answer(reply) else { return false }
        apply(ClaudeHookEvent.synthetic(kind: .userPromptSubmit, sessionID: sessionID,
                                        cwd: sessions[sessionID]?.projectPath ?? "")) { session, _ in
            if session.pendingRequest?.id == requestID { session.pendingRequest = nil }
            session.status = .running
        }
        await publish()
        return true
    }

    public func interrupt(taskId: String) async throws -> ConnectorOutcome {
        let sessionID = try nativeID(taskId)
        startReclaiming()
        if store.processes.hasLeftover(running: Self.protocolId(sessionID)) {
            // 上次留下的：开始时已经在停了；还在就再试一轮。
            Task { await stopLeftovers() }
            return ConnectorOutcome(taskId: sessionID, retainsLiveOwnership: true)
        }
        guard isOwnTurn(sessionID) else {
            // 桌面上用户自己开的会话不是我们的子进程，发不了信号。
            guard let session = sessions[sessionID], !session.isMidTurn, session.pendingRequest == nil else {
                throw ConnectorError("这个会话是在电脑上启动的，只能在电脑上中断")
            }
            // 已经停着：晚一步点到的停止、重试的中断都算成功。
            return ConnectorOutcome(taskId: sessionID, retainsLiveOwnership: true)
        }
        // 进程自己刚退出，收尾在路上：让它照实写成完成或失败。
        if let process = ownProcesses[sessionID], !process.isRunning {
            queued.removeValue(forKey: sessionID)
            return ConnectorOutcome(taskId: sessionID, retainsLiveOwnership: true)
        }
        // 状态留在运行中，等进程真的退出（`finish`）才记 interrupted：早一步说停了，别人会以为目录已经空出来。
        stopping.insert(sessionID)
        // 正在起、连进程都还没有的，`run` 起之前会看到上面这个标记。
        if let process = ownProcesses[sessionID] ?? startingProcesses[sessionID] {
            let timing = stopTiming
            // 还没起好的没有东西要收尾，直接 SIGTERM。
            let running = ownProcesses[sessionID] != nil
            Task {
                if await !PlatformProcess.stop(process, interrupting: running, timing: timing) {
                    Self.log.error("claude pid=\(process.processIdentifier, privacy: .public) 停不下来")
                }
            }
        }
        // 中断就是不要了：排在后面的续聊一并作废，不在这一轮退出后又自己跑起来。
        queued.removeValue(forKey: sessionID)
        if let session = sessions[sessionID], session.pendingRequest != nil {
            releaseHold(for: session)
            _ = settle(session.pendingRequest?.id ?? "")
            await publish()
        }
        return ConnectorOutcome(taskId: sessionID, retainsLiveOwnership: true)
    }

    public func waitUntilStopped(taskId: String, timeout: Duration) async -> Bool {
        guard let sessionID = try? nativeID(taskId) else { return true }
        let deadline = ContinuousClock.now + timeout
        // 看登记：进程退出、输出读完、状态写好（`finish`）才摘。分支时旧 id 随 `resume` 返回就放开，由新 id 接着。
        while isOwnTurn(sessionID) || store.processes.hasLeftover(running: Self.protocolId(sessionID)) {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// BotBus 上次崩了或被强退时，起过的 claude 已经拿到提示词，多半还在改文件：认得出的先结束掉。
    /// 连接器一启动就开始，新建与续聊等它做完；停不掉的不让每条命令都等一遍，只挡它自己那条会话。
    private func startReclaiming() {
        guard leftoverCleanup == nil else { return }
        leftoverCleanup = Task { await stopLeftovers() }
    }

    private func reclaimLeftovers() async {
        startReclaiming()
        await leftoverCleanup?.value
    }

    private func stopLeftovers() async {
        let ledger = store.processes
        let entries = ledger.leftovers(of: .claude)
        guard !entries.isEmpty else { return }
        let timing = stopTiming
        // 清掉一个就叫醒一次：等它的人不必陪着难停的那个一起等。
        let forget: @Sendable (ProcessLedger.Entry) async -> Void = { [store] entry in
            ledger.forget(entry)
            await store.notifyLocalChange()
        }
        await withTaskGroup(of: Void.self) { group in
            for entry in entries {
                group.addTask {
                    if await PlatformProcess.stop(leftover: entry.process, timing: timing) {
                        await forget(entry)
                        return
                    }
                    Self.log.error("上次留下的 claude pid=\(entry.process.pid, privacy: .public) 停不下来")
                    // 不挡着别的会话，只等它哪天自己退出。
                    Task {
                        while PlatformProcess.identity(of: entry.process.pid) == entry.process {
                            try? await Task.sleep(for: .seconds(1))
                        }
                        await forget(entry)
                    }
                }
            }
        }
    }

    /// 测试用：把起会话与停进程的时限换短。
    func setTimeouts(sessionID limit: TimeInterval? = nil, stop timing: PlatformProcess.StopTiming? = nil) {
        if let limit { sessionIDLimit = limit }
        if let timing { stopTiming = timing }
    }

    /// 协议 3.8：删除原生 transcript 后交还内存状态，不触碰项目文件。
    public func deleteTask(taskId: String) async throws {
        let id = try nativeTaskId(taskId, kind: .claude)
        guard UUID(uuidString: id) != nil else { throw ConnectorError("会话 id 不合法") }
        guard !isOwnTurn(id), sessions[id]?.isMidTurn != true else {
            throw ConnectorError("会话还在进行中，等它停下来再删除")
        }
        try ClaudeMessageReader.deleteTranscript(sessionID: id, in: paths.projectsDirectory)
        await discard(taskId: taskId)
    }

    /// 电脑上的对话隔多久都能接着聊：把 7 天窗口之外的会话重新登记进来，续聊才知道回哪个目录 `--resume`。
    public func restore(_ task: TaskRecord) async throws {
        let sessionID = try nativeID(task.id)
        guard sessions[sessionID] == nil else { return }
        guard !superseded.contains(sessionID) else { throw ConnectorError("这个会话已经删除了") }
        let directory = task.workingDirectory
        guard !directory.isEmpty else { throw ConnectorError("找不到这个会话原来的项目目录") }
        var session = makeSession(id: sessionID, projectPath: directory, origin: .desktop)
        if !task.title.isEmpty {
            session.title = task.title
            session.titleSource = .prompt
        }
        session.status = .idle
        session.lastMessage = task.lastMessage
        session.model = task.model.flatMap { displayModel($0) }
        session.startedAt = task.startedAt
        session.updatedAt = task.updatedAt
        sessions[sessionID] = session
        await publish(notify: false)
    }

    /// Claude 没有只读观察者：空闲的会话也由本连接器独占。
    public nonisolated var keepsOwnershipOfIdleTasks: Bool { true }

    /// 协议 3.4：合并并结束后只忘掉会话，transcript 留在磁盘上。
    /// 也用于删除后的清理：审批放掉、排队续聊作废，后续桌面 hook 不重建或挂起审批。
    public func discard(taskId: String) async {
        guard let sessionID = try? nativeID(taskId) else { return }
        queued.removeValue(forKey: sessionID)
        if let session = sessions.removeValue(forKey: sessionID) { releaseHold(for: session) }
        // 已经退出的进程登记直接摘；还在退出的由 `finish` 摘（会话不在了它也照摘）。
        if ownProcesses[sessionID]?.isRunning != true { ownProcesses.removeValue(forKey: sessionID) }
        superseded.insert(sessionID)
        // 项目列表随之更新：worktree 目录不该还挂在手机的最近项目里。
        await publish()
    }

    private func nativeID(_ taskId: String) throws -> String {
        guard let colon = taskId.firstIndex(of: ":") else { return taskId }
        let native = String(taskId[taskId.index(after: colon)...])
        guard !native.isEmpty else { throw ConnectorError("任务 id 不合法：\(taskId)") }
        return native
    }

    /// 手机这次选的与会话上已经记着的合起来，得出之后每轮的 `--model` / `--effort`。
    /// 模型不认识、强度不在该模型的档位里都直接报错；换到不能调强度的模型（Haiku）时强度清掉。
    static func resolve(_ selection: ModelSelection, current session: Session?,
                        options: [ModelOption] = ClaudeModels.options) throws -> (model: String?, effort: String?) {
        if let model = selection.model, ClaudeModels.option(model, in: options) == nil {
            throw ConnectorError("Claude Code 没有「\(model)」这个模型")
        }
        let model = selection.model ?? session?.chosenModel
        let effective = ClaudeModels.option(model ?? session?.model, in: options)
        let allowed = effective.map { $0.efforts ?? [] } ?? (options.first?.efforts ?? [])
        if let effort = selection.effort, !allowed.contains(effort) {
            throw ConnectorError(allowed.isEmpty ? "这个模型不能调思考强度" : "Claude Code 没有「\(effort)」这档思考强度")
        }
        let effort = (selection.effort ?? session?.chosenEffort).flatMap { allowed.contains($0) ? $0 : nil }
        return (model, effort)
    }

    // MARK: - 子进程

    /// `claude` 的完整参数。`-p [--resume <id>] [--model …] [--effort …] [--name=…]` 在前；注入的
    /// `--mcp-config` / `--allowedTools` 是可变参数，由紧跟其后的 `--input-format` 这个 `--flag` 收尾，
    /// 否则后面的参数会被当成 MCP 配置文件或工具名吞掉。
    ///
    /// prompt 不是位置参数：一律经 stdin 写一行 stream-json（见 `stdinPayload`，发图时图也在里面），
    /// stdin 开着等控制协议的回答（`--permission-prompt-tool stdio`，见 `ClaudeControlRequest`），
    /// claude 连后台的子代理 / 命令都做完了才关（`StreamJSONReader.onIdle`）。
    /// `model` / `effort`（协议 3.2）的值已由 `resolve` 限定在 `ClaudeModels` 里，不会以 `-` 开头。
    /// `name`（只在新建时给，见 `sessionName`）写成一个 `--name=…`：名字来自用户的话，可能以 `-` 开头，
    /// 分成两个参数会被当成别的选项。
    /// `acceptsEdits`：这个会话自动改文件（`ApprovalMode.edits`），交给 Claude Code 自己的同名模式判断。
    /// `own`：会话自己定的审批方式。定了每次询问就明说——用户自己的配置可能是从不询问；`default` 在新版的 `--help`
    /// 里改叫 `manual`，两个名字都收，老版本只认 `default`。没定的与 `.all` 一个参数都不加。
    static func arguments(resuming sessionID: String?, newID: String? = nil, injection: AgentToolsInjection?, profile: SessionProfile? = nil,
                          acceptsEdits: Bool = false, own: ApprovalMode? = nil, guardsSettings: Bool = false,
                          model: String? = nil, effort: String? = nil, name: String? = nil,
                          partialMessages: Bool = false) -> [String] {
        var arguments = ["-p"]
        if let sessionID { arguments += ["--resume", sessionID] }
        if let newID { arguments += ["--session-id", newID] }
        if let model { arguments += ["--model", model] }
        if let effort { arguments += ["--effort", effort] }
        if acceptsEdits { arguments += ["--permission-mode", "acceptEdits"] }
        else if own == .ask { arguments += ["--permission-mode", "default"] }
        if own == .edits, guardsSettings { arguments += ["--settings", ProjectBounds.claudeSettings] }
        if let name { arguments.append("--name=\(name)") }
        arguments += AgentToolsInjection.claudeArguments(injection, profile: profile)
        arguments += ["--input-format", "stream-json", "--permission-prompt-tool", "stdio",
                      "--output-format", "stream-json", "--verbose"]
        if partialMessages { arguments.append(partialMessagesFlag) }
        return arguments
    }

    static let partialMessagesFlag = "--include-partial-messages"
    private var wantsPartialMessages: Bool { progress != nil && supportsPartialMessages }

    /// 一轮跑着的时候，隔多久更新一次 `updatedAt`。手机靠它变了才重拉对话记录，而 BotBus 自己起的一轮中间
    /// 除了审批没有别的变化；每次更新要经 Relay 发一帧，所以不能跟着增量走。
    static let outputTouchInterval: TimeInterval = 3

    /// 逐字输出直接写进 `progress`（同步、保序）；更新时间节流后再回到 actor。
    private func outputHandler() -> @Sendable (String, StreamJSONReader.Output) -> Void {
        let hub = progress
        let throttle = Throttle(interval: Self.outputTouchInterval)
        return { [weak self] sessionID, output in
            let taskId = "\(ConnectorKind.claude.rawValue):\(sessionID)"
            switch output {
            case .delta(let item, let text): hub?.append(taskId, item: item, delta: text)
            case .message(let item, let messageID, let text): hub?.finish(taskId, item: item, messageId: messageID, text: text)
            case .activity: break
            }
            guard throttle.allows(Date()) else { return }
            Task { await self?.touch(sessionID) }
        }
    }

    private func touch(_ sessionID: String) async {
        guard var session = sessions[sessionID], session.status == .running else { return }
        let current = ProtocolJSON.timestamp(now())
        guard current > session.updatedAt else { return }
        session.updatedAt = current
        sessions[sessionID] = session
        await publish()
    }

    /// 从第一次算起，每 `interval` 秒最多放行一次；第一次不放行——一轮刚开始时状态本来就刚推过。
    private final class Throttle: @unchecked Sendable {
        private let lock = NSLock()
        private let interval: TimeInterval
        private var last: Date?
        init(interval: TimeInterval) { self.interval = interval }

        func allows(_ current: Date) -> Bool {
            lock.withLock {
                guard let last else {
                    self.last = current
                    return false
                }
                guard current.timeIntervalSince(last) >= interval else { return false }
                self.last = current
                return true
            }
        }
    }

    /// 这一轮写进 stdin 的 user 消息。图在这里一次读进内存：读不到要在起进程之前就报错，而不是让 claude 收到半条消息。
    static func stdinMessage(prompt: String, images: [URL]) throws -> Data {
        let loaded = try images.map { url -> (data: Data, contentType: String) in
            guard let data = try? Data(contentsOf: url) else { throw ConnectorError("读不到要发送的图片") }
            return (data, mediaType(for: url))
        }
        return try stdinPayload(prompt: prompt, images: loaded)
    }

    /// `--input-format stream-json` 的一条用户消息：一行 JSON 加 `\n`。
    /// 内容块是 Anthropic Messages 的形状：图在前（base64），文字在后；有图没字就不放 text 块。
    static func stdinPayload(prompt: String, images: [(data: Data, contentType: String)]) throws -> Data {
        var content: [[String: Any]] = images.map {
            ["type": "image",
             "source": ["type": "base64", "media_type": $0.contentType, "data": $0.data.base64EncodedString()]]
        }
        if !prompt.trimmed.isEmpty || content.isEmpty { content.append(["type": "text", "text": prompt]) }
        let line: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        // 不带 `.prettyPrinted`，输出里不会有换行：整条消息就是一行。键排序让输出稳定可比；
        // 不转义 `/`：base64 里满是斜杠，转义会让几 MB 的数据平白再胀一截。
        var data = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    /// 由扩展名推 `media_type`。手机端发来的图都带扩展名；认不出的按 JPEG 报（手机默认转码成 JPEG）。
    static func mediaType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png": return "image/png"
        case "heic": return "image/heic"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        default: return "image/jpeg"
        }
    }

    /// 子进程环境：继承本进程（剔掉继承来的 `BOTBUS_*` 工具变量与 Claude Code 会话变量，见 `AgentToolsInjection.strippingInherited`），
    /// 再叠上注入的变量（同名以注入为准）。
    ///
    /// 总是给出完整的一份：`Process.environment = nil` 在 macOS 26 上起出来的是**空**环境而不是继承，
    /// 没有 HOME 的 claude 读不到登录态，只会回 "Not logged in"。
    static func environment(adding extra: [String: String],
                            to base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        AgentToolsInjection.strippingInherited(base).merging(extra) { _, injected in injected }
    }

    /// 每次 `claude -p` 都加的变量：让它在 stdout 报 `session_state_changed`（idle 要等后台子代理跑完才来），
    /// `StreamJSONReader` 据此判断什么时候能关 stdin。不认得它的旧版本照旧，退回到读到 `result` 就关。
    static let streamEnvironment = ["CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS": "1"]

    /// `run` 起好的一轮。调用方把会话记好（新建、分支或标成在跑）之后调 `registered()`，这一轮的 `finish` 才会跑：
    /// claude 早早退出（没登录……）时，读端收尾的 `Task` 可能比 `run` 的返回先抢到 actor，找不到会话就把结果丢了，
    /// 任务一直挂在「运行中」。
    private struct Launch {
        let sessionID: String
        let gate: OneShotContinuation<Void>

        func registered() { gate.resume(returning: ()) }
    }

    /// 起一个 `claude -p …` 并**只等到 session id 出现就返回**。
    ///
    /// 剩下的输出在后台接着读，用来把任务推进到结束——命令回执是"已接受"，不是"已完成"，
    /// 一轮可能跑几分钟，不能让客户端的请求挂在那里。
    ///
    /// stdin 是一根管道：起来后先写 `stdin`（这一轮的 user 消息），之后留着写控制协议的回答，
    /// claude 报空闲且没有后台任务（`StreamJSONReader.onIdle`）或进程退出时关掉。只看 `result` 会关早：
    /// 这一轮在后台开了子代理 / 命令时 `result` 先出来，它们与跑完后 claude 自己接着起的那一轮要审批时，
    /// stdin 已经关了，全报 "Stream closed"。
    ///
    /// `identify`：拿到 session id 之后、判断它的第一次审批之前跑一遍，让 store 先知道这条会话的审批方式。
    /// 审批可能赶在调用方登记会话之前就从 stdout 到，那时按项目判会误放行。
    ///
    /// 抛错之前进程一定已经退出：提示词早就写进去了，留着它会接着干活，而调用方以为没起来、会删 worktree 或另起一轮。
    /// 实在停不下来时错误带 `mayStillBeRunning`。
    private func run(arguments: [String], workingDirectory: String, environment extra: [String: String] = [:],
                     stdin: Data, resuming: String? = nil, newID: String? = nil,
                     identify: @escaping @Sendable (String) async -> Void) async throws -> Launch {
        guard let executable = binary() else {
            throw ConnectorError("本机没找到 claude 可执行文件", diagnosis: .agentNotInstalled)
        }
        if let diagnosis = await directoryProbe.diagnose(workingDirectory) {
            throw ConnectorError.directory(diagnosis, path: workingDirectory)
        }
        let account: [String: String]
        do { account = try accountEnvironment() } catch {
            throw ConnectorError("当前账户的配置目录用不了，请在电脑的 BotBus 设置里换一个账户")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = Self.environment(adding: Self.streamEnvironment.merging(account) { $1 }.merging(extra) { $1 })
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        let output = Pipe()
        process.standardOutput = output
        // stderr 没人读：给 Pipe 的话写满 64 KB 缓冲 claude 就阻塞了，读端在 Linux 上还会一直开着。
        process.standardError = FileHandle.nullDevice
        let input = Pipe()
        process.standardInput = input
        let channel = ClaudeControlChannel(handle: input.fileHandleForWriting,
                                           permissionMode: arguments.firstIndex(of: "--permission-mode").map { arguments[$0 + 1] })

        let sessionID = OneShotContinuation<String>()
        let reader = StreamJSONReader(handle: output.fileHandleForReading)
        reader.onSessionID = { sessionID.resume(returning: $0) }
        reader.onControl = { [weak self] line, id in
            Task {
                if let id { await identify(id) }
                await self?.handleControl(line, sessionID: id, stdin: channel, workingDirectory: workingDirectory)
            }
        }
        reader.onOutput = outputHandler()
        // 这一轮连同后台的事都做完了：关 stdin（EOF），claude 才会退出。
        reader.onIdle = { channel.close() }
        let launched = OneShotContinuation<Void>()
        reader.onFinished = { [weak self] result in
            // 一行 init 都没读到就结束了：别让调用方一直等到超时。
            sessionID.resume(throwing: Self.exitedWithoutSessionID)
            Task {
                guard (try? await launched.value()) != nil else { return }
                await self?.finish(result)
            }
        }
        let ledger = store.processes
        let ticket = UUID()
        process.terminationHandler = { _ in
            ledger.release(ticket)
            channel.close()
            // 收尾等读到 EOF：进程退出时 init / result 可能还在管道里没读，这时收尾会把它们丢掉
            // （没读到 init 还会被当成不认 `--name`，同一句话再跑一遍）。孙进程攥着 stdout 时 EOF 不来，过一会儿就不等了。
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.drainTimeout) { reader.finish() }
        }

        if let resuming, stopping.contains(resuming) {
            channel.close()
            throw Self.stoppedBeforeStart
        }
        do {
            try PlatformProcess.run(process)
        } catch {
            // 没起来：两根管子剩下的三端也关掉（stdin 的写端由 channel 关），Linux 上不会有人替我们关。
            channel.close()
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            try? input.fileHandleForReading.close()
            throw ConnectorError("起不了 claude：\(error.localizedDescription)")
        }
        // 给提示词之前记：记下之前崩掉的，它没收到提示词，stdin 一断就退了。
        ledger.record(process, token: ticket, owner: .claude, taskIds: [resuming ?? newID].compactMap { $0.map(Self.protocolId) })
        Task {
            try? await Task.sleep(for: .seconds(1))
            ledger.update(ticket)
        }
        reader.start()
        channel.send(stdin)
        let starting = resuming ?? "new:\(UUID().uuidString)"
        startingProcesses[starting] = process
        // 连接器停掉、又重新开始之后，同一个键可能已经是别的进程了。
        defer { if startingProcesses[starting] === process { startingProcesses.removeValue(forKey: starting) } }

        let id: String
        do {
            id = try await awaitSessionID(sessionID)
        } catch {
            channel.close()
            // 没有会话可登记，`finish` 不跑。
            launched.resume(throwing: error)
            guard await PlatformProcess.stop(process, interrupting: false, timing: stopTiming) else {
                if let resuming { holdUnstoppable(process, sessionID: resuming) }
                throw ConnectorError("claude 没有回应，也没能结束它", mayStillBeRunning: true,
                                     runningTaskId: resuming.map(Self.protocolId))
            }
            throw error
        }
        ledger.update(ticket, adding: Self.protocolId(id))
        // 拿到 id 的同时被停了：登记换到这个 id 上，信号已经发过。
        if let resuming, id != resuming, stopping.remove(resuming) != nil { stopping.insert(id) }
        ownProcesses[id] = process
        controls[id] = channel
        await registrationGate?()
        return Launch(sessionID: id, gate: launched)
    }

    /// 杀不掉的进程照旧占着它的会话：不起下一轮，`waitUntilStopped` 也不说停了，再点停止会再试。真退出了才放开。
    private func holdUnstoppable(_ process: Process, sessionID: String) {
        ownProcesses[sessionID] = process
        Task {
            while process.isRunning { try? await Task.sleep(for: .seconds(1)) }
            guard ownProcesses[sessionID] === process else { return }
            ownProcesses.removeValue(forKey: sessionID)
            stopping.remove(sessionID)
            await store.notifyLocalChange()
        }
    }

    /// 等 session id，带硬超时。两条路径抢的是同一个 `OneShotContinuation`，
    /// 所以"超时了但 id 随后到了"不会二次 resume。
    private func awaitSessionID(_ box: OneShotContinuation<String>) async throws -> String {
        let limit = sessionIDLimit
        let timer = Task {
            try? await Task.sleep(for: .seconds(limit))
            box.resume(throwing: ConnectorError("等 claude 回应超时"))
        }
        defer { timer.cancel() }
        return try await box.value()
    }

    /// 后台读完一轮之后的收尾：写最终状态。
    private func finish(_ result: StreamJSONReader.Result) async {
        guard let sessionID = result.sessionID else { return }
        progress?.endTurn(taskId(for: sessionID))
        // 进程登记先摘：会话可能已经被 `discard` 拿掉（合并并结束和这一轮退出撞上），登记不能跟着留下。
        ownProcesses.removeValue(forKey: sessionID)
        let stopped = stopping.remove(sessionID) != nil
        if let stdin = controls.removeValue(forKey: sessionID) {
            stdin.close()
            // 进程没了，挂在它 stdin 上的审批送不到了。
            for (key, hold) in holds where hold.isOn(stdin) {
                holds.removeValue(forKey: key)
                questionHolds.removeValue(forKey: key)
            }
        }
        guard sessions[sessionID] != nil else {
            await store.notifyLocalChange()
            return
        }
        let next = queued[sessionID]?.first
        if next != nil { queued[sessionID]?.removeFirst() }
        if queued[sessionID]?.isEmpty == true { queued.removeValue(forKey: sessionID) }
        apply(ClaudeHookEvent.synthetic(kind: .stop, sessionID: sessionID,
                                        cwd: sessions[sessionID]?.projectPath ?? "")) { session, _ in
            // 后面还排着续聊（停止之后又发的）：保持 running，不在两轮之间推一条"任务完成"。
            if next != nil {} else if stopped || session.status == .interrupted {
                session.status = .interrupted
            } else {
                session.status = result.failed ? .failed : .completed
                // 只认报错的 result 行的原文；没认出时留着 StopFailure hook 先给的原因（那一轮的 hook 可能先到）。
                if result.failed, let diagnosis = ClaudeFailure.diagnosis(result.errorText) {
                    session.failureDiagnosis = diagnosis
                }
            }
            session.pendingRequest = nil
            if let text = result.lastText?.trimmed, !text.isEmpty {
                session.lastMessage = String(text.prefix(Self.lastMessageLimit))
            }
        }
        if let next {
            do {
                let newID = try await resume(sessionID, with: next)
                // 分支出新 session 时，剩下的队列跟着新 id 走。
                if newID != sessionID, let rest = queued.removeValue(forKey: sessionID) { queued[newID] = rest }
            } catch {
                queued.removeValue(forKey: sessionID)
                if error as? ConnectorError != Self.stoppedBeforeStart { markFailed(sessionID, error) }
            }
        }
        await publish()
        // 状态没变时上面什么都不发（Stop hook 早就记成完成了，进程这时才真的退）；等着「停稳」的人也要被叫醒。
        await store.notifyLocalChange()
    }

    private func markFailed(_ sessionID: String, _ error: Error) {
        apply(ClaudeHookEvent.synthetic(kind: .stop, sessionID: sessionID,
                                        cwd: sessions[sessionID]?.projectPath ?? "")) { session, _ in
            session.status = .failed
            session.lastMessage = String(error.localizedDescription.prefix(Self.lastMessageLimit))
            session.failureDiagnosis = (error as? any FailureDiagnosing)?.diagnosis
        }
    }

}

private extension ClaudeHookEvent {
    /// 命令路径上用来复用 `apply(_:_:)` 的假事件：只带 id 与目录，其余字段留空。
    static func synthetic(kind: Kind, sessionID: String, cwd: String) -> ClaudeHookEvent {
        var object: [String: Any] = ["hook_event_name": kind.rawValue, "session_id": sessionID]
        if !cwd.isEmpty { object["cwd"] = cwd }
        // 这两个键保证能解析成功，强解不会爆。
        return ClaudeHookEvent(object: object)!
    }
}
