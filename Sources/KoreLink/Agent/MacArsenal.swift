import AgentTools
import Foundation
import KoreModel
import KoreUI
import LinkProtocol
import src

@MainActor
final class MacArsenal: ArsenalHost {
    typealias Call = AgentChannel.Client
    typealias Target = Chat
    typealias Scope = Workspace

    unowned let channel: AgentChannel

    init(_ channel: AgentChannel) { self.channel = channel }

    func tier(_ client: Call) -> AgentTier { channel.tier(client) }
    func callerInfo(_ client: Call) -> AgentCallerInfo { channel.callerInfo(client) }
    func callerChat(_ client: Call) -> Chat? { channel.callerChat(client) }
    func callerID(_ client: Call) -> String? { channel.callerChat(client)?.id.uuidString }

    func id(_ chat: Chat) -> String { chat.id.uuidString }
    func chat(_ chat: Chat) -> Chat? { chat }
    func title(_ chat: Chat) -> String { chat.title }
    func readable(_ client: Call) -> [Chat] { AgentReads.readable(own: client.chat) }
    func lookup(_ ref: String, _ client: Call, in scope: Workspace?) -> (found: AgentRefs.Found, chats: [String: Chat]) { channel.lookup(ref, client, in: scope) }

    func inReach(_ chat: Chat, _ client: Call) -> Bool { callerChat(client).map { channel.inReach(chat, of: $0, client) } ?? false }
    func sameDevice(_ chat: Chat, _ client: Call) -> Bool { callerChat(client).map { AgentChannel.sameDevice(chat.device, $0.device) } ?? false }
    func noFreer(_ chat: Chat, _ client: Call) -> Bool { callerChat(client).map { chat.noFreer(than: $0) } ?? false }
    func freerLine(_ chat: Chat, _ client: Call) -> String { callerChat(client).map { chat.freerLine(than: $0) } ?? Chat.freerLine(always: false) }
    func held(_ chat: Chat) -> String? { nil }
    func opened(_ chat: Chat, _ client: Call) -> Bool { callerChat(client).map { chat.isHelper(of: Workspace.openerKey($0)) } ?? false }

    func listed(_ client: Call, window scope: String?) -> Result<AgentChats, ArsenalFailure> {
        let windows = AgentReads.windows(own: client.chat, scope: scope)
        if let scope, windows.isEmpty { return .failure(.init(.noWindow, "No Kore window is called \(scope.prefix(64)).")) }
        return .success(AgentChats(chats: AgentReads.chats(own: client.chat, scope: scope), windows: windows))
    }

    func cards(_ chat: Chat) -> [AgentCard] { AgentReads.cards(chat) }
    func detail(_ chat: Chat, _ client: Call) -> AgentChatDetail { AgentReads.detail(chat, own: client.chat) }
    func rows(_ chat: Chat, last: Int?, before: String?) -> AgentRows { AgentReads.rows(chat, last: last, before: before) }
    func didRead(_ chat: Chat, _ client: Call) { channel.readFromAfar(chat, client) }

    func woken(_ chat: Chat) -> Result<Chat, ArsenalFailure> { .success(chat) }
    func rename(_ chat: Chat, to value: String) -> Result<String, ArsenalRefusal> {
        chat.arsenalRename(value, taken: AgentReads.chatsByID().values.filter { $0 !== chat }.map(\.title))
    }
    func changed(_ chat: Chat, _ live: Chat, _ command: AgentCommand) {}
    func stop(_ chat: Chat) -> (running: Bool, kept: Bool) {
        (chat.stop(peer: true), chat.hasWork || chat.heldCount > 0 || chat.queuedCount > 0 || chat.transcriptView.pendingSendSince != nil)
    }
    func answered(_ chat: Chat) {}
}
