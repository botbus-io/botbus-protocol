import Foundation
#if canImport(os)
import os
#endif
import BotBusProtocol

/// 读一个任务的对话记录。
///
/// **故意不挂在 `TaskConnector` 上。** 连接器是"能执行命令的后端"，而看聊天记录必须在
/// 连接器没跑的时候也能用：Codex 即使 app-server 没起来，SQLite 也照样读得到；
/// Claude 即使没装 hooks，transcript 文件也在那儿。把它绑进连接器等于让"能不能看"
/// 取决于"能不能发命令"，那是两件事。
public protocol MessageReader: Sendable {
    var kind: ConnectorKind { get }

    /// 最近 `limit` 条**对话**（用户与 Agent 的消息），加上夹在其间的工具行，**按时间升序**
    /// （最旧的在前，方便界面从上往下渲染）。取窗口的规则统一走 `TranscriptWindow.latest`。
    /// `hasMore` 表示更早的对话被截掉了。
    ///
    /// 产出的是 `TranscriptEntry` 而不是 `Message`：图片只报来源（文件路径或内嵌字节），
    /// 读字节、压缩、上传都在读取器之外做，读取器保持"只读、只解析"。
    func entries(taskId: String, limit: Int) async throws -> (entries: [TranscriptEntry], hasMore: Bool)

    /// 按 id 读这个会话的概要，**不看观察者那 7 天的窗口**：电脑上的对话一直列着，隔了多久都要能认出它、
    /// 回到原来的目录续聊。`agentId` 留空，由 `TaskStore` 盖章。默认 nil = 读不了，调用方用索引里的缓存。
    /// 会话的记录确实没有了时抛错。
    func summary(taskId: String) async throws -> TaskRecord?
}

/// 电脑上的对话页看到的一条消息：图片给的是本机来源，没有传到 Relay 的附件 id。
public struct LocalMessage: Hashable, Sendable, Identifiable {
    public var id: String { message.id }
    public var message: Message
    public var images: [ImageSource]
    /// 从哪一端发出；nil = 不知道（在终端里打的，或对不上号），界面不标。
    public var sentFrom: CommandOrigin?

    public init(message: Message, images: [ImageSource] = [], sentFrom: CommandOrigin? = nil) {
        self.message = message
        self.images = images
        self.sentFrom = sentFrom
    }
}

public struct LocalTranscriptPage: Hashable, Sendable {
    public var messages: [LocalMessage]
    public var hasMore: Bool

    public init(messages: [LocalMessage], hasMore: Bool) {
        self.messages = messages
        self.hasMore = hasMore
    }
}

public extension MessageReader {
    public func summary(taskId: String) async throws -> TaskRecord? { nil }

    /// 只要文字的调用方用这个；图片来源直接丢掉，`Message.attachments` 也不会有。
    public func messages(taskId: String, limit: Int) async throws -> (messages: [Message], hasMore: Bool) {
        let (entries, hasMore) = try await entries(taskId: taskId, limit: limit)
        return (entries.map(\.message), hasMore)
    }
}

/// 把原生 id 从协议 id（`codex:<threadId>`）里剥出来。
public func nativeTaskId(_ taskId: String, kind: ConnectorKind) throws -> String {
    let prefix = "\(kind.rawValue):"
    guard taskId.hasPrefix(prefix) else { throw ConnectorError("任务 id 不属于 \(kind.rawValue)：\(taskId)") }
    let native = String(taskId.dropFirst(prefix.count))
    guard !native.isEmpty else { throw ConnectorError("任务 id 不合法：\(taskId)") }
    return native
}

public func truncateMessage(_ text: String, limit: Int) -> String {
    let trimmed = text.trimmed
    return trimmed.count <= limit ? trimmed : String(trimmed.prefix(limit)) + "…"
}

/// 一次拉取的窗口：最近 `limit` 条对话（`role != .tool`），外加夹在它们之间、以及最旧那条之前紧挨着的工具行
/// ——那几行属于最旧那条回复所在的一轮。
///
/// 工具行不占对话名额：一轮里 Agent 常常连调几十次工具，按总条数截，40 条里剩不下几句人话。
/// 工具行另有 `TaskMessages.maxToolMessages` 的上限，超了丢**最旧**的：最近在干什么最值得看。
///
/// 经 Relay 发给手机的上限（`TaskMessages.maxMessages`）由分发器在读之前截好，不在这里截：电脑上的对话页
/// 直接读本机记录，向上翻时会要得更多。`limit` 不超过那个上限时，结果与手机看到的完全一致。
public enum TranscriptWindow {
    /// 一次最多读这么多条对话，再多界面也排不动。
    public static let maxLimit = 2000

    private static func clamped(_ limit: Int) -> Int { min(max(limit, 1), maxLimit) }

    /// 工具行的上限随窗口按比例放大，手机那一档不变。
    static func toolLimit(for limit: Int) -> Int {
        max(TaskMessages.maxToolMessages, clamped(limit) * TaskMessages.maxToolMessages / TaskMessages.maxMessages)
    }

    /// `ascending`：按时间升序的全部（或足够多的）条目。
    public static func latest(_ ascending: [TranscriptEntry], limit: Int) -> (entries: [TranscriptEntry], hasMore: Bool) {
        let limit = clamped(limit)
        var start = ascending.startIndex
        var conversation = 0
        var hasMore = false
        for index in ascending.indices.reversed() where ascending[index].message.role != .tool {
            if conversation == limit {
                start = index + 1
                hasMore = true
                break
            }
            conversation += 1
        }
        let window = ascending[start...]
        var excess = window.lazy.filter { $0.message.role == .tool }.count - toolLimit(for: limit)
        guard excess > 0 else { return (Array(window), hasMore) }
        let trimmed = window.filter { entry in
            guard entry.message.role == .tool, excess > 0 else { return true }
            excess -= 1
            return false
        }
        return (trimmed, hasMore)
    }

    /// 倒着翻页的读取器（SQL）用：手上已有的条目（新的在前）够不够凑出窗口——对话条数超过 `limit` 才算够。
    public static func isEnough(_ newestFirst: [TranscriptEntry], limit: Int) -> Bool {
        newestFirst.lazy.filter { $0.message.role != .tool }.count > clamped(limit)
    }
}

/// 工具行的正文上限：它只是一行摘要（长命令、长参数），一次拉取最多一百多行，不截会很占体积。
public let maxToolTextLength = 200

/// 五家读取器共用的收尾：工具行截断到 `maxToolTextLength`，用户与 Agent 的消息保留全文（只 trim），
/// 再判空，组成一条 entry。
///
/// 判空必须在 trim 之后，不然只有空白的正文会变成空气泡；
/// 但有图就要留——2.9 起纯图片消息（`text == ""`）也是一条对话。
///
/// Agent 回复里的文件路径（`pathCandidates`）从原文里认。只认 `.agent`：用户消息里的路径不是 Agent 产出的，
/// 工具行只有文件名摘要。放在这里是为了五家读取器一处生效，不用各自记得调用。
///
/// `extractPaths: false` 给"整份解析再截尾"的读取器（Claude、Pi）用：先不认路径，截出窗口后只给窗口里的回复补
/// ——几千条的会话不必每次拉取都把每条回复过一遍正则。其余读取器在 SQL / Gateway 那一步就只取了窗口。
public func transcriptEntry(id: String, role: Message.Role, text raw: String?, images: [ImageSource] = [],
                     createdAt: String, extractPaths: Bool = true) -> TranscriptEntry? {
    let text = role == .tool
        ? truncateMessage(raw ?? "", limit: maxToolTextLength)
        : (raw ?? "").trimmed
    guard !text.isEmpty || !images.isEmpty else { return nil }
    let paths = role == .agent && extractPaths ? TranscriptFileRefs.candidates(in: raw ?? "") : []
    return TranscriptEntry(message: Message(id: id, role: role, text: text, createdAt: createdAt), images: images,
                           pathCandidates: paths)
}

/// 给窗口里的 Agent 回复补路径候选。`rawText` 取这条回复截断前的原文（读取器从自己手上的原始数据里找，
/// 不必为此给每条 entry 留一份全文）。
public func addingPathCandidates(to window: [TranscriptEntry], rawText: (TranscriptEntry) -> String?) -> [TranscriptEntry] {
    window.map { entry in
        guard entry.message.role == .agent, let raw = rawText(entry) else { return entry }
        var filled = entry
        filled.pathCandidates = TranscriptFileRefs.candidates(in: raw)
        return filled
    }
}
