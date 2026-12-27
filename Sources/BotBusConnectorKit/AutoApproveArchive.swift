import Foundation
#if canImport(os)
import os
#endif
import BotBusProtocol

/// `~/Library/Application Support/BotBus/auto-approve.json` 的读写：自己选过审批方式的项目路径，每一档一组。
/// 没选过的不记，跟 `TaskStore.defaultApproval` 走。
///
/// 路径是 `TaskStore` 盖章后的 `projectPath`（worktree 里的会话记主仓库），只在这台电脑上有意义。
/// 文件不在 = 都没选过。读不懂时谁选过「每次询问」就不知道了（`isUnreadable`），由 `TaskStore` 一律按每次询问算。
public enum AutoApproveArchive {
    public static let currentVersion = 1
    private static let log = PlatformLogger(subsystem: "io.botbus.agent", category: "auto-approve")

    private struct File: Codable {
        var version: Int
        var projects: [String]
        /// 只自动改文件的项目（`ApprovalMode.edits`）。旧文件里没有。
        var edits: [String]?
        /// 每次询问的项目（`ApprovalMode.ask`）。旧文件里没有：那时没选过就是每次询问，分不出来。
        var asks: [String]?
    }

    public static func load(from url: URL) -> Set<String> {
        Set((read(url)?.projects ?? []).filter { !$0.isEmpty })
    }

    /// 只自动改文件的项目。
    public static func loadEdits(from url: URL) -> Set<String> {
        Set((read(url)?.edits ?? []).filter { !$0.isEmpty })
    }

    /// 每次询问的项目。
    public static func loadAsks(from url: URL) -> Set<String> {
        Set((read(url)?.asks ?? []).filter { !$0.isEmpty })
    }

    /// 文件在，却读不出来。
    public static func isUnreadable(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) && read(url) == nil
    }

    private static func read(_ url: URL) -> File? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try ProtocolJSON.decoder().decode(File.self, from: data)
        } catch {
            log.error("auto-approve.json 解析失败，忽略：\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// 原子写入。写不了只记一条日志：内存里的设置照样生效，下次改动还会再试。
    public static func save(_ projects: Set<String>, edits: Set<String> = [], asks: Set<String> = [], to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try ProtocolJSON.encoder().encode(File(version: currentVersion, projects: projects.sorted(),
                                                               edits: edits.isEmpty ? nil : edits.sorted(),
                                                               asks: asks.isEmpty ? nil : asks.sorted()))
            try data.write(to: url, options: .atomic)
        } catch {
            log.error("写 auto-approve.json 失败：\(String(describing: error), privacy: .public)")
        }
    }
}
