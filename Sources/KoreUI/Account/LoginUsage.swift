import Foundation
import KoreCore
import Observation
import src

@MainActor @Observable
final class LoginUsage {
    static let shared = LoginUsage()

    struct Key: Hashable {
        let provider: String
        let login: String?
        let email: String?
        let workspace: String?
        let signedOut: Bool
        let active: Bool
        let generation: Int

        init(_ provider: String, _ login: AccountStore.Login, generation: Int) {
            self.provider = provider
            self.login = login.id
            email = login.email?.lowercased()
            workspace = login.workspace
            signedOut = login.signedOut || login.onBox != nil
            active = login.active
            self.generation = generation
        }

        func sameIdentity(as other: Key) -> Bool {
            provider == other.provider && login == other.login && email == other.email
                && workspace == other.workspace && signedOut == other.signedOut
        }
    }

    static let activeCache: TimeInterval = 60
    static let hoverCache: TimeInterval = 5 * 60

    enum State: Equatable {
        case idle
        case loading
        case ready(PlanReading, Date)
        case unavailable
    }

    private(set) var states: [Key: State] = [:]
    @ObservationIgnored private var attempted: [Key: Date] = [:]
    private struct Request: Sendable {
        let id: UUID
        let task: Task<Void, Never>
        let completion: Completion
    }
    @MainActor private final class Completion { var done = false }
    @ObservationIgnored private var requests: [Key: Request] = [:]
    @ObservationIgnored private var currentKeys: [String: Set<Key>] = [:]
    @ObservationIgnored private var waiters: [UUID: Set<UUID>] = [:]
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var viewers: [String: Int] = [:]
    private let read: @MainActor (String, String?) async throws -> PlanReading
    private let clock: @MainActor () -> Date
    private let cues: Bool

    init(
        read: @escaping @MainActor (String, String?) async throws -> PlanReading = { provider, login in
            if StoryHost.installed {
                guard let read = StorylineSeams.loginUsage else { throw UsageUnavailable() }
                return try await read(provider, login)
            }
            if AccountStore.shared.isMoving(provider, login) { throw UsageUnavailable() }
            return try await CLIProfiles.$pinned.withValue(.init(cli: provider, id: login)) {
                switch provider {
                case "claude": try await PlanUsage.claude()
                case "codex": try await PlanUsage.codex()
                default: throw UsageUnavailable()
                }
            }
        },
        clock: @escaping @MainActor () -> Date = Date.init, cues: Bool = true
    ) {
        self.read = read
        self.clock = clock
        self.cues = cues
    }

    func state(_ key: Key) -> State { states[key] ?? confirmed(key) ?? (key.active ? .loading : .idle) }

    private func confirmed(_ key: Key) -> State? {
        guard !key.signedOut, key.email != nil else { return nil }
        return states.compactMap { old, state -> (State, Date)? in
            guard old.sameIdentity(as: key),
                  case .ready(let reading, let at) = state, Self.matches(reading.account, key) else { return nil }
            return (state, at)
        }.max { $0.1 < $1.1 }?.0
    }

    func reset() {
        epoch += 1
        for request in requests.values { request.task.cancel() }
        requests = [:]
        currentKeys = [:]
        waiters = [:]
        tail = nil
        states = [:]
        attempted = [:]
        viewers = [:]
    }

    func show(_ keys: [Key]) async {
        guard let provider = keys.first?.provider else { return }
        let epoch = epoch
        viewers[provider, default: 0] += 1
        await refresh(keys)
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        guard self.epoch == epoch else { return }
        viewers[provider, default: 1] -= 1
        guard viewers[provider] == 0 else { return }
        viewers[provider] = nil
        for (key, request) in requests where key.provider == provider && !key.active && waiters[request.id] == nil {
            request.task.cancel()
            requests[key] = nil
            attempted[key] = nil
            if states[key] == .loading { states[key] = nil }
        }
    }

    func hover(_ key: Key) {
        guard !key.active, !key.signedOut, key.email != nil, viewers[key.provider, default: 0] > 0,
            currentKeys[key.provider]?.contains(key) == true, requests[key] == nil
        else { return }
        if let at = attempted[key], clock().timeIntervalSince(at) < Self.hoverCache { return }
        if case .ready(_, let at) = state(key), clock().timeIntervalSince(at) < Self.hoverCache { return }
        requests[key] = start(key, epoch: epoch)
        if case .ready = state(key) { } else { states[key] = .loading }
    }

    func refresh(_ keys: [Key]) async {
        guard !Task.isCancelled else { return }
        let epoch = epoch
        for key in keys where states[key] == nil {
            if let reading = confirmed(key) { states[key] = reading }
        }
        let kept = Set(keys)
        let providers = Set(keys.map(\.provider))
        for provider in providers { currentKeys[provider] = kept.filter { $0.provider == provider } }
        // A cancelled read may run until its CLI exits; drop its token now so it can't restore a pruned reading.
        for (key, request) in requests where providers.contains(key.provider) && !kept.contains(key) {
            request.task.cancel()
            requests[key] = nil
        }
        states = states.filter { !providers.contains($0.key.provider) || kept.contains($0.key) }
        attempted = attempted.filter { !providers.contains($0.key.provider) || kept.contains($0.key) }
        for key in keys {
            guard !Task.isCancelled, self.epoch == epoch, currentKeys[key.provider]?.contains(key) == true else { return }
            guard !key.signedOut, key.email != nil else {
                states[key] = .unavailable
                continue
            }
            guard key.active else { continue }
            if let request = requests[key], !request.task.isCancelled {
                await wait(request)
                if !request.task.isCancelled { continue }
            }
            guard !Task.isCancelled, self.epoch == epoch, currentKeys[key.provider]?.contains(key) == true else { return }
            if requests[key]?.task.isCancelled == true { attempted[key] = nil }
            if let at = attempted[key], clock().timeIntervalSince(at) < Self.activeCache { continue }
            let request = start(key, epoch: epoch)
            requests[key] = request
            await wait(request)
            if self.epoch == epoch, requests[key]?.id == request.id { requests[key] = nil }
        }
    }

    private func start(_ key: Key, epoch: Int) -> Request {
        let before = tail
        let token = UUID()
        let completion = Completion()
        let task = Task {
            defer {
                completion.done = true
                if !key.active, self.epoch == epoch, requests[key]?.id == token { requests[key] = nil }
            }
            await before?.value
            guard !Task.isCancelled, self.epoch == epoch, requests[key]?.id == token else { return }
            if case .ready = states[key] { } else { states[key] = .loading }
            attempted[key] = clock()
            UILog.event("account-usage-read", ["cli": key.provider, "login": AccountStore.loginKey(key.login)])
            let reading = try? await read(key.provider, key.login)
            guard !Task.isCancelled else {
                if requests[key]?.id == token {
                    if case .ready = states[key] { } else { states[key] = nil }
                    attempted[key] = nil
                }
                return
            }
            guard self.epoch == epoch, requests[key]?.id == token else { return }
            if let reading {
                states[key] = Self.matches(reading.account, key) ? .ready(reading, clock()) : .unavailable
                if cues, key.active, Self.matches(reading.account, key) { UsageCues.shared.take(key.provider, reading: reading) }
            } else if case .ready = states[key] {
            } else {
                states[key] = .unavailable
            }
        }
        tail = task
        return Request(id: token, task: task, completion: completion)
    }

    private func wait(_ request: Request) async {
        let ticket = UUID()
        waiters[request.id, default: []].insert(ticket)
        await withTaskCancellationHandler {
            await request.task.value
        } onCancel: {
            Task { @MainActor in self.leave(request, ticket: ticket) }
        }
        leave(request, ticket: ticket)
    }

    private func leave(_ request: Request, ticket: UUID) {
        guard waiters[request.id]?.remove(ticket) != nil else { return }
        if waiters[request.id]?.isEmpty == true {
            waiters[request.id] = nil
            if !request.completion.done { request.task.cancel() }
        }
    }

    static func matches(_ account: PlanAccount, _ key: Key) -> Bool {
        guard account.access != .signedOut,
            let email = key.email, !email.isEmpty, account.email?.lowercased() == email
        else { return false }
        if key.provider == "claude", let workspace = key.workspace, !workspace.isEmpty {
            return account.organization == workspace || account.organization == nil && account.plan == workspace
        }
        if key.provider == "codex", let workspace = key.workspace, !workspace.isEmpty {
            return account.plan == workspace
        }
        return true
    }

    static func bars(_ reading: PlanReading) -> [PlanLimit] {
        reading.limits?.bars ?? []
    }
}
