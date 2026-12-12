import AgentTools
import Foundation

package enum AgentRefs {
    package static func short(_ id: String) -> String { ShortID.of(id) }

    package static func short(_ id: String, among ids: some Sequence<String>) -> String { ShortID.of(id, among: ids) }

    package enum Found: Equatable, Sendable {
        case chat(String)
        case none
        case notInChat
        case ambiguous([String])
    }

    package static func resolve(_ ref: String, chats: [(id: String, title: String)], own: String?) -> Found {
        let ref = ref.trimmingCharacters(in: .whitespaces)
        if ref == "." { return own.map(Found.chat) ?? .notInChat }
        let lower = ref.lowercased()
        guard !lower.isEmpty else { return .none }
        if let exact = chats.first(where: { $0.id.lowercased() == lower }) { return .chat(exact.id) }
        let byId = lower.count >= 4 && lower.allSatisfy({ $0.isHexDigit || $0 == "-" })
            ? chats.filter { $0.id.lowercased().hasPrefix(lower) || ShortID.names(lower, $0.id) } : []
        if byId.count == 1 { return .chat(byId[0].id) }
        let equal = chats.filter { $0.title.lowercased() == lower }
        if equal.count == 1 { return .chat(equal[0].id) }
        let holding = equal.count > 1 ? equal : chats.filter { $0.title.lowercased().contains(lower) }
        switch holding.count {
        case 0: return byId.isEmpty ? .none : .ambiguous(byId.map(\.id))
        case 1: return .chat(holding[0].id)
        default: return .ambiguous(holding.map(\.id))
        }
    }

    package enum IDFound: Equatable, Sendable {
        case chat(String)
        case none
        case itself
        case byTitle([String])
        case ambiguous([String])
    }

    package static func resolveID(_ ref: String, chats: [(id: String, title: String)]) -> IDFound {
        let lower = ref.trimmingCharacters(in: .whitespaces).lowercased()
        if lower == "." { return .itself }
        guard !lower.isEmpty else { return .none }
        if let exact = chats.first(where: { $0.id.lowercased() == lower }) { return .chat(exact.id) }
        let short = lower.count >= ShortID.length ? chats.filter { ShortID.names(lower, $0.id) } : []
        if short.count == 1 { return .chat(short[0].id) }
        if short.count > 1 { return .ambiguous(short.map(\.id)) }
        let titled = chats.filter { $0.title.lowercased().contains(lower) }
        return titled.isEmpty ? .none : .byTitle(titled.map(\.id))
    }

    package enum PastFound: Equatable, Sendable {
        case session(String)
        case none
        case ambiguous([String])
    }

    package static func resolvePast(_ ref: String, sessions: [(id: String, title: String, archived: Bool)]) -> PastFound {
        let lower = ref.trimmingCharacters(in: .whitespaces).lowercased()
        guard !lower.isEmpty, lower != "." else { return .none }
        if let exact = sessions.first(where: { $0.id.lowercased() == lower }) { return .session(exact.id) }
        let byId = ShortID.matches(lower, in: sessions.map(\.id))
        if byId.count == 1 { return .session(byId[0]) }
        if byId.count > 1 { return .ambiguous(byId) }
        let listed = sessions.filter { !$0.archived }
        let equal = listed.filter { $0.title.lowercased() == lower }
        if equal.count == 1 { return .session(equal[0].id) }
        let holding = equal.count > 1 ? equal : listed.filter { $0.title.lowercased().contains(lower) }
        switch holding.count {
        case 0: return .none
        case 1: return .session(holding[0].id)
        default: return .ambiguous(holding.map(\.id))
        }
    }
}
