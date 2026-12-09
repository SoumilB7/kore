import Foundation
import src

/// A box's chats' openers, kept on this Mac by the box's chat id (a box window's tabs come from
/// the box, not from this Mac's saved tabs), as `KeptReminders` keeps their reminders. Oldest
/// first: past `most`, the oldest kept goes (T16), never an arbitrary live one.
@MainActor
package enum KeptOpeners {
    private static func key(_ alias: String) -> String { "boxOpeners." + alias }

    /// The most kept for one box (chats an agent opened there).
    package static var most = 500

    package struct Kept: Codable, Equatable {
        package var id: String
        package var opener: ArsenalOpener
    }

    /// Oldest first. An older Kore's keyed list reads in its ids' order.
    package static func all(_ alias: String, defaults: UserDefaults = .standard) -> [Kept] {
        guard let data = defaults.data(forKey: key(alias)) else { return [] }
        if let kept = try? JSONDecoder().decode([Kept].self, from: data) { return kept }
        let keyed = (try? JSONDecoder().decode([String: ArsenalOpener].self, from: data)) ?? [:]
        return keyed.keys.sorted().compactMap { id in keyed[id].map { Kept(id: id, opener: $0) } }
    }

    /// Past the most, the oldest of chats no longer `open` on the box (closed, archived, gone) go;
    /// an open chat's never does (FC2-3), or a helper would lose its file guard and tidy rights.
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

/// A box's chats' reminders, kept on this Mac by the box's chat id (a box window's tabs come
/// from the box, not from this Mac's saved tabs).
@MainActor
package enum KeptReminders {
    private static func key(_ alias: String) -> String { "boxReminders." + alias }

    /// Every one kept for a box, by its chat id.
    package static func all(_ alias: String) -> [String: ChatReminder] {
        UserDefaults.standard.data(forKey: key(alias)).flatMap { try? JSONDecoder().decode([String: ChatReminder].self, from: $0) } ?? [:]
    }

    /// The chat's reminder now (nil: let go), kept by the box's chat id.
    package static func keep(_ reminder: ChatReminder?, id: String, alias: String) {
        var kept = all(alias)
        kept[id] = reminder
        replace(alias, with: kept)
    }

    /// These in place of what was kept (none: the box's key goes).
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
