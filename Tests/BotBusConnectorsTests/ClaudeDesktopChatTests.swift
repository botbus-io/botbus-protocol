import XCTest
@testable import BotBusConnectorKit
@testable import BotBusConnectors
import BotBusProtocol

/// 桌面对话页要连接器多做的几件事：逐字输出、把旧会话放回来、没有手机时不挂住终端的审批。
final class ClaudeDesktopChatTests: XCTestCase {
    private struct Rig {
        let store: TaskStore
        let connector: ClaudeConnector
        let hub: TurnProgressHub
        let directory: URL
        let paths: ClaudePaths
    }

    /// 假 `claude`：把收到的参数与所在目录记进 `calls.log`；`partial` 决定 `--help` 列不列逐字输出的参数。
    private func makeRig(partial: Bool = true, hasPhone: Bool = true) throws -> Rig {
        try skipPOSIXScriptOnWindows()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-chat-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("project"),
                                                withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        if [ "$1" = "--help" ]; then
          echo '  --effort <level>  Effort level (low, medium, high, max)'
          \(partial ? "echo '  --include-partial-messages  Include partial message chunks'" : ":")
          exit 0
        fi
        head -n 1 > /dev/null
        echo "$PWD $*" >> "\(directory.path)/calls.log"
        echo '{"type":"system","subtype":"init","session_id":"sess-1"}'
        echo '{"type":"stream_event","parent_tool_use_id":null,"event":{"type":"message_start","message":{"id":"msg"}}}'
        echo '{"type":"stream_event","parent_tool_use_id":null,"event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"你好"}}}'
        while [ ! -e "\(directory.path)/go" ]; do sleep 0.05; done
        echo '{"type":"assistant","uuid":"line-1","parent_tool_use_id":null,"message":{"id":"msg","content":[{"type":"text","text":"你好。"}]}}'
        echo '{"type":"stream_event","parent_tool_use_id":null,"event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"没说完"}}}'
        echo '{"type":"result","subtype":"success","result":"你好。"}'
        """
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let hub = TurnProgressHub()
        let store = TaskStore(identity: AgentIdentity(agentId: ""), connectors: ConnectorRegistry(descriptors: [
            ConnectorDescriptor(kind: .claude, displayName: "Claude Code", defaultEnabled: true) {
                ConnectorProbe(available: true, status: .ok)
            },
        ]), conversations: ConversationArchive())
        let paths = ClaudePaths(claudeHome: directory.appendingPathComponent("home"))
        let connector = ClaudeConnector(store: store, paths: paths, binary: { binary.path }, progress: hub,
                                        hasRemoteApprover: { hasPhone })
        return Rig(store: store, connector: connector, hub: hub, directory: directory, paths: paths)
    }

    private func calls(_ rig: Rig) -> String {
        (try? String(contentsOf: rig.directory.appendingPathComponent("calls.log"), encoding: .utf8)) ?? ""
    }

    private func finish(_ rig: Rig) throws { try Data().write(to: rig.directory.appendingPathComponent("go")) }

    func testStreamsWhileRunningAndLeavesTheFinishedTextForTheTranscript() async throws {
        let rig = try makeRig()
        let project = rig.directory.appendingPathComponent("project").path
        _ = try await rig.connector.start(projectPath: project, prompt: "hi", images: [])
        await assertEventually { rig.hub.progress(of: "claude:sess-1").items == [.init(id: "msg#0", text: "你好")] }
        XCTAssertTrue(calls(rig).contains("--include-partial-messages"))
        try finish(rig)
        await assertEventually(timeout: 5) { await rig.store.task(id: "claude:sess-1")?.status == .completed }
        XCTAssertEqual(rig.hub.progress(of: "claude:sess-1").items,
                       [.init(id: "msg#0", messageId: "line-1", text: "你好。", finished: true)])
        await rig.connector.stop()
    }

    /// 老版本的 claude 遇到不认识的参数直接退出，不能冒险带上。
    func testOlderClaudeIsNotGivenTheFlag() async throws {
        let rig = try makeRig(partial: false)
        try finish(rig)
        _ = try await rig.connector.start(projectPath: rig.directory.appendingPathComponent("project").path,
                                          prompt: "hi", images: [])
        await assertEventually { !self.calls(rig).isEmpty }
        XCTAssertFalse(calls(rig).contains("--include-partial-messages"))
        await rig.connector.stop()
    }

    /// 一个月没动的会话：不在 store、连接器也不认得，照样回到原来的目录 `--resume`。
    func testOldConversationResumesInItsOwnDirectory() async throws {
        let rig = try makeRig()
        try finish(rig)
        let project = rig.directory.appendingPathComponent("project").path
        let folder = rig.paths.projectsDirectory.appendingPathComponent("-project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcript = folder.appendingPathComponent("sess-1.jsonl")
        let line: [String: Any] = ["type": "user", "uuid": "u1", "sessionId": "sess-1", "cwd": project,
                                   "entrypoint": "cli", "timestamp": "2026-11-20T00:00:00.000Z",
                                   "message": ["role": "user", "content": "一个月前的问题"]]
        try (JSONSerialization.data(withJSONObject: line) + Data([0x0A])).write(to: transcript)
        let old = Date().addingTimeInterval(-30 * 24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: transcript.path)

        rig.store.conversations?.noteStarted("claude:sess-1", by: .phone)
        let dispatcher = CommandDispatcher(store: rig.store, connectors: [rig.connector],
                                           readers: [ClaudeMessageReader(paths: { rig.paths })])
        let summary = await dispatcher.localSummary(taskId: "claude:sess-1")
        XCTAssertEqual(summary?.title, "一个月前的问题")
        XCTAssertEqual(summary?.workingDirectory, project)

        let result = await dispatcher.handleLocal(.followUp(.init(taskId: "claude:sess-1", prompt: "接着说"),
                                                            createdAt: "2026-12-25T00:00:00Z", agentId: ""))
        XCTAssertTrue(result.ok, result.error ?? "")
        XCTAssertEqual(result.taskId, "claude:sess-1")
        // `/var` 是 `/private/var` 的链接，shell 报的是后者：比最后两段。
        XCTAssertTrue(calls(rig).contains("/\(rig.directory.lastPathComponent)/project -p"), calls(rig))
        XCTAssertTrue(calls(rig).contains("--resume sess-1"), calls(rig))
        await rig.connector.stop()
    }

    func testUnknownSessionIsRefusedInsteadOfRunningSomewhereElse() async throws {
        let rig = try makeRig()
        do {
            _ = try await rig.connector.followUp(taskId: "claude:ghost", prompt: "hi", images: [])
            XCTFail("不知道目录就不能起")
        } catch {}
        XCTAssertEqual(calls(rig), "")
    }

    private func permission(_ rig: Rig) async throws -> LocalHookServer.Reply {
        let body = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest", "session_id": "term", "cwd": rig.directory.path,
            "tool_name": "Bash", "tool_use_id": "req-1", "tool_input": ["command": "ls"],
        ])
        return await rig.connector.handleHook(LocalHookServer.Request(
            method: "POST", target: "/hooks/claude", path: "/hooks/claude", headers: [:], body: body))
    }

    /// 没配对手机时没人能替终端回答：立刻放回终端自己的弹窗，不让人干等。
    func testTerminalApprovalIsNotHeldWithoutAPhone() async throws {
        let rig = try makeRig(hasPhone: false)
        if case .hold = try await permission(rig) { XCTFail("没有手机时不该挂起") }
    }

    func testUnpairingReleasesHeldTerminalApprovals() async throws {
        let rig = try makeRig()
        guard case .hold(let hold) = try await permission(rig) else { return XCTFail("有手机时照旧挂起") }
        let waiting = await rig.store.task(id: "claude:term")?.status
        XCTAssertEqual(waiting, .waitingApproval)
        await rig.connector.releaseExternalApprovals()
        XCTAssertFalse(hold.answer(.noContent), "已经放掉了")
        let after = await rig.store.task(id: "claude:term")
        XCTAssertNil(after?.pendingRequest)
        await rig.connector.stop()
    }
}
