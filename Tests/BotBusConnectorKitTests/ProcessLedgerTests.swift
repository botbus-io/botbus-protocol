import XCTest
@testable import BotBusConnectorKit
import BotBusProtocol

#if !os(Windows)
/// 上次留下的子进程：全对得上才结束，差一项都不碰。只用测试自己起的 `sleep`。
final class ProcessLedgerTests: XCTestCase {
    private var url: URL!

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        url = directory.appendingPathComponent("agent-processes.json")
    }

    private func sleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try PlatformProcess.run(process)
        addTeardownBlock { if process.isRunning { process.terminate() } }
        return process
    }

    /// 只活在内存里的那份账等于一次崩溃：没人来得及划掉。
    private func crash(leaving process: Process, _ taskId: String = "claude:s") {
        ProcessLedger(url: url).record(process, token: UUID(), owner: .claude, taskIds: [taskId])
    }

    func testAMatchingLeftoverIsStopped() async throws {
        let process = try sleeper()
        crash(leaving: process)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let ledger = ProcessLedger(url: url)
        XCTAssertTrue(ledger.leftovers(of: .codex).isEmpty)
        XCTAssertTrue(ledger.hasLeftover(running: "claude:s"))
        let entry = try XCTUnwrap(ledger.leftovers(of: .claude).first)
        let stopped = await PlatformProcess.stop(leftover: entry.process)
        XCTAssertTrue(stopped)
        // Linux 的 Foundation 收到退出后要过一会儿才更新 isRunning。
        let exited = await eventually { !process.isRunning }
        XCTAssertTrue(exited)
        XCTAssertFalse(ledger.hasLeftover(running: "claude:s"))
        ledger.forget(entry)
        XCTAssertTrue(ProcessLedger(url: url).leftovers(of: .claude).isEmpty)
    }

    func testAnyMismatchIsLeftAlone() async throws {
        let process = try sleeper()
        let real = try XCTUnwrap(PlatformProcess.identity(of: process.processIdentifier))
        XCTAssertTrue(real.executable.hasSuffix("sleep"), real.executable)
        var otherStart = real, otherPath = real
        otherStart.startedAt += "1"
        otherPath.executable = "/usr/local/bin/claude"
        for identity in [otherStart, otherPath] {
            let done = await PlatformProcess.stop(leftover: identity, timing: .init(interrupt: .milliseconds(300)))
            XCTAssertTrue(done, "不是它就没有要停的")
            XCTAssertTrue(process.isRunning, "不是它，不能碰：\(identity)")
        }
        // 已经没有的 pid。
        process.terminate()
        process.waitUntilExit()
        XCTAssertNil(PlatformProcess.identity(of: real.pid))
        let gone = await PlatformProcess.stop(leftover: real)
        XCTAssertTrue(gone)
        // 坏文件里的怪 pid：0、1、负数、自己，一个信号都不发。
        for pid in [0, 1, -1, PlatformProcess.currentPID] {
            let done = await PlatformProcess.stop(leftover: .init(pid: pid, startedAt: "x", executable: "y"))
            XCTAssertTrue(done)
        }
    }

    func testOnlyRunningProcessesStayOnTheBooks() throws {
        let first = try sleeper(), second = try sleeper()
        crash(leaving: first, "claude:old")
        let ledger = ProcessLedger(url: url)
        let token = UUID()
        ledger.record(second, token: token, owner: .claude, taskIds: [])
        ledger.update(token, adding: "claude:new")
        XCTAssertEqual(ProcessLedger(url: url).leftovers(of: .claude).map(\.taskIds), [["claude:old"], ["claude:new"]],
                       "新的不能把上次留下的盖掉")
        XCTAssertFalse(ledger.hasLeftover(running: "claude:new"), "这一次起的不是遗留")
        ledger.release(token)
        XCTAssertEqual(ProcessLedger(url: url).leftovers(of: .claude).map(\.taskIds), [["claude:old"]])
        // 已经退出的不记。
        second.terminate()
        second.waitUntilExit()
        ledger.record(second, token: token, owner: .claude, taskIds: ["claude:new"])
        XCTAssertEqual(ProcessLedger(url: url).leftovers(of: .claude).count, 1)
    }

    /// 写不了盘、文件坏了都不出事。
    func testUnwritableAndBrokenFiles() throws {
        let process = try sleeper()
        let blocked = url.deletingLastPathComponent().appendingPathComponent("file")
        try Data().write(to: blocked)
        ProcessLedger(url: blocked.appendingPathComponent("x.json")).record(process, token: UUID(), owner: .claude, taskIds: ["claude:s"])
        try Data("坏了".utf8).write(to: url)
        XCTAssertTrue(ProcessLedger(url: url).leftovers(of: .claude).isEmpty)
        crash(leaving: process)
        XCTAssertEqual(ProcessLedger(url: url).leftovers(of: .claude).count, 1)
    }

    /// 没有索引文件的 store（单测）只在内存里；有的放在同一个目录，不会读到别处的。
    func testTheLedgerLivesNextToTheIndex() async throws {
        let process = try sleeper()
        crash(leaving: process)
        XCTAssertTrue(TaskStore(identity: AgentIdentity(agentId: "a")).processes.leftovers(of: .claude).isEmpty)
        let store = TaskStore(identity: AgentIdentity(agentId: "a"), conversations: ConversationArchive(
            url: url.deletingLastPathComponent().appendingPathComponent("conversations.json")))
        XCTAssertEqual(store.processes.leftovers(of: .claude).count, 1)
        // 连接器还没装上，也不能说停了。
        let dispatcher = CommandDispatcher(store: store, connectors: [])
        var stopped = await dispatcher.waitUntilStopped("claude:s", timeout: .zero)
        XCTAssertFalse(stopped)
        process.terminate()
        stopped = await dispatcher.waitUntilStopped("claude:s", timeout: .seconds(5))
        XCTAssertTrue(stopped)
    }
}
#endif
