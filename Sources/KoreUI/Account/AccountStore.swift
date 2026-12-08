import AppKit
import KoreCore
import Observation
import src

/// Each CLI's login, app-wide: who it's signed in as, the one sign-in (or sign-out) under way
/// for it, and a generation that goes up whenever the account changes, so every chat of that
/// CLI starts its CLI again (with resume) at its next turn boundary. A switch Kore makes (a
/// login picked, a sign-in landing on someone else) stops the CLI's working chats first. A flow
/// lives here, not in a popup: closing the popup never cancels it, and the next open shows it.
/// Changes made outside Kore are caught by watching every login's file and by a check when Kore
/// becomes active; they show nothing but the restart.
@MainActor @Observable
package final class AccountStore {
    package static let shared = AccountStore()

    /// The logins of a box's CLIs (`BoxAccountStores`): the same store, its calls made on the box
    /// (`account.*`), one login per CLI, nothing of this Mac's logins read or written. Nil: this
    /// Mac's own.
    @ObservationIgnored package let calls: (@MainActor (String) -> AccountOps?)?

    package init(calls: (@MainActor (String) -> AccountOps?)? = nil) {
        self.calls = calls
        // A box's usage reads go to the box, and never feed this Mac's usage cues.
        if calls != nil {
            loginUsage = LoginUsage(
                read: { [weak self] provider, login in
                    guard let box = self?.box else { throw UsageUnavailable() }
                    return try await box.usage(provider, login)
                }, cues: false)
        }
    }

    /// A box's logins, not this Mac's.
    var onBox: Bool { calls != nil }

    /// A box's Claude accounts (`BoxAccountStores`, Claude only: Codex keeps its one login on a
    /// box): their rows as the box lists them, the shown chat's marked active; moving that chat
    /// to one (`login` nil: the default); one's usage; and whether the shown chat is on the
    /// default, the only one a box signs in. Nil on this Mac, and for a box before them.
    package struct BoxLogins {
        package var list: @MainActor (_ provider: String) async -> [Login]?
        package var switchTo: @MainActor (_ provider: String, _ login: String?) async -> String?
        package var usage: @MainActor (_ provider: String, _ login: String?) async throws -> PlanReading
        package var viewedIsMain: @MainActor () -> Bool
        /// The account the shown chat runs on ("main": the default).
        package var viewed: @MainActor () -> String = { AccountStore.boxDefault }
        /// The shown chat moved: its usage is read again.
        package var switched: @MainActor () -> Void = {}

        package init(
            list: @escaping @MainActor (String) async -> [Login]?, switchTo: @escaping @MainActor (String, String?) async -> String?,
            usage: @escaping @MainActor (String, String?) async throws -> PlanReading, viewedIsMain: @escaping @MainActor () -> Bool,
            viewed: (@MainActor () -> String)? = nil
        ) {
            (self.list, self.switchTo, self.usage, self.viewedIsMain) = (list, switchTo, usage, viewedIsMain)
            if let viewed { self.viewed = viewed }
        }
    }

    /// A box's default account (`LinkAccount.main` on the link).
    static let boxDefault = "main"

    /// A box adds Claude accounts (`account.list`): Codex keeps its one login there.
    func addsOnBox(_ provider: String) -> Bool { onBox && box != nil && provider == "claude" }

    /// The box account a sign-in under way is for, other than the shown chat's: a new one (Add
    /// account), or another listed one (its ⋯).
    @ObservationIgnored private var boxAim: [String: (login: String, new: Bool)] = [:]

    /// The account the box signs in for `aim`: the shown chat's, a new one, or another listed.
    private func boxLogin(_ provider: String, _ aim: Aim) -> String? {
        if let aimed = boxAim[provider] { return aimed.login }
        guard let box else { return nil }
        if case .login(let id) = aim { return id ?? Self.boxDefault }
        return box.viewed()
    }

    /// A box sign-in for an account not the chat's ended: the list read again; a new account that
    /// isn't one listed already becomes the chat's (a Mac's Add account does the same here).
    private func endBoxAim(_ provider: String, _ aimed: (login: String, new: Bool), _ reading: AccountReading) async -> Step {
        guard case .signedIn(let now) = reading else { return .failed(nil) }
        let before = boxLogins[provider] ?? []
        if let box, let rows = await box.list(provider) {
            boxLogins[provider] = rows
            loginsVersion += 1
        }
        guard aimed.new else { return .signedIn }
        let same = before.contains { !$0.signedOut && $0.email?.lowercased() == now.email?.lowercased() && now.email != nil }
        if same { return .same }
        // Moved there as a row's click moves it; the outcome stays on the card.
        flows[provider]?.step = .signedIn
        switchBox(provider, to: aimed.login)
        flows[provider] = Flow(method: nil, step: .switched, switching: false)
        return .switched
    }

    @ObservationIgnored package var box: BoxLogins?
    /// The box's rows by CLI, as last listed.
    private(set) var boxLogins: [String: [Login]] = [:]
    /// The account cards' usage reads: this Mac's, or the box's.
    @ObservationIgnored private(set) var loginUsage: LoginUsage = .shared
    /// Logins read signed in on this Mac this run, by CLI ("main" or an id): a box listing the
    /// same email doesn't make them "on" the box.
    @ObservationIgnored private var signedInHere: [String: Set<String>] = [:]

    /// Why a sign-out isn't run: on a box, never; on this Mac, not for a login moved to a box.
    static func signOutRefusal(onBox: Bool, movedTo box: String?) -> String? {
        if onBox { return "Kore doesn't sign anyone out on a box: that would end the login on every machine." }
        if let box { return "This login is signed in on \(LoginMoves.shared.placeName(box)) now: signing out here would end it there too." }
        return nil
    }

    /// The longest a sign-in waits for the browser before it's cancelled.
    static let patience: Duration = .seconds(10 * 60)
    /// A device code's: Codex's own expiry ends it first.
    static let deviceExpiry: Duration = .seconds(15 * 60)

    package enum Status: Equatable {
        case unknown
        case signedIn(AccountIdentity)
        case signedOut
        /// The read failed: the CLI's reason, in a line, if it gave one.
        case unreadable(String?)
    }

    /// The action row's state while it isn't at rest.
    package enum Step: Equatable {
        case starting
        case browser(URL)
        case code(String, URL)
        /// Handed to Terminal; ends when the account changes.
        case terminal
        /// The `awsAuthRefresh` script running.
        case refreshing
        /// A typed key on its way (it takes under a second: no Cancel).
        case signingIn
        case signingOut
        case signedIn
        case switched
        case same
        case refreshed
        /// A platform form saved.
        case saved
        /// A platform or Kore's key removed, a login still underneath: its name.
        case signedOutOf(String)
        case failed(String?)
        /// A typed key refused: the field comes back, saying why.
        case keyFailed(String?)
        case refreshFailed(String?)
        case signOutFailed(String?)
        case timedOut

        /// A sign-in or sign-out under way, not an outcome.
        var live: Bool {
            switch self {
            case .starting, .browser, .code, .terminal, .refreshing, .signingIn, .signingOut: true
            default: false
            }
        }

        /// It can be cancelled.
        var cancellable: Bool {
            switch self {
            case .starting, .browser, .code, .terminal, .refreshing: true
            default: false
            }
        }
    }

    package struct Flow: Equatable {
        /// The method it runs; nil for a sign-out.
        let method: String?
        var step: Step
        /// Over an account already signed in, or adding one: it switches when it lands.
        let switching: Bool
    }

    /// Which login a sign-in is for: the active one, a new one, or another listed one (nil:
    /// main), signed in again in its own folder.
    package enum Aim: Equatable {
        case active
        case new
        case login(String?)
    }

    private(set) var statuses: [String: Status] = [:]
    /// What each CLI's settings allow, from its last status read.
    private(set) var policies: [String: LoginPolicy] = [:]
    private(set) var flows: [String: Flow] = [:]
    private(set) var generations: [String: Int] = [:]
    /// Providers being read now.
    private(set) var reading: Set<String> = []
    /// CLIs whose last status read found no binary on the Mac (`CLIExecutable`'s lookup): New
    /// tab offers to install them.
    private(set) var missing: Set<String> = []

    /// The method each CLI last ran from Kore, for the ⌄ menu's ✓ and a plain Sign in.
    @ObservationIgnored private var lastMethod: [String: String] = [:]
    /// The last account each CLI was known to have ("" signed out), for telling a change.
    @ObservationIgnored private var known: [String: String] = [:]
    @ObservationIgnored private var handles: [String: SignInHandle] = [:]
    @ObservationIgnored private var timers: [String: Task<Void, Never>] = [:]
    /// Each flow's own number: an answer for a flow cancelled or replaced since is dropped.
    @ObservationIgnored private var serials: [String: Int] = [:]
    /// Sign-ins the local link started, by their serial: Kore opens no page on the Mac for them.
    @ObservationIgnored private(set) var linkStarted: [String: Int] = [:]
    @ObservationIgnored private var reads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var chats: [WeakChat] = []
    @ObservationIgnored private var watches: [String: FileWatch] = [:]
    @ObservationIgnored private var stamps: [String: String?] = [:]
    @ObservationIgnored private var settling: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activation = Throttle(interval: 30)
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    /// Goes up with each `reset()`: a read begun before it is dropped.
    @ObservationIgnored private var epoch = 0
    /// An added login's folder while its sign-in runs: kept only if it signs in as someone new.
    @ObservationIgnored private var adding: [String: String] = [:]
    /// A listed login that isn't active, while a sign-in runs in its folder.
    @ObservationIgnored private var aimed: [String: CLIProfiles.Pin] = [:]
    /// Goes up when a CLI's list of logins changes.
    private(set) var loginsVersion = 0
    /// The logins last read signed out, by CLI: "main" or an added one's id.
    private(set) var lapsed: [String: Set<String>] = [:]

    // MARK: Moving

    /// Logins moving to or from another device (`LoginMoves`), by "cli/login": while one is, no
    /// status, usage or file-change read runs its CLI, and nothing switches to it.
    private(set) var moving: Set<String> = []

    func isMoving(_ provider: String, _ id: String?) -> Bool { moving.contains(provider + "/" + Self.loginKey(id)) }

    /// Locks a login for a move; false when it's moving already.
    package func lockMove(_ provider: String, _ id: String?) -> Bool {
        guard moving.insert(provider + "/" + Self.loginKey(id)).inserted else { return false }
        CLIProfiles.moving.value.insert(provider + "/" + Self.loginKey(id))
        return true
    }

    package func unlockMove(_ provider: String, _ id: String?) {
        moving.remove(provider + "/" + Self.loginKey(id))
        CLIProfiles.moving.value.remove(provider + "/" + Self.loginKey(id))
    }

    /// Whether the CLI reads a login signed in, in its own folder (a move's check here, after
    /// its commit only).
    package func readsSignedIn(_ provider: String, _ id: String?) async -> Bool {
        guard let ops = ops(provider) else { return false }
        // Asked once a move committed (one copy left): its CLI may start on it again.
        CLIProfiles.moving.value.remove(provider + "/" + Self.loginKey(id))
        let reply = await CLIProfiles.$pinned.withValue(CLIProfiles.Pin(cli: provider, id: id)) { try? await ops.calls.status() }
        guard let reply, case .signedIn = ops.parse(reply) else { return false }
        return true
    }

    /// The login list changed outside a read (a login moved).
    func loginsChanged(_ provider: String) {
        loginsVersion += 1
        rewatch(provider)
    }

    // MARK: Reading

    package func status(_ provider: String) -> Status { statuses[provider] ?? .unknown }
    func flow(_ provider: String) -> Flow? { flows[provider] }
    func generation(_ provider: String) -> Int { generations[provider] ?? 0 }
    func isReading(_ provider: String) -> Bool { reading.contains(provider) }
    package func isMissing(_ provider: String) -> Bool { missing.contains(provider) }

    /// The CLI's login operations: a storyline host's scripted ones, else the CLI's own.
    private func ops(_ provider: String) -> AccountOps? {
        if let calls { return calls(provider) }
        guard let ops = Registry.provider(provider)?.account else { return nil }
        guard let calls = StorylineSeams.accounts?(provider) else { return ops }
        return AccountOps(methods: ops.methods, parse: ops.parse, calls: calls, loginFile: ops.loginFile, stamp: ops.stamp)
    }

    /// Every method the CLI's login has.
    func allMethods(_ provider: String) -> [SignInMethod] { ops(provider)?.methods ?? [] }

    func policy(_ provider: String) -> LoginPolicy { policies[provider] ?? LoginPolicy() }

    /// The methods the CLI's policy lets the menu list, in its order.
    func methods(_ provider: String) -> [SignInMethod] {
        let policy = policy(provider)
        return allMethods(provider).filter { $0.allowed(by: policy) }
    }

    /// The ⌄ menu: those methods in their submenus, the current one checked.
    func menu(_ provider: String) -> [MethodMenuItem] {
        MethodMenuItem.build(allMethods(provider), policy: policy(provider), current: currentMethod(provider)?.id)
    }

    /// Add account's palette: the methods that make a login of their own, in the CLI's order.
    func addMenu(_ provider: String) -> [MethodMenuItem] {
        MethodMenuItem.build(allMethods(provider).filter(\.ownsLogin), policy: policy(provider), current: nil)
    }

    /// A login's ⋯: the active one's every method; another's, those that sign its own folder in
    /// (a key or a platform is in the settings every login shares, so it's only the active one's).
    func loginMenu(_ provider: String, _ id: String?) -> [MethodMenuItem] {
        // A box signs any of its accounts in, each in its own folder there.
        if onBox { return menu(provider) }
        return CLIProfiles.active(provider) == id ? menu(provider) : addMenu(provider)
    }

    /// The method a plain Sign in runs: the last one Kore ran, else the account's own, else the
    /// first.
    func currentMethod(_ provider: String) -> SignInMethod? {
        let runnable = methods(provider)
        let current: String? =
            if case .signedIn(let identity) = status(provider) { identity.methodID } else { nil }
        for id in [lastMethod[provider], current].compactMap({ $0 }) {
            if let method = runnable.first(where: { $0.id == id }) { return method }
        }
        return runnable.first
    }

    /// Reads the CLI's status once (a read already under way is waited for); on a box, its
    /// accounts too.
    package func refresh(_ provider: String) async {
        if let box, provider == "claude" {
            Task {
                let rows = await box.list(provider)
                if boxLogins[provider] != rows {
                    boxLogins[provider] = rows
                    loginsVersion += 1
                }
            }
        }
        if let read = reads[provider] { return await read.value }
        guard let ops = ops(provider) else { return }
        if !onBox, isMoving(provider, CLIProfiles.active(provider)) { return }
        reading.insert(provider)
        let epoch = epoch
        let read = Task {
            let result: Result<JSONValue, any Error>
            do { result = .success(try await ops.calls.status()) } catch { result = .failure(error) }
            guard self.epoch == epoch else { return }
            switch result {
            case .success(let reply):
                noteMissing(provider, false)
                policies[provider] = LoginPolicy(reply)
                note(provider, ops.parse(reply))
            case .failure(let error):
                if case CLIExecutable.Failure.notFound = error { noteMissing(provider, true) } else { noteMissing(provider, false) }
                // A lapsed login (Codex's refresh refused) is signed out: the row offers Sign in.
                statuses[provider] = LoginLapse.of(error) ? .signedOut : .unreadable(AccountReason.of(error))
            }
            reading.remove(provider)
            reads[provider] = nil
        }
        reads[provider] = read
        await read.value
    }

    /// Changed only when it changes: New tab's bar reads it.
    private func noteMissing(_ provider: String, _ isMissing: Bool) {
        guard missing.contains(provider) != isMissing else { return }
        if isMissing { missing.insert(provider) } else { missing.remove(provider) }
    }

    /// What a read found. A new account (or a sign-out) raises the generation, and the CLI's
    /// chats start again at their next turn boundary.
    private func note(_ provider: String, _ reading: AccountReading) {
        let key: String
        let login = Self.loginKey(onBox ? nil : CLIProfiles.active(provider))
        switch reading {
        case .signedIn(let identity):
            statuses[provider] = .signedIn(identity)
            if !onBox {
                signedInHere[provider, default: []].insert(login)
                if CLIProfiles.noteBack(provider, email: identity.email) { loginsVersion += 1 }
            }
            if !onBox, (!StoryHost.installed || CLIProfiles.root.value != nil), CLIProfiles.note(provider, email: identity.email, workspace: identity.workspace) {
                loginsVersion += 1
                // The first status read can correct saved identity without a prior `known`
                // value to bump against. A visible cached card must leave immediately too.
                for chat in liveChats(provider) where chat.usage.reading != nil { chat.usage.accountChanged() }
            }
            lapsed[provider]?.remove(login)
            key = [identity.email?.lowercased() ?? "", identity.organization ?? "", identity.method].joined(separator: "\u{1F}")
        case .signedOut:
            statuses[provider] = .signedOut
            for chat in liveChats(provider) where chat.usage.reading != nil { chat.usage.accountChanged() }
            lapsed[provider, default: []].insert(login)
            key = ""
        }
        defer { known[provider] = key }
        guard let before = known[provider], before != key else { return }
        // A Terminal hand-off still waiting ends when the account it was for shows up.
        if flows[provider]?.step == .terminal, handles[provider] != nil, adding[provider] == nil, aimed[provider] == nil,
            case .signedIn = reading
        {
            serials[provider, default: 0] += 1
            let handle = end(provider)
            Task { await handle?.cancel() }
            if !before.isEmpty { stopWork(provider) }
            flows[provider]?.step = before.isEmpty ? .signedIn : .switched
        }
        bump(provider)
    }

    /// A sign-in on the box landed on the account this chat runs on: its row says so with the
    /// outcome, never the "Signed out" of the box's last listing under "Still the same account."
    /// (the owner, 0.3.13). The box is listed again, which confirms it. A row naming someone else
    /// isn't touched.
    private func signedInOnBox(_ provider: String, _ reading: AccountReading) {
        guard onBox, case .signedIn(let identity) = reading else { return }
        boxRowSignedIn(provider, identity)
        if let box, provider == "claude" {
            Task {
                guard let rows = await box.list(provider), boxLogins[provider] != rows else { return }
                boxLogins[provider] = rows
                loginsVersion += 1
            }
        }
    }

    private func boxRowSignedIn(_ provider: String, _ identity: AccountIdentity) {
        guard var rows = boxLogins[provider], let i = rows.firstIndex(where: \.active), rows[i].signedOut else { return }
        if let listed = rows[i].email?.lowercased(), let now = identity.email?.lowercased(), listed != now { return }
        rows[i].signedOut = false
        if rows[i].email == nil, let email = identity.email {
            rows[i] = Login(id: rows[i].id, email: email, active: true, workspace: rows[i].workspace, onBox: rows[i].onBox, from: rows[i].from)
        }
        boxLogins[provider] = rows
        loginsVersion += 1
    }

    /// The account (or how the CLI reaches it) changed: every chat of the CLI starts again at its
    /// next turn boundary.
    private func bump(_ provider: String) {
        generations[provider, default: 0] += 1
        for chat in liveChats(provider) {
            chat.usage.accountChanged()
            chat.accountChanged()
        }
    }

    /// A switch: every working chat of the CLI stops its turn, background agents and commands,
    /// so it carries on as the new login at once.
    private func stopWork(_ provider: String) {
        let working = liveChats(provider).filter(\.hasWork)
        guard !working.isEmpty else { return }
        for chat in working { chat.stopAllWork() }
        UILog.event("account-stop-chats", ["cli": provider, "chats": String(working.count)])
    }

    // MARK: Signing in and out

    /// Starts a sign-in by `method` (nil: `currentMethod`). Over an account, it's a switch: the
    /// old login works until the new one lands, and the working chats stop when it does. For
    /// another listed login (`aim`), it runs in that login's folder and switches nothing. One flow
    /// at a time per CLI.
    func signIn(_ provider: String, method: SignInMethod? = nil, in folder: URL, aim: Aim = .active, quiet: Bool = false) {
        guard flows[provider]?.step.live != true, let ops = ops(provider), let method = method ?? currentMethod(provider), method.runs,
            !method.opensEditor
        else { return }
        if !onBox, case .login(let id) = aim, CLIProfiles.active(provider) != id { aimed[provider] = CLIProfiles.Pin(cli: provider, id: id) }
        // On a box, another listed account signs in its own folder there and switches nothing.
        if onBox, boxAim[provider] == nil, case .login(let id) = aim, !isActive(provider, id) { boxAim[provider] = (id ?? Self.boxDefault, false) }
        let serial = (serials[provider] ?? 0) + 1
        serials[provider] = serial
        if quiet { linkStarted[provider] = serial } else { linkStarted[provider] = nil }
        let before: AccountIdentity? = if case .signedIn(let identity) = status(provider) { identity } else { nil }
        let other = aimed[provider] != nil
        if !other { lastMethod[provider] = method.id }
        let refreshing = method.mechanism == .awsRefresh
        flows[provider] = Flow(
            method: method.id, step: refreshing ? .refreshing : .starting, switching: before != nil && !refreshing && !other)
        UILog.event("account-sign-in", ["cli": provider, "method": method.id, "aim": Self.words(aim, adding: adding[provider] != nil)])
        // Adding a login, or another's: its CLIs run in its folder.
        let pin = adding[provider].map { CLIProfiles.Pin(cli: provider, id: $0) } ?? aimed[provider]
        Task { await CLIProfiles.$pinned.withValue(pin) {
            do {
                let context = SignInContext(
                    folder: folder, open: { StoryHost.open($0) }, login: onBox ? boxLogin(provider, aim) : nil)
                let handle = try await ops.calls.signIn(method.mechanism, context)
                guard serials[provider] == serial else { return await handle.cancel() }
                handles[provider] = handle
                if let url = handle.url {
                    if !handle.opensItself, !quiet { Self.open(url) }
                    flows[provider]?.step = handle.code.map { .code($0, url) } ?? .browser(url)
                } else if !refreshing {
                    flows[provider]?.step = .terminal
                }
                // The store lives as long as the app.
                timers[provider] = Task {
                    try? await Task.sleep(for: handle.code == nil ? Self.patience : Self.deviceExpiry)
                    guard !Task.isCancelled else { return }
                    timeOut(provider, serial: serial)
                }
                let reply = try await handle.wait()
                guard serials[provider] == serial else { return }
                end(provider)
                if refreshing {
                    flows[provider]?.step = .refreshed
                    await refresh(provider)
                    return
                }
                let reading: AccountReading
                if let reply { reading = ops.parse(reply) } else { reading = ops.parse(try await ops.calls.status()) }
                guard serials[provider] == serial else { return }
                if onBox, let aimed = boxAim.removeValue(forKey: provider) {
                    // Awaited first: it changes the flow itself, which an access held over the
                    // await would overlap.
                    let step = await endBoxAim(provider, aimed, reading)
                    flows[provider]?.step = step
                    return
                }
                if let pin, aimed[provider] != nil {
                    aimed[provider] = nil
                    noteLogin(provider, pin.id, reading)
                    flows[provider]?.step = if case .signedIn = reading { .signedIn } else { .failed(nil) }
                    return
                }
                if let pin, let id = pin.id {
                    adding[provider] = nil
                    guard case .signedIn(let now) = reading, !isListed(provider, now, before) else {
                        flows[provider]?.step = .same
                        return await discard(pin, signOut: ops, email: Self.email(reading))
                    }
                    CLIProfiles.adopt(provider, id, email: now.email, workspace: now.workspace)
                    loginsVersion += 1
                    rewatch(provider)
                }
                let step: Step
                if let before {
                    step = if case .signedIn(let now) = reading, now.isSameAccount(as: before) { .same } else { .switched }
                } else {
                    step = .signedIn
                }
                if step == .switched { stopWork(provider) }
                note(provider, reading)
                signedInOnBox(provider, reading)
                flows[provider]?.step = step
            } catch {
                guard serials[provider] == serial else { return }
                end(provider)
                dropAdding(provider)
                flows[provider]?.step = refreshing ? .refreshFailed(AccountReason.of(error)) : .failed(AccountReason.of(error))
            }
        } }
    }

    /// Identity for an open fallback field: old fields cannot submit into a later sign-in.
    func signInSerial(_ provider: String) -> Int { serials[provider, default: 0] }

    func acceptsSignInInput(_ provider: String) -> Bool {
        guard case .browser = flows[provider]?.step else { return false }
        return handles[provider]?.submit != nil
    }

    /// The CLI's manual sign-in page for the flow under way, if it has one: a page that shows a
    /// code to paste back, never a callback on this Mac.
    func manualSignInURL(_ provider: String) -> URL? { handles[provider]?.manualURL }

    func openManualSignIn(_ provider: String) {
        if let url = handles[provider]?.manualURL { Self.open(url) }
        UILog.event("account-manual-open", ["cli": provider])
    }

    func submitSignIn(_ input: String, provider: String, serial: Int) async throws {
        guard serials[provider] == serial, acceptsSignInInput(provider), let submit = handles[provider]?.submit else {
            throw LoginCallback.Failure.unavailable
        }
        UILog.event("account-manual-submit", ["cli": provider])
        try await submit(input)
    }

    /// Changes only the login in progress, keeping the new/other login's folder and aim.
    func useDeviceCode(_ provider: String, in folder: URL) async {
        guard acceptsSignInInput(provider), let method = methods(provider).first(where: { $0.kind == .deviceCode }) else { return }
        let aim: Aim = if adding[provider] != nil { .new } else if let pin = aimed[provider] { .login(pin.id) } else { .active }
        serials[provider, default: 0] += 1
        let serial = serials[provider, default: 0]
        let handle = end(provider)
        flows[provider]?.step = .starting
        await handle?.cancel()
        guard serials[provider] == serial else { return }
        flows[provider] = nil
        signIn(provider, method: method, in: folder, aim: aim)
    }

    /// A typed key, sent once: the CLI takes it (Codex), or Kore keeps it in a 0600 file for
    /// Claude's helper. `done` says whether it landed; on failure the row says why and the field
    /// comes back. The key goes nowhere else. A key the CLI keeps in the login's own folder
    /// (Codex's) can add a login, or sign another listed one in (`aim`).
    func useKey(_ provider: String, _ key: String, aim: Aim = .active, done: @escaping @MainActor (Bool) -> Void) {
        guard flows[provider]?.step.live != true, let ops = ops(provider), let method = allMethods(provider).first(where: \.isKey)
        else { return done(false) }
        var pin: CLIProfiles.Pin?
        var adds = false
        switch aim {
        case .new where method.ownsLogin:
            guard let id = try? CLIProfiles.prepare(provider) else { return done(false) }
            (pin, adds) = (CLIProfiles.Pin(cli: provider, id: id), true)
        case .login(let id) where method.ownsLogin && CLIProfiles.active(provider) != id:
            pin = CLIProfiles.Pin(cli: provider, id: id)
        default: break
        }
        let serial = (serials[provider] ?? 0) + 1
        serials[provider] = serial
        let before: AccountIdentity? = if case .signedIn(let identity) = status(provider) { identity } else { nil }
        let other = pin != nil && !adds
        if !other { lastMethod[provider] = method.id }
        flows[provider] = Flow(method: method.id, step: .signingIn, switching: before != nil && !other)
        UILog.event("account-sign-in", ["cli": provider, "method": method.id, "aim": Self.words(aim, adding: adds)])
        Task { await CLIProfiles.$pinned.withValue(pin) {
            do {
                let reply = try await ops.calls.useKey(key)
                let reading: AccountReading
                if let reply { reading = ops.parse(reply) } else { reading = ops.parse(try await ops.calls.status()) }
                guard serials[provider] == serial else {
                    if adds, let id = pin?.id { CLIProfiles.remove(provider, id) }
                    return
                }
                if let pin, other {
                    noteLogin(provider, pin.id, reading)
                    flows[provider]?.step = .signedIn
                    return done(true)
                }
                if let pin, let id = pin.id, adds {
                    guard case .signedIn(let now) = reading, !isListed(provider, now, before) else {
                        flows[provider]?.step = .same
                        await discard(pin, signOut: ops, email: Self.email(reading))
                        return done(true)
                    }
                    CLIProfiles.adopt(provider, id, email: now.email, workspace: now.workspace)
                    loginsVersion += 1
                    rewatch(provider)
                }
                if let before, case .signedIn(let now) = reading, !now.isSameAccount(as: before) { stopWork(provider) }
                note(provider, reading)
                signedInOnBox(provider, reading)
                bumpIfSame(provider, before, reading)
                flows[provider]?.step = before == nil ? .signedIn : .switched
                done(true)
            } catch {
                if adds, let id = pin?.id { CLIProfiles.remove(provider, id) }
                guard serials[provider] == serial else { return }
                flows[provider]?.step = .keyFailed(AccountReason.of(error))
                done(false)
            }
        } }
    }

    /// Saves a platform form into Claude's settings: then the status again, and every chat of the
    /// CLI starts again. `done` has the reason when it couldn't save.
    func save(_ provider: String, _ setup: ClaudeSettings.Setup, done: @escaping @MainActor (String?) -> Void) {
        guard flows[provider]?.step.live != true, let ops = ops(provider) else { return done(nil) }
        let serial = (serials[provider] ?? 0) + 1
        serials[provider] = serial
        let before: AccountIdentity? = if case .signedIn(let identity) = status(provider) { identity } else { nil }
        do {
            try ClaudeSettingsStore.change { ClaudeSettings.saving(setup, in: $0) }
        } catch {
            return done(AccountReason.of(error) ?? "Claude's settings couldn't be written.")
        }
        lastMethod[provider] = setup.platform.rawValue
        Task {
            let reading = (try? ops.parse(await ops.calls.status())) ?? .signedOut
            guard serials[provider] == serial else { return }
            note(provider, reading)
            bumpIfSame(provider, before, reading)
            flows[provider] = Flow(method: setup.platform.rawValue, step: .saved, switching: false)
            done(nil)
        }
    }

    /// The settings changed though the account reads the same (a key replaced, a region
    /// moved back): the chats still start again, to pick the settings up.
    private func bumpIfSame(_ provider: String, _ before: AccountIdentity?, _ reading: AccountReading) {
        if case .signedIn(let now) = reading, let before, now.isSameAccount(as: before) { bump(provider) }
    }

    /// Stops a sign-in: back to rest, nothing said, the old login as it was.
    func cancel(_ provider: String) {
        guard let flow = flows[provider], flow.step.cancellable else { return }
        serials[provider, default: 0] += 1
        let handle = end(provider)
        flows[provider] = nil
        dropAdding(provider, after: handle)
    }

    private func timeOut(_ provider: String, serial: Int) {
        guard serials[provider] == serial, flows[provider]?.step.live == true else { return }
        serials[provider, default: 0] += 1
        let handle = end(provider)
        flows[provider]?.step = .timedOut
        dropAdding(provider, after: handle)
    }

    @discardableResult
    private func end(_ provider: String) -> SignInHandle? {
        timers.removeValue(forKey: provider)?.cancel()
        return handles.removeValue(forKey: provider)
    }

    /// Signs the CLI out everywhere on this Mac, after interrupting its working chats; then the
    /// popup is the signed-out row.
    func signOut(_ provider: String) {
        guard flows[provider]?.step.live != true, let ops = ops(provider) else { return }
        // The owner's rule: never sign out a box's login, nor one moved to a box.
        if let why = Self.signOutRefusal(onBox: onBox, movedTo: movedActive(provider)) {
            flows[provider] = Flow(method: nil, step: .signOutFailed(why), switching: false)
            return
        }
        let serial = (serials[provider] ?? 0) + 1
        serials[provider] = serial
        // A box's login is the box's: nothing in this Mac's settings is touched.
        let setting: AccountIdentity? = if !onBox, case .signedIn(let identity) = status(provider), identity.isKoreSetting { identity } else { nil }
        flows[provider] = Flow(method: nil, step: .signingOut, switching: false)
        for chat in liveChats(provider) where chat.hasWork { chat.stopAllWork() }
        Task {
            do {
                if let setting {
                    // Kore's own setting: exactly what it wrote comes out of Claude's settings.
                    if let platform = setting.methodID.flatMap(ClaudeSettings.Platform.init(rawValue:)) {
                        try ClaudeSettingsStore.change { ClaudeSettings.removing(platform, from: $0) }
                    } else {
                        try ClaudeSettingsStore.removeKey()
                    }
                } else {
                    try await ops.calls.signOut()
                }
                let reading = (try? ops.parse(await ops.calls.status())) ?? .signedOut
                guard serials[provider] == serial else { return }
                note(provider, reading)
                if let setting {
                    bump(provider)
                    if case .signedIn = reading {
                        flows[provider] = Flow(method: nil, step: .signedOutOf(AccountText.header(setting)), switching: false)
                        return
                    }
                }
                flows[provider] = nil
            } catch {
                guard serials[provider] == serial else { return }
                flows[provider]?.step = .signOutFailed(AccountReason.of(error))
            }
        }
    }

    /// Whether the row offers Sign out: never on a box, nor for a login moved to one.
    func signOutOffered(_ provider: String) -> Bool { Self.signOutRefusal(onBox: onBox, movedTo: movedActive(provider)) == nil }

    /// The box the active login was moved to, while it isn't read signed in on this Mac.
    private func movedActive(_ provider: String) -> String? {
        guard !onBox else { return nil }
        let id = CLIProfiles.active(provider)
        guard !signedInHere[provider, default: []].contains(Self.loginKey(id)) else { return nil }
        let email = id.map { id in CLIProfiles.added(provider).first { $0.id == id }?.email } ?? CLIProfiles.mainEmail(provider)
        return CLIProfiles.movedTo(provider, email: email)
    }

    /// Whether the row offers a sign-in (or Switch account) for the login shown: here, and on a
    /// box for whichever of its accounts the chat runs on.
    func signInOffered(_ provider: String) -> Bool { true }

    /// The login in use: this Mac's active one, or the shown box chat's.
    func isActive(_ provider: String, _ id: String?) -> Bool {
        guard onBox else { return CLIProfiles.active(provider) == id }
        return logins(provider).first { $0.id == id }?.active ?? (id == nil)
    }

    // MARK: Logins

    /// One of a CLI's logins in the Account popup: main (`id` nil) or an added one.
    package struct Login: Identifiable, Equatable {
        package let id: String?
        package let email: String?
        package let active: Bool
        /// The organisation (or plan) it was last read in; nil when not read yet.
        package var workspace: String?
        /// Last read signed out.
        package var signedOut = false
        /// The same account as one listed with it: removing it loses nothing.
        package var duplicate = false
        /// This Mac's login whose owner moved it to a box: signed in there, not here. Never shown
        /// as signed out, never switched to, read or signed out here.
        package var onBox: String?
        /// A box's login moved there from that device and not used there yet ("from MacBook").
        package var from: String?

        package init(
            id: String?, email: String?, active: Bool, workspace: String? = nil, signedOut: Bool = false, duplicate: Bool = false,
            onBox: String? = nil, from: String? = nil
        ) {
            (self.id, self.email, self.active, self.workspace) = (id, email, active, workspace)
            (self.signedOut, self.duplicate, self.onBox, self.from) = (signedOut, duplicate, onBox, from)
        }
    }

    /// What a box says is signed in there (`account.list`): a login Kore moved there that it no
    /// longer lists isn't on it any more. The same email signed in there is never taken for a
    /// move: signed in there on its own, it has its own tokens.
    package func noteBox(_ box: String, cli: String, signedIn emails: [String]) {
        guard !onBox else { return }
        if CLIProfiles.noteGone(cli, box: box, signedIn: Set(emails)) { loginsVersion += 1 }
    }

    /// Main and the added logins, once there's more than main; a box's accounts on a box.
    func logins(_ provider: String) -> [Login] {
        _ = loginsVersion
        if onBox {
            if let rows = boxLogins[provider] { return rows }
            // Codex's one login on a box (none listed): a row of its own, for its usage.
            guard box != nil, !addsOnBox(provider), case .signedIn(let identity) = status(provider) else { return [] }
            return [Login(id: nil, email: identity.email, active: true, workspace: identity.workspace)]
        }
        // Under a storyline host, only where it gave the logins a folder of their own.
        guard !onBox, CLIProfiles.supports(provider), !StoryHost.installed || CLIProfiles.root.value != nil else { return [] }
        let active = CLIProfiles.active(provider)
        let out = lapsed[provider] ?? []
        let main = Login(
            id: nil, email: CLIProfiles.mainEmail(provider), active: active == nil, workspace: CLIProfiles.mainWorkspace(provider),
            signedOut: out.contains(Self.loginKey(nil)))
        let added = CLIProfiles.added(provider).map {
            Login(id: $0.id, email: $0.email, active: active == $0.id, workspace: $0.workspace, signedOut: out.contains($0.id))
        }
        let here = signedInHere[provider, default: []]
        let marked = ([main] + added).map { login in
            guard !here.contains(Self.loginKey(login.id)), let box = CLIProfiles.movedTo(provider, email: login.email) else { return login }
            var moved = login
            (moved.onBox, moved.signedOut) = (box, false)
            return moved
        }
        return Self.flaggingDuplicates(marked)
    }

    /// Flags the logins that are the same account (email and workspace) as one kept with them:
    /// the active one, else the first listed. Only an added login that isn't active is flagged,
    /// as only it can go; one signed out, or whose workspace isn't read yet, matches nothing.
    static func flaggingDuplicates(_ logins: [Login]) -> [Login] {
        var groups: [String: [Int]] = [:]
        for (index, login) in logins.enumerated() where !login.signedOut {
            guard let email = login.email?.lowercased(), !email.isEmpty, let workspace = login.workspace else { continue }
            groups[email + "\u{1F}" + workspace, default: []].append(index)
        }
        var flagged = logins
        for members in groups.values where members.count > 1 {
            let kept = members.first { logins[$0].active } ?? members[0]
            for index in members where index != kept && logins[index].id != nil && !logins[index].active { flagged[index].duplicate = true }
        }
        return flagged
    }

    /// Adds a login: a sign-in in a folder of its own, kept and switched to if it lands on an
    /// account not listed yet.
    func addLogin(_ provider: String, method: SignInMethod? = nil, in folder: URL, quiet: Bool = false) {
        // A box's Claude adds an account of its own there; its Codex keeps one login, so adding
        // one is its sign-in.
        if onBox {
            guard addsOnBox(provider), flows[provider]?.step.live != true else { return signIn(provider, method: method, in: folder) }
            boxAim[provider] = ("k" + UUID().uuidString.lowercased().prefix(7), true)
            signIn(provider, method: method, in: folder, aim: .new)
            if flows[provider]?.step.live != true { boxAim[provider] = nil }
            return
        }
        guard flows[provider]?.step.live != true, let id = try? CLIProfiles.prepare(provider) else { return }
        adding[provider] = id
        signIn(provider, method: method, in: folder, quiet: quiet)
        if flows[provider]?.step.live != true { dropAdding(provider) }
    }

    /// Every chat of the CLI moves to `id`'s login (nil: main) without signing in again: its
    /// working chats stop first, then each starts again as the new login. Only a login picked by
    /// hand gets here (`LoginPick`): no limit, error, timer or restore moves a CLI to another.
    func switchLogin(_ provider: String, to id: String?, _ pick: LoginPick) {
        if onBox { return switchBox(provider, to: id) }
        guard flows[provider]?.step.live != true, CLIProfiles.active(provider) != id else { return }
        // A login on a box isn't this Mac's to run, nor one moving.
        guard logins(provider).first(where: { $0.id == id })?.onBox == nil, !isMoving(provider, id) else { return }
        UILog.event("account-switch", ["cli": provider, "login": Self.loginKey(id)])
        stopWork(provider)
        CLIProfiles.activate(provider, id)
        dismissOutcome(provider)
        loginsVersion += 1
        rewatch(provider)
        // A read of the old login still under way is dropped.
        epoch += 1
        reads = [:]
        reading = []
        statuses[provider] = .unknown
        known[provider] = nil
        bump(provider)
        Task { await refresh(provider) }
    }

    /// A box chat moves to another of the box's accounts (its folder's new chats too): the box
    /// stops its work and starts its CLI again on its session. Nothing on this Mac changes.
    private func switchBox(_ provider: String, to id: String?) {
        guard let box, flows[provider]?.step.live != true, let rows = boxLogins[provider],
            let row = rows.first(where: { $0.id == id }), !row.active
        else { return }
        UILog.event("account-switch", ["cli": provider, "login": Self.loginKey(id), "on": "box"])
        boxLogins[provider] = rows.map { Login(id: $0.id, email: $0.email, active: $0.id == id, workspace: $0.workspace, signedOut: $0.signedOut) }
        dismissOutcome(provider)
        // A read of the old account still under way is dropped (as a switch here drops them all).
        epoch += 1
        reads = [:]
        reading = []
        statuses[provider] = .unknown
        known[provider] = nil
        Task {
            if let why = await box.switchTo(provider, id) {
                flows[provider] = Flow(method: nil, step: .failed(why), switching: false)
            }
            await refresh(provider)
            box.switched()
        }
    }

    /// Signs an added login out (its folder's only) and forgets it.
    func removeLogin(_ provider: String, _ id: String) {
        guard !onBox, CLIProfiles.active(provider) != id, let ops = ops(provider) else { return }
        let duplicate = logins(provider).first { $0.id == id }?.duplicate == true
        UILog.event("account-remove", ["cli": provider, "login": id, "duplicate": duplicate ? "yes" : "no"])
        Task { await discard(CLIProfiles.Pin(cli: provider, id: id), signOut: ops) }
    }

    private func discard(_ pin: CLIProfiles.Pin, signOut ops: AccountOps, email signedInAs: String? = nil) async {
        guard let id = pin.id else { return }
        // A login moved to a box (or a new one that landed on such an account) is only
        // forgotten here: its sign-out would end it there.
        let email = signedInAs ?? CLIProfiles.added(pin.cli).first { $0.id == id }?.email
        let moved = signedInHere[pin.cli, default: []].contains(id) ? nil : CLIProfiles.movedTo(pin.cli, email: email)
        if Self.signOutRefusal(onBox: onBox, movedTo: moved) == nil {
            await CLIProfiles.$pinned.withValue(pin) { try? await ops.calls.signOut() }
        }
        CLIProfiles.remove(pin.cli, id)
        lapsed[pin.cli]?.remove(id)
        loginsVersion += 1
        rewatch(pin.cli)
    }

    /// A sign-in that didn't finish: its folder goes, once its CLI has (`handle`, cancelled
    /// first), so nothing writes into it after. Another login's stays as it was.
    private func dropAdding(_ provider: String, after handle: SignInHandle? = nil) {
        aimed[provider] = nil
        boxAim[provider] = nil
        let id = adding.removeValue(forKey: provider)
        Task {
            await handle?.cancel()
            if let id { CLIProfiles.remove(provider, id) }
        }
    }

    /// The account is one listed already (the same email in the same organisation or plan),
    /// or the one it was over.
    private func isListed(_ provider: String, _ identity: AccountIdentity, _ before: AccountIdentity?) -> Bool {
        if let before, identity.isSameAccount(as: before) { return true }
        guard let email = identity.email?.lowercased() else { return false }
        return logins(provider).contains { !$0.signedOut && $0.email?.lowercased() == email && $0.workspace == identity.workspace }
    }

    /// What a read of a login that isn't active found: who it is now, or that it's signed out.
    private func noteLogin(_ provider: String, _ id: String?, _ reading: AccountReading) {
        switch reading {
        case .signedIn(let identity):
            lapsed[provider]?.remove(Self.loginKey(id))
            signedInHere[provider, default: []].insert(Self.loginKey(id))
            if CLIProfiles.noteBack(provider, email: identity.email) { loginsVersion += 1 }
            if CLIProfiles.note(provider, login: id, email: identity.email, workspace: identity.workspace) { loginsVersion += 1 }
        case .signedOut:
            lapsed[provider, default: []].insert(Self.loginKey(id))
        }
    }

    private static func email(_ reading: AccountReading) -> String? {
        if case .signedIn(let identity) = reading { identity.email } else { nil }
    }

    /// A login as the logs and `lapsed` name it: "main" or its id.
    static func loginKey(_ id: String?) -> String { id ?? "main" }

    private static func words(_ aim: Aim, adding: Bool) -> String {
        if adding { return "new" }
        switch aim {
        case .active: return "active"
        case .new: return "new"
        case .login(let id): return loginKey(id)
        }
    }

    /// Every login's file is watched, the active one's and the others': a change to another's is
    /// read in its own folder, so its row says who it is.
    private func rewatch(_ provider: String) {
        guard activeObserver != nil, let ops = ops(provider) else { return }
        let ids: [String?] = [nil] + (CLIProfiles.supports(provider) ? CLIProfiles.added(provider).map(\.id) : [])
        let keys = Set(ids.map { Self.watchKey(provider, $0) })
        for key in watches.keys where key.hasPrefix(provider + "/") && !keys.contains(key) {
            watches[key] = nil
            stamps[key] = nil
        }
        for id in ids {
            let key = Self.watchKey(provider, id)
            guard watches[key] == nil else { continue }
            let file = ops.loginFile(CLIProfiles.environment(provider, login: id))
            stamps[key] = ops.stamp.flatMap { stamp in (try? Data(contentsOf: file)).flatMap(stamp) }
            watches[key] = FileWatch(file) { [weak self] in self?.fileChanged(provider, login: id) }
        }
    }

    private static func watchKey(_ provider: String, _ id: String?) -> String { provider + "/" + loginKey(id) }

    /// The popup closed: an outcome goes, and the next open shows rest. A flow under way goes on.
    func dismissOutcome(_ provider: String) {
        guard let flow = flows[provider], !flow.step.live else { return }
        flows[provider] = nil
    }

    /// How many of the CLI's chats, in any window, have a turn, a background agent or a command
    /// running: what a sign-out or a switch stops.
    package func workingChats(_ provider: String) -> Int { liveChats(provider).filter(\.hasWork).count }

    // MARK: Chats

    func register(_ chat: Chat) {
        chats.removeAll { $0.chat == nil }
        chats.append(WeakChat(chat: chat))
    }

    private func liveChats(_ provider: String) -> [Chat] {
        chats.compactMap(\.chat).filter { $0.provider.id == provider }
    }

    // MARK: The browser and the clipboard

    /// Opens a sign-in page in the browser. Under a storyline host nothing opens: the host
    /// is told instead.
    private static func open(_ url: URL) {
        if let opened = StorylineSeams.opened {
            opened(url)
        } else if !StoryHost.installed {
            StoryHost.open(url)
        }
    }

    /// Copy link / Copy code. A storyline host's copies go to a pasteboard of its own.
    func copy(_ text: String) {
        let board = StoryHost.installed ? NSPasteboard(name: StoryHost.board) : .general
        board.clearContents()
        board.setString(text, forType: .string)
    }

    // MARK: Changes outside Kore

    /// Watches every login's file of each CLI, and checks again when Kore becomes active (at
    /// most once a 30 s). Not under a storyline host, whose CLIs are scripted.
    func watch() {
        guard !StoryHost.installed, activeObserver == nil else { return }
        CLIProfiles.sweep()
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameActive() }
        }
        for provider in Registry.all.map(\.id) { rewatch(provider) }
    }

    /// Settles for a second (a login writes the file more than once), then reads the status if
    /// the account in it changed: the active login's as the CLI's, another's in its own folder.
    private func fileChanged(_ provider: String, login id: String?) {
        let key = Self.watchKey(provider, id)
        settling[key]?.cancel()
        settling[key] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.settling[key] = nil
            // A move changes the file itself: it reads its own result.
            guard !self.isMoving(provider, id) else { return }
            // A login's file changed: one sign-in held on a box too is looked for again.
            if !self.onBox { LoginMoves.shared.check() }
            guard await self.accountMoved(provider, login: id) else { return }
            if CLIProfiles.active(provider) == id {
                await self.refresh(provider)
            } else {
                await self.readLogin(provider, id)
            }
        }
    }

    /// Reads a login that isn't active, in its own folder.
    private func readLogin(_ provider: String, _ id: String?) async {
        guard let ops = ops(provider), !isMoving(provider, id) else { return }
        let reply = await CLIProfiles.$pinned.withValue(CLIProfiles.Pin(cli: provider, id: id)) { try? await ops.calls.status() }
        guard let reply, CLIProfiles.active(provider) != id else { return }
        noteLogin(provider, id, ops.parse(reply))
    }

    /// Whether the file's account changed since last seen; always, for a file Kore doesn't read.
    /// The file (~80 KB, rewritten by every CLI as it works) is read and parsed off the main
    /// thread.
    private func accountMoved(_ provider: String, login id: String?) async -> Bool {
        guard let ops = ops(provider) else { return false }
        guard let stamp = ops.stamp else { return true }
        let key = Self.watchKey(provider, id)
        let file = ops.loginFile(CLIProfiles.environment(provider, login: id))
        let now = await Task.detached(priority: .utility) { (try? Data(contentsOf: file)).flatMap(stamp) }.value
        defer { stamps[key] = now }
        return stamps[key] != .some(now)
    }

    private func becameActive() {
        for watch in watches.values { watch.rearm() }
        checkHandOffs()
        guard activation.pass() else { return }
        for provider in statuses.keys where flows[provider]?.step.live != true {
            Task { await refresh(provider) }
        }
    }

    /// Back in Kore during a Terminal hand-off: read at once, whatever the throttle says.
    private func checkHandOffs() {
        for (provider, flow) in flows where flow.step == .terminal {
            Task { await refresh(provider) }
        }
    }

    // MARK: Storylines

    /// Back to nothing known, nothing under way (a storyline's start).
    package func reset() {
        loginUsage.reset()
        signedInHere = [:]
        epoch += 1
        for provider in Array(handles.keys) { let handle = end(provider); Task { await handle?.cancel() } }
        for provider in serials.keys { serials[provider, default: 0] += 1 }
        statuses = [:]
        policies = [:]
        flows = [:]
        known = [:]
        lastMethod = [:]
        reads = [:]
        reading = []
        missing = []
        CLIInstalls.shared.reset()
        lapsed = [:]
        aimed = [:]
    }
}

private struct WeakChat {
    weak var chat: Chat?
}
