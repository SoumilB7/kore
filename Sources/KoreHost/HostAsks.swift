import Foundation
import LinkProtocol

/// A box chat's ask of another box chat (0.3.14 S4c, S6c; F16, F35), as the box keeps it from the
/// switch on (`HostAsksLive`): kept in `asks.json` before it goes anywhere, so a restart loses
/// none; delivered only after the asker's reach to its target is checked again then (a tier
/// lowered since withdraws it); anything in flight when the box stopped is marked interrupted at
/// the next start. Until the switch box chats' asks go to the Mac as before, and nothing writes
/// this file.
package struct ChatAsk: Codable, Equatable, Sendable {
    package enum End: String, Codable, Sendable { case answered, expired, gone, withdrawn, interrupted, cancelled }

    package var id: String
    package var asker: String
    package var target: String
    package var question: String
    /// ms since 1970.
    package var created: Int64
    package var delivered = false
    package var answer: String?
    package var ended: End?
    /// Sent at once, into a running turn (`when: now`); else once the target's work has ended.
    package var now: Bool?
    /// The asker's turn it was asked in: a rollback past it cancels it.
    package var turn: String?
    /// Where the answer's file landed.
    package var file: String?

    package var open: Bool { ended == nil }
}

/// The ledger's file: versioned, fields a newer kore-host wrote kept (INV-14).
package struct ChatAskFile: Codable, Equatable, Sendable {
    package static let current = 1
    package var version = Self.current
    package var asks: [ChatAsk]
}

@MainActor
package final class HostAskLedger {
    /// An ask ends unanswered after this long (as the Mac's, `ArsenalAsks.lifetime`).
    static let lifetime: Int64 = 30 * 60 * 1000
    /// Ended asks kept to say why a late answer can't go, oldest dropped first.
    static let keptEnded = 200

    let url: URL
    let now: () -> Int64
    package private(set) var asks: [ChatAsk] = []
    private var extra: [String: Any] = [:]
    private var newer = false

    init(state: URL, now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        url = state.appendingPathComponent("asks.json")
        self.now = now
    }

    /// At start: every ask still open was on its way or awaiting its answer when the box stopped,
    /// and is marked interrupted (one journal line each); an unreadable file is kept aside.
    func load() {
        switch HostLayoutStore.read(url, as: ChatAskFile.self) {
        case .missing:
            return
        case .bad:
            HostJournal.note("state rebuilt", ["files": HostLayoutStore.setAside(url, at: now())])
            return
        case .read(let file, let kept):
            asks = file.asks
            extra = kept
            newer = file.version > ChatAskFile.current
        }
        var changed = false
        for i in asks.indices where asks[i].open {
            asks[i].ended = .interrupted
            changed = true
            HostJournal.note("ask interrupted", ["ask": asks[i].id, "asker": asks[i].asker, "target": asks[i].target, "delivered": asks[i].delivered ? "yes" : "no"])
        }
        if changed { save() }
    }

    package func ask(_ id: String) -> ChatAsk? { asks.first { $0.id == id } }

    /// The ask `chat` is answering: on its way to it or delivered, not ended yet (one hop).
    func answering(_ chat: String) -> ChatAsk? {
        asks.filter { $0.target == chat && $0.open && now() - $0.created < Self.lifetime }.min { $0.created < $1.created }
    }

    /// A new ask, kept before it goes.
    func open(asker: String, target: String, question: String, now sendNow: Bool = false, turn: String? = nil) -> ChatAsk {
        var ask = ChatAsk(id: "ask-" + String(UUID().uuidString.lowercased().prefix(8)), asker: asker, target: target, question: question, created: now())
        ask.now = sendNow ? true : nil
        ask.turn = turn
        asks.append(ask)
        save()
        HostJournal.note("ask opened", ["ask": ask.id, "asker": asker, "target": target])
        return ask
    }

    /// The ask to send now, marked delivered and kept first; nil when it ended instead: past its
    /// life (expired), or its asker no longer reaches the target (`allowed` false: withdrawn).
    func deliver(_ id: String, allowed: Bool) -> ChatAsk? {
        guard let i = asks.firstIndex(where: { $0.id == id }), asks[i].open, !asks[i].delivered else { return nil }
        if now() - asks[i].created >= Self.lifetime {
            end(i, .expired)
            return nil
        }
        guard allowed else {
            end(i, .withdrawn)
            return nil
        }
        asks[i].delivered = true
        save()
        HostJournal.note("ask delivered", ["ask": id, "target": asks[i].target])
        return asks[i]
    }

    /// It didn't go after all (its chat couldn't take it): held again.
    func undeliver(_ id: String) {
        guard let i = asks.firstIndex(where: { $0.id == id }), asks[i].open, asks[i].delivered else { return }
        asks[i].delivered = false
        save()
    }

    /// Why `chat` can't answer ask `id` now (`name`: a chat's name by its id); nil when it can.
    func answerRefusal(_ id: String, from chat: String, name: (String) -> String = { _ in "its asker" }) -> String? {
        guard let i = asks.firstIndex(where: { $0.id == id }) else { return "no ask has the id \u{201C}\(id.prefix(40))\u{201D}" }
        guard asks[i].target == chat else { return "that ask is to another chat" }
        if asks[i].open, now() - asks[i].created >= Self.lifetime { end(i, .expired) }
        let asker = name(asks[i].asker)
        switch asks[i].ended {
        case .answered: return "that ask was answered already"
        case .expired: return "that ask expired (\(Self.lifetime / 60_000) min)"
        case .gone: return "\(asker) is closed"
        case .withdrawn: return "\(asker)'s Arsenal tier was lowered before that ask reached this chat"
        case .interrupted: return "the box restarted while that ask was open: it was interrupted"
        case .cancelled: return "\(asker) rolled back past that ask: it was cancelled"
        case nil: return nil
        }
    }

    /// `chat`'s answer to ask `id`; nil when taken, else why not.
    func answer(_ id: String, from chat: String, _ text: String, file: String? = nil, name: (String) -> String = { _ in "its asker" }) -> String? {
        if let why = answerRefusal(id, from: chat, name: name) { return why }
        guard let i = asks.firstIndex(where: { $0.id == id }) else { return nil }
        asks[i].answer = text
        asks[i].file = file
        end(i, .answered)
        return nil
    }

    /// Ends an open ask; the ask as it ended, nil when it wasn't open.
    @discardableResult
    func end(_ id: String, _ how: ChatAsk.End) -> ChatAsk? {
        guard let i = asks.firstIndex(where: { $0.id == id }), asks[i].open else { return nil }
        let ask = asks[i]
        end(i, how)
        return ask
    }

    /// Asks past their life end now: those.
    func expireDue() -> [ChatAsk] {
        let due = asks.filter { $0.open && now() - $0.created >= Self.lifetime }
        for ask in due { end(ask.id, .expired) }
        return due
    }

    /// A chat closed: the asks it made or was asked end; those.
    @discardableResult
    func gone(_ chat: String) -> [ChatAsk] {
        let ending = asks.filter { $0.open && ($0.asker == chat || $0.target == chat) }
        for ask in ending { end(ask.id, .gone) }
        return ending
    }

    /// The asker rolled back past the turns `turns`: its open asks from them end; those.
    func cancel(asker: String, turns: Set<String>) -> [ChatAsk] {
        let ending = asks.filter { $0.open && $0.asker == asker && $0.turn.map(turns.contains) == true }
        for ask in ending { end(ask.id, .cancelled) }
        return ending
    }

    private func end(_ i: Int, _ how: ChatAsk.End) {
        let id = asks[i].id
        asks[i].ended = how
        let ended = asks.filter { !$0.open }.map(\.id)
        if ended.count > Self.keptEnded {
            let dropped = Set(ended.prefix(ended.count - Self.keptEnded))
            asks.removeAll { dropped.contains($0.id) }
        }
        save()
        HostJournal.note("ask ended", ["ask": id, "how": how.rawValue])
    }

    private func save() {
        guard !newer else { return }
        HostLayoutStore.save(ChatAskFile(asks: asks), extra: extra, to: url)
    }
}
