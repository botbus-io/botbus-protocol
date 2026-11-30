import Foundation

/// app 给连接器的"agent 工具"配置（spec 3.2）：嵌在 app 里的 `botbus` CLI 与本机工具服务器地址。
///
/// 两者任一缺失（开发环境没嵌 CLI、工具服务器没起来）就完全不注入，行为与没有这个功能时一致。
public struct AgentToolsConfiguration: Sendable, Hashable {
    /// `BotBus.app/Contents/Helpers/botbus` 的绝对路径。
    public var cliPath: String
    /// `http://127.0.0.1:<port>`，本机工具服务器（`LocalToolAPI`）。
    public var toolsURL: String

    public init(cliPath: String, toolsURL: String) {
        self.cliPath = cliPath
        self.toolsURL = toolsURL
    }

    /// CLI 真的在那儿且可执行、地址非空。每次注入前现查：app 被挪走或 CLI 被删了就别往 agent 手里塞一个坏路径。
    public var isUsable: Bool {
        !toolsURL.isEmpty && !cliPath.isEmpty && PlatformPath.isExecutableFile(cliPath)
    }
}

/// 注入给 agent 的说明文字。各连接器共用同一份，内含 CLI 的绝对路径。
public enum AgentToolsInstructions {
    /// - Parameter mcp: agent 这一侧有没有接上 `botbus` MCP server。Pi 没有 MCP、Hermes 的 `-q` 模式不能临时加 MCP，
    ///   它们只能在 shell 里调 CLI，说明文字就不提 MCP，免得 agent 去找一个不存在的工具。
    public static func text(cliPath: String, mcp: Bool = true) -> String {
        let intro = "This task was sent from the user's phone through BotBus. The user is not at this computer: they cannot see its screen or open localhost URLs. When you build or change something visual, share it"
        let tools: String
        if mcp {
            tools = """
             with the `botbus` tools (MCP server `botbus`, or the CLI at `\(cliPath)`):
            - `share_preview` with a `port` for a running dev server, or a `directory` for static files (serves `index.html`). In this environment background processes may be killed when your turn ends, so to run a dev server pass its `command` (and `cwd`) and BotBus will keep it running.
            - `share_file` for screenshots, images, videos or other files; `share_link` for public URLs. Videos are compressed automatically.
            """
        } else {
            tools = """
             by running the `botbus` CLI at `\(cliPath)` from your shell (`--help` lists everything):
            - `preview --port <port>` for a running dev server, or `preview --dir <dir>` for static files (serves `index.html`). Background processes may be killed when your turn ends, so to run a dev server pass `--cmd "<command>"` (and `--cwd <dir>`) and BotBus will keep it running.
            - `share <file>` for screenshots, images, videos or other files; `link <url>` for public URLs. Videos are compressed automatically.
            """
        }
        return intro + tools + "\n" + """
        Prefer relative URLs or the dev server's proxy over hard-coded `http://localhost:…` API URLs so the page works through the preview tunnel. Keep your final answer short; the user reads it on a phone.
        """
    }
}

/// 不经手机、由宿主自己发起的一轮（例如电脑端按计划派给 agent 的活）的附加要求。
///
/// 调用方在发起 `startTask` / `followUp` 的那个任务里 `AgentRunContext.$current.withValue(…)`，再交给
/// `CommandDispatcher.handle(_:)`：分发器与连接器在同一条调用链上（含分发器为去重开的子任务），task-local 一路传下去。
/// 只作用于这一次调用，连接器自己之后起的轮次（排队的续聊、重启后自动 resume）读不到它。
public struct AgentRunContext: Sendable, Hashable {
    /// 预先签发的 token（`TaskContextRegistry.issue()`），注入时用它代替新签发的；调用方据此把工具请求对回自己的记录。
    /// nil = 照常签发。
    public var token: String?
    /// 替换注入给 agent 的说明文字（默认那段说的是「任务来自用户手机」）。nil = 默认说明。
    public var instructions: String?
    /// 无人值守：这一轮的审批由连接器直接放行，向用户提问的工具直接拒绝——没有人会来回答。
    /// 目前 Claude 与 Codex 连接器认它；别的连接器照常把审批交给手机。
    public var unattended: Bool
    /// 追加给 agent 进程与 `botbus` MCP server 的环境变量（与 `BOTBUS_*` 三个变量一起注入，同名时它们优先）。
    public var environment: [String: String]
    /// 只给 agent 进程本身的环境变量（不进 MCP 配置、不给 `botbus` MCP server）：这一轮用哪个账号或接口，
    /// 比如 `CLAUDE_CODE_OAUTH_TOKEN`、`ANTHROPIC_BASE_URL`、`CODEX_HOME`。值为空串 = 从继承来的环境里去掉这个变量
    ///（免得宿主环境里的 `ANTHROPIC_API_KEY` 盖过这一轮的令牌）。Claude 连接器把它记在会话上，之后这条会话的续聊
    ///（手机发的也算）沿用，直到连接器重启；Codex 只用于 `codex exec` 起的这一轮（续聊走 app-server，用本机登录）。
    public var processEnvironment: [String: String]
    /// 模型名由调用方担保（自定义接口的模型不在连接器报的列表里）：连接器只查写法（`ModelOption.isValidId`），不对列表。
    public var acceptsAnyModel: Bool

    public init(token: String? = nil, instructions: String? = nil, unattended: Bool = false,
                environment: [String: String] = [:], processEnvironment: [String: String] = [:],
                acceptsAnyModel: Bool = false) {
        self.token = token
        self.instructions = instructions
        self.unattended = unattended
        self.environment = environment
        self.processEnvironment = processEnvironment
        self.acceptsAnyModel = acceptsAnyModel
    }

    /// 把 `processEnvironment` 叠到一份完整的子进程环境上：非空的设上，空串的去掉。
    public static func applying(_ overrides: [String: String], to base: [String: String]) -> [String: String] {
        var result = base
        for (key, value) in overrides {
            if value.isEmpty { result.removeValue(forKey: key) } else { result[key] = value }
        }
        return result
    }

    @TaskLocal public static var current: AgentRunContext?

    /// 拒绝提问时回给 agent 的话（无人值守的轮次）。
    public static let unattendedQuestionRefusal =
        "Nobody is watching this run, so questions cannot be answered. Decide on your own, or leave a message "
        + "for the person through the tools described in your instructions, then finish."
}

/// 一次注入的全部内容：配置 + 这条任务的 token。连接器据此拼 Claude 的命令行或 Codex 的线程参数。
public struct AgentToolsInjection: Sendable, Hashable {
    public static let mcpServerName = "botbus"
    public static let toolsURLVariable = "BOTBUS_TOOLS_URL"
    public static let taskTokenVariable = "BOTBUS_TASK_TOKEN"
    public static let cliVariable = "BOTBUS_CLI"

    /// 宿主进程自己从环境里继承来、但不属于这一轮的工具变量：宿主若是从某个 agent 会话（例如手机任务）的
    /// shell 里起来的，环境里会带着**那条**任务的 token。原样传给子 agent 等于把别人的 token 借出去，
    /// 还会让「没配工具」的一轮也能调工具服务器。起子进程前一律剔掉，需要时由 `environment` 重新注入。
    public static let inheritedVariables = [toolsURLVariable, taskTokenVariable, cliVariable]

    /// `base` 去掉 `inheritedVariables` 与继承来的 Claude Code 会话变量后的一份，连接器起子进程的环境都从它开始。
    public static func strippingInherited(_ base: [String: String]) -> [String: String] {
        let insideClaudeSession = base[claudeSessionMarker] != nil
        return base.filter { !inheritedVariables.contains($0.key) && !(insideClaudeSession && isClaudeSessionVariable($0.key)) }
    }

    /// Claude Code 给它起的子进程设的标记：有它说明宿主本身是从某个 Claude Code 会话（命令行或桌面 app）里起来的。
    static let claudeSessionMarker = "CLAUDECODE"

    /// 那个会话塞给子进程的变量：会话 id、宿主的消息 socket 与令牌、`CLAUDE_CODE_SDK_HAS_HOST_AUTH_REFRESH`、
    /// `CLAUDE_CODE_ENTRYPOINT`、账号与组织 id……原样传给我们起的 claude，它会把自己当成那个会话的子会话，
    /// 用宿主会话的 Anthropic 登录令牌发请求：`ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_API_KEY` 被盖掉，
    /// 自定义接口回 401、账号池的账号也换不过去。只在带 `CLAUDECODE` 时剔（这时整组 `CLAUDE_CODE_*` 都是那个会话设的，
    /// 分不出哪些是用户自己的配置），`CLAUDE_CODE_OAUTH_TOKEN` 是登录用的，留着（账号池需要时自己覆盖）。
    static func isClaudeSessionVariable(_ name: String) -> Bool {
        if name == "CLAUDE_CODE_OAUTH_TOKEN" { return false }
        return ["CLAUDECODE", "CLAUDE_PID", "CLAUDE_EFFORT", "AI_AGENT"].contains(name)
            || ["CLAUDE_CODE_", "CLAUDE_AGENT_SDK_", "CLAUDE_PREVIEW_"].contains(where: name.hasPrefix)
    }

    public var configuration: AgentToolsConfiguration
    public var token: String
    /// 替换默认说明文字（`AgentRunContext.instructions`）；nil = 默认那段。
    public var customInstructions: String?
    /// 追加的环境变量（`AgentRunContext.environment`）。
    public var extraEnvironment: [String: String]

    public init(configuration: AgentToolsConfiguration, token: String, customInstructions: String? = nil,
                extraEnvironment: [String: String] = [:]) {
        self.configuration = configuration
        self.token = token
        self.customInstructions = customInstructions
        self.extraEnvironment = extraEnvironment
    }

    /// 配置可用时签发（或续聊时复用）一个 token，否则 nil = 不注入。
    /// 当前任务带着 `AgentRunContext` 时用它预签的 token 与说明文字。
    /// - Parameter reusing: 续聊的任务 id；它之前签过 token 就沿用，agent 手里那份一直有效。
    public static func make(_ configuration: AgentToolsConfiguration?, registry: TaskContextRegistry,
                            reusing taskId: String? = nil) async -> AgentToolsInjection? {
        guard let configuration, configuration.isUsable else { return nil }
        if let context = AgentRunContext.current,
           context.token != nil || context.instructions != nil || !context.environment.isEmpty {
            var token: String
            if let preset = context.token {
                token = preset
            } else if let taskId, let existing = await registry.token(for: taskId) {
                token = existing
            } else {
                token = await registry.issue()
            }
            return AgentToolsInjection(configuration: configuration, token: token,
                                       customInstructions: context.instructions, extraEnvironment: context.environment)
        }
        if let taskId, let existing = await registry.token(for: taskId) {
            return AgentToolsInjection(configuration: configuration, token: existing)
        }
        return AgentToolsInjection(configuration: configuration, token: await registry.issue())
    }

    /// 三个环境变量：子进程（Claude 的 shell、Codex 的 shell 与 MCP server）都靠它们找到工具服务器。
    public var environment: [String: String] {
        extraEnvironment.merging([Self.toolsURLVariable: configuration.toolsURL,
                                  Self.taskTokenVariable: token,
                                  Self.cliVariable: configuration.cliPath]) { _, injected in injected }
    }

    public var instructions: String {
        customInstructions ?? AgentToolsInstructions.text(cliPath: configuration.cliPath)
    }
    /// 只有 shell、没有 MCP 的 agent（Pi、Hermes 的 `-q`）用这一份。替换过的说明原样给（调用方自己要写清 CLI 的用法）。
    public var cliOnlyInstructions: String {
        customInstructions ?? AgentToolsInstructions.text(cliPath: configuration.cliPath, mcp: false)
    }

    /// `claude -p` 的追加参数。**必须放在 prompt 位置参数之后**：`--mcp-config` / `--allowedTools`
    /// 是可变参数，会把后面的位置参数当成自己的值吞掉；调用方随后再接 `--output-format` 等 `--flag` 来收尾。
    public func claudeArguments() -> [String] {
        ["--append-system-prompt", instructions,
         "--mcp-config", mcpConfigJSON(),
         "--allowedTools", "mcp__\(Self.mcpServerName)"]
    }

    /// Claude 的内联 MCP 配置：`{"mcpServers":{"botbus":{"command":<cli>,"args":["mcp"],"env":{…}}}}`。
    public func mcpConfigJSON() -> String {
        let object: [String: Any] = [
            "mcpServers": [
                Self.mcpServerName: [
                    "command": configuration.cliPath,
                    "args": ["mcp"],
                    "env": environment,
                ] as [String: Any],
            ],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Codex `thread/start` / `thread/resume` 的 `config` 覆盖。**点路径写到叶子**：
    /// 写 `mcp_servers.botbus = {…}` 或 `shell_environment_policy = {…}` 会整张表覆盖用户自己的配置。
    public func codexConfig() -> JSONValue {
        var config: [String: JSONValue] = [
            "mcp_servers.\(Self.mcpServerName).command": .string(configuration.cliPath),
            "mcp_servers.\(Self.mcpServerName).args": .array([.string("mcp")]),
        ]
        for (name, value) in environment {
            config["mcp_servers.\(Self.mcpServerName).env.\(name)"] = .string(value)
            config["shell_environment_policy.set.\(name)"] = .string(value)
        }
        return .object(config)
    }
}
