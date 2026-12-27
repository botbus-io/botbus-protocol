import XCTest
@testable import BotBusConnectorKit
import BotBusProtocol

/// 会话自己的审批方式落了盘：重启之后没人认得这条会话，也不退回项目的自动批准。
final class SessionApprovalPersistenceTests: XCTestCase {
    private let project = "/work/app"
    private var url: URL!

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("approvals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        url = directory.appendingPathComponent("conversations.json")
    }

    /// 每次都是一次「重启」：新的索引、新的 store、没有 provider，项目开着自动批准。
    private func restart() async -> TaskStore {
        // 写盘延迟拉到很长：测的就是不等它。
        let store = TaskStore(identity: AgentIdentity(agentId: "agent-1"),
                              conversations: ConversationArchive(url: url, saveDelay: 3600))
        await store.setApprovalMode(.all, project: project)
        return store
    }

    private func mode(_ store: TaskStore, _ id: String) async -> ApprovalMode {
        await store.approvalMode(taskId: id, workingDirectory: project)
    }

    private func edit(_ body: (inout [String: Any]) -> Void) throws {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        body(&root)
        try JSONSerialization.data(withJSONObject: root).write(to: url)
    }

    func testKnownBeforeTheTurnRunsAndAfterACrash() async {
        await restart().beginSession("claude:a", profile: SessionProfile(approvalMode: .ask))
        // 没有正常退出、没有任务记录，也没有 provider。
        let store = await restart()
        var current = await mode(store, "claude:a")
        XCTAssertEqual(current, .ask)
        await store.upsert(TaskRecord(id: "claude:a", agentId: "", source: .claude, title: "a", projectPath: project,
                                      projectName: "app", status: .running, origin: .desktop, controllable: true,
                                      startedAt: "2026-12-26T01:00:00Z", updatedAt: "2026-12-26T02:00:00Z"))
        let stamped = await store.task(id: "claude:a")
        XCTAssertNil(stamped?.autoApprove, "手机上显示的也得是它自己那一档")
        current = await mode(store, "claude:other")
        XCTAssertEqual(current, .all, "普通会话照旧跟着项目")
    }

    /// 认领会话的数据读不出来时，落盘的「全自动」先不作数；读得出来就自己恢复，落盘的那份一直没动过。
    func testUnverifiableSessionsAskUntilTheProviderRecovers() async {
        final class Provider: SessionProfileProviding {
            let profiles = Locked<[String: SessionProfile]>([:])
            let broken = Locked(true)
            let directories = Locked<[String?]>([])
            func sessionProfile(for taskId: String) async -> SessionProfile? { profiles.current[taskId] }
            func mayOwnSession(_ taskId: String, directory: String?) async -> Bool {
                directories.withLock { $0.append(directory) }
                return broken.current && taskId == "claude:a"
            }
        }
        await restart().beginSession("claude:a", profile: SessionProfile(approvalMode: .all))
        let provider = Provider()
        let store = await restart()
        await store.setSessionProfiles(provider)
        // 只有分支之前的那个 id 是它的。
        await store.continueSession("claude:b", from: "claude:a")
        for (id, path) in [("claude:b", project + "/b"), ("claude:other", project)] {
            await store.upsert(TaskRecord(id: id, agentId: "", source: .claude, title: "a", projectPath: path,
                                          projectName: "app", status: .running, origin: .desktop, controllable: true,
                                          startedAt: "2026-12-26T01:00:00Z", updatedAt: "2026-12-26T02:00:00Z"))
        }

        var current = await mode(store, "claude:b")
        XCTAssertEqual(current, .ask)
        XCTAssertEqual(provider.directories.current.last, project + "/b")
        var stamped = await store.task(id: "claude:b")
        XCTAssertNil(stamped?.autoApprove, "同步那条路也得是收紧的那一档")
        XCTAssertEqual(store.conversations?.sessionApproval("claude:b")?.mode, .all, "落盘的不改")
        await store.upsert(stamped!)
        stamped = await store.task(id: "claude:b")
        XCTAssertNil(stamped?.autoApprove)
        provider.directories.withLock { $0 = [] }
        current = await mode(store, "claude:other")
        XCTAssertEqual(current, .all, "没有自己审批方式的照旧跟着项目")
        XCTAssertEqual(provider.directories.current, [], "也不用去问")

        // 读出来了，这条确实不是它的（记录裁掉了）：落盘的照旧作数。
        provider.broken.withLock { $0 = false }
        current = await mode(store, "claude:b")
        XCTAssertEqual(current, .all)
        stamped = await store.task(id: "claude:b")
        XCTAssertEqual(stamped?.autoApprove, true)

        // 又坏了一阵（下一轮起进程时会问到），再读出来是它的：按它说的。
        provider.broken.withLock { $0 = true }
        _ = await store.sessionProfile(for: "claude:b")
        current = await mode(store, "claude:b")
        XCTAssertEqual(current, .ask)
        provider.profiles.withLock { $0["claude:a"] = SessionProfile(approvalMode: .all) }
        current = await mode(store, "claude:b")
        XCTAssertEqual(current, .all)

        // 这次运行里已经认得了，数据才坏：一样收紧、一样恢复。
        provider.profiles.withLock { $0 = [:] }
        _ = await store.sessionProfile(for: "claude:b")
        current = await mode(store, "claude:b")
        XCTAssertEqual(current, .ask)
        provider.broken.withLock { $0 = false }
        current = await mode(store, "claude:b")
        XCTAssertEqual(current, .all)
    }

    /// 刚随命令起的会话，provider 还不认得是正常的：不能因为别的数据坏了就收紧。
    func testFreshSessionsAreNotSuspected() async {
        struct Suspicious: SessionProfileProviding {
            func sessionProfile(for taskId: String) async -> SessionProfile? { nil }
            func mayOwnSession(_ taskId: String, directory: String?) async -> Bool { true }
        }
        let store = await restart()
        await store.setSessionProfiles(Suspicious())
        await store.beginSession("claude:a", profile: SessionProfile(approvalMode: .all))
        _ = await store.sessionProfile(for: "claude:a")
        let current = await mode(store, "claude:a")
        XCTAssertEqual(current, .all)
    }

    func testRemovingTheRecordDoesNotHandTheSessionBack() async {
        var store = await restart()
        await store.beginSession("claude:a", profile: SessionProfile(approvalMode: .edits))
        store.conversations?.noteStarted("claude:a", by: .desktop)
        store.conversations?.remove("claude:a")
        store.conversations?.flush()
        store = await restart()
        let current = await mode(store, "claude:a")
        XCTAssertEqual(current, .edits)
    }

    func testBranchesShareOneModeAndOnlyNilHandsItBack() async {
        var store = await restart()
        await store.beginSession("claude:a", profile: SessionProfile(approvalMode: .ask))
        await store.continueSession("claude:b", from: "claude:a")
        store = await restart()
        var current = await mode(store, "claude:b")
        XCTAssertEqual(current, .ask)
        // 按最早的那个 id 改，后来的也跟着；再重启一次也一样。
        await store.setSessionApproval(.edits, taskId: "claude:a")
        current = await mode(store, "claude:b")
        XCTAssertEqual(current, .edits)
        store = await restart()
        current = await mode(store, "claude:b")
        XCTAssertEqual(current, .edits)

        await store.setSessionApproval(nil, taskId: "claude:b")
        store = await restart()
        for id in ["claude:a", "claude:b"] {
            current = await mode(store, id)
            XCTAssertEqual(current, .all, id)
        }
    }

    func testUnreadableValuesAsk() async throws {
        await restart().beginSession("claude:a", profile: SessionProfile(approvalMode: .all))
        for value: Any in ["newer-mode", 7, NSNull()] {
            try edit { root in
                var saved = root["sessionApprovals"] as? [[String: Any]] ?? []
                saved[0]["mode"] = value
                root["sessionApprovals"] = saved
            }
            let store = await restart()
            let current = await mode(store, "claude:a")
            XCTAssertEqual(current, .ask, "\(value)")
        }
    }

    /// 索引解析不了、被挪到一边：审批方式救回来，而且写进了新文件。
    func testSurvivesABrokenIndex() async throws {
        await restart().beginSession("claude:a", profile: SessionProfile(approvalMode: .ask))
        try edit { $0["conversations"] = "坏了" }
        var store = await restart()
        store.conversations?.flush()
        store = await restart()
        let current = await mode(store, "claude:a")
        XCTAssertEqual(current, .ask)
    }

    /// provider 认得会话、却给不出审批方式：已经记下的不撤。
    func testAProviderWithoutAModeDoesNotWiden() async {
        struct Provider: SessionProfileProviding {
            func sessionProfile(for taskId: String) async -> SessionProfile? { SessionProfile(instructions: "x") }
        }
        await restart().beginSession("claude:a", profile: SessionProfile(approvalMode: .ask))
        let store = await restart()
        await store.setSessionProfiles(Provider())
        _ = await store.sessionProfile(for: "claude:a")
        let current = await mode(store, "claude:a")
        XCTAssertEqual(current, .ask)
    }
}
