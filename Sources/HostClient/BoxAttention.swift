import Foundation
import LinkProtocol

/// What in a box's chats needs the user, as the box's `attn.*` tells this Mac (F30): the cards
/// waiting in each chat, and its last turn end not yet seen here. For the box's chats this Mac
/// doesn't follow (a tab not shown since Kore opened): a followed chat shows its own state. A
/// turn end the Mac already heard isn't news again: the box tells every link its last ones, and
/// `heardAt` (the latest end's time on the box's clock, kept with the box's copy) says which
/// those are; the first link ever takes none of them.
package struct BoxAttention: Sendable, Equatable {
    package enum Mark: Sendable, Equatable { case waiting, finished, failed }

    private var open: [String: AttnItem] = [:]
    /// Each chat's last turn end not yet seen here.
    private var ended: [String: AttnTurn] = [:]
    package private(set) var heardAt: Double?

    package init(heardAt: Double? = nil) { self.heardAt = heardAt }

    /// The box's ledger on a link: its cards now, and the turn ends this Mac hasn't heard.
    /// Returns the turn ends that are news.
    package mutating func state(open items: [AttnItem], recent: [AttnTurn], followed: (String) -> Bool) -> [AttnTurn] {
        open = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        guard let heardAt else {
            self.heardAt = recent.map(\.at).max() ?? 0
            return []
        }
        return recent.filter { $0.at > heardAt }.compactMap { turnEnded($0, followed: followed) }
    }

    /// One change: a card opened or cleared, or a turn ended (returned when it's news).
    package mutating func event(_ op: LinkMessage.AttnOp, item: AttnItem?, key: String?, turn: AttnTurn?, followed: (String) -> Bool) -> AttnTurn? {
        switch op {
        case .open:
            if let item { open[item.key] = item }
        case .clear:
            if let key { open[key] = nil }
        case .turn:
            if let turn { return turnEnded(turn, followed: followed) }
        case .seen:
            // Another viewer saw the chat's turn ends up to this one (F30).
            if let turn, let held = ended[turn.chatId], held.at <= turn.at { ended[turn.chatId] = nil }
        case .unknown:
            break
        }
        return nil
    }

    private mutating func turnEnded(_ turn: AttnTurn, followed: (String) -> Bool) -> AttnTurn? {
        heardAt = max(heardAt ?? 0, turn.at)
        guard !followed(turn.chatId) else { return nil }
        ended[turn.chatId] = turn
        return turn
    }

    /// The chat was seen here (its tab showed): its turn end isn't news any more.
    package mutating func seen(_ chatId: String) { ended[chatId] = nil }

    /// A chat the box no longer has.
    package mutating func gone(_ chatId: String) {
        ended[chatId] = nil
        open = open.filter { $0.value.chatId != chatId }
    }

    /// The chats with a card waiting.
    package var openChats: [String] { Array(Set(open.values.map(\.chatId))) }

    /// The chat's cards waiting on the box.
    package func items(_ chatId: String) -> [AttnItem] { open.values.filter { $0.chatId == chatId }.sorted { $0.key < $1.key } }

    /// The chat's one mark, most urgent first: a card waits, else its last turn end not seen.
    package func mark(_ chatId: String) -> Mark? {
        if open.values.contains(where: { $0.chatId == chatId }) { return .waiting }
        switch ended[chatId]?.outcome {
        case .finished?: return .finished
        case .failed?, .unknown?: return .failed
        case nil: return nil
        }
    }
}
