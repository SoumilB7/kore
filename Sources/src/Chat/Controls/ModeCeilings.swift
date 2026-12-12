import Foundation

package enum ModeCeilings {
    private static let key = "modeCeilings"
    private static let lock = NSLock()

    @TaskLocal package static var store: Store?

    package final class Store: @unchecked Sendable {
        fileprivate var ceilings: [String: Int] = [:]
    }

    package static func at(_ session: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return all[session]
    }

    package static func put(_ level: Int?, for session: String) {
        lock.lock()
        defer { lock.unlock() }
        var ceilings = all
        guard ceilings[session] != level else { return }
        ceilings[session] = level
        all = ceilings
    }

    package static func kept<R>(_ body: () async throws -> R) async rethrows -> R {
        try await $store.withValue(Store()) { try await body() }
    }

    private static var all: [String: Int] {
        get { store?.ceilings ?? UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:] }
        set {
            if let store { return store.ceilings = newValue }
            UserDefaults.standard.set(newValue, forKey: key)
            UserDefaults.standard.synchronize()
        }
    }
}

extension ProviderDescriptor {
    package func held(_ mode: String, under ceiling: Int?) -> String {
        guard let ceiling else { return mode }
        guard let level = modes.first(where: { $0.id == mode })?.level, level <= ceiling else { return modes[0].id }
        return mode
    }

    package func held(_ mode: String, under ceiling: Int?, most: String?) -> String {
        let held = held(mode, under: ceiling)
        guard let most, !Chat.noFreer(held, unreviewed: false, than: most, unreviewed: false) else { return held }
        return most
    }

    package func ceiling(picking mode: String) -> Int { modes.first { $0.id == mode }?.level ?? 0 }
}
