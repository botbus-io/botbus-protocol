import XCTest
@testable import BotBusConnectorKit
import BotBusProtocol

/// 分发器这一侧的「真的停了没有」：没确认停下就不删 worktree，并把会话 id 带回去。
final class StopAndRemovalDispatchTests: XCTestCase {
    private struct Connector: TaskConnector {
        var kind: ConnectorKind { .claude }
        var failure: ConnectorError?
        let running = Locked(true)

        func start(projectPath: String, prompt: String, images: [URL]) async throws -> ConnectorOutcome {
            if let failure { throw failure }
            return ConnectorOutcome(taskId: "s")
        }
        func followUp(taskId: String, prompt: String, images: [URL]) async throws -> ConnectorOutcome { ConnectorOutcome(taskId: taskId) }
        func approve(taskId: String, requestId: String, decision: Command.Approve.Decision) async throws -> ConnectorOutcome {
            ConnectorOutcome(taskId: taskId)
        }
        func interrupt(taskId: String) async throws -> ConnectorOutcome { ConnectorOutcome(taskId: taskId) }
        func waitUntilStopped(taskId: String, timeout: Duration) async -> Bool { !running.current }
    }

    private final class Worktrees: WorktreeManaging, @unchecked Sendable {
        let discarded = Locked<[String]>([])
        let made = ManagedWorktree(path: "/worktrees/one", repository: "/work/app", branch: "botbus/one", baseBranch: "main",
                                   baseCommit: "abc")
        func canCreate(from projectPath: String) async -> Bool { true }
        func create(from projectPath: String) async throws -> WorktreeCreation? { WorktreeCreation(workingDirectory: made.path, worktree: made) }
        func discard(_ worktree: ManagedWorktree) async { discarded.withLock { $0.append(worktree.path) } }
        func worktree(containing directory: String) async -> ManagedWorktree? { nil }
        func mergeAndRemove(_ worktree: ManagedWorktree, message: String) async throws -> WorktreeMergeOutcome { .merged }
    }

    private func makeStore() -> TaskStore {
        TaskStore(identity: AgentIdentity(agentId: "agent-1"), connectors: ConnectorRegistry(descriptors: [
            ConnectorDescriptor(kind: .claude, displayName: "Claude Code", defaultEnabled: true) {
                ConnectorProbe(available: true, status: .ok)
            },
        ]))
    }

    private func start(failing failure: ConnectorError) async -> (result: CommandResult, discarded: [String]) {
        let worktrees = Worktrees()
        let dispatcher = CommandDispatcher(store: makeStore(), connectors: [Connector(failure: failure)], worktrees: worktrees)
        let result = await dispatcher.handleLocal(
            .startTask(.init(source: .claude, projectPath: "/work/app", prompt: "做", worktree: true),
                       createdAt: ProtocolJSON.timestamp(Date()), agentId: "agent-1"))
        return (result, worktrees.discarded.current)
    }

    func testWorktreeIsKeptWhileTheAgentMayStillBeInIt() async {
        var outcome = await start(failing: ConnectorError("没能结束它", mayStillBeRunning: true, runningTaskId: "claude:s"))
        XCTAssertFalse(outcome.result.ok)
        XCTAssertEqual(outcome.result.taskId, "claude:s")
        XCTAssertEqual(outcome.discarded, [])
        outcome = await start(failing: ConnectorError("超时"))
        XCTAssertFalse(outcome.result.ok)
        XCTAssertEqual(outcome.discarded, ["/worktrees/one"], "确认停了的照旧清掉")
    }

    func testWaitUntilStoppedAsksTheOwningConnector() async {
        let connector = Connector()
        let dispatcher = CommandDispatcher(store: makeStore(), connectors: [connector])
        var stopped = await dispatcher.waitUntilStopped("claude:s", timeout: .zero)
        XCTAssertFalse(stopped)
        connector.running.withLock { $0 = false }
        stopped = await dispatcher.waitUntilStopped("claude:s", timeout: .zero)
        XCTAssertTrue(stopped)
        for unknown in ["codex:x", "不认识"] {
            stopped = await dispatcher.waitUntilStopped(unknown, timeout: .zero)
            XCTAssertTrue(stopped, "本机没有这个连接器，就没有在跑：\(unknown)")
        }
    }

    func testRemovalObserverRunsBeforeTheReceiptEveryTime() async {
        let store = makeStore()
        let dispatcher = CommandDispatcher(store: store, connectors: [])
        await store.upsert(TaskRecord(id: "claude:a", agentId: "", source: .claude, title: "a", projectPath: "/work/app",
                                      projectName: "app", status: .completed, origin: .watch, controllable: true,
                                      startedAt: "2026-12-26T01:00:00Z", updatedAt: "2026-12-26T02:00:00Z"))
        let seen = Locked<[String]>([])
        await dispatcher.setProjectRemovalObserver { path in seen.withLock { $0.append(path) } }
        for count in 1...2 {
            let result = await dispatcher.handleLocal(
                .removeProject(.init(projectPath: "/work/app"), createdAt: ProtocolJSON.timestamp(Date()), agentId: "agent-1"))
            XCTAssertTrue(result.ok, "\(result)")
            XCTAssertEqual(seen.current, Array(repeating: "/work/app", count: count))
        }
    }
}
