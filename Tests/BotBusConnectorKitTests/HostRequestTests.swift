import XCTest
@testable import BotBusConnectorKit
import BotBusProtocol

/// 宿主自己挂的审批（读取登录凭证）：叠在正在跑的任务上，连接器不知道它。
final class HostRequestTests: XCTestCase {
    private let id = "claude:s1"
    private let requestId = TaskStore.hostRequestPrefix + "r1"

    private func record(_ status: TaskStatus = .running, message: String? = nil, request: PendingRequest? = nil) -> TaskRecord {
        var task = TaskRecord(id: id, agentId: "agent-1", source: .claude, title: "登录", projectPath: "/tmp/p",
                              projectName: "p", status: status, origin: .watch, controllable: true,
                              startedAt: "2026-12-27T00:00:00Z", updatedAt: "2026-12-27T00:00:00Z")
        task.lastMessage = message
        task.pendingRequest = request
        return task
    }

    private func request() -> PendingRequest { PendingRequest(id: requestId, kind: .permission, summary: "GitHub 请求授权") }

    private func makeStore() -> TaskStore { TaskStore(identity: AgentIdentity(agentId: "agent-1")) }

    private final class Decisions: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [TaskStore.HostDecision] = []
        func add(_ value: TaskStore.HostDecision) { lock.withLock { values.append(value) } }
        var all: [TaskStore.HostDecision] { lock.withLock { values } }
    }

    func testOverlaysARunningTaskAndRestoresItAfterTheAnswer() async throws {
        let store = makeStore()
        let decisions = Decisions()
        await store.upsert(record())
        let raised = await store.raiseHostRequest(request(), taskId: id, grant: .conversation) { decisions.add($0) }
        XCTAssertTrue(raised)
        let waiting = await store.task(id: id)
        XCTAssertEqual(waiting?.status, .waitingApproval)
        XCTAssertEqual(waiting?.pendingRequest?.id, requestId)
        XCTAssertEqual(waiting?.pendingRequest?.alwaysAllow?.kind, .conversation)

        // 连接器照旧报 running，不会把审批冲掉。
        await store.upsert(record(message: "还在跑"))
        let still = await store.task(id: id)
        XCTAssertEqual(still?.status, .waitingApproval)
        XCTAssertEqual(still?.lastMessage, "还在跑")

        let resolved = await store.resolveHostRequest(taskId: id, requestId: requestId, decision: .allow)
        XCTAssertTrue(resolved)
        let after = await store.task(id: id)
        XCTAssertEqual(after?.status, .running)
        XCTAssertNil(after?.pendingRequest)
        let again = await store.resolveHostRequest(taskId: id, requestId: requestId, decision: .allow)
        XCTAssertFalse(again, "只能回答一次")
        XCTAssertEqual(decisions.all, [.allow])
    }

    /// 连接器把盖过章的记录读回去再写进来：不能让已经处理掉的审批卡在任务上。
    func testStaleOverlayWrittenBackIsStripped() async throws {
        let store = makeStore()
        await store.upsert(record())
        _ = await store.raiseHostRequest(request(), taskId: id) { _ in }
        let current = await store.task(id: id)
        var stale = try XCTUnwrap(current)
        _ = await store.resolveHostRequest(taskId: id, requestId: requestId, decision: .deny)
        stale.lastMessage = "写回来"
        await store.upsert(stale)
        let after = await store.task(id: id)
        XCTAssertEqual(after?.status, .running)
        XCTAssertNil(after?.pendingRequest)
    }

    func testConnectorsOwnApprovalComesFirst() async throws {
        let store = makeStore()
        await store.upsert(record())
        _ = await store.raiseHostRequest(request(), taskId: id) { _ in }
        await store.upsert(record(.waitingApproval, request: PendingRequest(id: "own", kind: .command, summary: "执行命令：ls")))
        let own = await store.task(id: id)
        XCTAssertEqual(own?.pendingRequest?.id, "own")
        await store.upsert(record())
        let host = await store.task(id: id)
        XCTAssertEqual(host?.pendingRequest?.id, requestId)
    }

    func testEndingTheTurnCancels() async throws {
        for ending in [record(.completed), record(.interrupted), record(.waitingInput)] {
            let store = makeStore()
            let decisions = Decisions()
            await store.upsert(record())
            _ = await store.raiseHostRequest(request(), taskId: id) { decisions.add($0) }
            await store.upsert(ending)
            let after = await store.task(id: id)
            XCTAssertEqual(after?.status, ending.status)
            XCTAssertNil(after?.pendingRequest)
            XCTAssertEqual(decisions.all, [.cancelled])
        }
    }

    func testRemovingTheTaskCancelsAndIdleTasksAreRefused() async throws {
        let store = makeStore()
        let decisions = Decisions()
        await store.upsert(record(.completed))
        let idle = await store.raiseHostRequest(request(), taskId: id) { decisions.add($0) }
        XCTAssertFalse(idle)
        await store.upsert(record())
        _ = await store.raiseHostRequest(request(), taskId: id) { decisions.add($0) }
        await store.remove(id: id)
        XCTAssertEqual(decisions.all, [.cancelled])
    }

    /// 手机与电脑的回答都走分发器，不经过连接器（这里根本没注册）。
    func testDispatcherAnswersWithoutTheConnector() async throws {
        let store = makeStore()
        let dispatcher = CommandDispatcher(store: store, readers: [])
        let decisions = Decisions()
        await store.upsert(record())
        _ = await store.raiseHostRequest(request(), taskId: id, grant: .conversation) { decisions.add($0) }
        let command = Command.approve(.init(taskId: id, requestId: requestId, decision: .allow, always: true),
                                      createdAt: ProtocolJSON.timestamp(Date()), agentId: "agent-1")
        let result = await dispatcher.handle(command)
        XCTAssertTrue(result.ok, result.error ?? "")
        XCTAssertEqual(decisions.all, [.allowAlways])
    }
}
