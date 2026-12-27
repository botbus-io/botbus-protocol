import Foundation
import BotBusProtocol

/// 一轮进行中、还没进 agent 记录的文字。只在本机流动、只在内存里，不进协议也不落盘。
public struct TurnProgress: Hashable, Sendable {
    public struct Item: Hashable, Sendable, Identifiable {
        /// 这段输出在流里的 id。
        public var id: String
        /// 写进记录之后的消息 id（`Message.id`）。Codex 两边是同一个；Claude 整段完成时才知道。
        /// 记录里出现了它，这一段就该让位给记录里的那条。
        public var messageId: String?
        public var text: String
        public var finished: Bool

        public init(id: String, messageId: String? = nil, text: String, finished: Bool = false) {
            self.id = id
            self.messageId = messageId
            self.text = text
            self.finished = finished
        }
    }

    public var items: [Item]

    public init(items: [Item] = []) { self.items = items }
}

/// 逐字输出的集散处。连接器写、桌面对话页读；没人读也照记，中途打开对话能接上已经输出的部分。
///
/// 加锁的 class：增量在读管道的线程上到达，必须按到达顺序同步记下，不能每个增量各起一个 `Task`。
public final class TurnProgressHub: @unchecked Sendable {
    /// 一段文字最多留这么多字节，防一个停不下来的输出吃光内存。整段完成后以记录为准，不受影响。
    public static let maxItemBytes = 1 << 20
    static let maxItems = 100
    static let maxTasks = 64

    private let lock = NSLock()
    private var progress: [String: TurnProgress] = [:]
    /// 最近写过的在后，超过 `maxTasks` 时从头淘汰。
    private var recency: [String] = []
    private var subscribers: [String: [UUID: AsyncStream<Void>.Continuation]] = [:]

    public init() {}

    public func progress(of taskId: String) -> TurnProgress {
        lock.withLock { progress[taskId] ?? TurnProgress() }
    }

    /// 「有变化」的信号，合并投递：慢的读者只会少收信号，读到的总是最新。可以有任意多个订阅者。
    public func changes(of taskId: String) -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            lock.withLock { subscribers[taskId, default: [:]][id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock {
                    self.subscribers[taskId]?[id] = nil
                    if self.subscribers[taskId]?.isEmpty == true { self.subscribers[taskId] = nil }
                }
            }
        }
    }

    /// 新的一轮开始：上一轮留下的都不要了。
    public func beginTurn(_ taskId: String) {
        change(taskId) { $0.items.removeAll() }
    }

    /// 一轮结束：没写完的丢掉（中断时那半句不会进记录），写完的留到记录里出现同一条——
    /// 记录落盘可能比「结束」晚一点，这时就拿掉，屏幕上会闪一下。
    public func endTurn(_ taskId: String) {
        change(taskId) { $0.items.removeAll { !$0.finished } }
    }

    public func append(_ taskId: String, item id: String, delta: String, messageId: String? = nil) {
        guard !delta.isEmpty else { return }
        change(taskId) { progress in
            if let index = progress.items.lastIndex(where: { $0.id == id }) {
                guard !progress.items[index].finished,
                      progress.items[index].text.utf8.count < Self.maxItemBytes else { return }
                progress.items[index].text += delta
            } else {
                // 换了一段而上一段没有完成：它被作废了（Codex 一轮中途收到新消息会重新回答），不会进记录。
                progress.items.removeAll { !$0.finished }
                progress.items.append(TurnProgress.Item(id: id, messageId: messageId, text: delta))
                if progress.items.count > Self.maxItems { progress.items.removeFirst() }
            }
        }
    }

    /// 一段完成。没收到过增量的也记：文字已经有了，记录可能还没落盘。
    public func finish(_ taskId: String, item id: String, messageId: String?, text: String) {
        change(taskId) { progress in
            let done = TurnProgress.Item(id: id, messageId: messageId, text: text, finished: true)
            if let index = progress.items.lastIndex(where: { $0.id == id }) {
                progress.items[index] = done
            } else {
                progress.items.append(done)
                if progress.items.count > Self.maxItems { progress.items.removeFirst() }
            }
        }
    }

    private func change(_ taskId: String, _ body: (inout TurnProgress) -> Void) {
        let waiting = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
            var next = progress[taskId] ?? TurnProgress()
            let before = next
            body(&next)
            guard next != before else { return [] }
            if next.items.isEmpty {
                progress[taskId] = nil
                recency.removeAll { $0 == taskId }
            } else {
                progress[taskId] = next
                if recency.last != taskId {
                    recency.removeAll { $0 == taskId }
                    recency.append(taskId)
                    if recency.count > Self.maxTasks { progress[recency.removeFirst()] = nil }
                }
            }
            return subscribers[taskId].map { Array($0.values) } ?? []
        }
        for continuation in waiting { continuation.yield(()) }
    }
}
