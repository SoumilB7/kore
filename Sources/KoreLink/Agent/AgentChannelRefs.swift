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

/// The chats a command names, as each caller may reach them, and its answer: what every
/// family's commands share.
extension AgentChannel {
    /// The caller's own chat, when it's one of Kore's.
    func callerChat(_ client: Client) -> Chat? { client.chat.flatMap { AgentReads.chatsByID()[$0] } }

    /// The longest message a caller may send.
    static let textMax = ArsenalRules.textMax

    /// The chat a change names (`.` when none is named): the caller's own, or one it drives
    /// (`ArsenalCommands.changeable`).
    func changeable(_ args: AgentArgs, _ client: Client, _ id: String, takesAway: Bool = false) -> Chat? {
        answered(ArsenalCommands.changeable(arsenal, args.chat, client, takesAway: takesAway), client, id)
    }

    /// A chat other than the caller's own, that it may drive (`ArsenalCommands.other`).
    func other(_ args: AgentArgs, _ client: Client, _ id: String, in scope: Workspace? = nil, takesAway: Bool = false) -> Chat? {
        answered(ArsenalCommands.other(arsenal, args.chat, client, in: scope, takesAway: takesAway), client, id)
    }

    /// `chat` when it isn't the caller's own and the caller drives it (`ArsenalCommands.otherThan`).
    func otherThan(_ client: Client, _ chat: Chat, _ id: String, takesAway: Bool = false) -> Chat? {
        answered(ArsenalCommands.otherThan(arsenal, chat, client, takesAway: takesAway), client, id)
    }

    /// Whether the caller drives `chat` (`ArsenalCommands.drivable`): its window, its device and its mode.
    func drivable(_ chat: Chat, _ client: Client, _ id: String, takesAway: Bool = false) -> Chat? {
        answered(ArsenalCommands.drivable(arsenal, chat, client, takesAway: takesAway), client, id)
    }

    /// A lookup's or a check's result: the chat, or its refusal sent.
    func answered<T>(_ result: Result<T, ArsenalFailure>, _ client: Client, _ id: String) -> T? {
        switch result {
        case .success(let found): return found
        case .failure(let failure):
            fail(client, id, failure.code, failure.message)
            return nil
        }
    }

    /// A chat on another device than the caller's (a box's for a Mac's, the Mac's or another
    /// box's for a box's) is Device's, whatever else reaches it, and whether or not the caller
    /// opened it (the owner, 2026-12-06: a box chat at Workspace opened, set the mode of, sent to
    /// and stopped chats on the Mac). Every command that acts on another chat, makes one or opens
    /// one goes through this; false: refused with why.
    func onDevice(_ chat: Chat, of own: Chat, _ client: Client, _ id: String) -> Bool {
        guard tier(client) >= .device || Self.sameDevice(chat.device, own.device) else {
            fail(client, id, .tier, AgentTools.otherDeviceLine(has: tier(client).rawValue))
            return false
        }
        return true
    }

    /// The same, for a window a command makes or opens a chat in.
    func onDevice(_ window: Workspace, from home: Workspace, _ client: Client, _ id: String) -> Bool {
        guard tier(client) >= .device || Self.sameDevice(window.device, home.device) else {
            fail(client, id, .tier, AgentTools.otherDeviceLine(has: tier(client).rawValue))
            return false
        }
        return true
    }

    /// Two places on one device: both on the Mac (no box), or on the same box, by its one link
    /// (`HostConnection.named` keeps one per box, across a rekey), never by an alias's spelling.
    static func sameDevice(_ a: HostConnection?, _ b: HostConnection?) -> Bool { a === b }

    /// Window reaches `chat`: in the caller's own window; Workspace and up, any window.
    func inReach(_ chat: Chat, of own: Chat, _ client: Client) -> Bool {
        tier(client) >= .drive || AgentReads.workspace(of: chat) === AgentReads.workspace(of: own)
    }

    /// The chat a reminder is for (`ArsenalCommands.remindable`).
    func remindable(_ args: AgentArgs, _ client: Client, _ id: String) -> Chat? {
        answered(ArsenalCommands.remindable(arsenal, args.chat, client), client, id)
    }

    /// The chat a message's sender is, to be told once the work it sent ends; none with `report: false`.
    func reportTo(_ args: AgentArgs, _ client: Client) -> UUID? {
        args.report == false ? nil : callerChat(client)?.id
    }

    /// The caller as the receiving chat names it: its title in quotes, and its short id, which
    /// no title can be or fake ("sent by you" can't be made).
    func callerName(_ client: Client) -> String {
        if let service = client.service { return "service \(service)" }
        guard let chat = client.chat, let own = AgentReads.chatsByID()[chat] else { return "an agent" }
        let title = AgentReads.title(own.title).filter { !"“”\"\n\r".contains($0) }.prefix(60)
        return "“\(title)” · \(AgentReads.short(chat))"
    }

    /// The caller as a message's sender (its tag in the receiving chat); nil outside Kore.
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

    /// A chat's caller refused for having no grant: what the agent tells the user.
    static let offLine = AgentTools.offLine()

    static func message(_ code: AgentCode) -> String { ArsenalRules.message(code) }

    func resolve(_ ref: String?, _ client: Client, _ id: String, in scope: Workspace? = nil) -> Chat? {
        answered(ArsenalCommands.resolve(arsenal, ref, client, in: scope), client, id)
    }

    /// The open chats `ref` names for this caller, and those it looked among: only what it may read
    /// (the rest isn't there to it, not even by its id), and with `scope` only that window's.
    func lookup(_ ref: String, _ client: Client, in scope: Workspace?) -> (found: AgentRefs.Found, chats: [String: Chat]) {
        let readable = AgentReads.readable(own: client.chat).filter { chat in scope.map { AgentReads.workspace(of: chat) === $0 } ?? true }
        let chats = Dictionary(readable.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let titled = chats.values.map { (id: $0.id.uuidString, title: $0.title) }
        return (AgentRefs.resolve(ref, chats: titled, own: client.chat), chats)
    }

    /// The window a history read or an open is for: the caller's own chat's, or with Workspace
    /// that of any folder a Kore window has open (the owner, 2026-11-15). A caller outside Kore's
    /// chats has no folder of its own.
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

    /// The open windows `folder` names, as a chat in `home` names one, the same on the Mac and on a
    /// box: a path on the chat's own device (under its folder when relative), `device:path`, or the
    /// folder as `kore_list_chats` shows it.
    static func windows(named folder: String, from home: Workspace) -> [Workspace] {
        let open = AgentReads.workspaces()
        let listed = open.filter { ($0.boxFolder ?? LinkSnapshot.homeRelative($0.folder.path)) == folder }
        guard case .success(let place) = ArsenalFetch.place(folder, base: home.arsenalPlace, names: Workspace.arsenalBoxNames()) else { return listed }
        return open.filter { $0.arsenalIsFolder(place) } + listed
    }
}
