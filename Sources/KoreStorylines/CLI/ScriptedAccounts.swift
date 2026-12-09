import Foundation
import KoreCore
import KoreUI
import src

@MainActor
package final class ScriptedAccounts {
    package static let shared = ScriptedAccounts()

    package enum Call: Equatable, Sendable {
        case status(String)
        case signIn(String, String)
        case cancel(String)
        case signOut(String)
        case opened(String)
        case key(String)
        case loginInput(String)
        case terminal(String, String)
        case refresh(String)
    }

    package enum Start: Sendable {
        case browser
        case deviceCode(String)
        case fails(String)
    }

    package private(set) var log: [Call] = []
    package var status: [String: JSONValue] = [:]
    var statusOf: [String: JSONValue] = [:]
    package var start: [String: Start] = [:]
    var signOutFails: [String: String] = [:]
    var statusFails: [String: String] = [:]
    package var policy: [String: JSONValue] = [:]
    var keyFails: [String: String] = [:]
    package private(set) var keys: [String: String] = [:]
    var chosenFile: URL?
    package var lookup: Set<String> = []
    let loginVault = MemoryLoginVault()
    private var waiting: [String: CheckedContinuation<JSONValue?, any Error>] = [:]

    package func install() {
        StorylineSeams.accounts = { [unowned self] provider in calls(provider) }
        StorylineSeams.opened = { [unowned self] url in log.append(.opened(url.host() ?? "")) }
        StorylineSeams.chooseFile = { [unowned self] in chosenFile }
        LoginVault.store.value = loginVault
        LoginMoves.shared.boxes = { [] }
    }

    package func reset() {
        for wait in waiting.values { wait.resume(throwing: CancellationError()) }
        waiting = [:]
        log = []
        status = ["claude": Self.claude(), "codex": Self.codex()]
        statusOf = [:]
        start = [:]
        signOutFails = [:]
        statusFails = [:]
        policy = [:]
        keyFails = [:]
        keys = [:]
        chosenFile = nil
        lookup = []
        if CLIExecutable.places.value != nil { CLIExecutable.look(in: nil) }
        CLIInstaller.standIn.value = nil
        StorylineSeams.loginUsage = nil
        try? FileManager.default.removeItem(at: ClaudeSettings.keyFile)
        loginVault.removeAll()
        LoginMoves.shared.boxes = { [] }
        LoginMoves.shared.reset()
        if ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?.isEmpty == false {
            try? FileManager.default.removeItem(at: ClaudeSettings.userFile())
            try? FileManager.default.removeItem(at: SettingsFile.backup(of: ClaudeSettings.userFile()))
        }
        CLIProfiles.root.value = nil
        CLIProfiles.mains.value = [:]
        CLIProfiles.reload()
        AccountStore.shared.reset()
    }

    package func finish(_ provider: String, as reply: JSONValue) {
        status[provider] = reply
        statusOf[Self.read(provider)] = nil
        let answer: JSONValue? = provider == "codex" ? .some(reply) : .none
        waiting.removeValue(forKey: provider)?.resume(returning: answer)
    }

    package func fail(_ provider: String, _ reason: String) {
        waiting.removeValue(forKey: provider)?.resume(throwing: Said(reason))
    }

    private static func read(_ provider: String) -> String {
        "\(provider)/\((CLIProfiles.pinned.map { $0.id } ?? CLIProfiles.active(provider)) ?? "main")"
    }

    package nonisolated static func failure(_ provider: String, _ said: String) -> any Error {
        provider == "codex" ? CodexAppServer.Failure.rpc(code: -32603, message: said) : ClaudeSession.Failure.controlError(said)
    }

    func isWaiting(_ provider: String) -> Bool { waiting[provider] != nil }

    private func calls(_ provider: String) -> AccountCalls {
        AccountCalls(
            status: { @MainActor [unowned self] in
                log.append(.status(provider))
                if lookup.contains(provider), await CLIExecutable.located(provider) == nil {
                    throw CLIExecutable.Failure.notFound(name: provider, searched: [])
                }
                if let said = statusFails[provider] { throw Self.failure(provider, said) }
                return reply(provider)
            },
            signIn: { @MainActor [unowned self] mechanism, _ in
                log.append(.signIn(provider, Self.words(mechanism)))
                switch mechanism {
                case .terminal(let arguments):
                    log.append(.terminal(provider, arguments.joined(separator: " ")))
                    return handle(provider, url: nil, code: nil)
                case .awsRefresh:
                    log.append(.refresh(provider))
                    return handle(provider, url: nil, code: nil)
                default: break
                }
                switch start[provider] ?? .browser {
                case .fails(let reason):
                    throw Said(reason)
                case .browser:
                    if case .codexLogin(let params) = mechanism, params["type"]?.string == "chatgptDeviceCode" {
                        return handle(provider, url: Self.web("https://auth.openai.com/codex/device"), code: "DEMO-CODE")
                    }
                    return handle(provider, url: Self.page(provider), code: nil, opensItself: mechanism == .claudeSSO)
                case .deviceCode(let code):
                    return handle(provider, url: Self.web("https://auth.openai.com/codex/device"), code: code)
                }
            },
            useKey: { @MainActor [unowned self] key in
                if let reason = keyFails.removeValue(forKey: provider) { throw Said(reason) }
                keys[provider] = key
                log.append(.key(provider))
                guard provider == "codex" else {
                    try ClaudeSettingsStore.saveKey(key)
                    return nil
                }
                let account: JSONValue = ["account": ["type": "apiKey"], "requiresOpenaiAuth": true]
                status[provider] = account
                return account
            },
            signOut: { @MainActor [unowned self] in
                log.append(.signOut(provider))
                if let reason = signOutFails[provider] { throw Said(reason) }
                status[provider] = provider == "codex" ? ["account": nil, "requiresOpenaiAuth": true] : ["loggedIn": false, "authMethod": "none"]
            })
    }

    private func reply(_ provider: String) -> JSONValue {
        var reply = statusOf[Self.read(provider)] ?? status[provider] ?? .null
        if provider == "claude", case .object(var fields) = reply {
            switch ClaudeSettings.saved(in: ClaudeSettingsStore.read()) {
            case .platform(let platform, _):
                fields = ["loggedIn": true, "authMethod": "third_party", "apiProvider": .string(platform.provider)]
            case .key, .oldKey:
                fields = ["loggedIn": true, "authMethod": "api_key_helper", "apiKeySource": "apiKeyHelper", "apiProvider": "firstParty"]
            case nil: break
            }
            reply = .object(fields)
        }
        if case .object(var fields) = reply, case .object(let extra)? = policy[provider] {
            fields.merge(extra) { $1 }
            reply = .object(fields)
        }
        return reply
    }

    private func handle(_ provider: String, url: URL?, code: String?, opensItself: Bool = false) -> SignInHandle {
        let submit: (@Sendable (String) async throws -> Void)?
        if code == nil && url != nil {
            submit = { @MainActor [unowned self] input in
                if provider == "codex" { _ = try LoginCallback.localhostURL(input, authorizationURL: Self.page(provider)) }
                else { _ = try LoginCallback.code(input, authorizationURL: Self.page(provider)) }
                log.append(.loginInput(provider))
                finish(provider, as: status[provider] ?? .null)
            }
        } else { submit = nil }
        return SignInHandle(
            url: url, code: code, opensItself: opensItself,
            wait: { @MainActor [unowned self] in
                try await withCheckedThrowingContinuation { waiting[provider] = $0 }
            },
            cancel: { @MainActor [unowned self] in
                log.append(.cancel(provider))
                waiting.removeValue(forKey: provider)?.resume(throwing: CancellationError())
            },
            manualURL: code == nil ? url : nil,
            submit: submit)
    }

    private static func page(_ provider: String) -> URL {
        web((provider == "codex" ? "https://auth.openai.com/oauth/authorize" : "https://claude.com/cai/oauth/authorize")
            + "?state=demo-state&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback")
    }

    private static func web(_ text: String) -> URL { URL(string: text) ?? URL(fileURLWithPath: "/") }

    private static func words(_ mechanism: SignInMethod.Mechanism) -> String {
        switch mechanism {
        case .claudeAuthenticate(let fields): fields.keys.sorted().map { "\($0)=\(fields[$0].map(describe) ?? "")" }.joined(separator: ",")
        case .codexLogin(let params): "type=\(params["type"]?.string ?? "")"
        case .claudeSSO: "sso"
        case .claudeKey, .codexKey: "key"
        case .platform(let platform): platform.rawValue
        case .awsRefresh: "awsRefresh"
        case .terminal(let arguments): "terminal " + arguments.joined(separator: " ")
        case .none: "none"
        }
    }

    private static func describe(_ value: JSONValue) -> String {
        if let bool = value.bool { return "\(bool)" }
        return value.string ?? "?"
    }

    package static func claude(
        email: String = "you@example.com", org: String = "you@example.com's Organization", plan: String = "max"
    ) -> JSONValue {
        [
            "loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty", "email": .string(email), "orgId": "org-1",
            "orgName": .string(org), "subscriptionType": .string(plan),
        ]
    }

    package static func codex(email: String = "you@example.com", plan: String = "prolite") -> JSONValue {
        ["account": ["type": "chatgpt", "email": .string(email), "planType": .string(plan)], "requiresOpenaiAuth": true]
    }

    private struct Said: LocalizedError {
        let text: String
        init(_ text: String) { self.text = text }
        var errorDescription: String? { text }
    }
}
