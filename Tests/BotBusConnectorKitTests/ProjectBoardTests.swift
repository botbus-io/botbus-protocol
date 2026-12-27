import XCTest
@testable import BotBusConnectorKit
import BotBusProtocol

/// 项目上的看板（协议 3.13）：怎么挂、名额怎么分、什么时候发快照，以及手机的 `teamAction`。
final class ProjectBoardTests: XCTestCase {
    private static let agentId = "agent-self-000000000"
    private let now = Date(timeIntervalSince1970: 1_789_700_000)
    private let action = Command.TeamAction.setPaused(true, projectPath: "/p/a")

    private func makeStore() -> TaskStore {
        let now = self.now
        return TaskStore(identity: AgentIdentity(agentId: Self.agentId, name: "本机", appVersion: "1.2.3"),
                         outsideProjects: OutsideProjectRule(homeDirectory: "/Users/me"), now: { now })
    }

    private func project(_ path: String, _ lastUsedAt: String) -> Project {
        Project(agentId: Self.agentId, path: path, name: URL(fileURLWithPath: path).lastPathComponent,
                lastUsedAt: lastUsedAt, pinned: false)
    }

    private func board(_ path: String, _ lastUsedAt: String = "2026-01-01T00:00:00Z",
                       name: String = "队") -> TaskStore.ProjectBoard {
        TaskStore.ProjectBoard(path: path, lastUsedAt: lastUsedAt, board: TeamBoard(name: name, enabled: true))
    }

    private func command(_ id: String = UUID().uuidString) -> Command {
        Command(id: id, createdAt: ProtocolJSON.timestamp(now), agentId: Self.agentId, kind: .teamAction, teamAction: action)
    }

    private func encoded(_ store: TaskStore) async throws -> Data {
        try ProtocolJSON.encoder().encode(await store.snapshot())
    }

    // MARK: - 挂到项目上

    func testBoardAttachesToReportedProjectsAndAddsMissingOnes() async {
        let store = makeStore()
        await store.setApprovalMode(.all, project: "/p/new")
        await store.reconcile(source: .codex, tasks: [], projects: [project("/p/a", "2026-09-18T02:00:00Z")])
        let events = await store.setProjectBoards([board("/p/a"), board("/p/new", "2026-09-18T03:00:00Z")])
        XCTAssertEqual(events.map(\.kind), [.snapshot], "只发一份")
        let projects = await store.snapshot().projects
        XCTAssertEqual(projects.map(\.path), ["/p/new", "/p/a"])
        XCTAssertEqual(projects.map(\.name), ["new", "a"])
        XCTAssertEqual(projects.map(\.lastUsedAt), ["2026-09-18T03:00:00Z", "2026-09-18T02:00:00Z"], "报过的项目时间不动")
        XCTAssertEqual(projects.map { $0.board?.name }, ["队", "队"])
        XCTAssertEqual(projects.map(\.autoApprove), [true, nil])
    }

    func testBoardsKeepTheirPlaceWhenThereAreTooManyProjects() async {
        let store = makeStore()
        let recent = (10..<50).map { project("/p/\($0)", "2026-09-18T02:00:\($0)Z") }
        await store.reconcile(source: .codex, tasks: [], projects: recent + [project("/p/old", "2025-01-01T00:00:00Z")])
        await store.setProjectBoards([board("/p/old"), board("/p/idle", "2025-02-01T00:00:00Z")])
        let projects = await store.snapshot().projects
        XCTAssertEqual(projects.count, TaskStore.maxProjects)
        XCTAssertEqual(projects.map(\.path), (22..<50).reversed().map { "/p/\($0)" } + ["/p/idle", "/p/old"],
                       "其余的按最近用过补满，顺序不变")
    }

    func testBoardsAreNeverCutEvenBeyondTheLimit() async {
        let store = makeStore()
        let paths = (10..<50).map { "/p/\($0)" }
        await store.setProjectBoards(paths.map { board($0) })
        var projects = await store.snapshot().projects
        XCTAssertEqual(projects.map(\.path), paths)
        XCTAssertTrue(projects.allSatisfy { $0.board != nil })
        await store.reconcile(source: .codex, tasks: [], projects: [project("/p/recent", "2026-09-18T02:00:00Z")])
        projects = await store.snapshot().projects
        XCTAssertEqual(projects.map(\.path), paths, "名额已经用完，没看板的一个都不多")
    }

    func testOutsideAndRemovedProjectsStayHidden() async throws {
        let store = makeStore()
        await store.setProjectBoards([board("/p/a")])
        try await store.removeProject(path: "/p/a")
        let events = await store.setProjectBoards([board("/p/a", name: "改名"), board("/Users/me")])
        XCTAssertTrue(events.isEmpty, "看不见的变化不发")
        let projects = await store.snapshot().projects
        XCTAssertTrue(projects.isEmpty)
    }

    // MARK: - 什么时候发

    func testOnlyRealChangesPublish() async {
        let store = makeStore()
        await store.reconcile(source: .codex, tasks: [], projects: [project("/p/a", "2026-09-18T02:00:00Z")])
        // 时钟不动：离上一份快照不到 60 秒，看板变了也立即发。
        var events = await store.setProjectBoards([board("/p/a")])
        XCTAssertEqual(events.count, 1)
        events = await store.setProjectBoards([board("/p/a")])
        XCTAssertTrue(events.isEmpty, "一样的内容")
        events = await store.setProjectBoards([board("/p/a", name: "改名")])
        XCTAssertEqual(events.first?.snapshot?.projects.first?.board?.name, "改名")
        events = await store.setProjectBoards([])
        XCTAssertEqual(events.count, 1)
        XCTAssertNil(events.first?.snapshot?.projects.first?.board)

        await store.setProjectBoards([board("/p/a")])
        events = await store.reconcile(source: .codex, tasks: [], projects: [project("/p/a", "2026-09-18T02:00:09Z")])
        XCTAssertFalse(events.contains { $0.kind == .snapshot }, "带着看板，只改活动时间照样节流")
    }

    func testSnapshotIsUnchangedWithoutBoards() async throws {
        let store = makeStore()
        let dispatcher = CommandDispatcher(store: store, connectors: [])
        await store.reconcile(source: .codex, tasks: [],
                              projects: (10..<50).map { project("/p/\($0)", "2026-09-18T02:00:\($0)Z") })
        let before = try await encoded(store)
        let text = String(decoding: before, as: UTF8.self)
        XCTAssertFalse(text.contains("board") || text.contains("canTeamActions"))
        await dispatcher.setTeamActions { _ in }
        let installed = try await encoded(store)
        XCTAssertEqual(installed, before, "没有看板时不多任何键")
        await store.setProjectBoards([board("/p/old")])
        await store.setProjectBoards([])
        let cleared = try await encoded(store)
        XCTAssertEqual(cleared, before)
    }

    // MARK: - teamAction

    func testCapabilityFollowsTheHandlerAndTheBoards() async {
        let store = makeStore()
        let dispatcher = CommandDispatcher(store: store, connectors: [])
        func capability() async -> Bool? { await store.snapshot().agents.first?.canTeamActions }
        await store.setProjectBoards([board("/p/a")])
        var value = await capability()
        XCTAssertNil(value)
        await dispatcher.setTeamActions { _ in }
        value = await capability()
        XCTAssertEqual(value, true)
        await dispatcher.setTeamActions(nil)
        value = await capability()
        XCTAssertNil(value)
    }

    func testTeamActionRunsOncePerCommandId() async {
        let store = makeStore()
        let dispatcher = CommandDispatcher(store: store, connectors: [])
        let refused = await dispatcher.handle(command())
        XCTAssertEqual(refused.error, "这台电脑不支持从手机操作看板")

        let received = Locked<[Command.TeamAction]>([])
        await dispatcher.setTeamActions { action in received.withLock { $0.append(action) } }
        let once = command("c1")
        let first = await dispatcher.handle(once)
        let again = await dispatcher.handle(once)
        XCTAssertTrue(first.ok, first.error ?? "")
        XCTAssertNil(first.taskId)
        XCTAssertEqual(again, first)
        XCTAssertEqual(received.current, [action])
    }

    func testTeamActionErrorsReachThePhoneAsIs() async {
        struct Refusal: LocalizedError { var errorDescription: String? { "卡片已经变了，刷新后再看" } }
        let store = makeStore()
        let dispatcher = CommandDispatcher(store: store, connectors: [])
        let inspected = Locked(false)
        await dispatcher.setSystemPermissionInspector { inspected.withLock { $0 = true }; return nil }
        await dispatcher.setTeamActions { _ in throw Refusal() }
        let result = await dispatcher.handle(command())
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.error, "卡片已经变了，刷新后再看")
        XCTAssertNil(result.taskId)
        XCTAssertNil(result.diagnosis)
        XCTAssertFalse(inspected.current)
    }

    // MARK: - 通知

    func testBoardNotificationsAreNotHeldWhileViewing() async {
        let store = makeStore()
        await store.setDesktopViewingProbe { _ in true }
        var viewed = await store.isViewedOnDesktop("claude:a")
        XCTAssertTrue(viewed)
        viewed = await store.isViewedOnDesktop("")
        XCTAssertFalse(viewed)
        let stream = await store.events()
        await store.emit(.notify(Notify(taskId: "claude:a", category: .taskInput, title: "等你", body: "", kind: .teamCard)))
        await store.setProjectBoards([board("/p/a")])
        for await event in stream {
            XCTAssertEqual(event.notify?.kind, .teamCard, "先到的应当是这条通知，没被拦下")
            break
        }
    }
}
