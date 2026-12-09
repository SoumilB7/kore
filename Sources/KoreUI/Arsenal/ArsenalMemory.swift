import Foundation
import HostClient
import src

@MainActor
package enum ArsenalMemory {
    package static var defaults: UserDefaults = .standard
    static let defaultsKey = "arsenalTiers"
    static let limit = 300

    static func key(_ chat: Chat) -> String? {
        if let box = chat.boxPlace { return box.chatId.map { key(box: box.connection.alias, chat: $0) } }
        return chat.sessionId.map { key(cli: chat.provider.id, session: $0) }
    }

    static func key(box alias: String, chat id: String) -> String { "box:" + alias + ":" + id }

    package static func key(cli: String, session: String) -> String { cli + ":" + session }

    static func boxRetired(_ key: String) -> Bool {
        guard key.hasPrefix("box:"), let end = key.lastIndex(of: ":"), end > key.index(key.startIndex, offsetBy: 3) else { return false }
        return BoxLayoutSwitch.retired(String(key[key.index(key.startIndex, offsetBy: 4)..<end]), defaults: defaults)
    }

    private static var entries: [[String]] {
        get { (defaults.array(forKey: defaultsKey) as? [[String]] ?? []).filter { $0.count == 2 } }
        set { defaults.set(newValue, forKey: defaultsKey) }
    }

    package static func tier(_ chat: Chat) -> ArsenalTier? { key(chat).flatMap(tier(key:)) }

    package static func tier(key: String) -> ArsenalTier? {
        entries.last { $0[0] == key }.flatMap { ArsenalTier(rawValue: $0[1]) }
    }

    package static func all() -> [String: ArsenalTier] {
        var tiers: [String: ArsenalTier] = [:]
        for entry in entries { tiers[entry[0]] = ArsenalTier(rawValue: entry[1]) }
        return tiers
    }

    static func save(_ chat: Chat) {
        chat.arsenalKept = keep(chat.arsenal, under: key(chat), replacing: chat.arsenalKept)
    }

    @discardableResult
    package static func keep(_ tier: ArsenalTier?, under key: String?, replacing old: String? = nil) -> String? {
        var all = entries.filter { $0[0] != key && $0[0] != old }
        defer { entries = all }
        guard let key, let tier, !boxRetired(key) else { return nil }
        all.append([key, tier.rawValue])
        if all.count > limit { all.removeFirst(all.count - limit) }
        return key
    }

    package static func clear() {
        defaults.removeObject(forKey: defaultsKey)
        defaults.removeObject(forKey: deviceKey)
    }

    static let deviceKey = "arsenalDeviceUntil"

    static func deviceUntil(key: String) -> Date? {
        (defaults.dictionary(forKey: deviceKey)?[key] as? Double).map(Date.init(timeIntervalSince1970:))
    }

    static func keepDevice(_ until: Date?, under key: String) {
        var all = (defaults.dictionary(forKey: deviceKey) as? [String: Double] ?? [:]).filter { Date().timeIntervalSince1970 - $0.value < 2 * Arsenal.deviceLease }
        all[key] = until?.timeIntervalSince1970
        defaults.set(all, forKey: deviceKey)
    }
}
