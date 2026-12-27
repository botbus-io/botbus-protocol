import Foundation
import BotBusConnectorKit

/// Claude Code 里打 `/` 能选的命令：内置的、项目与用户自己写的、技能、插件带的。
///
/// 和模型列表同一个来源（`initialize` 的应答），不发消息、不花额度。每一轮都是单独起的 `claude -p`，所以只对
/// 「这个窗口」有意义的命令（换模型、清屏、改颜色……）发过去没有效果，这里不列；换模型、改名在 BotBus 里另有入口。
enum ClaudeCommands {
    /// 内置命令里不列的。项目或用户自己写的同名命令不受影响（没有 `builtin`）。
    static let hiddenBuiltins: Set<String> = [
        "clear", "model", "effort", "fast", "config", "output-style", "color", "focus", "rename", "mcp", "agents",
        "autocompact", "reload-skills", "reload-plugins", "heapdump", "debug", "advisor", "extra-usage", "import",
        "usage-credits", "list-agents", "auto-mode-setup", "workflow-launch-exec",
    ]

    static func list(binary: String, environment: [String: String], directory: String,
                     timeout: TimeInterval = ClaudeModels.listTimeout) async -> [AgentCommand]? {
        // 只问命令，不必把项目配的 MCP server 都起起来。
        await ClaudeModels.initialize(binary: binary, environment: environment,
                                      directory: URL(fileURLWithPath: directory, isDirectory: true),
                                      arguments: ["--strict-mcp-config"], timeout: timeout, parse: commands(inLine:))
    }

    static func commands(inLine line: Data) -> [AgentCommand]? {
        ClaudeModels.initializeAnswer(inLine: line).map { listed($0["commands"] as? [[String: Any]] ?? []) }
    }

    static func listed(_ commands: [[String: Any]]) -> [AgentCommand] {
        var seen: Set<String> = []
        return commands.compactMap { command in
            guard let name = command["name"] as? String, !name.isEmpty, !name.hasPrefix("_"),
                  !name.contains(where: \.isWhitespace),
                  command["builtin"] as? Bool != true || !hiddenBuiltins.contains(name),
                  seen.insert(name).inserted else { return nil }
            let hint = (command["argumentHint"] as? String)?.trimmed ?? ""
            return AgentCommand(name: name, summary: ((command["description"] as? String) ?? "").trimmed,
                                argumentHint: hint.isEmpty ? nil : hint, insertion: "/\(name)")
        }
    }
}
