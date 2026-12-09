import Foundation
import LinkProtocol

/// A box chat's ask of another box chat (0.3.14 S4c; F16, F35), as the box keeps it from the
/// switch on (S6): kept in `asks.json` before it goes anywhere, so a restart loses none; delivered
/// only after the asker's reach to its target is checked again then (a tier lowered since
/// withdraws it); anything in flight when the box stopped is marked interrupted at the next start.
/// Until the switch box chats' asks go to the Mac as before, and nothing writes this file.
package struct ChatAsk: Codable, Equatable, Sendable {
    package enum End: String, Codable, Sendable { case answered, expired, gone, withdrawn, interrupted }

    package var id: String
    package var asker: String
    package var target: String
    package var question: String
    /// ms since 1970.
    package var created: Int64
    package var delivered = false
    package var answer: String?
    package var ended: End?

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

    /// A new ask, kept before it goes.
    func open(asker: String, target: String, question: String) -> ChatAsk {
        let ask = ChatAsk(id: "ask-" + String(UUID().uuidString.lowercased().prefix(8)), asker: asker, target: target, question: question, created: now())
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

    /// `chat`'s answer to ask `id`; nil when taken, else why not.
    func answer(_ id: String, from chat: String, _ text: String) -> String? {
        guard let i = asks.firstIndex(where: { $0.id == id }) else { return "no ask has that id" }
        guard asks[i].target == chat else { return "that ask is to another chat" }
        if asks[i].open, now() - asks[i].created >= Self.lifetime { end(i, .expired) }
        switch asks[i].ended {
        case .answered: return "that ask was answered already"
        case .expired: return "that ask expired (\(Self.lifetime / 60_000) min)"
        case .gone: return "its asker is closed"
        case .withdrawn: return "its asker no longer reaches this chat"
        case .interrupted: return "the box restarted while that ask was open: it was interrupted"
        case nil: break
        }
        asks[i].answer = text
        end(i, .answered)
        return nil
    }

    /// A chat closed: the asks it made or was asked end.
    func gone(_ chat: String) {
        for i in asks.indices where asks[i].open && (asks[i].asker == chat || asks[i].target == chat) { end(i, .gone) }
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
