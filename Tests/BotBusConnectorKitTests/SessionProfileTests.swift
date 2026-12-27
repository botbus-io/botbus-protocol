import XCTest
@testable import BotBusConnectorKit
import BotBusProtocol

/// 会话自己的设定（`SessionProfile`）在 store 与分发器里：审批方式优先于项目、竞态下不误放行、分支后跟过去、
/// 不支持的连接器明确拒绝。
final class SessionProfileTests: XCTestCase {
    private struct Profiles: SessionProfileProviding {
        let table = Locked<[String: SessionProfile]>([:])
        var gate: AsyncStream<Void>?

        func sessionProfile(for taskId: String) async -> SessionProfile? {
            let profile = table.current[taskId]
            if let gate { for await _ in gate { break } }
            return profile
        }
    }

    /// 只记下收到什么；`supports` 决定认不认会话设定。
    private final class Recorder: TaskConnector, @unchecked Sendable {
        let kind: ConnectorKind
        let supportsSessionProfile: Bool
        let started = Locked<[SessionProfile?]>([])
        let followed = Locked(0)
        let modeChanges = Locked(0)

        init(kind: ConnectorKind = .claude, supports: Bool = true) {
            self.kind = kind
            supportsSessionProfile = supports
        }

        func start(projectPath: String, prompt: String, images: [URL]) async throws -> ConnectorOutcome {
            started.withLock { $0.append(nil) }
            return ConnectorOutcome(taskId: "new")
        }

        func start(projectPath: String, prompt: String, images: [URL], selection: ModelSelection,
                   profile: SessionProfile?) async throws -> ConnectorOutcome {
            started.withLock { $0.append(profile) }
            return ConnectorOutcome(taskId: "new")
        }

        func followUp(taskId: String, prompt: String, images: [URL]) async throws -> ConnectorOutcome {
            followed.withLock { $0 += 1 }
            return ConnectorOutcome(taskId: taskId)
        }

        func approve(taskId: String, requestId: String, decision: Command.Approve.Decision) async throws -> ConnectorOutcome {
            ConnectorOutcome(taskId: taskId)
        }

        func interrupt(taskId: String) async throws -> ConnectorOutcome { ConnectorOutcome(taskId: taskId) }
        func approvalModeChanged() async { modeChanges.withLock { $0 += 1 } }
    }

    /// 只有老接口的连接器：默认实现要对会话设定报错。
    private struct Plain: TaskConnector {
        var kind: ConnectorKind { .pi }
        func start(projectPath: String, prompt: String, images: [URL]) async throws -> ConnectorOutcome {
            ConnectorOutcome(taskId: "p")
        }
        func followUp(taskId: String, prompt: String, images: [URL]) async throws -> ConnectorOutcome {
            ConnectorOutcome(taskId: taskId)
        }
        func approve(taskId: String, requestId: String, decision: Command.Approve.Decision) async throws -> ConnectorOutcome {
            ConnectorOutcome(taskId: taskId)
        }
        func interrupt(taskId: String) async throws -> ConnectorOutcome { ConnectorOutcome(taskId: taskId) }
    }

    private let project = "/work/app"

    private func makeStore(conversations: ConversationArchive? = nil) -> TaskStore {
        TaskStore(identity: AgentIdentity(agentId: "agent-1", name: "本机", appVersion: "1.0"),
                  connectors: ConnectorRegistry(descriptors: ConnectorKind.allCases.map { kind in
                      ConnectorDescriptor(kind: kind, displayName: kind.rawValue, defaultEnabled: true) {
                          ConnectorProbe(available: true, status: .ok)
                      }
                  }),
                  conversations: conversations, outsideProjects: OutsideProjectRule(homeDirectory: "/Users/me"))
    }

    private func task(_ id: String, path: String? = nil) -> TaskRecord {
        TaskRecord(id: id, agentId: "agent-1", source: .claude, title: id, projectPath: path ?? project, projectName: "app",
                   status: .running, origin: .watch, controllable: true,
                   startedAt: "2026-12-26T01:00:00Z", updatedAt: "2026-12-26T02:00:00Z")
    }

    // MARK: - 优先级

    func testOwnApprovalWinsOverTheProjectInBothDirections() async {
        let store = makeStore()
        await store.setApprovalMode(.all, project: project)
        await store.beginSession("claude:careful", profile: SessionProfile(approvalMode: .ask))
        // 还没进 store：新任务第一轮的审批就是这时候来的。
        var mode = await store.approvalMode(taskId: "claude:careful", workingDirectory: project)
        XCTAssertEqual(mode, .ask)
        await store.upsert(task("claude:careful"))
        await store.upsert(task("claude:other"))
        mode = await store.approvalMode(taskId: "claude:careful", workingDirectory: project)
        XCTAssertEqual(mode, .ask)
        var stamped = await store.task(id: "claude:careful")
        XCTAssertNil(stamped?.autoApprove, "手机上显示的要和实际放不放行一致")
        let other = await store.autoApproves(taskId: "claude:other", workingDirectory: project)
        XCTAssertTrue(other)

        await store.setApprovalMode(.ask, project: project)
        await store.setSessionApproval(.all, taskId: "claude:careful")
        stamped = await store.task(id: "claude:careful")
        XCTAssertEqual(stamped?.autoApprove, true)
        for id in ["claude:other", "claude:unknown"] {
            let leaked = await store.autoApproves(taskId: id, workingDirectory: project)
            XCTAssertFalse(leaked, id)
        }
        let projectMode = await store.approvalMode(project: project)
        XCTAssertEqual(projectMode, .ask)

        await store.setSessionApproval(.edits, taskId: "claude:careful")
        stamped = await store.task(id: "claude:careful")
        XCTAssertEqual(stamped?.autoEdit, true)
        XCTAssertNil(stamped?.autoApprove)
        await store.setSessionApproval(nil, taskId: "claude:careful")
        await store.setApprovalMode(.all, project: project)
        mode = await store.approvalMode(taskId: "claude:careful", workingDirectory: project)
        XCTAssertEqual(mode, .all, "nil = 回到项目的设置")
    }

    /// 不在项目中的会话：自己定的照样算数，盖章与判断同一个结果；没定的一律每次询问。
    func testStampMatchesTheDecisionOutsideProjects() async {
        let store = makeStore()
        let home = "/Users/me"
        for own in [ApprovalMode.all, .edits, .ask, nil] {
            let id = "claude:\(own.map { "\($0)" } ?? "none")"
            await store.beginSession(id, profile: SessionProfile(approvalMode: own))
            await store.upsert(task(id, path: home))
            let mode = await store.approvalMode(taskId: id, workingDirectory: home)
            let stamped = await store.task(id: id)
            XCTAssertEqual(stamped?.outsideProject, true)
            XCTAssertEqual(mode, own ?? .ask)
            XCTAssertEqual(stamped?.autoApprove, mode == .all ? true : nil, id)
            XCTAssertEqual(stamped?.autoEdit, mode == .edits ? true : nil, id)
        }
    }

    /// 重启之后 store 什么都不记得：第一次审批要去问 provider，不能按项目放行。
    func testUnknownSessionIsLookedUpBeforeFallingBackToTheProject() async {
        let store = makeStore()
        await store.setApprovalMode(.all, project: project)
        let profiles = Profiles()
        profiles.table.withLock { $0["claude:m"] = SessionProfile(instructions: "x", approvalMode: .ask) }
        await store.setSessionProfiles(profiles)
        let member = await store.autoApproves(taskId: "claude:m", workingDirectory: project)
        XCTAssertFalse(member)
        let ordinary = await store.autoApproves(taskId: "claude:o", workingDirectory: project)
        XCTAssertTrue(ordinary)

        // provider 忽然答不上来，记下的不撤。
        profiles.table.withLock { $0.removeAll() }
        let profile = await store.sessionProfile(for: "claude:m")
        XCTAssertNil(profile)
        let still = await store.autoApproves(taskId: "claude:m", workingDirectory: project)
        XCTAssertFalse(still)
    }

    /// 起会话时的那份一直用到 provider 认得它为止。
    func testStartProfileServesUntilTheProviderKnowsTheSession() async {
        let store = makeStore()
        let profiles = Profiles()
        await store.setSessionProfiles(profiles)
        await store.beginSession("claude:m", profile: SessionProfile(instructions: "新建时"))
        var profile = await store.sessionProfile(for: "claude:m")
        XCTAssertEqual(profile?.instructions, "新建时")
        profiles.table.withLock { $0["claude:m"] = SessionProfile(instructions: "后来") }
        profile = await store.sessionProfile(for: "claude:m")
        XCTAssertEqual(profile?.instructions, "后来")
    }

    /// 等 provider 时放权被收紧：它手里那份是收紧之前拼的，不能盖回去。
    func testStaleProviderAnswerDoesNotUndoAChange() async {
        let store = makeStore()
        let (gate, open) = AsyncStream<Void>.makeStream()
        var profiles = Profiles()
        profiles.gate = gate
        profiles.table.withLock { $0["claude:m"] = SessionProfile(approvalMode: .all) }
        await store.setSessionProfiles(profiles)
        let lookup = Task { await store.sessionProfile(for: "claude:m") }
        try? await Task.sleep(for: .milliseconds(50))
        await store.setSessionApproval(.ask, taskId: "claude:m")
        open.yield()
        _ = await lookup.value
        let mode = await store.sessionApproval(taskId: "claude:m")
        XCTAssertEqual(mode, .ask)
    }

    // MARK: - 分支

    func testBranchKeepsTheProfileAndSurvivesARestart() async {
        let archive = ConversationArchive()
        archive.noteSent("claude:a", text: "x", from: .desktop, at: Date())
        var store = makeStore(conversations: archive)
        await store.setApprovalMode(.all, project: project)
        await store.beginSession("claude:a", profile: SessionProfile(approvalMode: .ask))
        await store.continueSession("claude:b", from: "claude:a")
        await store.continueSession("claude:c", from: "claude:b")
        var allowed = await store.autoApproves(taskId: "claude:c", workingDirectory: project)
        XCTAssertFalse(allowed)
        // 用旧 id 改，新的那条也跟着变。
        await store.setSessionApproval(.edits, taskId: "claude:a")
        let mode = await store.sessionApproval(taskId: "claude:c")
        XCTAssertEqual(mode, .edits)
        for id in ["claude:a", "claude:b", "claude:c"] { XCTAssertEqual(archive.current(of: id), "claude:c") }
        XCTAssertEqual(archive.current(of: "claude:zzz"), "claude:zzz")

        // 重启：只剩索引，provider 也只认得最早的 id。
        store = makeStore(conversations: archive)
        await store.setApprovalMode(.all, project: project)
        let profiles = Profiles()
        profiles.table.withLock { $0["claude:a"] = SessionProfile(instructions: "角色", approvalMode: .ask) }
        await store.setSessionProfiles(profiles)
        allowed = await store.autoApproves(taskId: "claude:c", workingDirectory: project)
        XCTAssertFalse(allowed)
        let profile = await store.sessionProfile(for: "claude:c")
        XCTAssertEqual(profile?.instructions, "角色")
    }

    // MARK: - 分发器

    private func start(_ source: TaskSource) -> Command {
        Command(id: UUID().uuidString, createdAt: ProtocolJSON.timestamp(), agentId: "", kind: .startTask,
                startTask: .init(source: source, projectPath: project, prompt: "做"))
    }

    func testProfileReachesTheConnectorAndUnsupportedOnesRefuse() async throws {
        let store = makeStore()
        let claude = Recorder()
        let pi = Recorder(kind: .pi, supports: false)
        let dispatcher = CommandDispatcher(store: store, connectors: [claude, pi])
        let profile = SessionProfile(instructions: "你是策划")
        let accepted = await dispatcher.handleLocal(start(.claude), profile: profile)
        XCTAssertTrue(accepted.ok, accepted.error ?? "")
        XCTAssertEqual(claude.started.current, [profile])

        let refused = await dispatcher.handleLocal(start(.pi), profile: profile)
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.error, "这个 agent 不支持会话设定")
        XCTAssertTrue(pi.started.current.isEmpty, "连接器被叫到之前就拒掉")

        do {
            _ = try await Plain().start(projectPath: project, prompt: "做", images: [], selection: ModelSelection(),
                                        profile: profile)
            XCTFail("默认实现不能悄悄丢掉设定")
        } catch let error as ConnectorError {
            XCTAssertEqual(error.message, "这个 agent 不支持会话设定")
        }
    }

    /// 在这样的会话里换审批方式：改项目会漏给别的对话，对它自己又不生效，只能拒绝；和现在一样的照常发。
    func testFollowUpCannotChangeTheProjectFromASessionWithItsOwnMode() async {
        let store = makeStore()
        let claude = Recorder()
        let dispatcher = CommandDispatcher(store: store, connectors: [claude])
        await store.beginSession("claude:m", profile: SessionProfile(approvalMode: .ask))
        await store.upsert(task("claude:m"))
        func followUp(_ autoApprove: Bool) -> Command {
            Command(id: UUID().uuidString, createdAt: ProtocolJSON.timestamp(), agentId: "", kind: .followUp,
                    followUp: .init(taskId: "claude:m", prompt: "继续", autoApprove: autoApprove))
        }
        let refused = await dispatcher.handleLocal(followUp(true))
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(claude.followed.current, 0)
        let modes = await store.approvalModes
        XCTAssertTrue(modes.isEmpty)
        let same = await dispatcher.handleLocal(followUp(false))
        XCTAssertTrue(same.ok, same.error ?? "")
        XCTAssertEqual(claude.followed.current, 1)
    }

    /// 不在项目中、自己是自动批准的会话：手机续聊带回同一档，照常续，不落到任何项目上。
    func testFollowUpOutsideProjectsAcceptsTheSessionsOwnMode() async {
        let store = makeStore()
        let claude = Recorder()
        let dispatcher = CommandDispatcher(store: store, connectors: [claude])
        await store.beginSession("claude:m", profile: SessionProfile(approvalMode: .all))
        await store.upsert(task("claude:m", path: "/Users/me"))
        let result = await dispatcher.handleLocal(
            Command(id: UUID().uuidString, createdAt: ProtocolJSON.timestamp(), agentId: "", kind: .followUp,
                    followUp: .init(taskId: "claude:m", prompt: "继续", autoApprove: true)))
        XCTAssertTrue(result.ok, result.error ?? "")
        let modes = await store.approvalModes
        XCTAssertTrue(modes.isEmpty)
    }

    func testChangingASessionTellsTheConnectors() async {
        let store = makeStore()
        let claude = Recorder()
        let dispatcher = CommandDispatcher(store: store, connectors: [claude])
        _ = await dispatcher.handleLocal(start(.claude), profile: SessionProfile(approvalMode: .edits))
        await store.setSessionApproval(.ask, taskId: "claude:new")
        XCTAssertEqual(claude.modeChanges.current, 1, "返回时正在跑的那一轮已经收到")
    }
}
