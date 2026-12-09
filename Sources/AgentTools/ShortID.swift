import Foundation

package enum ShortID {
    package static let length = 8
    package static let least = 6

    package static func isTimeOrdered(_ id: String) -> Bool {
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12], parts.allSatisfy({ $0.allSatisfy(\.isHexDigit) }) else { return false }
        return parts[2].first == "7"
    }

    package static func of(_ id: String) -> String { of(id, length: length) }

    package static func of(_ id: UUID) -> String { of(id.uuidString) }

    package static func of(_ id: String, among others: some Sequence<String>) -> String {
        let lower = id.lowercased()
        let rest = others.map { $0.lowercased() }.filter { $0 != lower }
        var n = length
        let most = isTimeOrdered(id) ? hex(id).count : id.count
        while n < most, rest.contains(where: { names(of(id, length: n), $0) }) { n += 4 }
        return of(id, length: min(n, most))
    }

    package static func each(_ ids: [String]) -> [String] { ids.map { of($0, among: ids) } }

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
