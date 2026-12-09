import Foundation

package enum KoreFolders {
    package struct Places: Equatable, Sendable {
        package var support: URL
        package var logs: URL
        package var caches: URL

        package init(support: URL, logs: URL, caches: URL) {
            self.support = support
            self.logs = logs
            self.caches = caches
        }

        package init(under base: URL) {
            self.init(
                support: base.appendingPathComponent("support", isDirectory: true),
                logs: base.appendingPathComponent("logs", isDirectory: true),
                caches: base.appendingPathComponent("caches", isDirectory: true))
        }

        func touches(_ other: Places) -> Bool {
            let mine = [support, logs, caches].map(\.standardizedFileURL.path)
            return [other.support, other.logs, other.caches].map(\.standardizedFileURL.path).contains { theirs in
                mine.contains { $0 == theirs || $0.hasPrefix(theirs + "/") }
            }
        }
    }

    static let ownerDomains: Set<String> = ["dev.kore.Kore", "kore-host"]

    static let devBundleID = "dev.kore.KoreDev"
    static let devName = "Kore Dev"

    static let devDomains: Set<String> = [devBundleID, "Kore", devName]

    package static let domain: String = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName

    static var isOwner: Bool { isOwner(domain: domain, testing: KoreLog.isTestProcess) }

    package static var isDev: Bool { !KoreLog.isTestProcess && devDomains.contains(domain) }

    static func isOwner(domain: String, testing: Bool) -> Bool { !testing && ownerDomains.contains(domain) }

    package struct Bases: Equatable, Sendable {
        package var support: URL
        package var logs: URL
        package var caches: URL

        package init(support: URL, logs: URL, caches: URL) {
            self.support = support
            self.logs = logs
            self.caches = caches
        }

        package init(home: URL) {
            let library = home.appendingPathComponent("Library", isDirectory: true)
            self.init(
                support: library.appendingPathComponent("Application Support", isDirectory: true),
                logs: library.appendingPathComponent("Logs", isDirectory: true),
                caches: library.appendingPathComponent("Caches", isDirectory: true))
        }

        package static let system: Bases = {
            let files = FileManager.default
            let home = files.homeDirectoryForCurrentUser
            let mac = Bases(home: home)
            return Bases(
                support: files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? mac.support,
                logs: mac.logs,
                caches: files.urls(for: .cachesDirectory, in: .userDomainMask).first ?? mac.caches)
        }()
    }

    package static func owner(_ bases: Bases = .system) -> Places { named("Kore", bases) }

    package static func places(domain: String, testing: Bool, bases: Bases, scratch: URL, pid: Int32 = getpid()) -> Places {
        if testing { return Places(under: scratch.appendingPathComponent("kore-data-\(pid)", isDirectory: true)) }
        if ownerDomains.contains(domain) { return owner(bases) }
        if devDomains.contains(domain) { return named(devName, bases) }
        let safe = String(domain.map { $0 == "/" || $0 == ":" ? "-" : $0 })
        return named("Kore-" + (safe.isEmpty ? "unnamed" : safe), bases)
    }

    private static func named(_ name: String, _ bases: Bases) -> Places {
        Places(
            support: bases.support.appendingPathComponent(name, isDirectory: true),
            logs: bases.logs.appendingPathComponent(name, isDirectory: true),
            caches: bases.caches.appendingPathComponent(name, isDirectory: true))
    }

    package static let standard: Places = {
        let places = Self.places(domain: domain, testing: KoreLog.isTestProcess, bases: .system, scratch: FileManager.default.temporaryDirectory)
        guard checked(places) else { fatalError(refusal(places)) }
        return places
    }()

    private static let placed = HostSetting<Places?>(nil)

    package static func place(_ places: Places) {
        guard checked(places) else { fatalError(refusal(places)) }
        placed.value = places
    }

    package static var current: Places { placed.value ?? standard }

    package static var support: URL { current.support }
    package static var logs: URL { current.logs }
    package static var caches: URL { current.caches }

    package static func allowed(_ places: Places, domain: String, testing: Bool, bases: Bases = .system) -> Bool {
        isOwner(domain: domain, testing: testing) || !places.touches(owner(bases))
    }

    private static func checked(_ places: Places) -> Bool { allowed(places, domain: domain, testing: KoreLog.isTestProcess) }

    private static func refusal(_ places: Places) -> String {
        "KoreFolders: \(domain) (not the owner's Kore) resolved to the owner's folder \(places.support.path); refusing to touch it"
    }
}
