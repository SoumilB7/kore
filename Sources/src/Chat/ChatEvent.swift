import AgentTools
import Foundation
import KoreCore

package enum ChatEvent: Sendable {
    case sessionIdentified(String)
    case titleChanged(String, rename: Bool = false)
    case titleAnnounced(String)
    case conversationReset(String)
    case controlsLoaded(ChatControls)
    case modeChanged(ModeChange)
    case planModeChanged(PlanModeChange)
    case fastModeChanged(FastModeReport)
    case controlsSet(ControlsSet)
    case remoteControl(RemoteControl?)
    case remoteControlUnavailable(String?)

    case turnStarted(TurnID, origin: TurnOrigin, at: Date)
    case turnOrigin(TurnID, TurnOrigin)
    case turnFinished(TurnID?, TurnOutcome, duration: Duration?)
    case refused(TurnID, Refusal)
    case turnChanges(TurnID, [FileChange])

    case queuedMessage(id: String, QueuedDelivery)
    case messageQueued(id: String, text: String, attachments: [SentAttachment])

    case userMessage(text: String, attachments: [SentAttachment], id: String? = nil)
    case peerMessage(from: String, text: String, turn: TurnID?, id: String? = nil)
    case text(BlockID, TextKind, String, agent: AgentID = .main)
    case finalAnswer(BlockID, agent: AgentID = .main)
    case toolStarted(ToolCall, agent: AgentID = .main)
    case toolOutput(id: String, String, agent: AgentID = .main)
    case toolFinished(id: String, output: String?, isError: Bool, agent: AgentID = .main)
    case toolStopped(id: String, agent: AgentID = .main)
    case fileChanged(toolId: String, [FileChange], agent: AgentID = .main)
    case notice(String, isError: Bool = false)

    case agentSpawned(AgentInfo)
    case agentProgress(id: String, AgentProgress)
    case agentFinished(id: String, AgentStatus, result: String?)
    case agentResumed(id: String)
    case agentKind(id: String, AgentKind)
    case agentBackgrounded(id: String)

    case commandStarted(ActiveCommand)
    case commandChanged(id: String, CommandChange)
    case commandOutput(id: String, String)
    case commandEnded(id: String, ActiveCommand.State, at: Date)

    case approvalRequested(Approval)
    case approvalWithdrawn(String)
    case planReady

    case exited(status: Int32)

    case compacted(at: Date, from: Int? = nil, auto: Bool? = nil)
    case compactionStarted(auto: Bool)
    case compactionSummary(String)
    case compactionFailed(String)
    case compactionStopped
    case connection(Connection)
    case contextUsage(ContextUsage)
    case requestUsage(RequestUsage)
    case earlierHistory(Bool)

    case replayed([ChatEvent])
    case historyReplaced([ChatEvent])
}

package struct ControlsSet: Sendable, Equatable, Codable {
    package var model: String?
    package var effort: String?
    package var planAllow: Bool?

    package init(model: String? = nil, effort: String? = nil, planAllow: Bool? = nil) {
        self.model = model
        self.effort = effort
        self.planAllow = planAllow
    }
}

package enum ModeSource: Sendable, Equatable {
    case session
    case user
    case agent(ModeCause, AgentID)
    case refused
}

package enum ModeCause: String, Sendable, Equatable, Codable {
    case enteredPlanMode = "enteredPlanMode"
    case planApproved = "planApproved"
    case other = "other"
}

package struct ModeChange: Sendable, Equatable, Codable {
    package let mode: String
    package let previous: String?
    package let source: ModeSource
    package let at: Date

    package init(mode: String, previous: String?, source: ModeSource, at: Date) {
        self.mode = mode
        self.previous = previous
        self.source = source
        self.at = at
    }
}

package struct PlanModeChange: Sendable, Equatable, Codable {
    package let on: Bool
    package let source: ModeSource
    package let at: Date

    package init(on: Bool, source: ModeSource, at: Date) {
        self.on = on
        self.source = source
        self.at = at
    }
}

package struct ContextUsage: Sendable, Equatable, Codable {
    package let used: Int
    package let window: Int?
    package let autoCompacts: Bool?
    package let at: Date
    package var approximate = false

    package init(used: Int, window: Int?, autoCompacts: Bool?, at: Date) {
        self.used = used
        self.window = window
        self.autoCompacts = autoCompacts
        self.at = at
    }
}

// Codex counts cached input inside input tokens and reports no cache writes.
package struct RequestUsage: Sendable, Equatable, Codable {
    package var id: String
    package var at: Date
    package var model: String?
    package var agent: String?
    package var input: Int
    package var output: Int
    package var cacheRead: Int
    package var cacheWrite5m: Int
    package var cacheWrite1h: Int
    package var account: String?

    package init(
        id: String, at: Date, model: String?, agent: String? = nil, input: Int, output: Int, cacheRead: Int = 0, cacheWrite5m: Int = 0,
        cacheWrite1h: Int = 0, account: String? = nil
    ) {
        self.id = id
        self.at = at
        self.model = model
        self.agent = agent
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
        self.account = account
    }

    private enum CodingKeys: String, CodingKey {
        case id = "id", at = "at", model = "model", agent = "agent", input = "input", output = "output", cacheRead = "cacheRead"
        case cacheWrite5m = "cacheWrite5m", cacheWrite1h = "cacheWrite1h", account = "account"
    }
}

package enum QueuedDelivery: Sendable, Equatable {
    case inTurn(after: String?)
    case nextTurn(TurnID)
    case dropped
}

package typealias TurnID = String
package typealias BlockID = String

package enum AgentID: Hashable, Sendable {
    case main
    case sub(String)
}

package enum TurnOrigin: String, Sendable, Equatable, Codable {
    case user = "user", cli = "cli", schedule = "schedule", agentFinished = "agentFinished", peer = "peer"
}

package enum TextKind: String, Sendable, Equatable, Codable {
    case answer = "answer", thinking = "thinking", plan = "plan"
}

package enum TurnOutcome: Sendable, Equatable {
    case completed, interrupted
    case failed(String)
    case authFailed(String)
    case limited(String, resetsAt: Date?)
    case slept(String)
}

package struct ToolCall: Sendable, Codable {
    package let id: String
    package let name: String
    package let detail: String
    package var input: String? = nil
    package var description: String? = nil
    package var path: String? = nil
    package var readOnly = false

    package init(id: String, name: String, detail: String, input: String? = nil, description: String? = nil, path: String? = nil, readOnly: Bool = false) {
        self.id = id
        self.name = name
        self.detail = detail
        self.input = input
        self.description = description
        self.path = path
        self.readOnly = readOnly
    }
}

package struct SentAttachment: Sendable, Codable {
    package let name: String
    package let kind: AttachmentKind
    package let url: URL?
    package let image: Data?

    package init(name: String, kind: AttachmentKind, url: URL?, image: Data?) {
        self.name = name
        self.kind = kind
        self.url = url
        self.image = image
    }
}

package struct ChatControls: Sendable, Codable {
    package var models: [ModelOption]
    package var model: String?
    package var effort: String?
    package var commands: [SlashCommand]

    package init(models: [ModelOption], model: String? = nil, effort: String? = nil, commands: [SlashCommand]) {
        self.models = models
        self.model = model
        self.effort = effort
        self.commands = commands
    }
}

package struct ModelOption: Identifiable, Hashable, Sendable, Codable {
    package let id: String
    package let name: String
    package let resolved: String
    package let efforts: [String]
    package var supportsAutoMode = false
    package var supportsFastMode = false

    package init(
        id: String, name: String, resolved: String, efforts: [String], supportsAutoMode: Bool = false, supportsFastMode: Bool = false
    ) {
        self.id = id
        self.name = name
        self.resolved = resolved
        self.efforts = efforts
        self.supportsAutoMode = supportsAutoMode
        self.supportsFastMode = supportsFastMode
    }
}

package struct RemoteControl: Sendable, Equatable, Codable {
    package enum State: Sendable, Equatable {
        case connecting, connected
        case failed(String)
    }

    package var state: State
    package var place: String?
    package var code: String?

    package init(state: State, place: String? = nil, code: String? = nil) {
        self.state = state
        self.place = place
        self.code = code
    }

    package func line(cli: String) -> String {
        let detail: String? =
            switch state {
            case .connecting: "connecting"
            case .failed(let reason): reason
            case .connected: [place, code.map { "pairing code \($0)" }].compactMap { $0 }.joined(separator: " · ")
            }
        return ["Remote control", "\(cli) CLI", detail].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
    }
}

package struct FastModeReport: Sendable, Equatable, Codable {
    package var on: Bool
    package var paused = false
    package var offered: Bool?
    package var unavailable: String?

    package init(on: Bool, paused: Bool = false, offered: Bool?, unavailable: String? = nil) {
        self.on = on
        self.paused = paused
        self.offered = offered
        self.unavailable = unavailable
    }
}

package struct SlashCommand: Identifiable, Hashable, Sendable, Codable {
    package enum Kind: String, Sendable, Codable { case command = "command", skill = "skill", kore = "kore" }
    package let name: String
    package let description: String
    package let hint: String
    package let kind: Kind
    package let glyph: String?
    package var on = false
    package var unavailable = false
    package var title: String?
    package var id: String { name }
    package var insertion: String { kind == .skill ? "$\(name) " : "/\(name) " }

    package init(name: String, description: String, hint: String, kind: Kind, glyph: String? = nil) {
        self.name = name
        self.description = description
        self.hint = hint
        self.kind = kind
        self.glyph = glyph
    }

    package var summary: String { Self.summary(of: description) }

    package static func summary(of description: String) -> String {
        var text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("("), let close = text.firstIndex(of: ")") {
            text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        if text.hasSuffix(")"), let open = text.lastIndex(of: "(") {
            text = String(text[..<open]).trimmingCharacters(in: .whitespaces)
        }
        for stop in [" — ", " – ", " - ", ": ", "; ", ". ", " (", "\n"] {
            if let range = text.range(of: stop) { text = String(text[..<range.lowerBound]) }
        }
        if text.count > summaryLength {
            let joins = [" focused on ", " with ", " for ", " that ", " using ", " and ", " but ", " to ", " of ", " as ", " on ", " in ", " via ", " from ", ", "]
            let cuts = joins.compactMap { text.range(of: $0) }.filter { text.distance(from: text.startIndex, to: $0.lowerBound) >= 14 }
            if let first = cuts.min(by: { $0.lowerBound < $1.lowerBound }) { text = String(text[..<first.lowerBound]) }
        }
        while let last = text.last, ".,;:".contains(last) { text.removeLast() }
        return text.isEmpty ? description : text.prefix(1).uppercased() + text.dropFirst()
    }

    static let summaryLength = 32
}

package enum AgentKind: String, Sendable, Codable {
    case fork, fresh
}

package struct AgentInfo: Sendable, Codable {
    package let id: String
    package let parent: AgentID
    package let toolId: String?
    package let name: String
    package let type: String?
    package let model: String?
    package let prompt: String?
    package let background: Bool
    package var kind: AgentKind?

    package init(
        id: String, parent: AgentID, toolId: String?, name: String, type: String?, model: String?, prompt: String?, background: Bool,
        kind: AgentKind? = nil
    ) {
        self.id = id
        self.parent = parent
        self.toolId = toolId
        self.name = name
        self.type = type
        self.model = model
        self.prompt = prompt
        self.background = background
        self.kind = kind
    }
}

package struct AgentProgress: Sendable, Codable {
    package var tokens: Int?
    package var tools: Int?
    package var duration: Duration?
    package var lastTool: String?
    package var approximate: Bool

    package init(
        tokens: Int? = nil, tools: Int? = nil, duration: Duration? = nil, lastTool: String? = nil, approximate: Bool = false
    ) {
        self.tokens = tokens
        self.tools = tools
        self.duration = duration
        self.lastTool = lastTool
        self.approximate = approximate
    }
}

package enum AgentStatus: String, Sendable, Equatable, Codable {
    case completed = "completed", failed = "failed", stopped = "stopped"
}

package struct Approval: Identifiable, Sendable, Codable {
    package struct Option: Sendable, Codable {
        package let label: String
        package let description: String
        package let preview: String?

        package init(label: String, description: String, preview: String? = nil) {
            self.label = label
            self.description = description
            self.preview = preview
        }
    }

    package struct Question: Sendable, Codable {
        package let id: String
        package let text: String
        package let header: String
        package let options: [Option]
        package let multiple: Bool
        package let secret: Bool
        package let other: Bool

        package init(
            id: String, text: String, header: String = "", options: [Option], multiple: Bool = false, secret: Bool = false,
            other: Bool = true
        ) {
            self.id = id
            self.text = text
            self.header = header
            self.options = options
            self.multiple = multiple
            self.secret = secret
            self.other = other || options.isEmpty
        }

        package func tabName(_ index: Int) -> String {
            let header = header.trimmingCharacters(in: .whitespacesAndNewlines)
            if !header.isEmpty { return header }
            var name = ""
            for word in text.split(whereSeparator: \.isWhitespace) {
                if !name.isEmpty && name.count + word.count >= Self.tabNameMax { break }
                name += (name.isEmpty ? "" : " ") + word
            }
            name = name.trimmingCharacters(in: .punctuationCharacters)
            return name.isEmpty ? "Q\(index + 1)" : name
        }

        package static let tabNameMax = 16
    }

    package let id: String
    package let title: String
    package let detail: String?
    package let body: String?
    package let canAlwaysAllow: Bool
    package let questions: [Question]
    package var plan: String? = nil
    package var changes: [FileChange] = []
    package var agent: AgentID = .main
    package var signIn = false
    package var alwaysAllowNote: String? = nil
    package var tool: String? = nil
    package var held: [HeldSender]? = nil
    package var allowNote: String? = nil
    package var autoStop = false
    package var retryMessage: String? = nil
    var alwaysRule: String? = nil
    package var command: String? = nil
    package var cwd: String? = nil
    package var fileGuard = false

    package struct HeldSender: Equatable, Sendable, Codable {
        package let from: String
        package let name: String?
        package init(from: String, name: String?) {
            self.from = from
            self.name = name
        }
    }

    package init(id: String, title: String, detail: String?, body: String?, canAlwaysAllow: Bool, questions: [Question], plan: String? = nil, changes: [FileChange] = [], agent: AgentID = .main) {
        self.id = id
        self.title = title
        self.detail = detail
        self.body = body
        self.canAlwaysAllow = canAlwaysAllow
        self.questions = questions
        self.plan = plan
        self.changes = changes
        self.agent = agent
    }

    package func withoutAlwaysAllow(note: String? = nil) -> Approval {
        var copy = Approval(
            id: id, title: title, detail: detail, body: body, canAlwaysAllow: false, questions: questions, plan: plan, changes: changes,
            agent: agent)
        copy.signIn = signIn
        copy.tool = tool
        copy.held = held
        copy.allowNote = allowNote
        copy.autoStop = autoStop
        copy.alwaysRule = alwaysRule
        copy.retryMessage = retryMessage
        copy.command = command
        copy.cwd = cwd
        copy.fileGuard = fileGuard
        if canAlwaysAllow { copy.alwaysAllowNote = note }
        return copy
    }

    package var denyLabel: String {
        if id.hasPrefix(ClaudeAutoStops.idPrefix) { return "Dismiss" }
        return autoStop && allowNote != nil ? "OK" : "Deny"
    }

    package var alwaysHelp: String { alwaysRule.map { "Always allow `\(KoreAlwaysRule.shown($0))`" } ?? "" }

    package var isPermission: Bool { plan == nil && questions.isEmpty && !signIn }
}

package enum Decision: Sendable {
    case allow, allowAlways, deny
    case approvePlan(autoAcceptEdits: Bool)
    case keepPlanning
    case answers([String: [String]])
}

package enum Connection: Sendable, Equatable {
    case ok
    case offline
    case retrying(attempt: Int?, of: Int?)
    case stalled
    case away(String)

    package var word: String? {
        switch self {
        case .ok: nil
        case .offline: "Offline · waiting for the network"
        case .retrying(let attempt?, let of?): "Connection unstable · retrying (\(attempt) of \(of))"
        case .retrying: "Connection unstable · retrying"
        case .stalled: "No response · the connection may have dropped"
        case .away(let words): words
        }
    }

    package var stuck: Bool {
        switch self {
        case .offline, .stalled, .away: true
        case .ok, .retrying: false
        }
    }
}

extension AgentID {
    package var sub: String? {
        if case .sub(let id) = self { return id }
        return nil
    }
}

extension Approval {
    enum CodingKeys: String, CodingKey {
        case id, title, detail, body, canAlwaysAllow, questions, plan, changes, agent, signIn, alwaysAllowNote, tool, held,
            allowNote, autoStop, retryMessage, alwaysRule, command, cwd
        case fileGuard = "deleteGuard"
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        body = try c.decodeIfPresent(String.self, forKey: .body)
        canAlwaysAllow = try c.decode(Bool.self, forKey: .canAlwaysAllow)
        questions = try c.decode([Question].self, forKey: .questions)
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        changes = try c.decodeIfPresent([FileChange].self, forKey: .changes) ?? []
        agent = try c.decodeIfPresent(AgentID.self, forKey: .agent) ?? .main
        signIn = try c.decodeIfPresent(Bool.self, forKey: .signIn) ?? false
        alwaysAllowNote = try c.decodeIfPresent(String.self, forKey: .alwaysAllowNote)
        tool = try c.decodeIfPresent(String.self, forKey: .tool)
        held = try c.decodeIfPresent([HeldSender].self, forKey: .held)
        allowNote = try c.decodeIfPresent(String.self, forKey: .allowNote)
        autoStop = try c.decodeIfPresent(Bool.self, forKey: .autoStop) ?? false
        retryMessage = try c.decodeIfPresent(String.self, forKey: .retryMessage)
        alwaysRule = try c.decodeIfPresent(String.self, forKey: .alwaysRule)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        fileGuard = try c.decodeIfPresent(Bool.self, forKey: .fileGuard) ?? false
    }

    package func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(detail, forKey: .detail)
        try c.encodeIfPresent(body, forKey: .body)
        try c.encode(canAlwaysAllow, forKey: .canAlwaysAllow)
        try c.encode(questions, forKey: .questions)
        try c.encodeIfPresent(plan, forKey: .plan)
        try c.encode(changes, forKey: .changes)
        try c.encode(agent, forKey: .agent)
        try c.encode(signIn, forKey: .signIn)
        try c.encodeIfPresent(alwaysAllowNote, forKey: .alwaysAllowNote)
        try c.encodeIfPresent(tool, forKey: .tool)
        try c.encodeIfPresent(held, forKey: .held)
        try c.encodeIfPresent(allowNote, forKey: .allowNote)
        if autoStop { try c.encode(autoStop, forKey: .autoStop) }
        try c.encodeIfPresent(retryMessage, forKey: .retryMessage)
        try c.encodeIfPresent(alwaysRule, forKey: .alwaysRule)
        try c.encodeIfPresent(command, forKey: .command)
        try c.encodeIfPresent(cwd, forKey: .cwd)
        if fileGuard { try c.encode(fileGuard, forKey: .fileGuard) }
    }
}
