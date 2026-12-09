import Foundation
import LinkProtocol

package struct BoxAttention: Sendable, Equatable {
    package enum Mark: Sendable, Equatable { case waiting, finished, failed }

    private var open: [String: AttnItem] = [:]
    private var ended: [String: AttnTurn] = [:]
    package private(set) var heardAt: Double?

    package init(heardAt: Double? = nil) { self.heardAt = heardAt }

    package mutating func state(open items: [AttnItem], recent: [AttnTurn], followed: (String) -> Bool) -> [AttnTurn] {
        open = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        guard let heardAt else {
            self.heardAt = recent.map(\.at).max() ?? 0
            return []
        }
        return recent.filter { $0.at > heardAt }.compactMap { turnEnded($0, followed: followed) }
    }

    package mutating func event(_ op: LinkMessage.AttnOp, item: AttnItem?, key: String?, turn: AttnTurn?, followed: (String) -> Bool) -> AttnTurn? {
        switch op {
        case .open:
            if let item { open[item.key] = item }
        case .clear:
            if let key { open[key] = nil }
        case .turn:
            if let turn { return turnEnded(turn, followed: followed) }
        case .seen:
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

    package mutating func seen(_ chatId: String) { ended[chatId] = nil }

    package mutating func gone(_ chatId: String) {
        ended[chatId] = nil
        open = open.filter { $0.value.chatId != chatId }
    }

    package var openChats: [String] { Array(Set(open.values.map(\.chatId))) }

    package func items(_ chatId: String) -> [AttnItem] { open.values.filter { $0.chatId == chatId }.sorted { $0.key < $1.key } }

    package func mark(_ chatId: String) -> Mark? {
        if open.values.contains(where: { $0.chatId == chatId }) { return .waiting }
        switch ended[chatId]?.outcome {
        case .finished?: return .finished
        case .failed?, .unknown?: return .failed
        case nil: return nil
        }
    }
}
