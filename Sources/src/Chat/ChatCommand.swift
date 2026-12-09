import Foundation
import KoreCore

package enum ChatCommand: Sendable {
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
    case restoreFiles(apply: Bool)
    case earlier(turns: Int?)
    case earlierMessages
    case history(before: String?, turns: Int)
    case unloadPoint(message: String?, text: String)
    case unloaded(to: String)
    case compact(instructions: String)
    case usage
    case useReset(credit: String?, attempt: UUID)
    case setRemoteControl(Bool)
    case relaunch(reason: String)
    case listModels
    case close
    case keepRow(text: String, id: String)
    case setAutoCompact(Int?)
    case setDraft(String)
    case setDraftFiles([DraftFile])
    case draft
    case setArsenal(String?, until: Int64? = nil, rev: Int? = nil)
    case setPlanAllow(Bool)
    case revokeAgentRule(String)
    case setOpener(ArsenalOpener?, saw: Int? = nil)
    case unknown(String)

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

    package static let tags = [
        "send", "interrupt", "respond", "setMode", "setPlanMode", "setModel", "setEffort", "setFastMode", "rename", "stopAgent", "stopCommand",
        "backgroundCommand", "commandOutput", "watchCommands", "agentHistory", "fork", "forkAtEnd", "rollback", "earlier", "earlierMessages",
        "history", "unloadPoint", "unloaded", "compact", "usage", "useReset", "setRemoteControl", "relaunch", "listModels", "close", "keepRow",
        "setAutoCompact", "setDraft", "setDraftFiles", "draft", "setArsenal", "setPlanAllow", "setOpener", "revokeAgentRule",
    ]

    package static func decode(_ decoder: any Decoder) -> ChatCommand {
        if let command = try? ChatCommand(from: decoder) { return command }
        let tag = try? decoder.container(keyedBy: AnyKey.self).decode(String.self, forKey: AnyKey(stringValue: "type"))
        return .unknown(tag ?? "")
    }
}

package struct CallFile: Sendable, Codable, Equatable {
    package var blob: String
    package var name: String
    package var kind: AttachmentKind
    package var path: String?

    package init(blob: String, name: String, kind: AttachmentKind, path: String? = nil) {
        self.blob = blob
        self.name = name
        self.kind = kind
        self.path = path
    }
}

package struct CallValue: Sendable, Codable {
    package var bool: Bool?
    package var text: String?
    package var events: [ChatEvent]?
    package var more: Bool?
    package var forkFrom: String?
    package var forkAt: String?
    package var messages: [EarlierMessage]?
    package var unloadEarlier: String?
    package var models: [ModelOption]?
    package var reading: PlanReading?
    package var outcome: PlanResetOutcome?
    package var restore: FileRestorePlan?

    package init() {}
}

struct AnyKey: CodingKey {
    package var stringValue: String
    package var intValue: Int?
    package init(stringValue: String) { self.stringValue = stringValue }
    package init?(intValue: Int) {
        stringValue = String(intValue)
        self.intValue = intValue
    }
}
