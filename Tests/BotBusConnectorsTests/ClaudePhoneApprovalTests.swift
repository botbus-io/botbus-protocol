import XCTest
@testable import BotBusConnectorKit
@testable import BotBusConnectors
import BotBusProtocol

/// 手机那一轮（本连接器自己起的 `claude -p`）的审批走控制协议：claude 在 stdout 写 `can_use_tool`，
/// 回答写回 stdin。老版本 Claude Code（2.1.268 之前）的 `-p` 根本不发 PermissionRequest hook，
/// 所以这里一概不靠 hook。协议 3.3 的项目级自动批准也在这条路上判；电脑上的轮次照旧走 hook 挂起。
final class ClaudePhoneApprovalTests: XCTestCase {
    private func tempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-approval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// 假 `claude`：读一行 user 消息（记进 `prompts.log`），吐 init，再吐 `request.json` 里的那行控制请求，读一行回答存进 `answer`，
    /// 然后吐 result，像真 claude 一样等 stdin 关了才退出（不报状态时连接器读到 result 就关）。
    ///
    /// `background`：像这一轮在后台开了子代理——主轮的 `result` 先出来，子代理的审批在它**之后**才到，跑完再吐
    /// 第二个 `result`。环境里有 `CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS=1` 才报 `session_state_changed`（同真 claude），
    /// idle 等子代理跑完才报。连接器要是读到第一个 `result` 就关了 stdin，`read` 读到 EOF，回答是空的。
    private func fakeClaude(in directory: URL, background: Bool = false) throws -> URL {
        try skipPOSIXScriptOnWindows()
        let url = directory.appendingPathComponent("claude")
        let dir = directory.path
        let turn = background ? """
        state running
        echo '{"type":"system","subtype":"init","session_id":"sess-auto"}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"a1","task_type":"local_agent","description":"sub"}]}'
        echo '{"type":"result","subtype":"success","result":"started"}'
        sleep 0.3
        cat "\(dir)/request.json"
        echo
        read -r answer
        printf '%s\\n' "$answer" > "\(dir)/answer.tmp" && mv "\(dir)/answer.tmp" "\(dir)/answer"
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
        echo '{"type":"result","subtype":"success","result":"done"}'
        state idle
        """ : """
        echo '{"type":"system","subtype":"init","session_id":"sess-auto"}'
        sleep 0.2
        cat "\(dir)/request.json"
        echo
        read -r answer
        printf '%s\\n' "$answer" > "\(dir)/answer.tmp" && mv "\(dir)/answer.tmp" "\(dir)/answer"
        echo '{"type":"result","subtype":"success","result":"done"}'
        """
        let script = """
        #!/bin/sh
        if [ "$1" = "--help" ]; then
          echo '  --effort <level>  Effort level (low, medium, high, max)'
          exit 0
        fi
        state() {
          [ "$CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS" = "1" ] &&
            echo '{"type":"system","subtype":"session_state_changed","state":"'"$1"'"}'
          true
        }
        read -r first
        printf '%s\\n' "$first" >> "\(dir)/prompts.log"
        \(turn)
        cat > /dev/null
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private struct Rig {
        var store: TaskStore
        var connector: ClaudeConnector
        var project: URL
        var directory: URL
    }

    private func makeRig(tool: String = "Bash", input: [String: Any] = ["command": "sw_vers"],
                         approvalTimeout: TimeInterval? = nil, background: Bool = false,
                         suggestions: ((URL) -> [[String: Any]])? = nil) throws -> Rig {
        let directory = try tempDirectory()
        let project = directory.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var body: [String: Any] = ["subtype": "can_use_tool", "tool_name": tool, "input": input, "tool_use_id": "toolu-1",
                                   "decision_reason": "This command requires approval"]
        if let suggestions { body["permission_suggestions"] = suggestions(project) }
        let request: [String: Any] = ["type": "control_request", "request_id": "ctl-1", "request": body]
        try JSONSerialization.data(withJSONObject: request).write(to: directory.appendingPathComponent("request.json"))
        let claude = try fakeClaude(in: directory, background: background)
        let store = TaskStore(identity: AgentIdentity(agentId: "agent-1"),
                              connectors: ConnectorRegistry(descriptors: [
                                  ConnectorDescriptor(kind: .claude, displayName: "Claude Code", defaultEnabled: true) {
                                      ConnectorProbe(available: true, status: .ok)
                                  },
                              ]))
        let connector = ClaudeConnector(store: store,
                                        paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { claude.path }, approvalTimeout: approvalTimeout)
        return Rig(store: store, connector: connector, project: project, directory: directory)
    }

    /// 连接器写回 stdin 的那行 `control_response` 里的 `response`。
    private func answer(_ rig: Rig) async throws -> [String: Any] {
        let url = rig.directory.appendingPathComponent("answer")
        await assertEventually(timeout: 5) { FileManager.default.fileExists(atPath: url.path) }
        let line = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(line["type"] as? String, "control_response")
        let response = try XCTUnwrap(line["response"] as? [String: Any])
        XCTAssertEqual(response["subtype"] as? String, "success")
        XCTAssertEqual(response["request_id"] as? String, "ctl-1", "回答对的是 claude 的 request_id，不是 tool_use_id")
        return try XCTUnwrap(response["response"] as? [String: Any])
    }

    private func waitForPending(_ rig: Rig) async -> TaskRecord? {
        await assertEventually(timeout: 5) { await rig.store.task(id: "claude:sess-auto")?.pendingRequest != nil }
        return await rig.store.task(id: "claude:sess-auto")
    }

    private func send(_ connector: ClaudeConnector, _ object: [String: Any]) async -> LocalHookServer.Reply {
        let body = try! JSONSerialization.data(withJSONObject: object)
        return await connector.handleHook(LocalHookServer.Request(method: "POST", target: "/hooks/claude",
                                                                  path: "/hooks/claude", headers: [:], body: body))
    }

    private func permissionHook(_ connector: ClaudeConnector, session: String, cwd: String) async -> LocalHookServer.Reply {
        await send(connector, ["hook_event_name": "PermissionRequest", "session_id": session, "cwd": cwd,
                               "tool_name": "Bash", "tool_use_id": "toolu-1", "tool_input": ["command": "sw_vers"]])
    }

    // MARK: - 审批送到手机

    func testPhoneTurnApprovalReachesThePhoneAndAllowIsWrittenToStdin() async throws {
        let rig = try makeRig()
        let events = await rig.store.events()
        let notified = Locked<[Notify]>([])
        let collector = Task {
            for await event in events { if let notify = event.notify { notified.withLock { $0.append(notify) } } }
        }
        defer { collector.cancel() }

        let outcome = try await rig.connector.start(projectPath: rig.project.path, prompt: "看看系统版本", images: [])
        XCTAssertEqual(outcome.taskId, "sess-auto")
        let record = await waitForPending(rig)
        XCTAssertEqual(record?.status, .waitingApproval)
        XCTAssertEqual(record?.origin, .watch)
        XCTAssertEqual(record?.pendingRequest?.id, "toolu-1")
        XCTAssertEqual(record?.pendingRequest?.kind, .permission)
        XCTAssertEqual(record?.pendingRequest?.summary, "Bash")
        XCTAssertEqual(record?.pendingRequest?.detail, "sw_vers")
        await assertEventually { notified.current.contains { $0.category == .taskApproval } }

        _ = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .allow)
        let response = try await answer(rig)
        XCTAssertEqual(response["behavior"] as? String, "allow")
        XCTAssertEqual(response["updatedInput"] as? [String: String], ["command": "sw_vers"], "原入参整份带回")
        let running = await rig.store.task(id: "claude:sess-auto")
        XCTAssertNil(running?.pendingRequest)
        await assertEventually(timeout: 5) { await rig.store.task(id: "claude:sess-auto")?.status == .completed }
        await rig.connector.stop()
    }

    /// `-p` 里拒绝只是这个工具没执行，Claude 接着往下做：任务仍在跑，不是中断。
    func testDenyIsWrittenToStdinAndTheTurnKeepsRunning() async throws {
        let rig = try makeRig()
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "看看系统版本", images: [])
        _ = await waitForPending(rig)

        _ = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .deny)
        let record = await rig.store.task(id: "claude:sess-auto")
        XCTAssertEqual(record?.status, .running)
        XCTAssertNil(record?.pendingRequest)
        let response = try await answer(rig)
        XCTAssertEqual(response["behavior"] as? String, "deny")
        XCTAssertNotNil(response["message"] as? String)
        await rig.connector.stop()
    }

    /// 手机一直不回：到点按拒绝回，绝不能变成允许；卡片收掉。
    /// 迟到的「批准」（手机上的旧卡片）不报错，改成一条续聊把批准说过去。
    func testUnansweredApprovalTimesOutAsDenyAndALateAllowBecomesAFollowUp() async throws {
        let rig = try makeRig(approvalTimeout: 0.3)
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "看看系统版本", images: [])
        _ = await waitForPending(rig)

        let response = try await answer(rig)
        XCTAssertEqual(response["behavior"] as? String, "deny")
        await assertEventually { await rig.store.task(id: "claude:sess-auto")?.pendingRequest == nil }
        let outcome = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .allow)
        XCTAssertEqual(outcome.taskId, "sess-auto")
        await assertEventually(timeout: 5) { self.prompts(rig).count == 2 }
        XCTAssertEqual(prompts(rig).last, "已批准：Bash · sw_vers，请继续。")
        await rig.connector.stop()
    }

    /// 超时已经按拒绝回过了，迟到的「拒绝」什么都不用做：回执成功，不另起一轮。
    func testLateDenyAfterTimeoutSendsNothing() async throws {
        let rig = try makeRig(approvalTimeout: 0.3)
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "看看系统版本", images: [])
        _ = await waitForPending(rig)
        _ = try await answer(rig)
        await assertEventually { await rig.store.task(id: "claude:sess-auto")?.pendingRequest == nil }

        _ = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .deny)
        await assertEventually(timeout: 5) { await rig.store.task(id: "claude:sess-auto")?.status == .completed }
        XCTAssertEqual(prompts(rig), ["看看系统版本"])
        await rig.connector.stop()
    }

    /// 提问同理：超时后才选好的答案当续聊发过去。
    func testLateAnswerToATimedOutQuestionBecomesAFollowUp() async throws {
        let rig = try makeRig(tool: "AskUserQuestion", input: ["questions": [
            ["question": "选哪个？", "header": "方案", "multiSelect": false,
             "options": [["label": "A"], ["label": "B"]]],
        ]], approvalTimeout: 0.3)
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "问我", images: [])
        _ = await waitForPending(rig)
        _ = try await answer(rig)
        await assertEventually { await rig.store.task(id: "claude:sess-auto")?.pendingRequest == nil }

        _ = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .allow,
                                            answers: ["0": ["B"]])
        await assertEventually(timeout: 5) { self.prompts(rig).count == 2 }
        XCTAssertEqual(prompts(rig).last, "B")
        await rig.connector.stop()
    }

    /// 假 claude 每次收到的那条 user 消息的文字。
    private func prompts(_ rig: Rig) -> [String] {
        let url = rig.directory.appendingPathComponent("prompts.log")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line in
            let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            let content = (object?["message"] as? [String: Any])?["content"] as? [[String: Any]]
            return content?.first { $0["type"] as? String == "text" }?["text"] as? String
        }
    }

    /// 停机时挂着的审批按拒绝回、进程随即终止：来得及读到的只能是拒绝，不能放行。
    func testStopNeverAllowsAPendingApproval() async throws {
        let rig = try makeRig()
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "看看系统版本", images: [])
        _ = await waitForPending(rig)
        await rig.connector.stop()
        try await Task.sleep(for: .milliseconds(300))
        let url = rig.directory.appendingPathComponent("answer")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let response = try await answer(rig)
        XCTAssertEqual(response["behavior"] as? String, "deny")
    }

    /// 装了 hooks 时 PermissionRequest 与控制协议并行到达：自己的轮次里 hook 立刻回空，只留控制协议那一张卡。
    func testPermissionHookDuringOwnTurnStaysOutOfTheWay() async throws {
        let rig = try makeRig()
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "看看系统版本", images: [])
        let reply = await permissionHook(rig.connector, session: "sess-auto", cwd: rig.project.path)
        guard case .now(let response) = reply else { return XCTFail("自己的轮次里 hook 不挂起") }
        XCTAssertEqual(response.status, 204)
        _ = await waitForPending(rig)
        _ = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .allow)
        let answered = try await answer(rig)
        XCTAssertEqual(answered["behavior"] as? String, "allow")
        await rig.connector.stop()
    }

    // MARK: - 提问

    /// `-p` 带了 permission host 才有 AskUserQuestion：同样经控制协议来，回答带 `answers`。
    func testAskUserQuestionOverStdinIsAnsweredWithAnswers() async throws {
        let rig = try makeRig(tool: "AskUserQuestion", input: ["questions": [
            ["question": "选哪个？", "header": "方案", "multiSelect": false,
             "options": [["label": "A"], ["label": "B"]]],
        ]])
        // 自动批准不放提问。
        await rig.store.setAutoApprove(true, project: rig.project.path)
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "问我", images: [])
        let record = await waitForPending(rig)
        XCTAssertEqual(record?.status, .waitingInput)
        XCTAssertEqual(record?.pendingRequest?.kind, .input)
        XCTAssertEqual(record?.pendingRequest?.questions?.first?.options.map(\.label), ["A", "B"])

        _ = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .allow,
                                            answers: ["0": ["B"]])
        let response = try await answer(rig)
        XCTAssertEqual(response["behavior"] as? String, "allow")
        let updated = try XCTUnwrap(response["updatedInput"] as? [String: Any])
        XCTAssertEqual(updated["answers"] as? [String: String], ["选哪个？": "B"])
        XCTAssertNotNil(updated["questions"], "updatedInput 整份替换入参，原来的问题要带回去")
        await rig.connector.stop()
    }

    // MARK: - 协议 3.3 项目级自动批准

    func testAutoApprovedProjectAllowsAtOnceWithoutACard() async throws {
        let rig = try makeRig()
        await rig.store.setAutoApprove(true, project: rig.project.path)
        let events = await rig.store.events()
        let notified = Locked<[Notify]>([])
        let pending = Locked(false)
        let collector = Task {
            for await event in events {
                if let notify = event.notify { notified.withLock { $0.append(notify) } }
                if event.task?.pendingRequest != nil { pending.withLock { $0 = true } }
            }
        }
        defer { collector.cancel() }

        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "跑测试", images: [])
        let response = try await answer(rig)
        XCTAssertEqual(response["behavior"] as? String, "allow")
        XCTAssertEqual(response["updatedInput"] as? [String: String], ["command": "sw_vers"])
        await assertEventually(timeout: 5) { await rig.store.task(id: "claude:sess-auto")?.status == .completed }
        let record = await rig.store.task(id: "claude:sess-auto")
        XCTAssertEqual(record?.autoApprove, true)
        XCTAssertFalse(pending.current, "放行的审批不建 pendingRequest")
        XCTAssertFalse(notified.current.contains { $0.category == .taskApproval }, "放行的审批不推通知")
        await rig.connector.stop()
    }

    /// 这一轮在后台开了子代理（`Agent` 的 `run_in_background`）：主轮的 `result` 先出来，子代理要审批时 stdin 得还开着，
    /// 否则 claude 报 "Tool permission request failed: Stream closed"，这一轮跑不了命令、改不了文件。
    func testBackgroundWorkAfterTheResultStillGetsApproved() async throws {
        let rig = try makeRig(background: true)
        await rig.store.setAutoApprove(true, project: rig.project.path)
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "后台干活", images: [])
        let response = try await answer(rig)
        XCTAssertEqual(response["behavior"] as? String, "allow")
        await assertEventually(timeout: 5) { await rig.store.task(id: "claude:sess-auto")?.status == .completed }
        let record = await rig.store.task(id: "claude:sess-auto")
        XCTAssertEqual(record?.lastMessage, "done", "跑完后台那一轮才收尾")
        await rig.connector.stop()
    }

    func testDesktopTurnInAutoApprovedProjectStillHolds() async throws {
        let rig = try makeRig()
        await rig.store.setAutoApprove(true, project: rig.project.path)
        // 电脑上自己跑的会话：只有 hook，没有本连接器的子进程。
        _ = await send(rig.connector, ["hook_event_name": "UserPromptSubmit", "session_id": "desk",
                                       "cwd": rig.project.path, "prompt": "在电脑上跑"])

        let reply = await permissionHook(rig.connector, session: "desk", cwd: rig.project.path)
        guard case .hold = reply else { return XCTFail("电脑上的轮次不受自动批准影响") }
        let record = await rig.store.task(id: "claude:desk")
        XCTAssertEqual(record?.status, .waitingApproval)
        XCTAssertEqual(record?.autoApprove, true, "项目开着，任务照样带标记；只是这一轮不是手机起的")
        await rig.connector.stop()
    }

    // MARK: - 以后都允许、自动修改文件（电脑上选的）

    private static let acceptEdits: [String: Any] = ["type": "setMode", "mode": "acceptEdits", "destination": "session"]

    private func grant(_ rig: Rig) async -> ApprovalGrant? { await rig.store.approvalGrant(requestId: "toolu-1") }

    func testAlwaysAllowSendsClaudesOwnRuleBack() async throws {
        let rule: [String: Any] = ["type": "addRules", "behavior": "allow", "destination": "session",
                                   "rules": [["toolName": "Bash", "ruleContent": "sw_vers"]]]
        let rig = try makeRig(suggestions: { _ in [rule] })
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "看看系统版本", images: [])
        _ = await waitForPending(rig)
        let offered = await grant(rig)
        XCTAssertEqual(offered, .rules(["Bash(sw_vers)"]))

        _ = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .allow,
                                            answers: ApprovalGrant.answers)
        let response = try await answer(rig)
        XCTAssertEqual(response["behavior"] as? String, "allow")
        let updates = try XCTUnwrap(response["updatedPermissions"] as? [[String: Any]])
        XCTAssertEqual(updates.map { $0["type"] as? String }, ["addRules"])
        XCTAssertEqual(updates.first?["destination"] as? String, "localSettings", "只记在这个进程里，下一条消息就忘了")
        let mode = await rig.store.approvalMode(project: rig.project.path)
        XCTAssertEqual(mode, .ask, "放行一条命令，不等于放行整个项目")
        await rig.connector.stop()
    }

    func testAPlainApprovalChangesNoRules() async throws {
        let rig = try makeRig(suggestions: { _ in [Self.acceptEdits] })
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "x", images: [])
        _ = await waitForPending(rig)
        _ = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .allow)
        let response = try await answer(rig)
        XCTAssertNil(response["updatedPermissions"])
        let modes = await rig.store.approvalModes
        XCTAssertTrue(modes.isEmpty)
        await rig.connector.stop()
    }

    func testAlwaysAllowAnEditSticksToTheProject() async throws {
        let rig = try makeRig(tool: "Write", input: ["file_path": "a.txt", "content": "x"],
                              suggestions: { _ in [Self.acceptEdits] })
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "写文件", images: [])
        _ = await waitForPending(rig)
        let offered = await grant(rig)
        XCTAssertEqual(offered, .edits)
        _ = try await rig.connector.approve(taskId: "claude:sess-auto", requestId: "toolu-1", decision: .allow,
                                            answers: ApprovalGrant.answers)
        let response = try await answer(rig)
        XCTAssertEqual((response["updatedPermissions"] as? [[String: Any]])?.first?["mode"] as? String, "acceptEdits")
        let mode = await rig.store.approvalMode(project: rig.project.path)
        XCTAssertEqual(mode, .edits)
        XCTAssertEqual(ClaudeConnector.arguments(resuming: nil, injection: nil, acceptsEdits: true).prefix(3),
                       ["-p", "--permission-mode", "acceptEdits"], "下一条消息起的进程自己带上")
        await rig.connector.stop()
    }

    /// 这些 Claude Code 也建议切到 acceptEdits，可切了之后照样会问：不能给一个不算数的「以后都允许」。
    func testAlwaysAllowIsNotOfferedOutsideTheProjectOrForSettings() async throws {
        for path in ["/etc/hosts", ".git/hooks/pre-commit", ".claude/settings.json"] {
            let rig = try makeRig(tool: "Write", input: ["file_path": path, "content": "x"],
                                  suggestions: { _ in [Self.acceptEdits] })
            _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "写文件", images: [])
            _ = await waitForPending(rig)
            let offered = await grant(rig)
            XCTAssertNil(offered, path)
            await rig.connector.stop()
        }
        let rig = try makeRig(suggestions: { project in
            [Self.acceptEdits, ["type": "addDirectories", "destination": "session",
                                "directories": [project.deletingLastPathComponent().path]]]
        })
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "x", images: [])
        _ = await waitForPending(rig)
        let offered = await grant(rig)
        XCTAssertNil(offered, "要碰项目外的目录")
        await rig.connector.stop()
    }

    func testSwitchingTheModeReachesTheRunningTurn() async throws {
        let rig = try makeRig()
        _ = try await rig.connector.start(projectPath: rig.project.path, prompt: "x", images: [])
        _ = await waitForPending(rig)
        await rig.store.setApprovalMode(.edits, project: rig.project.path)
        await rig.connector.approvalModeChanged()
        let url = rig.directory.appendingPathComponent("answer")
        await assertEventually(timeout: 5) { FileManager.default.fileExists(atPath: url.path) }
        let line = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(line["type"] as? String, "control_request")
        XCTAssertEqual((line["request"] as? [String: String]), ["subtype": "set_permission_mode", "mode": "acceptEdits"])
        await rig.connector.stop()
    }

    // MARK: - 编解码

    func testControlRequestParsing() throws {
        let line = Data(#"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"tool_use_id":"t1"}}"#.utf8)
        guard case .canUseTool(let id, let tool, let input, let toolUseID, _)? = ClaudeControlRequest(line: line) else {
            return XCTFail("认得 can_use_tool")
        }
        XCTAssertEqual([id, tool, toolUseID], ["r1", "Bash", "t1"])
        XCTAssertEqual(try JSONSerialization.jsonObject(with: input) as? [String: String], ["command": "ls"])
        XCTAssertEqual(ClaudeControlRequest(line: Data(#"{"type":"control_cancel_request","request_id":"r1"}"#.utf8)),
                       .cancel(requestID: "r1"))
        XCTAssertEqual(ClaudeControlRequest(line: Data(#"{"type":"control_request","request_id":"r2","request":{"subtype":"hook_callback"}}"#.utf8)),
                       .unsupported(requestID: "r2", subtype: "hook_callback"))
        XCTAssertNil(ClaudeControlRequest(line: Data(#"{"type":"assistant"}"#.utf8)))
    }

    func testControlResponsesAreSingleLines() throws {
        let original = Data(#"{"command":"ls"}"#.utf8)
        for decision in [ClaudePermissionDecision.allow(updatedInput: nil), .deny(message: "不行")] {
            let data = ClaudeControlOutput.response(requestID: "r1", decision: decision, originalInput: original)
            XCTAssertEqual(data.last, 0x0A)
            XCTAssertEqual(data.filter { $0 == 0x0A }.count, 1)
        }
        let error = ClaudeControlOutput.error(requestID: "r2", message: "no")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: error) as? [String: Any])
        XCTAssertEqual(object["response"] as? [String: String], ["subtype": "error", "request_id": "r2", "error": "no"])
    }
}
