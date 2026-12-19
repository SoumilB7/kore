import Foundation
import KoreCore
import LinkProtocol
import Observation

@MainActor @Observable
package final class BoxAccounts {
    package enum Step: Equatable, Sendable {
        case idle
        case starting
        case waiting(HostWire.Page)
        case submitting(HostWire.Page)
        case failed(String)
    }

    package struct Line: Equatable, Sendable {
        package var said: String?
        package var signedIn: Bool?
        package var step = Step.idle

        package init(said: String? = nil, signedIn: Bool? = nil, step: Step = .idle) {
            self.said = said
            self.signedIn = signedIn
            self.step = step
        }
    }

    package static let gitHub = "gh"

    package private(set) var claude: [LinkAccount] = []
    private(set) var chatLogins: [String: String] = [:]
    private(set) var folderLogins: [String: String] = [:]
    package var viewing: (chatId: String?, folder: String?) = (nil, nil)

    package var viewedLogin: String { viewing.chatId.flatMap { chatLogins[$0] } ?? viewing.folder.flatMap { folderLogins[$0] } ?? LinkAccount.main }

    @discardableResult
    package func listClaude() async -> Bool {
        let (chatId, folder) = viewing
        let result = await connection.command { HostWire.accountList(id: $0, provider: "claude", chatId: chatId, folder: folder) }
        guard result.ok, let accounts = result.accounts else { return false }
        claude = accounts
        if let chatId, let login = result.login { chatLogins[chatId] = login }
        if let folder, let login = result.folderLogin { folderLogins[folder] = login }
        return true
    }

    package func switchClaude(to login: String) async -> String? {
        let (chatId, folder) = viewing
        let result = await connection.command {
            HostWire.accountSwitch(id: $0, provider: "claude", login: login, chatId: chatId, folder: chatId == nil ? folder : nil)
        }
        guard result.ok else { return result.message ?? "Couldn't switch on \(NodeNames.name(alias))" }
        if let chatId { chatLogins[chatId] = result.login ?? login }
        if let folder { folderLogins[folder] = result.folderLogin ?? login }
        return nil
    }

    package func usage(_ provider: String, _ login: String) async throws -> PlanReading {
        let result = await connection.command { HostWire.accountUsage(id: $0, provider: provider, login: login) }
        guard result.ok, let reading = result.reading else {
            throw HostRefusal(message: result.message ?? "Couldn't read usage on \(NodeNames.name(alias))")
        }
        return reading
    }

    package private(set) var lines: [String: Line] = [:]
    @ObservationIgnored private unowned let connection: HostConnection

    init(connection: HostConnection) { self.connection = connection }

    package func line(_ key: String) -> Line {
        var line = lines[key] ?? Line()
        if key == Self.gitHub, let on = connection.ghSignedIn {
            line.said = on ? "Signed in" : "Not signed in"
            line.signedIn = on
            if on, case .waiting = line.step { line.step = .idle }
        }
        return line
    }

    private func set(_ key: String, _ change: (inout Line) -> Void) {
        var line = lines[key] ?? Line()
        change(&line)
        lines[key] = line
    }

    private var alias: String { connection.alias }

    package func refresh(_ provider: String) async {
        let result = await connection.command { HostWire.refresh(id: $0, provider: provider) }
        if result.ok, let email = result.account?.email {
            let box = alias
            Task { await KoreUsage.shared.boxLogin(box: box, cli: provider, email: email) }
        }
        set(provider) {
            $0.said = result.message ?? (result.ok ? nil : "Couldn't read the login on \(NodeNames.name(alias))")
            $0.signedIn = result.signedIn
        }
    }

    package func signIn(_ provider: String) {
        Task { _ = await signInToEnd(provider) }
    }

    package func signInToEnd(_ provider: String, login: String? = nil, open: (@MainActor (URL) -> Void)? = nil) async -> String? {
        let failed = "Couldn't sign in on \(NodeNames.name(alias))"
        guard !busy(provider) else { return "It's already signing in on \(NodeNames.name(alias))" }
        set(provider) { $0.step = .starting }
        let result = await connection.command { HostWire.signIn(id: $0, provider: provider, login: login) }
        guard result.ok else {
            set(provider) { $0.step = .failed(result.message ?? failed) }
            return result.message ?? failed
        }
        let page = HostWire.page(result.message)
        set(provider) { $0.step = .waiting(page) }
        if let url = page.url { open?(url) }
        let done = await connection.later(result.id + HostWire.doneSuffix)
        set(provider) {
            $0.said = done.message ?? $0.said
            $0.signedIn = done.signedIn ?? $0.signedIn
            $0.step = done.ok ? .idle : .failed(done.message ?? failed)
        }
        return done.ok ? nil : done.message ?? failed
    }

    package func submit(_ provider: String, code: String) {
        guard case .waiting(let page) = line(provider).step, !code.isEmpty else { return }
        set(provider) { $0.step = .submitting(page) }
        Task {
            let result = await connection.command { HostWire.submit(id: $0, provider: provider, input: code) }
            if !result.ok { set(provider) { $0.step = .waiting(page) } }
        }
    }

    package func cancel(_ provider: String) {
        set(provider) { $0.step = .idle }
        guard provider != Self.gitHub else { return }
        Task { _ = await connection.command { HostWire.cancelSignIn(id: $0, provider: provider) } }
    }

    package func signInGitHub() {
        guard !busy(Self.gitHub) else { return }
        set(Self.gitHub) { $0.step = .starting }
        Task {
            let (result, raw) = await connection.commandRaw { HostWire.gitHub(id: $0) }
            guard result.ok, let page = HostWire.gitHubPage(raw) else {
                set(Self.gitHub) { $0.step = .failed(result.message ?? "Couldn't start GitHub's sign-in on \(NodeNames.name(alias))") }
                return
            }
            set(Self.gitHub) { $0.step = .waiting(page) }
        }
    }

    private func busy(_ key: String) -> Bool {
        switch line(key).step {
        case .starting, .waiting, .submitting: true
        case .idle, .failed: false
        }
    }
}

extension HostConnection {
    package static var loginsReady: (@MainActor (HostConnection) -> Void)?
}
