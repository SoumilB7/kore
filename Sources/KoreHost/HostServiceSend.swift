import AgentTools
import Foundation
import KoreCore
import LinkProtocol
import src

/// A service's message into a chat (`BoxServiceSend`, `ServiceGrant`): answered by the box itself,
/// Mac or no Mac. The grant's file decides on every send (a revoke takes effect at the next one);
/// a process under a chat's CLI never sends as a service; the chat is named by its id, opened when
/// it's closed, and the message carries the service's tag (`MessageSender.service`). Each send,
/// sent or refused, is one journal line.
extension HostDaemon {
    /// A service's messages a minute, as a chat's (`ArsenalRules.sendsPerMinute`).
    nonisolated static let serviceSendsPerMinute = ArsenalRules.sendsPerMinute

    /// The refusal for a name with no grant here, a wrong secret or a revoked grant: one line for
    /// all three, so a guess learns nothing.
    nonisolated static let serviceDeniedLine = "This service has no grant here: kore-host allow <name> --service, then send with --as <name>."
    nonisolated static let serviceChatLine = "A chat sends with its own kore tools, never as a service."

    var serviceGrants: ServiceGrantStore { ServiceGrantStore(grants: paths.grants) }

    /// One service send, from the process `peer`.
    func serviceSent(_ ask: BoxServiceSend, peer: Int32) -> BoxToolResult {
        let name = String(ask.service.prefix(64))
        func said(_ line: Data, chat: String? = nil, bytes: Int? = nil) -> BoxToolResult {
            // A refusal in its own words: the chats' answer would read "denied" as Arsenal off.
            let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
            let result = object["ok"] as? Bool == true
                ? ArsenalRules.result(line, id: "")
                : BoxToolResult(id: "", ok: false, code: object["code"] as? String, text: object["message"] as? String ?? "Not sent.")
            HostJournal.note(
                "service send", ["service": name, "chat": chat, "bytes": bytes.map { "\($0)" }, "result": result.ok ? "ok" : result.code ?? "refused"])
            return result
        }
        guard ServiceGrant.validName(name), let grant = serviceGrants.current(name, secret: ask.pass) else {
            return said(Self.failed(.denied, Self.serviceDeniedLine))
        }
        guard Self.chatByAncestry(peer) == nil else { return said(Self.failed(.denied, Self.serviceChatLine)) }
        let text = ask.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= ArsenalRules.textMax else {
            return said(Self.failed(.invalid, "Say the message, \(ArsenalRules.textMax / 1024) KiB at most."))
        }
        let at = now()
        if let free = boxArsenal.services[name, default: RateLimiter(limit: Self.serviceSendsPerMinute, per: 60)].nextFree(at: at) {
            return said(Self.failed(.limit, "\(Self.serviceSendsPerMinute) messages a minute at most: " + ArsenalRules.freesUp(free, now: at)))
        }
        let target: HostChat
        switch serviceTarget(ask.chat) {
        case .failure(let refused): return said(refused.line)
        case .success(let found): target = found
        }
        guard grant.reaches([target.id, target.record.session]) else {
            return said(Self.failed(.denied, "This service sends only to \(grant.to ?? "")."), chat: target.id)
        }
        if target.record.closed == true, reopen(target.id) == nil {
            return said(Self.failed(.noChat, "That chat can't be opened now."), chat: target.id)
        }
        guard let chat = live(target) else { return said(Self.failed(.refused, "That chat can't take a message here now."), chat: target.id) }
        let outcome = chat.arsenalSend(
            MessageSender.serviceText(name, text), from: "service \(name)", sender: MessageSender.service(name, at: at),
            when: SendWhen.of(ask.when, else: .queue))
        if case .success = outcome { _ = boxArsenal.services[name, default: RateLimiter(limit: Self.serviceSendsPerMinute, per: 60)].take(at: at) }
        armIdle(target)
        broadcast(chats: [target])
        return said(Self.done(outcome, target), chat: target.id, bytes: text.utf8.count)
    }

    /// The chat a service names: by its id or its CLI session's (full or short), never a title; open
    /// or closed, never archived.
    private func serviceTarget(_ ref: String) -> Result<HostChat, Refused> {
        let ref = ref.trimmingCharacters(in: .whitespaces)
        guard !ref.isEmpty, ref.utf8.count <= 128 else { return .failure(Refused(Self.failed(.noChat, "Name the chat by its id."))) }
        let all = chats + closedChats.filter { $0.record.archived != true }
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Its CLI session's id, as the Mac and `kore history` give it.
        let wanted = ref.lowercased()
        let bySession = wanted.count >= 8 ? all.filter { $0.record.session?.lowercased().hasPrefix(wanted) == true } : []
        if bySession.count == 1, let found = bySession.first { return .success(found) }
        switch AgentRefs.resolveID(ref, chats: all.map { (id: $0.id, title: $0.title) }) {
        case .chat(let id):
            guard let found = byID[id] else { break }
            return .success(found)
        case .byTitle:
            return .failure(Refused(Self.failed(.noChat, "A service names a chat by its id, never a title.")))
        case .ambiguous:
            return .failure(Refused(Self.failed(.ambiguous, "Several chats have that short id: give the full one.")))
        case .itself, .none:
            break
        }
        return .failure(Refused(Self.failed(.noChat, "No chat on this box has the id \u{201C}\(ref.prefix(40))\u{201D}.")))
    }
}
