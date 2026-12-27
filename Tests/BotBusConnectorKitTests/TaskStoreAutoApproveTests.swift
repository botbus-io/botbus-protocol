import XCTest
@testable import BotBusConnectorKit
import BotBusProtocol

/// 协议 3.3 项目级自动批准：TaskStore 的持久化、盖章（任务与项目）、快照补发与给连接器的查询。
final class TaskStoreAutoApproveTests: XCTestCase {
    private static let agentId = "agent-self-000000000"

    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("auto-approve-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: sandbox)
    }

    // MARK: - 夹具

    private func makeStore(autoApproveURL: URL? = nil, defaultApproval: ApprovalMode = .ask) -> TaskStore {
        TaskStore(identity: AgentIdentity(agentId: Self.agentId, name: "本机", appVersion: "1.2.3"),
                  connectors: ConnectorRegistry(descriptors: ConnectorKind.allCases.map { kind in
                      ConnectorDescriptor(kind: kind, displayName: kind.rawValue, defaultEnabled: true) {
                          ConnectorProbe(available: true, status: .ok)
                      }
                  }),
                  autoApproveURL: autoApproveURL, defaultApproval: defaultApproval,
                  outsideProjects: OutsideProjectRule(homeDirectory: "/Users/me"))
    }

    private func task(_ id: String, path: String, source: TaskSource = .claude) -> TaskRecord {
        TaskRecord(id: "\(source.rawValue):\(id)", agentId: Self.agentId, source: source, title: id,
                   projectPath: path, projectName: URL(fileURLWithPath: path).lastPathComponent,
                   status: .running, origin: .desktop, controllable: true,
                   startedAt: "2026-09-18T01:00:00Z", updatedAt: "2026-09-18T02:00:00Z")
    }

    private func project(_ path: String) -> Project {
        Project(agentId: Self.agentId, path: path, name: URL(fileURLWithPath: path).lastPathComponent,
                lastUsedAt: "2026-09-18T02:00:00Z", pinned: false)
    }

    // MARK: - 协议 3.12：自动修改文件、以后都允许、BotBus 对话

    func testEditsAreStampedOnTasksAndProjectsAndExcludeAutoApprove() async {
        let store = makeStore()
        await store.reconcile(source: .codex, tasks: [task("a", path: "/work/app", source: .codex)],
                              projects: [project("/work/app"), project("/work/other")])
        await store.setApprovalMode(.edits, project: "/work/app")
        var snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.tasks.map(\.autoEdit), [true])
        XCTAssertEqual(snapshot.projects.first { $0.path == "/work/app" }?.autoEdit, true)
        XCTAssertNil(snapshot.projects.first { $0.path == "/work/other" }?.autoEdit)

        await store.setApprovalMode(.all, project: "/work/app")
        snapshot = await store.snapshot()
        XCTAssertNil(snapshot.tasks[0].autoEdit)
        XCTAssertEqual(snapshot.tasks[0].autoApprove, true)
    }

    func testGrantIsReportedWithTheRequestItBelongsTo() async {
        let store = makeStore()
        await store.setApprovalGrant(.rules(["Bash(npm test:*)"]), requestId: "r1")
        var waiting = task("a", path: "/work/app")
        waiting.status = .waitingApproval
        waiting.pendingRequest = PendingRequest(id: "r1", kind: .command, summary: "Bash")
        await store.upsert(waiting)
        var stored = await store.task(id: waiting.id)
        XCTAssertEqual(stored?.pendingRequest?.alwaysAllow, AlwaysAllow(kind: .rules, items: ["Bash(npm test:*)"]))

        // 自带范围选项的已经让人选了；换了一条请求也不能沿用上一条的范围。
        waiting.pendingRequest?.questions = [PendingQuestion(id: "scope", question: "", options: [.init(label: "只这一次")])]
        await store.upsert(waiting)
        stored = await store.task(id: waiting.id)
        XCTAssertNil(stored?.pendingRequest?.alwaysAllow)
        waiting.pendingRequest = PendingRequest(id: "r2", kind: .command, summary: "Bash")
        await store.upsert(waiting)
        stored = await store.task(id: waiting.id)
        XCTAssertNil(stored?.pendingRequest?.alwaysAllow)
    }

    /// 写不全的范围不给手机：只看到一半就点「以后都允许」等于不知道放开了什么。
    func testScopeThatDoesNotFitIsNotReported() {
        XCTAssertNil(ApprovalGrant.rules([]).wire)
        XCTAssertNil(ApprovalGrant.rules((0...AlwaysAllow.maxItems).map { "Bash(\($0))" }).wire)
        XCTAssertNil(ApprovalGrant.commandPrefix([String(repeating: "x", count: AlwaysAllow.maxItemsLength + 1)]).wire)
        XCTAssertEqual(ApprovalGrant.conversation.wire, AlwaysAllow(kind: .conversation))
    }

    func testConversationFlagFollowsTheIndex() async {
        let archive = ConversationArchive()
        let store = TaskStore(identity: AgentIdentity(agentId: Self.agentId, name: "本机", appVersion: "1.2.3"),
                              connectors: ConnectorRegistry(descriptors: ConnectorKind.allCases.map { kind in
                                  ConnectorDescriptor(kind: kind, displayName: kind.rawValue, defaultEnabled: true) {
                                      ConnectorProbe(available: true, status: .ok)
                                  }
                              }), conversations: archive, outsideProjects: OutsideProjectRule(homeDirectory: "/Users/me"))
        let external = task("a", path: "/work/app")
        await store.upsert(external)
        var stored = await store.task(id: external.id)
        XCTAssertNil(stored?.conversation, "终端里开的不是 BotBus 对话")

        archive.noteSent(external.id, text: "接着做", from: .phone, at: Date())
        await store.conversationIndexChanged([external.id])
        stored = await store.task(id: external.id)
        XCTAssertEqual(stored?.conversation, true, "在 BotBus 里续聊过就算")

        archive.remove(external.id)
        await store.conversationIndexChanged([external.id])
        stored = await store.task(id: external.id)
        XCTAssertNil(stored?.conversation)
    }

    // MARK: - 盖章

    func testTasksAndProjectsAreStampedOnlyWhileEnabled() async {
        let store = makeStore()
        await store.reconcile(source: .codex, tasks: [task("a", path: "/work/app", source: .codex),
                                                      task("b", path: "/work/other", source: .codex)],
                              projects: [project("/work/app"), project("/work/other")])

        var snapshot = await store.snapshot()
        XCTAssertTrue(snapshot.tasks.allSatisfy { $0.autoApprove == nil })
        XCTAssertTrue(snapshot.projects.allSatisfy { $0.autoApprove == nil })

        let events = await store.setAutoApprove(true, project: "/work/app")
        // 项目只随快照更新：打开时补一份全量快照，任务上的标记也在里面。
        XCTAssertEqual(events.map(\.kind), [.snapshot])
        snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.tasks.first { $0.id == "codex:a" }?.autoApprove, true)
        XCTAssertNil(snapshot.tasks.first { $0.id == "codex:b" }?.autoApprove)
        XCTAssertEqual(snapshot.projects.first { $0.path == "/work/app" }?.autoApprove, true)
        XCTAssertNil(snapshot.projects.first { $0.path == "/work/other" }?.autoApprove)

        // 连接器之后的 upsert 不带这个字段，照样盖上。
        var again = task("a", path: "/work/app", source: .codex)
        again.lastMessage = "进展"
        let updated = await store.upsert(again)
        XCTAssertEqual(updated.first?.task?.autoApprove, true)

        // 值没变：什么都不发。
        let unchanged = await store.setAutoApprove(true, project: "/work/app")
        XCTAssertTrue(unchanged.isEmpty)

        let off = await store.setAutoApprove(false, project: "/work/app")
        XCTAssertEqual(off.map(\.kind), [.snapshot])
        snapshot = await store.snapshot()
        XCTAssertTrue(snapshot.tasks.allSatisfy { $0.autoApprove == nil })
        XCTAssertTrue(snapshot.projects.allSatisfy { $0.autoApprove == nil })
    }

    func testWorktreeSessionFollowsItsMainRepository() async {
        let store = makeStore()
        let worktree = "/work/app/.claude/worktrees/feature-x"
        await store.upsert(task("w", path: worktree))
        await store.setAutoApprove(true, project: "/work/app")

        let stamped = await store.task(id: "claude:w")
        XCTAssertEqual(stamped?.projectPath, "/work/app")
        XCTAssertEqual(stamped?.autoApprove, true)
        // 还没进 store 的新会话（第一轮）按工作目录归到主仓库再查。
        let fresh = await store.autoApproves(taskId: "claude:new", workingDirectory: "/work/app/.claude/worktrees/other")
        XCTAssertTrue(fresh)
        let project = await store.autoApproveProject(forWorkingDirectory: worktree)
        XCTAssertEqual(project, "/work/app")
    }

    /// 子目录项目（协议 3.4 的 worktree 会话）：手机选 `/work/app/web` 开的会话跑在 `<wt>/web`，
    /// 归回 `/work/app/web`——设置记在哪个项目，查的时候也得是这个项目，不能漂到主仓库根上。
    func testWorktreeSessionInSubdirectoryProjectMatchesThePickedProject() async {
        let store = makeStore()
        await store.setAutoApprove(true, project: "/work/app/web")
        let cwd = "/work/app/.claude/worktrees/a1b2c3/web"

        let fresh = await store.autoApproves(taskId: "claude:new", workingDirectory: cwd)
        XCTAssertTrue(fresh, "第一轮还没进 store，按工作目录归项目也要对上")
        let project = await store.autoApproveProject(forWorkingDirectory: cwd)
        XCTAssertEqual(project, "/work/app/web")

        await store.upsert(task("sub", path: cwd))
        let stamped = await store.task(id: "claude:sub")
        XCTAssertEqual(stamped?.projectPath, "/work/app/web")
        XCTAssertEqual(stamped?.worktreePath, cwd)
        XCTAssertEqual(stamped?.autoApprove, true)
        // 主仓库根上的设置不外溢到子目录项目。
        await store.setAutoApprove(false, project: "/work/app/web")
        await store.setAutoApprove(true, project: "/work/app")
        let rootOnly = await store.task(id: "claude:sub")
        XCTAssertNil(rootOnly?.autoApprove)
    }

    func testOutsideProjectNeverCarriesAutoApprove() async {
        let store = makeStore()
        await store.upsert(task("home", path: "/Users/me"))
        // 就算设置里有这条路径（旧文件、手改），不在项目中的任务也不带。
        await store.setAutoApprove(true, project: "/Users/me")

        let stamped = await store.task(id: "claude:home")
        XCTAssertEqual(stamped?.outsideProject, true)
        XCTAssertNil(stamped?.autoApprove)
        let asked = await store.autoApproves(taskId: "claude:home", workingDirectory: "/Users/me")
        XCTAssertFalse(asked)
        let unknown = await store.autoApproves(taskId: "claude:nobody", workingDirectory: "/Users/me")
        XCTAssertFalse(unknown)
        let project = await store.autoApproveProject(forWorkingDirectory: "")
        XCTAssertNil(project)
    }

    func testTaskLookupWinsOverWorkingDirectory() async {
        let store = makeStore()
        await store.upsert(task("a", path: "/work/app"))
        await store.setAutoApprove(true, project: "/work/other")

        // store 里有这条任务就按它的项目判，不看调用方给的目录。
        let byTask = await store.autoApproves(taskId: "claude:a", workingDirectory: "/work/other")
        XCTAssertFalse(byTask)
        let byPath = await store.autoApproves(taskId: "claude:missing", workingDirectory: "/work/other")
        XCTAssertTrue(byPath)
    }

    // MARK: - 只自动改文件（电脑上选的）

    func testEditsModeIsNotReportedAsAutoApprove() async {
        let store = makeStore()
        await store.setApprovalMode(.edits, project: "/work/app")
        await store.upsert(task("a", path: "/work/app"))
        let stamped = await store.task(id: "claude:a")
        XCTAssertNil(stamped?.autoApprove, "手机上不能看成全都自动批准")
        let approves = await store.autoApproves(taskId: "claude:a", workingDirectory: "/work/app")
        XCTAssertFalse(approves)
        let modes = await store.approvalModes
        XCTAssertEqual(modes, ["/work/app": .edits])
        let mode = await store.approvalMode(forWorkingDirectory: "/work/app")
        XCTAssertEqual(mode, .edits)
        let outside = await store.approvalMode(forWorkingDirectory: "")
        XCTAssertEqual(outside, .ask)
    }

    func testModesReplaceEachOtherAndSurviveRestart() async {
        let url = sandbox.appendingPathComponent("auto-approve.json")
        let first = makeStore(autoApproveURL: url)
        await first.setApprovalMode(.edits, project: "/work/app")
        await first.setAutoApprove(true, project: "/work/app")
        await first.setApprovalMode(.edits, project: "/work/b")
        let modes = await first.approvalModes
        XCTAssertEqual(modes, ["/work/app": .all, "/work/b": .edits])
        let second = makeStore(autoApproveURL: url)
        let restored = await second.approvalModes
        XCTAssertEqual(restored, modes)
        // 手机上改回「逐条确认」：不会退到「只自动改文件」。
        await second.setAutoApprove(false, project: "/work/app")
        let mode = await second.approvalMode(project: "/work/app")
        XCTAssertEqual(mode, .ask)
    }

    func testGrantsAreKeptPerRequest() async {
        let store = makeStore()
        await store.setApprovalGrant(.rules(["Bash(ls)"]), requestId: "a")
        await store.setApprovalGrant(.edits, requestId: "b")
        await store.setApprovalGrant(nil, requestId: "a")
        let a = await store.approvalGrant(requestId: "a"), b = await store.approvalGrant(requestId: "b")
        XCTAssertNil(a)
        XCTAssertEqual(b, .edits)
    }

    // MARK: - 持久化

    func testSettingSurvivesRestart() async throws {
        let url = sandbox.appendingPathComponent("auto-approve.json")
        let first = makeStore(autoApproveURL: url)
        await first.setAutoApprove(true, project: "/work/app")
        await first.setAutoApprove(true, project: "/work/b")
        await first.setAutoApprove(false, project: "/work/b")
        // 改了立刻落盘，不等退出。
        XCTAssertEqual(AutoApproveArchive.load(from: url), ["/work/app"])

        let second = makeStore(autoApproveURL: url)
        let enabled = await second.isAutoApproveEnabled(project: "/work/app")
        XCTAssertTrue(enabled)
        await second.upsert(task("a", path: "/work/app"))
        let stamped = await second.task(id: "claude:a")
        XCTAssertEqual(stamped?.autoApprove, true)
    }

    // MARK: - 默认最高权限（`defaultApproval: .all`）

    /// 没选过的项目与「不在项目中」都放行并如实报给手机；选过「每次询问」的重启后还是每次询问。
    func testDefaultAllCoversEverythingButExplicitChoices() async throws {
        let url = sandbox.appendingPathComponent("auto-approve.json")
        // 旧文件：开过自动批准的与默认一样，「自动修改文件」照旧。
        try Data(#"{"version":1,"projects":["/work/old"],"edits":["/work/edits"]}"#.utf8).write(to: url)
        let first = makeStore(autoApproveURL: url, defaultApproval: .all)
        await first.reconcile(source: .codex, tasks: [task("a", path: "/work/app", source: .codex), task("h", path: "/Users/me", source: .codex)],
                              projects: [project("/work/app")])
        let snapshot = await first.snapshot()
        XCTAssertEqual(snapshot.tasks.map(\.autoApprove), [true, true])
        XCTAssertEqual(snapshot.projects.map(\.autoApprove), [true])
        await first.setApprovalMode(.ask, project: "/work/app")

        let second = makeStore(autoApproveURL: url, defaultApproval: .all)
        for (path, expected) in [("/work/app", ApprovalMode.ask), ("/work/edits", .edits), ("/work/old", .all), ("/work/new", .all), ("/Users/me", .all)] {
            let mode = await second.approvalMode(forWorkingDirectory: path)
            XCTAssertEqual(mode, expected, path)
        }
        let modes = await second.approvalModes
        XCTAssertEqual(modes, ["/work/app": .ask, "/work/edits": .edits])
        await second.setApprovalMode(.all, project: "/work/app")
        XCTAssertEqual(AutoApproveArchive.loadAsks(from: url), [])
    }

    /// 读不出谁选过「每次询问」：不能当成都没选过，那会替人放开。
    func testUnreadableFileFallsBackToAsking() async throws {
        let url = sandbox.appendingPathComponent("auto-approve.json")
        try Data("{不是 JSON".utf8).write(to: url)
        let store = makeStore(autoApproveURL: url, defaultApproval: .all)
        XCTAssertEqual(store.defaultApproval, .ask)
        let mode = await store.approvalMode(forWorkingDirectory: "/work/app")
        XCTAssertEqual(mode, .ask)
    }

    func testCorruptOrMissingFileMeansNothingEnabled() async throws {
        let url = sandbox.appendingPathComponent("auto-approve.json")
        XCTAssertEqual(AutoApproveArchive.load(from: url), [])
        try Data("{不是 JSON".utf8).write(to: url)
        let store = makeStore(autoApproveURL: url)
        let enabled = await store.isAutoApproveEnabled(project: "/work/app")
        XCTAssertFalse(enabled)
    }
}
