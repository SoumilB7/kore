import Foundation

import KoreUI
import LinkProtocol
import src

@MainActor
final class LinkAttention {
    private(set) var ledger = AttentionLedger()
    private var dirty = Set<String>()
    private(set) var withItems = Set<String>()

    func mark(_ chatId: String) { dirty.insert(chatId) }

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

    func relayed(_ chat: Chat, _ turn: AttnTurn) -> LinkMessage? {
        let outcome: AttnTurn.Outcome = turn.outcome == .finished ? .finished : .failed
        return ledger.turnEnded(
            AttnTurn(
                chatId: chat.id.uuidString, provider: chat.provider.id, window: chat.folder.lastPathComponent, chatTitle: chat.title,
                turnId: turn.turnId, outcome: outcome, at: (Date().timeIntervalSince1970 * 1000).rounded(),
                via: chat.boxVia))
    }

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

    static func items(_ chat: Chat) -> [AttnItem] {
        let via = chat.boxVia
        return LinkSnapshot.cards(chat).map { card in
            AttnItem(
                chatId: chat.id.uuidString, provider: chat.provider.id, window: chat.folder.lastPathComponent, chatTitle: chat.title,
                kind: AttnItem.kind(card.kind), cardId: card.id, via: via)
        } + chat.boxCards
    }
}
