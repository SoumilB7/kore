import Foundation
import KoreCore
import LinkProtocol
import src

extension AccountStore {
    package struct LinkLogin: Equatable {
        package var id: String
        package var email: String?
        package var workspace: String?
        package var active: Bool
        package var signedOut: Bool
        package var duplicate: Bool
    }

    package struct LinkMethod: Equatable {
        package var id: String
        package var label: String
        package var hint: String?
        package var group: String?
        package var kind: String
        package var onLink: Bool
    }

    package struct LinkFlow: Equatable {
        package var serial: Int
        package var method: String?
        package var startedByLink: Bool
        package var switching: Bool
        package var step: String
        package var url: String?
        package var code: String?
        package var takesPaste: Bool
        package var error: String?
    }

    package struct LinkAccount: Equatable {
        package var status: String
        package var email: String?
        package var plan: String?
        package var workspace: String?
        package var method: String?
        package var privacy: Bool
        package var logins: [LinkLogin]
        package var methods: [LinkMethod]
        package var workingChats: Int
        package var flow: LinkFlow?
    }

    package func linkAccount(_ provider: String) -> LinkAccount {
        let privacy = AccountPrivacy.shared.on
        let shown: (String?) -> String? = { $0.map { privacy ? AccountPrivacy.mask($0) : $0 } }
        var account = LinkAccount(
            status: "unknown", privacy: privacy,
            logins: logins(provider).map {
                LinkLogin(
                    id: Self.loginKey($0.id), email: shown($0.email), workspace: $0.workspace, active: $0.active, signedOut: $0.signedOut,
                    duplicate: $0.duplicate)
            },
            methods: methods(provider).filter { $0.runs }.map {
                LinkMethod(
                    id: $0.id, label: $0.label, hint: $0.hint, group: $0.group?.title, kind: Self.linkKind($0.kind),
                    onLink: Self.linkFinishes($0))
            },
            workingChats: workingChats(provider), flow: linkFlow(provider))
        switch status(provider) {
        case .signedIn(let identity):
            account.status = "signedIn"
            account.email = shown(identity.email)
            account.plan = identity.plan
            account.workspace = identity.organization
            account.method = identity.method
        case .signedOut: account.status = "signedOut"
        case .unreadable: account.status = "unreadable"
        case .unknown: break
        }
        return account
    }

    package func linkUsage(_ provider: String) -> [AccountUsage] {
        let privacy = AccountPrivacy.shared.on
        let shown: (String?) -> String? = { $0.map { privacy ? AccountPrivacy.mask($0) : $0 } }
        let tracks = UsageCues.shared.tracks
        let identity: AccountIdentity? = if case .signedIn(let identity) = status(provider) { identity } else { nil }
        func windows(_ email: String?) -> [AccountUsage.Limit] {
            guard let hash = PlanSnapshot.account(email: email), let mine = tracks[provider + ":" + hash] else { return [] }
            return AccountUsage.limits(mine)
        }
        var logins = logins(provider).filter { $0.onBox == nil }
        if logins.isEmpty, let identity { logins = [Login(id: nil, email: identity.email, active: true, workspace: identity.organization)] }
        return logins.compactMap { login in
            var limits = windows(login.email)
            var plan = login.active ? AccountUsage.pill(plan: identity?.plan, perToken: false) : nil
            let key = LoginUsage.Key(provider, login, generation: generation(provider))
            if case .ready(let reading, _) = loginUsage.state(key), LoginUsage.matches(reading.account, key) {
                limits = AccountUsage.merge(limits, AccountUsage.limits(UsageCueBook.Reading.from(reading)))
                plan = AccountUsage.pill(reading) ?? plan
            }
            guard login.email != nil || !limits.isEmpty else { return nil }
            return AccountUsage(login: Self.loginKey(login.id), email: shown(login.email), active: login.active, plan: plan, limits: limits)
        }
    }

    package func linkReadUsage(_ provider: String) {
        let keys = logins(provider).map { LoginUsage.Key(provider, $0, generation: generation(provider)) }
        guard keys.contains(where: \.active) else { return }
        let usage = loginUsage
        Task { await usage.refresh(keys) }
    }

    static func linkFinishes(_ method: SignInMethod) -> Bool {
        switch method.mechanism {
        case .claudeAuthenticate, .awsRefresh: true
        case .codexLogin: method.kind == .deviceCode
        default: false
        }
    }

    private static func linkKind(_ kind: SignInMethod.Kind) -> String {
        switch kind {
        case .browserOAuth: "browserOAuth"
        case .deviceCode: "deviceCode"
        case .secret: "secret"
        case .terminal: "terminal"
        case .external: "external"
        }
    }

    private func linkFlow(_ provider: String) -> LinkFlow? {
        guard let flow = flow(provider) else { return nil }
        let serial = signInSerial(provider)
        let byLink = linkStarted[provider] == serial
        var out = LinkFlow(
            serial: serial, method: flow.method, startedByLink: byLink, switching: flow.switching, step: "starting", takesPaste: false)
        switch flow.step {
        case .starting: out.step = "starting"
        case .browser:
            out.step = "page"
            if byLink, let manual = manualSignInURL(provider) {
                out.url = manual.absoluteString
                out.takesPaste = acceptsSignInInput(provider)
            }
        case .code(let code, let url):
            out.step = "code"
            if byLink {
                out.url = url.absoluteString
                out.code = code
            }
        case .terminal: out.step = "starting"
        case .refreshing: out.step = "refreshing"
        case .signingIn: out.step = "signingIn"
        case .signingOut: out.step = "signingOut"
        case .signedIn, .refreshed, .saved, .signedOutOf: out.step = "signedIn"
        case .switched: out.step = "switched"
        case .same: out.step = "same"
        case .failed(let why), .keyFailed(let why), .refreshFailed(let why), .signOutFailed(let why):
            out.step = "failed"
            out.error = why
        case .timedOut: out.step = "timedOut"
        }
        return out
    }

    package enum LinkAim: Equatable {
        case active
        case new
        case login(String)
    }

    package enum LinkOutcome: Equatable {
        case ok
        case busy
        case mac
        case goneLogin
        case goneFlow
        case staleFlow
        case invalid(String)
        case failed(String)
    }

    private var linkFolder: URL { FileManager.default.homeDirectoryForCurrentUser }

    package func linkSignIn(_ provider: String, method id: String?, aim: LinkAim) -> LinkOutcome {
        if flow(provider)?.step.live == true { return .busy }
        let runnable = methods(provider)
        guard let method = id.map({ id in runnable.first { $0.id == id } }) ?? currentMethod(provider) else {
            return .invalid("This CLI doesn't offer that sign-in.")
        }
        guard Self.linkFinishes(method) else { return .mac }
        switch aim {
        case .new:
            guard method.ownsLogin else { return .invalid("That sign-in can't add a login of its own.") }
            addLogin(provider, method: method, in: linkFolder, quiet: true)
        case .active:
            signIn(provider, method: method, in: linkFolder, quiet: true)
        case .login(let key):
            guard let login = logins(provider).first(where: { Self.loginKey($0.id) == key }) else { return .goneLogin }
            signIn(provider, method: method, in: linkFolder, aim: login.active ? .active : .login(login.id), quiet: true)
        }
        return flow(provider)?.step.live == true ? .ok : .failed("The sign-in didn't start.")
    }

    package func linkSubmit(_ provider: String, serial: Int, input: String) async -> LinkOutcome {
        guard flow(provider) != nil else { return .goneFlow }
        guard signInSerial(provider) == serial, linkStarted[provider] == serial else { return .staleFlow }
        guard acceptsSignInInput(provider) else { return .staleFlow }
        do {
            try await submitSignIn(input, provider: provider, serial: serial)
            return .ok
        } catch {
            return .failed("The CLI didn't take that code.")
        }
    }

    package func linkCancel(_ provider: String) -> LinkOutcome {
        guard let flow = flow(provider) else { return .goneFlow }
        guard flow.step.cancellable else { return .busy }
        cancel(provider)
        return .ok
    }

    package func linkSwitch(_ provider: String, to key: String) -> LinkOutcome {
        if flow(provider)?.step.live == true { return .busy }
        guard let login = logins(provider).first(where: { Self.loginKey($0.id) == key }) else { return .goneLogin }
        if login.active { return .ok }
        switchLogin(provider, to: login.id, LoginPick.byHandOnLink())
        return .ok
    }

    package func linkRemove(_ provider: String, _ key: String) -> LinkOutcome {
        guard let login = logins(provider).first(where: { Self.loginKey($0.id) == key }), let id = login.id else { return .goneLogin }
        guard !login.active else { return .invalid("The login in use can't be removed; switch first.") }
        removeLogin(provider, id)
        return .ok
    }

    package func linkSignOut(_ provider: String) -> LinkOutcome {
        if flow(provider)?.step.live == true { return .busy }
        guard case .signedIn = status(provider) else { return .invalid("It isn't signed in.") }
        signOut(provider)
        return .ok
    }

    package static func linkSetPrivacy(_ on: Bool) { AccountPrivacy.shared.on = on }
}
