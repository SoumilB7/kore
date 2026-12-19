import Foundation
import KoreCore
import src

@MainActor
package final class HostServices: ChatServices {
    package var onEvent: ((Chat, ChatEvent) -> Void)?
    var onTranscript: ((Chat) -> Void)?
    var onModels: ((String, [ModelOption]) -> Void)?
    package var backend: (ProviderDescriptor, BackendOptions) -> any ChatBackend = { $0.makeBackend($1) }
    var accountEnvironment: ((String?) throws -> [String: String])?
    var codexEnvironment: (() throws -> [String: String])?

    package var instructions: URL?
    package var modelScope: String?
    package var agentTools: Bool { false }
    package var server: ((Chat) -> KoreReach.Server?)?
    package func agentServer(_ chat: Chat) -> KoreReach.Server? { server?(chat) }

    package init() {}

    nonisolated package static var machine: String {
        #if os(macOS)
        "a Mac"
        #else
        "a Linux machine"
        #endif
    }

    nonisolated package static func instructions(host: String, machine: String = machine) -> String {
        "This chat runs on \(host), \(machine), through kore-host, whether or not Kore on the user's Mac or phone is connected; "
            + "they see it there as a tab when one is. "
            + "Kore's tools act only while the user has Arsenal on for this chat; otherwise a tool says how to turn it on."
    }

    static let toolInstructions = """
        Kore gives you `kore_app` tools (and a `kore` command on PATH) to act on Kore: on this machine's chats, and on the user's \
        Mac's while Kore there is connected. kore_new_chat opens a new tab with a claude \
        or codex chat (on this machine, or with place mac on the Mac), kore_send sends a message to another chat, \
        kore_list_chats and kore_read_chat read chats, kore_set_model changes this chat's model, and more. \
        Ordinary coding needs none of them. Use them when the user asks for something in Kore, such as another tab \
        or agent. They work only at a tier that covers the request (Read, Window, Workspace, Device); otherwise a \
        tool answers how the user changes it: tell the user that. Never run the claude or codex CLI yourself in place \
        of a Kore chat.
        """

    package var folderTrust: FolderTrust?
    var sides: HostSides?

    package func makeBackend(_ provider: ProviderDescriptor, _ options: BackendOptions) -> any ChatBackend {
        var options = options
        if let folderTrust {
            let folder = options.folder
            options.restricted = { folderTrust.isRestricted(folder) }
        }
        if let side = sides?.side(of: HostDaemon.standard(options.folder.path))?.side, let notes = instructions?.deletingLastPathComponent() {
            options.instructions = SyncedNote.file(adding: options.instructions, other: side.name ?? "a Mac", in: notes.appendingPathComponent("notes"))
        }
        return backend(provider, options)
    }
    var onPlanWindows: ((String, PlanSnapshot?) -> Void)?
    package func planWindows(_ cli: String, _ snapshot: PlanSnapshot?) { onPlanWindows?(cli, snapshot) }
    package func makeTranscript() -> any ChatTranscript { HostTranscript() }
    package func makeViewState() -> AnyObject { HostViewState.shared }
    package func register(_ chat: Chat) {}
    package func closed(_ chat: Chat) {}
    package func refreshAccount(_ cli: String) {}
    package func modelsListed(_ cli: String, _ models: [ModelOption]) { onModels?(cli, models) }
    package func arsenalFollowMode(_ chat: Chat) {}
    var onAlwaysKept: ((Chat) -> Void)?
    package func alwaysKept(_ chat: Chat) { onAlwaysKept?(chat) }
    var onTierNote: ((Chat) -> String?)?
    package func tierNote(_ chat: Chat) -> String? { onTierNote?(chat) }
    package var agentRulesHome: URL?
    var onAgentRulesChanged: ((Chat) -> Void)?
    package func agentRulesChanged(_ chat: Chat) { onAgentRulesChanged?(chat) }
    package func tap(_ chat: Chat, _ event: ChatEvent) { onEvent?(chat, event) }
    package func transcriptReplaced(_ chat: Chat) { onTranscript?(chat) }
    var onRollback: ((Chat, [ChatEvent], Bool) -> Void)?
    package func rolledBack(_ chat: Chat, to events: [ChatEvent], more: Bool) { onRollback?(chat, events, more) }
    package func log(_ name: String, _ fields: KeyValuePairs<String, String?>) {}
    package var timeReplay: Bool { false }
    package func logReplay(_ took: Duration) {}
    package var isOnline: Bool { true }
    package var networkChanged: Notification.Name { Notification.Name("KoreHostNetworkChanged") }
    package func online() async {}
    package var awakeClock: (any AwakeClock)? { nil }
    package var stayingAwake: Bool { false }
    package func stayAwakeForReset() -> Bool { false }
    package func releaseAwake(besides chat: Chat) {}
    package func sleptThrough(since date: Date) -> Bool { false }
    package func attachments(_ urls: [URL]) -> [Attachment] {
        urls.map { Attachment(name: $0.lastPathComponent, kind: Attachments.kind(of: $0), url: $0, imageData: nil, look: nil) }
    }
    package func reattach(_ sent: [Attachment]) -> [Attachment] {
        sent.filter { $0.url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    }
}

final class HostViewState: Sendable {
    static let shared = HostViewState()
}
