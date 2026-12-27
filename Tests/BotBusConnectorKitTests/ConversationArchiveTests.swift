import Foundation
import XCTest
@testable import BotBusConnectorKit
import BotBusProtocol

final class ConversationArchiveTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("conversations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func task(_ id: String, origin: TaskOrigin = .desktop, updatedAt: String = "2026-12-25T01:00:00Z") -> TaskRecord {
        TaskRecord(id: id, agentId: "a", source: .codex, title: "标题 \(id)", projectPath: "/p/demo", projectName: "demo",
                   status: .running, origin: origin, controllable: true, startedAt: "2026-12-25T00:00:00Z",
                   updatedAt: updatedAt)
    }

    func testSurvivesReloadAndKeepsThePermissionsTight() throws {
        let url = try directory().appendingPathComponent("conversations.json")
        let archive = ConversationArchive(url: url, saveDelay: 60)
        archive.noteStarted("codex:1", by: .desktop)
        archive.noteSent("codex:1", text: "你好", from: .desktop, at: Date(timeIntervalSince1970: 1_789_700_000))
        archive.setPinned(true, taskId: "codex:1")
        archive.refresh(from: task("codex:1"))
        archive.flush()
        // 第二次写走的是替换旧文件那条路，权限也不能放宽。
        archive.setPinned(false, taskId: "codex:1")
        archive.flush()

        let reloaded = ConversationArchive(url: url)
        XCTAssertEqual(reloaded.record("codex:1"), archive.record("codex:1"))
        XCTAssertEqual(reloaded.record("codex:1")?.title, "标题 codex:1")
        XCTAssertTrue(reloaded.isDesktopStarted("codex:1"))
        #if !os(Windows)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        #endif
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("你好"), "只记指纹，不记说了什么")
    }

    func testImportsPhoneTasksOnlyWhenThereIsNoIndexYet() throws {
        let directory = try directory()
        let phone = directory.appendingPathComponent("phone-tasks.json")
        PhoneTaskArchive.save(["codex:old": "2026-12-01T00:00:00Z"], to: phone)
        let url = directory.appendingPathComponent("conversations.json")

        let first = ConversationArchive(url: url, importing: phone)
        XCTAssertEqual(first.record("codex:old")?.startedBy, .phone)
        XCTAssertNotNil(first.record("codex:old")?.lastReadAt, "导入的都算已读")
        first.remove("codex:old")
        first.noteStarted("codex:new", by: .phone)
        first.flush()

        let second = ConversationArchive(url: url, importing: phone)
        XCTAssertNil(second.record("codex:old"), "删掉的不能因为重启又被导回来")
        XCTAssertNotNil(second.record("codex:new"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: phone.path), "旧文件照旧留着")
    }

    func testBrokenIndexIsSetAsideInsteadOfOverwritten() throws {
        let url = try directory().appendingPathComponent("conversations.json")
        try Data("not json".utf8).write(to: url)
        let archive = ConversationArchive(url: url)
        archive.noteStarted("codex:1", by: .phone)
        archive.flush()
        XCTAssertEqual(try String(contentsOf: url.appendingPathExtension("broken"), encoding: .utf8), "not json")
        XCTAssertNotNil(ConversationArchive(url: url).record("codex:1"))
    }

    func testBranchCarriesTheOldConversationOver() {
        let archive = ConversationArchive()
        archive.noteStarted("claude:old", by: .phone)
        archive.setPinned(true, taskId: "claude:old")
        archive.branch(from: "claude:old", to: "claude:new")
        XCTAssertNil(archive.record("claude:old"))
        XCTAssertEqual(archive.record("claude:new")?.startedBy, .phone)
        XCTAssertEqual(archive.record("claude:new")?.pinned, true)
    }

    func testReadingAnOutsideSessionDoesNotTurnItIntoABotBusConversation() {
        let archive = ConversationArchive()
        archive.markRead("codex:outside", upTo: "2026-12-25T00:00:00Z")
        archive.refresh(from: task("codex:outside"))
        XCTAssertTrue(archive.all.isEmpty)

        archive.noteStarted("codex:1", by: .phone)
        archive.markRead("codex:1", upTo: "2026-12-25T02:00:00Z")
        archive.markRead("codex:1", upTo: "2026-12-25T01:00:00Z")
        XCTAssertEqual(archive.record("codex:1")?.lastReadAt, "2026-12-25T02:00:00Z", "只往后移")
    }

    func testOriginsMatchRepeatedSentencesInOrder() {
        let archive = ConversationArchive()
        let base = Date(timeIntervalSince1970: 1_789_700_000)
        archive.noteSent("codex:1", text: "继续", from: .phone, at: base)
        archive.noteSent("codex:1", text: "继续", from: .desktop, at: base.addingTimeInterval(100))
        func message(_ id: String, _ offset: TimeInterval, _ text: String, _ role: Message.Role = .user) -> Message {
            Message(id: id, role: role, text: text, createdAt: ProtocolJSON.timestamp(base.addingTimeInterval(offset)))
        }
        let origins = archive.record("codex:1")!.origins(of: [
            message("terminal", -600, "继续"), message("1", 1, " 继续\n"), message("agent", 2, "继续", .agent),
            message("2", 130, "继续"), message("3", 200, "继续"),
        ])
        XCTAssertEqual(origins, ["1": .phone, "2": .desktop], "发送之前就有的、多出来的都不标")
    }

    func testTrimDropsTheOldestButNeverPinnedOnes() {
        var records: [String: ConversationRecord] = [:]
        for index in 0..<5 {
            records["t\(index)"] = ConversationRecord(taskId: "t\(index)", startedBy: .phone,
                                                      firstSeenAt: "2026-12-0\(index + 1)T00:00:00Z", pinned: index == 0)
        }
        XCTAssertEqual(Set(ConversationArchive.trimmed(records, limit: 3).keys), ["t0", "t3", "t4"])
    }

    // MARK: - TaskStore

    /// 本机订阅者各收各的，Relay 那条事件流照旧是独占的一条。
    func testLocalSubscribersDoNotTouchTheRelayStream() async throws {
        let store = makeAcpStore()
        let relay = await store.events()
        let first = await store.localChanges()
        let second = await store.localChanges()
        let record = acpRecord("my-agent", "s1")
        await store.upsert(record)
        for stream in [first, second] {
            var iterator = stream.makeAsyncIterator()
            let signal: Void? = await iterator.next()
            XCTAssertNotNil(signal)
        }
        var iterator = relay.makeAsyncIterator()
        let event = await iterator.next()
        XCTAssertEqual(event?.task?.id, record.id)
    }

    /// 连接器先以 `.watch` 写进来、命令返回后才知道是谁开的：桌面开的不能进「手机发起」。
    func testDesktopStartsAreNotCountedAsPhoneTasks() async {
        let store = makeAcpStore()
        var desktop = acpRecord("my-agent", "desktop"); desktop.origin = .watch
        var phone = acpRecord("my-agent", "phone"); phone.origin = .watch
        await store.beginDesktopStart()
        await store.upsert(desktop)
        await store.upsert(phone)
        await store.endDesktopStart([desktop.id])
        await store.upsert(desktop)
        let started = await store.phoneStartedTasks().map(\.id)
        XCTAssertEqual(started, [phone.id], "同时到的手机命令开的仍然算手机的")
    }
}

final class TurnProgressHubTests: XCTestCase {
    func testAccumulatesAndHandsOverToTheTranscript() {
        let hub = TurnProgressHub()
        hub.beginTurn("t")
        hub.append("t", item: "a", delta: "你")
        hub.append("t", item: "a", delta: "好")
        XCTAssertEqual(hub.progress(of: "t").items, [.init(id: "a", text: "你好")])
        hub.finish("t", item: "a", messageId: "m1", text: "你好。")
        hub.append("t", item: "a", delta: "迟到")
        hub.append("t", item: "b", delta: "半句")
        hub.endTurn("t")
        XCTAssertEqual(hub.progress(of: "t").items, [.init(id: "a", messageId: "m1", text: "你好。", finished: true)],
                       "写完的留着等记录，没写完的丢掉")
        hub.beginTurn("t")
        XCTAssertTrue(hub.progress(of: "t").items.isEmpty)
    }

    /// Codex 一轮中途收到新消息时，正在输出的那段作废、重新回答。
    func testANewItemReplacesAnUnfinishedOne() {
        let hub = TurnProgressHub()
        hub.append("t", item: "a", delta: "旧的半")
        hub.append("t", item: "b", delta: "新的")
        XCTAssertEqual(hub.progress(of: "t").items.map(\.id), ["b"])
    }

    func testEverySubscriberHearsChangesOfItsOwnTaskOnly() async {
        let hub = TurnProgressHub()
        let other = Locked(0)
        let first = hub.changes(of: "t"), second = hub.changes(of: "t"), unrelated = hub.changes(of: "x")
        let watcher = Task { for await _ in unrelated { other.withLock { $0 += 1 } } }
        hub.append("t", item: "a", delta: "1")
        hub.append("t", item: "a", delta: "2")
        for stream in [first, second] {
            var iterator = stream.makeAsyncIterator()
            let signal: Void? = await iterator.next()
            XCTAssertNotNil(signal)
        }
        XCTAssertEqual(hub.progress(of: "t").items.first?.text, "12", "合并投递，读到的是最新")
        XCTAssertEqual(other.current, 0)
        watcher.cancel()
    }

    func testMemoryIsBounded() {
        let hub = TurnProgressHub()
        for index in 0...TurnProgressHub.maxTasks { hub.append("t\(index)", item: "a", delta: "x") }
        XCTAssertTrue(hub.progress(of: "t0").items.isEmpty)
        XCTAssertFalse(hub.progress(of: "t1").items.isEmpty)
    }
}
