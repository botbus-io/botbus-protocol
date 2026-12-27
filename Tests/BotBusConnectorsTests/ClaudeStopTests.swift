import XCTest
@testable import BotBusConnectorKit
@testable import BotBusConnectors
import BotBusProtocol

/// 停就是真的停：进程退出之前不说停了，起会话失败之前进程已经不在。两个 agent 同时改一个项目就是从这里漏出去的。
final class ClaudeStopTests: XCTestCase {
    private struct Rig {
        var store: TaskStore
        var connector: ClaudeConnector
        var directory: URL

        func log() -> [String] {
            ((try? String(contentsOf: directory.appendingPathComponent("log"), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }

        func status(_ id: String = "s") async -> TaskStatus? { await store.task(id: "claude:\(id)")?.status }
    }

    /// `body` 里能用 `$LOG`、`$prompt`、`init <id>`、`result`。
    /// `reusing` = 同一个数据目录再起一个 BotBus，前一个没有收尾：等于崩溃后重启。
    private func makeRig(_ body: String, stop: PlatformProcess.StopTiming = .init(interrupt: .seconds(4)),
                         reusing previous: Rig? = nil, now: @escaping @Sendable () -> Date = { Date() }) async throws -> Rig {
        try skipPOSIXScriptOnWindows()
        let directory = previous?.directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        if [ "$1" = "--help" ]; then echo '  --effort <level>  Effort level (low, medium, high, max)'; exit 0; fi
        LOG="\(directory.appendingPathComponent("log").path)"
        init() { echo '{"type":"system","subtype":"init","session_id":"'"$1"'"}'; }
        result() { echo '{"type":"result","subtype":"success","result":"done"}'; }
        IFS= read -r line
        prompt=$(printf '%s' "$line" | sed -n 's/.*"text":"\\([^"]*\\)".*/\\1/p')
        echo "start $prompt" >> "$LOG"
        \(body)
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        let store = TaskStore(identity: AgentIdentity(agentId: "agent-1"), connectors: ConnectorRegistry(descriptors: [
            ConnectorDescriptor(kind: .claude, displayName: "Claude Code", defaultEnabled: true) {
                ConnectorProbe(available: true, status: .ok)
            },
        ]), conversations: ConversationArchive(url: directory.appendingPathComponent("conversations.json")))
        let connector = ClaudeConnector(store: store, paths: ClaudePaths(claudeHome: URL(fileURLWithPath: "/nonexistent")),
                                        binary: { url.path }, now: now)
        await connector.setTimeouts(stop: stop)
        return Rig(store: store, connector: connector, directory: directory)
    }

    /// 电脑上已有、没在跑的会话。
    private func seed(_ rig: Rig, event: String = "Stop") async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": event, "session_id": "s", "cwd": rig.directory.path, "last_assistant_message": "done",
        ])
        _ = await rig.connector.handleHook(LocalHookServer.Request(method: "POST", target: "/hooks/claude",
                                                                   path: "/hooks/claude", headers: [:], body: body))
    }

    private func waitUntilStopped(_ rig: Rig, _ id: String = "s", _ timeout: Duration = .seconds(10)) async -> Bool {
        await rig.connector.waitUntilStopped(taskId: "claude:\(id)", timeout: timeout)
    }

    /// 收到中断之后还要忙一会儿才退。
    private let slowToStop = """
    trap 'echo int >> "$LOG"; sleep 0.6; echo last >> "$LOG"; exit 130' INT
    init s
    while :; do sleep 0.05; done
    """

    func testInterruptedOnlyAfterTheProcessIsGone() async throws {
        let rig = try await makeRig(slowToStop)
        _ = try await rig.connector.start(projectPath: rig.directory.path, prompt: "one", images: [])
        let clock = ContinuousClock.now
        _ = try await rig.connector.interrupt(taskId: "claude:s")
        XCTAssertLessThan(clock.duration(to: .now), .milliseconds(500), "点停止马上有回应")
        await assertEventually(timeout: 3) { rig.log().contains("int") }
        var status = await rig.status()
        XCTAssertEqual(status, .running, "进程还在，不能说已经停了")
        var stopped = await waitUntilStopped(rig, "s", .zero)
        XCTAssertFalse(stopped)

        stopped = await waitUntilStopped(rig)
        XCTAssertTrue(stopped)
        XCTAssertEqual(rig.log().last, "last", "真的等到它退出")
        await assertEventually(timeout: 2) { await rig.status() == .interrupted }
        // 重试的中断：成功、不改状态。
        _ = try await rig.connector.interrupt(taskId: "claude:s")
        status = await rig.status()
        XCTAssertEqual(status, .interrupted)
        stopped = await waitUntilStopped(rig, "unknown", .zero)
        XCTAssertTrue(stopped, "BotBus 没在跑的会话就是停着的")
        await rig.connector.stop()
    }

    /// 中断和 SIGTERM 都不理：连它跑命令的 shell 一起杀掉。
    func testStubbornProcessIsKilledWithItsChildren() async throws {
        let rig = try await makeRig("""
        trap '' INT TERM
        ( while :; do echo tick >> "$LOG"; sleep 0.05; done ) &
        init s
        while :; do sleep 0.05; done
        """, stop: .init(interrupt: .milliseconds(200), terminate: .milliseconds(200)))
        _ = try await rig.connector.start(projectPath: rig.directory.path, prompt: "one", images: [])
        await assertEventually(timeout: 3) { rig.log().contains("tick") }
        _ = try await rig.connector.interrupt(taskId: "claude:s")
        let stopped = await waitUntilStopped(rig)
        XCTAssertTrue(stopped)
        let count = rig.log().count
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.log().count, count, "子进程还在接着干活")
        await rig.connector.stop()
    }

    func testStartTimeoutEndsTheProcessBeforeFailing() async throws {
        let rig = try await makeRig("sleep 1\necho worked >> \"$LOG\"\ninit s\nresult")
        await rig.connector.setTimeouts(sessionID: 0.4)
        do {
            _ = try await rig.connector.start(projectPath: rig.directory.path, prompt: "one", images: [])
            XCTFail("应该超时")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("超时"), error.localizedDescription)
            XCTAssertEqual((error as? ConnectorError)?.mayStillBeRunning, false)
        }
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(rig.log(), ["start one"], "报了失败，进程却还在干活")
        await rig.connector.stop()
    }

    func testFollowUpTimeoutEndsTheProcessAndDoesNotSwallowTheQueue() async throws {
        let rig = try await makeRig("sleep 1\necho worked >> \"$LOG\"\ninit s\nresult")
        await rig.connector.setTimeouts(sessionID: 0.4)
        try await seed(rig)
        let first = Task { try await rig.connector.followUp(taskId: "claude:s", prompt: "one", images: []) }
        await assertEventually(timeout: 3) { rig.log() == ["start one"] }
        _ = try await rig.connector.followUp(taskId: "claude:s", prompt: "queued", images: [])
        do {
            _ = try await first.value
            XCTFail("应该超时")
        } catch {}
        let stopped = await waitUntilStopped(rig, "s", .zero)
        XCTAssertTrue(stopped)
        let status = await rig.status()
        XCTAssertEqual(status, .failed, "排着的那条没跑成，要说出来")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(rig.log(), ["start one"])
        await rig.connector.stop()
    }

    /// 还没拿到 session id 就点停止：以前会报「只能在电脑上中断」，然后照样跑起来。
    func testInterruptWhileLaunching() async throws {
        let rig = try await makeRig("sleep 0.5\ninit s\nsleep 2\necho worked >> \"$LOG\"\nresult")
        try await seed(rig)
        let turn = Task { try await rig.connector.followUp(taskId: "claude:s", prompt: "one", images: []) }
        await assertEventually(timeout: 3) { rig.log() == ["start one"] }
        _ = try await rig.connector.interrupt(taskId: "claude:s")
        let stopped = await waitUntilStopped(rig)
        XCTAssertTrue(stopped)
        _ = try? await turn.value
        await assertEventually(timeout: 2) { await rig.status() == .interrupted }
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(rig.log(), ["start one"])
        await rig.connector.stop()
    }

    /// 停止期间它要的审批一律拒绝，项目开着自动批准也不放行。
    func testNothingIsApprovedWhileStopping() async throws {
        let ask = #"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"publish"},"tool_use_id":"t1"}}"#
        let rig = try await makeRig("""
        trap 'echo '"'"'\(ask)'"'"'; IFS= read -r answer; printf "%s\\n" "$answer" >> "$LOG"; exit 130' INT
        init s
        while :; do sleep 0.05; done
        """)
        await rig.store.setApprovalMode(.all, project: rig.directory.path)
        _ = try await rig.connector.start(projectPath: rig.directory.path, prompt: "one", images: [])
        _ = try await rig.connector.interrupt(taskId: "claude:s")
        let stopped = await waitUntilStopped(rig)
        XCTAssertTrue(stopped)
        let answer = try XCTUnwrap(rig.log().last)
        XCTAssertTrue(answer.contains("\"deny\""), answer)
        await rig.connector.stop()
    }

    /// 停止之后马上又发一句：等旧进程退出再跑，不并排跑，中间也不报「已中断」。
    func testMessageSentWhileStoppingRunsAfterTheOldProcess() async throws {
        let rig = try await makeRig("""
        trap 'sleep 0.4; echo "end $prompt" >> "$LOG"; exit 130' INT
        init s
        case "$prompt" in one) while :; do sleep 0.05; done ;; esac
        echo "end $prompt" >> "$LOG"
        result
        """)
        _ = try await rig.connector.start(projectPath: rig.directory.path, prompt: "one", images: [])
        _ = try await rig.connector.followUp(taskId: "claude:s", prompt: "dropped", images: [])
        _ = try await rig.connector.interrupt(taskId: "claude:s")
        _ = try await rig.connector.followUp(taskId: "claude:s", prompt: "two", images: [])
        await assertEventually(timeout: 5) { await rig.status() == .completed }
        XCTAssertEqual(rig.log(), ["start one", "end one", "start two", "end two"])
        await rig.connector.stop()
    }

    func testInterruptFollowsABranchedSession() async throws {
        let rig = try await makeRig("""
        trap 'echo int >> "$LOG"; exit 130' INT
        init branch
        while :; do sleep 0.05; done
        """)
        try await seed(rig)
        let outcome = try await rig.connector.followUp(taskId: "claude:s", prompt: "one", images: [])
        XCTAssertEqual(outcome.taskId, "branch")
        var stopped = await waitUntilStopped(rig, "branch", .zero)
        XCTAssertFalse(stopped)
        _ = try await rig.connector.interrupt(taskId: "claude:branch")
        stopped = await waitUntilStopped(rig, "branch")
        XCTAssertTrue(stopped)
        await assertEventually(timeout: 2) { await rig.status("branch") == .interrupted }
        XCTAssertEqual(rig.log(), ["start one", "int"])
        await rig.connector.stop()
    }

    // MARK: 崩溃后留下的进程

    private func ledger(_ rig: Rig) -> [ProcessLedger.Entry] {
        let url = rig.directory.appendingPathComponent("agent-processes.json")
        return (try? JSONDecoder().decode([ProcessLedger.Entry].self, from: Data(contentsOf: url))) ?? []
    }

    /// BotBus 没了、claude 还在干活：重启后先把它结束，再收这条会话的下一句话。
    func testLeftoverIsEndedBeforeTheNextTurn() async throws {
        let crashed = try await makeRig("""
        trap 'echo "int $prompt" >> "$LOG"; exit 130' INT
        init s
        while :; do sleep 0.05; done
        """)
        _ = try await crashed.connector.start(projectPath: crashed.directory.path, prompt: "one", images: [])
        XCTAssertEqual(ledger(crashed).map(\.taskIds), [["claude:s"]])

        let rig = try await makeRig("init s\nresult", reusing: crashed)
        var stopped = await waitUntilStopped(rig, "s", .zero)
        XCTAssertFalse(stopped, "还在跑，不能说停了")
        try await seed(rig)
        _ = try await rig.connector.followUp(taskId: "claude:s", prompt: "two", images: [])
        XCTAssertEqual(rig.log().prefix(3), ["start one", "int one", "start two"])
        stopped = await waitUntilStopped(rig)
        XCTAssertTrue(stopped)
        await assertEventually(timeout: 3) { self.ledger(rig).isEmpty }
        await rig.connector.stop()
        await crashed.connector.stop()
    }

    /// 连接器一启动就动手，不等第一条命令；停不下来之前中断也算收到。
    func testLeftoversAreEndedAtStartup() async throws {
        let crashed = try await makeRig("init s\nwhile :; do sleep 0.05; done")
        _ = try await crashed.connector.start(projectPath: crashed.directory.path, prompt: "one", images: [])
        let rig = try await makeRig("init s", reusing: crashed)
        await rig.connector.restoreRecentSessions()
        let stopped = await waitUntilStopped(rig)
        XCTAssertTrue(stopped)
        await assertEventually(timeout: 3) { self.ledger(rig).isEmpty }
        await crashed.connector.stop()
    }

    /// 启动时间对不上：pid 已经是别人的了，只划掉记录。
    func testARecycledPidIsNeverTouched() async throws {
        let crashed = try await makeRig("init s\nwhile :; do sleep 0.05; done")
        _ = try await crashed.connector.start(projectPath: crashed.directory.path, prompt: "one", images: [])
        // 脚本换壳之后身份才定下来。
        try await Task.sleep(for: .seconds(1.3))
        var entries = ledger(crashed)
        let pid = try XCTUnwrap(entries.first).process.pid
        XCTAssertEqual(PlatformProcess.identity(of: pid), entries.first?.process)
        entries[0].process.startedAt += "1"
        try JSONEncoder().encode(entries).write(to: crashed.directory.appendingPathComponent("agent-processes.json"))

        let rig = try await makeRig("init s", reusing: crashed)
        await rig.connector.restoreRecentSessions()
        await assertEventually(timeout: 3) { self.ledger(rig).isEmpty }
        XCTAssertTrue(PlatformProcess.exists(pid), "不是它起的那个，不能碰")
        let stopped = await waitUntilStopped(rig, "s", .zero)
        XCTAssertTrue(stopped)
        await crashed.connector.stop()
    }

    /// Stop hook 早就把状态记成完成了，后台的命令过一会儿才退：真退了要叫醒等着的人。
    func testExitAfterTheTurnWasAlreadyDoneWakesWhoeverIsWaiting() async throws {
        for forgotten in [false, true] {
            // 钟不走：时间只记到秒，退得快时收尾写下的和 hook 写下的一模一样。
            let fixed = Date()
            let rig = try await makeRig("init s\nresult\nwhile [ ! -f \"$LOG.go\" ]; do sleep 0.05; done", now: { fixed })
            _ = try await rig.connector.start(projectPath: rig.directory.path, prompt: "one", images: [])
            try await seed(rig)
            await assertEventually { await rig.status() == .completed }
            // 会话已经从列表里拿掉了也一样。
            if forgotten { await rig.connector.discard(taskId: "claude:s") }
            let stopped = await waitUntilStopped(rig, "s", .zero)
            XCTAssertFalse(stopped, "进程还在")
            let signal = await StopSignal(rig.store) { [connector = rig.connector] in
                await connector.waitUntilStopped(taskId: "claude:s", timeout: .zero)
            }
            try Data().write(to: rig.directory.appendingPathComponent("log.go"))
            let woken = await signal.arrived(within: 5)
            XCTAssertTrue(woken, "forgotten: \(forgotten)")
            await rig.connector.stop()
        }
    }

    /// 清掉一个残留就叫醒一次，难停的那个不拖着别人。
    func testEveryClearedLeftoverWakesWhoeverIsWaiting() async throws {
        let crashed = try await makeRig("""
        trap 'exit 130' INT
        [ "$prompt" = hard ] && trap '' INT TERM
        init "$prompt"
        while [ ! -f "$LOG.go" ]; do sleep 0.05; done
        """)
        for prompt in ["easy", "hard"] {
            _ = try await crashed.connector.start(projectPath: crashed.directory.path, prompt: prompt, images: [])
        }
        // 脚本换壳之后身份才定下来。
        try await Task.sleep(for: .seconds(1.3))
        let rig = try await makeRig("init s", stop: .init(interrupt: .seconds(3), terminate: .seconds(2)), reusing: crashed)
        func signal(_ id: String) async -> StopSignal {
            await StopSignal(rig.store) { [connector = rig.connector] in
                await connector.waitUntilStopped(taskId: "claude:\(id)", timeout: .zero)
            }
        }
        let easy = await signal("easy"), hard = await signal("hard")
        let clock = ContinuousClock.now
        await rig.connector.restoreRecentSessions()
        var woken = await easy.arrived(within: 3)
        XCTAssertTrue(woken)
        XCTAssertLessThan(clock.duration(to: .now), .seconds(2.9), "没等难停的那个")
        XCTAssertEqual(ledger(rig).map(\.taskIds), [["claude:hard"]])
        woken = await hard.arrived(within: 8)
        XCTAssertTrue(woken)
        await assertEventually { self.ledger(rig).isEmpty }
        await crashed.connector.stop()
    }

    /// 时限里没能停下的，之后退了也要从账上去掉、叫醒等着的人。
    func testALeftoverThatOutlivesTheLimitIsStillClearedLater() async throws {
        let crashed = try await makeRig("trap '' INT TERM\ninit s\nwhile :; do sleep 0.05; done")
        _ = try await crashed.connector.start(projectPath: crashed.directory.path, prompt: "one", images: [])
        try await Task.sleep(for: .seconds(1.3))
        // 最后一步一点不等：刚发出 SIGKILL 就当没停下。
        let rig = try await makeRig("init s", stop: .init(interrupt: .zero, terminate: .zero, kill: .zero), reusing: crashed)
        let signal = await StopSignal(rig.store) { [connector = rig.connector] in
            await connector.waitUntilStopped(taskId: "claude:s", timeout: .zero)
        }
        await rig.connector.restoreRecentSessions()
        let woken = await signal.arrived(within: 5)
        XCTAssertTrue(woken)
        XCTAssertTrue(ledger(rig).isEmpty)
        await crashed.connector.stop()
    }

    func testNormalExitsLeaveNothingOnTheBooks() async throws {
        let rig = try await makeRig("init s\nresult")
        _ = try await rig.connector.start(projectPath: rig.directory.path, prompt: "one", images: [])
        _ = await waitUntilStopped(rig)
        await assertEventually(timeout: 3) { self.ledger(rig).isEmpty }
        await rig.connector.stop()
    }

    func testTerminalSessionsAreStillRefused() async throws {
        let rig = try await makeRig("init s")
        try await seed(rig, event: "UserPromptSubmit")
        do {
            _ = try await rig.connector.interrupt(taskId: "claude:s")
            XCTFail("终端里跑着的会话停不了")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("电脑上"), error.localizedDescription)
        }
    }
}
