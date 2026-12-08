import Foundation
import KoreCore

/// What the app around a chat supplies to it: the backend (the real CLI, or a storyline's or
/// the dev feed's stand-in), the transcript's view side and the chat's view state, the account,
/// stay awake, the network, logs and taps. A headless host supplies its own.
@MainActor
package protocol ChatServices: AnyObject {
    /// The chat's backend, made as it first needs one.
    func makeBackend(_ provider: ProviderDescriptor, _ options: BackendOptions) -> any ChatBackend
    /// The plan's windows a turn reported (`BackendOptions.planWindows`).
    func planWindows(_ cli: String, _ snapshot: PlanSnapshot?)
    /// The chat gets Kore's own tools (`kore`, its MCP server, Arsenal's notes): every chat on the
    /// Mac, a box's included (its notes go to the box with its messages). A box's own chats have
    /// none of the Mac's: kore-host gives them its server instead (`agentServer`).
    var agentTools: Bool { get }
    /// On a box, a chat whose Arsenal is on: kore-host's MCP server for its CLI; nil for none.
    func agentServer(_ chat: Chat) -> KoreReach.Server?
    /// Instructions every chat's CLI starts with when it has none of its own (a box says where it runs).
    var instructions: URL? { get }
    /// A transcript as the app shows it, over its own `TranscriptLog`.
    func makeTranscript() -> any ChatTranscript
    /// A chat's view state (its popups, the agent map), kept by the chat for the app.
    func makeViewState() -> AnyObject
    /// A new chat: the account and stay awake follow it; its view state takes it.
    func register(_ chat: Chat)
    /// Its tab closed.
    func closed(_ chat: Chat)
    /// The CLI's login was refused: its status is read again.
    func refreshAccount(_ cli: String)
    /// A CLI's model list came (Arsenal keeps one per CLI).
    func modelsListed(_ cli: String, _ models: [ModelOption])
    /// Where the chat's CLI runs, for sharing model lists (`ModelCatalog`): nil for this
    /// machine's own CLIs; a box's chats share only that box's lists.
    var modelScope: String? { get }
    /// The chat's transcript was built again in a new store (a rollback, a corrected history).
    func transcriptReplaced(_ chat: Chat)
    /// A rollback cut the chat's history to `events` (`Chat.adoptRollback`), whichever side asked.
    func rolledBack(_ chat: Chat, to events: [ChatEvent], more: Bool)
    /// Kore's stall watchdog runs for the chat's turns: not for a box's, whose box watches its own.
    var watchesStall: Bool { get }
    /// The chat runs on a box (its window's chats): what's this Mac's alone (Arsenal, its usage,
    /// its sign-in, modes above Auto) isn't offered.
    var onBox: Bool { get }
    /// An idle chat's CLI rests after `Chat.restAfter` (the Mac's own chats): a box rests its
    /// chats itself (`HostDaemon.idleStops`), and the Mac's chats on a box are the box's.
    var restsIdleCLI: Bool { get }
    /// The chat's mode changed: an Arsenal it can't keep goes off.
    func arsenalFollowMode(_ chat: Chat)
    /// Every event, after the chat took it: storylines, the local link, the agent channel.
    func tap(_ chat: Chat, _ event: ChatEvent)
    /// One line in the app's interface log.
    func log(_ name: String, _ fields: KeyValuePairs<String, String?>)
    /// Replays are timed (a dev hook).
    var timeReplay: Bool { get }
    func logReplay(_ took: Duration)

    // MARK: Network
    var isOnline: Bool { get }
    /// Posted as the network goes or comes back.
    var networkChanged: Notification.Name { get }
    /// Returns once the network is back.
    func online() async

    // MARK: Stay awake
    /// Stay awake's clock, while it's set up.
    var awakeClock: (any AwakeClock)? { get }
    /// Stay awake is on.
    var stayingAwake: Bool { get }
    /// Stay awake goes on for a message set to go at a limit's reset; false when it was on already.
    func stayAwakeForReset() -> Bool
    /// That message went or was cancelled: Stay awake goes off, unless another chat waits on it.
    func releaseAwake(besides chat: Chat)
    /// The Mac slept since `date`.
    func sleptThrough(since date: Date) -> Bool

    // MARK: Files
    /// Composer attachments for files on disk.
    func attachments(_ urls: [URL]) -> [Attachment]
    /// A sent message's files, to attach again: those still on disk, and pictures known only as
    /// they were sent, saved again (off the main actor).
    func reattach(_ sent: [Attachment]) async -> [Attachment]

    // MARK: Arsenal
    /// `chat` kept an Always rule where other chats read it too (`Chat.sharesAlwaysRules`): they're
    /// marked Always allowed as well (Edge Cases FC1-2, 2026-12-08).
    func alwaysKept(_ chat: Chat)
    /// A box's own chat (S2, F25): the line its next message carries when its tier changed since
    /// its agent was last told, the box writing it (a Mac's chat writes its own, `agentTools`).
    func tierNote(_ chat: Chat) -> String?
    /// Where Kore keeps Codex's agent rules and the list of folders with Claude's (`AgentRules`);
    /// nil: nowhere (a box chat on this Mac: its box keeps them).
    var agentRulesHome: URL? { get }
    /// An agent's Always rule kept or taken back in `chat`'s folder: the chats there that run
    /// Kore's hook follow it.
    func agentRulesChanged(_ chat: Chat)
}

extension ChatServices {
    package var modelScope: String? { nil }
    package var watchesStall: Bool { true }
    package func transcriptReplaced(_ chat: Chat) {}
    package var onBox: Bool { false }
    package var restsIdleCLI: Bool { false }
    package func agentServer(_ chat: Chat) -> KoreReach.Server? { nil }
    package func alwaysKept(_ chat: Chat) {}
    package func tierNote(_ chat: Chat) -> String? { nil }
    package var agentRulesHome: URL? { nil }
    package func agentRulesChanged(_ chat: Chat) { chat.agentRulesChanged() }
}

/// What a chat asks of its transcript beyond the log: the rows' side of sending, drawing,
/// paging and unloading. The app's transcript store is one.
@MainActor
package protocol ChatTranscript: AnyObject {
    var log: TranscriptLog { get }
    var entries: [TranscriptLog.Entry] { get }
    var providerName: String { get set }
    var chatID: (() -> String?)? { get set }
    var provider: ProviderDescriptor? { get set }
    var pendingSendSince: Date? { get }
    var retryableTurn: String? { get }
    var workRunning: Bool { get }
    var earlierAvailable: Bool { get }
    var loadingEarlier: Bool { get }
    var mayHaveLeft: Bool { get }
    var userTurns: Int { get }
    /// The running sub-agents' ids, as the Agents button last drew them.
    var runningAgents: [String] { get }
    func apply(_ event: ChatEvent)
    func apply(_ event: ChatEvent, preserving observed: Set<String>)
    func sending(_ on: Bool, at date: Date)
    func drawNow()
    func compacting(_ on: Bool, at point: Int?)
    func connected(_ state: Connection)
    func forkedFrom(_ title: String)
    func continued(_ text: String, help: String)
    func carriedFrom(_ text: String, help: String)
    func compactionSummary(_ text: String, title: String?)
    func continues(turn: String?, at: Date?, sends: String?)
    func actionDenied()
    func approvalSettled(_ approval: String)
    func agent(_ id: String) -> TranscriptLog.AgentInfo?
    func keepLane(of id: String)
    func needsHistory(_ id: String) -> Bool
    func replaceLane(of id: String, with events: [ChatEvent])
    func prompt(of turn: String) -> String?
    func chips(_ entry: TranscriptLog.Entry) -> [Attachment]
    func startLoadingEarlier()
    func prepend(_ events: [ChatEvent], more: Bool)
    func earlierMessages(_ messages: [EarlierMessage])
    func unloadPoint(opening: Bool) -> TranscriptLog.Entry?
    func unload(before id: UUID, earlier marks: [EarlierMessage])
}

extension ChatTranscript {
    func sending(_ on: Bool) { sending(on, at: Date()) }
    func compacting(_ on: Bool) { compacting(on, at: nil) }
}

/// One chat's line to its CLI: the backend, made on first use; the pump that hands each of its
/// events on, in order; the CLI's start, tried again when it won't; and the send chain, where
/// each send waits for the one before to reach the CLI. Every piece of async work belongs to
/// one transport lifetime (`workEpoch`): starting again or closing ends what the old one had
/// under way. What the events mean is the chat's.
@MainActor
package final class ChatEngine {
    package let provider: ProviderDescriptor
    private let services: any ChatServices

    package private(set) var backend: (any ChatBackend)?
    private var pump: Task<Void, Never>?
    /// The latest send: each waits for the one before to reach the CLI, so a message sent while
    /// the CLI is still starting can't overtake the first.
    package private(set) var sending: Task<Void, Never>?
    /// Every asynchronous send/start belongs to one transport lifetime. Cancelling the last
    /// task alone cannot stop earlier tasks waiting in the send chain.
    package private(set) var workEpoch: UInt64 = 0
    /// Its tab closed: nothing of it counts as running any more.
    package private(set) var closed = false
    /// The CLI's start under way, its retries included, and the work it's for: whatever needs
    /// the CLI meanwhile waits on this one (an account's change starts work of its own).
    private var launching: (epoch: UInt64, task: Task<Error?, Never>)?
    /// Runs before the first replayed (or corrected) history is handed on, while set: what it
    /// returns runs after, if the work is still current. An imported chat reads its carried part
    /// here, so it shows before the chat's own history.
    package var beforeHistory: (@MainActor () async -> @MainActor () -> Void)?
    /// Sees each of the backend's events as it came, before the chat takes it: a box hands them
    /// on to the Mac following the chat (link 1.5's `chat.events`).
    package var rawTap: (@MainActor (ChatEvent) -> Void)?
    /// The login the CLI's last plan report named (`PlanSnapshot.account`): each request after it
    /// carries it, so a box's requests count for the login they ran on.
    package private(set) var planAccount: String?

    /// Waits before each start again of a CLI that wouldn't start. A storyline sets them shorter.
    package static let startRetries = HostSetting<[Duration]>([.seconds(2), .seconds(5), .seconds(10)])
    /// How long the event pump runs before it gives way to the main actor's other work.
    static let slice: Duration = .milliseconds(4)

    package init(provider: ProviderDescriptor, services: any ChatServices) {
        self.provider = provider
        self.services = services
    }

    package func currentWork(_ epoch: UInt64) -> Bool { !closed && workEpoch == epoch }

    /// A new transport lifetime: work of the old one stops at its next check.
    @discardableResult
    package func newWork() -> UInt64 {
        workEpoch &+= 1
        return workEpoch
    }

    /// The backend, made on first use with `options`; its events go to `handle`, one at a time.
    package func connect(_ options: () -> BackendOptions, handle: @escaping @MainActor (ChatEvent) -> Void) -> any ChatBackend {
        if let backend { return backend }
        var options = options()
        let (cli, services) = (provider.id, services)
        options.planWindows = { [weak self] snapshot in
            self?.heard(snapshot)
            services.planWindows(cli, snapshot)
        }
        let backend = services.makeBackend(provider, options)
        self.backend = backend
        pump = Task {
            var ran = ContinuousClock.now
            for await event in backend.events {
                guard !Task.isCancelled, !closed else { break }
                let event = stamped(event)
                rawTap?(event)
                let epoch = workEpoch
                if let before = beforeHistory, Self.isReplay(event) || Self.isCorrection(event) {
                    let after = await before()
                    guard currentWork(epoch), !Task.isCancelled else { continue }
                    after()
                }
                handle(event)
                // Events already waiting are taken without suspending: a CLI printing faster than
                // they're handled would hold the main actor, and every other chat, for as long as
                // it prints. Past a slice, the rest wait their turn behind what else is queued.
                if ContinuousClock.now - ran > Self.slice {
                    await Task.yield()
                    ran = .now
                }
            }
        }
        return backend
    }

    /// Starts the CLI; one that won't (being updated, just removed, ending at once) is tried
    /// again a few times (`startRetries`) before it's given up on, `retrying` said once, at the
    /// first. Nil once it's up, else the last failure; the next call tries again.
    package func launch(_ connect: () -> any ChatBackend, retrying: @escaping @MainActor (Error) -> Void) async -> Error? {
        let epoch = workEpoch
        if let launching, launching.epoch == epoch { return await launching.task.value }
        let backend = connect()
        let task = Task { [weak self] () -> Error? in
            let retries = Self.startRetries.value
            var waits = retries[...]
            while true {
                do {
                    try await backend.start()
                    return nil
                } catch {
                    guard let self, self.currentWork(epoch), Self.retriable(error), let wait = waits.popFirst() else { return error }
                    if waits.count == retries.count - 1 { retrying(error) }
                    try? await Task.sleep(for: wait)
                    if Task.isCancelled || !self.currentWork(epoch) { return CancellationError() }
                }
            }
        }
        launching = (epoch, task)
        let error = await task.value
        if launching?.epoch == epoch { launching = nil }
        return error
    }

    /// A start that may work a moment later: not one the CLI refused (it would again), one
    /// cancelled, or one held by an account's change.
    private static func retriable(_ error: Error) -> Bool {
        !["refused", "stopping", "cancelled"].contains(SessionLog.cause(error))
    }

    /// Puts `work` on the send chain: it runs after `previous` has, while `epoch` is current
    /// and it isn't cancelled.
    package func chain(after previous: Task<Void, Never>?, _ epoch: UInt64, _ work: @escaping @MainActor () async -> Void) {
        sending = Task {
            guard currentWork(epoch), !Task.isCancelled else { return }
            await previous?.value
            guard currentWork(epoch), !Task.isCancelled else { return }
            await work()
        }
    }

    package func cancelSending() { sending?.cancel() }

    /// Its tab closed: no work of it is current any more, and the send under way stops.
    package func close() {
        closed = true
        workEpoch &+= 1
        sending?.cancel()
    }

    /// The pump stops and the CLI ends.
    package func shutDown() {
        pump?.cancel()
        let backend = backend
        self.backend = nil
        Task { await backend?.close() }
    }

    /// A plan report: its login is the one the requests after it ran on. One that names only the
    /// plan ("plan:…") says nothing of the login.
    package func heard(_ snapshot: PlanSnapshot?) {
        guard let account = snapshot?.account, !account.hasPrefix("plan:") else { return }
        planAccount = account
    }

    /// A request with the login it ran on, when the CLI's reports named it and it doesn't say.
    package func stamped(_ event: ChatEvent) -> ChatEvent {
        guard case .requestUsage(var request) = event, request.account == nil, let planAccount else { return event }
        request.account = planAccount
        return .requestUsage(request)
    }

    package static func isReplay(_ event: ChatEvent) -> Bool {
        if case .replayed = event { return true }
        return false
    }

    package static func isCorrection(_ event: ChatEvent) -> Bool {
        if case .historyReplaced = event { return true }
        return false
    }
}
