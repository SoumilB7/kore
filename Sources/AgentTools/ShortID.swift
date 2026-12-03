import Foundation

/// A chat's short id, as Kore prints it and takes it back (`kore open`, `kore archive --undo`,
/// close and archive answers, kore_history). Most ids are random from their first letter, so their
/// first 8 tell them apart. A UUIDv7 (Codex's thread ids) starts with the millisecond it was made,
/// so chats started together share their first 8: its short id comes from its random end instead,
/// and a list that would still show two the same lengthens them until each is its own
/// (the owner via Kore-main, 2026-12-03).
package enum ShortID {
    /// The usual length.
    package static let length = 8
    /// The fewest letters that name an id by its start or its end.
    package static let least = 6

    /// A UUIDv7: 8-4-4-4-12 hex, its version letter 7.
    package static func isTimeOrdered(_ id: String) -> Bool {
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12], parts.allSatisfy({ $0.allSatisfy(\.isHexDigit) }) else { return false }
        return parts[2].first == "7"
    }

    /// Its short id: a UUIDv7's last 8 hex letters, any other id's first 8.
    package static func of(_ id: String) -> String { of(id, length: length) }

    /// A Kore id's short id (a chat's, a tab group maker's): the same rules.
    package static func of(_ id: UUID) -> String { of(id.uuidString) }

    /// Its short id, lengthened until no id in `others` has the same (its own id among them is fine).
    package static func of(_ id: String, among others: some Sequence<String>) -> String {
        let lower = id.lowercased()
        let rest = others.map { $0.lowercased() }.filter { $0 != lower }
        var n = length
        let most = isTimeOrdered(id) ? hex(id).count : id.count
        while n < most, rest.contains(where: { names(of(id, length: n), $0) }) { n += 4 }
        return of(id, length: min(n, most))
    }

    /// Short ids for a list's ids, each its own within the list.
    package static func each(_ ids: [String]) -> [String] { ids.map { of($0, among: ids) } }

    /// Whether `ref` names `id`: all of it, its start (`least` or more letters: an older short id,
    /// or one typed from a full id), or, for a UUIDv7, the end its short id is taken from.
    package static func names(_ ref: String, _ id: String) -> Bool {
        let ref = ref.trimmingCharacters(in: .whitespaces).lowercased()
        let id = id.lowercased()
        if ref == id { return true }
        guard ref.count >= least else { return false }
        if id.hasPrefix(ref) { return true }
        guard isTimeOrdered(id) else { return false }
        let bare = ref.filter { $0 != "-" }
        return bare.count >= least && bare.allSatisfy(\.isHexDigit) && (hex(id).hasSuffix(bare) || hex(id).hasPrefix(bare))
    }

    /// The ids `ref` names (`names`), the whole id first when one is.
    package static func matches(_ ref: String, in ids: [String]) -> [String] {
        let lower = ref.trimmingCharacters(in: .whitespaces).lowercased()
        if let exact = ids.first(where: { $0.lowercased() == lower }) { return [exact] }
        return ids.filter { names(ref, $0) }
    }

    private static func of(_ id: String, length n: Int) -> String {
        isTimeOrdered(id) ? String(hex(id).suffix(n)) : String(id.prefix(n)).lowercased()
    }

    private static func hex(_ id: String) -> String { id.lowercased().filter { $0 != "-" } }
}
