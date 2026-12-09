import Foundation
import KoreCore

package enum ArsenalKeys {
    package static let most = 2000

    private static let lock = NSLock()
    nonisolated(unsafe) private static var moves: [String: String] = [:]
    nonisolated(unsafe) private static var order: [String] = []
    nonisolated(unsafe) private static var kept: URL?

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

    package static func moved(_ old: String, to new: String) {
        guard old != new else { return }
        lock.withLock {
            put(old, new)
            save()
        }
    }

    package static func current(_ key: String) -> String {
        lock.withLock { follow(key) }
    }

    package static func same(_ a: String, _ b: String) -> Bool {
        a == b || lock.withLock { follow(a) == follow(b) }
    }

    private static func put(_ old: String, _ new: String) {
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
