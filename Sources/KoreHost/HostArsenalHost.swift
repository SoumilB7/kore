import AgentTools
import Foundation
import KoreModel
import LinkProtocol
import src

/// kore-host as an Arsenal host: the commands are `ArsenalCommands`, the same as the Mac's; the box
/// gives its chats (asleep ones too), its reach (a box window is its folder) and its effects.
extension HostDaemon: ArsenalHost {
    package typealias Call = HostChat
    package typealias Target = HostChat
    package typealias Scope = String

    package func callerChat(_ hc: HostChat) -> Chat? { hc.chat }
    package func callerID(_ hc: HostChat) -> String? { hc.id }
    package func id(_ target: HostChat) -> String { target.id }
    package func chat(_ target: HostChat) -> Chat? { target.chat }
    package func title(_ target: HostChat) -> String { target.title }

    package func lookup(_ ref: String, _ hc: HostChat, in folder: String?) -> (found: AgentRefs.Found, chats: [String: HostChat]) {
        let shown = Dictionary(readable(hc, in: folder).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return (AgentRefs.resolve(ref, chats: shown.values.map { (id: $0.id, title: $0.title) }, own: hc.id), shown)
    }

    package func inReach(_ target: HostChat, _ hc: HostChat) -> Bool { inReach(target, of: hc) }
    /// Every chat here is on the box, as the caller is.
    package func sameDevice(_ target: HostChat, _ hc: HostChat) -> Bool { true }
    package func noFreer(_ target: HostChat, _ hc: HostChat) -> Bool { noFreer(target, than: hc) }
    package func freerLine(_ target: HostChat, _ hc: HostChat) -> String { Chat.freerLine(always: rank(target).always && !rank(hc).always) }
    package func held(_ target: HostChat) -> String? { Self.held(target)?.message }

    /// As the Mac lists its own (F21): who opened each, and the box's windows.
    package func listed(_ hc: HostChat, window: String?) -> Result<AgentChats, ArsenalFailure> {
        .success(AgentChats(chats: readable(hc).map { agentChat($0, own: hc.id) }, windows: agentWindows(hc)))
    }

    package func cards(_ target: HostChat) -> [AgentCard] { agentCards(target) }
    package func detail(_ target: HostChat, _ hc: HostChat) -> AgentChatDetail { detail(target, own: hc.id) }
    package func rows(_ target: HostChat, last: Int?, before: String?) -> AgentRows { Self.rows(target, last: last, before: before) }
    package func didRead(_ target: HostChat, _ hc: HostChat) {}

    package func woken(_ target: HostChat) -> Result<Chat, ArsenalFailure> {
        live(target).map(Result.success) ?? .failure(.init(.refused, "Too many CLIs are running on this box."))
    }

    package func rename(_ target: HostChat, to value: String) -> Result<String, ArsenalRefusal> {
        Chat.arsenalName(value, taken: chats.filter { $0 !== target }.map(\.title)).map { clean in
            target.setTitle(clean)
            target.chat?.rename(clean)
            broadcast(chats: [target])
            return "Renamed."
        }
    }

    /// The box's record keeps what changed, as a client's change does; the chat goes idle again.
    package func changed(_ target: HostChat, _ chat: Chat, _ command: AgentCommand) {
        switch command {
        case .planAllow: target.setPlanAllow(chat.controls.planAllow)
        case .autoCompact: target.setAutoCompact(chat.context.autoCompactAt)
        case .model: if let id = chat.controls.modelId { target.setModel(id) }
        case .effort: if let level = chat.controls.effort { target.setEffort(level) }
        default: break
        }
        target.noted(chat)
        armIdle(target)
        broadcast(chats: [target])
    }

    package func stop(_ target: HostChat) -> Bool {
        let running = target.running
        target.chat?.stop()
        return running
    }

    package func answered(_ target: HostChat) { broadcast(chats: [target]) }
}
