import Foundation
import src

@MainActor
package enum KeptOpeners {
    private static func key(_ alias: String) -> String { "boxOpeners." + alias }

    package static var most = 500

    package struct Kept: Codable, Equatable {
        package var id: String
        package var opener: ArsenalOpener
    }

    package static func all(_ alias: String, defaults: UserDefaults = .standard) -> [Kept] {
        guard let data = defaults.data(forKey: key(alias)) else { return [] }
        if let kept = try? JSONDecoder().decode([Kept].self, from: data) { return kept }
        let keyed = (try? JSONDecoder().decode([String: ArsenalOpener].self, from: data)) ?? [:]
        return keyed.keys.sorted().compactMap { id in keyed[id].map { Kept(id: id, opener: $0) } }
    }

    package static func keep(_ opener: ArsenalOpener?, id: String, alias: String, open: (String) -> Bool = { _ in false }, defaults: UserDefaults = .standard) {
        var kept = all(alias, defaults: defaults).filter { $0.id != id }
        if let opener { kept.append(Kept(id: id, opener: opener)) }
        var over = kept.count - most
        if over > 0 {
            kept.removeAll { item in
                guard over > 0, item.id != id, !open(item.id) else { return false }
                over -= 1
                return true
            }
        }
        if kept.isEmpty {
            defaults.removeObject(forKey: key(alias))
        } else {
            defaults.set(try? JSONEncoder().encode(kept), forKey: key(alias))
        }
    }

    package static func kept(alias: String, id: String) -> ArsenalOpener? {
        all(alias).last { $0.id == id }?.opener
    }
}

@MainActor
package enum KeptReminders {
    private static func key(_ alias: String) -> String { "boxReminders." + alias }

    package static func all(_ alias: String) -> [String: ChatReminder] {
        UserDefaults.standard.data(forKey: key(alias)).flatMap { try? JSONDecoder().decode([String: ChatReminder].self, from: $0) } ?? [:]
    }

    package static func keep(_ reminder: ChatReminder?, id: String, alias: String) {
        var kept = all(alias)
        kept[id] = reminder
        replace(alias, with: kept)
    }

    package static func replace(_ alias: String, with kept: [String: ChatReminder]) {
        if kept.isEmpty {
            UserDefaults.standard.removeObject(forKey: key(alias))
        } else {
            UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: key(alias))
        }
    }

    package static func kept(alias: String, id: String) -> ChatReminder? {
        all(alias)[id]
    }
}
