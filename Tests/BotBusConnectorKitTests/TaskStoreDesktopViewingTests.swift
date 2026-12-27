import XCTest
import BotBusProtocol
@testable import BotBusConnectorKit

/// 正在电脑上看的对话不打扰手机：完成不推，审批与提问先留给电脑，过一会儿还没处理再推。
final class TaskStoreDesktopViewingTests: XCTestCase {
    private func task(_ status: TaskStatus, request: String? = nil, id: String = "claude:a") -> TaskRecord {
        TaskRecord(id: id, agentId: "m1", source: .claude, title: "t", projectPath: "/p", projectName: "p",
                   status: status, lastMessage: nil,
                   pendingRequest: request.map {
                       PendingRequest(id: $0, kind: .command, summary: "执行命令")
                   },
                   origin: .watch, controllable: true, startedAt: "2026-12-25T00:00:00Z",
                   updatedAt: "2026-12-25T00:00:0\(status == .running ? 1 : 2)Z")
    }

    private func makeStore(viewing: Set<String>, grace: Duration = .milliseconds(60)) async -> (TaskStore, Locked<[Event]>) {
        let store = TaskStore(identity: AgentIdentity(agentId: "m1", name: "本机", appVersion: "1.0.0"),
                              connectors: ConnectorRegistry(descriptors: [
                                  ConnectorDescriptor(kind: .claude, displayName: "Claude", defaultEnabled: true) {
                                      ConnectorProbe(available: true, status: .ok)
                                  },
                              ]))
        await store.setDesktopViewingProbe { viewing.contains($0) }
        await store.setDesktopAttentionGrace(grace)
        let seen = Locked<[Event]>([])
        let stream = await store.events()
        Task { for await event in stream { seen.withLock { $0.append(event) } } }
        return (store, seen)
    }

    private func notifications(_ seen: Locked<[Event]>) -> [Notify] { seen.current.compactMap(\.notify) }

    /// 等到流里出现这条任务的某次更新：事件按序投递，之前该推的都已经到了。
    private func settle(_ seen: Locked<[Event]>, _ status: TaskStatus) async throws {
        for _ in 0..<200 {
            if seen.current.contains(where: { $0.task?.status == status }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(seen.current.contains { $0.task?.status == status })
        try await Task.sleep(for: .milliseconds(20))
    }

    func testDoneAndFailedAreNotPushedWhileViewing() async throws {
        for status in [TaskStatus.completed, .failed] {
            let (store, seen) = await makeStore(viewing: ["claude:a"])
            await store.upsert(task(.running))
            await store.upsert(task(status))
            try await settle(seen, status)
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertEqual(notifications(seen).count, 0, "\(status)")
        }
    }

    func testOtherConversationsStillPush() async throws {
        let (store, seen) = await makeStore(viewing: ["claude:b"])
        await store.upsert(task(.running))
        await store.upsert(task(.completed))
        try await settle(seen, .completed)
        XCTAssertEqual(notifications(seen).map(\.category), [.taskDone])
    }

    func testApprovalIsPushedOnlyAfterTheGracePeriod() async throws {
        let (store, seen) = await makeStore(viewing: ["claude:a"], grace: .milliseconds(200))
        await store.upsert(task(.running))
        await store.upsert(task(.waitingApproval, request: "r1"))
        try await settle(seen, .waitingApproval)
        XCTAssertEqual(notifications(seen).count, 0, "先留给电脑")
        for _ in 0..<200 where notifications(seen).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(notifications(seen).map(\.requestId), ["r1"])
    }

    func testApprovalHandledOnTheDesktopIsNeverPushed() async throws {
        let (store, seen) = await makeStore(viewing: ["claude:a"])
        await store.upsert(task(.running))
        await store.upsert(task(.waitingApproval, request: "r1"))
        await store.upsert(task(.running))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(notifications(seen).count, 0)
    }

    /// 第一条批完马上又来第二条：到点只推还在等的那条，不把已经批过的也推出去。
    func testOnlyTheRequestStillWaitingIsPushed() async throws {
        let (store, seen) = await makeStore(viewing: ["claude:a"], grace: .milliseconds(120))
        await store.upsert(task(.running))
        await store.upsert(task(.waitingApproval, request: "r1"))
        await store.upsert(task(.running))
        await store.upsert(task(.waitingApproval, request: "r2"))
        for _ in 0..<200 where notifications(seen).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(notifications(seen).map(\.requestId), ["r2"])
    }
}
