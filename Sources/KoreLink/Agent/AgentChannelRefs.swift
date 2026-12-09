import AgentTools
import AppKit
import Darwin
import Foundation
import HostClient
import KoreCore
import KoreUI
import KoreModel
import LinkProtocol
import src
import Tailnet

extension AgentChannel {
    func callerChat(_ client: Client) -> Chat? { client.chat.flatMap { AgentReads.chatsByID()[$0] } }

    static let textMax = ArsenalRules.textMax

    func changeable(_ args: AgentArgs, _ client: Client, _ id: String, takesAway: Bool = false) -> Chat? {
        answered(ArsenalCommands.changeable(arsenal, args.chat, client, takesAway: takesAway), client, id)
    }

    func other(_ args: AgentArgs, _ client: Client, _ id: String, in scope: Workspace? = nil, takesAway: Bool = false) -> Chat? {
        answered(ArsenalCommands.other(arsenal, args.chat, client, in: scope, takesAway: takesAway), client, id)
    }

    func otherThan(_ client: Client, _ chat: Chat, _ id: String, takesAway: Bool = false) -> Chat? {
        answered(ArsenalCommands.otherThan(arsenal, chat, client, takesAway: takesAway), client, id)
    }

    func drivable(_ chat: Chat, _ client: Client, _ id: String, takesAway: Bool = false) -> Chat? {
        answered(ArsenalCommands.drivable(arsenal, chat, client, takesAway: takesAway), client, id)
    }

    func answered<T>(_ result: Result<T, ArsenalFailure>, _ client: Client, _ id: String) -> T? {
        switch result {
        case .success(let found): return found
        case .failure(let failure):
            fail(client, id, failure.code, failure.message)
            return nil
        }
    }

    func onDevice(_ chat: Chat, of own: Chat, _ client: Client, _ id: String) -> Bool {
        guard tier(client) >= .device || Self.sameDevice(chat.device, own.device) else {
            fail(client, id, .tier, AgentTools.otherDeviceLine(has: tier(client).rawValue))
            return false
        }
        return true
    }

    func onDevice(_ window: Workspace, from home: Workspace, _ client: Client, _ id: String) -> Bool {
        guard tier(client) >= .device || Self.sameDevice(window.device, home.device) else {
            fail(client, id, .tier, AgentTools.otherDeviceLine(has: tier(client).rawValue))
            return false
        }
        return true
    }

    static func sameDevice(_ a: HostConnection?, _ b: HostConnection?) -> Bool { a === b }

    func inReach(_ chat: Chat, of own: Chat, _ client: Client) -> Bool {
        tier(client) >= .drive || AgentReads.workspace(of: chat) === AgentReads.workspace(of: own)
    }

    func remindable(_ args: AgentArgs, _ client: Client, _ id: String) -> Chat? {
        answered(ArsenalCommands.remindable(arsenal, args.chat, client), client, id)
    }

    func reportTo(_ args: AgentArgs, _ client: Client) -> UUID? {
        args.report == false ? nil : callerChat(client)?.id
    }

    func callerName(_ client: Client) -> String {
        if let service = client.service { return "service \(service)" }
        guard let chat = client.chat, let own = AgentReads.chatsByID()[chat] else { return "an agent" }
        let title = AgentReads.title(own.title).filter { !"“”\"\n\r".contains($0) }.prefix(60)
        return "“\(title)” · \(AgentReads.short(chat))"
    }

    func callerSender(_ client: Client) -> MessageSender? {
        if let service = client.service { return .service(service) }
        guard let chat = client.chat, let own = AgentReads.chatsByID()[chat] else { return nil }
        var sender = own.asSender
        sender.name = Chat.senderName(AgentReads.title(own.title))
        return sender
    }

    func done(_ outcome: Result<String, ArsenalRefusal>, _ chat: Chat, _ client: Client, _ id: String) {
        switch outcome {
        case .success(let message):
            send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chat.id.uuidString, message: message)))
        case .failure(let refusal):
            fail(client, id, .refused, refusal.message)
        }
    }

    func fail(_ client: Client, _ id: String, _ code: AgentCode, _ message: String) {
        lastResult = code.rawValue
        send(client, AgentResult<AgentEmpty>(id: id, ok: false, code: code, message: message))
    }

    static let offLine = AgentTools.offLine()

    static func message(_ code: AgentCode) -> String { ArsenalRules.message(code) }

    func resolve(_ ref: String?, _ client: Client, _ id: String, in scope: Workspace? = nil) -> Chat? {
        answered(ArsenalCommands.resolve(arsenal, ref, client, in: scope), client, id)
    }

    func lookup(_ ref: String, _ client: Client, in scope: Workspace?) -> (found: AgentRefs.Found, chats: [String: Chat]) {
        let readable = AgentReads.readable(own: client.chat).filter { chat in scope.map { AgentReads.workspace(of: chat) === $0 } ?? true }
        let chats = Dictionary(readable.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let titled = chats.values.map { (id: $0.id.uuidString, title: $0.title) }
        return (AgentRefs.resolve(ref, chats: titled, own: client.chat), chats)
    }

    func window(_ args: AgentArgs, _ client: Client, _ id: String) -> Workspace? {
        guard let own = client.chat.flatMap({ AgentReads.chatsByID()[$0] }), let workspace = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "Past chats can be read only from a chat in Kore, for its own folder.")
            return nil
        }
        guard let folder = args.folder else { return workspace }
        let named = Self.windows(named: folder, from: workspace)
        if named.contains(where: { $0 === workspace }) { return workspace }
        guard tier(client) >= .drive else {
            fail(client, id, .noWindow, "Past chats can be read only for this chat's own folder: other folders need Workspace.")
            return nil
        }
        guard let other = named.first else {
            fail(client, id, .noWindow, "No Kore window has that folder open.")
            return nil
        }
        return other
    }

    static func windows(named folder: String, from home: Workspace) -> [Workspace] {
        let open = AgentReads.workspaces()
        let listed = open.filter { ($0.boxFolder ?? LinkSnapshot.homeRelative($0.folder.path)) == folder }
        guard case .success(let place) = ArsenalFetch.place(folder, base: home.arsenalPlace, names: Workspace.arsenalBoxNames()) else { return listed }
        return open.filter { $0.arsenalIsFolder(place) } + listed
    }
}
