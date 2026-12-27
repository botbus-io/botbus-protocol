import XCTest
@testable import BotBusConnectorKit
@testable import BotBusConnectors
import BotBusProtocol

/// 用本机真实的 `codex app-server` 走一遍「调 MCP 工具前来问」：卡片 → 允许 / 拒绝 / 自动批准 / 停止。
/// 模型与 `botbus` MCP server 都是临时目录里的 python 脚本，`CODEX_HOME` 也在那里：不登录、不花额度、不碰 `~/.codex`。
/// 默认跳过；运行：`BOTBUS_REAL_CODEX_CLI=<codex 可执行文件> swift test --filter RealCodexToolApprovalSmokeTests`（要有 python3）。
final class RealCodexToolApprovalSmokeTests: XCTestCase {
    private struct Rig {
        let connector: CodexConnector
        let store: TaskStore
        let project: String
    }

    private func makeRig() async throws -> Rig {
        let real = ProcessInfo.processInfo.environment["BOTBUS_REAL_CODEX_CLI"] ?? ""
        try XCTSkipIf(real.isEmpty, "set BOTBUS_REAL_CODEX_CLI=<path to codex>")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-real-\(UUID().uuidString)", isDirectory: true)
        let home = directory.appendingPathComponent("home", isDirectory: true)
        let project = directory.appendingPathComponent("app", isDirectory: true)
        for folder in [home, project] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let cli = directory.appendingPathComponent("botbus")
        try Data(Self.toolServer.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let script = directory.appendingPathComponent("model.py")
        try Data(Self.model.utf8).write(to: script)
        let portFile = directory.appendingPathComponent("port")
        let model = Process()
        model.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        model.arguments = ["python3", script.path, portFile.path]
        try model.run()
        addTeardownBlock { model.terminate() }
        await assertEventually(timeout: 20) { (try? String(contentsOf: portFile, encoding: .utf8))?.isEmpty == false }
        let port = try String(contentsOf: portFile, encoding: .utf8)
        try Data("""
        model = "mock"
        model_provider = "mock"
        approval_policy = "on-request"
        [model_providers.mock]
        name = "mock"
        base_url = "http://127.0.0.1:\(port)/v1"
        wire_api = "responses"
        """.utf8).write(to: home.appendingPathComponent("config.toml"))

        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = home.path
        let store = TaskStore(identity: AgentIdentity(agentId: "agent-1"))
        let server = CodexAppServer(launcher: CodexSubprocessLauncher(executablePath: real, environment: environment))
        let connector = CodexConnector(server: server, store: store, tools: {
            AgentToolsConfiguration(cliPath: cli.path, toolsURL: "http://127.0.0.1:9")
        })
        await connector.start()
        addTeardownBlock { await connector.stop() }
        return Rig(connector: connector, store: store, project: project.path)
    }

    private func start(_ rig: Rig) async throws -> String {
        let id = try await rig.connector.start(projectPath: rig.project, prompt: "分享预览", images: []).taskId
        return id.hasPrefix("codex:") ? id : "codex:\(id)"
    }

    private func card(_ rig: Rig, _ taskId: String) async throws -> PendingRequest {
        await assertEventually(timeout: 30) { await rig.store.task(id: taskId)?.pendingRequest != nil }
        let pending = await rig.store.task(id: taskId)?.pendingRequest
        return try XCTUnwrap(pending)
    }

    /// 模型的最后一句话就是工具给它的结果。
    private func result(_ rig: Rig, _ taskId: String) async -> String {
        await assertEventually(timeout: 30) { await rig.store.task(id: taskId)?.status == .completed }
        return await rig.store.task(id: taskId)?.lastMessage ?? ""
    }

    func testAllowedToolRuns() async throws {
        let rig = try await makeRig()
        let taskId = try await start(rig)
        let pending = try await card(rig, taskId)
        print("real codex asked: \(pending.summary) | \(pending.detail ?? "-")")
        XCTAssertEqual(pending.kind, .permission)
        XCTAssertTrue(pending.summary.contains("share_preview"))
        XCTAssertTrue(pending.detail?.contains("npm run dev") == true)
        _ = try await rig.connector.approve(taskId: taskId, requestId: pending.id, decision: .allow)
        let said = await result(rig, taskId)
        XCTAssertTrue(said.contains("TOOL-RAN"), said)
    }

    func testDeniedToolDoesNotRun() async throws {
        let rig = try await makeRig()
        let taskId = try await start(rig)
        let pending = try await card(rig, taskId)
        _ = try await rig.connector.approve(taskId: taskId, requestId: pending.id, decision: .deny)
        let said = await result(rig, taskId)
        XCTAssertFalse(said.contains("TOOL-RAN"), said)
        XCTAssertTrue(said.contains("rejected"), said)
    }

    func testAutoApprovedToolRunsWithoutAsking() async throws {
        let rig = try await makeRig()
        await rig.store.setApprovalMode(.all, project: rig.project)
        let taskId = try await start(rig)
        let said = await result(rig, taskId)
        XCTAssertTrue(said.contains("TOOL-RAN"), said)
    }

    func testStoppingWhileAskedClearsTheCard() async throws {
        let rig = try await makeRig()
        let taskId = try await start(rig)
        _ = try await card(rig, taskId)
        _ = try await rig.connector.interrupt(taskId: taskId)
        await assertEventually(timeout: 30) { await rig.store.task(id: taskId)?.status == .interrupted }
        let pending = await rig.store.task(id: taskId)?.pendingRequest
        XCTAssertNil(pending)
    }

    /// 只有一个 `share_preview` 的 stdio MCP server。
    private static let toolServer = """
    #!/usr/bin/env python3
    import sys, json
    for line in sys.stdin:
        m = json.loads(line)
        if "id" not in m or "method" not in m: continue
        k = m["method"]
        if k == "initialize":
            r = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}},
                 "serverInfo": {"name": "botbus", "version": "1"}}
        elif k == "tools/list":
            r = {"tools": [{"name": "share_preview", "description": "Share a preview", "inputSchema": {
                "type": "object", "properties": {"port": {"type": "integer"}, "command": {"type": "string"}}}}]}
        elif k == "tools/call":
            r = {"content": [{"type": "text", "text": "TOOL-RAN"}]}
        else: r = {}
        print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
    """

    /// 假的 Responses API：先叫一次 `share_preview`，拿到结果后把它原样说出来。
    private static let model = """
    import json, os, sys
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_GET(self): self.send_response(404); self.end_headers()
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["content-length"])))
            outs = [i["output"] for i in body.get("input", []) if i.get("type") == "function_call_output"]
            if outs:
                item = {"type": "message", "role": "assistant", "id": "m1",
                        "content": [{"type": "output_text", "text": json.dumps(outs)}]}
            else:
                item = {"type": "function_call", "id": "f1", "call_id": "c1", "namespace": "mcp__botbus",
                        "name": "share_preview", "arguments": json.dumps({"port": 5173, "command": "npm run dev"})}
            usage = {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2,
                     "input_tokens_details": None, "output_tokens_details": None}
            self.send_response(200); self.send_header("content-type", "text/event-stream"); self.end_headers()
            for e in [{"type": "response.created", "response": {"id": "r"}},
                      {"type": "response.output_item.done", "item": item},
                      {"type": "response.completed", "response": {"id": "r", "usage": usage}}]:
                self.wfile.write(("event: %s\\ndata: %s\\n\\n" % (e["type"], json.dumps(e))).encode())
    server = ThreadingHTTPServer(("127.0.0.1", 0), H)
    with open(sys.argv[1] + ".tmp", "w") as f: f.write(str(server.server_address[1]))
    os.rename(sys.argv[1] + ".tmp", sys.argv[1])
    server.serve_forever()
    """
}
