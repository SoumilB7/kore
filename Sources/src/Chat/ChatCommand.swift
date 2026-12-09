import Foundation
import KoreCore

/// One call of a `ChatBackend`, as a value: what a chat on another machine (a box) asks of its
/// real backend there (link 1.5, `chat.call`). One case per call that crosses; the calls that stay
/// on this side (`start`, `close`, the account change's) have none.
///
/// On the wire: `{"type": <tag>, <field>: …}`, written out in `ChatEvent+Coding.swift`. A tag a
/// peer doesn't know reads as `.unknown(tag)`, which is refused.
package enum ChatCommand: Sendable {
    /// `files`: uploaded already, by the blob ids the box gave them.
    case send(text: String, files: [CallFile], queued: String?, id: String?)
    case interrupt
    case respond(approval: String, decision: Decision)
    case setMode(String)
    case setPlanMode(Bool)
    case setModel(String)
    case setEffort(String)
    case setFastMode(Bool)
    case rename(String)
    case stopAgent(String)
    case stopCommand(String)
    case backgroundCommand(String)
    case commandOutput(String)
    case watchCommands(Bool)
    case agentHistory(String)
    case fork(message: String?, text: String)
    case forkAtEnd
    case rollback(message: String?, text: String)
    /// After a rollback, the files its cut turns changed: what putting them back would do
    /// (`apply` false), or put back (`ChatBackend.restorePlan` / `restoreFiles`).
    case restoreFiles(apply: Bool)
    /// `turns` nil: the next page (`earlier()`); else `earlier(turns:)`.
    case earlier(turns: Int?)
    case earlierMessages
    /// A page of history for find (`ChatBackend.history`), read without moving `earlier`; a box
    /// that lists it in its calls takes it.
    case history(before: String?, turns: Int)
    case unloadPoint(message: String?, text: String)
    case unloaded(to: String)
    case compact(instructions: String)
    case usage
    case useReset(credit: String?, attempt: UUID)
    case setRemoteControl(Bool)
    case relaunch(reason: String)
    case listModels
    /// The chat's tab closed: it leaves the box's windows and its CLI ends (not a backend call).
    case close
    /// A row the client's chat showed of its own (a typed /compact): the box's chat and log keep it.
    case keepRow(text: String, id: String)
    /// 1.9: the chat's auto-compact point (a percentage; nil for off), kept by the box with the
    /// chat, so its own compaction and every client use it.
    case setAutoCompact(Int?)
    /// 1.9: the composer's draft, kept by the box with the chat (empty clears it).
    case setDraft(String)
    /// 0.3.14 (D5): the draft's pictures, the whole list (a removal here is one everywhere); a
    /// file the box doesn't hold yet names its upload (`blob`). Its value's `bool`: it changed.
    case setDraftFiles([DraftFile])
    /// 1.9: the draft the box keeps for the chat (its value's `text`).
    case draft
    /// 1.9: the chat's Arsenal tier on the client (`watch`, `own`, `drive`; nil for off), said
    /// when it changes, so the box's state and other clients show it. `until`, with `device`: when
    /// it ends (ms since 1970; 0.3.13), the box ending it then itself. `rev` (0.3.13): the tier's
    /// version the client last saw (`ChatMeta.arsenalRev`): a raise from an older one is refused,
    /// as the box is the tier's one writer; a lowering always goes.
    case setArsenal(String?, until: Int64? = nil, rev: Int? = nil)
    /// "Allow commands in Plan" for the chat, kept by the box with it: its chat answers each
    /// permission while planning, and every client shows the switch.
    case setPlanAllow(Bool)
    /// 0.3.14: the owner takes back an Always rule an agent kept (`AgentRules.revoke`).
    case revokeAgentRule(String)
    /// The chat an Arsenal chat opened it from (nil: the owner took it over), kept by the box with
    /// it: while it has one, what deletes or replaces files asks the owner first (`HelperFileGuard`).
    /// `saw`: the take-over generation the client saw (`ChatMeta.openerGen`; 0.3.14). One said
    /// before a later take-over isn't taken; a take-over (nil) always is.
    case setOpener(ArsenalOpener?, saw: Int? = nil)
    /// A tag this side doesn't know.
    case unknown(String)

    /// Its tag on the wire, also what logs and refusals name it by.
    package var name: String {
        switch self {
        case .send: "send"
        case .interrupt: "interrupt"
        case .respond: "respond"
        case .setMode: "setMode"
        case .setPlanMode: "setPlanMode"
        case .setModel: "setModel"
        case .setEffort: "setEffort"
        case .setFastMode: "setFastMode"
        case .rename: "rename"
        case .stopAgent: "stopAgent"
        case .stopCommand: "stopCommand"
        case .backgroundCommand: "backgroundCommand"
        case .commandOutput: "commandOutput"
        case .watchCommands: "watchCommands"
        case .agentHistory: "agentHistory"
        case .fork: "fork"
        case .forkAtEnd: "forkAtEnd"
        case .rollback: "rollback"
        case .restoreFiles: "restoreFiles"
        case .earlier: "earlier"
        case .earlierMessages: "earlierMessages"
        case .history: "history"
        case .unloadPoint: "unloadPoint"
        case .unloaded: "unloaded"
        case .compact: "compact"
        case .usage: "usage"
        case .useReset: "useReset"
        case .setRemoteControl: "setRemoteControl"
        case .relaunch: "relaunch"
        case .listModels: "listModels"
        case .close: "close"
        case .keepRow: "keepRow"
        case .setAutoCompact: "setAutoCompact"
        case .setDraft: "setDraft"
        case .setDraftFiles: "setDraftFiles"
        case .draft: "draft"
        case .setArsenal: "setArsenal"
        case .setPlanAllow: "setPlanAllow"
        case .revokeAgentRule: "revokeAgentRule"
        case .setOpener: "setOpener"
        case .unknown(let tag): tag
        }
    }

    /// Every call's tag (what a box lists as its capabilities, less what its policy refuses).
    package static let tags = [
        "send", "interrupt", "respond", "setMode", "setPlanMode", "setModel", "setEffort", "setFastMode", "rename", "stopAgent", "stopCommand",
        "backgroundCommand", "commandOutput", "watchCommands", "agentHistory", "fork", "forkAtEnd", "rollback", "earlier", "earlierMessages",
        "history", "unloadPoint", "unloaded", "compact", "usage", "useReset", "setRemoteControl", "relaunch", "listModels", "close", "keepRow",
        "setAutoCompact", "setDraft", "setDraftFiles", "draft", "setArsenal", "setPlanAllow", "setOpener", "revokeAgentRule",
    ]

    /// Reads a command; one whose tag (or shape) this side doesn't know is `.unknown`, never a
    /// failure.
    package static func decode(_ decoder: any Decoder) -> ChatCommand {
        if let command = try? ChatCommand(from: decoder) { return command }
        let tag = try? decoder.container(keyedBy: AnyKey.self).decode(String.self, forKey: AnyKey(stringValue: "type"))
        return .unknown(tag ?? "")
    }
}

/// A file a forwarded message carries: uploaded to the box first, named there by its blob id.
package struct CallFile: Sendable, Codable, Equatable {
    package var blob: String
    package var name: String
    package var kind: AttachmentKind
    /// 1.8: a file already on the box, by its path (in a served folder), in place of an upload;
    /// `blob` is empty then.
    package var path: String?

    package init(blob: String, name: String, kind: AttachmentKind, path: String? = nil) {
        self.blob = blob
        self.name = name
        self.kind = kind
        self.path = path
    }
}

/// What a forwarded call gives back: the one field its call returns.
package struct CallValue: Sendable, Codable {
    package var bool: Bool?
    package var text: String?
    package var events: [ChatEvent]?
    package var more: Bool?
    /// `fork`'s: the session and message the fork starts from; nil fields for `.fresh`.
    package var forkFrom: String?
    package var forkAt: String?
    package var messages: [EarlierMessage]?
    package var unloadEarlier: String?
    package var models: [ModelOption]?
    package var reading: PlanReading?
    package var outcome: PlanResetOutcome?
    /// `restoreFiles`'s: the files, by what a restore does or did to each.
    package var restore: FileRestorePlan?

    package init() {}
}

/// Any key, for reading a tag that isn't known.
package struct AnyKey: CodingKey {
    package var stringValue: String
    package var intValue: Int?
    package init(stringValue: String) { self.stringValue = stringValue }
    package init?(intValue: Int) {
        stringValue = String(intValue)
        self.intValue = intValue
    }
}
