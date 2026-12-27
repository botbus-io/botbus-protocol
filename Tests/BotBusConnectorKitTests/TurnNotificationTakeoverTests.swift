import XCTest
import BotBusProtocol
@testable import BotBusConnectorKit

/// 由宿主自己通知的轮次：一轮停下来先问宿主，认了就不推；要人当场答的照旧直接推。
final class TurnNotificationTakeoverTests: XCTestCase {
    private let clock = Locked(Date(timeIntervalSince1970: 1_789_700_000))

    /// 宿主那一侧：记下问了什么，`answer` 决定认不认，`gate` 让它迟一点回答。
    private final class Host: @unchecked Sendable {
        let asked = Locked<[(taskId: String, endedAt: Date)]>([])
        let answered = Locked(0)
        let answer: Bool
        let gate = AsyncStream<Void>.makeStream()

        init(answer: Bool, open: Bool = true) {
            self.answer = answer
            if open { gate.continuation.finish() }
        }

        func takeover(_ taskId: String, _ endedAt: Date) async -> Bool {
            asked.withLock { $0.append((taskId, endedAt)) }
            for await _ in gate.stream {}
            answered.withLock { $0 += 1 }
            return answer
        }
    }

    private func task(_ status: TaskStatus, request: PendingRequest? = nil) -> TaskRecord {
        TaskRecord(id: "claude:a", agentId: "m1", source: .claude, title: "t", projectPath: "/p", projectName: "p",
                   status: status, lastMessage: nil, pendingRequest: request, origin: .watch, controllable: true,
                   startedAt: "2026-12-25T00:00:00Z", updatedAt: "2026-12-25T00:00:0\(status == .running ? 1 : 2)Z")
    }

    private func makeStore(_ host: Host?) async -> (TaskStore, Locked<[Event]>) {
        let clock = self.clock
        let store = TaskStore(identity: AgentIdentity(agentId: "m1", name: "本机", appVersion: "1.0.0"),
                              connectors: ConnectorRegistry(descriptors: [
                                  ConnectorDescriptor(kind: .claude, displayName: "Claude", defaultEnabled: true) {
                                      ConnectorProbe(available: true, status: .ok)
                                  },
                              ]), now: { clock.current })
        if let host { await store.setTurnNotificationTakeover { await host.takeover($0, $1) } }
        let seen = Locked<[Event]>([])
        let stream = await store.events()
        Task { for await event in stream { seen.withLock { $0.append(event) } } }
        return (store, seen)
    }

    private func kinds(_ seen: Locked<[Event]>) -> [Notify.Kind?] { seen.current.compactMap(\.notify).map(\.kind) }

    private func eventually(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), line: line)
    }

    /// 流里没有别的在路上：发一个标记，看见它之前该到的都到了。
    private func flush(_ store: TaskStore, _ seen: Locked<[Event]>) async throws {
        let mark = UUID().uuidString
        await store.emit(.notify(Notify(taskId: mark, category: .taskInput, title: "", body: "", kind: .teamCard)))
        try await eventually { seen.current.contains { $0.notify?.taskId == mark } }
        seen.withLock { $0.removeAll { $0.notify?.taskId == mark } }
    }

    func testWithoutATakeoverNotificationsKeepTheirOrder() async throws {
        let (store, seen) = await makeStore(nil)
        await store.upsert(task(.running))
        await store.upsert(task(.completed))
        await store.upsert(task(.running))
        await store.upsert(task(.failed))
        try await flush(store, seen)
        let order = seen.current.filter { $0.kind == .taskUpdated || $0.kind == .notify }
        XCTAssertEqual(order.map(\.kind), [.taskUpdated, .taskUpdated, .notify, .taskUpdated, .taskUpdated, .notify])
        XCTAssertEqual(kinds(seen), [.done, .failed])
    }

    func testEndedTurnsAskFirst() async throws {
        for (status, kind) in [(TaskStatus.completed, Notify.Kind.done), (.failed, .failed), (.waitingInput, .input)] {
            for claimed in [true, false] {
                let host = Host(answer: claimed, open: false)
                let (store, seen) = await makeStore(host)
                await store.upsert(task(.running))
                let endedAt = clock.current
                await store.upsert(task(status))
                clock.withLock { $0 = $0.addingTimeInterval(7) }
                try await eventually { host.asked.current.count == 1 }
                try await flush(store, seen)
                XCTAssertEqual(kinds(seen), [], "\(status) 还没回答就推了")
                XCTAssertTrue(seen.current.contains { $0.task?.status == status }, "任务更新不等它")

                host.gate.continuation.finish()
                try await eventually { host.answered.current == 1 }
                if !claimed { try await eventually { !self.kinds(seen).isEmpty } }
                try await Task.sleep(for: .milliseconds(30))
                XCTAssertEqual(kinds(seen), claimed ? [] : [kind], "\(status)")
                XCTAssertEqual(host.asked.current.map(\.taskId), ["claude:a"])
                XCTAssertEqual(host.asked.current.map(\.endedAt), [endedAt])
            }
        }
    }

    func testRequestsAndSystemNoticesAreNotAsked() async throws {
        let host = Host(answer: true)
        let (store, seen) = await makeStore(host)
        await store.upsert(task(.running))
        await store.upsert(task(.waitingApproval, request: PendingRequest(id: "r1", kind: .command, summary: "执行命令")))
        await store.upsert(task(.running))
        await store.upsert(task(.waitingInput, request: PendingRequest(id: "r2", kind: .input, summary: "选哪个")))
        await store.notifySystemPermission(SystemPermissionNotice(id: "n1", detectedAt: "2026-12-25T00:00:03Z", dialogText: "授权"),
                                           taskId: "claude:a", agentId: "m1")
        try await flush(store, seen)
        XCTAssertEqual(kinds(seen), [.approval, .input, .systemPermission])
        XCTAssertTrue(host.asked.current.isEmpty)
    }

    /// 正看着的先留给电脑：完成直接丢、不问；停在等下一句话的到点补推时再问，时刻仍是当初那一刻。
    func testViewedTurnsAskOnlyWhenReleased() async throws {
        let host = Host(answer: false)
        let (store, seen) = await makeStore(host)
        await store.setDesktopViewingProbe { _ in true }
        await store.setDesktopAttentionGrace(.milliseconds(80))
        await store.upsert(task(.running))
        await store.upsert(task(.completed))
        await store.upsert(task(.running))
        let endedAt = clock.current
        await store.upsert(task(.waitingInput))
        clock.withLock { $0 = $0.addingTimeInterval(30) }
        XCTAssertTrue(host.asked.current.isEmpty)
        try await eventually { !self.kinds(seen).isEmpty }
        XCTAssertEqual(kinds(seen), [.input])
        XCTAssertEqual(host.asked.current.map(\.endedAt), [endedAt])
    }

    func testAnswerAfterRepairingIsDropped() async throws {
        let host = Host(answer: false, open: false)
        let (store, seen) = await makeStore(host)
        await store.upsert(task(.running))
        await store.upsert(task(.completed))
        try await eventually { host.asked.current.count == 1 }
        await store.setAgentId("m2")
        host.gate.continuation.finish()
        try await eventually { host.answered.current == 1 }
        try await Task.sleep(for: .milliseconds(50))
        try await flush(store, seen)
        XCTAssertEqual(kinds(seen), [])
    }

    func testNobodyListeningMeansNobodyIsAsked() async throws {
        let host = Host(answer: false)
        let store = TaskStore(identity: AgentIdentity(agentId: "m1", name: "本机", appVersion: "1.0.0"))
        await store.setTurnNotificationTakeover { await host.takeover($0, $1) }
        await store.emit(.notify(Notify(taskId: "claude:a", category: .taskDone, title: "", body: "", kind: .done)))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(host.asked.current.isEmpty)
    }
}
