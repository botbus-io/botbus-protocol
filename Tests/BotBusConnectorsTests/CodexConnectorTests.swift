import Foundation
import XCTest
@testable import BotBusConnectorKit
@testable import BotBusConnectors
import BotBusProtocol

// MARK: - 假 app-server 的自动应答器

/// 盯着假进程的 stdin，对约定的方法自动回一条应答。
///
/// 没有它，每个测试都要手动把请求 id 抠出来再 `deliver`，而本 Task 关心的是命令语义，
/// 不是对号本身（那是 Task 6 的测试）。**依然不起任何真实进程、不发一次网络请求。**
final class CodexAutoResponder: @unchecked Sendable {
    typealias Handler = @Sendable (_ params: [String: Any]) -> [String: Any]

    private let process: FakeCodexProcess
    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    private var answered: Set<String> = []
    private var pump: Task<Void, Never>?

    init(_ process: FakeCodexProcess) { self.process = process }

    func on(_ method: String, _ handler: @escaping Handler) {
        lock.withLock { handlers[method] = handler }
    }

    /// 从此不回这个请求。
    func off(_ method: String) {
        lock.withLock { _ = handlers.removeValue(forKey: method) }
    }

    /// 四条命令用得到的全部请求。thread id 与 turn id 递增，测试可预测。
    func installDefaults(threadId: String = "thread-1") {
        let turns = Locked(0)
        on("thread/start") { _ in ["thread": ["id": threadId], "cwd": "/tmp/project"] }
        on("thread/resume") { params in
            ["thread": ["id": params["threadId"] as? String ?? threadId, "preview": "桌面上开的那个线程"],
             "cwd": "/tmp/desktop"]
        }
        on("thread/read") { params in
            ["thread": ["id": params["threadId"] as? String ?? threadId,
                        "cwd": "/tmp/desktop", "preview": "桌面上开的那个线程"]]
        }
        on("turn/start") { _ in
            let index = turns.withLock { current -> Int in
                current += 1
                return current
            }
            return ["turn": ["id": "turn-\(index)", "status": "inProgress"]]
        }
        on("turn/interrupt") { _ in [:] }
    }

    func start() {
        pump = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    func stop() {
        pump?.cancel()
        pump = nil
    }

    private func tick() {
        for object in process.objects {
            // 只认"请求"：我们自己写回去的应答有 id 没有 method。
            guard let method = object["method"] as? String, let id = object["id"] else { continue }
            let key = "\(method)\u{1}\(id)"
            let handler: Handler? = lock.withLock {
                guard let handler = handlers[method], !answered.contains(key) else { return nil }
                answered.insert(key)
                return handler
            }
            guard let handler else { continue }
            process.deliver(object: ["id": id, "result": handler(object["params"] as? [String: Any] ?? [:])])
        }
    }
}

// MARK: - 测试

final class CodexConnectorTests: XCTestCase {
    private static let agentId = "agent-mac-000000001"

    private struct Rig {
        let launcher: FakeCodexLauncher
        let sleeper: FakeSleeper
        let server: CodexAppServer
        let store: TaskStore
        let connector: CodexConnector
        let process: FakeCodexProcess
        let responder: CodexAutoResponder
        /// 子进程状态的流水账，按发生顺序。菜单栏看到的就是这些。
        let statuses: Locked<[CodexConnector.Status]>
    }

    private func makeRig(installDefaults: Bool = true, tools: AgentToolsConfiguration? = nil,
                         registry: TaskContextRegistry = TaskContextRegistry(),
                         streamInterval: TimeInterval = 0.05,
                         progress: TurnProgressHub? = nil,
                         requestTimeout: TimeInterval? = nil,
                         now: @escaping @Sendable () -> Date = { Date() }) async -> Rig {
        let launcher = FakeCodexLauncher()
        let sleeper = FakeSleeper()
        let real: CodexSleeper = { try? await Task.sleep(for: .seconds($0)) }
        let server = CodexAppServer(launcher: launcher,
                                    configuration: CodexAppServer.Configuration(clientName: "BotBusTest",
                                                                                clientVersion: "0.0.0",
                                                                                requestTimeout: requestTimeout
                                                                                    ?? CodexAppServer.defaultRequestTimeout),
                                    // 给了时限的用例要它真的走完；别的用假的，永远不到点。
                                    sleeper: requestTimeout == nil ? sleeper.sleep : real)
        let store = TaskStore(identity: AgentIdentity(agentId: Self.agentId, name: "本机", appVersion: "1.0"), now: now)
        let statuses = Locked<[CodexConnector.Status]>([])
        let connector = CodexConnector(server: server, store: store, now: now,
                                       statusObserver: { status in statuses.withLock { $0.append(status) } },
                                       tools: { tools }, registry: registry,
                                       streamInterval: streamInterval,
                                       progress: progress)
        await connector.start()

        var found: FakeCodexProcess?
        await assertEventually {
            guard let latest = launcher.latest else { return false }
            found = latest
            return latest.requests(method: "initialized").count == 1
        }
        let process = found ?? FakeCodexProcess()
        let responder = CodexAutoResponder(process)
        if installDefaults { responder.installDefaults() }
        responder.start()
        return Rig(launcher: launcher, sleeper: sleeper, server: server, store: store,
                   connector: connector, process: process, responder: responder, statuses: statuses)
    }

    private func teardown(_ rig: Rig) async {
        rig.responder.stop()
        await rig.connector.stop()
    }

    /// 写出去的请求里某个方法的 params。
    private func params(_ rig: Rig, method: String, at index: Int = 0) -> [String: Any]? {
        let requests = rig.process.requests(method: method)
        guard requests.indices.contains(index) else { return nil }
        return requests[index]["params"] as? [String: Any]
    }

    /// 我们回给服务端请求的那些帧（有 id、没有 method）。
    private func replies(_ rig: Rig) -> [[String: Any]] {
        rig.process.objects.filter { $0["method"] == nil && $0["id"] != nil }
    }

    private func reply(_ rig: Rig, id: Any) -> [String: Any]? {
        replies(rig).last { "\($0["id"]!)" == "\(id)" }
    }

    private func task(_ rig: Rig, _ id: String = "codex:thread-1") async -> TaskRecord? {
        await rig.store.task(id: id)
    }

    /// `XCTUnwrap` 的参数是 autoclosure，塞不进 await：先把记录取回来再解包。
    private func requireTask(_ rig: Rig, _ id: String = "codex:thread-1",
                             file: StaticString = #filePath, line: UInt = #line) async throws -> TaskRecord {
        let record = await task(rig, id)
        return try XCTUnwrap(record, "本机没有任务 \(id)", file: file, line: line)
    }

    // MARK: 命令映射（spec 6.1）

    func testStartTaskCreatesThreadThenStartsTurn() async throws {
        let rig = await makeRig()
        let outcome = try await rig.connector.start(projectPath: "/tmp/project", prompt: "帮我把测试补齐")

        XCTAssertEqual(outcome.taskId, "codex:thread-1")
        XCTAssertTrue(outcome.retainsLiveOwnership, "命令返回不等于轮次结束，所有权不能跟着还回去")

        // 顺序：握手 → thread/start → turn/start。握手完顺手问一次 `model/list`（协议 3.2），与命令无关。
        let methods = rig.process.objects.compactMap { $0["method"] as? String }.filter { $0 != "model/list" }
        XCTAssertEqual(methods, ["initialize", "initialized", "thread/start", "turn/start"])
        XCTAssertEqual(params(rig, method: "thread/start")?["cwd"] as? String, "/tmp/project")

        let turn = try XCTUnwrap(params(rig, method: "turn/start"))
        XCTAssertEqual(turn["threadId"] as? String, "thread-1")
        let input = try XCTUnwrap(turn["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 1)
        XCTAssertEqual(input[0]["type"] as? String, "text")
        XCTAssertEqual(input[0]["text"] as? String, "帮我把测试补齐")

        let record = try await requireTask(rig)
        XCTAssertEqual(record.status, .running)
        XCTAssertEqual(record.title, "帮我把测试补齐")
        XCTAssertEqual(record.projectPath, "/tmp/project")
        XCTAssertEqual(record.projectName, "project")
        XCTAssertEqual(record.origin, .watch)
        XCTAssertEqual(record.agentId, Self.agentId)
        XCTAssertTrue(record.controllable)
        await teardown(rig)
    }

    func testFollowUpResumesThreadWhenNotLoaded() async throws {
        let rig = await makeRig()
        // 只读观察先看到一个桌面线程。
        await rig.store.upsert(TaskRecord(id: "codex:desk-1", agentId: Self.agentId, source: .codex,
                                          title: "桌面上开的那个", projectPath: "/tmp/desktop",
                                          projectName: "desktop", status: .completed, origin: .desktop,
                                          controllable: true,
                                          startedAt: ProtocolJSON.timestamp(), updatedAt: ProtocolJSON.timestamp()))

        let first = try await rig.connector.followUp(taskId: "codex:desk-1", prompt: "接着改")
        XCTAssertEqual(first.taskId, "codex:desk-1")
        XCTAssertEqual(rig.process.requests(method: "thread/resume").count, 1, "线程不在本进程里，必须先 resume")
        XCTAssertEqual(params(rig, method: "thread/resume")?["threadId"] as? String, "desk-1")
        XCTAssertEqual(rig.process.requests(method: "turn/start").count, 1)
        // resume 必须排在 turn/start 前面。
        let methods = rig.process.objects.compactMap { $0["method"] as? String }
        XCTAssertEqual(Array(methods.suffix(2)), ["thread/resume", "turn/start"])

        let record = try await requireTask(rig, "codex:desk-1")
        XCTAssertEqual(record.status, .running)
        XCTAssertEqual(record.origin, .desktop, "接管来的线程仍然算桌面发起")
        XCTAssertEqual(record.projectPath, "/tmp/desktop")

        // 第二次续聊：线程已经在本进程里了，不该再 resume 一次。
        _ = try await rig.connector.followUp(taskId: "codex:desk-1", prompt: "再改一点")
        XCTAssertEqual(rig.process.requests(method: "thread/resume").count, 1, "已加载的线程不再 resume")
        XCTAssertEqual(rig.process.requests(method: "turn/start").count, 2)
        await teardown(rig)
    }

    // MARK: 模型与思考强度（协议 3.2）

    private static let modelList: [String: Any] = ["data": [
        ["id": "gpt-6-sol", "displayName": "GPT-6-Sol", "hidden": false, "isDefault": true,
         "supportedReasoningEfforts": [["reasoningEffort": "low", "description": ""],
                                       ["reasoningEffort": "high", "description": ""]],
         "defaultReasoningEffort": "low"],
        ["id": "gpt-5.5", "displayName": "GPT-5.5", "hidden": false, "isDefault": false,
         "supportedReasoningEfforts": [["reasoningEffort": "xhigh", "description": ""]],
         "defaultReasoningEffort": "xhigh"],
        ["id": "internal-preview", "displayName": "Hidden", "hidden": true, "isDefault": false,
         "supportedReasoningEfforts": [], "defaultReasoningEffort": "low"],
    ], "nextCursor": NSNull()]

    func testModelListIsReportedWithoutHiddenModels() async throws {
        let rig = await makeRig()
        rig.responder.on("model/list") { _ in Self.modelList }
        await assertEventually { rig.store.connectors.models(for: .codex)?.count == 2 }
        let models = try XCTUnwrap(rig.store.connectors.models(for: .codex))
        XCTAssertEqual(models.map(\.id), ["gpt-6-sol", "gpt-5.5"], "hidden 的模型不给手机选")
        XCTAssertEqual(models[0].efforts, ["low", "high"])
        XCTAssertEqual(models[0].defaultEffort, "low")
        await teardown(rig)
    }

    func testSkillsAreListedForTheDirectory() async throws {
        let rig = await makeRig()
        let asked = Locked<[String]>([])
        rig.responder.on("skills/list") { params in
            asked.withLock { $0 = params["cwds"] as? [String] ?? [] }
            return ["data": [["cwd": "/w/app", "errors": [], "skills": [
                ["name": "review", "description": "长说明", "enabled": true, "path": "/s/review", "scope": "user",
                 "interface": ["shortDescription": "看改动"]],
                ["name": "off", "description": "", "enabled": false, "path": "/s/off", "scope": "user"],
                ["name": "docs", "description": "写文档", "enabled": true, "path": "/s/docs", "scope": "repo"],
            ]]]]
        }
        let commands = await rig.connector.commands(workingDirectory: "/w/app")
        XCTAssertEqual(asked.current, ["/w/app"])
        XCTAssertEqual(commands, [AgentCommand(name: "review", summary: "看改动", insertion: "$review"),
                                  AgentCommand(name: "docs", summary: "写文档", insertion: "$docs")])
        await teardown(rig)
    }

    func testFollowUpSwitchesModelThroughTurnStartAndReportsIt() async throws {
        let rig = await makeRig()
        rig.responder.on("model/list") { _ in Self.modelList }
        rig.responder.on("thread/resume") { params in
            ["thread": ["id": params["threadId"] as? String ?? ""], "cwd": "/tmp/desktop",
             "model": "gpt-6-sol", "reasoningEffort": "high"]
        }
        await assertEventually { rig.store.connectors.models(for: .codex) != nil }

        _ = try await rig.connector.followUp(taskId: "codex:desk-1", prompt: "接着改")
        var record = try await requireTask(rig, "codex:desk-1")
        XCTAssertEqual(record.model, "gpt-6-sol", "resume 应答里的模型要报给手机")
        XCTAssertEqual(record.effort, "high")
        XCTAssertNil(params(rig, method: "turn/start")?["model"], "没换就不带")

        _ = try await rig.connector.followUp(taskId: "codex:desk-1", prompt: "换个模型再跑",
                                             images: [], selection: ModelSelection(model: "gpt-5.5", effort: "xhigh"))
        let turn = try XCTUnwrap(params(rig, method: "turn/start", at: 1))
        XCTAssertEqual(turn["model"] as? String, "gpt-5.5")
        XCTAssertEqual(turn["effort"] as? String, "xhigh")
        record = try await requireTask(rig, "codex:desk-1")
        XCTAssertEqual(record.model, "gpt-5.5")
        XCTAssertEqual(record.effort, "xhigh")

        do {
            _ = try await rig.connector.followUp(taskId: "codex:desk-1", prompt: "再换",
                                                 images: [], selection: ModelSelection(effort: "low"))
            XCTFail("GPT-5.5 没有 low 这档，应该当场拒绝")
        } catch {
            XCTAssertTrue("\(error)".contains("low"), "\(error)")
        }
        XCTAssertEqual(rig.process.requests(method: "turn/start").count, 2, "拒绝的续聊不发 turn/start")
        await teardown(rig)
    }

    func testStartTaskSendsTheChosenModelWithTheFirstTurn() async throws {
        let rig = await makeRig()
        rig.responder.on("model/list") { _ in Self.modelList }
        await assertEventually { rig.store.connectors.models(for: .codex) != nil }

        do {
            _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "开始", images: [],
                                              selection: ModelSelection(model: "gpt-9"))
            XCTFail("列表里没有的模型应该当场拒绝")
        } catch {
            XCTAssertTrue("\(error)".contains("gpt-9"), "\(error)")
        }
        XCTAssertTrue(rig.process.requests(method: "thread/start").isEmpty, "选错了不先建空线程")

        let outcome = try await rig.connector.start(projectPath: "/tmp/project", prompt: "开始", images: [],
                                                    selection: ModelSelection(model: "gpt-5.5", effort: "xhigh"))
        let turn = try XCTUnwrap(params(rig, method: "turn/start"))
        XCTAssertEqual(turn["model"] as? String, "gpt-5.5")
        XCTAssertEqual(turn["effort"] as? String, "xhigh")
        let record = try await requireTask(rig, outcome.taskId)
        XCTAssertEqual(record.model, "gpt-5.5")
        XCTAssertEqual(record.effort, "xhigh")
        await teardown(rig)
    }

    private func finishTurn(_ rig: Rig, _ status: String = "interrupted") {
        rig.process.deliver(object: ["method": "turn/completed",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1", "status": status]]])
    }

    func testInterruptIsOnlyDoneWhenTheTurnEnds() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑个长任务")
        // `turn/started` 还没到，`turn/start` 的应答里已经有 id：这时也停得了。
        let outcome = try await rig.connector.interrupt(taskId: "codex:thread-1")
        XCTAssertEqual(outcome.taskId, "codex:thread-1")
        XCTAssertTrue(outcome.retainsLiveOwnership, "中断只是发出去了，轮次要等 turn/completed 才算结束")
        let interrupt = try XCTUnwrap(params(rig, method: "turn/interrupt"))
        XCTAssertEqual(interrupt["threadId"] as? String, "thread-1")
        XCTAssertEqual(interrupt["turnId"] as? String, "turn-1")
        var stopped = await rig.connector.waitUntilStopped(taskId: "codex:thread-1", timeout: .zero)
        XCTAssertFalse(stopped)

        finishTurn(rig)
        stopped = await rig.connector.waitUntilStopped(taskId: "codex:thread-1", timeout: .seconds(5))
        XCTAssertTrue(stopped)
        await assertEventually { await self.task(rig)?.status == .interrupted }
        _ = try await rig.connector.interrupt(taskId: "codex:thread-1")
        XCTAssertEqual(rig.process.requests(method: "turn/interrupt").count, 1, "已经停了，重试不再发")
        await teardown(rig)
    }

    /// 应答里没有轮次 id 的版本：先记下要停，`turn/started` 一到就中断；这期间的审批不放行。
    func testInterruptBeforeTheTurnIdIsKnown() async throws {
        let rig = await makeRig()
        rig.responder.on("turn/start") { _ in [:] }
        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑个长任务")
        _ = try await rig.connector.interrupt(taskId: "codex:thread-1")
        XCTAssertTrue(rig.process.requests(method: "turn/interrupt").isEmpty)
        deliverCommand(rig, id: 81)
        await assertEventually { self.reply(rig, id: 81) != nil }
        XCTAssertEqual((reply(rig, id: 81)?["result"] as? [String: Any])?["decision"] as? String, "decline")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        await assertEventually { rig.process.requests(method: "turn/interrupt").count == 1 }
        await teardown(rig)
    }

    /// `.all` 的一轮从不询问：收紧之后（nil = 回到项目的每次询问）没有东西来问，只能停下它。
    func testTighteningStopsATurnThatWouldNeverAsk() async throws {
        for (mode, stops) in [(ApprovalMode.ask, true), (.edits, true), (.all, false), (nil, true)] as [(ApprovalMode?, Bool)] {
            let rig = await makeRig()
            let dispatcher = CommandDispatcher(store: rig.store, connectors: [rig.connector], readers: [])
            let startCommand = Command(createdAt: ProtocolJSON.timestamp(Date()), agentId: Self.agentId, kind: .startTask,
                                       startTask: .init(source: .codex, projectPath: "/tmp", prompt: "做"))
            let result = await dispatcher.handleLocal(startCommand, profile: SessionProfile(approvalMode: .all))
            XCTAssertTrue(result.ok, "\(result)")
            await rig.store.setSessionApproval(mode, taskId: "codex:thread-1")
            if stops {
                await assertEventually { rig.process.requests(method: "turn/interrupt").count == 1 }
                XCTAssertEqual(params(rig, method: "turn/interrupt")?["turnId"] as? String, "turn-1")
                // 停下之前它再来问什么都不放。
                deliverCommand(rig, id: 91)
                await assertEventually { self.reply(rig, id: 91) != nil }
                XCTAssertEqual((reply(rig, id: 91)?["result"] as? [String: Any])?["decision"] as? String, "decline")
                finishTurn(rig)
                _ = await rig.connector.waitUntilStopped(taskId: "codex:thread-1", timeout: .seconds(5))
                // 下一轮带着审批参数起，再改也不用停。
                _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "继续")
                XCTAssertEqual(params(rig, method: "turn/start", at: 1)?["approvalPolicy"] as? String, "untrusted")
                await rig.store.setSessionApproval(mode == .ask ? .edits : .ask, taskId: "codex:thread-1")
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(rig.process.requests(method: "turn/interrupt").count, stops ? 1 : 0)
            await teardown(rig)
        }
    }

    /// 起这一轮的请求还没应答时收紧：id 一到就停。
    func testTighteningBeforeTheTurnIdIsKnown() async throws {
        let rig = await makeRig()
        rig.responder.off("turn/start")
        await rig.store.setSessionApproval(.all, taskId: "codex:old")
        let turn = Task { try await rig.connector.followUp(taskId: "codex:old", prompt: "继续") }
        await assertEventually { !rig.process.requests(method: "turn/start").isEmpty }
        await rig.store.setSessionApproval(.ask, taskId: "codex:old")
        await rig.connector.approvalModeChanged()
        XCTAssertTrue(rig.process.requests(method: "turn/interrupt").isEmpty)
        rig.process.deliver(object: ["method": "turn/started", "params": ["threadId": "old", "turn": ["id": "turn-7"]]])
        await assertEventually { rig.process.requests(method: "turn/interrupt").count == 1 }
        rig.responder.on("turn/start") { _ in ["turn": ["id": "turn-7"]] }
        _ = try await turn.value
        await teardown(rig)
    }

    /// 轮次没了、任务状态却没变：等「停稳」的人要被叫醒，不能靠状态变化碰巧带上。
    func testEveryWayATurnEndsWakesWhoeverIsWaiting() async throws {
        for ending in ["exit", "completed", "rejected"] {
            let rig = await makeRig()
            _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "做")
            if ending == "rejected" {
                finishTurn(rig)
                _ = await rig.connector.waitUntilStopped(taskId: "codex:thread-1", timeout: .seconds(5))
                await assertEventually { await self.task(rig)?.status == .interrupted }
                try await Task.sleep(for: .milliseconds(50))
                rig.responder.off("turn/start")
            }
            let signal = await StopSignal(rig.store) { [connector = rig.connector] in
                await connector.waitUntilStopped(taskId: "codex:thread-1", timeout: .zero)
            }
            switch ending {
            case "exit": rig.process.closeStdout()
            // 认不得的结局不改状态。
            case "completed": finishTurn(rig, "somethingNew")
            default:
                let turn = Task { try? await rig.connector.followUp(taskId: "codex:thread-1", prompt: "继续") }
                await assertEventually { rig.process.requests(method: "turn/start").count == 2 }
                let id = try XCTUnwrap(rig.process.requests(method: "turn/start").last?["id"])
                await signal.forget()
                rig.process.deliver(object: ["id": id, "error": ["code": -32600, "message": "不行"]])
                _ = await turn.value
            }
            let woken = await signal.arrived()
            XCTAssertTrue(woken, ending)
            await teardown(rig)
        }
    }

    /// `turn/start` 没应答：不能当没开始过。停不稳就说清楚，之后真跑起来也立刻中断。
    func testUnansweredTurnStartIsStoppedBeforeFailing() async throws {
        let rig = await makeRig(requestTimeout: 0.3)
        await rig.connector.setStopLimit(0.3)
        rig.responder.off("turn/start")
        rig.responder.off("thread/read")
        do {
            _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "发布")
            XCTFail("应该失败")
        } catch {
            let failure = try XCTUnwrap(error as? ConnectorError, "\(error)")
            XCTAssertTrue(failure.mayStillBeRunning)
            XCTAssertEqual(failure.runningTaskId, "codex:thread-1")
        }
        var stopped = await rig.connector.waitUntilStopped(taskId: "codex:thread-1", timeout: .zero)
        XCTAssertFalse(stopped, "没确认就不能说停了")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        await assertEventually { rig.process.requests(method: "turn/interrupt").count == 1 }
        finishTurn(rig)
        stopped = await rig.connector.waitUntilStopped(taskId: "codex:thread-1", timeout: .seconds(5))
        XCTAssertTrue(stopped)

        // 问得到、线程闲着：就是没跑起来，照普通的超时报。
        rig.responder.on("thread/read") { _ in ["thread": ["id": "thread-1", "status": ["type": "idle"]]] }
        do {
            _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "再来")
            XCTFail("应该失败")
        } catch {
            XCTAssertNil(error as? ConnectorError)
        }
        stopped = await rig.connector.waitUntilStopped(taskId: "codex:thread-1", timeout: .zero)
        XCTAssertTrue(stopped)
        await teardown(rig)
    }

    // MARK: 合并并结束（协议 3.4）

    func testDeleteUsesUpstreamDeleteWithoutArchivingOrWritingDatabase() async throws {
        let rig = await makeRig()
        rig.responder.on("thread/delete") { _ in [:] }
        try await rig.connector.deleteTask(taskId: "codex:stored-thread")
        let request = try XCTUnwrap(params(rig, method: "thread/delete"))
        XCTAssertEqual(request["threadId"] as? String, "stored-thread")
        XCTAssertTrue(rig.process.requests(method: "thread/archive").isEmpty)
        await teardown(rig)
    }

    func testDiscardArchivesTheThread() async throws {
        let rig = await makeRig()
        rig.responder.on("thread/archive") { _ in [:] }
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "改完就合并")
        await rig.connector.discard(taskId: "codex:thread-1")
        let archive = try XCTUnwrap(params(rig, method: "thread/archive"))
        XCTAssertEqual(archive["threadId"] as? String, "thread-1")
        await teardown(rig)
    }

    func testDiscardIgnoresForeignTaskIds() async throws {
        let rig = await makeRig()
        await rig.connector.discard(taskId: "claude:session-1")
        XCTAssertNil(params(rig, method: "thread/archive"))
        await teardown(rig)
    }

    // MARK: 审批

    func testApproveRepliesToPendingServerRequest() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "删点东西")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])

        let events = await rig.store.events()
        let notified = Locked<[Notify]>([])
        let collector = Task {
            for await event in events where event.kind == .notify {
                if let notify = event.notify { notified.withLock { $0.append(notify) } }
            }
        }

        rig.process.deliver(object: ["id": 5, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1",
                                                "kind": "command", "command": "rm -rf build",
                                                "cwd": "/tmp/project", "startedAtMs": 1]])

        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        let waiting = try await requireTask(rig)
        let pending = try XCTUnwrap(waiting.pendingRequest)
        XCTAssertEqual(pending.id, "#5", "PendingRequest.id 就是 CodexServerRequest.key")
        XCTAssertEqual(pending.kind, .command)
        XCTAssertTrue(pending.summary.contains("rm -rf build"))

        await assertEventually { notified.current.contains { $0.category == .taskApproval } }
        let notify = try XCTUnwrap(notified.current.first { $0.category == .taskApproval })
        XCTAssertEqual(notify.requestId, "#5")
        XCTAssertEqual(notify.taskId, "codex:thread-1")

        let outcome = try await rig.connector.approve(taskId: "codex:thread-1", requestId: "#5", decision: .allow)
        XCTAssertTrue(outcome.retainsLiveOwnership)
        let sent = try XCTUnwrap(reply(rig, id: 5))
        XCTAssertEqual((sent["result"] as? [String: Any])?["decision"] as? String, "accept")
        XCTAssertNil(sent["error"])

        await assertEventually { await self.task(rig)?.pendingRequest == nil }
        let resumed = try await requireTask(rig)
        XCTAssertEqual(resumed.status, .running, "批准之后轮次接着跑")
        let stillPending = await rig.server.pendingServerRequests()
        XCTAssertTrue(stillPending.isEmpty)
        collector.cancel()
        await teardown(rig)
    }

    func testDenyMapsToDeclineDecision() async throws {
        // 决策值的全集与映射，不需要起进程。
        XCTAssertEqual(Set(CodexApprovalDecision.allCases.map(\.rawValue)),
                       ["accept", "acceptForSession", "decline", "cancel"])
        XCTAssertEqual(CodexApprovalDecision(.allow), .accept)
        XCTAssertEqual(CodexApprovalDecision(.deny), .decline)

        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "删点东西")
        rig.process.deliver(object: ["id": 7, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1",
                                                "command": "rm -rf /", "cwd": "/tmp/project", "startedAtMs": 1]])
        await assertEventually { await self.task(rig)?.status == .waitingApproval }

        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: "#7", decision: .deny)
        let sent = try XCTUnwrap(reply(rig, id: 7))
        XCTAssertEqual((sent["result"] as? [String: Any])?["decision"] as? String, "decline")
        await teardown(rig)
    }

    func testFileChangeApprovalCarriesDiffCachedFromItemStarted() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "改个文件")

        // diff 只在 item/started 里出现过一次。
        rig.process.deliver(object: ["method": "item/started",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1",
                                                "item": ["id": "i9", "type": "fileChange", "status": "inProgress",
                                                         "changes": [["path": "/tmp/project/a.swift",
                                                                      "kind": "update",
                                                                      "diff": "@@ -1 +1 @@\n-a\n+b\n"]]]]])
        // 审批请求本身不带 diff。
        rig.process.deliver(object: ["id": 11, "method": "item/fileChange/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1",
                                                "itemId": "i9", "startedAtMs": 2]])

        await assertEventually { await self.task(rig)?.pendingRequest?.kind == .fileChange }
        let changing = try await requireTask(rig)
        let pending = try XCTUnwrap(changing.pendingRequest)
        XCTAssertEqual(pending.id, "#11")
        XCTAssertTrue(pending.summary.contains("a.swift"), "摘要里要看得出改了哪个文件：\(pending.summary)")
        let detail = try XCTUnwrap(pending.detail)
        XCTAssertTrue(detail.contains("+b"), "补丁要从 item/started 的缓存里补进来：\(detail)")

        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: "#11", decision: .allow)
        let sent = try XCTUnwrap(reply(rig, id: 11))
        XCTAssertEqual((sent["result"] as? [String: Any])?["decision"] as? String, "accept")
        await teardown(rig)
    }

    func testApprovalPendingRequestSurvivesUntilAnsweredOrTurnInterrupted() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        rig.process.deliver(object: ["id": 21, "method": "item/permissions/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1",
                                                "environmentId": NSNull(), "startedAtMs": 1,
                                                "cwd": "/tmp/project", "reason": "需要写盘",
                                                "permissions": ["network": ["enabled": true],
                                                                "fileSystem": NSNull()]]])
        await assertEventually { await self.task(rig)?.pendingRequest?.kind == .permission }
        let before = rig.process.written.current.count

        // Agent 不设超时：挂着就是挂着，谁都不许替用户回答。
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(rig.process.written.current.count, before, "审批请求不能被自动回复")
        let stillWaiting = try await requireTask(rig)
        XCTAssertEqual(stillWaiting.status, .waitingApproval)

        // 轮次被中断：Task 6 静默丢弃这一轮的请求，连接器要把待审批从任务上摘掉。
        rig.process.deliver(object: ["method": "turn/completed",
                                     "params": ["threadId": "thread-1",
                                                "turn": ["id": "turn-1", "status": "interrupted"]]])
        await assertEventually { await self.task(rig)?.pendingRequest == nil }
        let cleared = try await requireTask(rig)
        XCTAssertEqual(cleared.status, .interrupted)
        XCTAssertEqual(rig.process.written.current.count, before, "丢弃不是回答：一个字节都不写回去")
        await teardown(rig)
    }

    /// 协议 3.7：上一轮额度用完的原因只属于那一次 failed；新一轮开始后再因 systemError 失败，不能还挂着旧原因。
    func testNewTurnDropsThePreviousFailureDiagnosis() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        rig.process.deliver(object: ["method": "turn/completed",
                                     "params": ["threadId": "thread-1",
                                                "turn": ["id": "turn-1", "status": "failed",
                                                         "error": ["message": "You've hit your usage limit.",
                                                                   "codexErrorInfo": "usageLimitExceeded"]]]])
        await assertEventually { await self.task(rig)?.status == .failed }
        let limited = try await requireTask(rig)
        XCTAssertEqual(limited.diagnosis, .usageLimit())

        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-2"]]])
        await assertEventually { await self.task(rig)?.status == .running }
        rig.process.deliver(object: ["method": "thread/status/changed",
                                     "params": ["threadId": "thread-1", "status": ["type": "systemError"]]])
        await assertEventually { await self.task(rig)?.status == .failed }
        let failedAgain = try await requireTask(rig)
        XCTAssertNil(failedAgain.diagnosis)
        await teardown(rig)
    }

    func testStaleApproveIsRejectedWithReasonInsteadOfHanging() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        rig.process.deliver(object: ["id": 31, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1",
                                                "command": "ls", "cwd": "/tmp/project", "startedAtMs": 1]])
        await assertEventually { await self.task(rig)?.pendingRequest != nil }

        // 轮次结束 → Task 6 丢掉这条请求。手机上那颗按钮已经没有对端了。
        rig.process.deliver(object: ["method": "turn/completed",
                                     "params": ["threadId": "thread-1",
                                                "turn": ["id": "turn-1", "status": "completed"]]])
        await assertEventually { await rig.server.pendingServerRequests().isEmpty }

        // 走完整条命令链路：客户端拿到的是 ok:false 加一句人话，不是挂住也不是崩。
        let dispatcher = CommandDispatcher(store: rig.store, connectors: [rig.connector])
        let result = await dispatcher.handle(Command(createdAt: ProtocolJSON.timestamp(), agentId: Self.agentId,
                                                     kind: .approve,
                                                     approve: Command.Approve(taskId: "codex:thread-1",
                                                                              requestId: "#31",
                                                                              decision: .allow)))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.taskId, "codex:thread-1")
        let error = try XCTUnwrap(result.error)
        XCTAssertTrue(error.contains("#31"), "错误里要带上请求 id：\(error)")
        XCTAssertTrue(error.contains("失效"), "要说清楚是为什么失效：\(error)")
        XCTAssertNil(reply(rig, id: 31), "失效的请求不该被回写")
        await teardown(rig)
    }

    // MARK: 非审批的服务端请求：必须回，否则线程挂死

    func testNonApprovalServerRequestsAreAnsweredSoTheThreadDoesNotHang() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")

        rig.process.deliver(object: ["id": 41, "method": "item/tool/call",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1",
                                                "name": "browser", "arguments": [:]]])
        rig.process.deliver(object: ["id": 42, "method": "account/chatgptAuthTokens/refresh",
                                     "params": [:]])
        rig.process.deliver(object: ["id": 43, "method": "attestation/generate", "params": [:]])
        rig.process.deliver(object: ["id": 44, "method": "mcpServer/elicitation/request",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1",
                                                "serverName": "some-mcp", "mode": "form",
                                                "message": "要不要授权？", "requestedSchema": [:]]])
        rig.process.deliver(object: ["id": 45, "method": "future/unheardOf",
                                     "params": ["threadId": "thread-1"]])

        await assertEventually { await rig.server.pendingServerRequests().isEmpty && self.replies(rig).count >= 5 }

        // 造不出凭据、造不出工具输出的，明确回 JSON-RPC 错误。
        for id in [41, 42, 43, 45] {
            let sent = try XCTUnwrap(reply(rig, id: id), "id=\(id) 没有被回答，codex 会一直等")
            let error = try XCTUnwrap(sent["error"] as? [String: Any], "id=\(id) 应该回错误")
            XCTAssertEqual(error["code"] as? Int, CodexConnector.unsupportedRequestCode)
            XCTAssertNil(sent["result"])
        }
        // 协议里有"拒绝"这个值的，用协议自己的拒绝，别让对端把它当成传输故障。
        let elicitation = try XCTUnwrap(reply(rig, id: 44))
        XCTAssertEqual((elicitation["result"] as? [String: Any])?["action"] as? String, "decline")
        XCTAssertNil(elicitation["error"])

        // 一条都不该冒充审批挂到任务上。
        let untouched = try await requireTask(rig)
        XCTAssertNil(untouched.pendingRequest)
        XCTAssertEqual(untouched.status, .running)
        await teardown(rig)
    }

    func testUserInputRequestBecomesWaitingInputAndFollowUpAnswersIt() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "问我点什么")
        let turnStartsBefore = rig.process.requests(method: "turn/start").count

        let events = await rig.store.events()
        let notified = Locked<[Notify]>([])
        let collector = Task {
            for await event in events where event.kind == .notify {
                if let notify = event.notify { notified.withLock { $0.append(notify) } }
            }
        }

        rig.process.deliver(object: ["id": 51, "method": "item/tool/requestUserInput",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1",
                                                "isBlocking": true, "autoResolutionMs": NSNull(),
                                                "questions": [["id": "q1", "header": "部署到哪",
                                                               "question": "生产还是预发？",
                                                               "isOther": false, "isSecret": false,
                                                               "options": NSNull()]]]])

        await assertEventually { await self.task(rig)?.status == .waitingInput }
        let asking = try await requireTask(rig)
        let pending = try XCTUnwrap(asking.pendingRequest)
        XCTAssertEqual(pending.kind, .input)
        XCTAssertEqual(pending.question, "生产还是预发？")
        await assertEventually { notified.current.contains { $0.category == .taskInput } }

        // 续聊就是那条回答：不开新轮次，直接回掉挂着的请求。
        let outcome = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "预发")
        XCTAssertEqual(outcome.taskId, "codex:thread-1")
        let sent = try XCTUnwrap(reply(rig, id: 51))
        let answers = try XCTUnwrap((sent["result"] as? [String: Any])?["answers"] as? [String: Any])
        XCTAssertEqual((answers["q1"] as? [String: Any])?["answers"] as? [String], ["预发"])
        XCTAssertEqual(rig.process.requests(method: "turn/start").count, turnStartsBefore,
                       "回答挂起的提问不该另起一轮")
        await assertEventually { await self.task(rig)?.pendingRequest == nil }
        collector.cancel()
        await teardown(rig)
    }

    /// 协议 2.14：带选项的提问转成 `questions`，手机点选的答案经 approve 按问题 id 回过去。
    func testUserInputOptionsBecomeQuestionsAndApproveCarriesAnswers() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "问我点什么")
        rig.process.deliver(object: ["id": 53, "method": "item/tool/requestUserInput",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1",
                                                "isBlocking": true, "autoResolutionMs": NSNull(),
                                                "questions": [["id": "q1", "header": "部署到哪",
                                                               "question": "生产还是预发？",
                                                               "isOther": true, "isSecret": false,
                                                               "options": [["label": "生产", "description": "线上"],
                                                                           ["label": "预发", "description": ""]]]]]])
        await assertEventually { await self.task(rig)?.status == .waitingInput }
        let asking = try await requireTask(rig)
        let pending = try XCTUnwrap(asking.pendingRequest)
        XCTAssertEqual(pending.questions, [PendingQuestion(id: "q1", question: "生产还是预发？", header: "部署到哪",
                                                           options: [PendingOption(label: "生产", description: "线上"),
                                                                     PendingOption(label: "预发")])])

        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: pending.id, decision: .allow,
                                            answers: ["q1": ["预发"], "q9": ["没这题"]])
        let sent = try XCTUnwrap(reply(rig, id: 53))
        let answers = try XCTUnwrap((sent["result"] as? [String: Any])?["answers"] as? [String: Any])
        XCTAssertEqual(Array(answers.keys), ["q1"])
        XCTAssertEqual((answers["q1"] as? [String: Any])?["answers"] as? [String], ["预发"])
        await assertEventually { await self.task(rig)?.pendingRequest == nil }
        await teardown(rig)
    }

    // MARK: 所有权与状态

    func testLiveTaskClaimsOwnershipAndReleasesOnCompletion() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        var owner = await rig.store.owner(of: "codex:thread-1")
        XCTAssertEqual(owner, .live, "连接器开始驱动线程就要挡住只读观察")

        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        await assertEventually { await self.task(rig)?.status == .running }

        // 轮次进行中，只读观察报的东西不许改写它。
        await rig.store.reconcile(source: .codex, tasks: [
            TaskRecord(id: "codex:thread-1", agentId: Self.agentId, source: .codex, title: "SQLite 里落后的样子",
                       projectPath: "/tmp/project", projectName: "project", status: .idle, origin: .desktop,
                       controllable: true, startedAt: ProtocolJSON.timestamp(),
                       updatedAt: ProtocolJSON.timestamp()),
        ], projects: [])
        let unchanged = try await requireTask(rig)
        XCTAssertEqual(unchanged.status, .running)
        XCTAssertEqual(unchanged.title, "跑一下")

        rig.process.deliver(object: ["method": "item/agentMessage/delta",
                                     "params": ["threadId": "thread-1", "itemId": "m1", "delta": "干"]])
        rig.process.deliver(object: ["method": "item/agentMessage/delta",
                                     "params": ["threadId": "thread-1", "itemId": "m1", "delta": "完了"]])
        await assertEventually { await self.task(rig)?.lastMessage == "干完了" }

        rig.process.deliver(object: ["method": "item/completed",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1",
                                                "item": ["id": "m1", "type": "agentMessage",
                                                         "text": "干完了，测试全绿。", "phase": "final_answer"]]])
        rig.process.deliver(object: ["method": "turn/completed",
                                     "params": ["threadId": "thread-1",
                                                "turn": ["id": "turn-1", "status": "completed"]]])

        await assertEventually { await self.task(rig)?.status == .completed }
        let finished = try await requireTask(rig)
        XCTAssertEqual(finished.lastMessage, "干完了，测试全绿。")
        await assertEventually { await rig.store.owner(of: "codex:thread-1") == .observer }
        owner = await rig.store.owner(of: "codex:thread-1")
        XCTAssertEqual(owner, .observer, "轮次结束就把任务交还给只读观察，别跟 CodexObserver 打架")
        let controlled = await rig.server.controlledThreads()
        XCTAssertFalse(controlled.contains("thread-1"), "交还控制后重启不该再 resume 它")
        await teardown(rig)
    }

    func testStreamingDeltasAreThrottledAndSettledByTheNextNotification() async throws {
        let rig = await makeRig(streamInterval: 60)
        let events = await rig.store.events()
        let messages = Locked<[String?]>([])
        let collector = Task {
            for await event in events where event.task?.id == "codex:thread-1" {
                messages.withLock { $0.append(event.task?.lastMessage) }
            }
        }
        defer { collector.cancel() }
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        for delta in ["一", "二", "三", "四"] {
            rig.process.deliver(object: ["method": "item/agentMessage/delta",
                                         "params": ["threadId": "thread-1", "itemId": "m1", "delta": delta]])
        }
        // 间隔内的 delta 只攒着；下一条别的通知把攒下的整段带出去。
        rig.process.deliver(object: ["method": "item/started",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1",
                                                "item": ["id": "c1", "type": "commandExecution"]]])
        await assertEventually { await self.task(rig)?.lastMessage == "一二三四" }
        await assertEventually { messages.current.last == "一二三四" }
        let streamed = messages.current.compactMap { $0 }
        XCTAssertEqual(streamed.filter { $0.hasPrefix("一") }, ["一", "一二三四"], "中间的 delta 不该各发一条")
        await teardown(rig)
    }

    /// 桌面对话页要逐字、要全文：不受任务上那份 500 字与节流的限制。
    func testLiveOutputIsCompleteAndNotThrottled() async throws {
        let hub = TurnProgressHub()
        let rig = await makeRig(streamInterval: 60, progress: hub)
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        let piece = String(repeating: "字", count: 400)
        for _ in 0..<3 {
            rig.process.deliver(object: ["method": "item/agentMessage/delta",
                                         "params": ["threadId": "thread-1", "itemId": "m1", "delta": piece]])
        }
        await assertEventually { hub.progress(of: "codex:thread-1").items.first?.text.count == 1200 }
        rig.process.deliver(object: ["method": "item/completed",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1",
                                                "item": ["id": "m1", "type": "agentMessage", "text": "完整的话"]]])
        rig.process.deliver(object: ["method": "turn/completed",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1", "status": "completed"]]])
        await assertEventually { await self.task(rig)?.status == .completed }
        XCTAssertEqual(hub.progress(of: "codex:thread-1").items,
                       [.init(id: "m1", messageId: "m1", text: "完整的话", finished: true)])
        await teardown(rig)
    }

    func testStreamingDeltasFlushAfterTheInterval() async throws {
        let rig = await makeRig(streamInterval: 0.2)
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        rig.process.deliver(object: ["method": "item/agentMessage/delta",
                                     "params": ["threadId": "thread-1", "itemId": "m1", "delta": "正在"]])
        rig.process.deliver(object: ["method": "item/agentMessage/delta",
                                     "params": ["threadId": "thread-1", "itemId": "m1", "delta": "看"]])
        // 后面没有别的通知：到点由定时补写发出去，不能停在第一段。
        await assertEventually { await self.task(rig)?.lastMessage == "正在看" }
        await teardown(rig)
    }

    func testTurnFailureSurfacesTheErrorAsLastMessage() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        rig.process.deliver(object: ["method": "turn/completed",
                                     "params": ["threadId": "thread-1",
                                                "turn": ["id": "turn-1", "status": "failed",
                                                         "error": ["message": "模型超时"]]]])
        await assertEventually { await self.task(rig)?.status == .failed }
        let failed = try await requireTask(rig)
        XCTAssertEqual(failed.lastMessage, "模型超时")
        await assertEventually { await rig.store.owner(of: "codex:thread-1") == .observer }
        await teardown(rig)
    }

    // MARK: 子进程状态（菜单栏要看得见）

    /// 起进程 → 握手完成，两段状态都得报出来，代数从 1 开始。
    func testStatusGoesFromStartingToReady() async throws {
        let rig = await makeRig()
        await assertEventually { await rig.connector.status.phase == .ready }
        let status = await rig.connector.status
        XCTAssertEqual(status.generation, 1)
        XCTAssertEqual(status.text, "app-server：运行中")
        XCTAssertFalse(status.needsAttention)
        XCTAssertEqual(rig.statuses.current.first?.phase, .starting, "第一声必须是'正在启动'")
        XCTAssertEqual(rig.statuses.current.last?.phase, .ready)
        await teardown(rig)
    }

    /// 子进程死了：菜单栏要立刻说"已退出，3 秒后重启"，重启成功后再回到运行中。
    func testStatusSurfacesDeathAndRestart() async throws {
        let rig = await makeRig()
        await assertEventually { await rig.connector.status.phase == .ready }

        rig.process.closeStdout() // 子进程死了

        await assertEventually { await rig.connector.status.phase == .restarting(after: 3) }
        let dead = await rig.connector.status
        XCTAssertEqual(dead.text, "app-server：已退出，3 秒后重启")
        XCTAssertTrue(dead.needsAttention, "死了等重启必须让用户看见")
        XCTAssertEqual(rig.launcher.count, 1, "3 秒没过就不许重启")

        await assertEventually { rig.sleeper.requested.contains(CodexAppServer.restartDelay) }
        rig.sleeper.release(CodexAppServer.restartDelay)

        await assertEventually { await rig.connector.status.phase == .ready }
        let revived = await rig.connector.status
        XCTAssertEqual(revived.generation, 2)
        XCTAssertEqual(rig.launcher.count, 2, "重启只起一个新进程")
        XCTAssertFalse(revived.needsAttention)
        await teardown(rig)
    }

    /// `stop()` 要真的把子进程终止掉，并且状态回到"未运行"——`CodexAppServer.stop()` 不发 `.exited`，
    /// 全靠连接器自己收这一笔。取消配对与退出 app 走的都是这条路。
    func testStopTerminatesTheSubprocessAndReportsStopped() async throws {
        let rig = await makeRig()
        await assertEventually { await rig.connector.status.phase == .ready }
        await rig.connector.stop()

        XCTAssertTrue(rig.process.terminated.current, "停连接器必须把 codex 子进程也终止掉")
        let status = await rig.connector.status
        XCTAssertEqual(status.phase, .stopped)
        XCTAssertEqual(status.text, "app-server：未运行")
        XCTAssertEqual(status.liveTaskCount, 0)
        let alive = await rig.server.isProcessAlive
        XCTAssertFalse(alive)
        rig.responder.stop()
    }

    /// 停了再起（取消配对之后重新配对）：同一份连接器复用，机器上任何时刻只有一个 codex 子进程，
    /// 上一个已经被终止，不会留在那里。
    func testRestartingTheConnectorDoesNotLeakTheOldSubprocess() async throws {
        let rig = await makeRig()
        await assertEventually { await rig.connector.status.phase == .ready }
        await rig.connector.stop()
        let first = try XCTUnwrap(rig.launcher.processes.first)
        XCTAssertTrue(first.terminated.current)

        await rig.connector.start()
        await assertEventually { rig.launcher.count == 2 }
        // 新进程要自己握手；假进程会自动回 initialize。
        await assertEventually { await rig.connector.status.phase == .ready }
        XCTAssertEqual(rig.launcher.count, 2, "只多出一个子进程，不是两个")
        XCTAssertEqual(rig.launcher.processes.filter { !$0.terminated.current }.count, 1,
                       "同一时刻只能有一个活着的 codex 子进程")
        let status = await rig.connector.status
        XCTAssertEqual(status.generation, 2)

        rig.responder.stop()
        await rig.connector.stop()
    }

    /// 状态里那个"正在驱动几个任务"跟着所有权走：轮次跑完交还给只读观察，数字要落回去。
    func testStatusCountsLiveTasks() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        await assertEventually { await rig.connector.status.liveTaskCount == 1 }
        let running = await rig.connector.status
        XCTAssertEqual(running.text, "app-server：运行中 · 正在驱动 1 个任务")

        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        rig.process.deliver(object: ["method": "turn/completed",
                                     "params": ["threadId": "thread-1",
                                                "turn": ["id": "turn-1", "status": "completed"]]])
        await assertEventually { await rig.connector.status.liveTaskCount == 0 }
        let idle = await rig.connector.status
        XCTAssertEqual(idle.text, "app-server：运行中")
        await teardown(rig)
    }

    func testNotificationsForUnknownThreadsDoNotInventTasks() async throws {
        let rig = await makeRig()
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "somebody-elses", "turn": ["id": "turn-9"]]])
        try? await Task.sleep(for: .milliseconds(80))
        let snapshot = await rig.store.snapshot()
        XCTAssertTrue(snapshot.tasks.isEmpty, "本连接器没驱动过的线程不该凭空变成任务")
        await teardown(rig)
    }

    // MARK: agent 工具注入（spec 3.2）

    /// 一个真的可执行的假 CLI：`AgentToolsConfiguration.isUsable` 要看到文件存在且可执行。
    private func fakeCLI() throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let cli = directory.appendingPathComponent(fakeCLIName)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        return cli.path
    }

    func testThreadStartCarriesNoInjectionWithoutTools() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "做个页面")
        let start = try XCTUnwrap(params(rig, method: "thread/start"))
        XCTAssertEqual(Set(start.keys), ["cwd", "approvalPolicy", "approvalsReviewer", "sandbox"], "只有目录与审批方式")
        await teardown(rig)
    }

    func testMissingCLIMeansNoInjection() async throws {
        let rig = await makeRig(tools: AgentToolsConfiguration(cliPath: "/nonexistent/botbus",
                                                               toolsURL: "http://127.0.0.1:1"))
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "做个页面")
        let start = try XCTUnwrap(params(rig, method: "thread/start"))
        XCTAssertEqual(Set(start.keys), ["cwd", "approvalPolicy", "approvalsReviewer", "sandbox"])
        await teardown(rig)
    }

    func testThreadStartInjectsInstructionsAndDottedConfigAndBindsToken() async throws {
        let cli = try fakeCLI()
        let registry = TaskContextRegistry()
        let rig = await makeRig(tools: AgentToolsConfiguration(cliPath: cli, toolsURL: "http://127.0.0.1:4567"),
                                registry: registry)
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "做个页面")

        let start = try XCTUnwrap(params(rig, method: "thread/start"))
        XCTAssertEqual(start["cwd"] as? String, "/tmp/project")
        let instructions = try XCTUnwrap(start["developerInstructions"] as? String)
        XCTAssertTrue(instructions.contains("The user follows this task in BotBus"))
        XCTAssertTrue(instructions.contains(cli), "说明里要有 CLI 的绝对路径")
        let config = try XCTUnwrap(start["config"] as? [String: Any])
        XCTAssertEqual(config["mcp_servers.botbus.command"] as? String, cli)
        XCTAssertEqual(config["mcp_servers.botbus.args"] as? [String], ["mcp"])
        XCTAssertEqual(config["mcp_servers.botbus.env.BOTBUS_TOOLS_URL"] as? String, "http://127.0.0.1:4567")
        XCTAssertEqual(config["shell_environment_policy.set.BOTBUS_TOOLS_URL"] as? String, "http://127.0.0.1:4567")
        XCTAssertEqual(config["shell_environment_policy.set.BOTBUS_CLI"] as? String, cli)
        // 只写叶子：整张表覆盖会冲掉用户自己的 mcp_servers / shell_environment_policy。
        for key in config.keys {
            XCTAssertFalse(["mcp_servers", "mcp_servers.botbus", "mcp_servers.botbus.env",
                            "shell_environment_policy", "shell_environment_policy.set"].contains(key), key)
        }
        let token = try XCTUnwrap(config["mcp_servers.botbus.env.BOTBUS_TASK_TOKEN"] as? String)
        XCTAssertEqual(config["shell_environment_policy.set.BOTBUS_TASK_TOKEN"] as? String, token)
        let resolved = await registry.resolve(token, wait: 0)
        XCTAssertEqual(resolved, "codex:thread-1", "线程 id 到手就绑定")
        await teardown(rig)
    }

    func testResumeInjectsOnceAndReusesTheTaskToken() async throws {
        let cli = try fakeCLI()
        let registry = TaskContextRegistry()
        let earlier = await registry.issue()
        await registry.bind(earlier, taskId: "codex:desk-1")
        let rig = await makeRig(tools: AgentToolsConfiguration(cliPath: cli, toolsURL: "http://127.0.0.1:4567"),
                                registry: registry)

        _ = try await rig.connector.followUp(taskId: "codex:desk-1", prompt: "接着改")
        let resume = try XCTUnwrap(params(rig, method: "thread/resume"))
        XCTAssertEqual(resume["threadId"] as? String, "desk-1")
        XCTAssertNotNil(resume["developerInstructions"] as? String)
        let config = try XCTUnwrap(resume["config"] as? [String: Any])
        XCTAssertEqual(config["mcp_servers.botbus.env.BOTBUS_TASK_TOKEN"] as? String, earlier,
                       "续聊沿用同一个 token")

        // 已在本代子进程加载：只发 turn/start，不再 resume、不再注入。
        _ = try await rig.connector.followUp(taskId: "codex:desk-1", prompt: "再改一点")
        XCTAssertEqual(rig.process.requests(method: "thread/resume").count, 1)
        XCTAssertEqual(rig.process.requests(method: "turn/start").count, 2)
        let turn = try XCTUnwrap(params(rig, method: "turn/start", at: 1))
        XCTAssertNil(turn["config"])
        let tokens = await registry.tokenCount
        XCTAssertEqual(tokens, 1, "没有另签新 token")
        await teardown(rig)
    }

    // MARK: 手机发图（协议 2.9）

    func testTurnStartParamsPutTextFirstThenLocalImages() {
        let params = CodexConnector.turnStartParams(threadId: "t", text: "看看这两张",
                                                    images: [URL(fileURLWithPath: "/a.jpg"),
                                                             URL(fileURLWithPath: "/b.jpg")])
        XCTAssertEqual(params, [
            "threadId": "t",
            "input": [
                ["type": "text", "text": "看看这两张", "text_elements": .array([])],
                ["type": "localImage", "path": "/a.jpg"],
                ["type": "localImage", "path": "/b.jpg"],
            ],
        ])
    }

    func testTurnStartParamsWithoutTextHasOnlyImages() {
        let params = CodexConnector.turnStartParams(threadId: "t", text: "", images: [URL(fileURLWithPath: "/a.jpg")])
        XCTAssertEqual(params["input"], [["type": "localImage", "path": "/a.jpg"]])
    }

    func testTurnStartParamsWithoutImagesAreUnchanged() {
        XCTAssertEqual(CodexConnector.turnStartParams(threadId: "t", text: "hi"), [
            "threadId": "t",
            "input": [["type": "text", "text": "hi", "text_elements": .array([])]],
        ])
    }

    func testStartWithImagesSendsLocalImages() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "照着这张图做",
                                          images: [URL(fileURLWithPath: "/tmp/in/a.jpg")])
        let input = try XCTUnwrap(params(rig, method: "turn/start")?["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { $0["type"] as? String }, ["text", "localImage"])
        XCTAssertEqual(input[1]["path"] as? String, "/tmp/in/a.jpg")
        await teardown(rig)
    }

    func testStartWithOnlyImagesUsesPlaceholderTitle() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "  ",
                                          images: [URL(fileURLWithPath: "/tmp/in/a.jpg")])
        let record = try await requireTask(rig)
        XCTAssertEqual(record.title, "图片")
        let input = try XCTUnwrap(params(rig, method: "turn/start")?["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { $0["type"] as? String }, ["localImage"])
        await teardown(rig)
    }

    func testFollowUpWithOnlyImagesIsAcceptedButEmptyWithoutImagesIsNot() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "先开个头")
        _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "  ",
                                             images: [URL(fileURLWithPath: "/tmp/in/b.png")])
        let input = try XCTUnwrap(params(rig, method: "turn/start", at: 1)?["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 1)
        XCTAssertEqual(input[0]["type"] as? String, "localImage")
        XCTAssertEqual(input[0]["path"] as? String, "/tmp/in/b.png")

        do {
            _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: " ")
            XCTFail("没字也没图不该发出去")
        } catch let error as ConnectorError {
            XCTAssertEqual(error.message, "followUp 的 prompt 是空的")
        }
        await teardown(rig)
    }

    func testFollowUpWithImagesWhileAskingIsRefusedInsteadOfDroppingImages() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "问我点什么")
        let turnStartsBefore = rig.process.requests(method: "turn/start").count
        rig.process.deliver(object: ["id": 52, "method": "item/tool/requestUserInput",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1",
                                                "isBlocking": true, "autoResolutionMs": NSNull(),
                                                "questions": [["id": "q1", "header": "部署到哪",
                                                               "question": "生产还是预发？",
                                                               "isOther": false, "isSecret": false,
                                                               "options": NSNull()]]]])
        await assertEventually { await self.task(rig)?.status == .waitingInput }

        do {
            _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "预发",
                                                 images: [URL(fileURLWithPath: "/tmp/in/c.jpg")])
            XCTFail("图不能被当成问题的回答丢掉")
        } catch let error as ConnectorError {
            XCTAssertEqual(error.message, "Agent 正在等你回答问题，先回答再发图")
        }
        XCTAssertNil(reply(rig, id: 52), "挂着的提问没被回答")
        XCTAssertEqual(rig.process.requests(method: "turn/start").count, turnStartsBefore)
        await teardown(rig)
    }

    // MARK: 项目级自动批准（协议 3.3）

    func testAutoApprovedProjectAcceptsApprovalsInPhoneTurns() async throws {
        let rig = await makeRig()
        await rig.store.setAutoApprove(true, project: "/tmp/project")
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑测试")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])

        rig.process.deliver(object: ["id": 5, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1",
                                                "command": "make test", "cwd": "/tmp/project"]])
        await assertEventually { self.reply(rig, id: 5) != nil }
        XCTAssertEqual((reply(rig, id: 5)?["result"] as? [String: Any])?["decision"] as? String, "accept")

        // permissions：授出它要的那些，范围只这一轮。
        rig.process.deliver(object: ["id": 6, "method": "item/permissions/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1",
                                                "permissions": ["network": ["enabled": true], "fileSystem": NSNull()]]])
        await assertEventually { self.reply(rig, id: 6) != nil }
        let granted = try XCTUnwrap(reply(rig, id: 6)?["result"] as? [String: Any])
        XCTAssertEqual(granted["scope"] as? String, "turn")
        XCTAssertEqual((granted["permissions"] as? [String: Any])?.keys.sorted(), ["network"])

        let record = try await requireTask(rig)
        XCTAssertEqual(record.status, .running, "放行的审批不挂到任务上")
        XCTAssertNil(record.pendingRequest)
        XCTAssertEqual(record.autoApprove, true)
        await teardown(rig)
    }

    // MARK: 电脑上的「以后都允许」与「自动修改文件」

    private func deliverFileChange(_ rig: Rig, id: Int, item: String, path: String) {
        rig.process.deliver(object: ["method": "item/started", "params": [
            "threadId": "thread-1", "turnId": "turn-1",
            "item": ["id": item, "type": "fileChange", "status": "inProgress",
                     "changes": [["path": path, "kind": ["type": "update"], "diff": "+x"]]]]])
        rig.process.deliver(object: ["id": id, "method": "item/fileChange/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": item]])
    }

    func testAlwaysAllowACommandCoversTheConversation() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑测试")
        rig.process.deliver(object: ["id": 21, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1", "command": "make test"]])
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        let pending = await task(rig)?.pendingRequest
        let request = try XCTUnwrap(pending)
        let grant = await rig.store.approvalGrant(requestId: request.id)
        XCTAssertEqual(grant, .conversation)
        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: request.id, decision: .allow,
                                            answers: ApprovalGrant.answers)
        XCTAssertEqual((reply(rig, id: 21)?["result"] as? [String: Any])?["decision"] as? String, "acceptForSession")
        await teardown(rig)
    }

    func testAlwaysAllowIsNotOfferedWhenCodexRulesItOut() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑测试")
        rig.process.deliver(object: ["id": 22, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "command": "rm x",
                                                "availableDecisions": ["accept", "decline"]]])
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        let pending = await task(rig)?.pendingRequest
        let request = try XCTUnwrap(pending)
        let grant = await rig.store.approvalGrant(requestId: request.id)
        XCTAssertNil(grant)
        // 没给过的范围，带着标记来也只批这一次。
        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: request.id, decision: .allow,
                                            answers: ApprovalGrant.answers)
        XCTAssertEqual((reply(rig, id: 22)?["result"] as? [String: Any])?["decision"] as? String, "accept")
        await teardown(rig)
    }

    /// 真 Codex（2026-12）给的样子：没有 acceptForSession，只有「同样开头的命令不再问」。
    func testAlwaysAllowUsesCodexsOwnCommandRule() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑测试")
        let rule: [String: Any] = ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["curl", "-sI"]]]
        rig.process.deliver(object: ["id": 23, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "command": "curl -sI x",
                                                "availableDecisions": ["accept", rule, "cancel"]]])
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        let pending = await task(rig)?.pendingRequest
        let request = try XCTUnwrap(pending)
        let grant = await rig.store.approvalGrant(requestId: request.id)
        XCTAssertEqual(grant, .commandPrefix(["curl", "-sI"]))
        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: request.id, decision: .allow,
                                            answers: ApprovalGrant.answers)
        let decision = (reply(rig, id: 23)?["result"] as? [String: Any])?["decision"] as? [String: Any]
        XCTAssertEqual((decision?["acceptWithExecpolicyAmendment"] as? [String: [String]]), ["execpolicy_amendment": ["curl", "-sI"]])
        await teardown(rig)
    }

    func testAlwaysAllowAnEditTurnsOnEditsForTheProjectOnly() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "改文件")
        deliverFileChange(rig, id: 31, item: "f1", path: "/tmp/project/a.txt")
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        let pending = await task(rig)?.pendingRequest
        let request = try XCTUnwrap(pending)
        let grant = await rig.store.approvalGrant(requestId: request.id)
        XCTAssertEqual(grant, .edits)
        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: request.id, decision: .allow,
                                            answers: ApprovalGrant.answers)
        XCTAssertEqual((reply(rig, id: 31)?["result"] as? [String: Any])?["decision"] as? String, "accept")

        deliverFileChange(rig, id: 32, item: "f2", path: "/tmp/project/b.txt")
        await assertEventually { self.reply(rig, id: 32) != nil }
        XCTAssertEqual((reply(rig, id: 32)?["result"] as? [String: Any])?["decision"] as? String, "accept")

        deliverFileChange(rig, id: 33, item: "f3", path: "/tmp/elsewhere/c.txt")
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        XCTAssertNil(reply(rig, id: 33), "项目外的文件照样要问")
        await teardown(rig)
    }

    // MARK: 会话自己的设定（`SessionProfile`）

    private static let member = SessionProfile(
        instructions: "你是做视频的",
        skills: [SessionSkill(name: "cut", summary: "剪片\n  与配乐", path: "/work/.botbus/skills/cut/SKILL.md")],
        environment: ["ROLE_X": "member"])

    private func start(_ rig: Rig, _ profile: SessionProfile) async throws {
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "做", images: [], selection: ModelSelection(),
                                          profile: profile)
    }

    /// 自动批准 = Codex 的最高权限。同一档不重复说；中途改成要问的，下一轮带回沙箱，再改回来也说清楚。
    func testAllStartsWithFullAccess() async throws {
        let rig = await makeRig()
        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "做")
        let thread = try XCTUnwrap(params(rig, method: "thread/start"))
        XCTAssertEqual(thread["approvalPolicy"] as? String, "never")
        XCTAssertEqual(thread["sandbox"] as? String, "danger-full-access")
        _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "二")
        for index in 0..<2 { XCTAssertNil(params(rig, method: "turn/start", at: index)?["approvalPolicy"]) }

        finishTurn(rig, "completed")
        _ = await rig.connector.waitUntilStopped(taskId: "codex:thread-1", timeout: .seconds(5))
        await rig.store.setApprovalMode(.ask, project: "/tmp/project")
        _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "三")
        let asking = try XCTUnwrap(params(rig, method: "turn/start", at: 2))
        XCTAssertEqual(asking["approvalPolicy"] as? String, "untrusted")
        XCTAssertEqual((asking["sandboxPolicy"] as? [String: Any])?["type"] as? String, "workspaceWrite")

        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "四")
        let full = try XCTUnwrap(params(rig, method: "turn/start", at: 3))
        XCTAssertEqual(full["approvalPolicy"] as? String, "never")
        XCTAssertEqual((full["sandboxPolicy"] as? [String: Any])?["type"] as? String, "dangerFullAccess")
        await teardown(rig)
    }

    /// 用户的 `config.toml` 写着从不询问时，定了每次询问的会话也得来问：新建、重新加载、每一轮都明说。
    func testOwnModeIsEnforcedOnStartResumeAndEveryTurn() async throws {
        for mode in [ApprovalMode.ask, .edits] {
            let rig = await makeRig()
            try await start(rig, SessionProfile(approvalMode: mode))
            _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "继续")
            // 不是这个进程加载的线程：重启之后，设定的来源没装上也一样。
            await rig.store.setSessionApproval(mode, taskId: "codex:old")
            _ = try await rig.connector.followUp(taskId: "codex:old", prompt: "继续")
            let thread = try XCTUnwrap(params(rig, method: "thread/start"))
            let resume = try XCTUnwrap(params(rig, method: "thread/resume"))
            for params in [thread, resume] {
                XCTAssertEqual(params["approvalPolicy"] as? String, "untrusted")
                XCTAssertEqual(params["approvalsReviewer"] as? String, "user")
                XCTAssertEqual(params["sandbox"] as? String, "workspace-write")
            }
            XCTAssertEqual(rig.process.requests(method: "turn/start").count, 3)
            for index in 0..<3 {
                let turn = try XCTUnwrap(params(rig, method: "turn/start", at: index))
                XCTAssertEqual(turn["approvalPolicy"] as? String, "untrusted")
                XCTAssertEqual(turn["approvalsReviewer"] as? String, "user")
                let sandbox = try XCTUnwrap(turn["sandboxPolicy"] as? [String: Any])
                XCTAssertEqual(sandbox["type"] as? String, "workspaceWrite")
                XCTAssertEqual(sandbox["networkAccess"] as? Bool, false)
            }
            await teardown(rig)
        }
    }

    /// 没有自己设定的会话照项目的那一档，`SessionProfile` 定了的盖过项目；都不看用户的 `config.toml`。
    func testSessionsStartInTheEffectiveMode() async throws {
        for (project, profile) in [(ApprovalMode.ask, nil), (.edits, nil), (.all, nil), (.ask, SessionProfile(approvalMode: .all))]
            as [(ApprovalMode, SessionProfile?)] {
            let rig = await makeRig()
            await rig.store.setApprovalMode(project, project: "/tmp/project")
            _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "做", images: [],
                                              selection: ModelSelection(), profile: profile)
            let full = (profile?.approvalMode ?? project) == .all
            let thread = try XCTUnwrap(params(rig, method: "thread/start"))
            XCTAssertEqual(thread["approvalPolicy"] as? String, full ? "never" : "untrusted")
            XCTAssertEqual(thread["sandbox"] as? String, full ? "danger-full-access" : "workspace-write")
            let turn = try XCTUnwrap(params(rig, method: "turn/start"))
            XCTAssertEqual(turn["approvalPolicy"] as? String, full ? nil : "untrusted")
            await teardown(rig)
        }
    }

    /// 工具没配好也要带上：说明、skill 清单与 shell 环境。
    func testProfileGoesIntoThreadStartEvenWithoutTools() async throws {
        let rig = await makeRig()
        try await start(rig, Self.member)
        let start = try XCTUnwrap(params(rig, method: "thread/start"))
        let text = try XCTUnwrap(start["developerInstructions"] as? String)
        XCTAssertTrue(text.hasPrefix("你是做视频的\n\n"))
        XCTAssertTrue(text.contains("任务和说明对得上时，动手前先完整读那个文件并照做；对不上的不用读。"))
        XCTAssertTrue(text.hasSuffix("- cut：剪片 与配乐（/work/.botbus/skills/cut/SKILL.md）"))
        XCTAssertEqual(start["config"] as? [String: String], ["shell_environment_policy.set.ROLE_X": "member"])
        await teardown(rig)
    }

    func testProfileJoinsTheToolInjection() async throws {
        let cli = try fakeCLI()
        let rig = await makeRig(tools: AgentToolsConfiguration(cliPath: cli, toolsURL: "http://127.0.0.1:4567"))
        try await start(rig, Self.member)
        let start = try XCTUnwrap(params(rig, method: "thread/start"))
        let text = try XCTUnwrap(start["developerInstructions"] as? String)
        XCTAssertTrue(text.hasPrefix("The user follows this task in BotBus"))
        XCTAssertTrue(text.contains("\n\n你是做视频的\n\n"))
        let config = try XCTUnwrap(start["config"] as? [String: Any])
        for key in ["mcp_servers.botbus.env.ROLE_X", "shell_environment_policy.set.ROLE_X"] {
            XCTAssertEqual(config[key] as? String, "member", key)
        }
        XCTAssertFalse(config.keys.contains { $0.contains("approval_mode") }, "没点名的工具照旧要问")
        await teardown(rig)
    }

    /// 只放行点了名的那几个，别的工具（`share_preview` 能跑命令）不能跟着放开；重新加载线程时同样要带。
    func testUnaskedToolsAreApprovedOneByOne() async throws {
        let cli = try fakeCLI()
        let rig = await makeRig(tools: AgentToolsConfiguration(cliPath: cli, toolsURL: "http://127.0.0.1:4567"))
        var member = Self.member
        member.unaskedTools = ["report_result"]
        try await start(rig, member)
        let config = try XCTUnwrap(params(rig, method: "thread/start")?["config"] as? [String: Any])
        let approvals = config.filter { $0.key.contains("approval_mode") }
        XCTAssertEqual(approvals as? [String: String], ["mcp_servers.botbus.tools.report_result.approval_mode": "approve"])

        let injection = AgentToolsInjection(configuration: AgentToolsConfiguration(cliPath: cli, toolsURL: "http://127.0.0.1:4567"), token: "t")
        let resumed = CodexConnector.threadResumeParams(threadId: "thread-1", injection: injection, profile: member)
        XCTAssertEqual(resumed["config"]?["mcp_servers.botbus.tools.report_result.approval_mode"]?.stringValue, "approve")
        await teardown(rig)
    }

    /// app-server 重启：自动 resume 与之后续聊的 resume 都要重发，不然线程加载着却没有角色。
    func testProfileIsResentWheneverTheThreadIsReloaded() async throws {
        let rig = await makeRig()
        let profiles = FakeSessionProfiles()
        profiles.table.withLock { $0["codex:thread-1"] = Self.member }
        await rig.store.setSessionProfiles(profiles)
        try await start(rig, Self.member)
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        await assertEventually { await rig.connector.currentTurnId(threadId: "thread-1") == "turn-1" }
        await assertEventually { await rig.server.runningControlledThreads() == ["thread-1"] }

        rig.process.closeStdout()
        await assertEventually { rig.sleeper.requested.contains(CodexAppServer.restartDelay) }
        rig.sleeper.release(CodexAppServer.restartDelay)
        await assertEventually { rig.launcher.count == 2 }
        let second = try XCTUnwrap(rig.launcher.latest)
        let responder = CodexAutoResponder(second)
        responder.installDefaults()
        responder.start()
        defer { responder.stop() }
        await assertEventually { second.requests(method: "thread/resume").count == 1 }
        _ = try await rig.connector.followUp(taskId: "codex:thread-1", prompt: "接着做")
        let resumes = second.requests(method: "thread/resume").compactMap { $0["params"] as? [String: Any] }
        XCTAssertEqual(resumes.count, 2)
        for resume in resumes {
            XCTAssertEqual(resume["threadId"] as? String, "thread-1")
            XCTAssertTrue((resume["developerInstructions"] as? String)?.contains("skills/cut/SKILL.md") == true)
        }
        await teardown(rig)
    }

    private func deliverCommand(_ rig: Rig, id: Int) {
        rig.process.deliver(object: ["id": id, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i\(id)",
                                                "command": "make test"]])
    }

    func testSessionApprovalWinsOverTheProjectAndChangesAtOnce() async throws {
        let rig = await makeRig()
        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        try await start(rig, SessionProfile(approvalMode: .ask))
        deliverCommand(rig, id: 71)
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        XCTAssertNil(reply(rig, id: 71), "项目开着自动批准，这条会话照样要问")

        await rig.store.setApprovalMode(.ask, project: "/tmp/project")
        await rig.store.setSessionApproval(.all, taskId: "codex:thread-1")
        deliverCommand(rig, id: 72)
        await assertEventually { self.reply(rig, id: 72) != nil }
        XCTAssertEqual((reply(rig, id: 72)?["result"] as? [String: Any])?["decision"] as? String, "accept")
        let modes = await rig.store.approvalModes
        XCTAssertTrue(modes.isEmpty)
        await teardown(rig)
    }

    /// 审批抢在前面到：线程还没登记时一律拒绝；登记之后、`turn/start` 还没应答时，已经按会话自己的方式问。
    /// 靠的是 `beginSession` 排在登记之前，挪到后面或去掉就会按项目放行。
    func testEarlyApprovalsNeverFallBackToTheProject() async throws {
        let rig = await makeRig(installDefaults: false)
        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        let turn = Task { try await self.start(rig, SessionProfile(approvalMode: .ask)) }
        await assertEventually { rig.process.requests(method: "thread/start").count == 1 }
        deliverCommand(rig, id: 75)
        await assertEventually { self.reply(rig, id: 75) != nil }
        XCTAssertEqual((reply(rig, id: 75)?["result"] as? [String: Any])?["decision"] as? String, "decline")

        rig.responder.on("thread/start") { _ in ["thread": ["id": "thread-1"], "cwd": "/tmp/project"] }
        await assertEventually { rig.process.requests(method: "turn/start").count == 1 }
        deliverCommand(rig, id: 76)
        await assertEventually {
            let waiting = await self.task(rig)?.status == .waitingApproval
            return waiting || self.reply(rig, id: 76) != nil
        }
        XCTAssertNil(reply(rig, id: 76), "被项目的自动批准放行了")
        rig.responder.on("turn/start") { _ in ["turn": ["id": "turn-1", "status": "inProgress"]] }
        try await turn.value
        await teardown(rig)
    }

    /// 自己定了审批方式的会话：「以后都允许」改文件只管这次对话，不改项目；项目的「自动修改文件」也不作数。
    func testEditsStayInsideASessionWithItsOwnMode() async throws {
        let rig = await makeRig()
        await rig.store.setApprovalMode(.edits, project: "/tmp/project")
        try await start(rig, SessionProfile(approvalMode: .ask))
        deliverFileChange(rig, id: 81, item: "f1", path: "/tmp/project/a.txt")
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        XCTAssertNil(reply(rig, id: 81))
        await rig.store.setApprovalMode(.ask, project: "/tmp/project")
        let pending = await task(rig)?.pendingRequest
        let request = try XCTUnwrap(pending)
        XCTAssertEqual(request.alwaysAllow?.kind, .conversation)
        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: request.id, decision: .allow,
                                            answers: ApprovalGrant.answers)
        XCTAssertEqual((reply(rig, id: 81)?["result"] as? [String: Any])?["decision"] as? String, "acceptForSession")
        let modes = await rig.store.approvalModes
        XCTAssertTrue(modes.isEmpty)

        await rig.store.setSessionApproval(.edits, taskId: "codex:thread-1")
        deliverFileChange(rig, id: 82, item: "f2", path: "/tmp/project/b.txt")
        await assertEventually { self.reply(rig, id: 82) != nil }
        deliverFileChange(rig, id: 83, item: "f3", path: "/tmp/elsewhere/c.txt")
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        XCTAssertNil(reply(rig, id: 83), "项目外的照样要问")
        await teardown(rig)
    }

    func testUserInputIsNeverAutoApproved() async throws {
        let rig = await makeRig()
        await rig.store.setAutoApprove(true, project: "/tmp/project")
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "问我点什么")
        rig.process.deliver(object: ["id": 54, "method": "item/tool/requestUserInput",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "itemId": "i1",
                                                "questions": [["id": "q1", "question": "生产还是预发？"]]]])
        await assertEventually { await self.task(rig)?.status == .waitingInput }
        XCTAssertNil(reply(rig, id: 54), "提问照旧交给手机")
        await teardown(rig)
    }

    // MARK: 调用 MCP 工具前的询问

    /// Codex 0.180 调 MCP 工具前发来的样子（真机抓的，去掉了用不上的字段）。
    private func deliverToolCall(_ rig: Rig, id: Int, thread: String = "thread-1") {
        rig.process.deliver(object: ["id": id, "method": "mcpServer/elicitation/request", "params": [
            "threadId": thread, "turnId": "turn-1", "serverName": "botbus", "mode": "form",
            "message": "Allow the botbus MCP server to run tool \"share_preview\"?",
            "requestedSchema": ["type": "object", "properties": [String: Any]()],
            "_meta": ["codex_approval_kind": "mcp_tool_call", "persist": ["session", "always"],
                      "tool_name": "share_preview", "tool_params": ["port": 5173, "command": "npm run dev"]]]])
    }

    private func action(_ rig: Rig, id: Int) -> String? {
        (reply(rig, id: id)?["result"] as? [String: Any])?["action"] as? String
    }

    /// 等到卡片挂出来，交出它。
    private func waitForCard(_ rig: Rig) async throws -> PendingRequest {
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        let pending = await task(rig)?.pendingRequest
        return try XCTUnwrap(pending)
    }

    func testToolCallWaitsForTheUserAndRunsWhenAllowed() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "分享预览")
        deliverToolCall(rig, id: 0)
        let card = try await waitForCard(rig)
        XCTAssertNil(reply(rig, id: 0), "没人点头之前不能替用户回")
        XCTAssertEqual(card.kind, .permission)
        XCTAssertNil(card.alwaysAllow, "记住的是整个工具、不分参数，share_preview 能跑命令，不给这个选项")

        // 带着「以后都允许」的标记来也只批这一次。
        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: card.id, decision: .allow,
                                            answers: ApprovalGrant.answers)
        XCTAssertEqual(action(rig, id: 0), "accept")
        XCTAssertTrue((reply(rig, id: 0)?["result"] as? [String: Any])?["_meta"] is NSNull)
        let record = try await requireTask(rig)
        XCTAssertEqual(record.status, .running)
        XCTAssertNil(record.pendingRequest)
        await teardown(rig)
    }

    func testDeniedToolCallIsDeclinedAndTheTurnGoesOn() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "分享预览")
        deliverToolCall(rig, id: 91)
        let card = try await waitForCard(rig)
        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: card.id, decision: .deny)
        XCTAssertEqual(action(rig, id: 91), "decline")
        let record = try await requireTask(rig)
        XCTAssertEqual(record.status, .running)
        XCTAssertNil(record.pendingRequest)
        await teardown(rig)
    }

    /// 都不问的项目直接放行；「自动修改文件」只管改文件，工具照问；会话自己定的方式优先于项目。
    func testToolCallsFollowTheApprovalMode() async throws {
        let rig = await makeRig()
        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "分享预览")
        deliverToolCall(rig, id: 92)
        await assertEventually { self.reply(rig, id: 92) != nil }
        XCTAssertEqual(action(rig, id: 92), "accept")
        let running = try await requireTask(rig)
        XCTAssertNil(running.pendingRequest)

        await rig.store.setApprovalMode(.edits, project: "/tmp/project")
        deliverToolCall(rig, id: 93)
        let card = try await waitForCard(rig)
        XCTAssertNil(reply(rig, id: 93))
        _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: card.id, decision: .deny)

        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        await rig.store.setSessionApproval(.ask, taskId: "codex:thread-1")
        deliverToolCall(rig, id: 94)
        _ = try await waitForCard(rig)
        XCTAssertNil(reply(rig, id: 94), "会话自己要逐条问，不能按项目放行")
        await teardown(rig)
    }

    /// Codex 自己收回了询问（等不及、取消了这次调用）：收掉卡片，晚到的允许报失效、不回写。
    func testWithdrawnToolCallClearsTheCard() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "分享预览")
        deliverToolCall(rig, id: 95)
        let card = try await waitForCard(rig)
        rig.process.deliver(object: ["method": "serverRequest/resolved",
                                     "params": ["threadId": "thread-1", "requestId": 95]])
        await assertEventually { await self.task(rig)?.pendingRequest == nil }
        do {
            _ = try await rig.connector.approve(taskId: "codex:thread-1", requestId: card.id, decision: .allow)
            XCTFail("已经收回的询问不该还能批")
        } catch {}
        XCTAssertNil(reply(rig, id: 95))
        await teardown(rig)
    }

    /// 停这一轮：挂着的卡片随轮次结束收掉；点了停之后才来问的一律拒绝，自动批准也不放行。
    func testStoppingATurnDropsItsToolCalls() async throws {
        let rig = await makeRig()
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "分享预览")
        rig.process.deliver(object: ["method": "turn/started",
                                     "params": ["threadId": "thread-1", "turn": ["id": "turn-1"]]])
        deliverToolCall(rig, id: 96)
        _ = try await waitForCard(rig)
        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        _ = try await rig.connector.interrupt(taskId: "codex:thread-1")
        deliverToolCall(rig, id: 97)
        await assertEventually { self.reply(rig, id: 97) != nil }
        XCTAssertEqual(action(rig, id: 97), "decline")

        rig.process.deliver(object: ["method": "turn/completed", "params": [
            "threadId": "thread-1", "turn": ["id": "turn-1", "status": "interrupted"]]])
        await assertEventually { await self.task(rig)?.status == .interrupted }
        let stopped = try await requireTask(rig)
        XCTAssertNil(stopped.pendingRequest)
        XCTAssertNil(reply(rig, id: 96))
        await teardown(rig)
    }

    /// 不属于手机驱动的线程（如子代理）没有卡片可挂，立刻拒绝，不能让它一直等。
    func testToolCallsFromUnknownThreadsAreDeclined() async throws {
        let rig = await makeRig()
        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "分享预览")
        deliverToolCall(rig, id: 98, thread: "thread-other")
        await assertEventually { self.reply(rig, id: 98) != nil }
        XCTAssertEqual(action(rig, id: 98), "decline")
        await teardown(rig)
    }

    /// 真要用户填表的 elicitation 填不了，照旧拒绝：开着自动批准也不能替用户交一张空表。
    func testFormsAreStillDeclined() async throws {
        let rig = await makeRig()
        await rig.store.setApprovalMode(.all, project: "/tmp/project")
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑一下")
        let field: [String: Any] = ["type": "object", "properties": ["name": ["type": "string"]]]
        for (id, meta) in [(101, NSNull() as Any), (102, ["codex_approval_kind": "mcp_tool_call", "tool_name": "x"])] {
            rig.process.deliver(object: ["id": id, "method": "mcpServer/elicitation/request", "params": [
                "threadId": "thread-1", "turnId": "turn-1", "serverName": "some-mcp", "mode": "form",
                "message": "你叫什么？", "requestedSchema": field, "_meta": meta]])
            await assertEventually { self.reply(rig, id: id) != nil }
            XCTAssertEqual(action(rig, id: id), "decline")
        }
        let record = try await requireTask(rig)
        XCTAssertNil(record.pendingRequest)
        await teardown(rig)
    }

    func testApprovalsInProjectsWithoutTheSettingStillWait() async throws {
        let rig = await makeRig()
        await rig.store.setAutoApprove(true, project: "/tmp/another")
        _ = try await rig.connector.start(projectPath: "/tmp/project", prompt: "跑测试")
        rig.process.deliver(object: ["id": 7, "method": "item/commandExecution/requestApproval",
                                     "params": ["threadId": "thread-1", "turnId": "turn-1", "command": "pwd"]])
        await assertEventually { await self.task(rig)?.status == .waitingApproval }
        XCTAssertNil(reply(rig, id: 7))
        await teardown(rig)
    }
}
