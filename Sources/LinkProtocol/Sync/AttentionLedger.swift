import Foundation

/// What needs the user, for a client's alerts. Cards waiting are a level: the ledger holds the
/// open set and says when an item opens or clears (answered anywhere, or withdrawn). Turn ends
/// are edges: kept in a ring even while no client is connected, so one that comes back hears what
/// finished while it was away. Every change gets the next attention id (`aid`); a client resumes
/// from the last one it saw.
package struct AttentionLedger: Sendable {
    package private(set) var aid = 0
    private var open: [String: AttnItem] = [:]
    private var ring: [(aid: Int, turn: AttnTurn)] = []
    /// Turn ends kept for a client that reconnects.
    package static let ringSize = 256
    /// The most a resuming client is told about.
    package static let recentMax = 50

    package init() {}

    /// What a box keeps across a restart (0.3.14 S6c, F30): the last id given, and the turn ends
    /// no viewer has said it saw.
    package struct Kept: Codable, Sendable, Equatable {
        package struct Turn: Codable, Sendable, Equatable {
            package var aid: Int
            package var turn: AttnTurn
        }

        package static let current = 1
        package var version = Self.current
        package var aid: Int
        package var turns: [Turn]
    }

    package var kept: Kept { Kept(aid: aid, turns: ring.map { Kept.Turn(aid: $0.aid, turn: $0.turn) }) }

    /// As kept: ids go on from its last; its turn ends are told again until seen.
    package init(_ kept: Kept) {
        aid = kept.aid
        ring = Array(kept.turns.suffix(Self.ringSize).map { ($0.aid, $0.turn) })
    }

    /// A viewer saw `chat`'s turn ends up to id `seen` (`attn.ack`): they're no one's news any
    /// more, and every viewer is told (`seen`, the chat as `key`, its newest seen turn end). Nil
    /// when there were none.
    package mutating func seen(chat chatId: String, upTo seen: Int) -> LinkMessage? {
        let gone = ring.filter { $0.turn.chatId == chatId && $0.aid <= seen }
        guard let newest = gone.last else { return nil }
        ring.removeAll { $0.turn.chatId == chatId && $0.aid <= seen }
        aid += 1
        return .attnEvent(aid: aid, op: .seen, item: nil, key: chatId, turn: newest.turn)
    }

    /// A chat's cards now: what opened and what cleared since the last update.
    package mutating func update(chat chatId: String, items: [AttnItem]) -> [LinkMessage] {
        var out: [LinkMessage] = []
        let now = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for (key, _) in open where open[key]?.chatId == chatId && now[key] == nil {
            open[key] = nil
            aid += 1
            out.append(.attnEvent(aid: aid, op: .clear, item: nil, key: key, turn: nil))
        }
        for item in items where open[item.key] == nil {
            open[item.key] = item
            aid += 1
            out.append(.attnEvent(aid: aid, op: .open, item: item, key: nil, turn: nil))
        }
        return out.sorted { aidOf($0) < aidOf($1) }
    }

    /// A chat that's gone: its items clear.
    package mutating func remove(chat chatId: String) -> [LinkMessage] { update(chat: chatId, items: []) }

    /// A turn ended (finished or failed; a stop by the user isn't news).
    package mutating func turnEnded(_ turn: AttnTurn) -> LinkMessage {
        aid += 1
        ring.append((aid, turn))
        if ring.count > Self.ringSize { ring.removeFirst(ring.count - Self.ringSize) }
        return .attnEvent(aid: aid, op: .turn, item: nil, key: nil, turn: turn)
    }

    /// For a client connecting: what's open now, and the turn ends after the last id it saw.
    package func state(after: Int?) -> LinkMessage {
        let recent = ring.filter { $0.aid > (after ?? Int.max) }.suffix(Self.recentMax).map(\.turn)
        return .attnState(aid: aid, open: open.values.sorted { $0.key < $1.key }, recent: Array(recent))
    }

    /// Items open now, in key order.
    var openItems: [AttnItem] { open.values.sorted { $0.key < $1.key } }

    private func aidOf(_ message: LinkMessage) -> Int {
        if case .attnEvent(let aid, _, _, _, _) = message { return aid }
        return 0
    }
}
