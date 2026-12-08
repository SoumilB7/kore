import Foundation
import KoreCore

/// A chat's opener key across its key's changes (F26): a chat here is keyed by its CLI session
/// (`Workspace.openerKey`), and that session changes (its first turn names it, /clear, a
/// compaction's new one, a fork's), so what it opened and the groups it made keep the key it had
/// then. Each change is kept here, old key to new; two keys are the same chat when they end at
/// the same one. On the Mac they're kept in a file (`file`) so they hold across a restart; a box
/// keys its chats by their own ids, which never change.
package enum ArsenalKeys {
    /// The most kept: past it, the oldest go.
    package static let most = 2000

    private static let lock = NSLock()
    nonisolated(unsafe) private static var moves: [String: String] = [:]
    nonisolated(unsafe) private static var order: [String] = []
    nonisolated(unsafe) private static var kept: URL?

    /// Where they're kept (0600), read once set: the Mac's, from KoreUI; nil (memory only) in
    /// tests and on a box.
    package static var file: URL? {
        get { lock.withLock { kept } }
        set {
            lock.withLock {
                kept = newValue
                guard let newValue, let data = try? Data(contentsOf: newValue),
                      let read = try? JSONDecoder().decode([[String]].self, from: data) else { return }
                for pair in read where pair.count == 2 { put(pair[0], pair[1]) }
            }
        }
    }

    /// The chat keyed `old` is keyed `new` from now.
    package static func moved(_ old: String, to new: String) {
        guard old != new else { return }
        lock.withLock {
            put(old, new)
            save()
        }
    }

    /// The key `key` ends at: itself when it never changed.
    package static func current(_ key: String) -> String {
        lock.withLock { follow(key) }
    }

    /// Whether `a` and `b` name the same chat.
    package static func same(_ a: String, _ b: String) -> Bool {
        a == b || lock.withLock { follow(a) == follow(b) }
    }

    // Under `lock`.
    private static func put(_ old: String, _ new: String) {
        // Never a loop: a key that leads back to `old` isn't followed through it.
        guard follow(new) != old else { return }
        if moves.updateValue(new, forKey: old) == nil { order.append(old) }
        if order.count > most {
            for gone in order.prefix(order.count - most) { moves[gone] = nil }
            order.removeFirst(order.count - most)
        }
    }

    private static func follow(_ key: String) -> String {
        var at = key
        var hops = 0
        while let next = moves[at], hops < 64 {
            at = next
            hops += 1
        }
        return at
    }

    private static func save() {
        guard let kept else { return }
        let pairs = order.compactMap { old in moves[old].map { [old, $0] } }
        guard let data = try? JSONEncoder().encode(pairs) else { return }
        try? SecretFile.write(data, to: kept)
    }
}
