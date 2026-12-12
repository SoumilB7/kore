import Foundation
import src

@MainActor
package enum ArsenalServices {
    package struct Row: Equatable, Sendable {
        package let name: String
        package let to: String
        package let from: String?
        package let allowed: Bool?
        package let created: Int
        package init(name: String, to: String, from: String?, allowed: Bool?, created: Int) {
            (self.name, self.to, self.from, self.allowed, self.created) = (name, to, from, allowed, created)
        }
    }

    package static var list: @MainActor () -> [Row] = { [] }
    package static var revoke: @MainActor (String) -> Void = { _ in }

    static let seenKey = "arsenalServicesSeen"
    static var defaults: UserDefaults = .standard

    package static func fresh(_ rows: [Row]) -> Set<String> {
        let seen = defaults.dictionary(forKey: seenKey) as? [String: Int] ?? [:]
        return Set(rows.filter { seen[$0.name] != $0.created }.map(\.name))
    }

    static func markSeen(_ rows: [Row]) {
        defaults.set(Dictionary(rows.map { ($0.name, $0.created) }, uniquingKeysWith: { a, _ in a }), forKey: seenKey)
    }

    package static func removed(_ rows: [Row]) -> [String] {
        let seen = defaults.dictionary(forKey: seenKey) as? [String: Int] ?? [:]
        return seen.keys.filter { name in !rows.contains { $0.name == name } }.sorted()
    }

    package static func forget(_ name: String) {
        var seen = defaults.dictionary(forKey: seenKey) as? [String: Int] ?? [:]
        seen[name] = nil
        defaults.set(seen, forKey: seenKey)
    }

    static func items() -> [OptionItem] {
        let rows = list()
        let removed = removed(rows)
        guard !rows.isEmpty || !removed.isEmpty else { return [] }
        let fresh = fresh(rows)
        markSeen(rows)
        for name in removed { UILog.event("service-removed", ["service": name, "how": "outside"]) }
        let children = rows.map { row -> OptionItem in
            var inner: [OptionItem] = [.fact("Sends to", row.to)]
            inner.append(.fact("From", row.from ?? "any program"))
            if row.allowed == false { inner.append(.fact("Ignored", "not allowed by you")) }
            inner += [.rule, OptionItem("Revoke", destructive: true) { revoke(row.name) }]
            let note = row.allowed == false ? "ignored" : fresh.contains(row.name) ? "new" : nil
            return OptionItem(row.name, glyph: "gearshape", key: note, children: inner)
        }
        let gone = removed.map { OptionItem.fact($0, "removed outside Kore", glyph: "gearshape") }
        let key = !removed.isEmpty ? "\(removed.count) removed" : fresh.isEmpty ? "\(rows.count)" : "\(fresh.count) new"
        return [.rule, OptionItem("Services", key: key, children: children + gone)]
    }
}
