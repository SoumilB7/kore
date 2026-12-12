import AppKit
import KoreCore
import Observation
import src

@MainActor @Observable
package final class AccountStore {
    package static let shared = AccountStore()

    @ObservationIgnored package let calls: (@MainActor (String) -> AccountOps?)?

    package init(calls: (@MainActor (String) -> AccountOps?)? = nil) {
        self.calls = calls
        if calls != nil {
            loginUsage = LoginUsage(
                read: { [weak self] provider, login in
                    guard let box = self?.box else { throw UsageUnavailable() }
                    return try await box.usage(provider, login)
                }, cues: false)
        }
    }

    var onBox: Bool { calls != nil }

    package struct BoxLogins {
        package var list: @MainActor (_ provider: String) async -> [Login]?
        package var switchTo: @MainActor (_ provider: String, _ login: String?) async -> String?
        package var usage: @MainActor (_ provider: String, _ login: String?) async throws -> PlanReading
        package var viewedIsMain: @MainActor () -> Bool
        package var viewed: @MainActor () -> String = { AccountStore.boxDefault }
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

    static let boxDefault = "main"

    func addsOnBox(_ provider: String) -> Bool { onBox && box != nil && provider == "claude" }

    @ObservationIgnored private var boxAim: [String: (login: String, new: Bool)] = [:]

    private func boxLogin(_ provider: String, _ aim: Aim) -> String? {
        if let aimed = boxAim[provider] { return aimed.login }
        guard let box else { return nil }
        if case .login(let id) = aim { return id ?? Self.boxDefault }
        return box.viewed()
    }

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
        flows[provider]?.step = .signedIn
        switchBox(provider, to: aimed.login)
        flows[provider] = Flow(method: nil, step: .switched, switching: false)
        return .switched
    }

    @ObservationIgnored package var box: BoxLogins?
    private(set) var boxLogins: [String: [Login]] = [:]
    @ObservationIgnored private(set) var loginUsage: LoginUsage = .shared
    @ObservationIgnored private var signedInHere: [String: Set<String>] = [:]

    static func signOutRefusal(onBox: Bool, movedTo box: String?) -> String? {
        if onBox { return "Kore doesn't sign anyone out on a box: that would end the login on every machine." }
        if let box { return "This login is signed in on \(LoginMoves.shared.placeName(box)) now: signing out here would end it there too." }
        return nil
    }

    static let patience: Duration = .seconds(10 * 60)
    static let deviceExpiry: Duration = .seconds(15 * 60)

    package enum Status: Equatable {
        case unknown
        case signedIn(AccountIdentity)
        case signedOut
        case unreadable(String?)
    }

    package enum Step: Equatable {
        case starting
        case browser(URL)
        case code(String, URL)
        case terminal
        case refreshing
        case signingIn
        case signingOut
        case signedIn
        case switched
        case same
        case refreshed
        case saved
        case signedOutOf(String)
        case failed(String?)
        case keyFailed(String?)
        case refreshFailed(String?)
        case signOutFailed(String?)
        case timedOut

        var live: Bool {
            switch self {
            case .starting, .browser, .code, .terminal, .refreshing, .signingIn, .signingOut: true
            default: false
            }
        }

        var cancellable: Bool {
            switch self {
            case .starting, .browser, .code, .terminal, .refreshing: true
            default: false
            }
        }
    }

    package struct Flow: Equatable {
        let method: String?
        var step: Step
        let switching: Bool
    }

    enum Aim: Equatable {
        case active
        case new
        case login(String?)
    }

    private(set) var statuses: [String: Status] = [:]
    private(set) var policies: [String: LoginPolicy] = [:]
    private(set) var flows: [String: Flow] = [:]
    private(set) var generations: [String: Int] = [:]
    private(set) var reading: Set<String> = []
    private(set) var missing: Set<String> = []

    @ObservationIgnored private var lastMethod: [String: String] = [:]
    @ObservationIgnored private var known: [String: String] = [:]
    @ObservationIgnored private var handles: [String: SignInHandle] = [:]
    @ObservationIgnored private var timers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var serials: [String: Int] = [:]
    @ObservationIgnored private(set) var linkStarted: [String: Int] = [:]
    @ObservationIgnored private var reads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var chats: [WeakChat] = []
    @ObservationIgnored private var watches: [String: FileWatch] = [:]
    @ObservationIgnored private var stamps: [String: String?] = [:]
    @ObservationIgnored private var settling: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activation = Throttle(interval: 30)
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var adding: [String: String] = [:]
    @ObservationIgnored private var aimed: [String: CLIProfiles.Pin] = [:]
    private(set) var loginsVersion = 0
    private(set) var lapsed: [String: Set<String>] = [:]

    private(set) var moving: Set<String> = []

    func isMoving(_ provider: String, _ id: String?) -> Bool { moving.contains(provider + "/" + Self.loginKey(id)) }

    package func lockMove(_ provider: String, _ id: String?) -> Bool {
        guard moving.insert(provider + "/" + Self.loginKey(id)).inserted else { return false }
        CLIProfiles.moving.value.insert(provider + "/" + Self.loginKey(id))
        return true
    }

    package func unlockMove(_ provider: String, _ id: String?) {
        moving.remove(provider + "/" + Self.loginKey(id))
        CLIProfiles.moving.value.remove(provider + "/" + Self.loginKey(id))
    }

    package func readsSignedIn(_ provider: String, _ id: String?) async -> Bool {
        guard let ops = ops(provider) else { return false }
        CLIProfiles.moving.value.remove(provider + "/" + Self.loginKey(id))
        let reply = await CLIProfiles.$pinned.withValue(CLIProfiles.Pin(cli: provider, id: id)) { try? await ops.calls.status() }
        guard let reply, case .signedIn = ops.parse(reply) else { return false }
        return true
    }

    func loginsChanged(_ provider: String) {
        loginsVersion += 1
        rewatch(provider)
    }

    package func status(_ provider: String) -> Status { statuses[provider] ?? .unknown }
    func flow(_ provider: String) -> Flow? { flows[provider] }
    func generation(_ provider: String) -> Int { generations[provider] ?? 0 }
    func isReading(_ provider: String) -> Bool { reading.contains(provider) }
    func isMissing(_ provider: String) -> Bool { missing.contains(provider) }

    private func ops(_ provider: String) -> AccountOps? {
        if let calls { return calls(provider) }
        guard let ops = Registry.provider(provider)?.account else { return nil }
        guard let calls = StorylineSeams.accounts?(provider) else { return ops }
        return AccountOps(methods: ops.methods, parse: ops.parse, calls: calls, loginFile: ops.loginFile, stamp: ops.stamp)
    }

    func allMethods(_ provider: String) -> [SignInMethod] { ops(provider)?.methods ?? [] }

    func policy(_ provider: String) -> LoginPolicy { policies[provider] ?? LoginPolicy() }

    func methods(_ provider: String) -> [SignInMethod] {
        let policy = policy(provider)
        return allMethods(provider).filter { $0.allowed(by: policy) }
    }

    func menu(_ provider: String) -> [MethodMenuItem] {
        MethodMenuItem.build(allMethods(provider), policy: policy(provider), current: currentMethod(provider)?.id)
    }

    func addMenu(_ provider: String) -> [MethodMenuItem] {
        MethodMenuItem.build(allMethods(provider).filter(\.ownsLogin), policy: policy(provider), current: nil)
    }

    func loginMenu(_ provider: String, _ id: String?) -> [MethodMenuItem] {
        if onBox { return menu(provider) }
        return CLIProfiles.active(provider) == id ? menu(provider) : addMenu(provider)
    }

    func currentMethod(_ provider: String) -> SignInMethod? {
        let runnable = methods(provider)
        let current: String? =
            if case .signedIn(let identity) = status(provider) { identity.methodID } else { nil }
        for id in [lastMethod[provider], current].compactMap({ $0 }) {
            if let method = runnable.first(where: { $0.id == id }) { return method }
        }
        return runnable.first
    }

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
                statuses[provider] = LoginLapse.of(error) ? .signedOut : .unreadable(AccountReason.of(error))
            }
            reading.remove(provider)
            reads[provider] = nil
        }
        reads[provider] = read
        await read.value
    }

    private func noteMissing(_ provider: String, _ isMissing: Bool) {
        guard missing.contains(provider) != isMissing else { return }
        if isMissing { missing.insert(provider) } else { missing.remove(provider) }
    }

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

    private func bump(_ provider: String) {
        generations[provider, default: 0] += 1
        for chat in liveChats(provider) {
            chat.usage.accountChanged()
            chat.accountChanged()
        }
    }

    private func stopWork(_ provider: String) {
        let working = liveChats(provider).filter(\.hasWork)
        guard !working.isEmpty else { return }
        for chat in working { chat.stopAllWork() }
        UILog.event("account-stop-chats", ["cli": provider, "chats": String(working.count)])
    }

    func signIn(_ provider: String, method: SignInMethod? = nil, in folder: URL, aim: Aim = .active, quiet: Bool = false) {
        guard flows[provider]?.step.live != true, let ops = ops(provider), let method = method ?? currentMethod(provider), method.runs,
            !method.opensEditor
        else { return }
        if !onBox, case .login(let id) = aim, CLIProfiles.active(provider) != id { aimed[provider] = CLIProfiles.Pin(cli: provider, id: id) }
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

    func signInSerial(_ provider: String) -> Int { serials[provider, default: 0] }

    func acceptsSignInInput(_ provider: String) -> Bool {
        guard case .browser = flows[provider]?.step else { return false }
        return handles[provider]?.submit != nil
    }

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

    private func bumpIfSame(_ provider: String, _ before: AccountIdentity?, _ reading: AccountReading) {
        if case .signedIn(let now) = reading, let before, now.isSameAccount(as: before) { bump(provider) }
    }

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

    func signOut(_ provider: String) {
        guard flows[provider]?.step.live != true, let ops = ops(provider) else { return }
        if let why = Self.signOutRefusal(onBox: onBox, movedTo: movedActive(provider)) {
            flows[provider] = Flow(method: nil, step: .signOutFailed(why), switching: false)
            return
        }
        let serial = (serials[provider] ?? 0) + 1
        serials[provider] = serial
        let setting: AccountIdentity? = if !onBox, case .signedIn(let identity) = status(provider), identity.isKoreSetting { identity } else { nil }
        flows[provider] = Flow(method: nil, step: .signingOut, switching: false)
        for chat in liveChats(provider) where chat.hasWork { chat.stopAllWork() }
        Task {
            do {
                if let setting {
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

    func signOutOffered(_ provider: String) -> Bool { Self.signOutRefusal(onBox: onBox, movedTo: movedActive(provider)) == nil }

    private func movedActive(_ provider: String) -> String? {
        guard !onBox else { return nil }
        let id = CLIProfiles.active(provider)
        guard !signedInHere[provider, default: []].contains(Self.loginKey(id)) else { return nil }
        let email = id.map { id in CLIProfiles.added(provider).first { $0.id == id }?.email } ?? CLIProfiles.mainEmail(provider)
        return CLIProfiles.movedTo(provider, email: email)
    }

    func signInOffered(_ provider: String) -> Bool { true }

    func isActive(_ provider: String, _ id: String?) -> Bool {
        guard onBox else { return CLIProfiles.active(provider) == id }
        return logins(provider).first { $0.id == id }?.active ?? (id == nil)
    }

    package struct Login: Identifiable, Equatable {
        package let id: String?
        package let email: String?
        package let active: Bool
        package var workspace: String?
        package var signedOut = false
        package var duplicate = false
        package var onBox: String?
        package var from: String?

        package init(
            id: String?, email: String?, active: Bool, workspace: String? = nil, signedOut: Bool = false, duplicate: Bool = false,
            onBox: String? = nil, from: String? = nil
        ) {
            (self.id, self.email, self.active, self.workspace) = (id, email, active, workspace)
            (self.signedOut, self.duplicate, self.onBox, self.from) = (signedOut, duplicate, onBox, from)
        }
    }

    func noteBox(_ box: String, cli: String, signedIn emails: [String]) {
        guard !onBox else { return }
        if CLIProfiles.noteGone(cli, box: box, signedIn: Set(emails)) { loginsVersion += 1 }
    }

    func logins(_ provider: String) -> [Login] {
        _ = loginsVersion
        if onBox {
            if let rows = boxLogins[provider] { return rows }
            guard box != nil, !addsOnBox(provider), case .signedIn(let identity) = status(provider) else { return [] }
            return [Login(id: nil, email: identity.email, active: true, workspace: identity.workspace)]
        }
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

    func addLogin(_ provider: String, method: SignInMethod? = nil, in folder: URL, quiet: Bool = false) {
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

    func switchLogin(_ provider: String, to id: String?, _ pick: LoginPick) {
        if onBox { return switchBox(provider, to: id) }
        guard flows[provider]?.step.live != true, CLIProfiles.active(provider) != id else { return }
        guard logins(provider).first(where: { $0.id == id })?.onBox == nil, !isMoving(provider, id) else { return }
        UILog.event("account-switch", ["cli": provider, "login": Self.loginKey(id)])
        stopWork(provider)
        CLIProfiles.activate(provider, id)
        dismissOutcome(provider)
        loginsVersion += 1
        rewatch(provider)
        epoch += 1
        reads = [:]
        reading = []
        statuses[provider] = .unknown
        known[provider] = nil
        bump(provider)
        Task { await refresh(provider) }
    }

    private func switchBox(_ provider: String, to id: String?) {
        guard let box, flows[provider]?.step.live != true, let rows = boxLogins[provider],
            let row = rows.first(where: { $0.id == id }), !row.active
        else { return }
        UILog.event("account-switch", ["cli": provider, "login": Self.loginKey(id), "on": "box"])
        boxLogins[provider] = rows.map { Login(id: $0.id, email: $0.email, active: $0.id == id, workspace: $0.workspace, signedOut: $0.signedOut) }
        dismissOutcome(provider)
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

    func removeLogin(_ provider: String, _ id: String) {
        guard !onBox, CLIProfiles.active(provider) != id, let ops = ops(provider) else { return }
        let duplicate = logins(provider).first { $0.id == id }?.duplicate == true
        UILog.event("account-remove", ["cli": provider, "login": id, "duplicate": duplicate ? "yes" : "no"])
        Task { await discard(CLIProfiles.Pin(cli: provider, id: id), signOut: ops) }
    }

    private func discard(_ pin: CLIProfiles.Pin, signOut ops: AccountOps, email signedInAs: String? = nil) async {
        guard let id = pin.id else { return }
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

    private func dropAdding(_ provider: String, after handle: SignInHandle? = nil) {
        aimed[provider] = nil
        boxAim[provider] = nil
        let id = adding.removeValue(forKey: provider)
        Task {
            await handle?.cancel()
            if let id { CLIProfiles.remove(provider, id) }
        }
    }

    private func isListed(_ provider: String, _ identity: AccountIdentity, _ before: AccountIdentity?) -> Bool {
        if let before, identity.isSameAccount(as: before) { return true }
        guard let email = identity.email?.lowercased() else { return false }
        return logins(provider).contains { !$0.signedOut && $0.email?.lowercased() == email && $0.workspace == identity.workspace }
    }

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

    static func loginKey(_ id: String?) -> String { id ?? "main" }

    private static func words(_ aim: Aim, adding: Bool) -> String {
        if adding { return "new" }
        switch aim {
        case .active: return "active"
        case .new: return "new"
        case .login(let id): return loginKey(id)
        }
    }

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

    func dismissOutcome(_ provider: String) {
        guard let flow = flows[provider], !flow.step.live else { return }
        flows[provider] = nil
    }

    package func workingChats(_ provider: String) -> Int { liveChats(provider).filter(\.hasWork).count }

    func register(_ chat: Chat) {
        chats.removeAll { $0.chat == nil }
        chats.append(WeakChat(chat: chat))
    }

    private func liveChats(_ provider: String) -> [Chat] {
        chats.compactMap(\.chat).filter { $0.provider.id == provider }
    }

    private static func open(_ url: URL) {
        if let opened = StorylineSeams.opened {
            opened(url)
        } else if !StoryHost.installed {
            StoryHost.open(url)
        }
    }

    func copy(_ text: String) {
        let board = StoryHost.installed ? NSPasteboard(name: StoryHost.board) : .general
        board.clearContents()
        board.setString(text, forType: .string)
    }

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

    private func fileChanged(_ provider: String, login id: String?) {
        let key = Self.watchKey(provider, id)
        settling[key]?.cancel()
        settling[key] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.settling[key] = nil
            guard !self.isMoving(provider, id) else { return }
            if !self.onBox { LoginMoves.shared.check() }
            guard await self.accountMoved(provider, login: id) else { return }
            if CLIProfiles.active(provider) == id {
                await self.refresh(provider)
            } else {
                await self.readLogin(provider, id)
            }
        }
    }

    private func readLogin(_ provider: String, _ id: String?) async {
        guard let ops = ops(provider), !isMoving(provider, id) else { return }
        let reply = await CLIProfiles.$pinned.withValue(CLIProfiles.Pin(cli: provider, id: id)) { try? await ops.calls.status() }
        guard let reply, CLIProfiles.active(provider) != id else { return }
        noteLogin(provider, id, ops.parse(reply))
    }

    // The CLI rewrites this ~80 KB file constantly while it works; read and parse it off the main thread.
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

    private func checkHandOffs() {
        for (provider, flow) in flows where flow.step == .terminal {
            Task { await refresh(provider) }
        }
    }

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
