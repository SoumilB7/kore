import Foundation
import LinkProtocol

package struct ChatAsk: Codable, Equatable, Sendable {
    package enum End: String, Codable, Sendable { case answered, expired, gone, withdrawn, interrupted, cancelled }

    package var id: String
    package var asker: String
    package var target: String
    package var question: String
    package var created: Int64
    package var delivered = false
    package var answer: String?
    package var ended: End?
    package var now: Bool?
    package var turn: String?
    package var file: String?

    package var open: Bool { ended == nil }
}

package struct ChatAskFile: Codable, Equatable, Sendable {
    package static let current = 1
    package var version = Self.current
    package var asks: [ChatAsk]
}

@MainActor
package final class HostAskLedger {
    static let lifetime: Int64 = 30 * 60 * 1000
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

    func answering(_ chat: String) -> ChatAsk? {
        asks.filter { $0.target == chat && $0.open && now() - $0.created < Self.lifetime }.min { $0.created < $1.created }
    }

    func open(asker: String, target: String, question: String, now sendNow: Bool = false, turn: String? = nil) -> ChatAsk {
        var ask = ChatAsk(id: "ask-" + String(UUID().uuidString.lowercased().prefix(8)), asker: asker, target: target, question: question, created: now())
        ask.now = sendNow ? true : nil
        ask.turn = turn
        asks.append(ask)
        save()
        HostJournal.note("ask opened", ["ask": ask.id, "asker": asker, "target": target])
        return ask
    }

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

    func undeliver(_ id: String) {
        guard let i = asks.firstIndex(where: { $0.id == id }), asks[i].open, asks[i].delivered else { return }
        asks[i].delivered = false
        save()
    }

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

    func answer(_ id: String, from chat: String, _ text: String, file: String? = nil, name: (String) -> String = { _ in "its asker" }) -> String? {
        if let why = answerRefusal(id, from: chat, name: name) { return why }
        guard let i = asks.firstIndex(where: { $0.id == id }) else { return nil }
        asks[i].answer = text
        asks[i].file = file
        end(i, .answered)
        return nil
    }

    @discardableResult
    func end(_ id: String, _ how: ChatAsk.End) -> ChatAsk? {
        guard let i = asks.firstIndex(where: { $0.id == id }), asks[i].open else { return nil }
        let ask = asks[i]
        end(i, how)
        return ask
    }

    func expireDue() -> [ChatAsk] {
        let due = asks.filter { $0.open && now() - $0.created >= Self.lifetime }
        for ask in due { end(ask.id, .expired) }
        return due
    }

    @discardableResult
    func gone(_ chat: String) -> [ChatAsk] {
        let ending = asks.filter { $0.open && ($0.asker == chat || $0.target == chat) }
        for ask in ending { end(ask.id, .gone) }
        return ending
    }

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
