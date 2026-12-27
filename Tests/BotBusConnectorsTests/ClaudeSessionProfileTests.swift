import XCTest
@testable import BotBusConnectorKit
@testable import BotBusConnectors
import BotBusProtocol

/// 按任务 id 给会话设定的假来源。
struct FakeSessionProfiles: SessionProfileProviding {
    let table = Locked<[String: SessionProfile]>([:])
    func sessionProfile(for taskId: String) async -> SessionProfile? { table.current[taskId] }
}

/// 会话自己的设定（`SessionProfile`）在 Claude 这边：起进程与每一次 `--resume` 都带上说明、插件目录与环境，
/// 审批方式优先于项目的，审批抢在会话登记之前到也不误放行。
final class ClaudeSessionProfileTests: XCTestCase {
    private struct Rig {
        var store: TaskStore
        var connector: ClaudeConnector
        var directory: URL
        var project: String { directory.appendingPathComponent("app").path }
    }

    /// 假 `claude`：第 N 次调用把参数（NUL 分隔）与环境记进 `args.N` / `env.N`。
    /// `asks`：init 之后**紧跟着**要一次审批（和 init 同一次写出去，抢在连接器登记会话之前），回答记进 `answer.N`。
    /// `forks`：`--resume` 时报一个新的 session id。`hold`：答完之后再读一行控制消息才结束，记进 `control.N`。
    private func makeRig(asks: Bool = false, forks: Bool = false, hold: Bool = false, tools: Bool = false,
                         suggestions: String = "[]", help: String = "", dies: Bool = false,
                         conversations: URL? = nil) throws -> Rig {
        try skipPOSIXScriptOnWindows()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("app"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let dir = directory.path
        let request = #"{"type":"control_request","request_id":"ctl","request":{"subtype":"can_use_tool","tool_name":"Write","input":{"file_path":"a.txt","content":"x"},"tool_use_id":"'"$n-$sid"'","permission_suggestions":\#(suggestions)}}"#
        let ask = asks ? """
        printf '%s\\n%s\\n' "$init" '\(request)'
        read -r answer; printf '%s' "$answer" > "\(dir)/answer.tmp" && mv "\(dir)/answer.tmp" "\(dir)/answer.$n"
        """ : "echo \"$init\""
        let wait = hold ? """
        read -r control; printf '%s' "$control" > "\(dir)/control.tmp" && mv "\(dir)/control.tmp" "\(dir)/control.$n"
        """ : "sleep 0.3"
        let script = """
        #!/bin/sh
        [ "$1" = "--help" ] && { echo "\(help)"; exit 0; }
        n=$(($(cat "\(dir)/count" 2>/dev/null || echo 0) + 1)); echo $n > "\(dir)/count"
        sid=sess
        for a in "$@"; do [ "$previous" = "--session-id" ] && sid="$a"; previous="$a"; done
        \(forks ? "[ \"$2\" = \"--resume\" ] && sid=\"$3-f\"" : "")
        env > "\(dir)/env.$n"
        for a in "$@"; do printf '%s\\0' "$a"; done > "\(dir)/args.tmp" && mv "\(dir)/args.tmp" "\(dir)/args.$n"
        read -r first
        \(dies ? "exit 1" : "")
        init='{"type":"system","subtype":"init","session_id":"'"$sid"'"}'
        \(ask)
        \(wait)
        echo '{"type":"result","subtype":"success","result":"done"}'
        cat > /dev/null
        """
        let claude = directory.appendingPathComponent("claude")
        try Data(script.utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        let store = TaskStore(identity: AgentIdentity(agentId: "agent-1"),
                              connectors: ConnectorRegistry(descriptors: [
                                  ConnectorDescriptor(kind: .claude, displayName: "Claude Code", defaultEnabled: true) {
                                      ConnectorProbe(available: true, status: .ok)
                                  },
                              ]), conversations: conversations.map { ConversationArchive(url: $0, saveDelay: 3600) })
        let configuration = tools ? AgentToolsConfiguration(cliPath: anyExecutablePath, toolsURL: "http://127.0.0.1:1") : nil
        let connector = ClaudeConnector(store: store,
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path }, tools: { configuration })
        addTeardownBlock { await connector.stop() }
        return Rig(store: store, connector: connector, directory: directory)
    }

    private func contents(_ rig: Rig, _ name: String) async throws -> Data {
        let url = rig.directory.appendingPathComponent(name)
        await assertEventually(timeout: 5) { FileManager.default.fileExists(atPath: url.path) }
        return try Data(contentsOf: url)
    }

    private func arguments(_ rig: Rig, _ call: Int) async throws -> [String] {
        try await contents(rig, "args.\(call)").split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    private func value(_ flag: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }

    private func environment(_ rig: Rig, _ call: Int) async throws -> [String] {
        String(decoding: try await contents(rig, "env.\(call)"), as: UTF8.self).components(separatedBy: "\n")
    }

    private func behavior(_ rig: Rig, _ call: Int) async throws -> String? {
        let line = try JSONSerialization.jsonObject(with: await contents(rig, "answer.\(call)")) as? [String: Any]
        return ((line?["response"] as? [String: Any])?["response"] as? [String: Any])?["behavior"] as? String
    }

    private func waitUntilDone(_ rig: Rig, _ id: String) async {
        await assertEventually(timeout: 5) { await rig.store.task(id: id)?.status == .completed }
    }

    private func start(_ rig: Rig, _ profile: SessionProfile?) async throws {
        _ = try await rig.connector.start(projectPath: rig.project, prompt: "做", images: [], selection: ModelSelection(),
                                          profile: profile)
    }

    private let member = SessionProfile(instructions: "你是做视频的", skills: [], approvalMode: nil,
                                        environment: ["ROLE_X": "member"], claudePluginDirectory: "/tmp/plugin dir")

    // MARK: - 参数

    private static let modernHelp = "--session-id <uuid>  --settings <file-or-json>"

    /// 用户自己的设置是从不询问时，定了每次询问的会话也得来问；新建与每次续聊都明说。
    func testAskIsEnforcedOnEveryRun() async throws {
        let rig = try makeRig(help: Self.modernHelp)
        _ = try await rig.connector.start(projectPath: rig.project, prompt: "做", images: [], selection: ModelSelection(),
                                          profile: SessionProfile(approvalMode: .ask))
        let first = try await arguments(rig, 1)
        XCTAssertEqual(value("--permission-mode", in: first), "default")
        XCTAssertFalse(first.contains("--settings"))
        let id = try XCTUnwrap(value("--session-id", in: first))
        _ = try await rig.connector.followUp(taskId: "claude:\(id)", prompt: "继续", images: [])
        let second = try await arguments(rig, 2)
        XCTAssertEqual(value("--resume", in: second), id)
        XCTAssertEqual(value("--permission-mode", in: second), "default")
    }

    /// acceptEdits 是 Claude Code 自己判的：不许自动改的目录要写成它的规则交过去。
    func testEditsCarryTheProtectedDirectory() async throws {
        let rig = try makeRig(help: Self.modernHelp)
        _ = try await rig.connector.start(projectPath: rig.project, prompt: "做", images: [], selection: ModelSelection(),
                                          profile: SessionProfile(approvalMode: .edits))
        let arguments = try await arguments(rig, 1)
        XCTAssertEqual(value("--permission-mode", in: arguments), "acceptEdits")
        let settings = try XCTUnwrap(value("--settings", in: arguments))
        let rules = try JSONSerialization.jsonObject(with: Data(settings.utf8)) as? [String: [String: [String]]]
        XCTAssertEqual(rules, ["permissions": ["ask": ["Edit(**/.botbus/team/**)"]]])
    }

    /// 普通对话与 `.all`：一个参数都不多，新版 claude 也一样。
    func testOrdinaryAndAllSessionsKeepTheUsersOwnConfiguration() async throws {
        for profile in [nil, SessionProfile(approvalMode: .all)] {
            let rig = try makeRig(help: Self.modernHelp)
            _ = try await rig.connector.start(projectPath: rig.project, prompt: "做", images: [], selection: ModelSelection(),
                                              profile: profile)
            let arguments = try await arguments(rig, 1)
            XCTAssertFalse(arguments.contains("--permission-mode"))
            XCTAssertFalse(arguments.contains("--settings"))
            XCTAssertEqual(arguments.contains("--session-id"), profile != nil, "先定 id 只为自己定了审批方式的会话")
        }
    }

    /// 先记后跑：进程起来之后什么都没来得及记（这里是 init 之前就没了），重启后也认得出这条会话。
    func testTheModeIsOnDiskBeforeTheProcessStarts() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claude-approvals-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let rig = try makeRig(help: Self.modernHelp, dies: true, conversations: url)
        do {
            _ = try await rig.connector.start(projectPath: rig.project, prompt: "做", images: [], selection: ModelSelection(),
                                              profile: SessionProfile(approvalMode: .ask))
            XCTFail("应该失败")
        } catch {}
        let arguments = try await arguments(rig, 1)
        let id = try XCTUnwrap(value("--session-id", in: arguments))
        let store = TaskStore(identity: AgentIdentity(agentId: "agent-1"), conversations: ConversationArchive(url: url))
        await store.setApprovalMode(.all, project: rig.project)
        let mode = await store.approvalMode(taskId: "claude:\(id)", workingDirectory: rig.project)
        XCTAssertEqual(mode, .ask)
    }

    /// 跑着的一轮收紧成每次询问：起的时候没管过它的权限模式，也要换过去。
    func testTighteningFromAllReachesTheRunningProcess() async throws {
        let rig = try makeRig(hold: true)
        _ = try await rig.connector.start(projectPath: rig.project, prompt: "做", images: [], selection: ModelSelection(),
                                          profile: SessionProfile(approvalMode: .all))
        await rig.store.setSessionApproval(.ask, taskId: "claude:sess")
        await rig.connector.approvalModeChanged()
        let line = String(decoding: try await contents(rig, "control.1"), as: UTF8.self)
        XCTAssertTrue(line.contains("set_permission_mode") && line.contains("default"), line)
    }

    func testArgumentsMergeInstructionsIntoOneFlag() {
        let injection = AgentToolsInjection(configuration: AgentToolsConfiguration(cliPath: "/cli", toolsURL: "http://x"),
                                            token: "t", extraEnvironment: ["ROLE_X": "member", "BOTBUS_TASK_TOKEN": "假的"])
        let arguments = ClaudeConnector.arguments(resuming: "s", injection: injection, profile: member)
        XCTAssertEqual(arguments.filter { $0 == "--append-system-prompt" }.count, 1)
        XCTAssertEqual(value("--append-system-prompt", in: arguments), injection.instructions + "\n\n你是做视频的")
        XCTAssertEqual(value("--plugin-dir", in: arguments), "/tmp/plugin dir")
        XCTAssertTrue(injection.mcpConfigJSON().contains(#""ROLE_X":"member""#), "MCP server 的环境里也要有")
        XCTAssertEqual(injection.environment["BOTBUS_TASK_TOKEN"], "t", "设定盖不掉工具自己的变量")
        // 可变参数仍由后面的 flag 收尾。
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--allowedTools")! + 2], "--input-format")
    }

    // MARK: - 续聊重带

    /// 工具没配好也要带；每一次 `--resume`（含排队的）都重新带。
    func testEveryResumeCarriesTheProfileAgain() async throws {
        let rig = try makeRig()
        let profiles = FakeSessionProfiles()
        profiles.table.withLock { $0["claude:sess"] = member }
        await rig.store.setSessionProfiles(profiles)
        try await start(rig, member)
        for prompt in ["二", "三"] { _ = try await rig.connector.followUp(taskId: "claude:sess", prompt: prompt) }
        for call in 1...3 {
            let arguments = try await arguments(rig, call)
            XCTAssertEqual(value("--plugin-dir", in: arguments), "/tmp/plugin dir", "第 \(call) 次")
            XCTAssertEqual(value("--append-system-prompt", in: arguments), "你是做视频的")
            XCTAssertFalse(arguments.contains("--mcp-config"))
            let environment = try await environment(rig, call)
            XCTAssertTrue(environment.contains("ROLE_X=member"))
        }
        let last = try await arguments(rig, 3)
        XCTAssertEqual(value("--resume", in: last), "sess")
    }

    /// 分支出新 session：provider 只认得旧 id，接着在新 id 上续聊也要带。
    func testForkedSessionsKeepTheProfile() async throws {
        let rig = try makeRig(forks: true, tools: true)
        let profiles = FakeSessionProfiles()
        profiles.table.withLock { $0["claude:sess"] = member }
        await rig.store.setSessionProfiles(profiles)
        try await start(rig, member)
        await waitUntilDone(rig, "claude:sess")
        let forked = try await rig.connector.followUp(taskId: "claude:sess", prompt: "二")
        XCTAssertEqual(forked.taskId, "sess-f")
        await waitUntilDone(rig, "claude:sess-f")
        let again = try await rig.connector.followUp(taskId: "claude:sess-f", prompt: "三")
        XCTAssertEqual(again.taskId, "sess-f-f")
        for call in 2...3 {
            let arguments = try await arguments(rig, call)
            XCTAssertEqual(value("--plugin-dir", in: arguments), "/tmp/plugin dir", "第 \(call) 次")
            XCTAssertTrue(value("--mcp-config", in: arguments)?.contains(#""ROLE_X":"member""#) == true)
        }
    }

    func testOrdinarySessionsGetNothingExtra() async throws {
        let rig = try makeRig()
        let profiles = FakeSessionProfiles()
        profiles.table.withLock { $0["claude:someone-else"] = member }
        await rig.store.setSessionProfiles(profiles)
        try await start(rig, nil)
        _ = try await rig.connector.followUp(taskId: "claude:sess", prompt: "二")
        for call in 1...2 {
            let arguments = try await arguments(rig, call)
            XCTAssertNil(value("--plugin-dir", in: arguments))
            XCTAssertNil(value("--append-system-prompt", in: arguments))
        }
    }

    // MARK: - 审批

    /// 审批抢在会话登记之前到（新建与分支各一次）：登记停在闸门上，这时 store 只能靠控制请求自己先认会话。
    /// 不认的话就按项目判，自动批准的项目会把「每次询问」的会话放行。
    func testApprovalBeforeRegistrationUsesTheSessionsOwnMode() async throws {
        let rig = try makeRig(asks: true, forks: true)
        await rig.store.setApprovalMode(.all, project: rig.project)
        for (call, id) in [(1, "sess"), (2, "sess-f")] {
            let gate = Gate()
            let reached = Locked(false)
            await rig.connector.setRegistrationGate {
                reached.withLock { $0 = true }
                await gate.wait()
            }
            let returned = Locked(false)
            let turn = Task {
                if call == 1 {
                    try await self.start(rig, SessionProfile(approvalMode: .ask))
                } else {
                    _ = try await rig.connector.followUp(taskId: "claude:sess", prompt: "二")
                }
                returned.withLock { $0 = true }
            }
            let answered = rig.directory.appendingPathComponent("answer.\(call)").path
            await assertEventually(timeout: 5) {
                let pending = await rig.store.task(id: "claude:\(id)")?.pendingRequest != nil
                return pending || FileManager.default.fileExists(atPath: answered)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: answered), "第 \(call) 次被项目的自动批准放行了")
            XCTAssertTrue(reached.current)
            XCTAssertFalse(returned.current, "审批确实是在登记之前判的")

            gate.open()
            try await turn.value
            let record = await rig.store.task(id: "claude:\(id)")
            XCTAssertEqual(record?.status, .waitingApproval, "登记不能把先到的卡片盖掉")
            _ = try await rig.connector.approve(taskId: "claude:\(id)", requestId: "\(call)-\(id)", decision: .deny)
            await waitUntilDone(rig, "claude:\(id)")
        }
    }

    func testAskWinsOverAnAutoApprovedProject() async throws {
        for forks in [false, true] {
            let rig = try makeRig(asks: true, forks: forks)
            await rig.store.setApprovalMode(.all, project: rig.project)
            try await start(rig, SessionProfile(approvalMode: .ask))
            await assertEventually(timeout: 5) { await rig.store.task(id: "claude:sess")?.pendingRequest != nil }
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.directory.appendingPathComponent("answer.1").path))
            _ = try await rig.connector.approve(taskId: "claude:sess", requestId: "1-sess", decision: .deny)
            await waitUntilDone(rig, "claude:sess")

            let next = try await rig.connector.followUp(taskId: "claude:sess", prompt: "二")
            let id = "claude:\(next.taskId)"
            XCTAssertEqual(id, forks ? "claude:sess-f" : "claude:sess")
            await assertEventually(timeout: 5) { await rig.store.task(id: id)?.pendingRequest != nil }
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.directory.appendingPathComponent("answer.2").path))
            await rig.connector.stop()
        }
    }

    func testAllAppliesToThisSessionOnly() async throws {
        let rig = try makeRig(asks: true)
        try await start(rig, SessionProfile(approvalMode: .all))
        let allowed = try await behavior(rig, 1)
        XCTAssertEqual(allowed, "allow")
        let record = await rig.store.task(id: "claude:sess")
        XCTAssertEqual(record?.autoApprove, true)
        let mode = await rig.store.approvalMode(project: rig.project)
        XCTAssertEqual(mode, .ask)
        let other = await rig.store.autoApproves(taskId: "claude:other", workingDirectory: rig.project)
        XCTAssertFalse(other)
    }

    func testEditsModeFollowsTheSessionNotTheProject() async throws {
        let rig = try makeRig()
        await rig.store.setApprovalMode(.edits, project: rig.project)
        try await start(rig, SessionProfile(approvalMode: .ask))
        _ = try await rig.connector.followUp(taskId: "claude:sess", prompt: "二")
        for call in 1...2 {
            let arguments = try await arguments(rig, call)
            XCTAssertFalse(arguments.contains("acceptEdits"), "第 \(call) 次")
        }
        await rig.store.setSessionApproval(.edits, taskId: "claude:sess")
        await rig.store.setApprovalMode(.ask, project: rig.project)
        _ = try await rig.connector.followUp(taskId: "claude:sess", prompt: "三")
        let third = try await arguments(rig, 3)
        XCTAssertEqual(value("--permission-mode", in: third), "acceptEdits")
    }

    /// 经分发器起的一轮：放权收回，正在跑的进程马上收到。
    func testTighteningReachesTheRunningTurn() async throws {
        let rig = try makeRig(hold: true)
        let dispatcher = CommandDispatcher(store: rig.store, connectors: [rig.connector])
        let command = Command(id: "c1", createdAt: ProtocolJSON.timestamp(), agentId: "", kind: .startTask,
                              startTask: .init(source: .claude, projectPath: rig.project, prompt: "做"))
        let result = await dispatcher.handleLocal(command, profile: SessionProfile(approvalMode: .edits))
        XCTAssertTrue(result.ok, result.error ?? "")
        let first = try await arguments(rig, 1)
        XCTAssertEqual(value("--permission-mode", in: first), "acceptEdits")
        await rig.store.setSessionApproval(.ask, taskId: "claude:sess")
        let line = try JSONSerialization.jsonObject(with: await contents(rig, "control.1")) as? [String: Any]
        XCTAssertEqual(line?["request"] as? [String: String], ["subtype": "set_permission_mode", "mode": "default"])
    }

    /// 「以后都允许」改文件是记在项目上的：会话有自己的审批方式时不给，挂出来之后才有的也不去改项目。
    func testAlwaysAllowNeverWidensTheProject() async throws {
        let suggestions = #"[{"type":"setMode","mode":"acceptEdits","destination":"session"}]"#
        let own = try makeRig(asks: true, suggestions: suggestions)
        try await start(own, SessionProfile(approvalMode: .ask))
        await assertEventually(timeout: 5) { await own.store.task(id: "claude:sess")?.pendingRequest != nil }
        let offered = await own.store.task(id: "claude:sess")?.pendingRequest?.alwaysAllow
        XCTAssertNil(offered)

        let late = try makeRig(asks: true, suggestions: suggestions)
        try await start(late, nil)
        await assertEventually(timeout: 5) { await late.store.task(id: "claude:sess")?.pendingRequest != nil }
        let grant = await late.store.approvalGrant(requestId: "1-sess")
        XCTAssertEqual(grant, .edits)
        await late.store.setSessionApproval(.ask, taskId: "claude:sess")
        _ = try await late.connector.approve(taskId: "claude:sess", requestId: "1-sess", decision: .allow,
                                             answers: ApprovalGrant.answers)
        let answer = String(decoding: try await contents(late, "answer.1"), as: UTF8.self)
        XCTAssertFalse(answer.contains("updatedPermissions"))
        let modes = await late.store.approvalModes
        XCTAssertTrue(modes.isEmpty)
    }
}
