import Foundation

public enum CodexEvent: Sendable {
    case threadStarted(threadId: String, model: String?, raw: JSONValue)
    case turnStarted(turnId: String)
    case itemStarted(CodexItem)
    case itemCompleted(CodexItem)
    case textDelta(itemId: String, String)
    case reasoningDelta(itemId: String, String)
    case planDelta(itemId: String, String)
    case commandOutputDelta(itemId: String, String)
    case approvalRequest(CodexApproval)
    case approvalResolved(requestId: JSONValue)
    case turnCompleted(CodexTurnResult)
    case error(message: String, willRetry: Bool)
    case remoteControl(status: String, serverName: String?, environment: String?)
    case subThread(threadId: String, method: String, params: JSONValue)
    case raw(method: String, params: JSONValue)
    case stderr(String)
    case exited(status: Int32)
}

public struct CodexItem: Sendable, Identifiable {
    public let id: String
    public let type: String
    public let raw: JSONValue

    public init(_ json: JSONValue) {
        id = json["id"]?.string ?? ""
        type = json["type"]?.string ?? ""
        raw = json
    }

    public var text: String? { raw["text"]?.string }
    public var command: String? { raw["command"]?.string }
    public var exitCode: Int? { raw["exitCode"]?.int }
    public var status: String? { raw["status"]?.string }
}

public struct CodexApproval: Sendable, Identifiable {
    public enum Kind: Sendable {
        case command
        case fileChange
        case permissions
        case userInput
        case mcpElicitation
    }

    public let id: JSONValue
    public let kind: Kind
    public let itemId: String?
    public let command: String?
    public let cwd: String?
    public let reason: String?
    public let questions: [JSONValue]
    public let params: JSONValue
    public var proposedAmendment: [String]? {
        let words = params["proposedExecpolicyAmendment"]?.array?.compactMap(\.string) ?? []
        return words.isEmpty ? nil : words
    }

    init?(id: JSONValue, method: String, params: JSONValue) {
        switch method {
        case "item/commandExecution/requestApproval": kind = .command
        case "item/fileChange/requestApproval": kind = .fileChange
        case "item/permissions/requestApproval": kind = .permissions
        case "item/tool/requestUserInput": kind = .userInput
        case "mcpServer/elicitation/request": kind = .mcpElicitation
        default: return nil
        }
        self.id = id
        itemId = params["itemId"]?.string
        command = params["command"]?.string
        cwd = params["cwd"]?.string
        reason = params["reason"]?.string ?? params["message"]?.string
        questions = params["questions"]?.array ?? []
        self.params = params
    }
}

public enum CodexDecision: Sendable {
    case accept
    case acceptForSession
    case acceptWithAmendment([String])
    case decline
    case cancel
    case answers([String: [String]])

    func result(for approval: CodexApproval) -> JSONValue {
        switch approval.kind {
        case .command, .fileChange:
            if case .acceptWithAmendment(let prefix) = self, approval.kind == .command {
                return ["decision": ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": .array(prefix.map(JSONValue.string))]]]
            }
            return ["decision": .string(decisionName)]
        case .permissions:
            let requested = approval.params["permissions"]?.object?.filter { $0.value != .null } ?? [:]
            let granted: [String: JSONValue] = isAccept ? requested : [:]
            return ["permissions": .object(granted), "scope": self == .acceptForSession ? "session" : "turn"]
        case .userInput:
            guard case .answers(let answers) = self else { return ["answers": [:]] }
            return ["answers": .object(answers.mapValues { ["answers": .array($0.map(JSONValue.string))] })]
        case .mcpElicitation:
            return ["action": isAccept ? "accept" : (self == .cancel ? "cancel" : "decline"), "content": nil, "_meta": nil]
        }
    }

    private var isAccept: Bool {
        switch self {
        case .accept, .acceptForSession, .acceptWithAmendment, .answers: true
        case .decline, .cancel: false
        }
    }

    private var decisionName: String {
        switch self {
        case .accept, .answers: "accept"
        case .acceptForSession, .acceptWithAmendment: "acceptForSession"
        case .decline: "decline"
        case .cancel: "cancel"
        }
    }
}

extension CodexDecision: Equatable {}

public struct CodexTurnResult: Sendable {
    public let turnId: String
    public let status: String
    public let errorMessage: String?
    public let durationMs: Int?
    public let raw: JSONValue

    init(_ params: JSONValue) {
        let turn = params["turn"]
        turnId = turn?["id"]?.string ?? ""
        status = turn?["status"]?.string ?? ""
        errorMessage = turn?["error"]?["message"]?.string.map(CodexError.readable)
        durationMs = turn?["durationMs"]?.int
        raw = params
    }
}

public enum CodexError {
    static let bracesTried = 8

    public static func readable(_ raw: String) -> String {
        let opens = raw.indices.filter { raw[$0] == "{" }.prefix(bracesTried)
        let closes = raw.indices.filter { raw[$0] == "}" }.suffix(bracesTried).reversed()
        var parsed: String.Index?
        for open in opens {
            for close in closes where close > open {
                guard let json = try? JSONValue.parse(Data(raw[open...close].utf8)) else { continue }
                parsed = parsed ?? open
                let said = json["error"]?["message"]?.string ?? json["error"]?.string ?? json["message"]?.string
                    ?? json["error"]?["detail"]?.string ?? json["detail"]?.string
                if let said = said?.trimmingCharacters(in: .whitespacesAndNewlines), !said.isEmpty { return withoutIds(said) }
            }
        }
        if let parsed {
            let before = raw[..<parsed].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ":")))
            if !before.isEmpty { return withoutIds(before) }
        }
        return withoutIds(raw)
    }

    static func withoutIds(_ text: String) -> String {
        guard text.range(of: uuid, options: .regularExpression) != nil else { return text }
        var out = text.replacingOccurrences(
            of: #"\s*(?:(?:for|of)\s+)?(?:(?:thread|session|conversation)\s*)?(?:id\s*)?:?\s*"# + uuid + #"\s*\.?$"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        out = out.replacingOccurrences(of: #"\s*"# + uuid, with: "", options: .regularExpression)
        out = out.trimmingCharacters(in: .whitespaces)
        while out.hasSuffix(":") { out.removeLast() }
        return out.isEmpty ? text : out
    }

    private static let uuid = #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#

    public static func isUnauthorized(_ error: JSONValue?) -> Bool {
        guard let info = error?["codexErrorInfo"] else { return false }
        if info.string == "unauthorized" { return true }
        return info.object?.values.contains { $0["httpStatusCode"]?.int == 401 } ?? false
    }
}
