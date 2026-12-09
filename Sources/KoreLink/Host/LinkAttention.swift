import Foundation

import KoreUI
import LinkProtocol
import src

/// What in Kore needs the user, for a companion's alerts: each chat's waiting cards, and its turn
/// ends. Turn ends are kept from the moment the link opens, so a client that reconnects hears
/// what finished while it was away; cards are read again from the chats themselves.
@MainActor
final class LinkAttention {
    private(set) var ledger = AttentionLedger()
    /// Chats whose cards may have changed since the last look.
    private var dirty = Set<String>()
    /// Chats with an item open: their cards are observed (`LinkFeed`), since a card answered in
    /// Kore leaves without an event.
    private(set) var withItems = Set<String>()

    /// A chat's cards may have changed (Observation saw them change).
    func mark(_ chatId: String) { dirty.insert(chatId) }

    /// A chat event (O(1): which event it is, never its payload). Returns a turn end to send.
    func noted(_ chat: Chat, _ event: ChatEvent) -> LinkMessage? {
        switch event {
        case .approvalRequested, .approvalWithdrawn, .planReady:
            dirty.insert(chat.id.uuidString)
            return nil
        case .turnFinished(let turn, let outcome, _):
            dirty.insert(chat.id.uuidString)
            let ended: AttnTurn.Outcome
            switch outcome {
            case .completed: ended = .finished
            case .interrupted: return nil
            default: ended = .failed
            }
            return ledger.turnEnded(
                AttnTurn(
                    chatId: chat.id.uuidString, provider: chat.provider.id, window: chat.folder.lastPathComponent, chatTitle: chat.title,
                    turnId: turn ?? UUID().uuidString, outcome: ended, at: (Date().timeIntervalSince1970 * 1000).rounded(),
                    via: chat.boxVia))
        default:
            return nil
        }
    }

    /// F30: a box chat's turn end the box told, as this Mac's chat's.
    func relayed(_ chat: Chat, _ turn: AttnTurn) -> LinkMessage? {
        let outcome: AttnTurn.Outcome = turn.outcome == .finished ? .finished : .failed
        return ledger.turnEnded(
            AttnTurn(
                chatId: chat.id.uuidString, provider: chat.provider.id, window: chat.folder.lastPathComponent, chatTitle: chat.title,
                turnId: turn.turnId, outcome: outcome, at: (Date().timeIntervalSince1970 * 1000).rounded(),
                via: chat.boxVia))
    }

    /// Opens and clears since the last look, for the chats that changed (all with `everything`).
    func look(_ chats: [String: Chat], everything: Bool) -> [LinkMessage] {
        let ids = everything ? Set(chats.keys).union(withItems) : dirty
        dirty = []
        var out: [LinkMessage] = []
        for id in ids.sorted() {
            guard let chat = chats[id] else {
                out += ledger.remove(chat: id)
                withItems.remove(id)
                continue
            }
            let items = Self.items(chat)
            out += ledger.update(chat: id, items: items)
            if items.isEmpty { withItems.remove(id) } else { withItems.insert(id) }
        }
        return out
    }

    /// A chat's cards; a box chat this Mac doesn't follow, the box's (F30). A box chat's carry
    /// `via`, the box and its chat there.
    static func items(_ chat: Chat) -> [AttnItem] {
        let via = chat.boxVia
        return LinkSnapshot.cards(chat).map { card in
            AttnItem(
                chatId: chat.id.uuidString, provider: chat.provider.id, window: chat.folder.lastPathComponent, chatTitle: chat.title,
                kind: AttnItem.kind(card.kind), cardId: card.id, via: via)
        } + chat.boxCards
    }
}
