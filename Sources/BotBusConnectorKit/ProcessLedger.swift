import Foundation
import BotBusProtocol

/// 本机正在跑的 agent 子进程的账：BotBus 崩了或被强退时，它们已经拿到提示词，会接着干活。
/// 起来就记，确认退出才划掉；下次启动剩在里面的就是上次留下的，由连接器认出来结束。
///
/// 只认 `PlatformProcess.Identity`（pid、内核给的启动时间、可执行文件）全对得上的：pid 会被别的进程用掉。
/// 写盘失败只记日志，不挡起会话。
public final class ProcessLedger: @unchecked Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        /// 哪个连接器起的（`ConnectorKind.rawValue`）。
        public var owner: String
        public var process: PlatformProcess.Identity
        /// 它在跑哪条会话（带前缀的任务 id）。续聊分支时有两个；还没拿到 id 时是空的。
        public var taskIds: [String]
    }

    private static let log = PlatformLogger(subsystem: "io.botbus.agent", category: "processes")

    private let url: URL?
    private let lock = NSLock()
    /// 这一次运行起的。
    private var current: [UUID: Entry] = [:]
    /// 上一次运行留下的。用到才读：那时已经拿到实例锁，不会读到另一个还在跑的 BotBus 的账。
    private var leftover: [Entry]?

    /// - Parameter url: nil = 只在内存里（测试默认），也就没有「上次留下的」。
    init(url: URL?) { self.url = url }

    /// 起来之后、给它提示词之前记。`token` 由调用方定，退出时拿它划掉。查不到身份的不记：以后也认不出来。
    public func record(_ process: Process, token: UUID, owner: ConnectorKind, taskIds: [String]) {
        change { [self] in
            guard process.isRunning, let identity = PlatformProcess.identity(of: process.processIdentifier) else { return false }
            current[token] = Entry(owner: owner.rawValue, process: identity, taskIds: taskIds)
            return true
        }
    }

    /// 可执行文件重新认一遍：脚本起的（npm 装的 `claude` 是 `env node`）要过一会儿才换成最终的那个。
    /// 拿到会话 id 了的一起补上。
    public func update(_ token: UUID, adding taskId: String? = nil) {
        change { [self] in
            guard var entry = current[token] else { return false }
            if let identity = PlatformProcess.identity(of: entry.process.pid), identity.startedAt == entry.process.startedAt {
                entry.process = identity
            }
            if let taskId, !entry.taskIds.contains(taskId) { entry.taskIds.append(taskId) }
            defer { current[token] = entry }
            return current[token] != entry
        }
    }

    /// 确认退出了。
    public func release(_ token: UUID) {
        change { [self] in current.removeValue(forKey: token) != nil }
    }

    /// 上次留下、还没处理完的。
    public func leftovers(of owner: ConnectorKind) -> [Entry] {
        lock.withLock { loaded().filter { $0.owner == owner.rawValue } }
    }

    /// 结束了，或者根本不是它。
    public func forget(_ entry: Entry) {
        change { [self] in
            let kept = loaded().filter { $0 != entry }
            defer { leftover = kept }
            return kept.count != loaded().count
        }
    }

    /// 上次留下的进程里，有没有还在跑这条会话的。
    public func hasLeftover(running taskId: String) -> Bool {
        lock.withLock { loaded().filter { $0.taskIds.contains(taskId) } }
            .contains { PlatformProcess.identity(of: $0.process.pid) == $0.process }
    }

    // MARK: - 内部（都在锁里）

    private func loaded() -> [Entry] {
        if let leftover { return leftover }
        let saved = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        leftover = saved
        return saved
    }

    private func change(_ body: () -> Bool) {
        lock.withLock {
            // 先读再写：不能把上次留下的盖掉。
            let previous = loaded()
            guard body(), let url else { return }
            let entries = (leftover ?? previous) + current.values.sorted { $0.process.pid < $1.process.pid }
            do {
                try PrivateFile.write(try JSONEncoder().encode(entries), to: url)
            } catch {
                Self.log.error("写子进程的账失败：\(String(describing: error), privacy: .public)")
            }
        }
    }
}

/// 只给本人看的本机文件（0600），整份换掉。
enum PrivateFile {
    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // 先以 0600 建好临时文件再改名：内容一刻也不以默认权限露在外面。
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        // replaceItemAt 会把旧文件的权限带过来。
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
