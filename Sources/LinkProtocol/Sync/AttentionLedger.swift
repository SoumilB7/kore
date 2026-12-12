import Foundation

package struct AttentionLedger: Sendable {
    package private(set) var aid = 0
    private var open: [String: AttnItem] = [:]
    private var ring: [(aid: Int, turn: AttnTurn)] = []
    package static let ringSize = 256
    package static let recentMax = 50

    package init() {}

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

    package init(_ kept: Kept) {
        aid = kept.aid
        ring = Array(kept.turns.suffix(Self.ringSize).map { ($0.aid, $0.turn) })
    }

    package mutating func seen(chat chatId: String, upTo seen: Int) -> LinkMessage? {
        let gone = ring.filter { $0.turn.chatId == chatId && $0.aid <= seen }
        guard let newest = gone.last else { return nil }
        ring.removeAll { $0.turn.chatId == chatId && $0.aid <= seen }
        aid += 1
        return .attnEvent(aid: aid, op: .seen, item: nil, key: chatId, turn: newest.turn)
    }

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

    package mutating func remove(chat chatId: String) -> [LinkMessage] { update(chat: chatId, items: []) }

    package mutating func turnEnded(_ turn: AttnTurn) -> LinkMessage {
        aid += 1
        ring.append((aid, turn))
        if ring.count > Self.ringSize { ring.removeFirst(ring.count - Self.ringSize) }
        return .attnEvent(aid: aid, op: .turn, item: nil, key: nil, turn: turn)
    }

    package func state(after: Int?) -> LinkMessage {
        let recent = ring.filter { $0.aid > (after ?? Int.max) }.suffix(Self.recentMax).map(\.turn)
        return .attnState(aid: aid, open: open.values.sorted { $0.key < $1.key }, recent: Array(recent))
    }

    var openItems: [AttnItem] { open.values.sorted { $0.key < $1.key } }

    private func aidOf(_ message: LinkMessage) -> Int {
        if case .attnEvent(let aid, _, _, _, _) = message { return aid }
        return 0
    }
}
