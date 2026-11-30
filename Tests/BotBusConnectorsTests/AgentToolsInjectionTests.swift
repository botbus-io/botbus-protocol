import XCTest
@testable import BotBusConnectorKit
@testable import BotBusConnectors
import BotBusProtocol

/// 手机任务的 agent 工具注入（spec 3.2）：说明文字、Claude 命令行、MCP 配置，以及真的起一个假 `claude` 看参数与环境。
final class AgentToolsInjectionTests: XCTestCase {
    private let cliPath = "/Applications/BotBus.app/Contents/Helpers/botbus"

    private func injection(token: String = "tok-123") -> AgentToolsInjection {
        AgentToolsInjection(configuration: AgentToolsConfiguration(cliPath: cliPath, toolsURL: "http://127.0.0.1:4567"),
                            token: token)
    }

    private func tempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func executable(_ name: String, in directory: URL, script: String) throws -> URL {
        if name != "botbus" { try skipPOSIXScriptOnWindows() }
        let name = name == "botbus" ? fakeCLIName : name
        let url = directory.appendingPathComponent(name)
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    // MARK: - 纯函数

    func testInstructionsInterpolateCLIPath() {
        let text = AgentToolsInstructions.text(cliPath: cliPath)
        XCTAssertTrue(text.hasPrefix("This task was sent from the user's phone through BotBus."))
        XCTAssertTrue(text.contains("or the CLI at `\(cliPath)`"))
        XCTAssertTrue(text.contains("`share_preview`"))
        XCTAssertTrue(text.contains("`share_file`"))
        XCTAssertTrue(text.contains("Keep your final answer short; the user reads it on a phone."))
    }

    func testEnvironmentAndMCPConfig() throws {
        let value = injection()
        XCTAssertEqual(value.environment, ["BOTBUS_TOOLS_URL": "http://127.0.0.1:4567",
                                           "BOTBUS_TASK_TOKEN": "tok-123",
                                           "BOTBUS_CLI": cliPath])
        let parsed = try JSONSerialization.jsonObject(with: Data(value.mcpConfigJSON().utf8)) as? [String: Any]
        let server = try XCTUnwrap((parsed?["mcpServers"] as? [String: Any])?["botbus"] as? [String: Any])
        XCTAssertEqual(server["command"] as? String, cliPath)
        XCTAssertEqual(server["args"] as? [String], ["mcp"])
        XCTAssertEqual(server["env"] as? [String: String], value.environment)
        XCTAssertFalse(value.mcpConfigJSON().contains("\\/"), "路径不转义斜杠，便于人读")
    }

    func testMakeRequiresUsableConfigurationAndReusesTokens() async throws {
        let registry = TaskContextRegistry()
        let none = await AgentToolsInjection.make(nil, registry: registry)
        XCTAssertNil(none)
        let missing = await AgentToolsInjection.make(AgentToolsConfiguration(cliPath: "/nonexistent/botbus",
                                                                             toolsURL: "http://127.0.0.1:1"),
                                                     registry: registry)
        XCTAssertNil(missing, "开发环境没嵌 CLI：完全不注入")
        let noURL = await AgentToolsInjection.make(AgentToolsConfiguration(cliPath: anyExecutablePath, toolsURL: ""),
                                                   registry: registry)
        XCTAssertNil(noURL)

        let usable = AgentToolsConfiguration(cliPath: anyExecutablePath, toolsURL: "http://127.0.0.1:1")
        let made = await AgentToolsInjection.make(usable, registry: registry, reusing: "claude:s1")
        let fresh = try XCTUnwrap(made)
        await registry.bind(fresh.token, taskId: "claude:s1")
        let reused = await AgentToolsInjection.make(usable, registry: registry, reusing: "claude:s1")
        XCTAssertEqual(reused?.token, fresh.token)
    }

    /// 宿主自己派的活：预签的 token、换掉的说明文字、追加的环境变量都只作用于带着上下文的这次调用。
    func testRunContextOverridesTokenInstructionsAndEnvironment() async throws {
        let registry = TaskContextRegistry()
        let usable = AgentToolsConfiguration(cliPath: anyExecutablePath, toolsURL: "http://127.0.0.1:1")
        let preset = await registry.issue()
        let context = AgentRunContext(token: preset, instructions: "你是这台电脑上的开发助手", unattended: true,
                                      environment: ["RUN_LABEL": "dev", "BOTBUS_TASK_TOKEN": "spoofed"])
        let made = await AgentRunContext.$current.withValue(context) {
            await AgentToolsInjection.make(usable, registry: registry)
        }
        let injection = try XCTUnwrap(made)
        XCTAssertEqual(injection.token, preset)
        XCTAssertEqual(injection.instructions, "你是这台电脑上的开发助手")
        XCTAssertEqual(injection.cliOnlyInstructions, "你是这台电脑上的开发助手")
        XCTAssertEqual(injection.environment["RUN_LABEL"], "dev")
        XCTAssertEqual(injection.environment["BOTBUS_TASK_TOKEN"], preset, "注入的三个变量优先")
        XCTAssertTrue(injection.mcpConfigJSON().contains("RUN_LABEL"))
        XCTAssertTrue(injection.claudeArguments().contains("你是这台电脑上的开发助手"))

        let plain = await AgentToolsInjection.make(usable, registry: registry)
        XCTAssertNotEqual(plain?.token, preset, "上下文之外照常签发")
        XCTAssertNil(plain?.environment["RUN_LABEL"])
        XCTAssertTrue(plain?.instructions.hasPrefix("This task was sent from the user's phone") == true)
    }

    // MARK: - Claude 命令行

    func testClaudeArgumentsWithoutInjection() {
        XCTAssertEqual(ClaudeConnector.arguments(resuming: nil, injection: nil),
                       ["-p", "--input-format", "stream-json", "--permission-prompt-tool", "stdio", "--output-format", "stream-json", "--verbose"])
        XCTAssertEqual(ClaudeConnector.arguments(resuming: "s1", injection: nil),
                       ["-p", "--resume", "s1", "--input-format", "stream-json", "--permission-prompt-tool", "stdio", "--output-format", "stream-json", "--verbose"])
    }

    /// `--mcp-config` / `--allowedTools` 是可变参数：必须被下一个 `--flag` 收尾，否则会吞掉后面的参数。
    /// prompt 不是位置参数（走 stdin），所以参数里不会出现它。
    func testClaudeArgumentOrderKeepsVariadicFlagsTerminated() throws {
        let value = injection()
        let arguments = ClaudeConnector.arguments(resuming: "s1", injection: value)
        XCTAssertEqual(Array(arguments.prefix(3)), ["-p", "--resume", "s1"])
        XCTAssertEqual(Array(arguments[3..<(3 + value.claudeArguments().count)]), value.claudeArguments())
        let append = try XCTUnwrap(arguments.firstIndex(of: "--append-system-prompt"))
        let mcp = try XCTUnwrap(arguments.firstIndex(of: "--mcp-config"))
        let allowed = try XCTUnwrap(arguments.firstIndex(of: "--allowedTools"))
        XCTAssertEqual(arguments[append + 1], value.instructions)
        XCTAssertEqual(arguments[mcp + 1], value.mcpConfigJSON())
        XCTAssertEqual(arguments[allowed + 1], "mcp__botbus")
        XCTAssertEqual(arguments[allowed + 2], "--input-format", "--allowedTools 的值后面紧跟一个 --flag 收尾")
        XCTAssertEqual(Array(arguments.suffix(7)), ["--input-format", "stream-json", "--permission-prompt-tool", "stdio", "--output-format", "stream-json", "--verbose"])
    }

    func testClaudeEnvironmentMergesOverInherited() {
        XCTAssertEqual(ClaudeConnector.environment(adding: [:], to: ["PATH": "/usr/bin", "HOME": "/Users/me"]),
                       ["PATH": "/usr/bin", "HOME": "/Users/me"], "没有注入就原样继承")
        let merged = ClaudeConnector.environment(adding: ["BOTBUS_TASK_TOKEN": "new"],
                                                 to: ["PATH": "/usr/bin", "BOTBUS_TASK_TOKEN": "stale"])
        XCTAssertEqual(merged, ["PATH": "/usr/bin", "BOTBUS_TASK_TOKEN": "new"])
    }

    // MARK: - 起一个假 claude

    /// 假 `claude`：把参数（NUL 分隔）与三个环境变量写进文件，吐一行 init 与一行 result。
    /// 带 `--resume` 时报一个新的 session id，模拟桌面会话被分支。
    /// stdin 的第一行（这一轮的 user 消息）存进文件；连接器要等 `result` 才关 stdin，所以只读一行，不能读到 EOF。
    /// 末尾停一会儿再退：真的 claude 一轮要跑好几秒，连接器在进程退出时若还没读到 init 行就判它失败，
    /// 立刻退出的假进程会和 stdout 的读取抢跑。
    private func fakeClaude(in directory: URL) throws -> URL {
        let record = directory.path
        return try executable("claude", in: directory, script: """
        #!/bin/sh
        sid="sess-1"
        for a in "$@"; do [ "$a" = "--resume" ] && sid="fork-1"; done
        for a in "$@"; do printf '%s\\0' "$a"; done > "\(record)/$sid.args"
        printf '%s\\n%s\\n%s\\n' "$BOTBUS_TOOLS_URL" "$BOTBUS_TASK_TOKEN" "$BOTBUS_CLI" > "\(record)/$sid.env"
        printf '%s' "$HOME" > "\(record)/$sid.home"
        head -n 1 > "\(record)/$sid.stdin"
        echo '{"type":"system","subtype":"init","session_id":"'"$sid"'"}'
        echo '{"type":"result","subtype":"success","result":"done"}'
        sleep 0.5
        """)
    }

    private func makeClaudeStore() -> TaskStore {
        TaskStore(identity: AgentIdentity(agentId: "agent-1"),
                  connectors: ConnectorRegistry(descriptors: [
                      ConnectorDescriptor(kind: .claude, displayName: "Claude Code", defaultEnabled: true) {
                          ConnectorProbe(available: true, status: .ok)
                      },
                  ]))
    }

    /// 假 claude 从 stdin 收到的那条 user 消息里的文字。
    private func stdinText(_ directory: URL, _ sid: String) throws -> String? {
        let line = try Data(contentsOf: directory.appendingPathComponent("\(sid).stdin"))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        let content = (object["message"] as? [String: Any])?["content"] as? [[String: Any]]
        return content?.last?["text"] as? String
    }

    private func recorded(_ directory: URL, _ sid: String) throws -> (arguments: [String], environment: [String]) {
        let args = try Data(contentsOf: directory.appendingPathComponent("\(sid).args"))
        let env = try String(contentsOf: directory.appendingPathComponent("\(sid).env"), encoding: .utf8)
        let arguments = args.split(separator: 0, omittingEmptySubsequences: false).dropLast().map {
            String(decoding: $0, as: UTF8.self)
        }
        return (Array(arguments), Array(env.components(separatedBy: "\n").dropLast()))
    }

    func testClaudeStartInjectsToolsAndBindsSessionThenFollowUpForkReusesToken() async throws {
        let directory = try tempDirectory()
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let claude = try fakeClaude(in: directory)
        let cli = try executable("botbus", in: directory, script: "#!/bin/sh\nexit 0\n")
        let registry = TaskContextRegistry()
        let configuration = AgentToolsConfiguration(cliPath: cli.path, toolsURL: "http://127.0.0.1:4567")
        let store = makeClaudeStore()
        let connector = ClaudeConnector(store: store,
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path }, tools: { configuration }, registry: registry)

        let outcome = try await connector.start(projectPath: project.path, prompt: "做个落地页")
        XCTAssertEqual(outcome.taskId, "sess-1")
        let first = try recorded(directory, "sess-1")
        XCTAssertEqual(first.environment, ["http://127.0.0.1:4567", first.environment[1], cli.path])
        let token = first.environment[1]
        XCTAssertFalse(token.isEmpty)
        let bound = await registry.resolve(token, wait: 0)
        XCTAssertEqual(bound, "claude:sess-1")
        XCTAssertEqual(first.arguments, ClaudeConnector.arguments(
            resuming: nil, injection: AgentToolsInjection(configuration: configuration, token: token), name: "做个落地页"))
        XCTAssertEqual(try stdinText(directory, "sess-1"), "做个落地页")

        // 等这一轮跑完再续聊：还在跑时的续聊会排队（见 ClaudeFollowUpQueueTests）。
        await assertEventually(timeout: 5) { await store.task(id: "claude:sess-1")?.status == .completed }
        // 续聊分支出新 session：同一个 token 改绑到新 id。
        let branched = try await connector.followUp(taskId: "claude:sess-1", prompt: "改成深色")
        XCTAssertEqual(branched.taskId, "fork-1")
        let second = try recorded(directory, "fork-1")
        XCTAssertEqual(second.environment[1], token)
        XCTAssertEqual(Array(second.arguments.prefix(3)), ["-p", "--resume", "sess-1"])
        XCTAssertEqual(try stdinText(directory, "fork-1"), "改成深色")
        let rebound = await registry.resolve(token, wait: 0)
        XCTAssertEqual(rebound, "claude:fork-1")
        await connector.stop()
    }

    /// 宿主派的无人值守轮次以最高权限跑：`--permission-mode bypassPermissions` 排在可变参数之前，不会被 `--allowedTools` 吞掉。
    func testClaudeBypassModeComesBeforeTheVariadicFlags() throws {
        let value = injection()
        let arguments = ClaudeConnector.arguments(resuming: nil, injection: value, name: "员工", bypassPermissions: true)
        XCTAssertEqual(Array(arguments.prefix(4)), ["-p", "--name=员工", "--permission-mode", "bypassPermissions"])
        XCTAssertEqual(Array(arguments[4..<(4 + value.claudeArguments().count)]), value.claudeArguments())
        XCTAssertFalse(ClaudeConnector.arguments(resuming: nil, injection: value).contains("--permission-mode"))
    }

    /// 只有无人值守的轮次用 bypass；以 root 跑时 claude 拒绝这个模式（直接退出），不带，审批照旧由连接器放行。
    func testClaudeBypassesPermissionsOnlyForUnattendedTurnsAndNotAsRoot() {
        XCTAssertTrue(ClaudeConnector.bypassesPermissions(unattended: true, isRoot: false))
        XCTAssertFalse(ClaudeConnector.bypassesPermissions(unattended: true, isRoot: true))
        XCTAssertFalse(ClaudeConnector.bypassesPermissions(unattended: false, isRoot: false))
    }

    /// 无人值守的轮次（`AgentRunContext.unattended`）新建与续聊都带 bypass；手机起的一轮不带，照常审批。
    func testUnattendedClaudeTurnsRunInBypassModeButPhoneTurnsDoNot() async throws {
        let directory = try tempDirectory()
        let claude = try fakeClaude(in: directory)
        let store = makeClaudeStore()
        let connector = ClaudeConnector(store: store,
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path })
        let expected = !ClaudeConnector.runsAsRoot
        _ = try await AgentRunContext.$current.withValue(AgentRunContext(unattended: true)) {
            try await connector.start(projectPath: directory.path, prompt: "员工干活")
        }
        XCTAssertEqual(try recorded(directory, "sess-1").arguments.contains("bypassPermissions"), expected)
        await assertEventually(timeout: 5) { await store.task(id: "claude:sess-1")?.status == .completed }
        _ = try await AgentRunContext.$current.withValue(AgentRunContext(unattended: true)) {
            try await connector.followUp(taskId: "claude:sess-1", prompt: "接着干")
        }
        XCTAssertEqual(try recorded(directory, "fork-1").arguments.contains("bypassPermissions"), expected)
        await connector.stop()

        let phone = try tempDirectory()
        let phoneClaude = try fakeClaude(in: phone)
        let phoneConnector = ClaudeConnector(store: makeClaudeStore(),
                                             paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                             binary: { phoneClaude.path })
        _ = try await phoneConnector.start(projectPath: phone.path, prompt: "手机上新建")
        XCTAssertFalse(try recorded(phone, "sess-1").arguments.contains("--permission-mode"))
        await phoneConnector.stop()
    }

    /// 账号池：BotBus 起的这一轮带账号环境（只给 claude 进程，空串 = 去掉继承来的），自定义接口的模型不对 Claude 的列表；
    /// 之后手机的续聊（没有上下文）沿用同一份环境和模型，不会换回本机登录的账号。
    func testProcessEnvironmentAndAnyModelStickToTheSession() async throws {
        let directory = try tempDirectory()
        let record = directory.path
        let claude = try executable("claude", in: directory, script: """
        #!/bin/sh
        sid="sess-1"
        for a in "$@"; do [ "$a" = "--resume" ] && sid="fork-1"; done
        for a in "$@"; do printf '%s\\0' "$a"; done > "\(record)/$sid.args"
        printf '%s|%s|%s' "$ANTHROPIC_BASE_URL" "$ANTHROPIC_AUTH_TOKEN" "${PROFILE_PROBE-unset}" > "\(record)/$sid.env"
        head -n 1 > /dev/null
        echo '{"type":"system","subtype":"init","session_id":"'"$sid"'"}'
        echo '{"type":"result","subtype":"success","result":"done"}'
        sleep 0.5
        """)
        setTestEnvironment("PROFILE_PROBE", "inherited")
        defer { setTestEnvironment("PROFILE_PROBE", nil) }
        let store = makeClaudeStore()
        let connector = ClaudeConnector(store: store,
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path })
        let context = AgentRunContext(unattended: true,
                                      processEnvironment: ["ANTHROPIC_BASE_URL": "https://api.example.com",
                                                           "ANTHROPIC_AUTH_TOKEN": "sk-1", "PROFILE_PROBE": ""],
                                      acceptsAnyModel: true)
        _ = try await AgentRunContext.$current.withValue(context) {
            try await connector.start(projectPath: directory.path, prompt: "员工干活", images: [],
                                      selection: ModelSelection(model: "my-model"))
        }
        let env = { (sid: String) in try String(contentsOf: directory.appendingPathComponent("\(sid).env"), encoding: .utf8) }
        let args = { (sid: String) -> [String] in
            let data = try Data(contentsOf: directory.appendingPathComponent("\(sid).args"))
            return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        }
        XCTAssertEqual(try env("sess-1"), "https://api.example.com|sk-1|unset", "空串的变量从继承的环境里去掉")
        XCTAssertTrue(try args("sess-1").contains("my-model"))
        await assertEventually(timeout: 5) { await store.task(id: "claude:sess-1")?.status == .completed }
        _ = try await connector.followUp(taskId: "claude:sess-1", prompt: "手机上接着问")
        XCTAssertEqual(try env("fork-1"), "https://api.example.com|sk-1|unset", "手机续聊沿用这条会话的账号")
        XCTAssertTrue(try args("fork-1").contains("my-model"))
        await connector.stop()

        // 没有担保时，列表里没有的模型照旧不收。
        let plain = ClaudeConnector(store: makeClaudeStore(),
                                    paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                    binary: { claude.path })
        do {
            _ = try await plain.start(projectPath: directory.path, prompt: "x", images: [], selection: ModelSelection(model: "my-model"))
            XCTFail("不认识的模型应该报错")
        } catch {}
        XCTAssertThrowsError(try ClaudeConnector.resolve(ModelSelection(model: "-x"), current: nil, acceptsAnyModel: true))
        await plain.stop()
    }

    func testClaudeWithoutToolsInheritsEnvironmentButNotToolVariables() async throws {
        let directory = try tempDirectory()
        let claude = try fakeClaude(in: directory)
        let connector = ClaudeConnector(store: makeClaudeStore(),
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path })
        _ = try await connector.start(projectPath: directory.path, prompt: "hi")
        let recorded = try recorded(directory, "sess-1")
        XCTAssertEqual(recorded.arguments, ["-p", "--name=hi", "--input-format", "stream-json", "--permission-prompt-tool", "stdio", "--output-format", "stream-json", "--verbose"])
        XCTAssertEqual(try stdinText(directory, "sess-1"), "hi")
        XCTAssertEqual(recorded.environment[1], "", "没配工具：宿主从别的会话继承来的 token 也不能漏给 claude")
        // 空环境的 claude 找不到 HOME 下的登录态，只会回 "Not logged in"。
        let home = try String(contentsOf: directory.appendingPathComponent("sess-1.home"), encoding: .utf8)
        XCTAssertEqual(home, ProcessInfo.processInfo.environment["HOME"])
        await connector.stop()
    }

    /// 老版本 claude 不认 `--name`：一行 init 都没吐就退了。不带名字再起一次，会话照样开起来。
    func testClaudeStartRetriesWithoutNameWhenOldCLIRejectsIt() async throws {
        let directory = try tempDirectory()
        let record = directory.path
        let claude = try executable("claude", in: directory, script: """
        #!/bin/sh
        for a in "$@"; do case "$a" in --name=*) echo "error: unknown option '$a'" >&2; exit 1;; esac; done
        for a in "$@"; do printf '%s\\0' "$a"; done > "\(record)/sess-1.args"
        printf '\\n\\n\\n' > "\(record)/sess-1.env"
        echo '{"type":"system","subtype":"init","session_id":"sess-1"}'
        echo '{"type":"result","subtype":"success","result":"done"}'
        sleep 0.5
        """)
        let connector = ClaudeConnector(store: makeClaudeStore(),
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path })
        let outcome = try await connector.start(projectPath: directory.path, prompt: "修复手表同步")
        XCTAssertEqual(outcome.taskId, "sess-1")
        XCTAssertEqual(try recorded(directory, "sess-1").arguments, ["-p", "--input-format", "stream-json", "--permission-prompt-tool", "stdio", "--output-format", "stream-json", "--verbose"])

        // 记住这个版本不认：第二次新建直接不带名字，只起一个进程。
        let attempts = directory.appendingPathComponent("attempts")
        try FileManager.default.removeItem(at: claude)
        _ = try executable("claude", in: directory, script: """
        #!/bin/sh
        echo x >> "\(attempts.path)"
        for a in "$@"; do case "$a" in --name=*) exit 1;; esac; done
        echo '{"type":"system","subtype":"init","session_id":"sess-2"}'
        echo '{"type":"result","subtype":"success","result":"done"}'
        sleep 0.5
        """)
        _ = try await connector.start(projectPath: directory.path, prompt: "再开一个")
        XCTAssertEqual(try String(contentsOf: attempts, encoding: .utf8), "x\n")
        await connector.stop()
    }

    // MARK: - Claude 发图（协议 2.9）

    func testClaudeStdinPayloadIsOneUserLineWithImagesThenText() throws {
        let data = try ClaudeConnector.stdinPayload(prompt: "这是什么", images: [
            (data: Data([1, 2, 3]), contentType: "image/png"),
            (data: Data([4, 5]), contentType: "image/jpeg"),
        ])
        XCTAssertEqual(data.last, 0x0A)
        XCTAssertEqual(data.filter { $0 == 0x0A }.count, 1, "只有一行")
        let line = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(line["type"] as? String, "user")
        let message = try XCTUnwrap(line["message"] as? [String: Any])
        XCTAssertEqual(message["role"] as? String, "user")
        let content = try XCTUnwrap(message["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["image", "image", "text"])
        XCTAssertEqual(content[0]["source"] as? [String: String],
                       ["type": "base64", "media_type": "image/png", "data": Data([1, 2, 3]).base64EncodedString()])
        XCTAssertEqual((content[1]["source"] as? [String: String])?["media_type"], "image/jpeg")
        XCTAssertEqual(content[2]["text"] as? String, "这是什么")

        let imageOnly = try ClaudeConnector.stdinPayload(prompt: "", images: [(data: Data([1]), contentType: "image/gif")])
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: imageOnly) as? [String: Any])
        let only = try XCTUnwrap((parsed["message"] as? [String: Any])?["content"] as? [[String: Any]])
        XCTAssertEqual(only.map { $0["type"] as? String }, ["image"], "有图没字就不放 text 块")

        // 不发图：prompt 同样经 stdin，只有一个 text 块。
        let textOnly = try ClaudeConnector.stdinPayload(prompt: "做个页面", images: [])
        let text = try XCTUnwrap(try JSONSerialization.jsonObject(with: textOnly) as? [String: Any])
        XCTAssertEqual((text["message"] as? [String: Any])?["content"] as? [[String: String]],
                       [["type": "text", "text": "做个页面"]])
    }

    func testClaudeImageMediaTypeFollowsExtension() {
        let cases = ["a.jpg": "image/jpeg", "a.JPEG": "image/jpeg", "a.png": "image/png",
                     "a.heic": "image/heic", "a.webp": "image/webp", "a.gif": "image/gif"]
        for (name, expected) in cases {
            XCTAssertEqual(ClaudeConnector.mediaType(for: URL(fileURLWithPath: "/tmp/\(name)")), expected, name)
        }
    }

    func testClaudeStartWithImagesWritesPayloadAsOneStdinLine() async throws {
        let directory = try tempDirectory()
        let claude = try fakeClaude(in: directory)
        // 一张大图：几 MB 的 stdin 远超管道缓冲，写入若卡在 actor 上，这里会超时。
        let big = directory.appendingPathComponent("big.png")
        try Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: big)
        let small = directory.appendingPathComponent("small.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: small)
        let connector = ClaudeConnector(store: makeClaudeStore(),
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path })

        let outcome = try await connector.start(projectPath: directory.path, prompt: "看图", images: [big, small])
        XCTAssertEqual(outcome.taskId, "sess-1")
        let recorded = try recorded(directory, "sess-1")
        XCTAssertEqual(recorded.arguments, ClaudeConnector.arguments(resuming: nil, injection: nil, name: "看图"))
        let stdin = try Data(contentsOf: directory.appendingPathComponent("sess-1.stdin"))
        let expected = try ClaudeConnector.stdinPayload(prompt: "看图", images: [
            (data: try Data(contentsOf: big), contentType: "image/png"),
            (data: try Data(contentsOf: small), contentType: "image/jpeg"),
        ])
        XCTAssertEqual(stdin, expected)
        await connector.stop()
    }

    /// 只发图新建任务：标题记「图片」（与 Codex 一致），不能是空串。
    func testClaudeImageOnlyStartTitlesTheTaskImage() async throws {
        let directory = try tempDirectory()
        let claude = try fakeClaude(in: directory)
        let image = directory.appendingPathComponent("shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: image)
        let store = makeClaudeStore()
        let connector = ClaudeConnector(store: store,
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path })

        _ = try await connector.start(projectPath: directory.path, prompt: "  \n", images: [image])
        let title = await store.task(id: "claude:sess-1")?.title
        XCTAssertEqual(title, "图片")
        await connector.stop()
    }

    func testClaudePromptTitleKeepsPlaceholderWhenPromptIsBlank() {
        let session = { ClaudeConnector.Session(sessionID: "s", projectPath: "/p/demo", title: "demo",
                                                titleSource: .placeholder, status: .running, origin: .watch,
                                                startedAt: "2026-09-25T00:00:00Z", updatedAt: "2026-09-25T00:00:00Z") }
        var withText = session()
        ClaudeConnector.applyPromptTitle(&withText, prompt: "  修一下登录 ", hasImages: true)
        XCTAssertEqual(withText.title, "修一下登录")
        XCTAssertEqual(withText.titleSource, .prompt)

        var imageOnly = session()
        ClaudeConnector.applyPromptTitle(&imageOnly, prompt: " ", hasImages: true)
        XCTAssertEqual(imageOnly.title, "图片")
        XCTAssertEqual(imageOnly.titleSource, .placeholder, "之后带字的 prompt 还能换掉它")

        var blank = session()
        ClaudeConnector.applyPromptTitle(&blank, prompt: "", hasImages: false)
        XCTAssertEqual(blank.title, "demo", "没字也没图时留着项目名占位")
        XCTAssertEqual(blank.titleSource, .placeholder)
    }

    func testClaudeFollowUpWithUnreadableImageFailsBeforeLaunching() async throws {
        let directory = try tempDirectory()
        let claude = try fakeClaude(in: directory)
        let connector = ClaudeConnector(store: makeClaudeStore(),
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path })
        do {
            _ = try await connector.followUp(taskId: "claude:s1", prompt: "",
                                             images: [directory.appendingPathComponent("missing.jpg")])
            XCTFail("图读不到不能起进程")
        } catch let error as ConnectorError {
            XCTAssertEqual(error.message, "读不到要发送的图片")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("fork-1.args").path))
        await connector.stop()
    }

    // MARK: - 继承来的工具变量（宿主从某个 agent 会话里起来时）

    private let inherited = ["BOTBUS_TOOLS_URL": "http://127.0.0.1:9", "BOTBUS_TASK_TOKEN": "parent-token",
                             "BOTBUS_CLI": "/parent/botbus",
                             "HOME": "/Users/me", "BOTBUS_LOG_PRIVATE": "1"]

    func testInheritedToolVariablesAreStrippedFromAgentEnvironment() {
        let environment = AgentBinary.environment(for: "/opt/fake/bin/pi", base: inherited)
        for name in AgentToolsInjection.inheritedVariables {
            XCTAssertNil(environment[name], "\(name) 是父会话的，不能漏给子 agent")
        }
        XCTAssertEqual(environment["HOME"], "/Users/me")
        XCTAssertEqual(environment["BOTBUS_LOG_PRIVATE"], "1", "只剔工具变量，别的 BOTBUS_* 照常继承")

        let claude = ClaudeConnector.environment(adding: [:], to: inherited)
        XCTAssertNil(claude[AgentToolsInjection.taskTokenVariable])
        XCTAssertEqual(claude["HOME"], "/Users/me")
    }

    /// 宿主从 Claude 桌面会话里起来时继承的那组变量（取自真机）：留着它们，claude 会用宿主会话的登录令牌，
    /// 自定义接口的 `ANTHROPIC_AUTH_TOKEN` 被盖掉、回 401。
    private let claudeSession = ["CLAUDECODE": "1", "CLAUDE_PID": "71393", "CLAUDE_EFFORT": "medium", "AI_AGENT": "claude-code",
                                 "CLAUDE_CODE_ENTRYPOINT": "claude-desktop", "CLAUDE_CODE_SESSION_ID": "4ee83f5a",
                                 "CLAUDE_CODE_CHILD_SESSION": "1", "CLAUDE_CODE_SDK_HAS_HOST_AUTH_REFRESH": "1",
                                 "CLAUDE_CODE_OAUTH_SCOPES": "user:inference", "CLAUDE_CODE_MESSAGING_SOCKET": "/tmp/cc-x",
                                 "CLAUDE_CODE_MESSAGING_TOKEN": "secret", "CLAUDE_CODE_ACCOUNT_UUID": "ea2044ab",
                                 "CLAUDE_AGENT_SDK_VERSION": "0.3.325", "CLAUDE_PREVIEW_CLASSIFIER_FLOOR": "1",
                                 "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat-own", "CLAUDE_CONFIG_DIR": "/Users/me/.claude-work",
                                 "ANTHROPIC_BASE_URL": "https://api.anthropic.com", "HOME": "/Users/me"]

    func testInheritedClaudeSessionVariablesAreStripped() {
        for environment in [ClaudeConnector.environment(adding: [:], to: claudeSession),
                            AgentBinary.environment(for: "/opt/fake/bin/pi", base: claudeSession)] {
            XCTAssertEqual(Set(environment.keys).subtracting(["PATH"]),
                           ["CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CONFIG_DIR", "ANTHROPIC_BASE_URL", "HOME"])
        }
        let endpoint = AgentRunContext.applying(["ANTHROPIC_BASE_URL": "http://192.168.8.65:8080", "ANTHROPIC_AUTH_TOKEN": "sk-x",
                                                 "CLAUDE_CODE_OAUTH_TOKEN": ""],
                                                to: ClaudeConnector.environment(adding: ClaudeConnector.streamEnvironment,
                                                                                to: claudeSession))
        XCTAssertEqual(endpoint["ANTHROPIC_AUTH_TOKEN"], "sk-x")
        XCTAssertNil(endpoint["CLAUDE_CODE_SDK_HAS_HOST_AUTH_REFRESH"])
        XCTAssertEqual(endpoint["CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS"], "1", "我们自己加的 CLAUDE_CODE_* 在剔之后叠上")
    }

    func testClaudeVariablesSurviveOutsideAClaudeSession() {
        let own = ["CLAUDE_CODE_USE_BEDROCK": "1", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "8000", "HOME": "/Users/me"]
        XCTAssertEqual(ClaudeConnector.environment(adding: [:], to: own), own, "不在 Claude 会话里时 CLAUDE_CODE_* 是用户自己的配置")
    }

    func testInjectedToolVariablesReplaceInheritedOnes() {
        let injected = injection(token: "own-token").environment
        let environment = AgentBinary.environment(for: "/opt/fake/bin/pi", adding: injected, base: inherited)
        XCTAssertEqual(environment[AgentToolsInjection.taskTokenVariable], "own-token")
        XCTAssertEqual(environment[AgentToolsInjection.cliVariable], cliPath)

        let claude = ClaudeConnector.environment(adding: injected, to: inherited)
        XCTAssertEqual(claude[AgentToolsInjection.taskTokenVariable], "own-token")
        XCTAssertEqual(claude[AgentToolsInjection.toolsURLVariable], "http://127.0.0.1:4567")
    }
}
