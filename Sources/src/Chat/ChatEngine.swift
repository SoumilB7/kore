import Foundation
import KoreCore

@MainActor
package protocol ChatServices: AnyObject {
    func makeBackend(_ provider: ProviderDescriptor, _ options: BackendOptions) -> any ChatBackend
    func planWindows(_ cli: String, _ snapshot: PlanSnapshot?)
    var agentTools: Bool { get }
    func agentServer(_ chat: Chat) -> KoreReach.Server?
    var instructions: URL? { get }
    func makeTranscript() -> any ChatTranscript
    func makeViewState() -> AnyObject
    func register(_ chat: Chat)
    func closed(_ chat: Chat)
    func refreshAccount(_ cli: String)
    func modelsListed(_ cli: String, _ models: [ModelOption])
    var modelScope: String? { get }
    func transcriptReplaced(_ chat: Chat)
    func rolledBack(_ chat: Chat, to events: [ChatEvent], more: Bool)
    var watchesStall: Bool { get }
    var onBox: Bool { get }
    var restsIdleCLI: Bool { get }
    func arsenalFollowMode(_ chat: Chat)
    func tap(_ chat: Chat, _ event: ChatEvent)
    func log(_ name: String, _ fields: KeyValuePairs<String, String?>)
    var timeReplay: Bool { get }
    func logReplay(_ took: Duration)

    var isOnline: Bool { get }
    var networkChanged: Notification.Name { get }
    func online() async

    var awakeClock: (any AwakeClock)? { get }
    var stayingAwake: Bool { get }
    func stayAwakeForReset() -> Bool
    func releaseAwake(besides chat: Chat)
    func sleptThrough(since date: Date) -> Bool

    func attachments(_ urls: [URL]) -> [Attachment]
    func reattach(_ sent: [Attachment]) async -> [Attachment]

    func alwaysKept(_ chat: Chat)
    func tierNote(_ chat: Chat) -> String?
    var agentRulesHome: URL? { get }
    func agentRulesChanged(_ chat: Chat)
    func heldHere(_ chat: Chat) -> String?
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
    package func heldHere(_ chat: Chat) -> String? { nil }
}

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

@MainActor
package final class ChatEngine {
    package let provider: ProviderDescriptor
    private let services: any ChatServices

    package private(set) var backend: (any ChatBackend)?
    private var pump: Task<Void, Never>?
    // Each send waits for the previous one to reach the CLI, so a send during startup can't overtake it.
    package private(set) var sending: Task<Void, Never>?
    private var closing: Task<Void, Never>?
    private(set) var workEpoch: UInt64 = 0
    package private(set) var closed = false
    private var launching: (epoch: UInt64, task: Task<Error?, Never>)?
    var beforeHistory: (@MainActor () async -> @MainActor () -> Void)?
    var rawTap: (@MainActor (ChatEvent) -> Void)?
    private(set) var planAccount: String?

    package static let startRetries = HostSetting<[Duration]>([.seconds(2), .seconds(5), .seconds(10)])
    static let slice: Duration = .milliseconds(4)

    package init(provider: ProviderDescriptor, services: any ChatServices) {
        self.provider = provider
        self.services = services
    }

    func currentWork(_ epoch: UInt64) -> Bool { !closed && workEpoch == epoch }

    @discardableResult
    func newWork() -> UInt64 {
        workEpoch &+= 1
        return workEpoch
    }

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
                // Yield after a slice: draining a fast-printing CLI without suspending starves the main actor and every chat.
                if ContinuousClock.now - ran > Self.slice {
                    await Task.yield()
                    ran = .now
                }
            }
        }
        return backend
    }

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

    private static func retriable(_ error: Error) -> Bool {
        !["refused", "stopping", "cancelled"].contains(SessionLog.cause(error))
    }

    package func chain(after previous: Task<Void, Never>?, _ epoch: UInt64, _ work: @escaping @MainActor () async -> Void) {
        sending = Task {
            guard currentWork(epoch), !Task.isCancelled else { return }
            await previous?.value
            guard currentWork(epoch), !Task.isCancelled else { return }
            await work()
        }
    }

    func cancelSending() { sending?.cancel() }

    package func close() {
        closed = true
        workEpoch &+= 1
        sending?.cancel()
    }

    func shutDown() {
        pump?.cancel()
        let backend = backend
        self.backend = nil
        closing = Task { await backend?.close() }
    }

    func exited() async { await closing?.value }

    package func heard(_ snapshot: PlanSnapshot?) {
        guard let account = snapshot?.account, !account.hasPrefix("plan:") else { return }
        planAccount = account
    }

    package func stamped(_ event: ChatEvent) -> ChatEvent {
        guard case .requestUsage(var request) = event, request.account == nil, let planAccount else { return event }
        request.account = planAccount
        return .requestUsage(request)
    }

    package static func isReplay(_ event: ChatEvent) -> Bool {
        if case .replayed = event { return true }
        return false
    }

    static func isCorrection(_ event: ChatEvent) -> Bool {
        if case .historyReplaced = event { return true }
        return false
    }
}

extension Chat {
    package func exited() async { await engine.exited() }

    package var continuesMessage: ArsenalRecord.Message? {
        guard continuesFor != nil, let last = transcriptView.log.entries.last(where: { $0.kind == .user && !$0.local }), let id = last.source ?? last.takenID
        else { return nil }
        return arsenalRecord.messages.last { $0.ids.contains(id) }
    }

    package var heldLine: String? { services.heldHere(self) }

    func refusedHeld(_ done: (@MainActor (Result<Bool, Error>) -> Void)?) -> Bool {
        guard let held = heldLine else { return false }
        done?(.failure(CallRefusal(held)))
        return true
    }

    func heldHere() -> Bool {
        guard let held = heldLine else { return false }
        note(held)
        return true
    }
}
