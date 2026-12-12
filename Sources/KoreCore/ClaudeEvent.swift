import Foundation

public enum ClaudeEvent: Sendable {
    case sessionStarted(SessionInfo)
    case textDelta(String, parentToolUseId: String?)
    case thinkingDelta(String, parentToolUseId: String?)
    case assistant(messageId: String?, content: [ContentBlock], parentToolUseId: String?, usage: JSONValue?)
    case user(content: [ContentBlock], parentToolUseId: String?, toolUseResult: JSONValue?)
    case permissionRequest(PermissionRequest)
    case permissionCancelled(requestId: String)
    case permissionModeChanged(String)
    // In a chat with nothing sent yet, command_lifecycle's session id arrives before system/init.
    case commandStarted(id: String, sessionId: String?)
    case commandCompleted(id: String)
    case commandCancelled(id: String)
    case userEcho(uuid: String?, content: JSONValue?, synthetic: Bool)
    case bridgeState(state: String, detail: String?)
    case peerHold(PeerHold)
    case conversationReset(newSessionId: String, trigger: String?)
    case turnCompleted(TurnResult)
    case authFailed(String)
    case raw(JSONValue)
    case stderr(String)
    case exited(status: Int32)
}

public enum ContentBlock: Sendable {
    case text(String)
    case thinking(String)
    case toolUse(id: String, name: String, input: JSONValue)
    case toolResult(toolUseId: String, content: JSONValue, isError: Bool)
    case other(JSONValue)

    init(_ json: JSONValue) {
        switch json["type"]?.string {
        case "text":
            self = .text(json["text"]?.string ?? "")
        case "thinking":
            self = .thinking(json["thinking"]?.string ?? "")
        case "tool_use":
            self = .toolUse(
                id: json["id"]?.string ?? "",
                name: json["name"]?.string ?? "",
                input: json["input"] ?? .null)
        case "tool_result":
            self = .toolResult(
                toolUseId: json["tool_use_id"]?.string ?? "",
                content: json["content"] ?? .null,
                isError: json["is_error"]?.bool ?? false)
        default:
            self = .other(json)
        }
    }

    static func list(_ content: JSONValue?) -> [ContentBlock] {
        switch content {
        case .string(let s): [.text(s)]
        case .array(let blocks): blocks.map(ContentBlock.init)
        default: []
        }
    }
}

public struct SessionInfo: Sendable {
    public let sessionId: String
    public let model: String?
    public let cwd: String?
    public let permissionMode: String?
    public let tools: [String]
    let slashCommands: [String]
    public let raw: JSONValue

    init(_ json: JSONValue) {
        sessionId = json["session_id"]?.string ?? ""
        model = json["model"]?.string
        cwd = json["cwd"]?.string
        permissionMode = json["permissionMode"]?.string
        tools = json["tools"]?.array?.compactMap(\.string) ?? []
        slashCommands = json["slash_commands"]?.array?.compactMap(\.string) ?? []
        raw = json
    }
}

public struct PermissionRequest: Sendable, Identifiable {
    public let id: String
    public let toolName: String
    public let toolUseId: String?
    public let input: JSONValue
    public let description: String?
    public let suggestions: [JSONValue]
    public let raw: JSONValue
    public var editLine: Int?
    public var decisionReason: String? { raw["decision_reason"]?.string }
    public var decisionReasonType: String? { raw["decision_reason_type"]?.string }
    public var personOnly: Bool {
        ["hook", "safetyCheck", "classifier"].contains(decisionReasonType ?? "") || raw["requires_user_interaction"]?.bool == true
            || raw["classifier_approvable"]?.bool == false
    }

    public var isQuestion: Bool { toolName == "AskUserQuestion" }

    package init(id: String, _ request: JSONValue) {
        self.id = id
        toolName = request["tool_name"]?.string ?? ""
        toolUseId = request["tool_use_id"]?.string
        input = request["input"] ?? .object([:])
        description = request["description"]?.string
        suggestions = request["permission_suggestions"]?.array ?? []
        raw = request
    }

    public static func editLine(_ input: JSONValue) -> Int? {
        guard let path = input["file_path"]?.string, let old = input["old_string"]?.string,
            let data = FileBytes.read(URL(fileURLWithPath: path), cap: 2_000_000),
            let text = String(data: data, encoding: .utf8), let range = text.range(of: old)
        else { return nil }
        return text[..<range.lowerBound].count { $0 == "\n" } + 1
    }
}

public enum PermissionDecision: Sendable {
    case allow
    case allowAlways
    case allowWithInput(JSONValue)
    case allowSettingMode(String)
    case answers([String: String])
    case allowRule(String)
    case deny(message: String, interrupt: Bool = false)

    func payload(for request: PermissionRequest) -> JSONValue {
        switch self {
        case .allow:
            ["behavior": "allow", "updatedInput": request.input]
        case .allowAlways:
            ["behavior": "allow", "updatedInput": request.input, "updatedPermissions": .array(request.suggestions)]
        case .allowWithInput(let input):
            ["behavior": "allow", "updatedInput": input]
        case .allowRule(let command):
            [
                "behavior": "allow", "updatedInput": request.input,
                "updatedPermissions": [
                    [
                        "type": "addRules", "rules": [["toolName": "Bash", "ruleContent": .string(command)]], "behavior": "allow",
                        "destination": "localSettings",
                    ]
                ],
            ]
        case .allowSettingMode(let mode):
            [
                "behavior": "allow", "updatedInput": request.input,
                "updatedPermissions": [["type": "setMode", "mode": .string(mode), "destination": "session"]],
            ]
        case .answers(let answers):
            [
                "behavior": "allow",
                "updatedInput": [
                    "questions": request.input["questions"] ?? [],
                    "answers": .object(answers.mapValues(JSONValue.string)),
                ],
            ]
        case .deny(let message, let interrupt):
            ["behavior": "deny", "message": .string(message), "interrupt": .bool(interrupt)]
        }
    }
}

public struct TurnResult: Sendable {
    public let subtype: String
    public let isError: Bool
    public let result: String?
    public let sessionId: String?
    public let costUSD: Double?
    public let durationMs: Int?
    public let usage: JSONValue?
    public let fastMode: ClaudeFastMode?
    public let raw: JSONValue

    init(_ json: JSONValue) {
        subtype = json["subtype"]?.string ?? ""
        isError = json["is_error"]?.bool ?? false
        result = json["result"]?.string
        sessionId = json["session_id"]?.string
        costUSD = json["total_cost_usd"]?.double
        durationMs = json["duration_ms"]?.int
        usage = json["usage"]
        fastMode = ClaudeFastMode(json)
        raw = json
    }
}

public struct ClaudeFastMode: Sendable, Equatable {
    public enum State: String, Sendable {
        case off, cooldown, on
    }

    public let state: State
    public let blocked: String?

    public init(state: State, blocked: String? = nil) {
        self.state = state
        self.blocked = blocked
    }

    public init?(_ json: JSONValue) {
        guard let state = json["fast_mode_state"]?.string.flatMap(State.init) else { return nil }
        self.state = state
        blocked = json["fast_mode_disabled_reason"]?.string
    }

    public var offered: Bool? {
        switch blocked {
        case nil: true
        case "sdk_opt_in_required", "pending": nil
        default: false
        }
    }
}

extension ClaudeEvent {
    public init(message json: JSONValue) {
        let parent = json["parent_tool_use_id"]?.string
        switch json["type"]?.string {
        case "system" where json["subtype"]?.string == "init":
            self = .sessionStarted(SessionInfo(json))
        case "system" where json["subtype"]?.string == "peer_message_hold":
            guard let hold = PeerHold(json) else {
                self = .raw(json)
                return
            }
            self = .peerHold(hold)
        case "conversation_reset":
            guard let id = json["new_conversation_id"]?.string, !id.isEmpty else {
                self = .raw(json)
                return
            }
            self = .conversationReset(newSessionId: id, trigger: json["trigger"]?.string)
        case "system" where json["subtype"]?.string == "bridge_state":
            self = .bridgeState(state: json["state"]?.string ?? "", detail: json["detail"]?.string)
        case "system" where json["subtype"]?.string == "status" && json["permissionMode"]?.string != nil:
            self = .permissionModeChanged(json["permissionMode"]?.string ?? "")
        case "stream_event":
            let delta = json["event"]?["delta"]
            switch delta?["type"]?.string {
            case "text_delta": self = .textDelta(delta?["text"]?.string ?? "", parentToolUseId: parent)
            case "thinking_delta": self = .thinkingDelta(delta?["thinking"]?.string ?? "", parentToolUseId: parent)
            default: self = .raw(json)
            }
        case "assistant" where json["error"]?.string == "authentication_failed" && parent == nil:
            let said = ContentBlock.list(json["message"]?["content"]).compactMap { block -> String? in
                if case .text(let text) = block { text } else { nil }
            }
            self = .authFailed(said.joined(separator: "\n"))
        case "assistant":
            self = .assistant(
                messageId: json["message"]?["id"]?.string,
                content: ContentBlock.list(json["message"]?["content"]),
                parentToolUseId: parent, usage: json["message"]?["usage"])
        case "user" where json["isReplay"]?.bool == true:
            self = .userEcho(
                uuid: json["uuid"]?.string, content: json["message"]?["content"],
                synthetic: json["isSynthetic"]?.bool == true)
        case "user":
            self = .user(
                content: ContentBlock.list(json["message"]?["content"]), parentToolUseId: parent,
                toolUseResult: json["tool_use_result"] ?? json["toolUseResult"])
        case "result":
            self = .turnCompleted(TurnResult(json))
        case "command_lifecycle" where json["command_uuid"]?.string != nil:
            let id = json["command_uuid"]?.string ?? ""
            switch json["state"]?.string {
            case "started": self = .commandStarted(id: id, sessionId: json["session_id"]?.string)
            case "completed": self = .commandCompleted(id: id)
            case "cancelled": self = .commandCancelled(id: id)
            default: self = .raw(json)
            }
        default:
            self = .raw(json)
        }
    }
}

public struct PeerMessage: Sendable {
    public let from: String
    public let text: String

    public init?(entry: JSONValue) {
        guard let origin = entry["origin"], origin["kind"]?.string == "peer" else { return nil }
        from = origin["name"]?.string ?? origin["from"]?.string ?? "Another session"
        if let body = origin["body"]?.string {
            text = body
        } else {
            let prompt = entry["message"]?["content"]?.string ?? ""
            guard let open = prompt.range(of: "<cross-session-message"),
                let start = prompt[open.upperBound...].firstIndex(of: ">"),
                let close = prompt.range(of: "</cross-session-message>", range: start..<prompt.endIndex)
            else { return nil }
            text = prompt[prompt.index(after: start)..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}


public struct PeerHold: Sendable, Equatable {
    public enum State: String, Sendable { case held, released, dropped }
    public let state: State
    public let uuid: String
    public let from: String
    public let name: String?
    public let cause: String?
    public let outcome: String?

    public init(state: State, uuid: String, from: String, name: String? = nil, cause: String? = nil, outcome: String? = nil) {
        self.state = state
        self.uuid = uuid
        self.from = from
        self.name = name
        self.cause = cause
        self.outcome = outcome
    }

    init?(_ json: JSONValue) {
        guard let state = json["state"]?.string.flatMap(State.init), let uuid = json["message_uuid"]?.string else { return nil }
        self.init(
            state: state, uuid: uuid, from: json["from"]?.string ?? "", name: json["from_name"]?.string, cause: json["cause"]?.string,
            outcome: json["outcome"]?.string)
    }
}
