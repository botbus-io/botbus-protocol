import Foundation
import BotBusConnectorKit

/// 手机那一轮的审批：`claude -p --permission-prompt-tool stdio` 的控制协议（Agent SDK 的 `canUseTool` 同一条路）。
///
/// 为什么不靠 `PermissionRequest` hook：Claude Code 2.1.268 之前 `-p` 模式根本不发这个 hook，
/// 没有 hook 给出决定时直接拒绝（工具结果 "This command requires approval"），手机上永远看不到审批。
/// 有了 permission host 之后 claude 需要人点头时在 stdout 写一行
/// `{"type":"control_request","request_id":…,"request":{"subtype":"can_use_tool","tool_name":…,"input":{…},"tool_use_id":…}}`，
/// 等 stdin 回一行 `control_response`。与 hooks 装没装、Claude Code 哪个版本（SDK 从 1.0.59 起就走它）都无关。
/// PermissionRequest hook 在这种模式下与 host 并行、先答者生效，所以本连接器自己的轮次里 hook 一律立刻回空。
public enum ClaudeControlRequest: Equatable, Sendable {
    /// 要不要放行一个工具。`input` 是原样的工具入参（JSON 对象），允许时整份带回 `updatedInput`。
    /// `suggestions` 是 Claude Code 自己给的「以后不再问」：允许时放进 `updatedPermissions` 带回去就生效。
    case canUseTool(requestID: String, toolName: String, input: Data, toolUseID: String?,
                    suggestions: ClaudePermissionSuggestions? = nil)
    /// claude 不再等这条请求的回答了（这一轮被打断之类）。
    case cancel(requestID: String)
    /// 认不出的请求：回一条错误，别让 claude 干等。
    case unsupported(requestID: String, subtype: String)

    public init?(line: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let requestID = object["request_id"] as? String, !requestID.isEmpty else { return nil }
        switch object["type"] as? String {
        case "control_cancel_request":
            self = .cancel(requestID: requestID)
        case "control_request":
            let request = object["request"] as? [String: Any] ?? [:]
            let subtype = request["subtype"] as? String ?? ""
            guard subtype == "can_use_tool", let toolName = request["tool_name"] as? String, !toolName.isEmpty else {
                self = .unsupported(requestID: requestID, subtype: subtype)
                return
            }
            let input = (request["input"] as? [String: Any]) ?? [:]
            let data = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])) ?? Data("{}".utf8)
            let toolUseID = (request["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            self = .canUseTool(requestID: requestID, toolName: toolName, input: data, toolUseID: toolUseID,
                               suggestions: ClaudePermissionSuggestions(request["permission_suggestions"]))
        default:
            return nil
        }
    }
}

/// `can_use_tool` 带来的 `permission_suggestions` 原文（JSON 数组）。
public struct ClaudePermissionSuggestions: Equatable, Sendable {
    let raw: Data

    init?(_ value: Any?) {
        guard let suggestions = value as? [[String: Any]], !suggestions.isEmpty else { return nil }
        raw = Self.encode(suggestions)
    }

    /// 「以后都允许」该给什么范围，以及回答时带回去的 `updatedPermissions`。nil = 只能批准这一次。
    ///
    /// 改项目外的文件、改 `.git` / `.claude` 时 Claude Code 照样建议切到 acceptEdits，可切了之后它还是会问，
    /// 所以这两种不给：按钮说了「以后都允许」就得算数。
    func grant(toolName: String, input: [String: Any]?, workingDirectory: String) -> (grant: ApprovalGrant, updates: Data)? {
        let suggestions = (try? JSONSerialization.jsonObject(with: raw)) as? [[String: Any]] ?? []
        let directories = suggestions.flatMap { $0["directories"] as? [String] ?? [] }
        guard directories.allSatisfy({ ProjectBounds.contains($0, in: workingDirectory) }) else { return nil }
        // 接受编辑就能放行的：只在这个进程（这一轮）里生效，之后的轮次由 BotBus 记着项目、起进程时带上。
        if let mode = suggestions.first(where: { $0["type"] as? String == "setMode" && $0["mode"] as? String == "acceptEdits" }) {
            if let path = (input?["file_path"] ?? input?["notebook_path"]) as? String,
               !ProjectBounds.allowsEdit(of: path, in: workingDirectory) { return nil }
            return (.edits, Self.encode([mode]))
        }
        let rules = suggestions.filter {
            $0["type"] as? String == "addRules" && $0["behavior"] as? String == "allow"
        }.map { suggestion in
            // `session` 只管这个进程，下一轮就没了：写进项目的本地设置，同 Claude Code 里选「不再询问」。
            suggestion["destination"] as? String == "session"
                ? suggestion.merging(["destination": "localSettings"]) { $1 } : suggestion
        }
        let names = rules.flatMap { $0["rules"] as? [[String: Any]] ?? [] }.compactMap { rule -> String? in
            guard let tool = rule["toolName"] as? String, !tool.isEmpty else { return nil }
            guard let content = rule["ruleContent"] as? String, !content.isEmpty else { return tool }
            return "\(tool)(\(content))"
        }
        return names.isEmpty ? nil : (.rules(names), Self.encode(rules))
    }

    private static func encode(_ value: [[String: Any]]) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("[]".utf8)
    }
}

/// 对一条审批的回答，hook 与控制协议共用；各自在 `ClaudeHookOutput` / `ClaudeControlOutput` 里编码。
public enum ClaudePermissionDecision: Equatable, Sendable {
    /// 放行。`updatedInput` 是替换后的整份入参（回答 AskUserQuestion 时带 `answers`）；nil = 原样。
    case allow(updatedInput: Data?)
    case deny(message: String)
}

/// 写回 claude stdin 的控制协议行，一行 JSON 加 `\n`。
public enum ClaudeControlOutput {
    /// `allow` 总带 `updatedInput`：老版本的 schema 要求有它，没改入参就把原入参带回去。
    public static func response(requestID: String, decision: ClaudePermissionDecision, originalInput: Data,
                                updatedPermissions: Data? = nil) -> Data {
        var body: [String: Any]
        switch decision {
        case .allow(let updated):
            let input = (updated ?? originalInput).jsonObject ?? [:]
            body = ["behavior": "allow", "updatedInput": input]
            if let updatedPermissions, let updates = try? JSONSerialization.jsonObject(with: updatedPermissions) {
                body["updatedPermissions"] = updates
            }
        case .deny(let message):
            body = ["behavior": "deny", "message": message]
        }
        return line(["type": "control_response",
                     "response": ["subtype": "success", "request_id": requestID, "response": body] as [String: Any]])
    }

    /// 一轮跑到一半换权限方式（Claude Code 的 `set_permission_mode`）。它会回一条 `control_response`，不用理。
    public static func setPermissionMode(_ mode: String) -> Data {
        line(["type": "control_request", "request_id": UUID().uuidString,
              "request": ["subtype": "set_permission_mode", "mode": mode]])
    }

    public static func error(requestID: String, message: String) -> Data {
        line(["type": "control_response",
              "response": ["subtype": "error", "request_id": requestID, "error": message]])
    }

    private static func line(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        data.append(0x0A)
        return data
    }
}

extension Data {
    fileprivate var jsonObject: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: self)) as? [String: Any]
    }
}

/// 一个 `claude -p` 子进程的 stdin：先写 user 消息，这一轮里再写控制协议的回答，读到 `result` 后关掉（= EOF，claude 退出）。
///
/// 写都在一条串行队列上：几 MB 的图会阻塞到 claude 读走为止，不能占着 actor；串行保证回答排在 user 消息之后、
/// 关闭排在所有回答之后。管道关掉 SIGPIPE：claude 已经退出时写入只是失败，不能把整个 app 带走。
final class ClaudeControlChannel: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "io.botbus.claude.stdin", qos: .userInitiated)
    private let lock = NSLock()
    private var closed = false
    /// BotBus 让这个进程用的权限模式；nil = 没管过，用户自己的设置说了算。
    private var permissionMode: String?

    init(handle: FileHandle, permissionMode: String? = nil) {
        self.handle = handle
        self.permissionMode = permissionMode
        #if canImport(Darwin)
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
    }

    /// 已经关了返回 false：这一轮结束了，回答送不到。
    @discardableResult
    func send(_ data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        queue.async { [handle] in try? handle.write(contentsOf: data) }
        return true
    }

    /// 这个进程此刻是不是 BotBus 让它自动改文件的。没让过的不去动它：用户可能在 Claude Code 自己的设置里定了别的方式。
    var acceptsEdits: Bool { lock.withLock { permissionMode == "acceptEdits" } }

    /// `notify` = false：审批的回答里已经带上了，只记下来。`asks` = 会话自己定了每次询问：没管过的也要换过去。
    func setAcceptsEdits(_ value: Bool, asks: Bool = false, notify: Bool = true) {
        let mode = lock.withLock { () -> String? in
            let wanted = value ? "acceptEdits" : asks || permissionMode == "acceptEdits" ? "default" : permissionMode
            defer { permissionMode = wanted }
            return wanted == permissionMode ? nil : wanted
        }
        if let mode, notify { send(ClaudeControlOutput.setPermissionMode(mode)) }
    }

    /// 幂等。
    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        queue.async { [handle] in try? handle.close() }
    }

    var isOpen: Bool { lock.withLock { !closed } }
}
