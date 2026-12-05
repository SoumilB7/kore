import AgentTools
import Foundation
import KoreCore

/// Kore's own vocabulary for what happens in a chat. Each provider's backend translates its
/// CLI into these, so nothing past `Providers/` knows which CLI is talking.
package enum ChatEvent: Sendable {
    // MARK: Session

    /// Claude session id / Codex thread id: what `--resume` / `thread/resume` takes.
    case sessionIdentified(String)
    /// A title from the CLI. `rename`: the session's name, set by a rename (Claude's
    /// `system/session_title_changed`, Codex's `thread/name/updated`), which replaces any title;
    /// otherwise a generated one (Claude, after the first prompt), taken only while there's none.
    case titleChanged(String, rename: Bool = false)
    /// The name the CLI says its session has as it starts (Claude's `session_title_changed`
    /// before its first turn ends, the name in Codex's thread start): never a rename. A chat with
    /// a name keeps it, and tells its CLI (a fork carries its original's name until then).
    case titleAnnounced(String)
    /// The CLI discarded the conversation (Claude's /clear): it goes on as this session id, on a
    /// fresh transcript; the old session stays in History.
    case conversationReset(String)
    /// Models, current model and effort, and `/` commands, once the CLI has started.
    case controlsLoaded(ChatControls)
    /// The mode changed (Claude permission mode / Codex permissions preset), with who changed it.
    /// Sent only when it differs from the last one, live and in replay.
    case modeChanged(ModeChange)
    /// Providers with a plan toggle apart from their modes (Codex).
    case planModeChanged(PlanModeChange)
    /// Fast mode as the CLI reports it: when it starts, after each turn, and after a switch.
    case fastModeChanged(FastModeReport)
    /// Controls set elsewhere, not reported by a CLI: a box's chat changed from another client
    /// (its meta says them). What's there is the chat's now; nil keeps what it has.
    case controlsSet(ControlsSet)
    /// The CLI's own remote control of the chat, as it changes; nil once it's off.
    case remoteControl(RemoteControl?)
    /// Why the CLI can't offer remote control at all (Claude's `remote_control_available`);
    /// nil when it can, or can't say.
    case remoteControlUnavailable(String?)

    // MARK: Turns

    case turnStarted(TurnID, origin: TurnOrigin, at: Date)
    /// The cause of a `.cli` turn, once the transcript shows it.
    case turnOrigin(TurnID, TurnOrigin)
    /// `turn` is nil when the CLI ended a turn Kore never saw start. `duration` is the CLI's own
    /// measure when it gives one.
    case turnFinished(TurnID?, TurnOutcome, duration: Duration?)
    /// The model's safeguards refused the turn and nothing went on with another model: its
    /// failure notice offers that. Just before the turn's `turnFinished`.
    case refused(TurnID, Refusal)
    /// Every file the turn changed, at its end: a git snapshot diff in git repos, else what the
    /// CLI reported.
    case turnChanges(TurnID, [FileChange])

    // MARK: Transcript

    /// A message Kore sent while a turn ran, by the id Kore gave it: where the CLI took it.
    case queuedMessage(id: String, QueuedDelivery)
    /// Kore's own record of a message the user sent while a turn ran (`Chat` dispatches it): it
    /// waits at the transcript's end until its `.queuedMessage` says where it went.
    case messageQueued(id: String, text: String, attachments: [SentAttachment])

    /// The user's own message. `Chat` dispatches it at send time; backends emit it only in replay.
    /// `id`: its id in the CLI's history (where a fork or a rollback finds it); for one sent in
    /// this run, the id Kore sent it with.
    case userMessage(text: String, attachments: [SentAttachment], id: String? = nil)
    /// A message from another session, placed where `turn` began (at the end when nil). `id`:
    /// its id in the CLI's history, as a user message's.
    case peerMessage(from: String, text: String, turn: TurnID?, id: String? = nil)
    /// Appends to the block, creating it if the id is new.
    case text(BlockID, TextKind, String, agent: AgentID = .main)
    /// The block is where the turn's final answer starts: what's before it is the turn's work.
    case finalAnswer(BlockID, agent: AgentID = .main)
    case toolStarted(ToolCall, agent: AgentID = .main)
    /// Live output, appended.
    case toolOutput(id: String, String, agent: AgentID = .main)
    /// `output` nil keeps what streamed.
    case toolFinished(id: String, output: String?, isError: Bool, agent: AgentID = .main)
    /// The call ended because the turn was stopped: no output, not a failure.
    case toolStopped(id: String, agent: AgentID = .main)
    /// Files a tool call changed (an edit, a write, a Codex file change).
    case fileChanged(toolId: String, [FileChange], agent: AgentID = .main)
    case notice(String, isError: Bool = false)

    // MARK: Sub-agents

    case agentSpawned(AgentInfo)
    case agentProgress(id: String, AgentProgress)
    case agentFinished(id: String, AgentStatus, result: String?)
    /// A stopped or finished agent runs again (Claude's SendMessage, a Codex follow-up): the
    /// same agent, in its place, running.
    case agentResumed(id: String)
    /// How it started, learnt after its spawn (a Codex child's thread, read once).
    case agentKind(id: String, AgentKind)
    /// One still running when the turn that spawned it ended runs on in the background (a Codex
    /// child thread; Claude says so at the spawn).
    case agentBackgrounded(id: String)

    // MARK: Commands

    /// A command the chat runs apart from its turn (`ActiveCommand`): a background shell, a long
    /// foreground command, a monitor, a scheduled job. In a replay, it's followed by its end.
    case commandStarted(ActiveCommand)
    case commandChanged(id: String, CommandChange)
    /// Output a running command printed (Codex streams it), appended.
    case commandOutput(id: String, String)
    /// How it ended. A later one for the same command says more (an exit code after "failed").
    case commandEnded(id: String, ActiveCommand.State, at: Date)

    // MARK: Approvals

    case approvalRequested(Approval)
    case approvalWithdrawn(String)
    /// The turn proposed a plan to implement (Codex Plan mode): offer "Implement this plan?".
    case planReady

    // MARK: Process

    /// The CLI process ended. The next send relaunches it and resumes the session.
    case exited(status: Int32)

    /// The conversation was compacted here: a divider over its summary. `from`: the tokens in
    /// context before (Claude's `pre_tokens`). `auto`: the CLI compacted by itself (true) or was
    /// asked to (false); nil when unknown (a replayed Codex compaction). Also ends
    /// `compactionStarted`.
    case compacted(at: Date, from: Int? = nil, auto: Bool? = nil)
    /// The CLI started compacting: on `ChatBackend.compact()` (`auto` false), or by itself when
    /// the context ran full (`auto` true). `compacted`, `compactionFailed` or `compactionStopped`
    /// follows.
    case compactionStarted(auto: Bool)
    /// The summary a compaction left; the conversation goes on from it. Claude only (Codex's is
    /// encrypted), right after `.compacted`, live and in replay alike.
    case compactionSummary(String)
    case compactionFailed(String)
    /// The user's Stop ended the compaction before it was done: the conversation is as it was
    /// before it (no divider, no summary, the same context). Kore's, from how the CLI ended it.
    case compactionStopped
    /// The connection to the model, while a turn waits on it: offline (no network path), the
    /// CLI retrying a request that failed, or fine again.
    case connection(Connection)
    /// How full the context is: when the CLI comes up, after the main agent's model calls and after
    /// a compaction, and once in a replay (the last known value). Sent only when it changes.
    case contextUsage(ContextUsage)
    /// One model request's tokens, as the CLI reported it live (never in a replay). A box's chat
    /// forwards them so the Mac counts the box's work in Kore's share of the plan's limits; nothing
    /// shows them.
    case requestUsage(RequestUsage)
    /// Older conversation exists before the history shown (before a compaction):
    /// `ChatBackend.earlier()` loads it.
    case earlierHistory(Bool)

    /// A resumed session's past, in order, as one event so it lands as one change.
    case replayed([ChatEvent])
    /// The history `replayed` showed, read again whole and found different (a long transcript's
    /// newest page is read from its end first): the transcript is built again from it, keeping
    /// what came after the replay.
    case historyReplaced([ChatEvent])
}

/// A box chat's model, effort and "Allow commands in Plan" as its box keeps them (`controlsSet`).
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

/// Who changed a mode.
package enum ModeSource: Sendable, Equatable {
    /// The mode a session started or resumed in: not a change anyone made.
    case session
    /// From Kore (the mode menu, Shift+Tab, `/plan`), or between turns in another client.
    case user
    /// The agent's doing, and why: which agent called the tool (main, or a sub-agent's id).
    case agent(ModeCause, AgentID)
    /// Kore asked for a mode and the CLI kept `mode` instead.
    case refused
}

package enum ModeCause: String, Sendable, Equatable, Codable {
    /// It started planning (Claude's EnterPlanMode).
    case enteredPlanMode = "enteredPlanMode"
    /// Its plan was approved (Claude's ExitPlanMode accepted): plan mode left for the chosen mode.
    case planApproved = "planApproved"
    /// The CLI changed it with no call Kore saw.
    case other = "other"
}

package struct ModeChange: Sendable, Equatable, Codable {
    /// The provider's mode id ("plan", "acceptEdits", "fullAccess", …).
    package let mode: String
    /// nil for the first mode a chat learns.
    package let previous: String?
    package let source: ModeSource
    /// The CLI's own time in replay (the transcript entry); when it was reported, live.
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
    /// Tokens in context now.
    package let used: Int
    /// What the fill is measured against, as each CLI's own extension does: Claude's effective
    /// window (contextWindow − min(maxOutputTokens, 20k) − 13k, where it auto-compacts), Codex's
    /// model context window. nil until the CLI says.
    package let window: Int?
    /// The CLI compacts by itself when `used` reaches `window`; nil when it doesn't say.
    package let autoCompacts: Bool?
    package let at: Date
    /// Kore's estimate, not the CLI's reading (an imported chat before its first turn): shown
    /// with "~", and the CLI's first report replaces it.
    package var approximate = false

    package init(used: Int, window: Int?, autoCompacts: Bool?, at: Date) {
        self.used = used
        self.window = window
        self.autoCompacts = autoCompacts
        self.at = at
    }
}

/// One model request's tokens (`ChatEvent.requestUsage`). `id` is the request's own (Claude's
/// message id; Codex's thread and running total), the same for every copy of it. Codex counts its
/// cached input inside `input`, and has no cache writes.
package struct RequestUsage: Sendable, Equatable, Codable {
    package var id: String
    package var at: Date
    package var model: String?
    /// The sub-agent that made it; nil for the chat's own.
    package var agent: String?
    package var input: Int
    package var output: Int
    package var cacheRead: Int
    package var cacheWrite5m: Int
    package var cacheWrite1h: Int
    /// The login it ran on (`PlanSnapshot.account`), as the chat's last plan report named it;
    /// nil while unknown. A box sends it so the Mac counts the request for that login.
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

/// Where a message sent while a turn ran went (`ChatBackend.send(_:files:queued:id:)`).
package enum QueuedDelivery: Sendable, Equatable {
    /// The CLI took it into the running turn, after `after` (the last main tool call or text
    /// block; nil when the turn had none yet).
    case inTurn(after: String?)
    /// It started this next turn (its `.turnStarted` follows, origin `.user`).
    case nextTurn(TurnID)
    /// Stop dropped it before the CLI took it: its text goes back to the composer.
    case dropped
}

package typealias TurnID = String
package typealias BlockID = String

/// Who produced something: the chat's own agent, or a sub-agent it spawned (Claude task id /
/// Codex child thread id).
package enum AgentID: Hashable, Sendable {
    case main
    case sub(String)
}

/// Why a turn started. `.cli` is a turn the CLI started itself whose cause isn't known yet.
package enum TurnOrigin: String, Sendable, Equatable, Codable {
    case user = "user", cli = "cli", schedule = "schedule", agentFinished = "agentFinished", peer = "peer"
}

package enum TextKind: String, Sendable, Equatable, Codable {
    case answer = "answer", thinking = "thinking", plan = "plan"
}

package enum TurnOutcome: Sendable, Equatable {
    case completed, interrupted
    case failed(String)
    /// The CLI's login was refused (Claude's `authentication_failed`, Codex's 401): the CLI's
    /// own line.
    case authFailed(String)
    /// The plan's limit was hit: the CLI's line, and when the limit resets when it said.
    case limited(String, resetsAt: Date?)
    /// It failed while the Mac slept, or just after it woke (`Chat` decides): the CLI's line.
    case slept(String)
}

/// A tool call, already worded for display.
package struct ToolCall: Sendable, Codable {
    /// Claude tool_use id / Codex item id.
    package let id: String
    /// "Bash", "Edit", "Run", "Search", "server.tool"…
    package let name: String
    /// The one input worth showing: a command, a path relative to the folder, a query.
    package let detail: String
    /// The whole input, for an expanded view: a full command, or the input pretty-printed.
    package var input: String? = nil
    /// The tool's own description of the call (Claude's Bash and Agent `description`).
    package var description: String? = nil
    /// The file a file tool works on (absolute).
    package var path: String? = nil
    /// Only reads, searches or lists: consecutive ones group into "Explored N".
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

/// An attachment as a transcript shows it. Images travel as bytes; views make thumbnails lazily.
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
    /// Claude's fast mode, Codex's fast service tier.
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

/// Fast mode as the CLI says it is.
/// The CLI's own remote control of a chat (`/` → Remote control): the claude CLI's link to
/// claude.ai/code and the Claude app, the codex CLI's to its remote clients. Their accounts carry
/// it; Kore only turns it on and off, and shows it.
package struct RemoteControl: Sendable, Equatable, Codable {
    package enum State: Sendable, Equatable {
        case connecting, connected
        /// The CLI's reason.
        case failed(String)
    }

    package var state: State
    /// Where the chat is picked up: "claude.ai/code", or the name the codex CLI gives this Mac.
    package var place: String?
    /// The codex CLI's short code that pairs a new remote client, while it's valid.
    package var code: String?

    package init(state: State, place: String? = nil, code: String? = nil) {
        self.state = state
        self.place = place
        self.code = code
    }

    /// The mark's one line: "Remote control · claude CLI · claude.ai/code".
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
    /// On, at standard speed for now after a rate limit (Claude's cooldown).
    package var paused = false
    /// Whether the account can have it; nil when this report can't say, which keeps what an
    /// earlier one said.
    package var offered: Bool?
    /// A user-facing reason from the CLI's reported blocker, never its raw identifier.
    package var unavailable: String?

    package init(on: Bool, paused: Bool = false, offered: Bool?, unavailable: String? = nil) {
        self.on = on
        self.paused = paused
        self.offered = offered
        self.unavailable = unavailable
    }
}

/// An entry in the `/` menu. Picking it inserts `insertion` into the draft.
package struct SlashCommand: Identifiable, Hashable, Sendable, Codable {
    /// `kore`: Kore's own entries (Usage, Account), which open a popup and send the CLI nothing.
    package enum Kind: String, Sendable, Codable { case command = "command", skill = "skill", kore = "kore" }
    package let name: String
    package let description: String
    package let hint: String
    package let kind: Kind
    /// The SF Symbol drawn where the sigil goes (Kore's entries).
    package let glyph: String?
    /// A Kore switch that's on (Remote control): checked in the menu.
    package var on = false
    /// A Kore entry this chat's CLI can't do: shown dim, with the reason as its description.
    package var unavailable = false
    /// A Kore entry's own label, where its name isn't one ("Disconnect <companion>").
    package var title: String?
    package var id: String { name }
    /// Claude runs `/name`; Codex invokes skills by mentioning `$name`.
    package var insertion: String { kind == .skill ? "$\(name) " : "/\(name) " }

    package init(name: String, description: String, hint: String, kind: Kind, glyph: String? = nil) {
        self.name = name
        self.description = description
        self.hint = hint
        self.kind = kind
        self.glyph = glyph
    }

    /// What the command does in a few words, for the menu's row; the whole description is its
    /// tooltip. The CLIs' descriptions run to sentences ("Deep research harness — fan-out web
    /// searches, …"): the source tag goes, then everything after the first clause, then, while
    /// it is still long, everything from the first joining word.
    package var summary: String { Self.summary(of: description) }

    package static func summary(of description: String) -> String {
        var text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        // "(plugin) Analyze …" and "… (user)": where it comes from, not what it does.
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

    /// Longer than this, a summary is cut at its first joining word.
    package static let summaryLength = 32
}

// MARK: - Sub-agents

/// How a sub-agent starts: with the chat's whole conversation (a fork), or from its brief alone
/// (fresh).
package enum AgentKind: String, Sendable, Codable {
    case fork, fresh
}

package struct AgentInfo: Sendable, Codable {
    package let id: String
    /// The agent whose tool call spawned it.
    package let parent: AgentID
    /// The spawning tool call (Claude's Agent tool_use, Codex's spawn item), where its card goes.
    package let toolId: String?
    /// What it was asked to do, in a few words (Claude's description, Codex's agent path).
    package let name: String
    /// Claude's subagent_type; nil for Codex.
    package let type: String?
    package let model: String?
    package let prompt: String?
    /// Runs on after its spawning call returns (Claude `run_in_background`). A Codex child thread
    /// becomes one when it outlives its parent's turn (`agentBackgrounded`).
    package let background: Bool
    /// Fork or fresh; nil while the CLI hasn't said (a Codex child before its thread is read: `agentKind`).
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
    /// Its tokens were read from its transcript, not reported (Claude's agents ended by their
    /// files): "~239k".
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

// MARK: - Approvals

/// Something the CLI waits on the user for: a permission, questions, or a plan.
package struct Approval: Identifiable, Sendable, Codable {
    package struct Option: Sendable, Codable {
        package let label: String
        package let description: String
        /// What picking it would look like (Claude's `preview`): monospace text, nil for none.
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
        /// The CLI's short name for it (`header`), for the card's tabs; empty when it sent none.
        package let header: String
        package let options: [Option]
        /// Any number of options can be picked (Claude's multiSelect).
        package let multiple: Bool
        /// What's typed is hidden as it's typed (a Codex secret).
        package let secret: Bool
        /// It takes a typed answer, Other (always for Claude; Codex's isOther).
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

        /// Its tab's name: the header, else the question's first words, else "Q<n>".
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

        /// A header-less tab's name stops at about this many characters, on a word.
        package static let tabNameMax = 16
    }

    package let id: String
    package let title: String
    package let detail: String?
    package let body: String?
    package let canAlwaysAllow: Bool
    /// Non-empty means render as a question card.
    package let questions: [Question]
    /// Set for Claude's ExitPlanMode: the plan awaiting "Ready to code?".
    package var plan: String? = nil
    /// The edit being asked about, when it is one.
    package var changes: [FileChange] = []
    /// A sub-agent asking, for the card's header.
    package var agent: AgentID = .main
    /// A sign-in or an MCP server's own request: Kore never answers it for the user.
    package var signIn = false
    /// Why Always allow is offered but can't be picked here (a box's chat sets it on the box
    /// itself): the card shows it dim, saying so. Nil where it can, or isn't offered.
    package var alwaysAllowNote: String? = nil
    /// What asks: Claude's tool name, or Codex's approval kind (`commandExecution`,
    /// `commandExecution.network`, `fileChange`, `permissions`).
    package var tool: String? = nil
    /// Cross-session messages the CLI held (`ClaudePeerHolds`): who says they sent them. Set,
    /// this is that card, not the CLI's: Allow lets them in, Deny refuses them.
    package var held: [HeldSender]? = nil
    /// Why Allow can't be picked here (a hold a flag can't lift): the card shows it dim, saying so.
    package var allowNote: String? = nil
    /// A call Auto asks a person about (the CLI's safety check or classifier asking in place, a
    /// Codex review) or Claude stopped for (`ClaudeAutoStops`): Allow reads Run once; a person
    /// runs it, or another chat's agent at Auto with Window or above (`arsenalRunAutoAsk`),
    /// never a critical removal.
    package var autoStop = false
    /// Run once's follow-up (a Codex review's one retry): sent once the answer's in, when the chat
    /// is idle, so the agent tries it again.
    package var retryMessage: String? = nil
    /// What its Always allow keeps: a Claude `Bash(…)` rule's content (`sudo apt install *`,
    /// `KoreAlwaysRule`) or Codex's proposed prefix (`sudo apt install *`), shown on the button.
    package var alwaysRule: String? = nil
    /// An Auto-asks card's shell command and the folder it runs in, for Arsenal's check that it
    /// isn't a critical removal (`KoreAlwaysRule.critical`). Nil where it isn't a command.
    package var command: String? = nil
    package var cwd: String? = nil
    /// A helper chat's delete or replace (`HelperFileGuard`): only the owner allows it, never an agent.
    package var fileGuard = false

    package struct HeldSender: Equatable, Sendable, Codable {
        /// Its address (`uds:/tmp/cc-socks/<pid>.sock`) and name, as it gave them.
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

    /// The same ask without Always allow (a box's chat: Always allow is set on the box itself).
    /// `note`: why, shown on the dim button where the CLI offered it.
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

    /// What Deny reads: Dismiss on a "Claude stopped" card (the CLI already refused the call), OK
    /// on another refusal that only says why, else Deny.
    package var denyLabel: String {
        if id.hasPrefix(ClaudeAutoStops.idPrefix) { return "Dismiss" }
        return autoStop && allowNote != nil ? "OK" : "Deny"
    }

    /// Always allow's tooltip: the rule it keeps, as it reads (`Always allow `sudo apt install …``).
    package var alwaysHelp: String { alwaysRule.map { "Always allow `\(KoreAlwaysRule.shown($0))`" } ?? "" }

    /// A plain permission (a command, tool, file or web access): not a plan, questions or a sign-in.
    package var isPermission: Bool { plan == nil && questions.isEmpty && !signIn }
}

package enum Decision: Sendable {
    case allow, allowAlways, deny
    /// Claude's "Ready to code?": approve the plan, optionally switching to Accept edits.
    case approvePlan(autoAcceptEdits: Bool)
    case keepPlanning
    /// Keyed by `Approval.Question.id`: the options picked, or what was typed under Other.
    case answers([String: [String]])
}

/// How a turn's connection to its model stands (`ChatEvent.connection`).
package enum Connection: Sendable, Equatable {
    case ok
    case offline
    /// The CLI's own retry of a request that failed: which try of how many, when it says.
    case retrying(attempt: Int?, of: Int?)
    /// Online, waiting on the model, and nothing heard for `Chat.stallAfter` (Kore's watchdog):
    /// the connection likely died without the CLI noticing.
    case stalled
    /// The box the chat runs on can't be reached: the words its cue says ("mybox offline · 14:32").
    case away(String)

    /// What the running turn's spinner says for it; nil when fine.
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

    /// Offline or stalled: the spinner holds still and the tab shows ⚠. Retrying is the CLI at
    /// work, and keeps moving.
    package var stuck: Bool {
        switch self {
        case .offline, .stalled, .away: true
        case .ok, .retrying: false
        }
    }
}

extension AgentID {
    /// The sub-agent's id; nil for the chat's own agent.
    package var sub: String? {
        if case .sub(let id) = self { return id }
        return nil
    }
}

extension Approval {
    enum CodingKeys: String, CodingKey {
        case id, title, detail, body, canAlwaysAllow, questions, plan, changes, agent, signIn, alwaysAllowNote, tool, held,
            allowNote, autoStop, retryMessage, alwaysRule, command, cwd
        // Its name on the wire and on disk from before it covered replacing too.
        case fileGuard = "deleteGuard"
    }

    // Written by hand only so `autoStop` (0.3.3) is optional on the wire: an older box or phone
    // sends approvals without it, and a card that isn't one leaves it out.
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
