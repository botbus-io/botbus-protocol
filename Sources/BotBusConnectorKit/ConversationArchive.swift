import Foundation
#if canImport(os)
import os
#endif
import BotBusProtocol

/// 命令从哪一端来。只在本机流动，不进协议：`Task.origin` 分不出手机和电脑（BotBus 起的一律 `.watch`，
/// 重启后由观察者读回来又成了 `.desktop`），所以由分发器按命令的入口另记。
public enum CommandOrigin: String, Codable, Hashable, Sendable {
    /// 经 Relay 来的：手机或手表。
    case phone
    /// 电脑上的对话页，进程内直接下发。
    case desktop
}

/// 从某一端发出的一句话。agent 的记录里没有「这句是哪端发的」，桌面据此标「来自手机」。
/// 不存原文：正文的事实来源是 agent 自己的记录，这里只留一个指纹用来对上号。
public struct SentTurn: Codable, Hashable, Sendable {
    public var from: CommandOrigin
    public var sentAt: String
    public var fingerprint: String

    public init(from: CommandOrigin, text: String, sentAt: String) {
        self.from = from
        self.sentAt = sentAt
        self.fingerprint = Self.fingerprint(of: text)
    }

    /// FNV-1a 64 位。只用来认出同一句话，不是安全摘要。空白压成一个空格再算：各家记录对首尾空白、换行的处理不一样。
    public static func fingerprint(of text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.split(whereSeparator: \.isWhitespace).joined(separator: " ").utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

/// 索引里的一条 BotBus 对话。标题、项目这些是缓存：会话 7 天没动静就从 `TaskStore` 里消失，
/// 列表仍要画得出来，续聊也要知道回到哪个目录。
public struct ConversationRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: String { taskId }
    public var taskId: String
    /// 从哪一端发起。nil = 在终端或官方桌面端开的，只是在 BotBus 里接着聊过或置顶过。
    public var startedBy: CommandOrigin?
    public var firstSeenAt: String
    public var pinned: Bool
    public var lastReadAt: String?
    public var title: String?
    /// 人起的名字，优先于 `title`；nil = 用 agent 起的。只记在这里，agent 自己的记录不改。
    public var customTitle: String?
    public var projectPath: String?
    public var projectName: String?
    /// 真实的工作目录（worktree 会话是 worktree 里的那个），续聊要回到这里。
    public var workingDirectory: String?
    public var connectorId: String?
    public var updatedAt: String?
    /// 旧的在前，最多 `ConversationArchive.maxTurns` 条。
    public var turns: [SentTurn]
    /// 这条是从哪些会话一路分支来的，近的在前。会话的设定（`SessionProfile`）按它认回最早的那条。
    public var branchedFrom: [String]?

    public init(taskId: String, startedBy: CommandOrigin?, firstSeenAt: String, pinned: Bool = false,
                lastReadAt: String? = nil, turns: [SentTurn] = []) {
        self.taskId = taskId
        self.startedBy = startedBy
        self.firstSeenAt = firstSeenAt
        self.pinned = pinned
        self.lastReadAt = lastReadAt
        self.turns = turns
    }

    public var source: TaskSource? { TaskSource(taskId: taskId) }

    private static func date(_ timestamp: String) -> Date? { try? Date(timestamp, strategy: .iso8601) }

    /// 用缓存拼一条任务。不知道工作目录的拼不出来。
    public func cachedTask(status: TaskStatus) -> TaskRecord? {
        guard let source, let workingDirectory, !workingDirectory.isEmpty else { return nil }
        let name = projectName ?? (workingDirectory as NSString).lastPathComponent
        return TaskRecord(id: taskId, agentId: "", source: source, title: customTitle ?? title ?? name,
                          projectPath: workingDirectory, projectName: name, status: status, origin: .desktop,
                          controllable: true, startedAt: firstSeenAt, updatedAt: updatedAt ?? firstSeenAt,
                          connectorId: connectorId)
    }

    /// 给每条用户消息认出发送端。同一句话可能发过几遍，所以按时间依次配对、用过的不再用；
    /// 续聊会排队，落进记录的时间可能晚很多，只要求不早于发送时刻（留 `slack` 秒的误差）。对不上的不在结果里。
    public func origins(of messages: [Message], slack: TimeInterval = 5) -> [String: CommandOrigin] {
        var remaining = turns.map { (turn: $0, at: Self.date($0.sentAt)) }
        var result: [String: CommandOrigin] = [:]
        for message in messages where message.role == .user {
            guard !remaining.isEmpty else { break }
            let fingerprint = SentTurn.fingerprint(of: message.text)
            let createdAt = Self.date(message.createdAt)
            guard let index = remaining.firstIndex(where: { candidate in
                guard candidate.turn.fingerprint == fingerprint else { return false }
                guard let sent = candidate.at, let createdAt else { return false }
                return createdAt >= sent.addingTimeInterval(-slack)
            }) else { continue }
            result[message.id] = remaining.remove(at: index).turn.from
        }
        return result
    }
}

/// BotBus 对话的索引（`conversations.json`，0600）：哪些会话算 BotBus 对话、从哪端发起、置顶、已读位置、
/// 标题与项目的缓存、每句话从哪端发的。对话正文不在这里，运行状态也不在（那归 `TaskStore`）。
///
/// 第一次用时导入 `phone-tasks.json`（`PhoneTaskArchive`），老用户打开就能看到手机上聊过的。那个文件照旧由
/// `TaskStore` 维护：Mac 菜单的「手机发起的会话」还在用，回退到旧版本也不丢。
///
/// 加锁的 class 而不是 actor：`TaskStore.apply` 要同步地问「这条是不是电脑上开的」，中间不能有挂起点。
public final class ConversationArchive: @unchecked Sendable {
    public static let currentVersion = 1
    /// 置顶的不受这个上限影响。
    public static let maxRecords = 2000
    public static let maxTurns = 200
    public static let maxTitleLength = 200

    private static let log = PlatformLogger(subsystem: "io.botbus.agent", category: "conversations")

    private struct File: Codable {
        var version: Int
        var conversations: [ConversationRecord]
        /// 只管写。读走 `loadApprovals`：它坏了不能连累索引，索引坏了也不能丢了它。
        var sessionApprovals: [SessionApproval]?

        enum CodingKeys: String, CodingKey { case version, conversations, sessionApprovals }

        init(version: Int, conversations: [ConversationRecord], sessionApprovals: [SessionApproval]?) {
            self.version = version
            self.conversations = conversations
            self.sessionApprovals = sessionApprovals
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            conversations = try container.decode([ConversationRecord].self, forKey: .conversations)
        }
    }

    /// 一段对话自己定的审批方式。不放在 `ConversationRecord` 里：记录会被裁掉、被用户移除，
    /// 那时会话就悄悄退回项目的设置，可能宽得多。
    struct SessionApproval: Encodable, Hashable {
        /// 这段对话用过的全部会话 id，旧的在前（续聊会分支出新的）。
        var ids: [String]
        var mode: ApprovalMode
        var updatedAt: String

        enum CodingKeys: String, CodingKey { case ids, mode, updatedAt }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(ids, forKey: .ids)
            try container.encode(mode.rawValue, forKey: .mode)
            try container.encode(updatedAt, forKey: .updatedAt)
        }
    }
    /// 只为文件不无限长：每条一百来个字节。
    static let maxSessionApprovals = 20_000

    private let lock = NSLock()
    /// 别的本机文件放在它旁边（`ProcessLedger`）。
    let url: URL?
    private let saveDelay: TimeInterval
    private let now: @Sendable () -> Date
    private var records: [String: ConversationRecord]
    /// 每个会话 id 一份，同一段对话的几个 id 内容相同。
    private var approvals: [String: SessionApproval]
    private var saveScheduled = false
    /// 文件在、却读不出来（权限、磁盘）时为 false：不拿一份空索引把它盖掉。
    private let writable: Bool
    /// 写盘排成一队，后写的总在后面。
    private let writer = DispatchQueue(label: "io.botbus.agent.conversations")

    /// - Parameters:
    ///   - url: nil = 只在内存里（测试默认）。
    ///   - importing: 还没有索引文件时，从这份 `phone-tasks.json` 导入。
    public init(url: URL? = nil, importing legacy: URL? = nil, saveDelay: TimeInterval = 1,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.url = url
        self.saveDelay = saveDelay
        self.now = now
        let loaded = Self.load(from: url)
        self.writable = loaded.writable
        self.approvals = loaded.approvals
        if let records = loaded.records {
            self.records = records
        } else {
            // 导入的都当成已读：第一次打开不该满屏未读。
            let current = ProtocolJSON.timestamp(now())
            var imported: [String: ConversationRecord] = [:]
            // 写明类型：公开仓库的 CI 用 Swift 6.3，直接放进 for 里推不出来。
            let legacyTasks: [String: String] = legacy.map(PhoneTaskArchive.load) ?? [:]
            for (id, firstSeenAt) in legacyTasks {
                imported[id] = ConversationRecord(taskId: id, startedBy: .phone, firstSeenAt: firstSeenAt,
                                                  lastReadAt: current)
            }
            self.records = imported
            // 索引坏了被挪走，审批方式救回来了：马上写进新文件。
            if !approvals.isEmpty { change { _ in true } }
        }
    }

    // MARK: - 读

    public var all: [ConversationRecord] { lock.withLock { Array(records.values) } }

    public func record(_ taskId: String) -> ConversationRecord? { lock.withLock { records[taskId] } }

    public func isDesktopStarted(_ taskId: String) -> Bool {
        lock.withLock { records[taskId]?.startedBy == .desktop }
    }

    /// 这条会话自己的审批方式，与它各级前身的 id（近的在前）。nil = 没有记过，跟随项目。
    func sessionApproval(_ taskId: String) -> (mode: ApprovalMode, ancestors: [String])? {
        lock.withLock {
            approvals[taskId].map { ($0.mode, $0.ids.prefix { $0 != taskId }.reversed()) }
        }
    }

    // MARK: - 写

    /// `ids` 是同一段对话的会话 id，旧的在前；nil = 交还给项目。**返回之前已经落盘**：调用方接着就要跑起来，
    /// 这时崩掉，重启后也得认得它。
    func setSessionApproval(_ mode: ApprovalMode?, ids: [String]) {
        let current = ProtocolJSON.timestamp(now())
        let changed = change { [self] _ in
            let previous = ids.compactMap { approvals[$0] }
            let all = (previous.flatMap(\.ids) + ids).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            guard let mode else {
                for id in all { approvals[id] = nil }
                return !previous.isEmpty
            }
            guard previous.first?.mode != mode || previous.first?.ids != all else { return false }
            let entry = SessionApproval(ids: all, mode: mode, updatedAt: current)
            for id in all { approvals[id] = entry }
            if approvals.count > Self.maxSessionApprovals,
               let oldest = approvals.values.filter({ $0 != entry }).min(by: { $0.updatedAt < $1.updatedAt }) {
                for id in oldest.ids { approvals[id] = nil }
            }
            return true
        }
        if changed { flush() }
    }

    /// 新建（或续聊时分支出来）的会话。已经记着发起端的不改。
    public func noteStarted(_ taskId: String, by origin: CommandOrigin?) {
        mutate(taskId) { if $0.startedBy == nil { $0.startedBy = origin } }
    }

    /// 某一端发出的一句话。会话不在索引里就加进来：在 BotBus 里接着聊过，就算 BotBus 对话。
    /// 桌面上发的顺带记成已读到此刻。
    public func noteSent(_ taskId: String, text: String, from origin: CommandOrigin, at date: Date) {
        let timestamp = ProtocolJSON.timestamp(date)
        mutate(taskId) { record in
            record.turns.append(SentTurn(from: origin, text: text, sentAt: timestamp))
            if record.turns.count > Self.maxTurns { record.turns.removeFirst(record.turns.count - Self.maxTurns) }
            if origin == .desktop { record.lastReadAt = max(record.lastReadAt ?? "", timestamp) }
        }
    }

    /// Claude 在桌面会话上续聊会分支出新 session：新的那条接过旧的发起端、置顶与已读，旧的从索引里拿掉。
    public func branch(from old: String, to new: String) {
        guard old != new else { return }
        change { records in
            guard let previous = records[old] else { return false }
            var next = previous
            next.taskId = new
            next.branchedFrom = [old] + (previous.branchedFrom ?? [])
            if let existing = records[new] { next.turns += existing.turns }
            records[new] = next
            records[old] = nil
            return true
        }
    }

    /// 从任意一级前身找到分支之后现在的那条；没分支过（或不在索引里）就是它自己。
    public func current(of taskId: String) -> String {
        lock.withLock { records.values.first { $0.branchedFrom?.contains(taskId) == true }?.taskId ?? taskId }
    }

    /// 改名；nil 或空白 = 换回 agent 起的。
    public func rename(_ taskId: String, to title: String?) {
        let title = title?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        mutate(taskId) { $0.customTitle = title.isEmpty ? nil : String(title.prefix(Self.maxTitleLength)) }
    }

    public func setPinned(_ pinned: Bool, taskId: String) {
        mutate(taskId) { $0.pinned = pinned }
    }

    /// 只往后移。外部会话不为「看过」建索引：那会让它混进 BotBus 对话。
    public func markRead(_ taskId: String, upTo timestamp: String) {
        change { records in
            guard let record = records[taskId], (record.lastReadAt ?? "") < timestamp else { return false }
            records[taskId]?.lastReadAt = timestamp
            return true
        }
    }

    /// 用一条盖过章的任务刷新缓存。只管已经在索引里的，返回有没有变。
    @discardableResult
    public func refresh(from task: TaskRecord) -> Bool {
        change { records in
            guard var record = records[task.id] else { return false }
            // 盖过章的任务带的是人起的名字，不能把 agent 起的那个盖掉：改回去时还要用。
            if !task.title.isEmpty, task.title != record.customTitle { record.title = task.title }
            record.projectName = task.projectName
            if !task.projectPath.isEmpty { record.projectPath = task.projectPath }
            if !task.workingDirectory.isEmpty { record.workingDirectory = task.workingDirectory }
            record.connectorId = task.connectorId
            record.updatedAt = max(record.updatedAt ?? "", task.updatedAt)
            guard record != records[task.id] else { return false }
            records[task.id] = record
            return true
        }
    }

    public func remove(_ taskId: String) {
        change { $0.removeValue(forKey: taskId) != nil }
    }

    /// 立刻落盘（退出前）。没有没写的改动就什么都不做。
    public func flush() {
        let pending = lock.withLock { () -> Bool in
            defer { saveScheduled = false }
            return saveScheduled
        }
        writer.sync { if pending { save() } }
    }

    // MARK: - 内部

    private func mutate(_ taskId: String, _ body: (inout ConversationRecord) -> Void) {
        guard !taskId.isEmpty else { return }
        let current = ProtocolJSON.timestamp(now())
        change { records in
            var record = records[taskId] ?? ConversationRecord(taskId: taskId, startedBy: nil, firstSeenAt: current)
            body(&record)
            guard record != records[taskId] else { return false }
            records[taskId] = record
            return true
        }
    }

    @discardableResult
    private func change(_ body: (inout [String: ConversationRecord]) -> Bool) -> Bool {
        let (changed, schedule) = lock.withLock { () -> (Bool, Bool) in
            guard body(&records) else { return (false, false) }
            records = Self.trimmed(records, limit: Self.maxRecords)
            guard url != nil, writable, !saveScheduled else { return (true, false) }
            saveScheduled = true
            return (true, true)
        }
        if schedule {
            writer.asyncAfter(deadline: .now() + saveDelay) { [weak self] in
                guard let self else { return }
                let pending = self.lock.withLock { () -> Bool in
                    defer { self.saveScheduled = false }
                    return self.saveScheduled
                }
                if pending { self.save() }
            }
        }
        return changed
    }

    /// 只在 `writer` 上调。
    private func save() {
        guard let url, writable else { return }
        let (snapshot, approvals) = lock.withLock {
            (records.values.sorted { $0.taskId < $1.taskId },
             self.approvals.filter { $0.key == $0.value.ids.last }.values.sorted { $0.ids.lexicographicallyPrecedes($1.ids) })
        }
        do {
            let data = try ProtocolJSON.encoder().encode(File(version: Self.currentVersion, conversations: snapshot,
                                                                    sessionApprovals: approvals.isEmpty ? nil : approvals))
            try PrivateFile.write(data, to: url)
        } catch {
            Self.log.error("写 conversations.json 失败：\(String(describing: error), privacy: .public)")
        }
    }

    /// `records == nil` = 没有可用的索引，该从旧文件导入。内容坏了的挪到一边留着，不直接盖掉。
    private static func load(from url: URL?) -> (records: [String: ConversationRecord]?, writable: Bool,
                                                 approvals: [String: SessionApproval]) {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return (nil, true, [:]) }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            log.error("读不了 conversations.json，这次只在内存里记：\(String(describing: error), privacy: .public)")
            return (nil, false, [:])
        }
        let approvals = loadApprovals(data)
        do {
            let file = try ProtocolJSON.decoder().decode(File.self, from: data)
            return (Dictionary(file.conversations.map { ($0.taskId, $0) }) { _, last in last }, true, approvals)
        } catch {
            log.error("conversations.json 解析失败，挪到一边：\(String(describing: error), privacy: .public)")
            let broken = url.appendingPathExtension("broken")
            try? FileManager.default.removeItem(at: broken)
            do { try FileManager.default.moveItem(at: url, to: broken) } catch { return (nil, false, approvals) }
            return (nil, true, approvals)
        }
    }

    /// 知道这条会话有自己的设定、值却读不出来（坏了、比这个版本新）：按每次询问，不退回项目的设置。
    private static func loadApprovals(_ data: Data) -> [String: SessionApproval] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let saved = root["sessionApprovals"] as? [Any] else { return [:] }
        var approvals: [String: SessionApproval] = [:]
        for case let entry as [String: Any] in saved {
            let ids = (entry["ids"] as? [Any] ?? []).compactMap { $0 as? String }
            let approval = SessionApproval(ids: ids, mode: (entry["mode"] as? String).flatMap(ApprovalMode.init(rawValue:)) ?? .ask,
                                           updatedAt: entry["updatedAt"] as? String ?? "")
            for id in ids { approvals[id] = approval }
        }
        return approvals
    }

    /// 超出上限时丢最久没动静的，置顶的不丢。
    static func trimmed(_ records: [String: ConversationRecord], limit: Int) -> [String: ConversationRecord] {
        guard records.count > limit else { return records }
        let dropped = records.values.filter { !$0.pinned }
            .sorted { ($0.updatedAt ?? $0.firstSeenAt, $0.taskId) < ($1.updatedAt ?? $1.firstSeenAt, $1.taskId) }
            .prefix(records.count - limit)
        var kept = records
        for record in dropped { kept[record.taskId] = nil }
        return kept
    }
}
