import Foundation
import HostClient
import KoreCore
import src

@MainActor
final class AppChatServices: ChatServices {
    static let shared = AppChatServices()

    func makeBackend(_ provider: ProviderDescriptor, _ options: BackendOptions) -> any ChatBackend {
        var options = options
        let folder = options.folder
        options.restricted = { FolderTrust.shared.isRestricted(folder) }
        if let pair = SyncPairs.all().first(where: { SyncPairs.within(folder.standardizedFileURL.path, $0.mac) }) {
            options.instructions = SyncedNote.file(adding: options.instructions, other: NodeNames.name(pair.alias), in: HostCache.root().appendingPathComponent("notes"))
        }
        if let seam = StorylineSeams.backend { return seam(provider.id, options) }
        return FeedBackend.enabled ? FeedBackend(options) : provider.makeBackend(options)
    }

    func heldHere(_ chat: Chat) -> String? { MacSides.resuming.contains(ObjectIdentifier(chat)) ? nil : MacSides.shared.held(chat.folder) }

    func planWindows(_ cli: String, _ snapshot: PlanSnapshot?) {
        UsageCues.shared.take(cli, snapshot: snapshot)
    }

    var agentTools: Bool { true }

    var restsIdleCLI: Bool { true }

    var instructions: URL? { nil }

    func makeTranscript() -> any ChatTranscript { TranscriptStore() }

    func makeViewState() -> AnyObject { ChatViewState() }

    func register(_ chat: Chat) {
        AccountStore.shared.register(chat)
        StayAwake.register(chat)
        ResourceGuardApp.register(chat)
        chat.ownPopups()
        chat.takesReports = { [weak chat] in chat?.arsenal != nil }
        Task { @MainActor [weak chat] in
            if let chat { Arsenal.shared.restore(chat) }
        }
    }

    func closed(_ chat: Chat) {
        Arsenal.shared.closed(chat)
        AgentTaps.closed?(chat)
    }

    func refreshAccount(_ cli: String) {
        Task { await AccountStore.shared.refresh(cli) }
    }

    func modelsListed(_ cli: String, _ models: [ModelOption]) { ArsenalModels.record(cli, models) }

    func alwaysKept(_ chat: Chat) { Workspace.alwaysKept(chat) }
    var agentRulesHome: URL? { KoreFolders.support }
    func agentRulesChanged(_ chat: Chat) { Workspace.agentRulesChanged(chat) }

    func arsenalFollowMode(_ chat: Chat) {
        if chat.arsenal == nil {
            if chat.arsenalWaiting { Arsenal.shared.restore(chat) }
        } else if Arsenal.unavailable(chat) != nil {
            Arsenal.shared.turnOff(chat)
        }
    }

    func tap(_ chat: Chat, _ event: ChatEvent) {
        if case .sessionIdentified = event { Arsenal.shared.identified(chat) }
        if case .requestUsage(let request) = event, let session = chat.sessionId { UsageTaps.request?(session, chat.provider.id, request) }
        StorylineSeams.events?(chat, event)
        if LinkTaps.on { LinkTaps.event?(chat, event) }
        LastWork.shared.tap(chat, event)
        if AgentTaps.on { AgentTaps.event?(chat, event) }
        if !(chat.services is BoxChatServices) { ChatMirrors.shared.event(session: chat.sessionId, event) }
    }

    func rolledBack(_ chat: Chat, to events: [ChatEvent], more: Bool) {
        ChatMirrors.shared.rolledBack(session: chat.sessionId)
    }

    func log(_ name: String, _ fields: KeyValuePairs<String, String?>) { UILog.event(name, fields) }

    var timeReplay: Bool { DevSnapshot.timeReplay }

    func logReplay(_ took: Duration) { DevSnapshot.logReplay(took) }

    var isOnline: Bool { NetworkWatch.shared.isOnline }

    var networkChanged: Notification.Name { NetworkWatch.changed }

    func online() async { await NetworkWatch.shared.online() }

    var awakeClock: (any AwakeClock)? { StayAwake.current?.clock }

    var stayingAwake: Bool { StayAwake.current?.isOn == true }

    func stayAwakeForReset() -> Bool {
        guard let awake = StayAwake.current, !awake.isOn else { return false }
        awake.choose(.whileAgentsWork)
        return true
    }

    func releaseAwake(besides chat: Chat) {
        guard let awake = StayAwake.current, awake.isOn, !awake.othersContinue(besides: chat) else { return }
        awake.turnOff()
    }

    func sleptThrough(since date: Date) -> Bool { StayAwake.current?.sleptThrough(since: date) == true }

    func attachments(_ urls: [URL]) -> [Attachment] { urls.map(Attachment.init(url:)) }

    func reattach(_ sent: [Attachment]) async -> [Attachment] { await Chat.reattach(sent) }
}

@MainActor
package enum UsageTaps {
    package static var request: ((_ session: String, _ provider: String, RequestUsage) -> Void)?
}
