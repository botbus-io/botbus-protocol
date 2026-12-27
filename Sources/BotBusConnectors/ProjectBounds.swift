import BotBusConnectorKit
import Foundation

/// 「自动修改文件」（`ApprovalMode.edits`）管到哪：项目目录里面，配置目录除外。
enum ProjectBounds {
    /// 动了这些等于改 git 钩子，或放宽 agent 自己的权限；Claude Code 在 acceptEdits 下也照样要问。
    private static let guarded: Set<String> = [".git", ".claude", ".codex"]
    /// `.botbus` 下只有这个目录要问：里面是会话的身份与放权。旁边的工作文件照样自动改。
    private static let guardedPair = (".botbus", "team")
    /// 同一条规则给 Claude Code 自己判断用：它在 acceptEdits 下改这里不会来问 BotBus。
    static let claudeSettings = #"{"permissions":{"ask":["Edit(**/.botbus/team/**)"]}}"#

    static func allowsEdit(of path: String, in directory: String) -> Bool {
        guard let inside = relative(path, to: directory), !inside.isEmpty else { return false }
        let parts = inside.map { $0.lowercased() }
        return !parts.contains(where: guarded.contains) && !zip(parts, parts.dropFirst()).contains { $0 == guardedPair }
    }

    static func contains(_ path: String, in directory: String) -> Bool { relative(path, to: directory) != nil }

    /// 相对 `directory` 的各级名字；不在里面是 nil。软链接解开再比：项目里的链接可能指到外面。
    private static func relative(_ path: String, to directory: String) -> [String]? {
        // 带 `..` 的先按字面消掉再解链接，会和系统真正写到的地方对不上：一律不认。
        guard !directory.isEmpty, !path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains("..") else { return nil }
        let root = parts(URL(fileURLWithPath: directory, isDirectory: true))
        let full = parts(PlatformPath.isAbsolute(path) ? URL(fileURLWithPath: path)
            : URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(path))
        return !root.isEmpty && full.starts(with: root) ? Array(full.dropFirst(root.count)) : nil
    }

    /// 要改的文件可能还不存在：解开最近一级已经在的上级，再接上剩下的。
    private static func parts(_ url: URL) -> [String] {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while existing.pathComponents.count > 1, !FileManager.default.fileExists(atPath: existing.path) {
            // 断掉的软链接也算「在」：写它会写到链接指的地方去，按解不开处理。
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: existing.path)) != nil { return [] }
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return existing.resolvingSymlinksInPath().pathComponents + missing
    }
}
