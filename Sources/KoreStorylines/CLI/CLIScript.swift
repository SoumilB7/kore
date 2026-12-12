import Foundation
import KoreCore
import KoreUI
import src

package struct CLIScript: Sendable {
    package var start: [Beat]
    package var turns: [[Beat]]
    package var compact: [Beat]
    package var agents: [String: [ChatEvent]]
    package var usage: UsageAnswer?
    package var deaf = false
    package var observedAgents: Set<String> = []
    package var remote: [Beat] = []
    var holdLaunch = false
    var holdRollback = false
    var failedStarts = 0
    var startError = #"{"type":"error","message":"The CLI is being updated. Try again in a moment."}"#
    package var unreadable = false

    package init(
        start: [Beat] = [.controls()], turns: [[Beat]] = [], compact: [Beat] = CLIScript.compaction(), agents: [String: [ChatEvent]] = [:],
        usage: UsageAnswer? = nil
    ) {
        self.start = start
        self.turns = turns
        self.compact = compact
        self.agents = agents
        self.usage = usage
    }

    package static let echo = CLIScript()

    package static func compaction(summary: String = "The conversation so far, in brief.") -> [Beat] {
        [.event(.compactionStarted(auto: false)), .event(.compacted(at: Date(), auto: false)), .event(.compactionSummary(summary))]
    }

    static let heldCompaction: [Beat] = [.compaction(auto: false, hold: true)]
}

package enum UsageAnswer: Sendable {
    case claude(account: JSONValue, usage: JSONValue)
    case codex(account: JSONValue, rateLimits: JSONValue, consume: JSONValue? = nil, afterReset: JSONValue? = nil)
    case fails(String)
}

package enum Beat: Sendable {
    case event(ChatEvent)
    case stream(TextKind, String, chunk: Int = 8, agent: AgentID = .main)
    case startTurn
    case remotePrompt(String)
    case finishTurn(TurnOutcome)
    case refuse(Refusal)
    case tool(name: String, detail: String, output: String? = nil, isError: Bool = false, wait: Call? = nil)
    case wait(Call)
    case approval(Approval, allow: [Beat], deny: [Beat])
    case takeQueued
    case bash(String)
    case fileEdit(path: String, content: String)
    case agent(id: String, name: String, says: String, result: String? = "Done")
    case context(used: Int, window: Int? = 200_000)
    case compaction(auto: Bool, summary: String = "The conversation so far, in brief.", hold: Bool = false)

    package static func answer(_ text: String) -> [Beat] {
        [.stream(.answer, text)]
    }

    package static func controls(model: String = "haiku", commands: [SlashCommand] = []) -> Beat {
        .event(.controlsLoaded(ChatControls(
            models: [ModelOption(id: model, name: model.capitalized, resolved: model, efforts: ["low", "medium", "high"])],
            model: model, effort: "medium", commands: commands)))
    }
}

extension CLIScript {
    package static func reply(_ text: String) -> [Beat] {
        [.startTurn] + Beat.answer(text) + [.finishTurn(.completed)]
    }
}

package enum Call: Sendable, Equatable {
    case send(String)
    case note(String)
    case queued(String)
    case interrupt
    case respond(approval: String, allowed: Bool)
    case setMode(String)
    case setPlanMode(Bool)
    case setModel(String)
    case setEffort(String)
    case setFastMode(Bool)
    case rename(String)
    case stopAgent(String)
    case stopCommand(String)
    case backgroundCommand(String)
    case compact
    case usage
    case listModels
    case useReset(credit: String?)
    case fork(message: String?)
    case rollback(message: String?)
    case earlier
    case setRemoteControl(Bool)
    case relaunch
    case restarted
    case launched
    case startFailed
    case release

    func satisfies(_ wanted: Call) -> Bool {
        switch (self, wanted) {
        case (.send(let a), .send(let b)), (.queued(let a), .queued(let b)): b.isEmpty || a == b
        case (.stopAgent(let a), .stopAgent(let b)): b.isEmpty || a == b
        case (.respond(let a, _), .respond(let b, _)): a == b
        default: self == wanted
        }
    }
}
