import AppKit
import HostClient
import KoreCore
import LinkProtocol
import src
import SwiftUI

@MainActor
package enum BoxAccountStores {
    private static var stores: [String: AccountStore] = [:]

    static func store(_ connection: HostConnection) -> AccountStore {
        if let store = stores[connection.alias] { return store }
        let store = AccountStore(calls: { provider in ops(provider, connection) })
        store.box = logins(connection)
        stores[connection.alias] = store
        return store
    }

    static func logins(_ connection: HostConnection) -> AccountStore.BoxLogins {
        let accounts = connection.accounts
        let alias = connection.alias
        return AccountStore.BoxLogins(
            list: { provider in
                guard provider == "claude", await accounts.listClaude() else { return nil }
                AccountStore.shared.noteBox(alias, cli: provider, signedIn: accounts.claude.filter { $0.signedIn == true }.compactMap(\.email))
                return rows(accounts.claude, active: accounts.viewedLogin)
            },
            switchTo: { _, login in await accounts.switchClaude(to: login ?? LinkAccount.main) },
            usage: { provider, login in try await accounts.usage(provider, login ?? LinkAccount.main) },
            viewedIsMain: { accounts.viewedLogin == LinkAccount.main }, viewed: { accounts.viewedLogin })
    }

    package nonisolated static func rows(_ accounts: [LinkAccount], active: String) -> [AccountStore.Login] {
        accounts.map {
            AccountStore.Login(
                id: $0.id == LinkAccount.main ? nil : $0.id, email: $0.email, active: $0.id == active,
                workspace: $0.signedIn == true ? $0.organization ?? $0.plan ?? "" : nil, signedOut: $0.signedIn == false, from: $0.from)
        }
    }

    static func ops(_ provider: String, _ connection: HostConnection) -> AccountOps? {
        guard let base = Registry.provider(provider)?.account else { return nil }
        let methods = base.methods.filter { LinkPolicy.boxSignIns.contains($0.id) }
        return AccountOps(methods: methods, parse: reading, calls: calls(provider, connection), loginFile: base.loginFile, stamp: nil)
    }

    package nonisolated static func status(_ result: LinkMessage.Result) -> JSONValue {
        var fields: [String: JSONValue] = [:]
        if let signedIn = result.signedIn { fields["signedIn"] = .bool(signedIn) }
        if let account = result.account, let data = try? JSONEncoder().encode(account),
            let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        {
            fields["account"] = value
        } else if result.signedIn == true, let message = result.message, message.hasPrefix("Signed in as ") {
            let email = String(message.dropFirst("Signed in as ".count)).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            fields["account"] = .object(["email": .string(email), "method": .string(""), "changeable": .bool(true)])
        }
        return .object(fields)
    }

    package nonisolated static func reading(_ status: JSONValue) -> AccountReading {
        guard status["signedIn"] == .bool(true) else { return .signedOut }
        guard let account = status["account"], let data = try? JSONEncoder().encode(account),
            let identity = try? JSONDecoder().decode(LinkIdentity.self, from: data)
        else { return .signedIn(AccountIdentity(method: "", changeable: true)) }
        return .signedIn(identity.identity)
    }

    private static func calls(_ provider: String, _ connection: HostConnection) -> AccountCalls {
        let alias = connection.alias
        let status: @MainActor @Sendable () async throws -> JSONValue = {
            let chatId = provider == "claude" ? connection.accounts.viewing.chatId : nil
            let result = await connection.command {
                if let chatId { HostWire.refresh(id: $0, provider: provider, chatId: chatId) } else { HostWire.refresh(id: $0, provider: provider) }
            }
            guard result.ok else { throw HostRefusal(message: result.message ?? "Couldn't read the login on \(NodeNames.name(alias))") }
            return Self.status(result)
        }
        let signIn: @MainActor @Sendable (SignInMethod.Mechanism, SignInContext) async throws -> SignInHandle = { _, context in
            let login = provider == "claude" ? context.login.flatMap { $0 == LinkAccount.main ? nil : $0 } : nil
            let result = await connection.command { HostWire.signIn(id: $0, provider: provider, login: login) }
            guard result.ok else { throw HostRefusal(message: result.message ?? "Couldn't sign in on \(NodeNames.name(alias))") }
            return handle(HostWire.page(result.message), done: result.id + HostWire.doneSuffix, provider: provider, connection)
        }
        let signOut: @MainActor @Sendable () async throws -> Void = {
            throw HostRefusal(message: LinkPolicy.boxSignOutRefused)
        }
        return AccountCalls(
            status: status, signIn: signIn, useKey: { _ in throw HostRefusal(message: "Keys aren't sent to a box") }, signOut: signOut)
    }

    private static func handle(_ page: HostWire.Page, done: String, provider: String, _ connection: HostConnection) -> SignInHandle {
        let alias = connection.alias
        let wait: @MainActor @Sendable () async throws -> JSONValue? = {
            let end = await connection.later(done)
            guard end.ok else { throw HostRefusal(message: end.message ?? "Couldn't sign in on \(NodeNames.name(alias))") }
            return Self.status(end)
        }
        let cancel: @MainActor @Sendable () async -> Void = {
            _ = await connection.command { HostWire.cancelSignIn(id: $0, provider: provider) }
        }
        let submit: @MainActor @Sendable (String) async throws -> Void = { input in
            let result = await connection.command { HostWire.submit(id: $0, provider: provider, input: input) }
            guard result.ok else { throw HostRefusal(message: result.message ?? "\(NodeNames.name(alias)) didn't take that code") }
        }
        var typedBack: (@Sendable (String) async throws -> Void)?
        if page.code == nil { typedBack = submit }
        return SignInHandle(url: page.url, code: page.code, wait: wait, cancel: cancel, submit: typedBack)
    }
}

struct BoxAccountLine: View {
    let title: String
    let key: String
    let accounts: BoxAccounts
    let takesPaste: Bool
    let signIn: () -> Void
    @StateObject private var code = Local("")
    @StateObject private var copied = Local(false)
    @FocusState private var typing: Bool

    var body: some View {
        let line = accounts.line(key)
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.sm) {
                Text(title).font(TextStyle.labelMedium).foregroundStyle(Theme.text).lineLimit(1)
                Text(status(line)).font(TextStyle.caption).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: Space.sm)
                switch line.step {
                case .idle where line.signedIn == true: EmptyView()
                case .idle, .failed: Button("Sign in", action: signIn).smallButton()
                    .storyID(StoryID.Boxes.account(key).part(.signIn))
                case .starting: ProgressView().controlSize(.small)
                case .waiting, .submitting: Button("Cancel") { accounts.cancel(key) }.smallButton()
                    .storyID(StoryID.Boxes.account(key).part(.cancel))
                }
            }
            if let page = page(line.step) {
                HStack(spacing: Space.sm) {
                    if let url = page.url {
                        Button("Open page") { StoryHost.open(url) }.smallButton(prominent: true)
                            .storyID(StoryID.Boxes.account(key).part(.open))
                    }
                    if let device = page.code {
                        Text(device).font(TextStyle.code).foregroundStyle(Theme.text).textSelection(.enabled)
                        Button(copied.value ? "Copied" : "Copy") {
                            StoryHost.pasteboard.clearContents()
                            StoryHost.pasteboard.setString(device, forType: .string)
                            copied.value = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                copied.value = false
                            }
                        }
                        .smallButton()
                        .storyID(StoryID.Boxes.account(key).part(.copy))
                    }
                    if takesPaste {
                        TextField("", text: $code.value, prompt: Text("Code from the page").foregroundStyle(Theme.tertiary))
                            .textFieldStyle(.plain)
                            .storyID(StoryID.Boxes.account(key).part(.field))
                            .focused($typing)
                            .fieldWell(focused: typing)
                            .onSubmit(submit)
                            .onAppear { typing = true }
                        Button("Sign in", action: submit).smallButton(prominent: true).disabled(code.value.isEmpty)
                            .storyID(StoryID.Boxes.account(key).part(.submit))
                    }
                }
            }
        }
    }

    private func submit() {
        accounts.submit(key, code: code.value.trimmingCharacters(in: .whitespacesAndNewlines))
        code.value = ""
    }

    private func page(_ step: BoxAccounts.Step) -> HostWire.Page? {
        switch step {
        case .waiting(let page), .submitting(let page): page
        default: nil
        }
    }

    private func status(_ line: BoxAccounts.Line) -> String {
        if case .failed(let why) = line.step { return why }
        return line.said ?? ""
    }
}

extension StoryID.Boxes {
    package static func account(_ key: String) -> StoryID { StoryID(.titlebar, "boxes.account", key: key) }
}
